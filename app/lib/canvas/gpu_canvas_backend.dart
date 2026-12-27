import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'pixel_buffer.dart';

/// Asset key for the optional runtime shader used by [GpuCanvasBackend].
const String kGpuCanvasShaderAsset = 'shaders/canvas_quad.frag';

/// Loads a Flutter fragment program by asset key.
typedef GpuFragmentProgramLoader = Future<ui.FragmentProgram?> Function(
    String assetKey);

/// High-level vertex mesh handed to a [GpuCanvasDelegate].
///
/// Coordinates are canvas-space `x, y` pairs. [colors] are packed ARGB and
/// [textureCoordinates] are normalized `u, v` pairs.
class GpuVerticesSpec {
  final ui.VertexMode mode;
  final Float32List positions;
  final Int32List? colors;
  final Float32List? textureCoordinates;
  final Uint16List? indices;

  const GpuVerticesSpec({
    this.mode = ui.VertexMode.triangles,
    required this.positions,
    this.colors,
    this.textureCoordinates,
    this.indices,
  });

  int get vertexCount => positions.length ~/ 2;
}

/// Injectable GPU drawing delegate. Production code uses
/// [FlutterGpuCanvasDelegate]; tests inject a recording fake to inspect
/// generated drawVertices / ImageShader / drawImageRect calls.
abstract class GpuCanvasDelegate {
  const GpuCanvasDelegate();

  bool get isSupported => true;

  Future<ui.FragmentProgram?> loadFragmentProgram(String assetKey);

  ui.FragmentShader createFragmentShader(ui.FragmentProgram program);

  ui.Paint createPaint();

  ui.Shader createImageShader(
    ui.Image image,
    ui.TileMode tmx,
    ui.TileMode tmy,
    Float64List matrix4, {
    ui.FilterQuality? filterQuality,
  });

  void drawVertices(
    ui.Canvas canvas,
    GpuVerticesSpec vertices,
    ui.BlendMode blendMode,
    ui.Paint paint,
  );

  void drawImageRect(
    ui.Canvas canvas,
    ui.Image image,
    ui.Rect src,
    ui.Rect dst,
    ui.Paint paint,
  );

  void drawRect(ui.Canvas canvas, ui.Rect rect, ui.Paint paint);

  void drawPath(ui.Canvas canvas, ui.Path path, ui.Paint paint);
}

/// Default delegate that executes GPU primitives through dart:ui / Flutter's
/// Canvas (Skia or Impeller).
class FlutterGpuCanvasDelegate extends GpuCanvasDelegate {
  const FlutterGpuCanvasDelegate();

  @override
  Future<ui.FragmentProgram?> loadFragmentProgram(String assetKey) =>
      ui.FragmentProgram.fromAsset(assetKey);

  @override
  ui.FragmentShader createFragmentShader(ui.FragmentProgram program) =>
      program.fragmentShader();

  @override
  ui.Paint createPaint() => ui.Paint();

  @override
  ui.Shader createImageShader(
    ui.Image image,
    ui.TileMode tmx,
    ui.TileMode tmy,
    Float64List matrix4, {
    ui.FilterQuality? filterQuality,
  }) =>
      ui.ImageShader(
        image,
        tmx,
        tmy,
        matrix4,
        filterQuality: filterQuality,
      );

  @override
  void drawVertices(
    ui.Canvas canvas,
    GpuVerticesSpec vertices,
    ui.BlendMode blendMode,
    ui.Paint paint,
  ) {
    final v = ui.Vertices.raw(
      vertices.mode,
      vertices.positions,
      colors: vertices.colors,
      textureCoordinates: vertices.textureCoordinates,
      indices: vertices.indices,
    );
    canvas.drawVertices(v, blendMode, paint);
  }

  @override
  void drawImageRect(
    ui.Canvas canvas,
    ui.Image image,
    ui.Rect src,
    ui.Rect dst,
    ui.Paint paint,
  ) {
    canvas.drawImageRect(image, src, dst, paint);
  }

  @override
  void drawRect(ui.Canvas canvas, ui.Rect rect, ui.Paint paint) {
    canvas.drawRect(rect, paint);
  }

  @override
  void drawPath(ui.Canvas canvas, ui.Path path, ui.Paint paint) {
    canvas.drawPath(path, paint);
  }
}

/// Parses a Canvas/CSS blend/composite keyword into a Flutter [ui.BlendMode].
ui.BlendMode parseGpuBlendMode(String? raw) {
  switch ((raw ?? '').trim().toLowerCase()) {
    case 'source-in':
    case 'sourcein':
      return ui.BlendMode.srcIn;
    case 'source-out':
    case 'sourceout':
      return ui.BlendMode.srcOut;
    case 'source-atop':
    case 'sourceatop':
      return ui.BlendMode.srcATop;
    case 'destination-over':
    case 'destinationover':
      return ui.BlendMode.dstOver;
    case 'destination-in':
    case 'destinationin':
      return ui.BlendMode.dstIn;
    case 'destination-out':
    case 'destinationout':
    case 'erase':
      return ui.BlendMode.dstOut;
    case 'destination-atop':
    case 'destinationatop':
      return ui.BlendMode.dstATop;
    case 'lighter':
    case 'plus-lighter':
    case 'pluslighter':
    case 'add':
      return ui.BlendMode.plus;
    case 'copy':
      return ui.BlendMode.src;
    case 'xor':
      return ui.BlendMode.xor;
    case 'multiply':
      return ui.BlendMode.multiply;
    case 'screen':
      return ui.BlendMode.screen;
    case 'overlay':
      return ui.BlendMode.overlay;
    case 'darken':
      return ui.BlendMode.darken;
    case 'lighten':
      return ui.BlendMode.lighten;
    case 'color-dodge':
    case 'colordodge':
      return ui.BlendMode.colorDodge;
    case 'color-burn':
    case 'colorburn':
      return ui.BlendMode.colorBurn;
    case 'hard-light':
    case 'hardlight':
      return ui.BlendMode.hardLight;
    case 'soft-light':
    case 'softlight':
      return ui.BlendMode.softLight;
    case 'difference':
      return ui.BlendMode.difference;
    case 'exclusion':
      return ui.BlendMode.exclusion;
    case 'hue':
      return ui.BlendMode.hue;
    case 'saturation':
      return ui.BlendMode.saturation;
    case 'color':
      return ui.BlendMode.color;
    case 'luminosity':
      return ui.BlendMode.luminosity;
    case 'clear':
    case 'destination-clear':
      return ui.BlendMode.clear;
    case 'source-over':
    case 'sourceover':
    case 'normal':
    case '':
    default:
      return ui.BlendMode.srcOver;
  }
}

