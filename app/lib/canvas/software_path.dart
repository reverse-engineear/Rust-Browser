import 'dart:math' as math;
import 'dart:typed_data';

import 'canvas_math.dart';

const int maxFlattenedSubpaths = 4096;
const int maxFlattenedPointsPerSubpath = 20000;
const int maxFlattenedPathSegments = 20000;
const int maxFlattenedPointsTotal = 100000;

/// One flattened subpath (polyline) in user coordinates.
class PathSubpath {
  final List<CanvasPoint> points;
  bool closed;

  PathSubpath(this.points, {this.closed = false});

  PathSubpath copy() => PathSubpath(List<CanvasPoint>.of(points), closed: closed);
}

List<CanvasPoint> _flattenQuad(
  CanvasPoint p0,
  CanvasPoint p1,
  CanvasPoint p2,
  double tolerance,
  List<CanvasPoint> out, [
  int depth = 0,
]) {
  // Distance of control point from chord p0-p2.
  final dx = p2.x - p0.x;
  final dy = p2.y - p0.y;
  final len = math.sqrt(dx * dx + dy * dy);
  double dist;
  if (len < 1e-9) {
    dist = math.sqrt((p1.x - p0.x) * (p1.x - p0.x) +
        (p1.y - p0.y) * (p1.y - p0.y));
  } else {
    dist = ((p1.x - p0.x) * dy - (p1.y - p0.y) * dx).abs() / len;
  }
  if (dist <= tolerance || depth >= 10 ||
      out.length >= maxFlattenedPointsPerSubpath) {
    if (out.length < maxFlattenedPointsPerSubpath) out.add(p2);
    return out;
  }
  final p01 = CanvasPoint((p0.x + p1.x) / 2, (p0.y + p1.y) / 2);
  final p12 = CanvasPoint((p1.x + p2.x) / 2, (p1.y + p2.y) / 2);
  final mid = CanvasPoint((p01.x + p12.x) / 2, (p01.y + p12.y) / 2);
  _flattenQuad(p0, p01, mid, tolerance, out, depth + 1);
  _flattenQuad(mid, p12, p2, tolerance, out, depth + 1);
  return out;
}

List<CanvasPoint> _flattenCubic(
  CanvasPoint p0,
  CanvasPoint p1,
  CanvasPoint p2,
  CanvasPoint p3,
  double tolerance,
  List<CanvasPoint> out, [
  int depth = 0,
]) {
  final dx = p3.x - p0.x;
  final dy = p3.y - p0.y;
  final len2 = dx * dx + dy * dy;
  double dist(CanvasPoint p) {
    if (len2 < 1e-12) {
      final ddx = p.x - p0.x, ddy = p.y - p0.y;
      return math.sqrt(ddx * ddx + ddy * ddy);
    }
    final cross = (p.x - p0.x) * dy - (p.y - p0.y) * dx;
    return cross.abs() / math.sqrt(len2);
  }

  final d1 = dist(p1);
  final d2 = dist(p2);
  if (math.max(d1, d2) <= tolerance || depth >= 10 ||
      out.length >= maxFlattenedPointsPerSubpath) {
    if (out.length < maxFlattenedPointsPerSubpath) out.add(p3);
    return out;
  }
  final p01 = CanvasPoint((p0.x + p1.x) / 2, (p0.y + p1.y) / 2);
  final p12 = CanvasPoint((p1.x + p2.x) / 2, (p1.y + p2.y) / 2);
  final p23 = CanvasPoint((p2.x + p3.x) / 2, (p2.y + p3.y) / 2);
  final p012 = CanvasPoint((p01.x + p12.x) / 2, (p01.y + p12.y) / 2);
  final p123 = CanvasPoint((p12.x + p23.x) / 2, (p12.y + p23.y) / 2);
  final mid =
      CanvasPoint((p012.x + p123.x) / 2, (p012.y + p123.y) / 2);
  _flattenCubic(p0, p01, p012, mid, tolerance, out, depth + 1);
  _flattenCubic(mid, p123, p23, p3, tolerance, out, depth + 1);
  return out;
}

double _d(Object? v, [double fallback = 0.0]) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? fallback;
  return fallback;
}

