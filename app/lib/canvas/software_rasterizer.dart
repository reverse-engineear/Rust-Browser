import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'bitmap_font.dart';
import 'canvas_color.dart';
import 'canvas_math.dart';
import 'pixel_buffer.dart';
import 'software_path.dart';
import 'software_webgl.dart';
import 'software_webgpu.dart';

/// Resolves an `images` map key/URL to a CPU pixel buffer.
typedef SoftwareImageLookup = PixelBuffer? Function(
    String rawSrc, String resolvedSrc);

/// Optional glyph/text rasterizer hook. When omitted, the rasterizer falls back
/// to the built-in 5x7 bitmap font. The Flutter shell can inject a
/// `TextPainter`-backed adapter from `canvas_painter.dart`.
typedef SoftwareTextRasterizer = void Function(
  SoftwareRasterizer raster,
  SoftwareTextRequest request,
);

/// Metadata for one software `fillText` / `strokeText` command.
class SoftwareTextRequest {
  final Map<String, dynamic> command;
  final bool stroke;
  final List<double> matrix;
  final double opacity;
  final double commandAlpha;
  final String? composite;
  final int canvasWidth;
  final int canvasHeight;

  const SoftwareTextRequest({
    required this.command,
    required this.stroke,
    required this.matrix,
    required this.opacity,
    required this.commandAlpha,
    required this.composite,
    required this.canvasWidth,
    required this.canvasHeight,
  });

  String get text => '${command['text'] ?? ''}';
  String get font => '${command['font'] ?? '10px sans-serif'}';
  String get align => '${command['align'] ?? 'start'}';
  String get baseline => '${command['baseline'] ?? 'alphabetic'}';
  double get x => _num(command['x']);
  double get y => _num(command['y']);
  double get strokeWidth => math.max(1.0, _num(command['sw'], 1.0));
}

double _num(Object? v, [double fallback = 0.0]) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? fallback;
  return fallback;
}

class _ResolvedPaint {
  final Rgba? solid;
  final SoftwareGradient? gradient;
  final PixelBuffer? patternImage;
  final String patternRepeat;
  final double alpha;

  const _ResolvedPaint({
    this.solid,
    this.gradient,
    this.patternImage,
    this.patternRepeat = 'repeat',
    required this.alpha,
  });

  bool get isSolid => solid != null;

  Rgba sample(double ux, double uy) {
    if (solid != null) {
      return solid!.scaleAlpha(alpha);
    }
    if (gradient != null) {
      return gradient!.sample(ux, uy).scaleAlpha(alpha);
    }
    final img = patternImage;
    if (img != null && img.width > 0 && img.height > 0) {
      final repeat = patternRepeat.toLowerCase();
      final repeatX = repeat == 'repeat' || repeat == 'repeat-x';
      final repeatY = repeat == 'repeat' || repeat == 'repeat-y';
      double u = ux / img.width;
      double v = uy / img.height;
      if (repeatX) {
        u -= u.floorToDouble();
      } else {
        if (u < 0 || u >= 1) return Rgba.transparent;
      }
      if (repeatY) {
        v -= v.floorToDouble();
      } else {
        if (v < 0 || v >= 1) return Rgba.transparent;
      }
      return img.sampleBilinear(u, v, clamp: true).scaleAlpha(alpha);
    }
    return Rgba.transparent;
  }
}

class _ShadowSpec {
  final Rgba color;
  final double blur;
  final double dx;
  final double dy;
  const _ShadowSpec(this.color, this.blur, this.dx, this.dy);
}

class _SaveState {
  final List<double> matrix;
  final Float32List clip;
  const _SaveState(this.matrix, this.clip);
}

/// Pure-Dart Canvas 2D command rasterizer writing straight RGBA pixels.
///
/// Supports transforms, save/restore, clip masks, fill/stroke rects and paths
/// (nonzero/even-odd, antialiased scanline coverage), linear/radial gradients,
/// image/pattern sampling, compositing modes, shadows, drawImage variants,
/// putImageData, fallback bitmap text, and delegation of `webgl*`/`webgpu*`
/// commands to the software GPU executors.
class SoftwareRasterizer {
  final PixelBuffer target;
  final Map<String, PixelBuffer> images;
  final String Function(String raw)? resolveUrl;
  final void Function(String url)? onImageNeeded;
  final SoftwareTextRasterizer? textRasterizer;
  final void Function(String message)? logger;

  List<double> _matrix = identityMatrix();
  Float32List _clip;
  final List<_SaveState> _saves = [];
  double _globalOpacity = 1.0;
  SoftwareWebGLContext? _webgl;
  SoftwareWebGpuSurface? _webgpu;

  SoftwareRasterizer(
    this.target, {
    Map<String, PixelBuffer>? images,
    this.resolveUrl,
    this.onImageNeeded,
    this.textRasterizer,
    this.logger,
  })  : images = images ?? const {},
        _clip = Float32List(target.width * target.height)..fillRange(
            0, target.width * target.height, 1.0);

  int get width => target.width;
  int get height => target.height;
  PixelBuffer get buffer => target;
  List<double> get currentMatrix => List<double>.of(_matrix);
  double get globalOpacity => _globalOpacity;

  void _log(String message) {
    logger?.call(message);
  }

  void _resetState() {
    _matrix = identityMatrix();
    _clip = Float32List(width * height)..fillRange(0, width * height, 1.0);
    _saves.clear();
  }

  /// Replays [commands] into [target]. The target buffer is cleared first
  /// unless [clear] is false.
  void renderCommands(
    List<Map<String, dynamic>> commands, {
    double opacity = 1.0,
    bool clear = true,
  }) {
    if (clear) target.clear();
    _resetState();
    _globalOpacity = opacity.clamp(0.0, 1.0).toDouble();
    final depth = _saves.length;
    for (final cmd in commands) {
      applyCommand(cmd);
    }
    while (_saves.length > depth) {
      _restore();
    }
  }

