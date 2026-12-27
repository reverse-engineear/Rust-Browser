// Flutter rendering surface for the native MSE frame bridge.
//
// Native backends (Linux GStreamer appsink today) expose decoded frames through
// `NativeMsePlayerController.takeVideoFrame` / `frameStream` as packed RGBA
// (and BGRA/ARGB/ABGR) or planar/semi-planar YUV (I420/YV12/NV12) byte
// buffers. This file converts those frames to RGBA8888, decodes them to
// `ui.Image` objects and paints them in Flutter with a player controls overlay.
//
// The bridge is pull-based and transfers each frame as base64 over the
// MethodChannel, so this surface polls at a modest cadence and keeps only the
// latest pending frame (dropping stale frames while a decode is in flight).

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'native_mse_channel.dart';

const Color kNativeMseAccent = Color(0xFFFF8A00);
const Color kNativeMseAccentAlt = Color(0xFFFF2D55);

/// Supported native frame formats normalized by [nativeMseNormalizeFrameFormat].
const Set<String> kNativeMseRgbaFormats = <String>{
  'RGBA',
  'BGRA',
  'ARGB',
  'ABGR',
};

/// Converts RGBA/BGRA/ARGB/ABGR and I420/YV12/NV12 frame payloads to packed
/// RGBA8888 pixels suitable for `ui.decodeImageFromPixels`.
///
/// Validation is strict: dimensions must be positive and at most
/// [kNativeMseMaxVideoFrameDimension], YUV formats require even dimensions and
/// [bytes] must exactly match the expected payload size. Throws [FormatException]
/// for malformed frames.
Uint8List nativeMseBytesToRgba(
  Uint8List bytes,
  int width,
  int height,
  String format,
) {
  if (width <= 0 || height <= 0) {
    throw FormatException('Invalid native MSE frame dimensions ${width}x$height');
  }
  if (width > kNativeMseMaxVideoFrameDimension ||
      height > kNativeMseMaxVideoFrameDimension) {
    throw FormatException(
      'Native MSE frame dimensions ${width}x$height exceed '
      '${kNativeMseMaxVideoFrameDimension}',
    );
  }
  final fmt = nativeMseNormalizeFrameFormat(format);
  if (fmt.isEmpty) {
    throw const FormatException('Native MSE frame is missing a pixel format');
  }
  final expected = NativeMseFrame.expectedByteLength(fmt, width, height);
  if (expected <= 0) {
    final yuv = fmt == 'I420' || fmt == 'YV12' || fmt == 'NV12';
    if (yuv && (width.isOdd || height.isOdd)) {
      throw FormatException(
        'Native MSE $fmt frame requires even dimensions, got ${width}x$height',
      );
    }
    throw FormatException('Unsupported native MSE frame format "$format"');
  }
  if (bytes.length != expected) {
    throw FormatException(
      'Native MSE $fmt ${width}x$height payload is ${bytes.length} bytes, '
      'expected $expected',
    );
  }
  switch (fmt) {
    case 'RGBA':
      return Uint8List.fromList(bytes);
    case 'BGRA':
    case 'ARGB':
    case 'ABGR':
      return _swizzleToRgba(bytes, fmt);
    case 'I420':
      return _yuv420ToRgba(
        bytes,
        width,
        height,
        uFirst: true,
        semiPlanar: false,
      );
    case 'YV12':
      return _yuv420ToRgba(
        bytes,
        width,
        height,
        uFirst: false,
        semiPlanar: false,
      );
    case 'NV12':
      return _yuv420ToRgba(
        bytes,
        width,
        height,
        uFirst: true,
        semiPlanar: true,
      );
    default:
      throw FormatException('Unsupported native MSE frame format "$format"');
  }
}

/// Converts a [NativeMseFrame] to packed RGBA8888 pixels, validating format,
/// dimensions and payload length.
Uint8List nativeMseFrameToRgba(NativeMseFrame frame) =>
    nativeMseBytesToRgba(frame.bytes, frame.width, frame.height, frame.format);