/// Maps a Canvas/CSS blend mode onto the integer blend code read by
/// `shaders/canvas_quad.frag` (0 normal, 1 multiply, 2 screen, 3 overlay,
/// 4 add/plus, 5 difference).
double gpuShaderBlendCode(ui.BlendMode mode) {
  switch (mode) {
    case ui.BlendMode.multiply:
      return 1.0;
    case ui.BlendMode.screen:
      return 2.0;
    case ui.BlendMode.overlay:
      return 3.0;
    case ui.BlendMode.plus:
      return 4.0;
    case ui.BlendMode.difference:
      return 5.0;
    default:
      return 0.0;
  }
}

int _channel(ui.Color c) => (c.a * 255.0).round().clamp(0, 255);

/// Packs a [ui.Color] into ARGB for [ui.Vertices.raw].
int gpuPackArgb(ui.Color color) {
  final a = (color.a * 255.0).round().clamp(0, 255);
  final r = (color.r * 255.0).round().clamp(0, 255);
  final g = (color.g * 255.0).round().clamp(0, 255);
  final b = (color.b * 255.0).round().clamp(0, 255);
  return (a << 24) | (r << 16) | (g << 8) | b;
}

ui.Color _scaleColorAlpha(ui.Color c, double alpha) =>
    c.withValues(alpha: (c.a * alpha).clamp(0.0, 1.0));

// Keep the analyzer from flagging the small helper as unused if platform
// channels change; also documents 8-bit channel clamping.
int gpuAlpha8(ui.Color color) => _channel(color);

ui.Color _parseGpuColor(Object? raw, {ui.Color fallback = const ui.Color(0xFF000000)}) {
  if (raw == null) return fallback;
  if (raw is ui.Color) return raw;
  if (raw is Map) {
    if (raw['color'] != null) return _parseGpuColor(raw['color'], fallback: fallback);
    if (raw['fallback'] != null) return _parseGpuColor(raw['fallback'], fallback: fallback);
    if (raw['stops'] is List && (raw['stops'] as List).isNotEmpty) {
      final first = (raw['stops'] as List).first;
      if (first is Map && first['color'] != null) {
        return _parseGpuColor(first['color'], fallback: fallback);
      }
    }
    return fallback;
  }
  var s = raw.toString().trim().toLowerCase();
  if (s.isEmpty || s == 'transparent') return const ui.Color(0x00000000);
  switch (s) {
    case 'black':
      return const ui.Color(0xFF000000);
    case 'white':
      return const ui.Color(0xFFFFFFFF);
    case 'red':
      return const ui.Color(0xFFFF0000);
    case 'green':
      return const ui.Color(0xFF008000);
    case 'lime':
      return const ui.Color(0xFF00FF00);
    case 'blue':
      return const ui.Color(0xFF0000FF);
    case 'yellow':
      return const ui.Color(0xFFFFFF00);
    case 'cyan':
    case 'aqua':
      return const ui.Color(0xFF00FFFF);
    case 'magenta':
    case 'fuchsia':
      return const ui.Color(0xFFFF00FF);
    case 'gray':
    case 'grey':
      return const ui.Color(0xFF808080);
    case 'orange':
      return const ui.Color(0xFFFFA500);
    case 'purple':
      return const ui.Color(0xFF800080);
    case 'navy':
      return const ui.Color(0xFF000080);
  }
  if (s.startsWith('#')) {
    var h = s.substring(1);
    if (h.length == 3 || h.length == 4) {
      h = h.split('').map((c) => '$c$c').join();
    }
    if (h.length == 6) {
      final v = int.tryParse('ff$h', radix: 16);
      return v == null ? fallback : ui.Color(v);
    }
    if (h.length == 8) {
      // Canvas/CSS #RRGGBBAA.
      final v = int.tryParse(h, radix: 16);
      if (v == null) return fallback;
      final r = (v >> 24) & 0xff;
      final g = (v >> 16) & 0xff;
      final b = (v >> 8) & 0xff;
      final a = v & 0xff;
      return ui.Color.fromARGB(a, r, g, b);
    }
    return fallback;
  }
  final rgb = RegExp(r'^rgba?\(([^)]+)\)$').firstMatch(s);
  if (rgb != null) {
    final parts = rgb.group(1)!.split(',').map((p) => p.trim()).toList();
    int comp(String p) {
      if (p.endsWith('%')) {
        final n = double.tryParse(p.substring(0, p.length - 1)) ?? 0;
        return (n * 2.55).round().clamp(0, 255);
      }
      final n = double.tryParse(p) ?? 0;
      return n.round().clamp(0, 255);
    }

    final r = parts.isNotEmpty ? comp(parts[0]) : 0;
    final g = parts.length > 1 ? comp(parts[1]) : 0;
    final b = parts.length > 2 ? comp(parts[2]) : 0;
    var a = 255;
    if (parts.length > 3) {
      final p = parts[3];
      final v = p.endsWith('%')
          ? (double.tryParse(p.substring(0, p.length - 1)) ?? 100) / 100
          : (double.tryParse(p) ?? 1);
      a = (v.clamp(0.0, 1.0) * 255).round();
    }
    return ui.Color.fromARGB(a, r, g, b);
  }
  return fallback;
}