/// Converts Rust/Canvas path segment lists (`M`,`L`,`Q`,`C`,`A`,`E`,`Z`) into
/// flattened polylines. Curves are subdivided adaptively to [tolerance].
List<PathSubpath> flattenCanvasPath(
  List<dynamic> segs, {
  double tolerance = 0.25,
}) {
  final tol = tolerance <= 0 ? 0.25 : tolerance;
  final subpaths = <PathSubpath>[];
  PathSubpath? current;
  CanvasPoint? currentPoint;
  CanvasPoint? startPoint;

  var totalPoints = 0;

  void beginAt(CanvasPoint p) {
    if (subpaths.length >= maxFlattenedSubpaths) return;
    current = PathSubpath([p]);
    subpaths.add(current!);
    totalPoints++;
    currentPoint = p;
    startPoint = p;
  }

  void ensureCurrent() {
    if (current == null) {
      beginAt(currentPoint ?? const CanvasPoint(0, 0));
    }
  }

  void lineTo(CanvasPoint p) {
    ensureCurrent();
    if (totalPoints >= maxFlattenedPointsTotal ||
        current!.points.length >= maxFlattenedPointsPerSubpath) {
      currentPoint = p;
      return;
    }
    if (current!.points.isEmpty) {
      current!.points.add(p);
      totalPoints++;
    } else {
      final last = current!.points.last;
      if ((last.x - p.x).abs() > 1e-12 || (last.y - p.y).abs() > 1e-12) {
        current!.points.add(p);
        totalPoints++;
      }
    }
    currentPoint = p;
  }

  var segCount = 0;
  for (final raw in segs) {
    if (raw is! List || raw.isEmpty) continue;
    segCount++;
    if (segCount > maxFlattenedPathSegments ||
        totalPoints >= maxFlattenedPointsTotal) {
      break;
    }
    final kind = '${raw[0]}';
    if (kind == 'M' && raw.length >= 3) {
      final p = CanvasPoint(_d(raw[1]), _d(raw[2]));
      beginAt(p);
    } else if (kind == 'L' && raw.length >= 3) {
      lineTo(CanvasPoint(_d(raw[1]), _d(raw[2])));
    } else if (kind == 'Q' && raw.length >= 5) {
      final p0 = currentPoint ?? const CanvasPoint(0, 0);
      if (current == null) beginAt(p0);
      final p1 = CanvasPoint(_d(raw[1]), _d(raw[2]));
      final p2 = CanvasPoint(_d(raw[3]), _d(raw[4]));
      _flattenQuad(p0, p1, p2, tol, current!.points);
      currentPoint = p2;
    } else if (kind == 'C' && raw.length >= 7) {
      final p0 = currentPoint ?? const CanvasPoint(0, 0);
      if (current == null) beginAt(p0);
      final p1 = CanvasPoint(_d(raw[1]), _d(raw[2]));
      final p2 = CanvasPoint(_d(raw[3]), _d(raw[4]));
      final p3 = CanvasPoint(_d(raw[5]), _d(raw[6]));
      _flattenCubic(p0, p1, p2, p3, tol, current!.points);
      currentPoint = p3;
    } else if (kind == 'A' && raw.length >= 6) {
      final cx = _d(raw[1]);
      final cy = _d(raw[2]);
      final r = _d(raw[3]).abs();
      final a0 = _d(raw[4]);
      final a1 = _d(raw[5]);
      final ccw = raw.length > 6 && _d(raw[6]) != 0;
      if (r <= 1e-9) continue;
      var delta = a1 - a0;
      if (ccw) delta = -delta;
      _appendEllipseArc(
          subpaths, current, currentPoint, startPoint, cx, cy, r, r, a0, delta,
          tol,
          (PathSubpath sp, CanvasPoint cp, CanvasPoint start) {
        current = sp;
        currentPoint = cp;
        startPoint = start;
      });
    } else if (kind == 'E' && raw.length >= 7) {
      final cx = _d(raw[1]);
      final cy = _d(raw[2]);
      final rx = _d(raw[3]).abs();
      final ry = _d(raw[4]).abs();
      final a0 = _d(raw[5]);
      final a1 = _d(raw[6]);
      final ccw = raw.length > 7 && _d(raw[7]) != 0;
      if (rx <= 1e-9 || ry <= 1e-9) continue;
      var delta = a1 - a0;
      if (ccw) delta = -delta;
      _appendEllipseArc(
          subpaths, current, currentPoint, startPoint, cx, cy, rx, ry, a0, delta,
          tol,
          (PathSubpath sp, CanvasPoint cp, CanvasPoint start) {
        current = sp;
        currentPoint = cp;
        startPoint = start;
      });
    } else if (kind == 'Z') {
      if (current != null) {
        current!.closed = true;
        if (startPoint != null && current!.points.isNotEmpty) {
          final first = current!.points.first;
          final last = current!.points.last;
          if ((first.x - last.x).abs() > 1e-12 ||
              (first.y - last.y).abs() > 1e-12) {
            current!.points.add(first);
          }
        }
        currentPoint = startPoint;
        current = null;
        startPoint = null;
      }
    }
  }
  // Drop empty/degenerate subpaths but keep single points for round caps.
  return subpaths.where((s) => s.points.isNotEmpty).toList();
}