Uint8List _swizzleToRgba(Uint8List bytes, String format) {
  final out = Uint8List(bytes.length);
  for (var i = 0; i < bytes.length; i += 4) {
    switch (format) {
      case 'BGRA':
        out[i] = bytes[i + 2];
        out[i + 1] = bytes[i + 1];
        out[i + 2] = bytes[i];
        out[i + 3] = bytes[i + 3];
        break;
      case 'ARGB':
        out[i] = bytes[i + 1];
        out[i + 1] = bytes[i + 2];
        out[i + 2] = bytes[i + 3];
        out[i + 3] = bytes[i];
        break;
      case 'ABGR':
        out[i] = bytes[i + 3];
        out[i + 1] = bytes[i + 2];
        out[i + 2] = bytes[i + 1];
        out[i + 3] = bytes[i];
        break;
    }
  }
  return out;
}

int _clamp8(int v) => v < 0 ? 0 : (v > 255 ? 255 : v);

Uint8List _yuv420ToRgba(
  Uint8List bytes,
  int width,
  int height, {
  required bool uFirst,
  required bool semiPlanar,
}) {
  final ySize = width * height;
  final chromaWidth = width >> 1;
  final chromaHeight = height >> 1;
  final chromaSize = chromaWidth * chromaHeight;
  final uBase = semiPlanar ? ySize : (uFirst ? ySize : ySize + chromaSize);
  final vBase = semiPlanar ? ySize : (uFirst ? ySize + chromaSize : ySize);
  final out = Uint8List(ySize * 4);

  var o = 0;
  for (var y = 0; y < height; y++) {
    final yRow = y * width;
    final uvRow = (y >> 1) * chromaWidth;
    for (var x = 0; x < width; x += 2) {
      final uvIndex = uvRow + (x >> 1);
      int u;
      int v;
      if (semiPlanar) {
        final base = uBase + uvIndex * 2;
        u = bytes[base];
        v = bytes[base + 1];
      } else {
        u = bytes[uBase + uvIndex];
        v = bytes[vBase + uvIndex];
      }
      final d = u - 128;
      final e = v - 128;
      final gBase = -100 * d - 208 * e + 128;

      // Two pixels share the same chroma sample (2x2 block, horizontal pair
      // processed together; chroma row is shared by rows y and y + 1).
      for (var dx = 0; dx < 2; dx++) {
        final yy = bytes[yRow + x + dx] - 16;
        final c = 298 * yy;
        final r = _clamp8((c + 409 * e + 128) >> 8);
        final g = _clamp8((c + gBase) >> 8);
        final b = _clamp8((c + 516 * d + 128) >> 8);
        out[o++] = r;
        out[o++] = g;
        out[o++] = b;
        out[o++] = 255;
      }
    }
  }
  return out;
}

/// Minimal pull interface consumed by [NativeMseVideoSurface] and
/// [NativeMseSurfaceImageController]. [NativeMsePlayerController] matches it
/// directly; [NativeMseControllerSource] adapts it to [Listenable].
abstract class NativeMseSurfaceSource implements Listenable {
  bool get frameBridge;
  bool get usingFallback;
  bool get supported;
  bool get sessionReady;
  bool get isInitialized;
  bool get isClosed;
  String get readyState;
  String? get error;
  bool get playing;
  double get positionMs;
  double get durationMs;
  double get volume;
  bool get muted;
  NativeMseFrame? get lastFrame;
  Stream<NativeMseFrame> get frameStream;

  Future<NativeMseFrame?> takeVideoFrame({bool consume = true});
  Future<void> play();
  Future<void> pause();
  Future<void> togglePlay();
  Future<void> seek(double positionMs);
  Future<void> setVolume(double volume);
  Future<void> setMuted(bool muted);
  Future<void> toggleMuted();
  void startFramePolling({Duration interval});
  void stopFramePolling();
}