double _d(Object? v, [double fallback = 0.0]) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? fallback;
  return fallback;
}

/// Gradient descriptor shared by the shader and native Flutter gradient paths.
class GpuGradientMapping {
  final String kind; // 'linear' | 'radial'
  final double x0;
  final double y0;
  final double x1;
  final double y1;
  final double r0;
  final double r1;
  final List<ui.Color> colors;
  final List<double> stops;
  final double opacity;

  const GpuGradientMapping({
    required this.kind,
    required this.x0,
    required this.y0,
    required this.x1,
    required this.y1,
    this.r0 = 0.0,
    this.r1 = 0.0,
    required this.colors,
    required this.stops,
    this.opacity = 1.0,
  });

  bool get isRadial => kind == 'radial';
  bool get fitsShaderStops => colors.isNotEmpty && colors.length <= 4;

  /// Four-stop padded shader uniform values for a quad at [rect].
  Map<String, List<double>> shaderUniforms(ui.Rect rect) {
    var c = colors;
    var s = stops;
    if (c.isEmpty) {
      c = const [ui.Color(0x00000000), ui.Color(0x00000000)];
      s = const [0.0, 1.0];
    }
    if (c.length == 1) {
      c = [c.first, c.first];
      s = [0.0, 1.0];
    }
    if (c.length > 4) {
      c = c.sublist(0, 4);
      s = s.sublist(0, 4);
    }
    final paddedColors = List<ui.Color>.of(c);
    final paddedStops = List<double>.of(s);
    while (paddedColors.length < 4) {
      paddedColors.add(paddedColors.last);
      paddedStops.add(paddedStops.isNotEmpty ? paddedStops.last : 1.0);
    }
    while (paddedStops.length < 4) {
      paddedStops.add(1.0);
    }
    List<double> rgba(ui.Color color) =>
        [color.r, color.g, color.b, color.a];
    return {
      'u_rect': [rect.left, rect.top, rect.width, rect.height],
      'u_geom0': [x0 - rect.left, y0 - rect.top, x1 - rect.left, y1 - rect.top],
      'u_geom1': [r0, r1, opacity, isRadial ? 1.0 : 0.0],
      'u_stops': paddedStops.take(4).toList(),
      'u_c0': rgba(paddedColors[0]),
      'u_c1': rgba(paddedColors[1]),
      'u_c2': rgba(paddedColors[2]),
      'u_c3': rgba(paddedColors[3]),
    };
  }
}

/// Parses a Canvas gradient style map into a [GpuGradientMapping].
///
/// Colors are sorted by offset and alpha-scaled by [alpha]. Returns null for
/// missing stops or degenerate radial gradients.
GpuGradientMapping? mapGpuGradient(
  Map style, {
  double alpha = 1.0,
  ui.Color Function(Object? raw)? parseColor,
}) {
  final rawStops = style['stops'];
  if (rawStops is! List || rawStops.isEmpty) return null;
  final entries = rawStops.whereType<Map>().toList();
  if (entries.isEmpty) return null;
  entries.sort((a, b) => _d(a['offset']).compareTo(_d(b['offset'])));
  final parse = parseColor ?? _parseGpuColor;
  final colors = <ui.Color>[];
  final stops = <double>[];
  for (final s in entries) {
    final c = parse(s['color']);
    colors.add(_scaleColorAlpha(c, alpha.clamp(0.0, 1.0)));
    final o = _d(s['offset']).clamp(0.0, 1.0).toDouble();
    stops.add(stops.isNotEmpty && o < stops.last ? stops.last : o);
  }
  if (colors.length == 1) {
    colors.add(colors.first);
    stops.add(1.0);
  }
  final type = '${style['type'] ?? 'linear'}'.toLowerCase();
  if (type == 'radial') {
    final x0 = _d(style['x0']);
    final y0 = _d(style['y0']);
    final r0 = _d(style['r0']).abs();
    final x1 = _d(style['x1']);
    final y1 = _d(style['y1']);
    final r1 = _d(style['r1']).abs();
    if (r1 <= 0) return null;
    return GpuGradientMapping(
      kind: 'radial',
      x0: x0,
      y0: y0,
      x1: x1,
      y1: y1,
      r0: math.min(r0, r1),
      r1: r1,
      colors: colors,
      stops: stops,
    );
  }
  final x0 = _d(style['x0']);
  final y0 = _d(style['y0']);
  final x1 = _d(style['x1']);
  final y1 = _d(style['y1']);
  if (x0 == x1 && y0 == y1) return null;
  return GpuGradientMapping(
    kind: 'linear',
    x0: x0,
    y0: y0,
    x1: x1,
    y1: y1,
    colors: colors,
    stops: stops,
  );
}

/// Image filter parameters mapped onto both the custom fragment shader and
/// Flutter [ui.ColorFilter]/[ui.ImageFilter] fallbacks.
class GpuImageFilterSpec {
  final double brightness;
  final double contrast;
  final double saturation;
  final double opacity;
  final double grayscale;
  final double invert;
  final double sepia;
  final double blur;