  /// Executes one recorded canvas command.
  void applyCommand(Map<String, dynamic> cmd, {int depth = 0}) {
    final op = '${cmd['op'] ?? ''}';
    final cmdAlpha = _num(cmd['alpha'], 1.0).clamp(0.0, 1.0).toDouble();
    final composite = parseSoftwareComposite(cmd['composite']?.toString());
    switch (op) {
      case 'save':
        _saves.add(_SaveState(
            copyMatrix(_matrix), Float32List.fromList(_clip)));
        break;
      case 'restore':
        _restore();
        break;
      case 'transform':
      case 'setTransform':
        final mode = op == 'setTransform' ? 'set' : '${cmd['mode'] ?? 'mul'}';
        final m = parseCanvasMatrix(cmd['m'] ?? cmd);
        if (m == null) break;
        if (mode == 'set') {
          _matrix = m;
        } else {
          _matrix = multiplyMatrix(_matrix, m);
        }
        break;
      case 'translate':
        _matrix = multiplyMatrix(
            _matrix, translationMatrix(_num(cmd['x']), _num(cmd['y'])));
        break;
      case 'rotate':
        final a = _num(cmd['angle'] ?? cmd['rad']);
        _matrix = multiplyMatrix(_matrix, rotationMatrix(a));
        break;
      case 'scale':
        final sx = _num(cmd['x'] ?? cmd['sx'], 1.0);
        final sy = _num(cmd['y'] ?? cmd['sy'], sx);
        _matrix = multiplyMatrix(_matrix, scaleMatrix(sx, sy));
        break;
      case 'clear':
        _applyClear(
          _num(cmd['x']),
          _num(cmd['y']),
          _num(cmd['w']),
          _num(cmd['h']),
        );
        break;
      case 'fillRect':
        _applyFillRect(cmd, cmdAlpha, composite, depth);
        break;
      case 'strokeRect':
        _applyStrokeRect(cmd, cmdAlpha, composite, depth);
        break;
      case 'fillPath':
        _applyFillPath(cmd, cmdAlpha, composite, depth);
        break;
      case 'strokePath':
        _applyStrokePath(cmd, cmdAlpha, composite, depth);
        break;
      case 'clip':
        _applyClip(cmd, depth);
        break;
      case 'fillText':
      case 'strokeText':
        _applyText(cmd, op == 'strokeText', cmdAlpha, composite, depth);
        break;
      case 'drawImage':
        _applyDrawImage(cmd, cmdAlpha, composite, depth);
        break;
      case 'putImageData':
        _applyPutImageData(cmd);
        break;
      case 'clipRect':
        _applyClipRect(
            _num(cmd['x']), _num(cmd['y']), _num(cmd['w']), _num(cmd['h']));
        break;
      default:
        if (op.startsWith('webgl')) {
          _applyWebGl(cmd);
        } else if (op.startsWith('webgpu')) {
          _applyWebGpu(cmd);
        }
        break;
    }
  }

  void _restore() {
    if (_saves.isEmpty) return;
    final state = _saves.removeLast();
    _matrix = state.matrix;
    _clip = state.clip;
  }

  List<PathSubpath> _rectPath(double x, double y, double w, double h) {
    var x0 = x, y0 = y, x1 = x + w, y1 = y + h;
    if (x1 < x0) {
      final t = x0;
      x0 = x1;
      x1 = t;
    }
    if (y1 < y0) {
      final t = y0;
      y0 = y1;
      y1 = t;
    }
    final pts = [
      transformMatrixPoint(_matrix, x0, y0),
      transformMatrixPoint(_matrix, x1, y0),
      transformMatrixPoint(_matrix, x1, y1),
      transformMatrixPoint(_matrix, x0, y1),
    ];
    return [PathSubpath(pts, closed: true)];
  }

  List<PathSubpath> _transformSubpaths(List<PathSubpath> local) {
    return local
        .map((sp) => PathSubpath(
              sp.points
                  .map((p) => transformMatrixPoint(_matrix, p.x, p.y))
                  .toList(),
              closed: sp.closed,
            ))
        .toList();
  }

  CoverageMask _maskForRect(double x, double y, double w, double h) {
    if (w == 0 || h == 0) return CoverageMask(width, height);
    return rasterizePathFill(_rectPath(x, y, w, h), width, height);
  }

  _ResolvedPaint _resolvePaint(
    Object? style,
    double alpha,
    int depth, {
    Rgba fallback = Rgba.black,
  }) {
    if (style is Map) {
      final type = '${style['type'] ?? ''}'.toLowerCase();
      if (type == 'linear' || type == 'radial') {
        final grad = SoftwareGradient.tryParse(style);
        if (grad != null) {
          return _ResolvedPaint(gradient: grad, alpha: alpha);
        }
        return _ResolvedPaint(
            solid: parseCanvasCssColor(style, fallback: fallback),
            alpha: alpha);
      }
      if (type == 'pattern') {
        final spec = style['image'];
        PixelBuffer? img;
        if (spec is Map) {
          img = _resolveImageSpec(spec, depth);
        }
        if (img == null && style['src'] != null) {
          img = _lookupImage('${style['src']}');
        }
        if (img != null) {
          return _ResolvedPaint(
            patternImage: img,
            patternRepeat: '${style['repeat'] ?? 'repeat'}',
            alpha: alpha,
          );
        }
        return _ResolvedPaint(
            solid: parseCanvasCssColor(style['fallback'] ?? style['src'],
                fallback: fallback),
            alpha: alpha);
      }
      if (style['color'] != null) {
        final c = parseCanvasCssColor(style['color'], fallback: fallback);
        return _ResolvedPaint(solid: c, alpha: alpha);
      }
      if (style['stops'] is List) {
        final grad = SoftwareGradient.tryParse(style);
        if (grad != null) return _ResolvedPaint(gradient: grad, alpha: alpha);
      }
      final c = parseCanvasCssColor(style, fallback: fallback);
      return _ResolvedPaint(solid: c, alpha: alpha);
    }
    final c = parseCanvasCssColor(style, fallback: fallback);
    return _ResolvedPaint(solid: c, alpha: alpha);
  }

