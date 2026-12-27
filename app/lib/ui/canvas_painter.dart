import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../canvas/gpu_canvas_backend.dart';
import '../canvas/gpu_webgl_executor.dart';
import '../canvas/pixel_buffer.dart';
import '../canvas/software_canvas_controller.dart';
import '../canvas/software_rasterizer.dart';
import 'text_direction.dart';

// ---------------------------------------------------------------------------
// Canvas 2D / WebGL scene command painter
// ---------------------------------------------------------------------------
//
// The Rust side records Canvas 2D (and minimal WebGL) operations as JSON
// commands on a `data-rb-canvas` attribute. This file replays those commands
// onto a Flutter [Canvas] and is intentionally free of widget/engine state so
// it can be unit-tested with a [ui.PictureRecorder].
// ---------------------------------------------------------------------------

/// Result of parsing a CSS color string or Canvas gradient/pattern payload.
Color parseCanvasColor(Object? raw, {Color fallback = const Color(0xFF000000)}) {
  if (raw == null) return fallback;
  if (raw is Map) {
    if (raw['type'] == 'linear' || raw['type'] == 'radial') {
      final stops = raw['stops'];
      if (stops is List && stops.isNotEmpty) {
        final first = stops.first;
        if (first is Map && first['color'] != null) {
          return parseCanvasColor(first['color'], fallback: fallback);
        }
      }
      return fallback;
    }
    if (raw['color'] != null) return parseCanvasColor(raw['color'], fallback: fallback);
    if (raw['fallback'] != null) return parseCanvasColor(raw['fallback'], fallback: fallback);
    return fallback;
  }
  var s = raw.toString().trim().toLowerCase();
  if (s.isEmpty || s == 'transparent') return const Color(0x00000000);
  switch (s) {
    case 'black':
      return const Color(0xFF000000);
    case 'white':
      return const Color(0xFFFFFFFF);
    case 'red':
      return const Color(0xFFFF0000);
    case 'green':
      return const Color(0xFF008000);
    case 'lime':
      return const Color(0xFF00FF00);
    case 'blue':
      return const Color(0xFF0000FF);
    case 'yellow':
      return const Color(0xFFFFFF00);
    case 'cyan':
    case 'aqua':
      return const Color(0xFF00FFFF);
    case 'magenta':
    case 'fuchsia':
      return const Color(0xFFFF00FF);
    case 'gray':
    case 'grey':
      return const Color(0xFF808080);
    case 'silver':
      return const Color(0xFFC0C0C0);
    case 'orange':
      return const Color(0xFFFFA500);
    case 'purple':
      return const Color(0xFF800080);
    case 'navy':
      return const Color(0xFF000080);
  }
  if (s.startsWith('#')) {
    var h = s.substring(1);
    if (h.length == 3 || h.length == 4) {
      h = h.split('').map((c) => '$c$c').join();
    }
    if (h.length == 6) {
      final v = int.tryParse('ff$h', radix: 16);
      return v == null ? fallback : Color(v);
    }
    if (h.length == 8) {
      // Canvas/CSS 8-digit hex is #RRGGBBAA.
      final v = int.tryParse(h, radix: 16);
      if (v == null) return fallback;
      final r = (v >> 24) & 0xff;
      final g = (v >> 16) & 0xff;
      final b = (v >> 8) & 0xff;
      final a = v & 0xff;
      return Color.fromARGB(a, r, g, b);
    }
    return fallback;
  }
  final rgbMatch =
      RegExp(r'^rgba?\(([^)]+)\)$').firstMatch(s);
  if (rgbMatch != null) {
    final parts = rgbMatch
        .group(1)!
        .split(',')
        .map((p) => p.trim())
        .toList();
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
    int a = 255;
    if (parts.length > 3) {
      var p = parts[3];
      var v = p.endsWith('%')
          ? (double.tryParse(p.substring(0, p.length - 1)) ?? 100) / 100
          : (double.tryParse(p) ?? 1);
      v = v.clamp(0.0, 1.0);
      a = (v * 255).round();
    }
    return Color.fromARGB(a, r, g, b);
  }
  final hslMatch = RegExp(r'^hsla?\(([^)]+)\)$').firstMatch(s);
  if (hslMatch != null) {
    final parts = hslMatch.group(1)!.split(',').map((p) => p.trim()).toList();
    if (parts.length >= 3) {
      final h = (double.tryParse(parts[0]) ?? 0) % 360;
      final sat = ((double.tryParse(parts[1].replaceAll('%', '')) ?? 0) / 100).clamp(0.0, 1.0);
      final light = ((double.tryParse(parts[2].replaceAll('%', '')) ?? 0) / 100).clamp(0.0, 1.0);
      final c = (1 - (2 * light - 1).abs()) * sat;
      final hp = h / 60.0;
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
      final m = light - c / 2;
      int ch(double v) => ((v + m) * 255).round().clamp(0, 255);
      int a = 255;
      if (parts.length > 3) {
        final av = double.tryParse(parts[3].replaceAll('%', ''));
        a = ((av == null ? 1 : (parts[3].endsWith('%') ? av / 100 : av)) * 255)
            .round()
            .clamp(0, 255);
      }
      return Color.fromARGB(a, ch(r1), ch(g1), ch(b1));
    }
  }
  return fallback;
}

/// Maps a Canvas/WebGL composite or CSS blend mode keyword to [BlendMode].
BlendMode parseCanvasComposite(String? raw) {
  switch ((raw ?? '').trim().toLowerCase()) {
    case 'source-over':
    case 'normal':
    case '':
      return BlendMode.srcOver;
    case 'source-in':
      return BlendMode.srcIn;
    case 'source-out':
      return BlendMode.srcOut;
    case 'source-atop':
      return BlendMode.srcATop;
    case 'destination-over':
      return BlendMode.dstOver;
    case 'destination-in':
      return BlendMode.dstIn;
    case 'destination-out':
    case 'erase':
      return BlendMode.dstOut;
    case 'destination-atop':
      return BlendMode.dstATop;
    case 'lighter':
    case 'plus-lighter':
      return BlendMode.plus;
    case 'copy':
      return BlendMode.src;
    case 'xor':
      return BlendMode.xor;
    case 'multiply':
      return BlendMode.multiply;
    case 'screen':
      return BlendMode.screen;
    case 'overlay':
      return BlendMode.overlay;
    case 'darken':
      return BlendMode.darken;
    case 'lighten':
      return BlendMode.lighten;
    case 'color-dodge':
      return BlendMode.colorDodge;
    case 'color-burn':
      return BlendMode.colorBurn;
    case 'hard-light':
      return BlendMode.hardLight;
    case 'soft-light':
      return BlendMode.softLight;
    case 'difference':
      return BlendMode.difference;
    case 'exclusion':
      return BlendMode.exclusion;
    case 'hue':
      return BlendMode.hue;
    case 'saturation':
      return BlendMode.saturation;
    case 'color':
      return BlendMode.color;
    case 'luminosity':
      return BlendMode.luminosity;
    default:
      return BlendMode.srcOver;
  }
}

/// Resolves a canvas image URL against a document base URL.
String resolveCanvasAssetUrl(String raw, String baseUrl) {
  final s = raw.trim();
  if (s.isEmpty) return s;
  final lower = s.toLowerCase();
  if (lower.startsWith('data:') ||
      lower.startsWith('http://') ||
      lower.startsWith('https://') ||
      lower.startsWith('blob:')) {
    return s;
  }
  if (baseUrl.isEmpty) return s;
  try {
    return Uri.parse(baseUrl).resolve(s).toString();
  } catch (_) {
    return s;
  }
}