  const GpuImageFilterSpec({
    this.brightness = 1.0,
    this.contrast = 1.0,
    this.saturation = 1.0,
    this.opacity = 1.0,
    this.grayscale = 0.0,
    this.invert = 0.0,
    this.sepia = 0.0,
    this.blur = 0.0,
  });

  static const GpuImageFilterSpec identity = GpuImageFilterSpec();

  double get blurSigma => blur * 0.5;
  double get effectiveSaturation =>
      saturation * (1.0 - grayscale.clamp(0.0, 1.0));

  bool get hasColorFilter =>
      (brightness - 1.0).abs() > 1e-6 ||
      (contrast - 1.0).abs() > 1e-6 ||
      (effectiveSaturation - 1.0).abs() > 1e-6 ||
      (opacity - 1.0).abs() > 1e-6 ||
      invert.abs() > 1e-6 ||
      sepia.abs() > 1e-6;

  bool get hasBlur => blur > 0.001;

  bool get isIdentity => !hasColorFilter && !hasBlur;

  /// Row-major 4x5 color matrix for [ui.ColorFilter.matrix].
  ///
  /// Applies brightness/contrast, saturation/grayscale, invert, sepia and
  /// alpha opacity in a single matrix. [opacityMultiplier] is folded into the
  /// alpha row (used for command/image opacity).
  List<double> toColorMatrix({double opacityMultiplier = 1.0}) {
    List<double> identity = [
      1, 0, 0, 0, 0,
      0, 1, 0, 0, 0,
      0, 0, 1, 0, 0,
      0, 0, 0, 1, 0,
    ];
    List<double> mul(List<double> a, List<double> b) {
      // Returns a(b(color)).
      final out = List<double>.filled(20, 0.0);
      for (var row = 0; row < 4; row++) {
        for (var col = 0; col < 5; col++) {
          var v = 0.0;
          for (var k = 0; k < 4; k++) {
            v += a[row * 5 + k] * b[k * 5 + col];
          }
          if (col == 4) v += a[row * 5 + 4];
          out[row * 5 + col] = v;
        }
      }
      return out;
    }

    // Saturation/grayscale.
    final sat = effectiveSaturation;
    const lr = 0.2126, lg = 0.7152, lb = 0.0722;
    final satM = <double>[
      lr * (1 - sat) + sat, lg * (1 - sat), lb * (1 - sat), 0, 0,
      lr * (1 - sat), lg * (1 - sat) + sat, lb * (1 - sat), 0, 0,
      lr * (1 - sat), lg * (1 - sat), lb * (1 - sat) + sat, 0, 0,
      0, 0, 0, 1, 0,
    ];
    var m = mul(satM, identity);

    // Brightness then contrast around 0.5.
    final scale = brightness * contrast;
    final offset = 255.0 * 0.5 * (1.0 - contrast);
    final bc = <double>[
      scale, 0, 0, 0, offset,
      0, scale, 0, 0, offset,
      0, 0, scale, 0, offset,
      0, 0, 0, 1, 0,
    ];
    m = mul(bc, m);

    if (invert.abs() > 1e-6) {
      final inv = invert.clamp(0.0, 1.0);
      final s = 1.0 - 2.0 * inv;
      final t = 255.0 * inv;
      final invM = <double>[
        s, 0, 0, 0, t,
        0, s, 0, 0, t,
        0, 0, s, 0, t,
        0, 0, 0, 1, 0,
      ];
      m = mul(invM, m);
    }

    if (sepia.abs() > 1e-6) {
      final k = sepia.clamp(0.0, 1.0);
      List<double> mixRow(List<double> sepiaRow, int identityIndex) => [
            (1 - k) * (identityIndex == 0 ? 1.0 : 0.0) + k * sepiaRow[0],
            (1 - k) * (identityIndex == 1 ? 1.0 : 0.0) + k * sepiaRow[1],
            (1 - k) * (identityIndex == 2 ? 1.0 : 0.0) + k * sepiaRow[2],
            0,
            0,
          ];
      final sepiaM = <double>[
        ...mixRow([0.393, 0.769, 0.189], 0),
        ...mixRow([0.349, 0.686, 0.168], 1),
        ...mixRow([0.272, 0.534, 0.131], 2),
        0, 0, 0, 1, 0,
      ];
      m = mul(sepiaM, m);
    }

    final alphaScale = (opacity * opacityMultiplier).clamp(0.0, 1.0).toDouble();
    if ((alphaScale - 1.0).abs() > 1e-6) {
      final aM = <double>[
        1, 0, 0, 0, 0,
        0, 1, 0, 0, 0,
        0, 0, 1, 0, 0,
        0, 0, 0, alphaScale, 0,
      ];
      m = mul(aM, m);
    }
    return m;
  }

  ui.ColorFilter? toColorFilter({double opacityMultiplier = 1.0}) {
    if (!hasColorFilter && (opacityMultiplier - 1.0).abs() <= 1e-6) {
      return null;
    }
    return ui.ColorFilter.matrix(
        toColorMatrix(opacityMultiplier: opacityMultiplier));
  }

  Map<String, double> toShaderUniforms({double opacityMultiplier = 1.0}) => {
        'brightness': brightness,
        'contrast': contrast,
        'saturation': effectiveSaturation,
        'opacity': (opacity * opacityMultiplier).clamp(0.0, 1.0),
        'blur': blurSigma,
      };
}

double _parseFilterNumber(String raw, double fallback) {
  final s = raw.trim();
  final m = RegExp(r'^[-+]?[0-9]*\.?[0-9]+').firstMatch(s);
  if (m == null) return fallback;
  final n = double.tryParse(m.group(0)!);
  if (n == null) return fallback;
  final lower = s.toLowerCase();
  if (lower.contains('%')) return n / 100.0;
  return n;
}