typedef _ArcResult = void Function(
    PathSubpath current, CanvasPoint currentPoint, CanvasPoint startPoint);

void _appendEllipseArc(
  List<PathSubpath> subpaths,
  PathSubpath? current,
  CanvasPoint? currentPoint,
  CanvasPoint? startPoint,
  double cx,
  double cy,
  double rx,
  double ry,
  double a0,
  double delta,
  double tolerance,
  _ArcResult update,
) {
  final full = delta.abs() >= math.pi * 2 - 1e-6;
  final radius = math.max(rx, ry);
  final steps = (delta.abs() * radius / 2.0).ceil().clamp(8, 160);
  final pts = <CanvasPoint>[];
  var angle = a0;
  final start =
      CanvasPoint(cx + rx * math.cos(angle), cy + ry * math.sin(angle));
  if (full) {
    // Full ellipses start a new subpath, matching Path.addOval.
    final sp = PathSubpath([start], closed: true);
    subpaths.add(sp);
    for (var i = 1; i <= steps; i++) {
      angle = a0 + delta * (i / steps);
      sp.points.add(CanvasPoint(
          cx + rx * math.cos(angle), cy + ry * math.sin(angle)));
    }
    final first = sp.points.first;
    final last = sp.points.last;
    if ((first.x - last.x).abs() < 1e-9 &&
        (first.y - last.y).abs() < 1e-9) {
      sp.points.removeLast();
    }
    update(sp, start, start);
    return;
  }
  if (current == null) {
    final sp = PathSubpath([start]);
    subpaths.add(sp);
    update(sp, start, start);
  } else {
    final last = current.points.last;
    if ((last.x - start.x).abs() > 1e-12 ||
        (last.y - start.y).abs() > 1e-12) {
      current.points.add(start);
    }
    update(current, start, startPoint ?? current.points.first);
  }
  final sp = subpaths.last;
  for (var i = 1; i <= steps; i++) {
    angle = a0 + delta * (i / steps);
    pts.add(CanvasPoint(
        cx + rx * math.cos(angle), cy + ry * math.sin(angle)));
  }
  sp.points.addAll(pts);
  update(sp, pts.last, startPoint ?? sp.points.first);
}

/// Antialiased coverage mask (one float 0..1 per pixel).
class CoverageMask {
  final int width;
  final int height;
  final Float32List data;

  CoverageMask(this.width, this.height)
      : data = Float32List(math.max(0, width) * math.max(0, height));

  CoverageMask._(this.width, this.height, this.data);

  CoverageMask clone() =>
      CoverageMask._(width, height, Float32List.fromList(data));

  void clear() => data.fillRange(0, data.length, 0);

  double at(int x, int y) {
    if (x < 0 || y < 0 || x >= width || y >= height) return 0;
    return data[y * width + x];
  }

  bool get isEmpty {
    for (final v in data) {
      if (v > 0) return false;
    }
    return true;
  }

  /// Union of two coverage masks (used for stroke segment shapes).
  void maxWith(CoverageMask other) {
    final n = math.min(data.length, other.data.length);
    for (var i = 0; i < n; i++) {
      if (other.data[i] > data[i]) data[i] = other.data[i];
    }
  }

  /// Multiplies every pixel by another mask (clip intersection).
  void multiplyWith(CoverageMask other) {
    final n = math.min(data.length, other.data.length);
    for (var i = 0; i < n; i++) {
      data[i] *= other.data[i];
    }
  }

  void mapValues(double Function(double v) fn) {
    for (var i = 0; i < data.length; i++) {
      data[i] = fn(data[i]);
    }
  }
}

class _Edge {
  final double y0;
  final double x0;
  final double y1;
  final double x1;
  final int dir;

  _Edge(this.y0, this.x0, this.y1, this.x1, this.dir);

  double xAt(double y) => x0 + (y - y0) * (x1 - x0) / (y1 - y0);
}