/// ChangeNotifier adapter exposing [NativeMsePlayerController] through the
/// narrow [NativeMseSurfaceSource] interface.
class NativeMseControllerSource extends ChangeNotifier
    implements NativeMseSurfaceSource {
  NativeMseControllerSource(this.controller) {
    controller.addListener(_relay);
  }

  final NativeMsePlayerController controller;

  void _relay() {
    notifyListeners();
  }

  @override
  void dispose() {
    controller.removeListener(_relay);
    super.dispose();
  }

  @override
  bool get frameBridge => controller.frameBridge;
  @override
  bool get usingFallback => controller.usingFallback;
  @override
  bool get supported => controller.supported;
  @override
  bool get sessionReady => controller.sessionReady;
  @override
  bool get isInitialized => controller.isInitialized;
  @override
  bool get isClosed => controller.isClosed;
  @override
  String get readyState => controller.readyState;
  @override
  String? get error => controller.error;
  @override
  bool get playing => controller.playing;
  @override
  double get positionMs => controller.positionMs;
  @override
  double get durationMs => controller.durationMs;
  @override
  double get volume => controller.volume;
  @override
  bool get muted => controller.muted;
  @override
  NativeMseFrame? get lastFrame => controller.lastFrame;
  @override
  Stream<NativeMseFrame> get frameStream => controller.frameStream;

  @override
  Future<NativeMseFrame?> takeVideoFrame({bool consume = true}) =>
      controller.takeVideoFrame(consume: consume);
  @override
  Future<void> play() => controller.play();
  @override
  Future<void> pause() => controller.pause();
  @override
  Future<void> togglePlay() => controller.togglePlay();
  @override
  Future<void> seek(double positionMs) => controller.seek(positionMs);
  @override
  Future<void> setVolume(double volume) => controller.setVolume(volume);
  @override
  Future<void> setMuted(bool muted) => controller.setMuted(muted);
  @override
  Future<void> toggleMuted() => controller.toggleMuted();
  @override
  void startFramePolling({Duration interval = const Duration(milliseconds: 50)}) =>
      controller.startFramePolling(interval: interval);
  @override
  void stopFramePolling() => controller.stopFramePolling();
}

/// Decodes packed RGBA8888 pixels into a [ui.Image].
typedef NativeMseImageDecoder = Future<ui.Image> Function(
  Uint8List rgba,
  int width,
  int height,
);

/// Default decoder backed by `ui.decodeImageFromPixels`.
Future<ui.Image> nativeMseDecodeRgbaToImage(
  Uint8List rgba,
  int width,
  int height,
) {
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    rgba,
    width,
    height,
    ui.PixelFormat.rgba8888,
    completer.complete,
    rowBytes: width * 4,
  );
  return completer.future;
}

/// Polls a [NativeMseSurfaceSource] for frames, converts them to RGBA and
/// maintains the latest decoded [ui.Image].
///
/// Only one frame is decoded at a time and at most one frame is queued; frames
/// arriving while a decode is in flight replace the queued frame and older
/// frames are dropped ([framesDropped]).
class NativeMseSurfaceImageController extends ChangeNotifier {
  NativeMseSurfaceImageController({
    required this.source,
    this.pollInterval = const Duration(milliseconds: 40),
    NativeMseImageDecoder decoder = nativeMseDecodeRgbaToImage,
  }) : _decoder = decoder;

  final NativeMseSurfaceSource source;
  final Duration pollInterval;
  final NativeMseImageDecoder _decoder;

  ui.Image? _image;
  NativeMseFrame? _lastFrame;
  Uint8List? _lastRgba;
  String? _frameError;
  NativeMseFrame? _pendingFrame;
  NativeMseFrame? _lastAcceptedFrame;
  int _lastAcceptedSerial = 0;
  int _framesDecoded = 0;
  int _framesDropped = 0;
  bool _decoding = false;
  bool _pollInFlight = false;
  bool _started = false;
  bool _listening = false;
  bool _disposed = false;
  Timer? _pollTimer;
  StreamSubscription<NativeMseFrame>? _frameSub;
  final List<ui.Image> _retiredImages = <ui.Image>[];

  ui.Image? get image => _image;
  bool get hasImage => _image != null;
  NativeMseFrame? get lastFrame => _lastFrame;
  Uint8List? get lastRgba => _lastRgba;
  String? get frameError => _frameError;
  String? get error => source.error ?? _frameError;
  bool get decoding => _decoding;
  bool get isLoadingFrame => _decoding || _pendingFrame != null;
  bool get isDisposed => _disposed;
  bool get isStarted => _started;
  bool get isPolling => _pollTimer != null;
  bool get frameBridgeAvailable => source.frameBridge && !source.usingFallback;
  int get framesDecoded => _framesDecoded;
  int get framesDropped => _framesDropped;

  /// Starts listening to source state/frames and polling on the configured
  /// [pollInterval]. Safe to call once; repeated calls are ignored.
  void start() {
    if (_disposed || _started) return;
    _started = true;
    if (!_listening) {
      source.addListener(_onSourceChanged);
      _listening = true;
    }
    _frameSub = source.frameStream.listen(
      _onFrame,
      onError: (Object _) {},
      cancelOnError: false,
    );
    _syncPolling(immediate: true);
  }