/// Collects image URLs referenced by Canvas 2D `drawImage` / pattern commands,
/// including nested canvas-as-source snapshots. Used by the shell to
/// pre-decode images off the layout path.
List<String> collectCanvasImageUrls(
  List<Map<String, dynamic>> commands, {
  int maxDepth = 8,
}) {
  final out = <String>[];
  final seen = <String>{};
  void addUrl(Object? raw) {
    if (raw is! String) return;
    final s = raw.trim();
    if (s.isEmpty) return;
    if (seen.add(s)) out.add(s);
  }

  void visitStyle(Object? style) {
    if (style is! Map) return;
    if (style['type'] == 'pattern') {
      final img = style['image'];
      if (img is Map) addUrl(img['src']);
      addUrl(style['src']);
    }
  }

  void visit(List<dynamic> list, int depth) {
    if (depth > maxDepth) return;
    for (final item in list) {
      if (item is! Map) continue;
      final cmd = Map<String, dynamic>.from(item);
      visitStyle(cmd['fill']);
      visitStyle(cmd['stroke']);
      if (cmd['op'] == 'drawImage' && cmd['kind'] == 'image') {
        addUrl(cmd['src']);
      }
      final nested = cmd['commands'];
      if (nested is List) visit(nested, depth + 1);
    }
  }

  visit(commands, 0);
  return out;
}

String _resolveCanvasUrl(
  String raw, {
  String baseUrl = '',
  String Function(String raw)? resolveUrl,
}) {
  if (resolveUrl != null) {
    try {
      final r = resolveUrl(raw);
      if (r.isNotEmpty) return r;
    } catch (_) {}
  }
  return resolveCanvasAssetUrl(raw, baseUrl);
}

/// Rasterizes a command recording on the CPU and returns the RGBA pixel grid.
///
/// Image sources can be provided as already-decoded [pixelImages] keyed by raw
/// or resolved URL. For text, pass [textRasterizer] (or use
/// [rasterizeCanvasCommandsWithFlutterText] to inject the Flutter TextPainter
/// adapter asynchronously); otherwise the built-in 5x7 bitmap fallback is used.
PixelBuffer rasterizeCanvasCommandsSoftware(
  int width,
  int height,
  List<Map<String, dynamic>> commands, {
  double opacity = 1.0,
  Map<String, PixelBuffer>? pixelImages,
  String baseUrl = '',
  String Function(String raw)? resolveUrl,
  SoftwareTextRasterizer? textRasterizer,
  void Function(String url)? onImageNeeded,
  void Function(String message)? logger,
}) {
  final w = width < 1 ? 1 : width;
  final h = height < 1 ? 1 : height;
  final controller = SoftwareCanvasController(
    width: w,
    height: h,
    images: pixelImages,
    resolveUrl: (raw) =>
        _resolveCanvasUrl(raw, baseUrl: baseUrl, resolveUrl: resolveUrl),
    textRasterizer: textRasterizer,
    onImageNeeded: onImageNeeded,
    logger: logger,
  );
  return controller.renderCommands(commands, opacity: opacity);
}

