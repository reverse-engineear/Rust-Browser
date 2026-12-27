import 'dart:math' as math;

/// Straight-alpha RGBA color used by the CPU canvas rasterizer.
///
/// Components are stored as doubles in the 0..1 range so blending and gradient
/// interpolation keep fractional precision until a pixel is written.
class Rgba {
  final double r;
  final double g;
  final double b;
  final double a;

  const Rgba(this.r, this.g, this.b, [this.a = 1.0]);

  static const Rgba transparent = Rgba(0, 0, 0, 0);
  static const Rgba black = Rgba(0, 0, 0, 1);
  static const Rgba white = Rgba(1, 1, 1, 1);

  factory Rgba.fromBytes(int r, int g, int b, [int a = 255]) => Rgba(
        r.clamp(0, 255) / 255.0,
        g.clamp(0, 255) / 255.0,
        b.clamp(0, 255) / 255.0,
        a.clamp(0, 255) / 255.0,
      );

  factory Rgba.fromList(List<dynamic> values) {
    double v(int i, double fallback) {
      if (i >= values.length) return fallback;
      final raw = values[i];
      final n = raw is num ? raw.toDouble() : double.tryParse('$raw') ?? fallback;
      return n.clamp(0.0, 1.0);
    }

    return Rgba(v(0, 0), v(1, 0), v(2, 0), v(3, 1));
  }

  Rgba withAlpha(double alpha) =>
      Rgba(r, g, b, (a * alpha).clamp(0.0, 1.0));

  Rgba scaleAlpha(double alpha) =>
      Rgba(r, g, b, (a * alpha).clamp(0.0, 1.0));

  /// Returns a premultiplied copy `[r*a, g*a, b*a, a]`.
  List<double> premultiplied() => [r * a, g * a, b * a, a];

  int get red8 => (r * 255.0).round().clamp(0, 255);
  int get green8 => (g * 255.0).round().clamp(0, 255);
  int get blue8 => (b * 255.0).round().clamp(0, 255);
  int get alpha8 => (a * 255.0).round().clamp(0, 255);

  @override
  String toString() =>
      'Rgba(${red8}, ${green8}, ${blue8}, ${alpha8})';
}

double _clamp01(double v) => v.isNaN ? 0.0 : v.clamp(0.0, 1.0);

double _component(String raw) {
  final s = raw.trim();
  if (s.endsWith('%')) {
    final n = double.tryParse(s.substring(0, s.length - 1)) ?? 0;
    return (n * 2.55).clamp(0.0, 255.0) / 255.0;
  }
  final n = double.tryParse(s) ?? 0;
  return n.clamp(0.0, 255.0) / 255.0;
}

double _alphaComponent(String raw) {
  final s = raw.trim();
  if (s.endsWith('%')) {
    final n = double.tryParse(s.substring(0, s.length - 1)) ?? 100;
    return (n / 100.0).clamp(0.0, 1.0);
  }
  final n = double.tryParse(s) ?? 1;
  return n.clamp(0.0, 1.0);
}

Rgba _hslToRgb(double h, double s, double l, double a) {
  final hp = ((h % 360) + 360) % 360 / 60.0;
  final c = (1 - (2 * l - 1).abs()) * s;
  final x = c * (1 - ((hp % 2) - 1).abs());
  double r1 = 0, g1 = 0, b1 = 0;
  if (hp < 1) {
    r1 = c;
    g1 = x;
  } else if (hp < 2) {
    r1 = x;
    g1 = c;
  } else if (hp < 3) {
    g1 = c;
    b1 = x;
  } else if (hp < 4) {
    g1 = x;
    b1 = c;
  } else if (hp < 5) {
    r1 = x;
    b1 = c;
  } else {
    r1 = c;
    b1 = x;
  }
  final m = l - c / 2;
  return Rgba(
    _clamp01(r1 + m),
    _clamp01(g1 + m),
    _clamp01(b1 + m),
    _clamp01(a),
  );
}