/// Parses CSS `filter` strings or canvas filter maps.
///
/// Supports brightness, contrast, saturate/saturation, opacity, grayscale,
/// invert, sepia and blur (px). Unknown functions are ignored.
GpuImageFilterSpec mapGpuImageFilter(Object? raw) {
  var brightness = 1.0;
  var contrast = 1.0;
  var saturation = 1.0;
  var opacity = 1.0;
  var grayscale = 0.0;
  var invert = 0.0;
  var sepia = 0.0;
  var blur = 0.0;

  void applyName(String name, Object? value) {
    final d = value is num ? value.toDouble() : _parseFilterNumber('${value ?? ''}', 1.0);
    switch (name.toLowerCase()) {
      case 'brightness':
        brightness = d < 0 ? 0 : d;
        break;
      case 'contrast':
        contrast = d < 0 ? 0 : d;
        break;
      case 'saturate':
      case 'saturation':
        saturation = d < 0 ? 0 : d;
        break;
      case 'opacity':
        opacity = d.clamp(0.0, 1.0).toDouble();
        break;
      case 'grayscale':
      case 'greyscale':
        grayscale = d.clamp(0.0, 1.0).toDouble();
        break;
      case 'invert':
        invert = d.clamp(0.0, 1.0).toDouble();
        break;
      case 'sepia':
        sepia = d.clamp(0.0, 1.0).toDouble();
        break;
      case 'blur':
        blur = d < 0 ? 0 : d;
        break;
    }
  }

  if (raw is Map) {
    for (final entry in raw.entries) {
      applyName('${entry.key}', entry.value);
    }
  } else if (raw is String) {
    final re = RegExp(r'([a-zA-Z-]+)\s*\(([^)]*)\)');
    for (final m in re.allMatches(raw)) {
      final name = m.group(1)!;
      final arg = m.group(2)!.trim();
      applyName(name, _parseFilterNumber(arg, 1.0));
    }
  } else if (raw is num) {
    applyName('opacity', raw);
  }

  return GpuImageFilterSpec(
    brightness: brightness,
    contrast: contrast,
    saturation: saturation,
    opacity: opacity,
    grayscale: grayscale,
    invert: invert,
    sepia: sepia,
    blur: blur,
  );
}

/// Optional Flutter GPU canvas backend.
///
/// Availability is discovered by [probe], which calls
/// [ui.FragmentProgram.fromAsset] inside a guarded try/catch (and lets tests
/// inject a fake loader/delegate). When the shader asset cannot be loaded the
/// returned backend reports `available == false` and carries a
/// [fallbackReason]; callers fall back to the existing software rasterizer or
/// native Flutter painter path.
class GpuCanvasBackend {
  final GpuCanvasDelegate delegate;
  final ui.FragmentProgram? fragmentProgram;
  final String shaderAsset;
  final String? fallbackReason;
  final bool gpuEnabled;

  GpuCanvasBackend({
    GpuCanvasDelegate? delegate,
    this.fragmentProgram,
    this.shaderAsset = kGpuCanvasShaderAsset,
    this.fallbackReason,
    bool? gpuEnabled,
  })  : delegate = delegate ?? const FlutterGpuCanvasDelegate(),
        gpuEnabled = gpuEnabled ?? true;

  /// Creates an unavailable backend that will make callers use software.
  factory GpuCanvasBackend.software({
    String reason = 'GPU canvas unavailable',
    GpuCanvasDelegate? delegate,
  }) =>
      GpuCanvasBackend(
        delegate: delegate,
        fallbackReason: reason,
        gpuEnabled: false,
      );

  /// Whether the GPU path is usable. False after a failed [probe].
  bool get available => gpuEnabled && delegate.isSupported;

  /// True when the custom `shaders/canvas_quad.frag` program is loaded.
  bool get hasFragmentShader => available && fragmentProgram != null;

  /// Short diagnostic name for logs/tests.
  String get backendName {
    if (!available) return 'software';
    return hasFragmentShader ? 'flutter-gpu-shader' : 'flutter-gpu';
  }

  /// Probes shader availability; never throws.
  ///
  /// [programLoader] or [delegate].loadFragmentProgram is invoked inside a
  /// try/catch. On failure (missing asset, headless test environment, shader
  /// compilation error) an unavailable backend is returned and [logger] is
  /// called with the diagnostic.
  static Future<GpuCanvasBackend> probe({
    GpuCanvasDelegate? delegate,
    String shaderAsset = kGpuCanvasShaderAsset,
    GpuFragmentProgramLoader? programLoader,
    void Function(String message)? logger,
  }) async {
    final del = delegate ?? const FlutterGpuCanvasDelegate();
    if (!del.isSupported) {
      final reason = 'GPU canvas delegate is not supported on this platform';
      logger?.call(reason);
      return GpuCanvasBackend(
        delegate: del,
        shaderAsset: shaderAsset,
        fallbackReason: reason,
        gpuEnabled: false,
      );
    }
    try {
      final loader = programLoader ?? del.loadFragmentProgram;
      final program = await loader(shaderAsset);
      if (program == null) {
        final reason = 'GPU shader asset "$shaderAsset" returned null';
        logger?.call(reason);
        return GpuCanvasBackend(
          delegate: del,
          shaderAsset: shaderAsset,
          fallbackReason: reason,
          gpuEnabled: false,
        );
      }
      return GpuCanvasBackend(
        delegate: del,
        fragmentProgram: program,
        shaderAsset: shaderAsset,
      );
    } catch (e) {
      final reason = 'GPU shader "$shaderAsset" unavailable: $e';
      logger?.call(reason);
      return GpuCanvasBackend(
        delegate: del,
        shaderAsset: shaderAsset,
        fallbackReason: reason,
        gpuEnabled: false,
      );
    }
  }