  _ShadowSpec? _shadowFromCommand(
      Map<String, dynamic> cmd, double commandAlpha) {
    final raw = '${cmd['shadowColor'] ?? ''}'.trim();
    if (raw.isEmpty) return null;
    final color = parseCanvasCssColor(raw);
    final a = color.a * commandAlpha * _globalOpacity;
    if (a <= 0) return null;
    final blur = _num(cmd['shadowBlur']);
    final dx = _num(cmd['shadowOffsetX']);
    final dy = _num(cmd['shadowOffsetY']);
    if (blur <= 0 && dx == 0 && dy == 0) return null;
    return _ShadowSpec(
      Rgba(color.r, color.g, color.b, a.clamp(0.0, 1.0)),
      blur,
      dx,
      dy,
    );
  }

  void _paintMask(
    CoverageMask mask,
    _ResolvedPaint paint,
    CanvasComposite composite, {
    _ShadowSpec? shadow,
  }) {
    if (mask.isEmpty) return;
    final isSolid = paint.isSolid;
    List<double>? inv;
    if (!isSolid) {
      inv = invertMatrix(_matrix);
      if (inv == null) return;
    }
    if (shadow != null) {
      final offset = transformMatrixVector(_matrix, shadow.dx, shadow.dy);
      final shadowMask = _blurMask(
        _shiftMask(mask, offset.x.round(), offset.y.round()),
        shadow.blur / 2.0,
      );
      _blendShadowMask(shadowMask, shadow.color, composite);
    }
    final data = target.data;
    final clip = _clip;
    if (isSolid) {
      final color = paint.solid!.scaleAlpha(paint.alpha);
      if (color.a <= 0) return;
      for (var i = 0; i < mask.data.length; i++) {
        final cov = mask.data[i];
        if (cov <= 0) continue;
        final c = cov * clip[i];
        if (c <= 0) continue;
        blendRgbaIntoBytes(
            data, i * 4, color.r, color.g, color.b, color.a * c, composite);
      }
      return;
    }
    final im = inv!;
    final m0 = im[0], m1 = im[1], m2 = im[2], m3 = im[3], m4 = im[4],
        m5 = im[5];
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final i = y * width + x;
        final cov = mask.data[i];
        if (cov <= 0) continue;
        final c = cov * clip[i];
        if (c <= 0) continue;
        final px = x + 0.5, py = y + 0.5;
        final ux = m0 * px + m2 * py + m4;
        final uy = m1 * px + m3 * py + m5;
        final color = paint.sample(ux, uy);
        if (color.a <= 0) continue;
        blendRgbaIntoBytes(
            data, i * 4, color.r, color.g, color.b, color.a * c, composite);
      }
    }
  }

  void _blendShadowMask(
      CoverageMask mask, Rgba color, CanvasComposite composite) {
    final data = target.data;
    final clip = _clip;
    for (var i = 0; i < mask.data.length; i++) {
      final cov = mask.data[i];
      if (cov <= 0) continue;
      final c = cov * clip[i];
      if (c <= 0) continue;
      blendRgbaIntoBytes(
          data, i * 4, color.r, color.g, color.b, color.a * c, composite);
    }
  }

  CoverageMask _shiftMask(CoverageMask mask, int dx, int dy) {
    if (dx == 0 && dy == 0) return mask;
    final out = CoverageMask(width, height);
    for (var y = 0; y < height; y++) {
      final sy = y - dy;
      if (sy < 0 || sy >= height) continue;
      for (var x = 0; x < width; x++) {
        final sx = x - dx;
        if (sx < 0 || sx >= width) continue;
        out.data[y * width + x] = mask.data[sy * width + sx];
      }
    }
    return out;
  }

  CoverageMask _blurMask(CoverageMask input, double sigma) {
    if (sigma <= 0.05) return input;
    final radius = math.max(1, sigma.round());
    var src = Float32List.fromList(input.data);
    final tmp = Float32List(width * height);
    for (var pass = 0; pass < 3; pass++) {
      // Horizontal box blur.
      for (var y = 0; y < height; y++) {
        final row = y * width;
        var sum = 0.0;
        for (var x = -radius; x <= radius; x++) {
          if (x >= 0 && x < width) sum += src[row + x];
        }
        final window = radius * 2 + 1;
        for (var x = 0; x < width; x++) {
          tmp[row + x] = sum / window;
          final outIdx = x - radius;
          final inIdx = x + radius + 1;
          if (outIdx >= 0 && outIdx < width) sum -= src[row + outIdx];
          if (inIdx >= 0 && inIdx < width) sum += src[row + inIdx];
        }
      }
      // Vertical box blur.
      for (var x = 0; x < width; x++) {
        var sum = 0.0;
        for (var y = -radius; y <= radius; y++) {
          if (y >= 0 && y < height) sum += tmp[y * width + x];
        }
        final window = radius * 2 + 1;
        for (var y = 0; y < height; y++) {
          src[y * width + x] = sum / window;
          final outIdx = y - radius;
          final inIdx = y + radius + 1;
          if (outIdx >= 0 && outIdx < height) {
            sum -= tmp[outIdx * width + x];
          }
          if (inIdx >= 0 && inIdx < height) {
            sum += tmp[inIdx * width + x];
          }
        }
      }
    }
    final out = CoverageMask(width, height);
    out.data.setAll(0, src);
    return out;
  }

  void _applyFillRect(
      Map<String, dynamic> cmd, double cmdAlpha, CanvasComposite composite,
      int depth) {
    final x = _num(cmd['x']);
    final y = _num(cmd['y']);
    final w = _num(cmd['w']);
    final h = _num(cmd['h']);
    if (w == 0 || h == 0) return;
    final effAlpha = cmdAlpha * _globalOpacity;
    final paint = _resolvePaint(cmd['fill'], effAlpha, depth);
    final shadow = _shadowFromCommand(cmd, cmdAlpha);
    final mask = _maskForRect(x, y, w, h);
    _paintMask(mask, paint, composite, shadow: shadow);
  }

  void _applyStrokeRect(
      Map<String, dynamic> cmd, double cmdAlpha, CanvasComposite composite,
      int depth) {
    final x = _num(cmd['x']);
    final y = _num(cmd['y']);
    final w = _num(cmd['w']);
    final h = _num(cmd['h']);
    if (w == 0 || h == 0) return;
    final segs = [
      ['M', x, y],
      ['L', x + w, y],
      ['L', x + w, y + h],
      ['L', x, y + h],
      ['Z'],
    ];
    _strokePathInternal(segs, cmd, cmdAlpha, composite, depth);
  }

  void _applyFillPath(
      Map<String, dynamic> cmd, double cmdAlpha, CanvasComposite composite,
      int depth) {
    final segs = (cmd['path'] as List?) ?? const [];
    if (segs.isEmpty) return;
    final local = flattenCanvasPath(segs);
    if (local.isEmpty) return;
    final rule = '${cmd['rule'] ?? cmd['fillRule'] ?? 'nonzero'}'
        .toLowerCase()
        .replaceAll('-', '');
    final device = _transformSubpaths(local);
    final mask = rasterizePathFill(device, width, height,
        evenOdd: rule == 'evenodd');
    final effAlpha = cmdAlpha * _globalOpacity;
    final paint = _resolvePaint(cmd['fill'], effAlpha, depth);
    final shadow = _shadowFromCommand(cmd, cmdAlpha);
    _paintMask(mask, paint, composite, shadow: shadow);
  }

  void _applyStrokePath(
      Map<String, dynamic> cmd, double cmdAlpha, CanvasComposite composite,
      int depth) {
    final segs = (cmd['path'] as List?) ?? const [];
    if (segs.isEmpty) return;
    _strokePathInternal(segs, cmd, cmdAlpha, composite, depth);
  }

  void _strokePathInternal(
    List<dynamic> segs,
    Map<String, dynamic> cmd,
    double cmdAlpha,
    CanvasComposite composite,
    int depth,
  ) {
    final local = flattenCanvasPath(segs);
    if (local.isEmpty) return;
    final strokeWidth = _num(cmd['sw'], 1.0);
    final widthLocal = strokeWidth <= 0 ? 1.0 : strokeWidth;
    final half = widthLocal / 2.0;
    final cap = '${cmd['lineCap'] ?? 'butt'}'.toLowerCase();
    final join = '${cmd['lineJoin'] ?? 'miter'}'.toLowerCase();
    var miterLimit = _num(cmd['miterLimit'], 10.0);
    if (miterLimit <= 0) miterLimit = 4.0;
    final dashRaw = cmd['lineDash'] ?? cmd['dash'] ?? cmd['dashes'];
    final dash = <double>[];
    if (dashRaw is List) {
      for (final e in dashRaw) {
        final v = _num(e);
        if (v > 0) dash.add(v);
      }
    }
    final dashOffset = _num(cmd['lineDashOffset'] ?? cmd['dashOffset']);

    final polylines = <({List<CanvasPoint> points, bool closed})>[];
    for (final sp in local) {
      var pts = _dedupePoints(sp.points);
      if (pts.isEmpty) continue;
      final closed = sp.closed ||
          (pts.length > 2 &&
              (pts.first.x - pts.last.x).abs() < 1e-9 &&
              (pts.first.y - pts.last.y).abs() < 1e-9);
      if (closed && pts.length > 1) {
        final first = pts.first, last = pts.last;
        if ((first.x - last.x).abs() < 1e-9 &&
            (first.y - last.y).abs() < 1e-9) {
          pts = pts.sublist(0, pts.length - 1);
        }
        pts = [...pts, pts.first];
      }
      if (dash.isNotEmpty) {
        final dashed = _dashPolyline(pts, dash, dashOffset);
        for (final d in dashed) {
          if (d.length >= 2) polylines.add((points: d, closed: false));
        }
      } else {
        if (pts.length >= 2) {
          polylines.add((points: pts, closed: closed));
        } else if (pts.length == 1) {
          // Zero-length subpath: caps may draw a dot.
          polylines.add((points: [pts.first, pts.first], closed: false));
        }
      }
    }
    if (polylines.isEmpty) return;

    final mask = CoverageMask(width, height);
    for (final line in polylines) {
      _strokePolylineGeometry(
        line.points,
        half,
        cap,
        join,
        miterLimit,
        closed: line.closed,
        mask: mask,
      );
    }
    if (mask.isEmpty) return;
    final effAlpha = cmdAlpha * _globalOpacity;
    final paint = _resolvePaint(cmd['stroke'], effAlpha, depth);
    final shadow = _shadowFromCommand(cmd, cmdAlpha);
    _paintMask(mask, paint, composite, shadow: shadow);
  }

  List<CanvasPoint> _dedupePoints(List<CanvasPoint> input) {
    final out = <CanvasPoint>[];
    for (final p in input) {
      if (out.isEmpty ||
          (out.last.x - p.x).abs() > 1e-9 ||
          (out.last.y - p.y).abs() > 1e-9) {
        out.add(p);
      }
    }
    return out;
  }

  List<List<CanvasPoint>> _dashPolyline(
    List<CanvasPoint> pts,
    List<double> pattern,
    double offset,
  ) {
    if (pts.length < 2) return [];
    var pat = List<double>.of(pattern);
    if (pat.length.isOdd) pat = [...pat, ...pattern];
    final total = pat.fold<double>(0, (a, b) => a + b);
    if (total <= 1e-9) return [pts];
    var off = offset % total;
    if (off < 0) off += total;
    var idx = 0;
    while (off >= pat[idx]) {
      off -= pat[idx];
      idx = (idx + 1) % pat.length;
    }
    var remaining = pat[idx] - off;
    var on = idx.isEven;
    final out = <List<CanvasPoint>>[];
    List<CanvasPoint>? current = on ? [pts.first] : null;
    for (var i = 1; i < pts.length; i++) {
      final a = pts[i - 1];
      final b = pts[i];
      final dx = b.x - a.x, dy = b.y - a.y;
      final len = math.sqrt(dx * dx + dy * dy);
      if (len <= 1e-12) continue;
      var pos = 0.0;
      while (pos < len - 1e-12) {
        final take = math.min(remaining, len - pos);
        final t = (pos + take) / len;
        final nx = a.x + dx * t;
        final ny = a.y + dy * t;
        if (on) {
          current ??= [CanvasPoint(a.x, a.y)];
          current.add(CanvasPoint(nx, ny));
        }
        pos += take;
        remaining -= take;
        if (remaining <= 1e-9) {
          if (on && current != null && current.length >= 2) {
            out.add(current);
          }
          current = null;
          idx = (idx + 1) % pat.length;
          while (pat[idx] <= 1e-9) {
            idx = (idx + 1) % pat.length;
          }
          remaining = pat[idx];
          on = idx.isEven;
          if (on) {
            current = [CanvasPoint(nx, ny)];
          }
        }
      }
    }
    if (on && current != null && current.length >= 2) out.add(current);
    return out;
  }

  void _strokePolylineGeometry(
    List<CanvasPoint> line,
    double half,
    String cap,
    String join,
    double miterLimit, {
    required bool closed,
    required CoverageMask mask,
  }) {
    final pts = _dedupePoints(line);
    if (pts.isEmpty) return;
    if (pts.length == 1) {
      if (cap == 'round' || cap == 'square') {
        _unionShape(_circlePolygon(pts.first, half), mask);
      }
      return;
    }
    var work = pts;
    if (closed) {
      final first = work.first, last = work.last;
      if ((first.x - last.x).abs() > 1e-9 ||
          (first.y - last.y).abs() > 1e-9) {
        work = [...work, first];
      }
    }
    final segCount = work.length - 1;
    final dirs = <CanvasPoint>[];
    final segQuads = <List<CanvasPoint>>[];
    for (var i = 0; i < segCount; i++) {
      final a = work[i], b = work[i + 1];
      final dx = b.x - a.x, dy = b.y - a.y;
      final len = math.sqrt(dx * dx + dy * dy);
      if (len <= 1e-9) continue;
      final dir = CanvasPoint(dx / len, dy / len);
      dirs.add(dir);
      final n = CanvasPoint(-dir.y * half, dir.x * half);
      var p0 = a, p1 = b;
      if (!closed && i == 0 && cap == 'square') {
        p0 = CanvasPoint(a.x - dir.x * half, a.y - dir.y * half);
      }
      if (!closed && i == segCount - 1 && cap == 'square') {
        p1 = CanvasPoint(b.x + dir.x * half, b.y + dir.y * half);
      }
      segQuads.add([
        CanvasPoint(p0.x + n.x, p0.y + n.y),
        CanvasPoint(p1.x + n.x, p1.y + n.y),
        CanvasPoint(p1.x - n.x, p1.y - n.y),
        CanvasPoint(p0.x - n.x, p0.y - n.y),
      ]);
    }
    for (final quad in segQuads) {
      _unionShape(quad, mask);
    }
    if (!closed) {
      if (cap == 'round') {
        _unionShape(_circlePolygon(work.first, half), mask);
        _unionShape(_circlePolygon(work.last, half), mask);
      }
    }
    // Joins between consecutive segments.
    final dirCount = dirs.length;
    final maxJoins = closed ? dirCount : dirCount - 1;
    for (var i = 0; i < maxJoins; i++) {
      final d0 = dirs[i];
      final d1 = dirs[(i + 1) % dirCount];
      final vertexIdx = closed ? (i + 1) % (work.length - 1) : i + 1;
      final v = work[vertexIdx];
      final cross = d0.x * d1.y - d0.y * d1.x;
      if (cross.abs() <= 1e-9) continue;
      final side = cross > 0 ? -1.0 : 1.0;
      final n0 = CanvasPoint(-d0.y * side, d0.x * side);
      final n1 = CanvasPoint(-d1.y * side, d1.x * side);
      if (join == 'round') {
        _unionShape(_circlePolygon(v, half), mask);
        continue;
      }
      final o0 = CanvasPoint(v.x + n0.x * half, v.y + n0.y * half);
      final o1 = CanvasPoint(v.x + n1.x * half, v.y + n1.y * half);
      if (join == 'bevel') {
        _unionShape([v, o0, o1], mask);
        continue;
      }
      // Miter join; fall back to bevel when the limit is exceeded.
      final bx = n0.x + n1.x;
      final by = n0.y + n1.y;
      final blen = math.sqrt(bx * bx + by * by);
      if (blen <= 1e-9) {
        _unionShape([v, o0, o1], mask);
        continue;
      }
      final ux = bx / blen, uy = by / blen;
      final cosHalf = ux * n0.x + uy * n0.y;
      if (cosHalf <= 1e-9) {
        _unionShape([v, o0, o1], mask);
        continue;
      }
      final miterLen = half / cosHalf;
      if (miterLen > miterLimit * half) {
        _unionShape([v, o0, o1], mask);
        continue;
      }
      final m = CanvasPoint(v.x + ux * miterLen, v.y + uy * miterLen);
      _unionShape([v, o0, m], mask);
      _unionShape([v, m, o1], mask);
    }
  }

  List<CanvasPoint> _circlePolygon(CanvasPoint c, double radius,
      {int segments = 16}) {
    final pts = <CanvasPoint>[];
    for (var i = 0; i < segments; i++) {
      final a = i * math.pi * 2 / segments;
      pts.add(CanvasPoint(c.x + math.cos(a) * radius, c.y + math.sin(a) * radius));
    }
    return pts;
  }

  void _unionShape(List<CanvasPoint> localPoints, CoverageMask mask) {
    if (localPoints.length < 3) return;
    final transformed = localPoints
        .map((p) => transformMatrixPoint(_matrix, p.x, p.y))
        .toList();
    final part = rasterizePolygonFill(transformed, width, height);
    mask.maxWith(part);
  }

  void _applyClear(double x, double y, double w, double h) {
    if (w == 0 || h == 0) return;
    final mask = _maskForRect(x, y, w, h);
    final data = target.data;
    for (var i = 0; i < mask.data.length; i++) {
      final cov = mask.data[i];
      if (cov <= 0) continue;
      final c = (cov * _clip[i]).clamp(0.0, 1.0);
      if (c <= 0) continue;
      if (c >= 0.999) {
        data[i * 4] = 0;
        data[i * 4 + 1] = 0;
        data[i * 4 + 2] = 0;
        data[i * 4 + 3] = 0;
      } else {
        final keep = 1.0 - c;
        data[i * 4] = (data[i * 4] * keep).round();
        data[i * 4 + 1] = (data[i * 4 + 1] * keep).round();
        data[i * 4 + 2] = (data[i * 4 + 2] * keep).round();
        data[i * 4 + 3] = (data[i * 4 + 3] * keep).round();
      }
    }
  }

  void _applyClip(Map<String, dynamic> cmd, int depth) {
    CoverageMask mask;
    if (cmd['path'] is List && (cmd['path'] as List).isNotEmpty) {
      final local = flattenCanvasPath(cmd['path'] as List);
      final rule = '${cmd['rule'] ?? cmd['fillRule'] ?? 'nonzero'}'
          .toLowerCase()
          .replaceAll('-', '');
      mask = rasterizePathFill(
          _transformSubpaths(local), width, height,
          evenOdd: rule == 'evenodd');
    } else if (cmd.containsKey('x') || cmd.containsKey('w')) {
      mask = _maskForRect(
          _num(cmd['x']), _num(cmd['y']), _num(cmd['w']), _num(cmd['h']));
    } else {
      return;
    }
    for (var i = 0; i < _clip.length; i++) {
      _clip[i] *= mask.data[i];
    }
  }

  void _applyClipRect(double x, double y, double w, double h) {
    if (w == 0 || h == 0) {
      _clip.fillRange(0, _clip.length, 0);
      return;
    }
    final mask = _maskForRect(x, y, w, h);
    for (var i = 0; i < _clip.length; i++) {
      _clip[i] *= mask.data[i];
    }
  }

  double _fontSize(String font) {
    final m =
        RegExp(r'([0-9.]+)px', caseSensitive: false).firstMatch(font);
    if (m == null) return 10.0;
    final v = double.tryParse(m.group(1)!);
    return (v == null || v <= 0) ? 10.0 : v;
  }

  void _applyText(
    Map<String, dynamic> cmd,
    bool stroke,
    double cmdAlpha,
    CanvasComposite composite,
    int depth,
  ) {
    final text = '${cmd['text'] ?? ''}';
    if (text.isEmpty) return;
    if (textRasterizer != null) {
      textRasterizer!(this, SoftwareTextRequest(
        command: cmd,
        stroke: stroke,
        matrix: List<double>.of(_matrix),
        opacity: _globalOpacity,
        commandAlpha: cmdAlpha,
        composite: cmd['composite']?.toString(),
        canvasWidth: width,
        canvasHeight: height,
      ));
      return;
    }
    final fontSize = _fontSize('${cmd['font'] ?? '10px sans-serif'}');
    final unit = math.max(1.0, fontSize / 8.0);
    final totalWidth = math.max(unit, bitmapTextAdvance(text) * unit);
    final textHeight = bitmapGlyphHeight * unit;
    final align = '${cmd['align'] ?? 'start'}'.toLowerCase();
    double originX = _num(cmd['x']);
    if (align == 'center') {
      originX -= totalWidth / 2;
    } else if (align == 'right' || align == 'end') {
      originX -= totalWidth;
    }
    final baseline = '${cmd['baseline'] ?? 'alphabetic'}'.toLowerCase();
    double originY = _num(cmd['y']);
    if (baseline == 'top' || baseline == 'hanging') {
      // originY already at top
    } else if (baseline == 'middle') {
      originY -= textHeight / 2;
    } else {
      originY -= textHeight;
    }
    final inv = invertMatrix(_matrix);
    if (inv == null) return;
    // Device-space bounding box of the text rectangle.
    final corners = [
      transformMatrixPoint(_matrix, originX, originY),
      transformMatrixPoint(_matrix, originX + totalWidth, originY),
      transformMatrixPoint(
          _matrix, originX + totalWidth, originY + textHeight),
      transformMatrixPoint(_matrix, originX, originY + textHeight),
    ];
    var minX = double.infinity, minY = double.infinity;
    var maxX = -double.infinity, maxY = -double.infinity;
    for (final c in corners) {
      if (c.x < minX) minX = c.x;
      if (c.x > maxX) maxX = c.x;
      if (c.y < minY) minY = c.y;
      if (c.y > maxY) maxY = c.y;
    }
    final x0 = math.max(0, minX.floor() - 1);
    final y0 = math.max(0, minY.floor() - 1);
    final x1 = math.min(width, maxX.ceil() + 1);
    final y1 = math.min(height, maxY.ceil() + 1);
    if (x1 <= x0 || y1 <= y0) return;
    final mask = CoverageMask(width, height);
    final im = inv;
    const sub = 2;
    for (var y = y0; y < y1; y++) {
      for (var xx = x0; xx < x1; xx++) {
        var hits = 0;
        for (var sy = 0; sy < sub; sy++) {
          for (var sx = 0; sx < sub; sx++) {
            final px = xx + (sx + 0.5) / sub;
            final py = y + (sy + 0.5) / sub;
            final ux = im[0] * px + im[2] * py + im[4];
            final uy = im[1] * px + im[3] * py + im[5];
            final gx = (ux - originX) / unit;
            final gy = (uy - originY) / unit;
            if (gx < 0 || gy < 0 || gy >= bitmapGlyphHeight) continue;
            final col = gx.floor();
            final charIndex = col ~/ bitmapGlyphAdvance;
            if (charIndex < 0 || charIndex >= text.length) continue;
            final colIn = col % bitmapGlyphAdvance;
            if (colIn >= bitmapGlyphWidth) continue;
            final row = gy.floor();
            final rows = bitmapGlyphRows(text.codeUnitAt(charIndex));
            if (rows == null) continue;
            final bits = rows[row];
            if ((bits & (1 << (bitmapGlyphWidth - 1 - colIn))) != 0) {
              hits++;
            }
          }
        }
        if (hits > 0) {
          mask.data[y * width + xx] = hits / (sub * sub);
        }
      }
    }
    if (mask.isEmpty) return;
    final effAlpha = cmdAlpha * _globalOpacity;
    final paint = _resolvePaint(stroke ? cmd['stroke'] : cmd['fill'], effAlpha,
        depth,
        fallback: Rgba.black);
    final shadow = _shadowFromCommand(cmd, cmdAlpha);
    _paintMask(mask, paint, composite, shadow: shadow);
  }

  PixelBuffer? _lookupImage(String? rawSrc) {
    if (rawSrc == null) return null;
    final src = rawSrc.trim();
    if (src.isEmpty) return null;
    String resolved = src;
    if (resolveUrl != null) {
      try {
        final r = resolveUrl!(src);
        if (r.isNotEmpty) resolved = r;
      } catch (_) {}
    }
    final img = images[resolved] ?? images[src];
    if (img != null) return img;
    onImageNeeded?.call(resolved);
    return null;
  }

  PixelBuffer? _resolveImageSpec(Map<dynamic, dynamic> spec, int depth) {
    if (depth > 8) return null;
    final kind = '${spec['kind'] ?? 'image'}'.toLowerCase();
    if (kind == 'image' || kind == 'none') {
      if (kind == 'none') return null;
      return _lookupImage(spec['src']?.toString());
    }
    if (kind == 'canvas' || kind == 'bitmap') {
      final nestedRaw = spec['commands'];
      final size = _boundedGpuSize(
          math.max(1, _num(spec['width'], 300).round()),
          math.max(1, _num(spec['height'], 150).round()));
      final w = size.$1;
      final h = size.$2;
      if (nestedRaw is List && nestedRaw.isNotEmpty) {
        final nested = <Map<String, dynamic>>[];
        for (final e in nestedRaw) {
          if (e is Map) nested.add(Map<String, dynamic>.from(e));
        }
        final subBuffer = PixelBuffer(w, h);
        final sub = SoftwareRasterizer(
          subBuffer,
          images: images,
          resolveUrl: resolveUrl,
          onImageNeeded: onImageNeeded,
          textRasterizer: textRasterizer,
          logger: logger,
        );
        sub.renderCommands(nested);
        return subBuffer;
      }
      final src = spec['src']?.toString();
      if (src != null && src.isNotEmpty) return _lookupImage(src);
    }
    return null;
  }

  void _applyDrawImage(
    Map<String, dynamic> cmd,
    double cmdAlpha,
    CanvasComposite composite,
    int depth,
  ) {
    if (depth > 8) return;
    final dx = _num(cmd['dx']);
    final dy = _num(cmd['dy']);
    final rawDw = cmd['dw'];
    final rawDh = cmd['dh'];
    final rawSw = _num(cmd['sw']);
    final rawSh = _num(cmd['sh']);
    final inferredSrc = cmd['hasSrc'] != false &&
        cmd.containsKey('sx') &&
        cmd.containsKey('sy') &&
        rawSw > 0 &&
        rawSh > 0;
    final hasSrc = cmd['hasSrc'] == true || inferredSrc;
    final sx = _num(cmd['sx']);
    final sy = _num(cmd['sy']);
    final rawKind = '${cmd['kind'] ?? 'image'}';
    final kind =
        rawKind == 'image' && cmd['commands'] is List ? 'canvas' : rawKind;

    PixelBuffer? image;
    if (kind == 'image') {
      image = _lookupImage(cmd['src']?.toString());
      if (image == null) return;
    } else if (kind == 'canvas' || kind == 'bitmap') {
      final nestedRaw = cmd['commands'];
      final srcW = math.max(1, _num(cmd['width'], 300).round());
      final srcH = math.max(1, _num(cmd['height'], 150).round());
      if (nestedRaw is List && nestedRaw.isNotEmpty) {
        final nested = <Map<String, dynamic>>[];
        for (final e in nestedRaw) {
          if (e is Map) nested.add(Map<String, dynamic>.from(e));
        }
        final subBuffer = PixelBuffer(srcW, srcH);
        final sub = SoftwareRasterizer(
          subBuffer,
          images: images,
          resolveUrl: resolveUrl,
          onImageNeeded: onImageNeeded,
          textRasterizer: textRasterizer,
          logger: logger,
        );
        sub.renderCommands(nested);
        image = subBuffer;
      } else if (cmd['src'] != null) {
        image = _lookupImage(cmd['src']?.toString());
      }
      if (image == null) return;
    } else {
      return;
    }

    final srcW = image.width.toDouble();
    final srcH = image.height.toDouble();
    final src = hasSrc
        ? RectLTRB(sx, sy, sx + rawSw, sy + rawSh)
        : RectLTRB(0, 0, srcW, srcH);
    if (src.width <= 0 || src.height <= 0) return;
    final dw =
        rawDw is num && rawDw.toDouble() > 0 ? rawDw.toDouble() : src.width;
    final dh =
        rawDh is num && rawDh.toDouble() > 0 ? rawDh.toDouble() : src.height;
    if (dw <= 0 || dh <= 0) return;

    final smoothing = cmd['smoothing'] != false;
    final alpha = cmdAlpha * _globalOpacity;
    final shadow = _shadowFromCommand(cmd, cmdAlpha);
    final dstSubpaths = _rectPath(dx, dy, dw, dh);
    final geomMask = rasterizePathFill(dstSubpaths, width, height);
    if (geomMask.isEmpty) return;
    final inv = invertMatrix(_matrix);
    if (inv == null) return;

    if (shadow != null) {
      final offset = transformMatrixVector(_matrix, shadow.dx, shadow.dy);
      final shadowMask = _blurMask(
        _shiftMask(geomMask, offset.x.round(), offset.y.round()),
        shadow.blur / 2.0,
      );
      _blendShadowMask(shadowMask, shadow.color, composite);
    }

    final data = target.data;
    final clip = _clip;
    final img = image;
    final m0 = inv[0], m1 = inv[1], m2 = inv[2], m3 = inv[3], m4 = inv[4],
        m5 = inv[5];
    final srcLeftNorm = src.left / srcW;
    final srcTopNorm = src.top / srcH;
    final srcWidthNorm = src.width / srcW;
    final srcHeightNorm = src.height / srcH;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final i = y * width + x;
        final cov = geomMask.data[i];
        if (cov <= 0) continue;
        final c = cov * clip[i];
        if (c <= 0) continue;
        final px = x + 0.5, py = y + 0.5;
        final ux = m0 * px + m2 * py + m4;
        final uy = m1 * px + m3 * py + m5;
        final u = (ux - dx) / dw;
        final v = (uy - dy) / dh;
        if (u < 0 || u >= 1 || v < 0 || v >= 1) continue;
        final su = (srcLeftNorm + u * srcWidthNorm).clamp(0.0, 1.0);
        final sv = (srcTopNorm + v * srcHeightNorm).clamp(0.0, 1.0);
        final color = smoothing
            ? img.sampleBilinear(su, sv, clamp: true)
            : img.sampleNearest(su, sv, clamp: true);
        if (color.a <= 0) continue;
        blendRgbaIntoBytes(data, i * 4, color.r, color.g, color.b,
            color.a * alpha * c, composite);
      }
    }
  }

  void _applyPutImageData(Map<String, dynamic> cmd) {
    final x = _num(cmd['x']).round();
    final y = _num(cmd['y']).round();
    final w = _num(cmd['w']).round();
    final h = _num(cmd['h']).round();
    if (w <= 0 || h <= 0) return;
    final bytes = decodeImageDataBytes(cmd['data'], cmd['encoding']);
    if (bytes == null || bytes.length < w * h * 4) return;
    if (_globalOpacity >= 0.999) {
      target.writePixels(x, y, w, h, bytes);
      return;
    }
    final scaled = Uint8List.fromList(bytes.sublist(0, w * h * 4));
    for (var i = 3; i < scaled.length; i += 4) {
      scaled[i] = (scaled[i] * _globalOpacity).round().clamp(0, 255);
    }
    target.writePixels(x, y, w, h, scaled);
  }

  /// Composites a full-canvas pre-rendered RGBA buffer (straight alpha) onto
  /// the target using the current clip mask. Used by Flutter text adapters.
  void compositeDeviceBuffer(
    PixelBuffer source, {
    CanvasComposite composite = CanvasComposite.sourceOver,
    double alpha = 1.0,
    bool respectClip = true,
  }) {
    final w = math.min(width, source.width);
    final h = math.min(height, source.height);
    final data = target.data;
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final si = (y * source.width + x) * 4;
        final sa = (source.data[si + 3] / 255.0) * alpha;
        if (sa <= 0 && composite != CanvasComposite.copy) continue;
        var c = 1.0;
        if (respectClip) {
          c = _clip[y * width + x];
          if (c <= 0) continue;
        }
        blendRgbaIntoBytes(
          data,
          (y * width + x) * 4,
          source.data[si] / 255.0,
          source.data[si + 1] / 255.0,
          source.data[si + 2] / 255.0,
          sa * c,
          composite,
        );
      }
    }
  }

  (int, int) _boundedGpuSize(int widthArg, int heightArg) {
    var w = widthArg < 1 ? 1 : widthArg;
    var h = heightArg < 1 ? 1 : heightArg;
    if (w > PixelBuffer.maxDimension) w = PixelBuffer.maxDimension;
    if (h > PixelBuffer.maxDimension) h = PixelBuffer.maxDimension;
    if (w * h > PixelBuffer.maxPixels) {
      final scale = math.sqrt(PixelBuffer.maxPixels / (w * h));
      w = math.max(1, (w * scale).floor());
      h = math.max(1, (h * scale).floor());
    }
    return (w, h);
  }

  SoftwareWebGLContext _ensureWebGl(Map<String, dynamic> cmd) {
    final rawW = math.max(1, _num(cmd['width'], width.toDouble()).round()).toInt();
    final rawH = math.max(1, _num(cmd['height'], height.toDouble()).round()).toInt();
    final size = _boundedGpuSize(rawW, rawH);
    final w = size.$1;
    final h = size.$2;
    final existing = _webgl;
    if (existing != null && existing.width == w && existing.height == h) {
      return existing;
    }
    final ctx = SoftwareWebGLContext(
      w,
      h,
      buffer: (w == width && h == height) ? target : null,
      onLog: _log,
    );
    _webgl = ctx;
    return ctx;
  }

  void _applyWebGl(Map<String, dynamic> cmd) {
    final ctx = _ensureWebGl(cmd);
    ctx.replayCommand(cmd);
    if (!identical(ctx.buffer, target)) {
      target.drawBuffer(ctx.buffer, 0, 0, mode: CanvasComposite.copy);
    }
  }

  SoftwareWebGpuSurface _ensureWebGpu(Map<String, dynamic> cmd) {
    final rawW = math.max(1, _num(cmd['width'], width.toDouble()).round()).toInt();
    final rawH = math.max(1, _num(cmd['height'], height.toDouble()).round()).toInt();
    final size = _boundedGpuSize(rawW, rawH);
    final w = size.$1;
    final h = size.$2;
    final existing = _webgpu;
    if (existing != null && existing.width == w && existing.height == h) {
      return existing;
    }
    final surface = SoftwareWebGpuSurface(
      w,
      h,
      buffer: (w == width && h == height) ? target : null,
      onLog: _log,
    );
    _webgpu = surface;
    return surface;
  }

  void _applyWebGpu(Map<String, dynamic> cmd) {
    final surface = _ensureWebGpu(cmd);
    surface.replayCommand(cmd);
    if (!identical(surface.buffer, target)) {
      target.drawBuffer(surface.buffer, 0, 0, mode: CanvasComposite.copy);
    }
  }
}

/// Simple axis-aligned rectangle used for image source/destination mapping.
class RectLTRB {
  final double left;
  final double top;
  final double right;
  final double bottom;
  const RectLTRB(this.left, this.top, this.right, this.bottom);
  double get width => right - left;
  double get height => bottom - top;
}

/// Decodes `putImageData` payloads (base64, hex or JSON byte list).
Uint8List? decodeImageDataBytes(Object? raw, Object? encoding) {
  if (raw == null) return null;
  if (raw is List) {
    return Uint8List.fromList(
        raw.map((e) => e is num ? e.round().clamp(0, 255) : 0).toList());
  }
  if (raw is String && raw.isNotEmpty) {
    try {
      if ('${encoding ?? ''}'.toLowerCase() == 'hex' ||
          raw.length.isOdd ||
          !RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(raw)) {
        final hex = raw.replaceAll(RegExp(r'\s+'), '');
        final out = <int>[];
        for (var i = 0; i + 1 < hex.length; i += 2) {
          final v = int.tryParse(hex.substring(i, i + 2), radix: 16);
          out.add(v ?? 0);
        }
        return Uint8List.fromList(out);
      }
      return base64Decode(raw);
    } catch (_) {
      return null;
    }
  }
  return null;
}