  /// Stops polling and listening to frames while keeping the last image.
  void stop() {
    _started = false;
    if (_listening) {
      source.removeListener(_onSourceChanged);
      _listening = false;
    }
    final sub = _frameSub;
    _frameSub = null;
    if (sub != null) unawaited(sub.cancel());
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  bool get _shouldPoll =>
      _started &&
      !_disposed &&
      source.frameBridge &&
      !source.usingFallback &&
      !source.isClosed &&
      source.readyState != 'error' &&
      source.readyState != 'ended';

  void _onSourceChanged() {
    if (_disposed) return;
    _syncPolling();
    notifyListeners();
  }

  void _syncPolling({bool immediate = false}) {
    if (_shouldPoll) {
      final interval = pollInterval <= Duration.zero
          ? const Duration(milliseconds: 40)
          : pollInterval;
      _pollTimer ??= Timer.periodic(interval, (_) {
        unawaited(_pollOnce());
      });
      if (immediate) unawaited(_pollOnce());
    } else {
      _pollTimer?.cancel();
      _pollTimer = null;
    }
  }

  Future<void> _pollOnce() async {
    if (_disposed || !_started || _pollInFlight || !_shouldPoll) return;
    _pollInFlight = true;
    try {
      final frame = await source.takeVideoFrame(consume: true);
      if (frame != null && !_disposed) _onFrame(frame);
    } catch (e) {
      if (!_disposed) {
        _frameError = _describeError(e);
        notifyListeners();
      }
    } finally {
      _pollInFlight = false;
    }
  }

  void _onFrame(NativeMseFrame frame) {
    if (_disposed) return;
    if (identical(frame, _lastAcceptedFrame)) return;
    if (frame.frameSerial > 0 && frame.frameSerial == _lastAcceptedSerial) {
      return;
    }
    _lastAcceptedFrame = frame;
    if (frame.frameSerial > 0) _lastAcceptedSerial = frame.frameSerial;
    _lastFrame = frame;
    if (_pendingFrame != null) {
      _framesDropped++;
    }
    _pendingFrame = frame;
    if (!_decoding) unawaited(_drainPending());
  }

  Future<void> _drainPending() async {
    _decoding = true;
    try {
      while (!_disposed && _pendingFrame != null) {
        final frame = _pendingFrame!;
        _pendingFrame = null;
        final Uint8List rgba;
        try {
          rgba = nativeMseFrameToRgba(frame);
        } catch (e) {
          _frameError = 'Frame conversion failed: $e';
          _framesDropped++;
          notifyListeners();
          continue;
        }
        final ui.Image decoded;
        try {
          decoded = await _decoder(rgba, frame.width, frame.height);
        } catch (e) {
          if (_disposed) return;
          _frameError = 'Frame decode failed: $e';
          _framesDropped++;
          notifyListeners();
          continue;
        }
        if (_disposed) {
          decoded.dispose();
          return;
        }
        _frameError = null;
        _lastRgba = rgba;
        final old = _image;
        _image = decoded;
        _framesDecoded++;
        if (old != null && !identical(old, decoded)) _retireImage(old);
        notifyListeners();
      }
    } finally {
      _decoding = false;
      if (!_disposed) notifyListeners();
    }
  }

  String _describeError(Object e) {
    final text = e.toString();
    return text.startsWith('StateError: ')
        ? text.substring('StateError: '.length)
        : text;
  }

  void _retireImage(ui.Image image) {
    if (identical(image, _image)) return;
    for (final retired in _retiredImages) {
      if (identical(retired, image)) return;
    }
    _retiredImages.add(image);
    try {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _disposeRetiredImages();
      });
    } catch (_) {
      _disposeRetiredImages();
    }
  }

  void _disposeRetiredImages() {
    if (_retiredImages.isEmpty) return;
    final images = List<ui.Image>.from(_retiredImages);
    _retiredImages.clear();
    for (final image in images) {
      image.dispose();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _started = false;
    stop();
    _pendingFrame = null;
    _lastAcceptedFrame = null;
    final current = _image;
    _image = null;
    if (current != null) current.dispose();
    _disposeRetiredImages();
    super.dispose();
  }
}

/// Renders native MSE frames from [NativeMsePlayerController]'s frame bridge.
///
/// Supply either a [controller] (a [NativeMsePlayerController], adapted
/// automatically) or a [source] (for tests/custom controllers). The widget
/// polls `takeVideoFrame`/`frameStream` while mounted and disposes its decoder
/// and polling timer on unmount.
class NativeMseVideoSurface extends StatefulWidget {
  final NativeMsePlayerController? controller;
  final NativeMseSurfaceSource? source;
  final BoxFit fit;
  final String? badge;
  final Duration pollInterval;
  final NativeMseImageDecoder? decoder;