  ui.Paint newPaint() => delegate.createPaint();

  GpuVerticesSpec rectVertices(ui.Rect rect) {
    final l = rect.left, t = rect.top, r = rect.right, b = rect.bottom;
    return GpuVerticesSpec(
      mode: ui.VertexMode.triangles,
      positions: Float32List.fromList([l, t, r, t, r, b, l, b]),
      indices: Uint16List.fromList([0, 1, 2, 0, 2, 3]),
    );
  }

  ui.Shader createImageShader(
    ui.Image image, {
    ui.TileMode tmx = ui.TileMode.clamp,
    ui.TileMode tmy = ui.TileMode.clamp,
    Float64List? matrix4,
    ui.FilterQuality filterQuality = ui.FilterQuality.medium,
  }) {
    final m = matrix4 ??
        Float64List.fromList([
          1, 0, 0, 0,
          0, 1, 0, 0,
          0, 0, 1, 0,
          0, 0, 0, 1,
        ]);
    return delegate.createImageShader(
      image,
      tmx,
      tmy,
      m,
      filterQuality: filterQuality,
    );
  }

  /// Builds the custom gradient [ui.FragmentShader], or null when shader
  /// support is unavailable or the gradient has more than four stops.
  ui.FragmentShader? createGradientShader(
    ui.Rect rect,
    GpuGradientMapping mapping, {
    ui.Image? samplerImage,
  }) {
    final program = fragmentProgram;
    if (!available || program == null || !mapping.fitsShaderStops) {
      return null;
    }
    ui.FragmentShader? shader;
    try {
      shader = delegate.createFragmentShader(program);
      final u = mapping.shaderUniforms(rect);
      void vec4(String name, List<double> v) =>
          shader!.getUniformVec4(name).set(v[0], v[1], v[2], v[3]);
      vec4('u_rect', u['u_rect']!);
      vec4('u_geom0', u['u_geom0']!);
      vec4('u_geom1', u['u_geom1']!);
      vec4('u_stops', u['u_stops']!);
      vec4('u_c0', u['u_c0']!);
      vec4('u_c1', u['u_c1']!);
      vec4('u_c2', u['u_c2']!);
      vec4('u_c3', u['u_c3']!);
      vec4('u_tint', const [0, 0, 0, 0]);
      vec4('u_filter', const [1, 1, 1, 1]);
      vec4('u_tex', const [0, 0, 0, 0]);
      final sampler = samplerImage ?? _dummyWhiteImage();
      if (sampler != null) {
        shader.setImageSampler(0, sampler, filterQuality: ui.FilterQuality.none);
      }
      return shader;
    } catch (_) {
      try {
        shader?.dispose();
      } catch (_) {}
      return null;
    }
  }

  static ui.Image? _whiteImage;
  static ui.Image? _dummyWhiteImage() {
    if (_whiteImage != null) return _whiteImage;
    try {
      final img = uiImageFromPixelBuffer(
        PixelBuffer.fromRgba(1, 1, const [255, 255, 255, 255]),
      );
      _whiteImage = img;
      return img;
    } catch (_) {
      return null;
    }
  }

  /// Paints a gradient-filled rectangle using the custom shader quad when
  /// available, or Flutter's native GPU [ui.Gradient] through the delegate.
  /// Returns false when this backend is unavailable so callers can fall back.
  bool paintGradientRect(
    ui.Canvas canvas,
    ui.Rect rect,
    Map style, {
    double alpha = 1.0,
    ui.BlendMode blendMode = ui.BlendMode.srcOver,
    ui.Color Function(Object? raw)? parseColor,
    ui.Image? samplerImage,
  }) {
    if (!available) return false;
    if (rect.width <= 0 || rect.height <= 0) return true;
    final mapping = mapGpuGradient(
      style,
      alpha: alpha,
      parseColor: parseColor,
    );
    if (mapping == null) return false;

    if (hasFragmentShader && mapping.fitsShaderStops) {
      final shader = createGradientShader(rect, mapping,
          samplerImage: samplerImage);
      if (shader != null) {
        final paint = newPaint()
          ..shader = shader
          ..blendMode = blendMode;
        delegate.drawVertices(canvas, rectVertices(rect), blendMode, paint);
        return true;
      }
    }

    ui.Shader? native;
    try {
      if (mapping.isRadial) {
        native = ui.Gradient.radial(
          ui.Offset(mapping.x1, mapping.y1),
          mapping.r1,
          mapping.colors,
          mapping.stops,
        );
      } else {
        native = ui.Gradient.linear(
          ui.Offset(mapping.x0, mapping.y0),
          ui.Offset(mapping.x1, mapping.y1),
          mapping.colors,
          mapping.stops,
        );
      }
    } catch (_) {
      native = null;
    }
    if (native == null) return false;
    final paint = newPaint()
      ..shader = native
      ..blendMode = blendMode;
    delegate.drawRect(canvas, rect, paint);
    return true;
  }

