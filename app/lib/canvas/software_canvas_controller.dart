import 'dart:math' as math;
import 'dart:typed_data';

import 'pixel_buffer.dart';
import 'software_rasterizer.dart';

/// Holds one CPU pixel canvas and exposes Canvas `ImageData` /
/// `readPixels` / snapshot operations on top of the software rasterizer.
class SoftwareCanvasController {
  late int _width;
  late int _height;
  late PixelBuffer _buffer;
  final Map<String, PixelBuffer> images;
  String Function(String raw)? resolveUrl;
  SoftwareTextRasterizer? textRasterizer;
  void Function(String url)? onImageNeeded;
  void Function(String message)? logger;

  SoftwareCanvasController({
    int width = 300,
    int height = 150,
    Map<String, PixelBuffer>? images,
    this.resolveUrl,
    this.textRasterizer,
    this.onImageNeeded,
    this.logger,
  }) : images = images ?? <String, PixelBuffer>{} {
    final size = _boundedCanvasSize(width, height);
    _width = size.$1;
    _height = size.$2;
    _buffer = PixelBuffer(_width, _height);
  }

  static (int, int) _boundedCanvasSize(int width, int height) {
    var w = width < 1 ? 1 : width;
    var h = height < 1 ? 1 : height;
    if (w > PixelBuffer.maxDimension) w = PixelBuffer.maxDimension;
    if (h > PixelBuffer.maxDimension) h = PixelBuffer.maxDimension;
    if (w * h > PixelBuffer.maxPixels) {
      final scale = math.sqrt(PixelBuffer.maxPixels / (w * h));
      w = math.max(1, (w * scale).floor());
      h = math.max(1, (h * scale).floor());
    }
    return (w, h);
  }

  int get width => _width;
  int get height => _height;
  PixelBuffer get buffer => _buffer;

  void resize(int width, int height, {bool preserve = false}) {
    final size = _boundedCanvasSize(width, height);
    final w = size.$1;
    final h = size.$2;
    if (w == _width && h == _height) return;
    final old = _buffer;
    final next = PixelBuffer(w, h);
    if (preserve) {
      final copyW = w < old.width ? w : old.width;
      final copyH = h < old.height ? h : old.height;
      for (var y = 0; y < copyH; y++) {
        for (var x = 0; x < copyW; x++) {
          final si = (y * old.width + x) * 4;
          final di = (y * w + x) * 4;
          next.data[di] = old.data[si];
          next.data[di + 1] = old.data[si + 1];
          next.data[di + 2] = old.data[si + 2];
          next.data[di + 3] = old.data[si + 3];
        }
      }
    }
    _width = w;
    _height = h;
    _buffer = next;
  }

  void registerImage(String key, PixelBuffer image) {
    images[key] = image;
  }

  /// Rasterizes a Canvas/WebGL/WebGPU command recording into the pixel canvas.
  PixelBuffer renderCommands(
    List<Map<String, dynamic>> commands, {
    double opacity = 1.0,
    bool clear = true,
    Map<String, PixelBuffer>? extraImages,
    SoftwareTextRasterizer? overrideTextRasterizer,
  }) {
    final mergedImages = <String, PixelBuffer>{
      ...images,
      if (extraImages != null) ...extraImages,
    };
    final raster = SoftwareRasterizer(
      _buffer,
      images: mergedImages,
      resolveUrl: resolveUrl,
      onImageNeeded: onImageNeeded,
      textRasterizer: overrideTextRasterizer ?? textRasterizer,
      logger: logger,
    );
    raster.renderCommands(commands, opacity: opacity, clear: clear);
    return _buffer;
  }

  /// Canvas `getImageData`: top-left origin, out-of-bounds pixels are zero.
  SoftwareImageData getImageData(int x, int y, int w, int h) {
    if (w <= 0 || h <= 0) {
      return SoftwareImageData(w < 0 ? 0 : w, h < 0 ? 0 : h);
    }
    final bytes = _buffer.readPixels(x, y, w, h);
    return SoftwareImageData(w, h, bytes);
  }