  const NativeMseVideoSurface({
    super.key,
    this.controller,
    this.source,
    this.fit = BoxFit.contain,
    this.badge,
    this.pollInterval = const Duration(milliseconds: 40),
    this.decoder,
  }) : assert(controller != null || source != null,
            'NativeMseVideoSurface requires a controller or source');

  @override
  State<NativeMseVideoSurface> createState() => _NativeMseVideoSurfaceState();
}

class _NativeMseVideoSurfaceState extends State<NativeMseVideoSurface> {
  NativeMseSurfaceSource? _source;
  NativeMseControllerSource? _adapter;
  NativeMseSurfaceImageController? _images;

  @override
  void initState() {
    super.initState();
    _bind();
  }

  void _bind() {
    final externalSource = widget.source;
    if (externalSource != null) {
      _source = externalSource;
      _adapter = null;
    } else if (widget.controller != null) {
      final adapter = NativeMseControllerSource(widget.controller!);
      _adapter = adapter;
      _source = adapter;
    } else {
      _source = null;
    }
    final source = _source;
    if (source == null) return;
    _images = NativeMseSurfaceImageController(
      source: source,
      pollInterval: widget.pollInterval,
      decoder: widget.decoder ?? nativeMseDecodeRgbaToImage,
    )..start();
  }

  void _unbind() {
    _images?.dispose();
    _images = null;
    _adapter?.dispose();
    _adapter = null;
    _source = null;
  }

  @override
  void didUpdateWidget(covariant NativeMseVideoSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    final changed = oldWidget.controller != widget.controller ||
        oldWidget.source != widget.source ||
        oldWidget.pollInterval != widget.pollInterval ||
        oldWidget.decoder != widget.decoder;
    if (!changed) return;
    _unbind();
    _bind();
  }