  ui.FragmentShader? _createImageFilterShader(
    ui.Rect dst,
    ui.Image image,
    GpuImageFilterSpec filter, {
    double opacity = 1.0,
    double blendCode = 0.0,
    ui.Color? tint,
  }) {
    final program = fragmentProgram;
    if (!available || program == null) return null;
    // The lightweight shader implements brightness/contrast/saturation/blur;
    // invert/sepia use the exact ColorFilter.matrix path below instead.
    if (filter.invert.abs() > 1e-6 || filter.sepia.abs() > 1e-6) return null;
    ui.FragmentShader? shader;
    try {
      shader = delegate.createFragmentShader(program);
      final u = filter.toShaderUniforms(opacityMultiplier: opacity);
      void vec4(String name, List<double> v) =>
          shader!.getUniformVec4(name).set(v[0], v[1], v[2], v[3]);
      vec4('u_rect', [dst.left, dst.top, dst.width, dst.height]);
      vec4('u_geom0', const [0, 0, 1, 0]);
      vec4('u_geom1', const [0, 1, 1, 3]);
      vec4('u_stops', const [0, 1, 1, 1]);
      final t = tint ?? const ui.Color(0x00000000);
      vec4('u_tint', [t.r, t.g, t.b, t.a]);
      vec4('u_c0', const [0, 0, 0, 0]);
      vec4('u_c1', const [0, 0, 0, 0]);
      vec4('u_c2', const [0, 0, 0, 0]);
      vec4('u_c3', const [0, 0, 0, 0]);
      vec4('u_filter', [
        u['brightness']!,
        u['contrast']!,
        u['saturation']!,
        u['opacity']!,
      ]);
      vec4('u_tex', [
        1.0 / math.max(1, image.width),
        1.0 / math.max(1, image.height),
        u['blur']!,
        blendCode,
      ]);
      shader.setImageSampler(
        0,
        image,
        filterQuality: filter.hasBlur
            ? ui.FilterQuality.medium
            : ui.FilterQuality.medium,
      );
      return shader;
    } catch (_) {
      try {
        shader?.dispose();
      } catch (_) {}
      return null;
    }
  }

  /// Draws a filtered image. Uses the custom fragment shader for full-image
  /// quads when available (approximate blur + brightness/contrast/saturation +
  /// mix/blend), otherwise `drawImageRect` with [ui.ColorFilter.matrix] and
  /// [ui.ImageFilter.blur].
  bool paintFilteredImage(
    ui.Canvas canvas,
    ui.Image image,
    ui.Rect dst, {
    ui.Rect? src,
    GpuImageFilterSpec filter = GpuImageFilterSpec.identity,
    double opacity = 1.0,
    ui.BlendMode blendMode = ui.BlendMode.srcOver,
    ui.FilterQuality filterQuality = ui.FilterQuality.medium,
    ui.Color? tint,
    double blendCode = 0.0,
  }) {
    if (!available) return false;
    if (dst.width <= 0 || dst.height <= 0 || image.width <= 0 || image.height <= 0) {
      return true;
    }
    final srcRect = src ?? ui.Rect.fromLTWH(
        0, 0, image.width.toDouble(), image.height.toDouble());
    final fullImage = srcRect.left <= 0 &&
        srcRect.top <= 0 &&
        srcRect.right >= image.width &&
        srcRect.bottom >= image.height;

    if (fullImage && hasFragmentShader && !filter.isIdentity) {
      final shader = _createImageFilterShader(
        dst,
        image,
        filter,
        opacity: opacity,
        blendCode: blendCode,
        tint: tint,
      );
      if (shader != null) {
        final paint = newPaint()
          ..shader = shader
          ..blendMode = blendMode;
        final verts = GpuVerticesSpec(
          mode: ui.VertexMode.triangles,
          positions: Float32List.fromList([
            dst.left, dst.top,
            dst.right, dst.top,
            dst.right, dst.bottom,
            dst.left, dst.bottom,
          ]),
          textureCoordinates: Float32List.fromList([
            0, 0, 1, 0, 1, 1, 0, 1,
          ]),
          indices: Uint16List.fromList([0, 1, 2, 0, 2, 3]),
        );
        delegate.drawVertices(canvas, verts, blendMode, paint);
        return true;
      }
    }

    final paint = newPaint()
      ..blendMode = blendMode
      ..filterQuality = filterQuality;
    final cf = filter.toColorFilter(opacityMultiplier: opacity);
    if (cf != null) paint.colorFilter = cf;
    if (filter.hasBlur) {
      final sigma = math.max(0.01, filter.blurSigma);
      paint.imageFilter = ui.ImageFilter.blur(
        sigmaX: sigma,
        sigmaY: sigma,
        tileMode: ui.TileMode.clamp,
      );
    }
    delegate.drawImageRect(canvas, image, srcRect, dst, paint);
    return true;
  }

  /// Draws a textured triangle mesh using an [ui.ImageShader] (repeat/clamp
  /// mappings) and Canvas drawVertices via the delegate.
  bool drawTexturedVertices(
    ui.Canvas canvas,
    GpuVerticesSpec vertices, {
    required ui.Image image,
    ui.TileMode tmx = ui.TileMode.clamp,
    ui.TileMode tmy = ui.TileMode.clamp,
    ui.BlendMode blendMode = ui.BlendMode.srcOver,
    ui.FilterQuality filterQuality = ui.FilterQuality.medium,
    ui.Color? tint,
  }) {
    if (!available) return false;
    ui.Shader? shader;
    try {
      shader = createImageShader(
        image,
        tmx: tmx,
        tmy: tmy,
        filterQuality: filterQuality,
      );
    } catch (_) {
      shader = null;
    }
    if (shader == null) return false;
    final paint = newPaint()
      ..shader = shader
      ..filterQuality = filterQuality
      ..blendMode = blendMode;
    if (tint != null) {
      paint.colorFilter = ui.ColorFilter.mode(tint, ui.BlendMode.modulate);
    }
    delegate.drawVertices(canvas, vertices, blendMode, paint);
    return true;
  }