class _Crossing {
  double x;
  int dir;
  _Crossing(this.x, this.dir);
}

void _addSpan(Float64List row, int width, double a, double b) {
  if (b <= a) return;
  var x0 = a < 0 ? 0.0 : a;
  var x1 = b > width ? width.toDouble() : b;
  if (x1 <= x0) return;
  final ia = x0.floor();
  final ib = x1.floor();
  if (ia == ib) {
    if (ia >= 0 && ia < width) row[ia] += x1 - x0;
    return;
  }
  if (ia >= 0 && ia < width) row[ia] += (ia + 1) - x0;
  final start = math.max(0, ia + 1);
  final end = math.min(width, ib);
  for (var x = start; x < end; x++) {
    row[x] += 1.0;
  }
  if (ib >= 0 && ib < width) row[ib] += x1 - ib;
}

/// Scanline fill of flattened subpaths with nonzero or even-odd winding.
///
/// Uses [samples] vertical sub-scanlines per pixel row and analytic horizontal
/// span coverage, giving antialiased edges at modest CPU cost.
CoverageMask rasterizePathFill(
  List<PathSubpath> subpaths,
  int width,
  int height, {
  bool evenOdd = false,
  int samples = 4,
}) {
  final mask = CoverageMask(width, height);
  if (width <= 0 || height <= 0 || subpaths.isEmpty) return mask;
  final edges = <_Edge>[];
  var minY = double.infinity;
  var maxY = -double.infinity;
  for (final sp in subpaths) {
    final pts = sp.points;
    if (pts.length < 2) continue;
    for (var i = 0; i < pts.length; i++) {
      final a = pts[i];
      final b = pts[(i + 1) % pts.length];
      if (a.x == b.x && a.y == b.y) continue;
      if (a.y == b.y) continue;
      double x0 = a.x, y0 = a.y, x1 = b.x, y1 = b.y;
      var dir = 1;
      if (y0 > y1) {
        final ty = y0;
        y0 = y1;
        y1 = ty;
        final tx = x0;
        x0 = x1;
        x1 = tx;
        dir = -1;
      }
      edges.add(_Edge(y0, x0, y1, x1, dir));
      if (y0 < minY) minY = y0;
      if (y1 > maxY) maxY = y1;
    }
  }
  if (edges.isEmpty || !minY.isFinite) return mask;
  final yStart = math.max(0, minY.floor());
  final yEnd = math.min(height, maxY.ceil());
  final subSamples = samples < 1 ? 1 : samples;
  final rowCov = Float64List(width);
  final crossings = <_Crossing>[];
  for (var y = yStart; y < yEnd; y++) {
    rowCov.fillRange(0, width, 0);
    for (var s = 0; s < subSamples; s++) {
      final sy = y + (s + 0.5) / subSamples;
      crossings.clear();
      for (final e in edges) {
        if (sy >= e.y0 && sy < e.y1) {
          crossings.add(_Crossing(e.xAt(sy), e.dir));
        }
      }
      if (crossings.length < 2) continue;
      crossings.sort((a, b) => a.x.compareTo(b.x));
      if (evenOdd) {
        var inside = false;
        var startX = 0.0;
        for (final c in crossings) {
          if (!inside) {
            startX = c.x;
            inside = true;
          } else {
            _addSpan(rowCov, width, startX, c.x);
            inside = false;
          }
        }
      } else {
        var winding = 0;
        var spanStart = 0.0;
        var haveStart = false;
        for (final c in crossings) {
          final prev = winding;
          winding += c.dir;
          if (prev == 0 && winding != 0) {
            spanStart = c.x;
            haveStart = true;
          } else if (prev != 0 && winding == 0 && haveStart) {
            _addSpan(rowCov, width, spanStart, c.x);
            haveStart = false;
          }
        }
      }
    }
    final inv = 1.0 / subSamples;
    for (var x = 0; x < width; x++) {
      final v = rowCov[x] * inv;
      if (v > 0) mask.data[y * width + x] = v > 1 ? 1.0 : v;
    }
  }
  return mask;
}

/// Convenience polygon fill (implicitly closed).
CoverageMask rasterizePolygonFill(
  List<CanvasPoint> points,
  int width,
  int height, {
  bool evenOdd = false,
  int samples = 4,
}) {
  return rasterizePathFill(
    [PathSubpath(points, closed: true)],
    width,
    height,
    evenOdd: evenOdd,
    samples: samples,
  );
}