  @override
  void dispose() {
    _unbind();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final source = _source;
    final images = _images;
    if (source == null || images == null) {
      return const ColoredBox(color: Colors.black);
    }
    return AnimatedBuilder(
      animation: images,
      builder: (context, _) {
        final error = images.error;
        final img = images.image;
        final label = widget.badge?.trim() ?? '';
        final ended = source.readyState == 'ended';
        final loading = _isLoading(source, error);
        final bridgeUnavailable =
            !source.usingFallback && !source.frameBridge && !loading;
        final Widget video;
        if (img != null) {
          video = ColoredBox(
            color: Colors.black,
            child: SizedBox.expand(
              child: RawImage(
                key: const ValueKey('native_mse_image'),
                image: img,
                fit: widget.fit,
                filterQuality: FilterQuality.medium,
              ),
            ),
          );
        } else {
          video = ColoredBox(
            color: Colors.black,
            child: _buildPlaceholder(
              source: source,
              error: error,
              loading: loading,
              bridgeUnavailable: bridgeUnavailable,
            ),
          );
        }
        return KeyedSubtree(
          key: const ValueKey('native_mse_surface'),
          child: Stack(
            fit: StackFit.expand,
            children: [
              video,
              if (label.isNotEmpty)
                Positioned(
                  left: 8,
                  top: 8,
                  child: IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: const Color(0xB3000000),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: kNativeMseAccent.withValues(alpha: 0.5),
                          width: 0.8,
                        ),
                      ),
                      child: Text(
                        label,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 9.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.3,
                        ),
                      ),
                    ),
                  ),
                ),
              if (img != null && error != null)
                Positioned(
                  left: 8,
                  right: 8,
                  top: 8,
                  child: _StateBanner(
                    key: const ValueKey('native_mse_error'),
                    icon: Icons.error_outline_rounded,
                    color: kNativeMseAccentAlt,
                    text: error,
                  ),
                ),
              if (ended && img != null)
                Positioned(
                  top: 8,
                  right: 8,
                  child: _StateBanner(
                    key: const ValueKey('native_mse_ended'),
                    icon: Icons.stop_circle_outlined,
                    color: Colors.white70,
                    text: 'Ended',
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  bool _isLoading(NativeMseSurfaceSource source, String? error) {
    if (error != null) return false;
    if (!source.isInitialized && !source.usingFallback) return true;
    if (source.supported &&
        !source.sessionReady &&
        !source.usingFallback &&
        source.error == null) {
      return true;
    }
    return false;
  }

  Widget _buildPlaceholder({
    required NativeMseSurfaceSource source,
    required String? error,
    required bool loading,
    required bool bridgeUnavailable,
  }) {
    if (error != null) {
      return _Placeholder(
        key: const ValueKey('native_mse_placeholder'),
        child: Column(
          key: const ValueKey('native_mse_error'),
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline_rounded,
                color: kNativeMseAccentAlt, size: 28),
            const SizedBox(height: 8),
            Text(
              error,
              textAlign: TextAlign.center,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white70, fontSize: 11),
            ),
          ],
        ),
      );
    }
    if (loading) {
      return _Placeholder(
        key: const ValueKey('native_mse_placeholder'),
        child: Column(
          key: const ValueKey('native_mse_loading'),
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(
                  strokeWidth: 2, color: kNativeMseAccent),
            ),
            const SizedBox(height: 8),
            Text(
              source.usingFallback || source.sessionReady
                  ? 'Waiting for native video frame…'
                  : 'Initializing native MSE…',
              style: const TextStyle(color: Colors.white54, fontSize: 11),
            ),
          ],
        ),
      );
    }
    if (source.readyState == 'ended') {
      return _Placeholder(
        key: const ValueKey('native_mse_placeholder'),
        child: Column(
          key: const ValueKey('native_mse_ended'),
          mainAxisSize: MainAxisSize.min,
          children: const [
            Icon(Icons.stop_circle_outlined, color: Colors.white54, size: 28),
            SizedBox(height: 8),
            Text('Playback ended',
                style: TextStyle(color: Colors.white60, fontSize: 11)),
          ],
        ),
      );
    }
    if (source.usingFallback) {
      return _Placeholder(
        key: const ValueKey('native_mse_placeholder'),
        child: Column(
          key: const ValueKey('native_mse_bridge_unavailable'),
          mainAxisSize: MainAxisSize.min,
          children: const [
            Icon(Icons.videocam_off_rounded, color: Colors.white54, size: 28),
            SizedBox(height: 8),
            Text(
              'Native frame bridge unavailable\nFFmpeg fallback active',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white60, fontSize: 11),
            ),
          ],
        ),
      );
    }
    if (bridgeUnavailable || !source.frameBridge) {
      return _Placeholder(
        key: const ValueKey('native_mse_placeholder'),
        child: Column(
          key: const ValueKey('native_mse_bridge_unavailable'),
          mainAxisSize: MainAxisSize.min,
          children: const [
            Icon(Icons.videocam_off_rounded, color: Colors.white54, size: 28),
            SizedBox(height: 8),
            Text(
              'Native frame bridge unavailable',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white60, fontSize: 11),
            ),
          ],
        ),
      );
    }
    return _Placeholder(
      key: const ValueKey('native_mse_placeholder'),
      child: Column(
        key: const ValueKey('native_mse_loading'),
        mainAxisSize: MainAxisSize.min,
        children: const [
          SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(
                strokeWidth: 2, color: kNativeMseAccent),
          ),
          SizedBox(height: 8),
          Text('Waiting for native video frame…',
              style: TextStyle(color: Colors.white54, fontSize: 11)),
        ],
      ),
    );
  }
}

class _Placeholder extends StatelessWidget {
  final Widget child;

  const _Placeholder({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: child,
      ),
    );
  }
}

class _StateBanner extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String text;

  const _StateBanner({
    super.key,
    required this.icon,
    required this.color,
    required this.text,
  });

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: const Color(0xCC000000),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: color.withValues(alpha: 0.6), width: 0.8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: color, size: 13),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                text,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String formatNativeMseTime(double ms) {
  if (!ms.isFinite || ms < 0) return '00:00';
  final totalSeconds = (ms / 1000).floor().clamp(0, 359999);
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  if (hours > 0) {
    return '$hours:${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
  }
  return '${minutes.toString().padLeft(2, '0')}:'
      '${seconds.toString().padLeft(2, '0')}';
}

/// Inline MSE video card backed by a native frame bridge
/// ([NativeMseVideoSurface] + [NativeMsePlayerControls]). Supply a
/// [controller] for the real native backend or a [source] for custom/test
/// controllers.
class NativeMseVideoCard extends StatefulWidget {
  final NativeMsePlayerController? controller;
  final NativeMseSurfaceSource? source;
  final bool showControls;
  final double borderRadius;
  final BoxFit fit;
  final String? badge;
  final Duration pollInterval;