  /// Canvas `putImageData`: replaces raw pixels ignoring transform/composite.
  void putImageData(
    SoftwareImageData imageData,
    int dx,
    int dy, {
    int? dirtyX,
    int? dirtyY,
    int? dirtyWidth,
    int? dirtyHeight,
  }) {
    var sx = 0, sy = 0, sw = imageData.width, sh = imageData.height;
    var outX = dx, outY = dy;
    if (dirtyWidth != null && dirtyHeight != null) {
      sx = (dirtyX ?? 0).clamp(0, imageData.width);
      sy = (dirtyY ?? 0).clamp(0, imageData.height);
      sw = dirtyWidth.clamp(0, imageData.width - sx);
      sh = dirtyHeight.clamp(0, imageData.height - sy);
      outX += sx;
      outY += sy;
    }
    if (sw <= 0 || sh <= 0) return;
    _buffer.writePixels(
      outX,
      outY,
      sw,
      sh,
      imageData.data,
      srcOffset: (sy * imageData.width + sx) * 4,
      srcStride: imageData.width * 4,
    );
  }

  /// Reads RGBA bytes. By default returns rows top-down (Canvas orientation);
  /// pass `flipY: true` for bottom-up rows.
  Uint8List readPixels(
    int x,
    int y,
    int w,
    int h, {
    bool flipY = false,
  }) {
    if (!flipY) return _buffer.readPixels(x, y, w, h);
    return _buffer.readPixels(x, y, w, h, bottomUp: true);
  }

  PixelBuffer snapshot() => _buffer.clone();

  Uint8List snapshotRgba() => Uint8List.fromList(_buffer.data);
}

/// Keeps one [SoftwareCanvasController] per canvas box identifier so Canvas
/// state such as `getImageData` / snapshots can be queried between paints.
class SoftwareCanvasManager {
  final Map<Object, SoftwareCanvasController> _controllers = {};
  final Map<String, PixelBuffer> images = {};
  String Function(String raw)? resolveUrl;
  SoftwareTextRasterizer? textRasterizer;
  void Function(String url)? onImageNeeded;
  void Function(String message)? logger;

  SoftwareCanvasManager({
    Map<String, PixelBuffer>? images,
    this.resolveUrl,
    this.textRasterizer,
    this.onImageNeeded,
    this.logger,
  }) {
    if (images != null) this.images.addAll(images);
  }

  void registerImage(String key, PixelBuffer image) {
    images[key] = image;
  }

  SoftwareCanvasController controllerFor(
    Object boxId, {
    int width = 300,
    int height = 150,
  }) {
    final existing = _controllers[boxId];
    if (existing != null) {
      existing
        ..resolveUrl = resolveUrl
        ..textRasterizer = textRasterizer
        ..onImageNeeded = onImageNeeded
        ..logger = logger;
      if (existing.width != width || existing.height != height) {
        existing.resize(width, height);
      }
      return existing;
    }
    final controller = SoftwareCanvasController(
      width: width,
      height: height,
      images: images,
      resolveUrl: resolveUrl,
      textRasterizer: textRasterizer,
      onImageNeeded: onImageNeeded,
      logger: logger,
    );
    _controllers[boxId] = controller;
    return controller;
  }

  SoftwareCanvasController? controller(Object boxId) => _controllers[boxId];

  PixelBuffer renderCommands(
    Object boxId,
    int width,
    int height,
    List<Map<String, dynamic>> commands, {
    double opacity = 1.0,
    Map<String, PixelBuffer>? extraImages,
  }) {
    final c = controllerFor(boxId, width: width, height: height);
    return c.renderCommands(commands,
        opacity: opacity, extraImages: extraImages);
  }

  SoftwareImageData? getImageData(
      Object boxId, int x, int y, int w, int h) {
    return _controllers[boxId]?.getImageData(x, y, w, h);
  }

  void putImageData(Object boxId, SoftwareImageData imageData, int dx, int dy) {
    _controllers[boxId]?.putImageData(imageData, dx, dy);
  }

  Uint8List? readPixels(
    Object boxId,
    int x,
    int y,
    int w,
    int h, {
    bool flipY = false,
  }) {
    return _controllers[boxId]?.readPixels(x, y, w, h, flipY: flipY);
  }

  Uint8List? readPixelsTopDown(
    Object boxId,
    int x,
    int y,
    int w,
    int h,
  ) {
    return _controllers[boxId]?.readPixels(x, y, w, h);
  }

  PixelBuffer? snapshot(Object boxId) => _controllers[boxId]?.snapshot();

  bool remove(Object boxId) => _controllers.remove(boxId) != null;

  void clear() => _controllers.clear();

  Iterable<Object> get boxIds => _controllers.keys;
}