/// Converts Flutter [ui.Image] objects into straight-alpha [PixelBuffer]s for
/// software patterns, `drawImage`, and offscreen snapshots. Async because
/// `ui.Image.toByteData` is asynchronous.
Future<Map<String, PixelBuffer>> pixelBuffersFromUiImages(
  Map<String, ui.Image> images,
) async {
  final out = <String, PixelBuffer>{};
  for (final entry in images.entries) {
    final image = entry.value;
    try {
      final data =
          await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      if (data == null) continue;
      final bytes = Uint8List.fromList(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
      if (bytes.length < image.width * image.height * 4) continue;
      out[entry.key] =
          PixelBuffer.fromRgba(image.width, image.height, bytes);
    } catch (_) {
      // Skip images that cannot be read back in this backend.
    }
  }
  return out;
}

Future<PixelBuffer> _renderSoftwareTextRequestWithFlutter(
  SoftwareTextRequest req,
  int width,
  int height, {
  String baseUrl = '',
  String Function(String raw)? resolveUrl,
  Map<String, ui.Image> images = const {},
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(
    recorder,
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
  );
  canvas.save();
  canvas.clipRect(Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()));
  canvas.transform(_matToFloat64(req.matrix));
  final ctx = _CanvasPaintContext(
    opacity: req.opacity,
    images: images,
    baseUrl: baseUrl,
    resolveUrl: resolveUrl,
    onImageNeeded: null,
    canvasWidth: width.toDouble(),
    canvasHeight: height.toDouble(),
  );
  _paintCanvasText(
    canvas,
    Map<String, dynamic>.from(req.command),
    req.stroke,
    req.commandAlpha * req.opacity,
    req.commandAlpha,
    ctx,
    null,
  );
  canvas.restore();
  final picture = recorder.endRecording();
  final image = picture.toImageSync(width, height);
  try {
    final data =
        await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
    if (data == null) return PixelBuffer(width, height);
    final bytes = Uint8List.fromList(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
    return PixelBuffer(width, height,
        data: bytes.length >= width * height * 4
            ? Uint8List.fromList(bytes.sublist(0, width * height * 4))
            : Uint8List(width * height * 4));
  } finally {
    image.dispose();
    picture.dispose();
  }
}

/// Async variant of [rasterizeCanvasCommandsSoftware] that renders text with
/// the existing Flutter [TextPainter] path (including fonts, shadows and
/// gradients) and composites the resulting full-canvas glyph buffers into the
/// CPU pixel grid. Requires a Flutter binding (e.g. widget tests / app shell).
Future<PixelBuffer> rasterizeCanvasCommandsWithFlutterText(
  int width,
  int height,
  List<Map<String, dynamic>> commands, {
  double opacity = 1.0,
  Map<String, PixelBuffer>? pixelImages,
  Map<String, ui.Image>? images,
  String baseUrl = '',
  String Function(String raw)? resolveUrl,
  void Function(String url)? onImageNeeded,
  void Function(String message)? logger,
}) async {
  final w = width < 1 ? 1 : width;
  final h = height < 1 ? 1 : height;
  final combined = <String, PixelBuffer>{...?pixelImages};
  if (images != null && images.isNotEmpty) {
    combined.addAll(await pixelBuffersFromUiImages(images));
  }
  String resolve(String raw) =>
      _resolveCanvasUrl(raw, baseUrl: baseUrl, resolveUrl: resolveUrl);
  final requests = <SoftwareTextRequest>[];
  final probe = SoftwareCanvasController(
    width: w,
    height: h,
    images: combined,
    resolveUrl: resolve,
    onImageNeeded: onImageNeeded,
    logger: logger,
  );
  probe.renderCommands(
    commands,
    opacity: opacity,
    overrideTextRasterizer: (raster, req) {
      requests.add(req);
    },
  );
  final textBuffers = <PixelBuffer>[];
  for (final req in requests) {
    textBuffers.add(await _renderSoftwareTextRequestWithFlutter(
      req,
      w,
      h,
      baseUrl: baseUrl,
      resolveUrl: resolveUrl,
      images: images ?? const {},
    ));
  }
  var index = 0;
  final controller = SoftwareCanvasController(
    width: w,
    height: h,
    images: combined,
    resolveUrl: resolve,
    onImageNeeded: onImageNeeded,
    logger: logger,
  );
  return controller.renderCommands(
    commands,
    opacity: opacity,
    overrideTextRasterizer: (raster, req) {
      final i = index++;
      if (i >= textBuffers.length) return;
      raster.compositeDeviceBuffer(
        textBuffers[i],
        composite: parseSoftwareComposite(req.composite),
      );
    },
  );
}

/// Paints a Canvas 2D / WebGL command list inside [boxRect].
///
/// Coordinates are relative to the top-left of [boxRect]. Image commands are
/// resolved through [images] (keyed by absolute URL and/or raw `src`), using
/// [resolveUrl] / [baseUrl] to look up relative URLs. Missing images invoke
/// [onImageNeeded] so the shell can start decoding without blocking paint.
///
/// When [gpuBackend] is supplied and available (see
/// [GpuCanvasBackend.probe]) and [enableGpuBackend] is true, optional GPU
/// paths are used: linear/radial gradient `fillRect` via the custom fragment
/// shader or native Flutter gradient, filtered `drawImage` via fragment
/// shader or ColorFilter/ImageFilter, and `webgl*` command streams via
/// [GpuWebGlExecutor] (falling back to the software buffer when the stream is
/// unsupported). Passing no backend preserves the legacy painter/software
/// behavior exactly.
void paintCanvasCommands(
  Canvas canvas,
  Rect boxRect,
  List<Map<String, dynamic>> commands, {
  double opacity = 1.0,
  Map<String, ui.Image>? images,
  String baseUrl = '',
  String Function(String raw)? resolveUrl,
  void Function(String url)? onImageNeeded,
  Map<String, PixelBuffer>? pixelImages,
  SoftwareCanvasController? softwareController,
  void Function(PixelBuffer frame)? onSoftwareFrame,
  SoftwareTextRasterizer? softwareTextRasterizer,
  bool rasterizeSoftware = false,
  GpuCanvasBackend? gpuBackend,
  bool enableGpuBackend = true,
}) {
  if (commands.isEmpty) return;
  final effectiveGpu =
      enableGpuBackend && gpuBackend != null && gpuBackend.available
          ? gpuBackend
          : null;
  final wantsSoftware = rasterizeSoftware ||
      softwareController != null ||
      onSoftwareFrame != null;
  if (wantsSoftware) {
    final sw = boxRect.width.round() < 1 ? 1 : boxRect.width.round();
    final sh = boxRect.height.round() < 1 ? 1 : boxRect.height.round();
    final effOpacity = opacity.clamp(0.0, 1.0).toDouble();
    PixelBuffer frame;
    if (softwareController != null) {
      if (softwareController.width != sw || softwareController.height != sh) {
        softwareController.resize(sw, sh);
      }
      softwareController.onImageNeeded ??= onImageNeeded;
      softwareController.resolveUrl ??= (raw) => _resolveCanvasUrl(
          raw, baseUrl: baseUrl, resolveUrl: resolveUrl);
      frame = softwareController.renderCommands(
        commands,
        opacity: effOpacity,
        extraImages: pixelImages,
        overrideTextRasterizer: softwareTextRasterizer,
      );
    } else {
      final controller = SoftwareCanvasController(
        width: sw,
        height: sh,
        images: pixelImages,
        resolveUrl: (raw) => _resolveCanvasUrl(
            raw, baseUrl: baseUrl, resolveUrl: resolveUrl),
        textRasterizer: softwareTextRasterizer,
        onImageNeeded: onImageNeeded,
      );
      frame = controller.renderCommands(commands, opacity: effOpacity);
    }
    onSoftwareFrame?.call(frame);
  }
  final ctx = _CanvasPaintContext(
    opacity: opacity.clamp(0.0, 1.0),
    images: images ?? const {},
    baseUrl: baseUrl,
    resolveUrl: resolveUrl,
    onImageNeeded: onImageNeeded,
    canvasWidth: boxRect.width,
    canvasHeight: boxRect.height,
    gpuBackend: effectiveGpu,
  );
  canvas.save();
  canvas.clipRect(boxRect);
  canvas.translate(boxRect.left, boxRect.top);
  if (effectiveGpu != null && _isWebGlCommandList(commands)) {
    final sw = boxRect.width.round() < 1 ? 1 : boxRect.width.round();
    final sh = boxRect.height.round() < 1 ? 1 : boxRect.height.round();
    final executor = GpuWebGlExecutor(
      width: sw,
      height: sh,
      backend: effectiveGpu,
    );
    final execution = executor.execute(commands, opacity: opacity);
    if (execution.usedGpu) {
      execution.paint(
        canvas,
        effectiveGpu,
        target: Rect.fromLTWH(0, 0, boxRect.width, boxRect.height),
        opacity: opacity.clamp(0.0, 1.0),
      );
      canvas.restore();
      return;
    }
    // CPU fallback: blit the already-rendered software WebGL buffer.
    try {
      final img = uiImageFromPixelBuffer(execution.softwareBuffer);
      canvas.drawImageRect(
        img,
        Rect.fromLTWH(
            0, 0, img.width.toDouble(), img.height.toDouble()),
        Rect.fromLTWH(0, 0, boxRect.width, boxRect.height),
        Paint()..filterQuality = FilterQuality.medium,
      );
      img.dispose();
      canvas.restore();
      return;
    } catch (_) {
      // Fall through to the legacy Flutter painter path below.
    }
  }
  _paintCommandList(canvas, commands, ctx, 0);
  canvas.restore();
}

bool _isWebGlCommandList(List<Map<String, dynamic>> commands) {
  var sawWebGl = false;
  for (final cmd in commands) {
    final op = '${cmd['op'] ?? ''}';
    if (op.startsWith('webgl')) {
      sawWebGl = true;
      continue;
    }
    if (op == 'save' || op == 'restore' || op == 'clear') continue;
    return false;
  }
  return sawWebGl;
}

class _CanvasPaintContext {
  final double opacity;
  final Map<String, ui.Image> images;
  final String baseUrl;
  final String Function(String raw)? resolveUrl;
  final void Function(String url)? onImageNeeded;
  final double canvasWidth;
  final double canvasHeight;
  final GpuCanvasBackend? gpuBackend;

  const _CanvasPaintContext({
    required this.opacity,
    required this.images,
    required this.baseUrl,
    this.resolveUrl,
    this.onImageNeeded,
    required this.canvasWidth,
    required this.canvasHeight,
    this.gpuBackend,
  });

  String resolve(String raw) {
    if (resolveUrl != null) {
      try {
        final r = resolveUrl!(raw);
        if (r.isNotEmpty) return r;
      } catch (_) {}
    }
    return resolveCanvasAssetUrl(raw, baseUrl);
  }

  ui.Image? findImage(Object? rawSrc) {
    if (rawSrc is! String || rawSrc.trim().isEmpty) return null;
    final raw = rawSrc.trim();
    final resolved = resolve(raw);
    final img = images[resolved] ?? images[raw];
    if (img != null) return img;
    onImageNeeded?.call(resolved);
    return null;
  }

  _CanvasPaintContext nested({
    double? opacity,
    double? canvasWidth,
    double? canvasHeight,
  }) {
    return _CanvasPaintContext(
      opacity: opacity ?? this.opacity,
      images: images,
      baseUrl: baseUrl,
      resolveUrl: resolveUrl,
      onImageNeeded: onImageNeeded,
      canvasWidth: canvasWidth ?? this.canvasWidth,
      canvasHeight: canvasHeight ?? this.canvasHeight,
      gpuBackend: gpuBackend,
    );
  }
}

// 2D affine matrices are stored as [a, b, c, d, e, f] matching Canvas2D:
//   x' = a*x + c*y + e
//   y' = b*x + d*y + f
List<double> _matMul(List<double> m, List<double> n) => [
      m[0] * n[0] + m[2] * n[1],
      m[1] * n[0] + m[3] * n[1],
      m[0] * n[2] + m[2] * n[3],
      m[1] * n[2] + m[3] * n[3],
      m[0] * n[4] + m[2] * n[5] + m[4],
      m[1] * n[4] + m[3] * n[5] + m[5],
    ];

List<double>? _matInverse(List<double> m) {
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

Float64List _matToFloat64(List<double> m) => Float64List.fromList([
      m[0], m[1], 0, 0,
      m[2], m[3], 0, 0,
      0, 0, 1, 0,
      m[4], m[5], 0, 1,
    ]);

bool _isIdentity(List<double> m) =>
    (m[0] - 1).abs() < 1e-12 &&
    m[1].abs() < 1e-12 &&
    m[2].abs() < 1e-12 &&
    (m[3] - 1).abs() < 1e-12 &&
    m[4].abs() < 1e-12 &&
    m[5].abs() < 1e-12;

List<double>? _parseMatrix(Object? raw) {
  if (raw is List && raw.length >= 6) {
    final out = <double>[];
    for (var i = 0; i < 6; i++) {
      final v = raw[i];
      out.add(v is num ? v.toDouble() : double.tryParse('$v') ?? 0.0);
    }
    return out;
  }
  if (raw is Map) {
    final keys = ['a', 'b', 'c', 'd', 'e', 'f'];
    if (keys.any((k) => raw.containsKey(k))) {
      return keys
          .map((k) => raw[k] is num ? (raw[k] as num).toDouble() : 0.0)
          .toList();
    }
    final keys2 = ['m11', 'm12', 'm21', 'm22', 'm41', 'm42'];
    if (keys2.any((k) => raw.containsKey(k))) {
      return keys2
          .map((k) => raw[k] is num ? (raw[k] as num).toDouble() : 0.0)
          .toList();
    }
  }
  return null;
}

double _d(Object? v, [double fallback = 0.0]) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? fallback;
  return fallback;
}

Color _withOpacity(Color c, double alpha) =>
    c.withValues(alpha: (c.a * alpha).clamp(0.0, 1.0));

Path _buildCanvasPath(List<dynamic> segs) {
  final p = Path();
  for (final seg in segs) {
    if (seg is! List || seg.isEmpty) continue;
    final kind = '${seg[0]}';
    if (kind == 'M' && seg.length >= 3) {
      p.moveTo(_d(seg[1]), _d(seg[2]));
    } else if (kind == 'L' && seg.length >= 3) {
      p.lineTo(_d(seg[1]), _d(seg[2]));
    } else if (kind == 'Q' && seg.length >= 5) {
      p.quadraticBezierTo(
          _d(seg[1]), _d(seg[2]), _d(seg[3]), _d(seg[4]));
    } else if (kind == 'C' && seg.length >= 7) {
      p.cubicTo(_d(seg[1]), _d(seg[2]), _d(seg[3]), _d(seg[4]), _d(seg[5]),
          _d(seg[6]));
    } else if (kind == 'A' && seg.length >= 6) {
      final cx = _d(seg[1]);
      final cy = _d(seg[2]);
      final r = _d(seg[3]).abs();
      final a0 = _d(seg[4]);
      final a1 = _d(seg[5]);
      final ccw = seg.length > 6 && _d(seg[6]) != 0;
      if (r <= 0) continue;
      final oval = Rect.fromCircle(center: Offset(cx, cy), radius: r);
      var delta = a1 - a0;
      if (ccw) delta = -delta;
      if (delta.abs() >= math.pi * 2 - 1e-6) {
        p.addOval(oval);
      } else if (delta.abs() > 1e-6) {
        p.arcTo(oval, a0, delta, false);
      }
    } else if (kind == 'E' && seg.length >= 7) {
      final cx = _d(seg[1]);
      final cy = _d(seg[2]);
      final rx = _d(seg[3]).abs();
      final ry = _d(seg[4]).abs();
      final a0 = _d(seg[5]);
      final a1 = _d(seg[6]);
      final ccw = seg.length > 7 && _d(seg[7]) != 0;
      if (rx <= 0 || ry <= 0) continue;
      final oval = Rect.fromCenter(
          center: Offset(cx, cy), width: rx * 2, height: ry * 2);
      var delta = a1 - a0;
      if (ccw) delta = -delta;
      if (delta.abs() >= math.pi * 2 - 1e-6) {
        p.addOval(oval);
      } else if (delta.abs() > 1e-6) {
        p.arcTo(oval, a0, delta, false);
      }
    } else if (kind == 'Z') {
      p.close();
    }
  }
  return p;
}

List<Color> _gradientColors(List<dynamic> stops, double alpha) {
  return stops.map((s) {
    if (s is Map) {
      return _withOpacity(
          parseCanvasColor(s['color']), alpha);
    }
    return _withOpacity(const Color(0xFF000000), alpha);
  }).toList();
}

List<double> _gradientOffsets(List<dynamic> stops) {
  final offsets = stops.map((s) {
    if (s is Map) return _d(s['offset']).clamp(0.0, 1.0).toDouble();
    return 0.0;
  }).toList();
  for (var i = 1; i < offsets.length; i++) {
    if (offsets[i] < offsets[i - 1]) offsets[i] = offsets[i - 1];
  }
  return offsets;
}

ui.Shader? _gradientShader(Map style, double alpha) {
  final rawStops = style['stops'];
  if (rawStops is! List || rawStops.isEmpty) return null;
  final stops = rawStops.whereType<Map>().toList();
  if (stops.isEmpty) return null;
  // Ensure stops are sorted by offset.
  stops.sort((a, b) => _d(a['offset']).compareTo(_d(b['offset'])));
  final colors = _gradientColors(stops, alpha);
  var offsets = _gradientOffsets(stops);
  if (colors.length == 1) {
    colors.add(colors.first);
    offsets = [0.0, 1.0];
  }
  final type = '${style['type'] ?? 'linear'}';
  try {
    if (type == 'radial') {
      final x0 = _d(style['x0']);
      final y0 = _d(style['y0']);
      final r0 = _d(style['r0']).abs();
      final x1 = _d(style['x1']);
      final y1 = _d(style['y1']);
      final r1 = _d(style['r1']).abs();
      if (r1 <= 0) return null;
      final focal = Offset(x0, y0);
      final center = Offset(x1, y1);
      final col = _gradientTileColors(colors);
      if (focal == center && r0 == 0) {
        return ui.Gradient.radial(center, r1, colors, offsets);
      }
      return ui.Gradient.radial(
        center,
        r1,
        col,
        offsets,
        TileMode.clamp,
        null,
        focal,
        math.min(r0, r1),
      );
    }
    final from = Offset(_d(style['x0']), _d(style['y0']));
    final to = Offset(_d(style['x1']), _d(style['y1']));
    if (from == to) return null;
    return ui.Gradient.linear(from, to, colors, offsets);
  } catch (_) {
    return null;
  }
}

List<Color> _gradientTileColors(List<Color> colors) => colors;

ui.Shader? _patternShader(Map style, _CanvasPaintContext ctx) {
  final img = style['image'];
  String? src;
  if (img is Map) {
    if (img['kind'] == 'image') src = img['src']?.toString();
    if (src == null && img['src'] != null) src = img['src'].toString();
  }
  src ??= style['src']?.toString();
  final image = ctx.findImage(src);
  if (image == null) return null;
  final repeat = '${style['repeat'] ?? 'repeat'}'.toLowerCase();
  final TileMode tmx = (repeat == 'repeat' || repeat == 'repeat-x')
      ? TileMode.repeated
      : TileMode.clamp;
  final TileMode tmy = (repeat == 'repeat' || repeat == 'repeat-y')
      ? TileMode.repeated
      : TileMode.clamp;
  try {
    return ui.ImageShader(
      image,
      tmx,
      tmy,
      Float64List.fromList([
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
      ]),
      filterQuality: FilterQuality.medium,
    );
  } catch (_) {
    return null;
  }
}

Paint _paintForStyle(
  Object? style, {
  required double alpha,
  required bool stroke,
  required _CanvasPaintContext ctx,
  double strokeWidth = 1.0,
  String? lineCap,
  String? lineJoin,
  double miterLimit = 10.0,
  String? composite,
  bool ignoreOpacityForPattern = false,
}) {
  final paint = Paint()
    ..isAntiAlias = true
    ..style = stroke ? PaintingStyle.stroke : PaintingStyle.fill
    ..blendMode = parseCanvasComposite(composite);
  if (stroke) {
    paint.strokeWidth = strokeWidth <= 0 ? 1.0 : strokeWidth;
    switch ((lineCap ?? 'butt').toLowerCase()) {
      case 'round':
        paint.strokeCap = StrokeCap.round;
        break;
      case 'square':
        paint.strokeCap = StrokeCap.square;
        break;
      default:
        paint.strokeCap = StrokeCap.butt;
    }
    switch ((lineJoin ?? 'miter').toLowerCase()) {
      case 'round':
        paint.strokeJoin = StrokeJoin.round;
        break;
      case 'bevel':
        paint.strokeJoin = StrokeJoin.bevel;
        break;
      default:
        paint.strokeJoin = StrokeJoin.miter;
    }
    paint.strokeMiterLimit = miterLimit <= 0 ? 4.0 : miterLimit;
  }
  var resolved = false;
  if (style is Map) {
    final type = '${style['type'] ?? ''}';
    if (type == 'linear' || type == 'radial') {
      final shader = _gradientShader(style, alpha);
      if (shader != null) {
        paint.shader = shader;
      } else {
        paint.color = _withOpacity(
            parseCanvasColor(style), alpha);
      }
      resolved = true;
    } else if (type == 'pattern') {
      final shader = _patternShader(style, ctx);
      if (shader != null) {
        paint.shader = shader;
        if (!ignoreOpacityForPattern && alpha < 0.999) {
          paint.colorFilter = ColorFilter.mode(
            Color.fromRGBO(255, 255, 255, alpha.clamp(0.0, 1.0)),
            BlendMode.modulate,
          );
        }
      } else {
        paint.color = _withOpacity(
            parseCanvasColor(style['fallback'] ?? style['src']), alpha);
      }
      resolved = true;
    } else if (style['color'] != null) {
      paint.color = _withOpacity(parseCanvasColor(style['color']), alpha);
      resolved = true;
    }
  }
  if (!resolved) {
    paint.color = _withOpacity(parseCanvasColor(style), alpha);
  }
  return paint;
}

class _ShadowSpec {
  final Color color;
  final double blur;
  final double dx;
  final double dy;
  const _ShadowSpec(this.color, this.blur, this.dx, this.dy);
}

_ShadowSpec? _shadowFromCommand(
    Map<String, dynamic> cmd, double alpha, double boxOpacity) {
  final raw = '${cmd['shadowColor'] ?? ''}'.trim();
  if (raw.isEmpty) return null;
  final color = parseCanvasColor(raw);
  if (color.a <= 0) return null;
  final blur = _d(cmd['shadowBlur']);
  final dx = _d(cmd['shadowOffsetX']);
  final dy = _d(cmd['shadowOffsetY']);
  if (blur <= 0 && dx == 0 && dy == 0) return null;
  return _ShadowSpec(
    _withOpacity(color, alpha * boxOpacity),
    blur,
    dx,
    dy,
  );
}

void _drawShadowRect(
  Canvas canvas,
  Rect rr,
  _ShadowSpec shadow,
  BlendMode blend, {
  bool stroke = false,
  double strokeWidth = 1,
  StrokeCap cap = StrokeCap.butt,
  StrokeJoin join = StrokeJoin.miter,
  double miterLimit = 4,
}) {
  final sp = Paint()
    ..color = shadow.color
    ..blendMode = blend
    ..style = stroke ? PaintingStyle.stroke : PaintingStyle.fill
    ..strokeWidth = strokeWidth
    ..strokeCap = cap
    ..strokeJoin = join
    ..strokeMiterLimit = miterLimit;
  if (shadow.blur > 0) {
    sp.maskFilter =
        ui.MaskFilter.blur(BlurStyle.normal, math.max(0.01, shadow.blur / 2));
  }
  canvas.drawRect(rr.shift(Offset(shadow.dx, shadow.dy)), sp);
}

void _drawShadowPath(
  Canvas canvas,
  Path p,
  _ShadowSpec shadow,
  BlendMode blend, {
  bool stroke = false,
  double strokeWidth = 1,
  StrokeCap cap = StrokeCap.butt,
  StrokeJoin join = StrokeJoin.miter,
  double miterLimit = 4,
}) {
  final sp = Paint()
    ..color = shadow.color
    ..blendMode = blend
    ..style = stroke ? PaintingStyle.stroke : PaintingStyle.fill
    ..strokeWidth = strokeWidth
    ..strokeCap = cap
    ..strokeJoin = join
    ..strokeMiterLimit = miterLimit;
  if (shadow.blur > 0) {
    sp.maskFilter =
        ui.MaskFilter.blur(BlurStyle.normal, math.max(0.01, shadow.blur / 2));
  }
  canvas.save();
  canvas.translate(shadow.dx, shadow.dy);
  canvas.drawPath(p, sp);
  canvas.restore();
}

void _paintCommandList(
  Canvas canvas,
  List<Map<String, dynamic>> commands,
  _CanvasPaintContext ctx,
  int depth,
) {
  if (depth > 8) return;
  final saves = <List<double>>[];
  var currentMatrix = [1.0, 0.0, 0.0, 1.0, 0.0, 0.0];
  var pendingRestores = 0;

  void applyTransformDelta(List<double> delta) {
    if (_isIdentity(delta)) return;
    canvas.transform(_matToFloat64(delta));
  }

  for (final raw in commands) {
    final cmd = raw;
    final op = '${cmd['op'] ?? ''}';
    final cmdAlpha = _d(cmd['alpha'] is num ? cmd['alpha'] : 1.0).clamp(0.0, 1.0);
    final alpha = cmdAlpha * ctx.opacity;
    final composite = cmd['composite'] as String?;
    final blend = parseCanvasComposite(composite);
    switch (op) {
      case 'save':
        saves.add(List<double>.of(currentMatrix));
        canvas.save();
        pendingRestores++;
        break;
      case 'restore':
        if (saves.isNotEmpty) {
          canvas.restore();
          currentMatrix = saves.removeLast();
          pendingRestores--;
        }
        break;
      case 'transform':
      case 'setTransform':
        final mode = op == 'setTransform'
            ? 'set'
            : '${cmd['mode'] ?? 'mul'}';
        final m = _parseMatrix(cmd['m'] ?? cmd);
        if (m == null) break;
        if (mode == 'set') {
          final inv = _matInverse(currentMatrix);
          if (inv != null) {
            applyTransformDelta(_matMul(inv, m));
          }
          currentMatrix = List<double>.of(m);
        } else {
          applyTransformDelta(m);
          currentMatrix = _matMul(currentMatrix, m);
        }
        break;
      case 'translate':
        final m = [1.0, 0.0, 0.0, 1.0, _d(cmd['x']), _d(cmd['y'])];
        applyTransformDelta(m);
        currentMatrix = _matMul(currentMatrix, m);
        break;
      case 'rotate':
        final a = _d(cmd['angle'] ?? cmd['rad']);
        final c = math.cos(a), s = math.sin(a);
        final m = [c, s, -s, c, 0.0, 0.0];
        applyTransformDelta(m);
        currentMatrix = _matMul(currentMatrix, m);
        break;
      case 'scale':
        final sx = _d(cmd['x'] ?? cmd['sx'], 1.0);
        final sy = _d(cmd['y'] ?? cmd['sy'], sx);
        final m = [sx, 0.0, 0.0, sy, 0.0, 0.0];
        applyTransformDelta(m);
        currentMatrix = _matMul(currentMatrix, m);
        break;
      case 'clear':
        final rr = Rect.fromLTWH(
            _d(cmd['x']), _d(cmd['y']), _d(cmd['w']), _d(cmd['h']));
        canvas.drawRect(rr, Paint()..blendMode = BlendMode.clear);
        break;
      case 'fillRect':
        final rr = Rect.fromLTWH(
            _d(cmd['x']), _d(cmd['y']), _d(cmd['w']), _d(cmd['h']));
        final paint = _paintForStyle(
          cmd['fill'],
          alpha: alpha,
          stroke: false,
          ctx: ctx,
          composite: composite,
        );
        final shadow = _shadowFromCommand(cmd, cmdAlpha, ctx.opacity);
        if (shadow != null) {
          _drawShadowRect(canvas, rr, shadow, blend);
        }
        final fill = cmd['fill'];
        if (ctx.gpuBackend != null &&
            fill is Map &&
            _isIdentity(currentMatrix) &&
            (fill['type'] == 'linear' || fill['type'] == 'radial')) {
          final painted = ctx.gpuBackend!.paintGradientRect(
            canvas,
            rr,
            Map<String, dynamic>.from(fill),
            alpha: alpha,
            blendMode: blend,
            parseColor: parseCanvasColor,
          );
          if (painted) break;
        }
        canvas.drawRect(rr, paint);
        break;
      case 'strokeRect':
        final rr = Rect.fromLTWH(
            _d(cmd['x']), _d(cmd['y']), _d(cmd['w']), _d(cmd['h']));
        final sw = math.max(0.0, _d(cmd['sw'], 1.0));
        final paint = _paintForStyle(
          cmd['stroke'],
          alpha: alpha,
          stroke: true,
          ctx: ctx,
          strokeWidth: sw,
          lineCap: cmd['lineCap']?.toString(),
          lineJoin: cmd['lineJoin']?.toString(),
          miterLimit: _d(cmd['miterLimit'], 10.0),
          composite: composite,
        );
        final shadow = _shadowFromCommand(cmd, cmdAlpha, ctx.opacity);
        if (shadow != null) {
          _drawShadowRect(canvas, rr, shadow, blend,
              stroke: true,
              strokeWidth: sw,
              cap: paint.strokeCap,
              join: paint.strokeJoin,
              miterLimit: paint.strokeMiterLimit);
        }
        canvas.drawRect(rr, paint);
        break;
      case 'fillPath':
      case 'strokePath':
        final segs = (cmd['path'] as List?) ?? const [];
        final p = _buildCanvasPath(segs);
        final isStroke = op == 'strokePath';
        final sw = math.max(0.0, _d(cmd['sw'], 1.0));
        final paint = _paintForStyle(
          isStroke ? cmd['stroke'] : cmd['fill'],
          alpha: alpha,
          stroke: isStroke,
          ctx: ctx,
          strokeWidth: sw,
          lineCap: cmd['lineCap']?.toString(),
          lineJoin: cmd['lineJoin']?.toString(),
          miterLimit: _d(cmd['miterLimit'], 10.0),
          composite: composite,
        );
        final shadow = _shadowFromCommand(cmd, cmdAlpha, ctx.opacity);
        if (shadow != null) {
          _drawShadowPath(canvas, p, shadow, blend,
              stroke: isStroke,
              strokeWidth: sw,
              cap: paint.strokeCap,
              join: paint.strokeJoin,
              miterLimit: paint.strokeMiterLimit);
        }
        canvas.drawPath(p, paint);
        break;
      case 'clip':
        final segs = (cmd['path'] as List?) ?? const [];
        canvas.clipPath(_buildCanvasPath(segs),
            doAntiAlias: true);
        break;
      case 'fillText':
      case 'strokeText':
        _paintCanvasText(canvas, cmd, op == 'strokeText', alpha, cmdAlpha,
            ctx, composite);
        break;
      case 'drawImage':
        _paintCanvasDrawImage(canvas, cmd, alpha, ctx, depth, composite);
        break;
      case 'putImageData':
        _paintPutImageData(canvas, cmd, ctx, currentMatrix);
        break;
      case 'webglClear':
        _paintWebglClear(canvas, cmd, ctx);
        break;
      case 'webglDraw':
        _paintWebglDraw(canvas, cmd, ctx);
        break;
      default:
        break;
    }
  }
  while (pendingRestores > 0) {
    canvas.restore();
    pendingRestores--;
  }
}

void _paintCanvasText(
  Canvas canvas,
  Map<String, dynamic> cmd,
  bool stroke,
  double alpha,
  double cmdAlpha,
  _CanvasPaintContext ctx,
  String? composite,
) {
  final text = '${cmd['text'] ?? ''}';
  if (text.isEmpty) return;
  final font = '${cmd['font'] ?? '10px sans-serif'}';
  final sizeMatch = RegExp(r'([0-9.]+)px', caseSensitive: false).firstMatch(font);
  final fontSize = sizeMatch == null
      ? 10.0
      : (double.tryParse(sizeMatch.group(1)!) ?? 10.0);
  final lower = font.toLowerCase();
  final bold = lower.contains('bold') ||
      (() {
        final m = RegExp(r'(?:^|\s)([6-9]00)(?:\s|$)').firstMatch(lower);
        return m != null;
      })();
  final italic = lower.contains('italic') || lower.contains('oblique');
  final monospace = lower.contains('monospace') || lower.contains('courier');
  final paint = _paintForStyle(
    stroke ? cmd['stroke'] : cmd['fill'],
    alpha: alpha,
    stroke: stroke,
    ctx: ctx,
    strokeWidth: math.max(1.0, _d(cmd['sw'], 1.0)),
    composite: composite,
  );
  final shadows = <Shadow>[];
  final shadow = _shadowFromCommand(cmd, cmdAlpha, ctx.opacity);
  if (shadow != null) {
    shadows.add(Shadow(
      color: shadow.color,
      offset: Offset(shadow.dx, shadow.dy),
      blurRadius: shadow.blur,
    ));
  }
  final baseStyle = TextStyle(
    fontSize: fontSize <= 0 ? 10.0 : fontSize,
    fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
    fontStyle: italic ? FontStyle.italic : FontStyle.normal,
    fontFamily: monospace ? 'monospace' : null,
    fontFamilyFallback: fontFamilyFallback,
    shadows: shadows.isEmpty ? null : shadows,
  );
  final TextStyle style;
  if (paint.shader != null ||
      stroke ||
      paint.colorFilter != null ||
      paint.maskFilter != null) {
    style = baseStyle.copyWith(foreground: paint);
  } else {
    style = baseStyle.copyWith(color: paint.color);
  }
  final direction = detectTextDirection(text);
  final tp = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: direction,
  )..layout();
  var tx = _d(cmd['x']);
  final align = '${cmd['align'] ?? 'start'}'.toLowerCase();
  if (align == 'center') tx -= tp.width / 2;
  final physicalRight = align == 'right' ||
      (align == 'end' && direction == TextDirection.ltr) ||
      (align == 'start' && direction == TextDirection.rtl);
  if (physicalRight) tx -= tp.width;
  final y = _d(cmd['y']);
  final baseline = '${cmd['baseline'] ?? 'alphabetic'}'.toLowerCase();
  double ty;
  if (baseline == 'top' || baseline == 'hanging') {
    ty = y;
  } else if (baseline == 'middle') {
    ty = y - tp.height / 2;
  } else if (baseline == 'bottom' || baseline == 'ideographic') {
    ty = y - tp.height;
  } else {
    final dist = tp.computeDistanceToActualBaseline(TextBaseline.alphabetic);
    ty = y - (dist.isFinite ? dist : tp.height);
  }
  tp.paint(canvas, Offset(tx, ty));
}

void _paintCanvasDrawImage(
  Canvas canvas,
  Map<String, dynamic> cmd,
  double alpha,
  _CanvasPaintContext ctx,
  int depth,
  String? composite,
) {
  if (depth > 8) return;
  final dx = _d(cmd['dx']);
  final dy = _d(cmd['dy']);
  final rawDw = cmd['dw'];
  final rawDh = cmd['dh'];
  final rawSw = _d(cmd['sw']);
  final rawSh = _d(cmd['sh']);
  final inferredSrc = cmd['hasSrc'] != false &&
      cmd.containsKey('sx') &&
      cmd.containsKey('sy') &&
      rawSw > 0 &&
      rawSh > 0;
  final hasSrc = cmd['hasSrc'] == true || inferredSrc;
  final sx = _d(cmd['sx']);
  final sy = _d(cmd['sy']);
  final rawKind = '${cmd['kind'] ?? 'image'}';
  final kind = rawKind == 'image' && cmd['commands'] is List
      ? 'canvas'
      : rawKind;
  final blend = parseCanvasComposite(composite);

  if (kind == 'image') {
    final img = ctx.findImage(cmd['src']);
    if (img == null) return;
    final srcW = img.width.toDouble();
    final srcH = img.height.toDouble();
    final src = hasSrc
        ? Rect.fromLTWH(sx, sy, rawSw, rawSh)
        : Rect.fromLTWH(0, 0, srcW, srcH);
    if (src.width <= 0 || src.height <= 0) return;
    final dw = rawDw is num && rawDw.toDouble() > 0 ? rawDw.toDouble() : srcW;
    final dh = rawDh is num && rawDh.toDouble() > 0 ? rawDh.toDouble() : srcH;
    if (dw <= 0 || dh <= 0) return;
    final dst = Rect.fromLTWH(dx, dy, dw, dh);
    final quality = cmd['smoothing'] == false
        ? FilterQuality.none
        : FilterQuality.medium;
    final paint = Paint()
      ..filterQuality = quality
      ..blendMode = blend;
    if (alpha < 0.999) {
      paint.colorFilter = ColorFilter.mode(
        Color.fromRGBO(255, 255, 255, alpha.clamp(0.0, 1.0)),
        BlendMode.modulate,
      );
    }
    final shadow = _shadowFromCommand(cmd, 1.0, 1.0);
    if (shadow != null) {
      final sp = Paint()
        ..color = shadow.color
        ..blendMode = blend
        ..maskFilter = shadow.blur > 0
            ? ui.MaskFilter.blur(
                BlurStyle.normal, math.max(0.01, shadow.blur / 2))
            : null;
      canvas.drawRect(dst.shift(Offset(shadow.dx, shadow.dy)), sp);
    }
    final backend = ctx.gpuBackend;
    if (backend != null && backend.available) {
      final filter = mapGpuImageFilter(
          cmd['filter'] ?? cmd['imageFilter'] ?? cmd['filters']);
      final painted = backend.paintFilteredImage(
        canvas,
        img,
        dst,
        src: src,
        filter: filter,
        opacity: alpha,
        blendMode: blend,
        filterQuality: quality,
      );
      if (painted) return;
    }
    canvas.drawImageRect(img, src, dst, paint);
    return;
  }

  if (kind == 'canvas' || kind == 'bitmap') {
    final nestedRaw = cmd['commands'];
    final nested = <Map<String, dynamic>>[];
    if (nestedRaw is List) {
      for (final e in nestedRaw) {
        if (e is Map) nested.add(Map<String, dynamic>.from(e));
      }
    }
    final srcW = _d(cmd['width'], 300);
    final srcH = _d(cmd['height'], 150);
    final effW = srcW > 0 ? srcW : 300.0;
    final effH = srcH > 0 ? srcH : 150.0;
    final src = hasSrc
        ? Rect.fromLTWH(sx, sy, rawSw, rawSh)
        : Rect.fromLTWH(0, 0, effW, effH);
    if (src.width <= 0 || src.height <= 0) return;
    final dw = rawDw is num && rawDw.toDouble() > 0 ? rawDw.toDouble() : src.width;
    final dh = rawDh is num && rawDh.toDouble() > 0 ? rawDh.toDouble() : src.height;
    if (dw <= 0 || dh <= 0) return;
    final dst = Rect.fromLTWH(dx, dy, dw, dh);
    canvas.save();
    if (blend != BlendMode.srcOver) {
      canvas.saveLayer(dst, Paint()..blendMode = blend);
    }
    canvas.clipRect(dst);
    canvas.translate(dst.left, dst.top);
    canvas.scale(dst.width / src.width, dst.height / src.height);
    canvas.translate(-src.left, -src.top);
    final childCtx = ctx.nested(
      opacity: ctx.opacity * _d(cmd['alpha'] is num ? cmd['alpha'] : 1.0),
      canvasWidth: effW,
      canvasHeight: effH,
    );
    // The caller's alpha was already folded into childCtx.opacity, so use 1.
    _paintNestedCommands(canvas, nested, childCtx, depth + 1);
    if (blend != BlendMode.srcOver) {
      canvas.restore();
    }
    canvas.restore();
  }
}

void _paintNestedCommands(
  Canvas canvas,
  List<Map<String, dynamic>> commands,
  _CanvasPaintContext ctx,
  int depth,
) {
  // Nested command alpha should not be multiplied twice: wrap commands with
  // alpha=1 relative to the child context opacity by temporarily inverting the
  // outer multiply in a dedicated list copy would be wasteful; instead the
  // child context already carries the outer drawImage alpha and each nested
  // command's own alpha is applied against it, so paint directly.
  _paintCommandList(canvas, commands, ctx, depth);
}

void _paintPutImageData(
  Canvas canvas,
  Map<String, dynamic> cmd,
  _CanvasPaintContext ctx,
  List<double> currentMatrix,
) {
  final x = _d(cmd['x']).round();
  final y = _d(cmd['y']).round();
  final w = _d(cmd['w']).round();
  final h = _d(cmd['h']).round();
  if (w <= 0 || h <= 0) return;
  final rawData = cmd['data'];
  if (rawData == null) return;
  Uint8List bytes;
  if (rawData is List) {
    bytes = Uint8List.fromList(
        rawData.map((e) => e is num ? e.round().clamp(0, 255) : 0).toList());
  } else if (rawData is String && rawData.isNotEmpty) {
    try {
      if ('${cmd['encoding'] ?? ''}'.toLowerCase() == 'hex' ||
          rawData.length.isOdd ||
          !RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(rawData)) {
        final hex = rawData.replaceAll(RegExp(r'\s+'), '');
        final list = <int>[];
        for (var i = 0; i + 1 < hex.length; i += 2) {
          final v = int.tryParse(hex.substring(i, i + 2), radix: 16);
          list.add(v ?? 0);
        }
        bytes = Uint8List.fromList(list);
      } else {
        bytes = base64Decode(rawData);
      }
    } catch (_) {
      return;
    }
  } else {
    return;
  }
  if (bytes.length < w * h * 4) return;
  canvas.save();
  // putImageData ignores the current transform; cancel our tracked local
  // transform relative to the parent (box / nested canvas) transform.
  if (!_isIdentity(currentMatrix)) {
    final inv = _matInverse(currentMatrix);
    if (inv != null) canvas.transform(_matToFloat64(inv));
  }
  for (var row = 0; row < h; row++) {
    var col = 0;
    while (col < w) {
      final idx = (row * w + col) * 4;
      final r = bytes[idx];
      final g = bytes[idx + 1];
      final b = bytes[idx + 2];
      final a = bytes[idx + 3];
      var run = 1;
      while (col + run < w) {
        final ni = (row * w + col + run) * 4;
        if (bytes[ni] != r ||
            bytes[ni + 1] != g ||
            bytes[ni + 2] != b ||
            bytes[ni + 3] != a) {
          break;
        }
        run++;
      }
      if (a > 0) {
        final paint = Paint()
          ..color = _withOpacity(
              Color.fromARGB(a, r, g, b), ctx.opacity)
          ..blendMode = BlendMode.srcOver;
        canvas.drawRect(
          Rect.fromLTWH((x + col).toDouble(), (y + row).toDouble(),
              run.toDouble(), 1.0),
          paint,
        );
      }
      col += run;
    }
  }
  canvas.restore();
}

Color _webglColor(Object? raw, double opacity) {
  if (raw is List && raw.length >= 3) {
    final r = _d(raw[0]).clamp(0.0, 1.0);
    final g = _d(raw[1]).clamp(0.0, 1.0);
    final b = _d(raw[2]).clamp(0.0, 1.0);
    final a = (raw.length > 3 ? _d(raw[3], 1.0) : 1.0).clamp(0.0, 1.0);
    return Color.fromRGBO(
      (r * 255).round(),
      (g * 255).round(),
      (b * 255).round(),
      (a * opacity).clamp(0.0, 1.0),
    );
  }
  return Color.fromRGBO(0, 0, 0, 1.0 * opacity);
}

Rect _webglViewportRect(
    Map<String, dynamic> cmd, _CanvasPaintContext ctx) {
  final backingW = _d(cmd['width'], ctx.canvasWidth);
  final backingH = _d(cmd['height'], ctx.canvasHeight);
  final scaleX = backingW > 0 ? ctx.canvasWidth / backingW : 1.0;
  final scaleY = backingH > 0 ? ctx.canvasHeight / backingH : 1.0;
  final vp = cmd['viewport'];
  if (vp is List && vp.length >= 4) {
    return Rect.fromLTWH(
      _d(vp[0]) * scaleX,
      _d(vp[1]) * scaleY,
      _d(vp[2]) * scaleX,
      _d(vp[3]) * scaleY,
    );
  }
  return Rect.fromLTWH(0, 0, ctx.canvasWidth, ctx.canvasHeight);
}

void _paintWebglClear(
    Canvas canvas, Map<String, dynamic> cmd, _CanvasPaintContext ctx) {
  final rect = _webglViewportRect(cmd, ctx);
  if (rect.width <= 0 || rect.height <= 0) return;
  final color = _webglColor(cmd['color'], ctx.opacity);
  final paint = Paint()..color = color..blendMode = BlendMode.src;
  final backend = ctx.gpuBackend;
  if (backend != null && backend.available) {
    backend.delegate.drawRect(canvas, rect, paint);
    return;
  }
  canvas.drawRect(rect, paint);
}

void _paintWebglDraw(
    Canvas canvas, Map<String, dynamic> cmd, _CanvasPaintContext ctx) {
  final backingW = _d(cmd['width'], ctx.canvasWidth);
  final backingH = _d(cmd['height'], ctx.canvasHeight);
  final scaleX = backingW > 0 ? ctx.canvasWidth / backingW : 1.0;
  final scaleY = backingH > 0 ? ctx.canvasHeight / backingH : 1.0;
  final rawVerts = cmd['vertices'];
  if (rawVerts is! List || rawVerts.length < 4) return;
  final mode = _d(cmd['mode'], 4).round();
  final color = _webglColor(cmd['color'], ctx.opacity);
  final path = Path();
  if (mode == 4) {
    // TRIANGLES
    for (var i = 0; i + 5 < rawVerts.length; i += 6) {
      path.moveTo(_d(rawVerts[i]) * scaleX, _d(rawVerts[i + 1]) * scaleY);
      path.lineTo(_d(rawVerts[i + 2]) * scaleX, _d(rawVerts[i + 3]) * scaleY);
      path.lineTo(_d(rawVerts[i + 4]) * scaleX, _d(rawVerts[i + 5]) * scaleY);
      path.close();
    }
  } else {
    path.moveTo(_d(rawVerts[0]) * scaleX, _d(rawVerts[1]) * scaleY);
    for (var i = 2; i + 1 < rawVerts.length; i += 2) {
      path.lineTo(_d(rawVerts[i]) * scaleX, _d(rawVerts[i + 1]) * scaleY);
    }
    path.close();
  }
  final rect = _webglViewportRect(cmd, ctx);
  final backend = ctx.gpuBackend;
  if (backend != null && backend.available && (mode == 4 || mode == 5 || mode == 6)) {
    final positions = Float32List(rawVerts.length);
    for (var i = 0; i + 1 < rawVerts.length; i += 2) {
      positions[i] = _d(rawVerts[i]) * scaleX;
      positions[i + 1] = _d(rawVerts[i + 1]) * scaleY;
    }
    final vertexMode = mode == 4
        ? ui.VertexMode.triangles
        : (mode == 5
            ? ui.VertexMode.triangleStrip
            : ui.VertexMode.triangleFan);
    Int32List? colors;
    final rawColors = cmd['colors'];
    if (rawColors is List && rawColors.length >= rawVerts.length ~/ 2) {
      colors = Int32List(rawVerts.length ~/ 2);
      for (var i = 0; i < colors.length; i++) {
        final raw = rawColors[i];
        final c = raw is List
            ? _webglColor(raw, 1.0)
            : _webglColor(rawColors.length >= colors.length * 4
                ? rawColors.sublist(i * 4, i * 4 + 4)
                : rawColors, 1.0);
        colors[i] = gpuPackArgb(c);
      }
    }
    canvas.save();
    if (rect.width > 0 && rect.height > 0) canvas.clipRect(rect);
    backend.drawColoredVertices(
      canvas,
      GpuVerticesSpec(
        mode: vertexMode,
        positions: positions,
        colors: colors,
      ),
      color: colors == null ? color : null,
      blendMode: BlendMode.srcOver,
    );
    canvas.restore();
    return;
  }
  canvas.save();
  if (rect.width > 0 && rect.height > 0) canvas.clipRect(rect);
  canvas.drawPath(path, Paint()..color = color..blendMode = BlendMode.srcOver);
  canvas.restore();
}