  /// Draws flat-shaded or per-vertex-colored triangles via drawVertices.
  void drawColoredVertices(
    ui.Canvas canvas,
    GpuVerticesSpec vertices, {
    ui.Color? color,
    ui.BlendMode blendMode = ui.BlendMode.srcOver,
    ui.Shader? shader,
  }) {
    final paint = newPaint()
      ..blendMode = blendMode
      ..color = color ?? const ui.Color(0xFFFFFFFF);
    if (shader != null) paint.shader = shader;
    delegate.drawVertices(canvas, vertices, blendMode, paint);
  }
}

/// True if [buffer]'s straight RGBA bytes can be represented directly.
Uint8List rgbaBytesFromPixelBuffer(PixelBuffer buffer) =>
    Uint8List.fromList(buffer.data);

/// Premultiplies straight-alpha RGBA bytes in place-safe copy form.
Uint8List premultiplyRgbaBytes(Uint8List straight) {
  final out = Uint8List.fromList(straight);
  for (var i = 0; i + 3 < out.length; i += 4) {
    final a = out[i + 3];
    out[i] = (out[i] * a) ~/ 255;
    out[i + 1] = (out[i + 1] * a) ~/ 255;
    out[i + 2] = (out[i + 2] * a) ~/ 255;
  }
  return out;
}

/// Converts premultiplied RGBA bytes to straight-alpha bytes.
Uint8List unpremultiplyRgbaBytes(Uint8List premultiplied) {
  final out = Uint8List.fromList(premultiplied);
  for (var i = 0; i + 3 < out.length; i += 4) {
    final a = out[i + 3];
    if (a == 0) {
      out[i] = 0;
      out[i + 1] = 0;
      out[i + 2] = 0;
    } else if (a < 255) {
      out[i] = (out[i] * 255) ~/ a;
      out[i + 1] = (out[i + 1] * 255) ~/ a;
      out[i + 2] = (out[i + 2] * 255) ~/ a;
    }
  }
  return out;
}

/// Converts straight-alpha RGBA bytes into a [PixelBuffer], optionally
/// flipping rows from WebGL bottom-up order to top-down.
PixelBuffer pixelBufferFromRgbaBytes(
  int width,
  int height,
  Uint8List bytes, {
  bool flipY = false,
}) {
  final out = PixelBuffer(width, height);
  if (width <= 0 || height <= 0) return out;
  final n = math.min(out.data.length, bytes.length);
  if (!flipY) {
    out.data.setRange(0, n, bytes);
    return out;
  }
  for (var row = 0; row < height; row++) {
    final srcRow = height - 1 - row;
    final srcStart = srcRow * width * 4;
    final dstStart = row * width * 4;
    if (srcStart >= bytes.length) continue;
    final copyLen = math.min(width * 4, math.min(bytes.length - srcStart, n - dstStart));
    if (copyLen <= 0) continue;
    out.data.setRange(dstStart, dstStart + copyLen, bytes, srcStart);
  }
  return out;
}

/// Converts a [PixelBuffer] to a [ui.Image] synchronously.
///
/// [PixelBuffer] stores straight alpha while Flutter's `rgba8888` pixel format
/// expects premultiplied alpha, so channels are premultiplied during decode.
ui.Image uiImageFromPixelBuffer(PixelBuffer buffer) {
  final premul = premultiplyRgbaBytes(buffer.data);
  try {
    return ui.decodeImageFromPixelsSync(
      premul,
      buffer.width,
      buffer.height,
      ui.PixelFormat.rgba8888,
    );
  } catch (_) {
    // Skia (flutter_tester / Linux software build) does not implement
    // decodeImageFromPixelsSync; paint the pixel grid into a Picture and
    // rasterize it synchronously instead. Runs of identical pixels are
    // collapsed into rectangles.
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(
      recorder,
      ui.Rect.fromLTWH(0, 0, buffer.width.toDouble(), buffer.height.toDouble()),
    );
    final paint = ui.Paint();
    for (var y = 0; y < buffer.height; y++) {
      var x = 0;
      while (x < buffer.width) {
        final i = (y * buffer.width + x) * 4;
        final r = buffer.data[i];
        final g = buffer.data[i + 1];
        final b = buffer.data[i + 2];
        final a = buffer.data[i + 3];
        var run = 1;
        while (x + run < buffer.width) {
          final j = (y * buffer.width + x + run) * 4;
          if (buffer.data[j] != r ||
              buffer.data[j + 1] != g ||
              buffer.data[j + 2] != b ||
              buffer.data[j + 3] != a) {
            break;
          }
          run++;
        }
        if (a > 0) {
          paint.color = ui.Color.fromARGB(a, r, g, b);
          canvas.drawRect(
            ui.Rect.fromLTWH(
                x.toDouble(), y.toDouble(), run.toDouble(), 1.0),
            paint,
          );
        }
        x += run;
      }
    }
    final picture = recorder.endRecording();
    try {
      return picture.toImageSync(buffer.width, buffer.height);
    } finally {
      picture.dispose();
    }
  }
}

/// Async variant kept for callers that prefer a Future API.
Future<ui.Image> uiImageFromPixelBufferAsync(PixelBuffer buffer) async =>
    uiImageFromPixelBuffer(buffer);

/// Reads a [ui.Image] back into a straight-alpha [PixelBuffer].
Future<PixelBuffer?> pixelBufferFromUiImage(
  ui.Image image, {
  bool flipY = false,
}) async {
  try {
    final data = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba);
    if (data == null) return null;
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    if (bytes.length < image.width * image.height * 4) return null;
    return pixelBufferFromRgbaBytes(
      image.width,
      image.height,
      bytes,
      flipY: flipY,
    );
  } catch (_) {
    return null;
  }
}