/// Parses a CSS/Canvas color string or style payload into straight RGBA.
///
/// Mirrors the color grammar accepted by the Flutter shell painter and the
/// Rust Boa Canvas 2D prelude. Gradient/pattern maps collapse to their first
/// stop / fallback color when used as a plain color.
Rgba parseCanvasCssColor(
  Object? raw, {
  Rgba fallback = Rgba.black,
}) {
  if (raw == null) return fallback;
  if (raw is Rgba) return raw;
  if (raw is Map) {
    final type = '${raw['type'] ?? ''}'.toLowerCase();
    if (type == 'linear' || type == 'radial') {
      final stops = raw['stops'];
      if (stops is List && stops.isNotEmpty) {
        final first = stops.first;
        if (first is Map && first['color'] != null) {
          return parseCanvasCssColor(first['color'], fallback: fallback);
        }
      }
      return fallback;
    }
    if (raw['color'] != null) {
      return parseCanvasCssColor(raw['color'], fallback: fallback);
    }
    if (raw['fallback'] != null) {
      return parseCanvasCssColor(raw['fallback'], fallback: fallback);
    }
    return fallback;
  }
  var s = raw.toString().trim().toLowerCase();
  if (s.isEmpty || s == 'transparent') return Rgba.transparent;
  switch (s) {
    case 'black':
      return const Rgba(0, 0, 0, 1);
    case 'white':
      return const Rgba(1, 1, 1, 1);
    case 'red':
      return const Rgba(1, 0, 0, 1);
    case 'green':
      return Rgba.fromBytes(0, 128, 0);
    case 'lime':
      return const Rgba(0, 1, 0, 1);
    case 'blue':
      return const Rgba(0, 0, 1, 1);
    case 'yellow':
      return const Rgba(1, 1, 0, 1);
    case 'cyan':
    case 'aqua':
      return const Rgba(0, 1, 1, 1);
    case 'magenta':
    case 'fuchsia':
      return const Rgba(1, 0, 1, 1);
    case 'gray':
    case 'grey':
      return Rgba.fromBytes(128, 128, 128);
    case 'silver':
      return Rgba.fromBytes(192, 192, 192);
    case 'orange':
      return Rgba.fromBytes(255, 165, 0);
    case 'purple':
      return Rgba.fromBytes(128, 0, 128);
    case 'navy':
      return Rgba.fromBytes(0, 0, 128);
    case 'teal':
      return Rgba.fromBytes(0, 128, 128);
    case 'maroon':
      return Rgba.fromBytes(128, 0, 0);
    case 'olive':
      return Rgba.fromBytes(128, 128, 0);
    case 'pink':
      return Rgba.fromBytes(255, 192, 203);
    case 'brown':
      return Rgba.fromBytes(165, 42, 42);
  }
  if (s.startsWith('#')) {
    var h = s.substring(1);
    if (h.length == 3 || h.length == 4) {
      h = h.split('').map((c) => '$c$c').join();
    }
    if (h.length == 6) {
      final v = int.tryParse('ff$h', radix: 16);
      if (v == null) return fallback;
      return Rgba.fromBytes((v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff,
          (v >> 24) & 0xff);
    }
    if (h.length == 8) {
      final v = int.tryParse(h, radix: 16);
      if (v == null) return fallback;
      // Canvas/CSS 8-digit hex is #RRGGBBAA.
      return Rgba.fromBytes(
        (v >> 24) & 0xff,
        (v >> 16) & 0xff,
        (v >> 8) & 0xff,
        v & 0xff,
      );
    }
    return fallback;
  }
  final rgbMatch = RegExp(r'^rgba?\(([^)]+)\)$').firstMatch(s);
  if (rgbMatch != null) {
    final parts = rgbMatch.group(1)!.split(',').map((p) => p.trim()).toList();
    final r = parts.isNotEmpty ? _component(parts[0]) : 0.0;
    final g = parts.length > 1 ? _component(parts[1]) : 0.0;
    final b = parts.length > 2 ? _component(parts[2]) : 0.0;
    final a = parts.length > 3 ? _alphaComponent(parts[3]) : 1.0;
    return Rgba(r, g, b, a);
  }
  final hslMatch = RegExp(r'^hsla?\(([^)]+)\)$').firstMatch(s);
  if (hslMatch != null) {
    final parts = hslMatch.group(1)!.split(',').map((p) => p.trim()).toList();
    if (parts.length >= 3) {
      final h = double.tryParse(parts[0]) ?? 0;
      final sat =
          ((double.tryParse(parts[1].replaceAll('%', '')) ?? 0) / 100.0)
              .clamp(0.0, 1.0)
              .toDouble();
      final light =
          ((double.tryParse(parts[2].replaceAll('%', '')) ?? 0) / 100.0)
              .clamp(0.0, 1.0)
              .toDouble();
      final a = parts.length > 3 ? _alphaComponent(parts[3]) : 1.0;
      return _hslToRgb(h, sat, light, a);
    }
  }
  return fallback;
}

/// One gradient color stop.
class GradientStop {
  final double offset;
  final Rgba color;
  const GradientStop(this.offset, this.color);
}

/// Immutable linear/radial gradient definition sampled in user space.
///
/// Color interpolation happens in premultiplied-alpha space, matching browser
/// Canvas 2D gradient rendering.
class SoftwareGradient {
  final String type;
  final double x0;
  final double y0;
  final double x1;
  final double y1;
  final double r0;
  final double r1;
  final List<GradientStop> stops;

  const SoftwareGradient({
    required this.type,
    required this.x0,
    required this.y0,
    required this.x1,
    required this.y1,
    this.r0 = 0,
    this.r1 = 0,
    required this.stops,
  });

  static double _num(Object? v, [double fallback = 0]) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? fallback;
    return fallback;
  }

  static SoftwareGradient? tryParse(Map style) {
    final kind = '${style['type'] ?? ''}'.toLowerCase();
    if (kind != 'linear' && kind != 'radial') return null;
    final rawStops = style['stops'];
    if (rawStops is! List || rawStops.isEmpty) return null;
    final stops = <GradientStop>[];
    for (final raw in rawStops) {
      if (raw is Map) {
        final offset = _num(raw['offset']).clamp(0.0, 1.0).toDouble();
        final color = parseCanvasCssColor(raw['color']);
        stops.add(GradientStop(offset, color));
      } else {
        stops.add(GradientStop(0, parseCanvasCssColor(raw)));
      }
    }
    if (stops.isEmpty) return null;
    stops.sort((a, b) => a.offset.compareTo(b.offset));
    if (kind == 'radial') {
      return SoftwareGradient(
        type: kind,
        x0: _num(style['x0']),
        y0: _num(style['y0']),
        x1: _num(style['x1']),
        y1: _num(style['y1']),
        r0: _num(style['r0']).abs(),
        r1: _num(style['r1']).abs(),
        stops: List.unmodifiable(stops),
      );
    }
    return SoftwareGradient(
      type: kind,
      x0: _num(style['x0']),
      y0: _num(style['y0']),
      x1: _num(style['x1']),
      y1: _num(style['y1']),
      stops: List.unmodifiable(stops),
    );
  }

  Rgba _sampleStops(double t) {
    final clamped = _clamp01(t);
    if (stops.isEmpty) return Rgba.transparent;
    if (stops.length == 1) return stops.first.color;
    final first = stops.first;
    if (clamped <= first.offset) return first.color;
    final last = stops.last;
    if (clamped >= last.offset) return last.color;
    for (var i = 1; i < stops.length; i++) {
      final b = stops[i];
      if (clamped <= b.offset) {
        final a = stops[i - 1];
        final span = b.offset - a.offset;
        final f = span <= 1e-9 ? 1.0 : (clamped - a.offset) / span;
        // Interpolate in premultiplied space to avoid dark transparent fringes.
        final pa = a.color.premultiplied();
        final pb = b.color.premultiplied();
        final r = pa[0] + (pb[0] - pa[0]) * f;
        final g = pa[1] + (pb[1] - pa[1]) * f;
        final bl = pa[2] + (pb[2] - pa[2]) * f;
        final al = pa[3] + (pb[3] - pa[3]) * f;
        if (al <= 1e-9) return Rgba.transparent;
        return Rgba(
          _clamp01(r / al),
          _clamp01(g / al),
          _clamp01(bl / al),
          _clamp01(al),
        );
      }
    }
    return last.color;
  }

  double _radialT(double x, double y) {
    final dx = x1 - x0;
    final dy = y1 - y0;
    final dr = r1 - r0;
    final vx = x - x0;
    final vy = y - y0;
    final a = dx * dx + dy * dy - dr * dr;
    final b = -2.0 * (vx * dx + vy * dy + r0 * dr);
    final c = vx * vx + vy * vy - r0 * r0;
    if (a.abs() < 1e-12) {
      if (b.abs() < 1e-12) {
        if (r1 <= 1e-12) return 0.0;
        return math.sqrt(vx * vx + vy * vy) / r1;
      }
      return -c / b;
    }
    final disc = b * b - 4 * a * c;
    if (disc < 0) {
      // Outside the gradient cone: clamp to the nearer end.
      final d0 = (vx * vx + vy * vy).sqrt() - r0;
      final d1 =
          ((x - x1) * (x - x1) + (y - y1) * (y - y1)).sqrt() - r1;
      return d0.abs() <= d1.abs() ? 0.0 : 1.0;
    }
    final sd = disc.sqrt();
    final t1 = (-b - sd) / (2 * a);
    final t2 = (-b + sd) / (2 * a);
    final positive = <double>[];
    if (t1.isFinite && t1 >= 0) positive.add(t1);
    if (t2.isFinite && t2 >= 0) positive.add(t2);
    if (positive.isEmpty) {
      return t1.abs() <= t2.abs() ? t1 : t2;
    }
    positive.sort();
    return positive.first;
  }

  /// Samples the gradient at a user-space point, returning straight RGBA.
  Rgba sample(double x, double y) {
    if (type == 'radial') {
      if (r1 <= 1e-9 && r0 <= 1e-9) return stops.first.color;
      return _sampleStops(_radialT(x, y));
    }
    final dx = x1 - x0;
    final dy = y1 - y0;
    final len2 = dx * dx + dy * dy;
    if (len2 <= 1e-12) return stops.first.color;
    final t = ((x - x0) * dx + (y - y0) * dy) / len2;
    return _sampleStops(t);
  }
}

extension _Sqrt on double {
  double sqrt() => math.sqrt(this);
}
