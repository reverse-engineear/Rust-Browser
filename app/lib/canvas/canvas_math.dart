import 'dart:math' as math;
import 'dart:typed_data';

/// Immutable-ish 2D point used by the pure-Dart canvas rasterizer.
class CanvasPoint {
  final double x;
  final double y;

  const CanvasPoint(this.x, this.y);

  CanvasPoint operator +(CanvasPoint other) =>
      CanvasPoint(x + other.x, y + other.y);

  CanvasPoint operator -(CanvasPoint other) =>
      CanvasPoint(x - other.x, y - other.y);

  CanvasPoint operator *(double s) => CanvasPoint(x * s, y * s);

  double get length => math.sqrt(x * x + y * y);

  CanvasPoint get normalized {
    final l = length;
    if (l <= 1e-12) return const CanvasPoint(0, 0);
    return CanvasPoint(x / l, y / l);
  }

  @override
  String toString() => 'CanvasPoint($x, $y)';
}

/// Canvas 2D affine matrix `[a, b, c, d, e, f]`:
/// `x' = a*x + c*y + e`, `y' = b*x + d*y + f`.
List<double> identityMatrix() => [1.0, 0.0, 0.0, 1.0, 0.0, 0.0];

List<double> copyMatrix(List<double> m) => List<double>.of(m);

List<double> multiplyMatrix(List<double> m, List<double> n) => [
      m[0] * n[0] + m[2] * n[1],
      m[1] * n[0] + m[3] * n[1],
      m[0] * n[2] + m[2] * n[3],
      m[1] * n[2] + m[3] * n[3],
      m[0] * n[4] + m[2] * n[5] + m[4],
      m[1] * n[4] + m[3] * n[5] + m[5],
    ];

List<double>? invertMatrix(List<double> m) {
  final det = m[0] * m[3] - m[1] * m[2];
  if (det.abs() < 1e-12) return null;
  return [
    m[3] / det,
    -m[1] / det,
    -m[2] / det,
    m[0] / det,
    (m[2] * m[5] - m[3] * m[4]) / det,
    (m[1] * m[4] - m[0] * m[5]) / det,
  ];
}

bool isIdentityMatrix(List<double> m) =>
    (m[0] - 1).abs() < 1e-12 &&
    m[1].abs() < 1e-12 &&
    m[2].abs() < 1e-12 &&
    (m[3] - 1).abs() < 1e-12 &&
    m[4].abs() < 1e-12 &&
    m[5].abs() < 1e-12;

CanvasPoint transformMatrixPoint(List<double> m, double x, double y) =>
    CanvasPoint(m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5]);

CanvasPoint transformMatrixVector(List<double> m, double x, double y) =>
    CanvasPoint(m[0] * x + m[2] * y, m[1] * x + m[3] * y);

List<double> translationMatrix(double x, double y) =>
    [1.0, 0.0, 0.0, 1.0, x, y];

List<double> scaleMatrix(double sx, double sy) =>
    [sx, 0.0, 0.0, sy, 0.0, 0.0];

List<double> rotationMatrix(double radians) {
  final c = math.cos(radians);
  final s = math.sin(radians);
  return [c, s, -s, c, 0.0, 0.0];
}

double _num(Object? v, [double fallback = 0.0]) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? fallback;
  return fallback;
}

List<double>? parseCanvasMatrix(Object? raw) {
  if (raw is List && raw.length >= 6) {
    final out = <double>[];
    for (var i = 0; i < 6; i++) {
      final v = raw[i];
      out.add(v is num ? v.toDouble() : double.tryParse('$v') ?? 0.0);
    }
    return out;
  }
  if (raw is Map) {
    const keys = ['a', 'b', 'c', 'd', 'e', 'f'];
    if (keys.any((k) => raw.containsKey(k))) {
      return keys.map((k) => _num(raw[k])).toList();
    }
    const keys2 = ['m11', 'm12', 'm21', 'm22', 'm41', 'm42'];
    if (keys2.any((k) => raw.containsKey(k))) {
      return keys2.map((k) => _num(raw[k])).toList();
    }
  }
  return null;
}

/// Column-major 4x4 matrix used by `Canvas.transform` and WebGL uniforms.
Float64List matrixTo4x4(List<double> m) => Float64List.fromList([
      m[0], m[1], 0.0, 0.0,
      m[2], m[3], 0.0, 0.0,
      0.0, 0.0, 1.0, 0.0,
      m[4], m[5], 0.0, 1.0,
    ]);