  const NativeMseVideoCard({
    super.key,
    this.controller,
    this.source,
    this.showControls = true,
    this.borderRadius = 14,
    this.fit = BoxFit.contain,
    this.badge,
    this.pollInterval = const Duration(milliseconds: 40),
  }) : assert(controller != null || source != null,
            'NativeMseVideoCard requires a controller or source');

  @override
  State<NativeMseVideoCard> createState() => _NativeMseVideoCardState();
}

class _NativeMseVideoCardState extends State<NativeMseVideoCard> {
  NativeMseSurfaceSource? _source;
  NativeMseControllerSource? _adapter;

  @override
  void initState() {
    super.initState();
    _bind();
  }

  void _bind() {
    final external = widget.source;
    if (external != null) {
      _source = external;
      _adapter = null;
    } else if (widget.controller != null) {
      final adapter = NativeMseControllerSource(widget.controller!);
      _adapter = adapter;
      _source = adapter;
    } else {
      _source = null;
    }
  }

  void _unbind() {
    _adapter?.dispose();
    _adapter = null;
    _source = null;
  }

  @override
  void didUpdateWidget(covariant NativeMseVideoCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller &&
        oldWidget.source == widget.source) {
      return;
    }
    _unbind();
    _bind();
  }

  @override
  void dispose() {
    _unbind();
    super.dispose();
  }

  Future<void> _playFromOverlay(NativeMseSurfaceSource source) async {
    try {
      if (source.readyState == 'ended' && source.durationMs > 0) {
        await source.seek(0);
      }
      await source.play();
    } catch (_) {
      // Controller exposes errors through its state/error getters.
    }
  }

  @override
  Widget build(BuildContext context) {
    final source = _source;
    if (source == null) {
      return const SizedBox.shrink();
    }
    return AnimatedBuilder(
      animation: source,
      builder: (context, _) {
        final ended = source.readyState == 'ended';
        final ready = source.readyState.trim();
        final frame = source.lastFrame;
        final badge = widget.badge ??
            'Native MSE'
                '${ready.isEmpty ? '' : ' · $ready'}'
                '${frame != null && frame.width > 0 && frame.height > 0 ? ' · ${frame.width}x${frame.height}' : ''}';
        return DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(widget.borderRadius),
            boxShadow: const [
              BoxShadow(
                color: Color(0x66000000),
                blurRadius: 16,
                offset: Offset(0, 8),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(widget.borderRadius),
            child: Stack(
              fit: StackFit.expand,
              children: [
                NativeMseVideoSurface(
                  source: source,
                  fit: widget.fit,
                  badge: badge,
                  pollInterval: widget.pollInterval,
                ),
                if (source.error != null && source.error!.isNotEmpty)
                  Positioned(
                    left: 8,
                    right: 8,
                    bottom: widget.showControls ? 54 : 8,
                    child: IgnorePointer(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: const Color(0xCC2A0000),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          source.error!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 10),
                        ),
                      ),
                    ),
                  ),
                if (!source.playing && source.error == null && !source.isClosed)
                  Center(
                    child: GestureDetector(
                      key: const ValueKey('native_mse_center_play'),
                      onTap: () {
                        unawaited(_playFromOverlay(source));
                      },
                      child: Container(
                        width: 52,
                        height: 52,
                        decoration: const BoxDecoration(
                          color: Color(0xAA000000),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          ended
                              ? Icons.replay_rounded
                              : Icons.play_arrow_rounded,
                          color: Colors.white,
                          size: 34,
                        ),
                      ),
                    ),
                  ),
                if (widget.showControls)
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: NativeMsePlayerControls(source: source),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Player controls overlay for a [NativeMseSurfaceSource]: play/pause, seek,
/// position/duration, volume and mute. Actions call the controller methods
/// asynchronously and surface failures through the controller's error state.
class NativeMsePlayerControls extends StatelessWidget {
  final NativeMseSurfaceSource source;
  final bool expanded;

  const NativeMsePlayerControls({
    super.key,
    required this.source,
    this.expanded = false,
  });

  void _run(Future<void> Function() action) {
    unawaited(() async {
      try {
        await action();
      } catch (_) {
        // Controller keeps its own error state and notifies listeners.
      }
    }());
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: source,
      builder: (context, _) {
        final c = source;
        final duration =
            c.durationMs.isFinite && c.durationMs > 0 ? c.durationMs : 1.0;
        final rawPos = c.positionMs.isFinite ? c.positionMs : 0.0;
        final pos = rawPos.clamp(0.0, duration).toDouble();
        final ended = c.readyState == 'ended';
        final loading = !c.isInitialized && !c.usingFallback && c.error == null;
        final canPlay = !c.isClosed;
        final volume = c.muted ? 0.0 : c.volume.clamp(0.0, 1.0).toDouble();
        return Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.transparent, Color(0xCC000000)],
            ),
          ),
          padding: const EdgeInsets.fromLTRB(6, 16, 6, 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  if (loading)
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 6),
                      child: SizedBox(
                        key: ValueKey('native_mse_state_loading'),
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: kNativeMseAccent,
                        ),
                      ),
                    ),
                  if (c.error != null)
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 6),
                      child: Icon(
                        Icons.error_outline_rounded,
                        key: ValueKey('native_mse_state_error'),
                        color: kNativeMseAccentAlt,
                        size: 18,
                      ),
                    ),
                  if (ended)
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 6),
                      child: Text(
                        'Ended',
                        key: ValueKey('native_mse_state_ended'),
                        style: TextStyle(
                          color: Colors.white70,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  IconButton(
                    key: const ValueKey('native_mse_play_pause'),
                    tooltip: ended
                        ? 'Replay'
                        : (c.playing ? 'Pause' : 'Play'),
                    onPressed: canPlay
                        ? () {
                            if (ended) {
                              _run(() async {
                                if (c.durationMs > 0) await c.seek(0);
                                await c.play();
                              });
                            } else if (c.playing) {
                              _run(c.pause);
                            } else {
                              _run(c.play);
                            }
                          }
                        : null,
                    icon: Icon(
                      ended
                          ? Icons.replay_rounded
                          : (c.playing
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded),
                      color: Colors.white,
                      size: 22,
                    ),
                    padding: const EdgeInsets.all(6),
                    constraints: const BoxConstraints(
                      minWidth: 34,
                      minHeight: 34,
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '${formatNativeMseTime(rawPos)} / '
                        '${formatNativeMseTime(c.durationMs)}',
                        key: const ValueKey('native_mse_time'),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11.5,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: SliderTheme(
                      data: SliderThemeData(
                        trackHeight: 3,
                        thumbShape:
                            const RoundSliderThumbShape(enabledThumbRadius: 6),
                        overlayShape:
                            const RoundSliderOverlayShape(overlayRadius: 12),
                        activeTrackColor: kNativeMseAccentAlt,
                        inactiveTrackColor: Colors.white24,
                        thumbColor: kNativeMseAccentAlt,
                        overlayColor:
                            kNativeMseAccentAlt.withValues(alpha: 0.2),
                      ),
                      child: Slider(
                        key: const ValueKey('native_mse_seek'),
                        value: pos,
                        max: duration,
                        onChanged: canPlay
                            ? (v) => _run(() => c.seek(v))
                            : null,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('native_mse_mute'),
                    tooltip: c.muted ? 'Unmute' : 'Mute',
                    onPressed: c.isClosed
                        ? null
                        : () => _run(() => c.setMuted(!c.muted)),
                    icon: Icon(
                      c.muted || c.volume == 0.0
                          ? Icons.volume_off_rounded
                          : (c.volume > 0.5
                              ? Icons.volume_up_rounded
                              : Icons.volume_down_rounded),
                      color: Colors.white,
                      size: 21,
                    ),
                    padding: const EdgeInsets.all(6),
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 32,
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
                  SizedBox(
                    width: expanded ? 88 : 64,
                    child: SliderTheme(
                      data: SliderThemeData(
                        trackHeight: 2.5,
                        thumbShape:
                            const RoundSliderThumbShape(enabledThumbRadius: 5),
                        overlayShape:
                            const RoundSliderOverlayShape(overlayRadius: 10),
                        activeTrackColor: kNativeMseAccent,
                        inactiveTrackColor: Colors.white24,
                        thumbColor: kNativeMseAccent,
                      ),
                      child: Slider(
                        key: const ValueKey('native_mse_volume'),
                        value: volume,
                        max: 1.0,
                        onChanged: c.isClosed
                            ? null
                            : (v) => _run(() async {
                                  if (c.muted && v > 0) {
                                    await c.setMuted(false);
                                  }
                                  await c.setVolume(v);
                                }),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
