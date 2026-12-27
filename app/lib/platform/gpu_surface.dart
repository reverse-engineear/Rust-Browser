// Phase 3 platform GPU surface / presentation abstraction.
//
// Shared contract between the Flutter shell and the Linux native plugin
// (`app/linux/runner/gpu_surface_plugin.*`). Protocol v1 uses the
// `rust_browser/gpu_surface` MethodChannel with `StandardMethodCodec`.
//
// The abstraction is deliberately honest about capabilities: zero-copy texture
// embedding is only reported when the native plugin verifies it; otherwise the
// controller falls back to bounded offscreen RGBA readback and records why.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// MethodChannel name shared with the Linux native plugin.
const String kGpuSurfaceChannelName = 'rust_browser/gpu_surface';

/// Protocol version sent with every method call.
const int kGpuSurfaceProtocolVersion = 1;

/// Only pixel format currently supported by [MethodChannelGpuSurfaceHost].
const String kGpuSurfaceFormatRgba8888 = 'rgba8888';

/// Presentation path for a GPU surface.
enum GpuSurfaceKind {
  offscreenReadback('offscreenReadback'),
  nativeTexture('nativeTexture');

  const GpuSurfaceKind(this.wireName);

  /// Canonical wire value used in `mode` and capability payloads.
  final String wireName;

  /// Tolerant parser for wire values (`nativeTexture`, `native_texture`,
  /// `native-texture`, `offscreenReadback`, `offscreen`, ...).
  static GpuSurfaceKind parse(
    Object? raw, {
    GpuSurfaceKind fallback = GpuSurfaceKind.offscreenReadback,
  }) {
    if (raw is GpuSurfaceKind) return raw;
    if (raw is! String) return fallback;
    final key = raw.trim().toLowerCase().replaceAll(RegExp(r'[_\-\s]'), '');
    switch (key) {
      case 'nativetexture':
      case 'native':
      case 'texture':
      case 'textureembedding':
        return GpuSurfaceKind.nativeTexture;
      case 'offscreenreadback':
      case 'offscreen':
      case 'readback':
      case 'offscreenreadbacktexture':
      case '':
        return GpuSurfaceKind.offscreenReadback;
      default:
        return fallback;
    }
  }
}

bool _asBool(Object? value, {bool fallback = false}) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    switch (value.trim().toLowerCase()) {
      case 'true':
      case '1':
      case 'yes':
      case 'on':
        return true;
      case 'false':
      case '0':
      case 'no':
      case 'off':
      case '':
        return false;
    }
  }
  return fallback;
}

int _asInt(Object? value, {int fallback = 0}) {
  if (value is int) return value;
  if (value is num) {
    if (!value.isFinite) return fallback;
    return value.toInt();
  }
  if (value is String) {
    return int.tryParse(value.trim()) ?? double.tryParse(value.trim())?.toInt() ?? fallback;
  }
  return fallback;
}

String _asString(Object? value, {String fallback = ''}) {
  if (value is String) {
    final trimmed = value.trim();
    return trimmed.isEmpty ? fallback : trimmed;
  }
  if (value == null) return fallback;
  final text = value.toString().trim();
  return text.isEmpty ? fallback : text;
}

String? _asNullableString(Object? value) {
  if (value == null) return null;
  final text = value.toString().trim();
  return text.isEmpty ? null : text;
}

Object? _mapValue(Map<Object?, Object?> map, List<String> keys) {
  for (final key in keys) {
    if (map.containsKey(key)) return map[key];
  }
  return null;
}

/// Normalized capability report for the platform GPU surface plugin.
///
/// Normalization enforces honesty: zero-copy is only true when texture
/// embedding is also true, unavailable capabilities carry a reason, and a
/// non-positive [maxDimension] demotes an otherwise-available report.
@immutable
class GpuSurfaceCapabilities {
  const GpuSurfaceCapabilities({
    required this.available,
    required this.textureEmbedding,
    required this.zeroCopy,
    required this.platform,
    required this.backend,
    required this.reason,
    required this.maxDimension,
  });

  /// Parses and normalizes a raw platform capability map. Accepts camelCase
  /// keys as well as snake_case / alternate aliases; missing or malformed
  /// values degrade safely instead of throwing.
  factory GpuSurfaceCapabilities.fromMap(
    Object? raw, {
    String defaultPlatform = 'unknown',
  }) {
    final map = raw is Map ? Map<Object?, Object?>.from(raw) : const <Object?, Object?>{};
    final platform = _asString(
      _mapValue(map, const ['platform']),
      fallback: defaultPlatform,
    );
    var available = _asBool(_mapValue(map, const ['available']));
    var textureEmbedding = _asBool(
      _mapValue(map, const ['textureEmbedding', 'texture_embedding']),
    );
    var zeroCopy = _asBool(_mapValue(map, const ['zeroCopy', 'zero_copy']));
    final backend = _asString(
      _mapValue(map, const ['backend']),
      fallback: available ? 'native' : 'unavailable',
    );
    final maxDimension = math.max(0, _asInt(_mapValue(map, const ['maxDimension', 'max_dimension'])));
    String? reason = _asNullableString(_mapValue(map, const ['reason', 'fallbackReason']));

    if (!textureEmbedding) {
      // Zero-copy cannot exist without texture embedding.
      zeroCopy = false;
    }
    if (!available) {
      textureEmbedding = false;
      zeroCopy = false;
      reason ??= 'gpu surface unavailable';
    } else if (maxDimension <= 0) {
      available = false;
      textureEmbedding = false;
      zeroCopy = false;
      reason ??= 'maxDimension must be positive';
    }
    return GpuSurfaceCapabilities(
      available: available,
      textureEmbedding: textureEmbedding,
      zeroCopy: zeroCopy,
      platform: platform,
      backend: backend,
      reason: reason,
      maxDimension: maxDimension,
    );
  }

  /// Honest unavailable report for missing plugins or unsupported platforms.
  factory GpuSurfaceCapabilities.unavailable({
    String platform = 'unknown',
    String backend = 'unavailable',
    required String reason,
  }) {
    return GpuSurfaceCapabilities(
      available: false,
      textureEmbedding: false,
      zeroCopy: false,
      platform: platform,
      backend: backend,
      reason: reason,
      maxDimension: 0,
    );
  }

  final bool available;
  final bool textureEmbedding;
  final bool zeroCopy;
  final String platform;
  final String backend;
  final String? reason;
  final int maxDimension;

  bool get isZeroCopyVerified => available && textureEmbedding && zeroCopy;

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'available': available,
      'textureEmbedding': textureEmbedding,
      'zeroCopy': zeroCopy,
      'platform': platform,
      'backend': backend,
      'reason': reason,
      'maxDimension': maxDimension,
    };
  }

  @override
  bool operator ==(Object other) {
    return other is GpuSurfaceCapabilities &&
        other.available == available &&
        other.textureEmbedding == textureEmbedding &&
        other.zeroCopy == zeroCopy &&
        other.platform == platform &&
        other.backend == backend &&
        other.reason == reason &&
        other.maxDimension == maxDimension;
  }

  @override
  int get hashCode => Object.hash(
        available,
        textureEmbedding,
        zeroCopy,
        platform,
        backend,
        reason,
        maxDimension,
      );

  @override
  String toString() {
    return 'GpuSurfaceCapabilities(available: $available, '
        'textureEmbedding: $textureEmbedding, zeroCopy: $zeroCopy, '
        'platform: $platform, backend: $backend, reason: $reason, '
        'maxDimension: $maxDimension)';
  }
}

/// Base class for typed GPU surface failures.
class GpuSurfaceException implements Exception {
  GpuSurfaceException(this.message, {this.code, this.cause});

  final String message;
  final String? code;
  final Object? cause;

  @override
  String toString() {
    final codePart = code == null ? '' : ' [$code]';
    return 'GpuSurfaceException$codePart: $message';
  }
}

/// The native plugin is missing, unimplemented, or explicitly unavailable.
class GpuSurfaceUnavailableException extends GpuSurfaceException {
  GpuSurfaceUnavailableException(super.message, {super.code, super.cause});
}

/// The native plugin returned a malformed response.
class GpuSurfaceProtocolException extends GpuSurfaceException {
  GpuSurfaceProtocolException(super.message, {super.code, super.cause});
}

/// Surface handle returned by `createSurface`.
@immutable
class GpuSurfaceHandle {
  const GpuSurfaceHandle({required this.surfaceId, this.textureId});

  factory GpuSurfaceHandle.fromMap(Object? raw) {
    if (raw is! Map) {
      throw GpuSurfaceProtocolException(
        'createSurface response must be a map',
        cause: raw,
      );
    }
    final map = Map<Object?, Object?>.from(raw);
    final surfaceId = _asString(map['surfaceId']);
    if (surfaceId.isEmpty) {
      throw GpuSurfaceProtocolException(
        'createSurface response is missing surfaceId',
        cause: raw,
      );
    }
    final rawTextureId = map['textureId'];
    int? textureId;
    if (rawTextureId != null) {
      if (rawTextureId is num && rawTextureId.isFinite) {
        textureId = rawTextureId.toInt();
      } else if (rawTextureId is String && rawTextureId.trim().isNotEmpty) {
        textureId = int.tryParse(rawTextureId.trim());
        if (textureId == null) {
          throw GpuSurfaceProtocolException(
            'createSurface returned invalid textureId "$rawTextureId"',
            cause: raw,
          );
        }
      } else {
        throw GpuSurfaceProtocolException(
          'createSurface returned invalid textureId',
          cause: raw,
        );
      }
      if (textureId < 0) {
        throw GpuSurfaceProtocolException(
          'createSurface returned negative textureId $textureId',
          cause: raw,
        );
      }
    }
    return GpuSurfaceHandle(surfaceId: surfaceId, textureId: textureId);
  }

  final String surfaceId;
  final int? textureId;

  Map<String, Object?> toMap() => <String, Object?>{
        'surfaceId': surfaceId,
        'textureId': textureId,
      };

  @override
  bool operator ==(Object other) =>
      other is GpuSurfaceHandle && other.surfaceId == surfaceId && other.textureId == textureId;

  @override
  int get hashCode => Object.hash(surfaceId, textureId);

  @override
  String toString() => 'GpuSurfaceHandle(surfaceId: $surfaceId, textureId: $textureId)';
}

/// Abstract platform host for GPU surface operations.
abstract class GpuSurfaceHost {
  Future<GpuSurfaceCapabilities> capabilities();

  Future<GpuSurfaceHandle> createSurface({
    required int width,
    required int height,
    required double scaleFactor,
    required String label,
    required GpuSurfaceKind mode,
  });

  Future<void> resizeSurface(
    String surfaceId, {
    required int width,
    required int height,
    required double scaleFactor,
  });

  Future<void> presentFrame(
    String surfaceId, {
    required int width,
    required int height,
    required Uint8List bytes,
    String format = kGpuSurfaceFormatRgba8888,
    required int sequence,
  });

  Future<void> setVisible(String surfaceId, bool visible);

  Future<void> recoverDevice(String surfaceId);

  Future<void> disposeSurface(String surfaceId);
}

void _validateSurfaceId(String surfaceId) {
  if (surfaceId.trim().isEmpty) {
    throw ArgumentError.value(surfaceId, 'surfaceId', 'must not be empty');
  }
}

void _validateDimensions(int width, int height) {
  if (width <= 0) {
    throw ArgumentError.value(width, 'width', 'must be > 0');
  }
  if (height <= 0) {
    throw ArgumentError.value(height, 'height', 'must be > 0');
  }
}

void _validateScaleFactor(double scaleFactor) {
  if (!scaleFactor.isFinite || scaleFactor <= 0) {
    throw ArgumentError.value(scaleFactor, 'scaleFactor', 'must be finite and > 0');
  }
}

void _validateLabel(String label) {
  if (label.trim().isEmpty) {
    throw ArgumentError.value(label, 'label', 'must not be empty');
  }
}

void _validateBytesLength(int width, int height, Uint8List bytes) {
  final expected = width * height * 4;
  if (bytes.length != expected) {
    throw ArgumentError.value(
      bytes.length,
      'bytes',
      'expected $expected bytes for ${width}x$height rgba8888 frame',
    );
  }
}

String _platformName() {
  switch (defaultTargetPlatform) {
    case TargetPlatform.android:
      return 'android';
    case TargetPlatform.iOS:
      return 'ios';
    case TargetPlatform.linux:
      return 'linux';
    case TargetPlatform.macOS:
      return 'macos';
    case TargetPlatform.windows:
      return 'windows';
    case TargetPlatform.fuchsia:
      return 'fuchsia';
  }
}

/// [GpuSurfaceHost] backed by the `rust_browser/gpu_surface` MethodChannel.
///
/// Missing plugins and explicit unsupported responses degrade gracefully:
/// [capabilities] returns an honest unavailable report instead of throwing,
/// while mutating calls throw [GpuSurfaceUnavailableException] so the
/// controller can record a fallback reason.
class MethodChannelGpuSurfaceHost implements GpuSurfaceHost {
  MethodChannelGpuSurfaceHost({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(kGpuSurfaceChannelName);

  final MethodChannel _channel;

  MethodChannel get channel => _channel;

  @override
  Future<GpuSurfaceCapabilities> capabilities() async {
    try {
      final result = await _channel.invokeMethod<Object?>(
        'capabilities',
        <String, Object?>{'protocolVersion': kGpuSurfaceProtocolVersion},
      );
      if (result is! Map) {
        return GpuSurfaceCapabilities.unavailable(
          platform: _platformName(),
          reason: 'capabilities returned malformed response (${result.runtimeType})',
        );
      }
      return GpuSurfaceCapabilities.fromMap(result, defaultPlatform: _platformName());
    } on MissingPluginException catch (e) {
      return GpuSurfaceCapabilities.unavailable(
        platform: _platformName(),
        reason: 'gpu_surface plugin not registered (MissingPluginException: ${e.message})',
      );
    } on PlatformException catch (e) {
      return GpuSurfaceCapabilities.unavailable(
        platform: _platformName(),
        reason: 'capabilities failed: ${e.code}: ${e.message ?? ''}'.trim(),
      );
    } catch (e) {
      return GpuSurfaceCapabilities.unavailable(
        platform: _platformName(),
        reason: 'capabilities failed: $e',
      );
    }
  }

  @override
  Future<GpuSurfaceHandle> createSurface({
    required int width,
    required int height,
    required double scaleFactor,
    required String label,
    required GpuSurfaceKind mode,
  }) async {
    _validateDimensions(width, height);
    _validateScaleFactor(scaleFactor);
    _validateLabel(label);
    final result = await _invoke('createSurface', <String, Object?>{
      'width': width,
      'height': height,
      'scaleFactor': scaleFactor,
      'label': label,
      'mode': mode.wireName,
    });
    return GpuSurfaceHandle.fromMap(result);
  }

  @override
  Future<void> resizeSurface(
    String surfaceId, {
    required int width,
    required int height,
    required double scaleFactor,
  }) async {
    _validateSurfaceId(surfaceId);
    _validateDimensions(width, height);
    _validateScaleFactor(scaleFactor);
    final result = await _invoke('resizeSurface', <String, Object?>{
      'surfaceId': surfaceId,
      'width': width,
      'height': height,
      'scaleFactor': scaleFactor,
    });
    _expectVoidResult(result, 'resizeSurface');
  }

  @override
  Future<void> presentFrame(
    String surfaceId, {
    required int width,
    required int height,
    required Uint8List bytes,
    String format = kGpuSurfaceFormatRgba8888,
    required int sequence,
  }) async {
    _validateSurfaceId(surfaceId);
    _validateDimensions(width, height);
    if (format != kGpuSurfaceFormatRgba8888) {
      throw ArgumentError.value(format, 'format', 'only rgba8888 is supported');
    }
    if (sequence < 0) {
      throw ArgumentError.value(sequence, 'sequence', 'must be >= 0');
    }
    _validateBytesLength(width, height, bytes);
    final result = await _invoke('presentFrame', <String, Object?>{
      'surfaceId': surfaceId,
      'width': width,
      'height': height,
      'bytes': bytes,
      'format': format,
      'sequence': sequence,
    });
    _expectVoidResult(result, 'presentFrame');
  }

  @override
  Future<void> setVisible(String surfaceId, bool visible) async {
    _validateSurfaceId(surfaceId);
    final result = await _invoke('setVisible', <String, Object?>{
      'surfaceId': surfaceId,
      'visible': visible,
    });
    _expectVoidResult(result, 'setVisible');
  }

  @override
  Future<void> recoverDevice(String surfaceId) async {
    _validateSurfaceId(surfaceId);
    final result = await _invoke('recoverDevice', <String, Object?>{
      'surfaceId': surfaceId,
    });
    _expectVoidResult(result, 'recoverDevice');
  }

  @override
  Future<void> disposeSurface(String surfaceId) async {
    _validateSurfaceId(surfaceId);
    final result = await _invoke('disposeSurface', <String, Object?>{
      'surfaceId': surfaceId,
    });
    _expectVoidResult(result, 'disposeSurface');
  }

  Future<Object?> _invoke(String method, Map<String, Object?> arguments) async {
    final payload = <String, Object?>{
      'protocolVersion': kGpuSurfaceProtocolVersion,
      ...arguments,
    };
    try {
      return await _channel.invokeMethod<Object?>(method, payload);
    } on MissingPluginException catch (e) {
      throw GpuSurfaceUnavailableException(
        'gpu_surface plugin not registered during $method '
        '(MissingPluginException: ${e.message})',
        code: 'MISSING_PLUGIN',
        cause: e,
      );
    } on PlatformException catch (e) {
      final code = (e.code).toUpperCase();
      final message = '$method failed: ${e.code}: ${e.message ?? ''}'.trim();
      if (code == 'UNSUPPORTED' ||
          code == 'UNIMPLEMENTED' ||
          code == 'NOT_IMPLEMENTED' ||
          code == 'UNAVAILABLE' ||
          code == 'MISSING_PLUGIN') {
        throw GpuSurfaceUnavailableException(message, code: e.code, cause: e);
      }
      throw GpuSurfaceException(message, code: e.code, cause: e);
    }
  }

  void _expectVoidResult(Object? result, String method) {
    if (result is Map && result['ok'] == false) {
      final reason = _asString(
        result['reason'] ?? result['error'] ?? result['message'],
        fallback: '$method reported failure',
      );
      throw GpuSurfaceException(reason);
    }
  }
}

/// Platform capability probe helper.
class PlatformGpuSurfaceCapabilities {
  const PlatformGpuSurfaceCapabilities._();

  static const String channelName = kGpuSurfaceChannelName;
  static const int protocolVersion = kGpuSurfaceProtocolVersion;

  /// Probes the native GPU surface plugin and returns normalized capabilities.
  /// Never throws: missing plugins and errors become an unavailable report with
  /// a human-readable [GpuSurfaceCapabilities.reason].
  static Future<GpuSurfaceCapabilities> probe({
    GpuSurfaceHost? host,
    MethodChannel? channel,
  }) async {
    final effective = host ?? MethodChannelGpuSurfaceHost(channel: channel);
    try {
      return await effective.capabilities();
    } on MissingPluginException catch (e) {
      return GpuSurfaceCapabilities.unavailable(
        platform: _platformName(),
        reason: 'gpu_surface plugin not registered (MissingPluginException: ${e.message})',
      );
    } catch (e) {
      return GpuSurfaceCapabilities.unavailable(
        platform: _platformName(),
        reason: 'gpu surface probe failed: $e',
      );
    }
  }
}

/// Lifecycle status for [GpuSurfaceController].
enum GpuSurfaceStatus {
  idle,
  initializing,
  ready,
  recovering,
  unsupported,
  error,
  disposed,
}

/// Immutable snapshot emitted on [GpuSurfaceController.stateStream].
@immutable
class GpuSurfaceState {
  const GpuSurfaceState({
    required this.status,
    required this.surfaceId,
    required this.textureId,
    required this.mode,
    required this.capabilities,
    required this.fallbackReason,
    required this.error,
    required this.visible,
    required this.width,
    required this.height,
    required this.scaleFactor,
    required this.label,
    required this.lastSequence,
    required this.droppedFrames,
    required this.presentedFrames,
    required this.inFlight,
    required this.pendingFrame,
  });

  final GpuSurfaceStatus status;
  final String? surfaceId;
  final int? textureId;
  final GpuSurfaceKind? mode;
  final GpuSurfaceCapabilities? capabilities;
  final String? fallbackReason;
  final String? error;
  final bool visible;
  final int width;
  final int height;
  final double scaleFactor;
  final String label;
  final int lastSequence;
  final int droppedFrames;
  final int presentedFrames;
  final bool inFlight;
  final bool pendingFrame;

  @override
  String toString() {
    return 'GpuSurfaceState(status: ${status.name}, surfaceId: $surfaceId, '
        'mode: ${mode?.wireName}, fallbackReason: $fallbackReason, error: $error, '
        'lastSequence: $lastSequence, droppedFrames: $droppedFrames)';
  }
}

class _PendingFrame {
  _PendingFrame({
    required this.sequence,
    required this.width,
    required this.height,
    required this.bytes,
    required this.format,
    required this.generation,
  });

  final int sequence;
  final int width;
  final int height;
  final Uint8List bytes;
  final String format;
  final int generation;
}

/// Coordinates surface lifecycle, latest-frame drop, backpressure, error state
/// and fallback reporting over a [GpuSurfaceHost].
///
/// Present requests are coalesced to the latest frame while a previous present
/// is in flight: intermediate pending frames are dropped and counted in
/// [droppedFrames]. A single broadcast [stateStream] reports every transition.
class GpuSurfaceController {
  GpuSurfaceController({required this.host});

  final GpuSurfaceHost host;

  GpuSurfaceStatus _status = GpuSurfaceStatus.idle;
  GpuSurfaceCapabilities? _capabilities;
  GpuSurfaceKind? _mode;
  String? _surfaceId;
  int? _textureId;
  String? _fallbackReason;
  String? _error;
  bool _visible = true;
  int _width = 0;
  int _height = 0;
  double _scaleFactor = 1.0;
  String _label = 'main';

  int _nextSequence = 0;
  int _lastSequence = 0;
  int _presentedFrames = 0;
  int _droppedFrames = 0;
  int _generation = 0;

  bool _draining = false;
  bool _inFlight = false;
  _PendingFrame? _pending;
  Future<void>? _drainFuture;

  final StreamController<GpuSurfaceState> _stateController =
      StreamController<GpuSurfaceState>.broadcast(sync: true);

  GpuSurfaceStatus get status => _status;
  GpuSurfaceCapabilities? get capabilities => _capabilities;
  GpuSurfaceKind? get mode => _mode;
  String? get surfaceId => _surfaceId;
  int? get textureId => _textureId;

  /// Why native texture presentation was not used (or why the surface is
  /// unsupported). Null when the preferred path succeeded.
  String? get fallbackReason => _fallbackReason;
  String? get error => _error;
  bool get visible => _visible;
  int get width => _width;
  int get height => _height;
  double get scaleFactor => _scaleFactor;
  String get label => _label;
  int get lastSequence => _lastSequence;
  int get presentedFrames => _presentedFrames;
  int get droppedFrames => _droppedFrames;
  bool get inFlight => _inFlight;
  bool get hasPendingFrame => _pending != null;
  bool get isReady => _status == GpuSurfaceStatus.ready;

  /// Broadcast stream of controller state snapshots.
  Stream<GpuSurfaceState> get stateStream => _stateController.stream;

  GpuSurfaceState get state => GpuSurfaceState(
        status: _status,
        surfaceId: _surfaceId,
        textureId: _textureId,
        mode: _mode,
        capabilities: _capabilities,
        fallbackReason: _fallbackReason,
        error: _error,
        visible: _visible,
        width: _width,
        height: _height,
        scaleFactor: _scaleFactor,
        label: _label,
        lastSequence: _lastSequence,
        droppedFrames: _droppedFrames,
        presentedFrames: _presentedFrames,
        inFlight: _inFlight,
        pendingFrame: _pending != null,
      );

  void _emit() {
    if (!_stateController.isClosed) {
      _stateController.add(state);
    }
  }

  void _requireNotDisposed(String operation) {
    if (_status == GpuSurfaceStatus.disposed) {
      throw StateError('cannot $operation a disposed gpu surface');
    }
  }

  void _requireReady(String operation) {
    _requireNotDisposed(operation);
    if (_status != GpuSurfaceStatus.ready) {
      throw StateError('cannot $operation gpu surface in status ${_status.name}');
    }
  }

  String _errorMessage(Object error) {
    if (error is GpuSurfaceException) return error.message;
    if (error is PlatformException) {
      final message = error.message;
      return message == null || message.trim().isEmpty
          ? error.code
          : '${error.code}: $message';
    }
    if (error is MissingPluginException) {
      return 'gpu_surface plugin not registered (MissingPluginException: ${error.message})';
    }
    return error.toString();
  }

  GpuSurfaceException _translateError(Object error) {
    if (error is GpuSurfaceException) return error;
    if (error is MissingPluginException) {
      return GpuSurfaceUnavailableException(
        'gpu_surface plugin not registered (MissingPluginException: ${error.message})',
        code: 'MISSING_PLUGIN',
        cause: error,
      );
    }
    if (error is PlatformException) {
      final code = error.code.toUpperCase();
      final message = '${error.code}: ${error.message ?? ''}'.trim();
      if (code == 'UNSUPPORTED' ||
          code == 'UNIMPLEMENTED' ||
          code == 'NOT_IMPLEMENTED' ||
          code == 'UNAVAILABLE' ||
          code == 'MISSING_PLUGIN') {
        return GpuSurfaceUnavailableException(message, code: error.code, cause: error);
      }
      return GpuSurfaceException(message, code: error.code, cause: error);
    }
    if (error is GpuSurfaceProtocolException) return error;
    return GpuSurfaceException(error.toString(), cause: error);
  }

  /// Probes capabilities, chooses native texture embedding when honestly
  /// available, otherwise falls back to offscreen readback, and creates the
  /// surface. Returns true when a surface is ready; false with
  /// [GpuSurfaceStatus.unsupported] (and [fallbackReason]) when no path exists.
  Future<bool> initialize({
    required int width,
    required int height,
    required double scaleFactor,
    String label = 'main',
    GpuSurfaceKind preferredMode = GpuSurfaceKind.nativeTexture,
  }) async {
    _requireNotDisposed('initialize');
    if (_status != GpuSurfaceStatus.idle && _status != GpuSurfaceStatus.error) {
      throw StateError('gpu surface already initialized (status: ${_status.name})');
    }
    _validateDimensions(width, height);
    _validateScaleFactor(scaleFactor);
    _validateLabel(label);

    _width = width;
    _height = height;
    _scaleFactor = scaleFactor;
    _label = label;
    _error = null;
    _fallbackReason = null;
    _status = GpuSurfaceStatus.initializing;
    _emit();

    final GpuSurfaceCapabilities caps;
    try {
      caps = await host.capabilities();
    } catch (e) {
      final unavailable = GpuSurfaceCapabilities.unavailable(
        platform: _platformName(),
        reason: _errorMessage(e),
      );
      _capabilities = unavailable;
      _fallbackReason = unavailable.reason;
      _status = GpuSurfaceStatus.unsupported;
      _emit();
      return false;
    }
    _capabilities = caps;

    if (!caps.available) {
      _fallbackReason = caps.reason ?? 'gpu surface unavailable';
      _status = GpuSurfaceStatus.unsupported;
      _emit();
      return false;
    }

    GpuSurfaceKind selected;
    String? fallbackReason;
    if (preferredMode == GpuSurfaceKind.nativeTexture &&
        caps.textureEmbedding &&
        caps.available) {
      selected = GpuSurfaceKind.nativeTexture;
    } else if (preferredMode == GpuSurfaceKind.nativeTexture) {
      selected = GpuSurfaceKind.offscreenReadback;
      final detail = caps.reason ?? 'native texture embedding is not supported';
      fallbackReason =
          'native texture unavailable ($detail); using offscreen readback';
    } else {
      selected = GpuSurfaceKind.offscreenReadback;
    }

    var created = await _tryCreate(selected, fallbackReason);
    if (created != null) return true;

    // Native creation failed; try offscreen once if it is a different mode and
    // the failure was not an outright missing/unsupported plugin.
    if (selected == GpuSurfaceKind.nativeTexture &&
        _lastCreateFailureWasRecoverable) {
      final nativeFailure = _lastCreateFailureReason ?? 'createSurface failed';
      fallbackReason =
          'native texture create failed ($nativeFailure); using offscreen readback';
      created = await _tryCreate(GpuSurfaceKind.offscreenReadback, fallbackReason);
      if (created != null) return true;
    }
    return false;
  }

  bool _lastCreateFailureWasRecoverable = false;
  String? _lastCreateFailureReason;

  Future<GpuSurfaceHandle?> _tryCreate(
    GpuSurfaceKind kind,
    String? fallbackReason,
  ) async {
    try {
      final handle = await host.createSurface(
        width: _width,
        height: _height,
        scaleFactor: _scaleFactor,
        label: _label,
        mode: kind,
      );
      _surfaceId = handle.surfaceId;
      _textureId = handle.textureId;
      _mode = kind;
      _fallbackReason = fallbackReason;
      _status = GpuSurfaceStatus.ready;
      _error = null;
      _nextSequence = 0;
      _lastSequence = 0;
      _presentedFrames = 0;
      _droppedFrames = 0;
      _generation++;
      _pending = null;
      _inFlight = false;
      _lastCreateFailureWasRecoverable = false;
      _lastCreateFailureReason = null;
      _emit();
      return handle;
    } catch (e) {
      final translated = _translateError(e);
      _lastCreateFailureWasRecoverable = translated is! GpuSurfaceUnavailableException;
      _lastCreateFailureReason = translated.message;
      _surfaceId = null;
      _textureId = null;
      _mode = kind;
      _error = translated.message;
      _fallbackReason = fallbackReason ?? translated.message;
      _status = translated is GpuSurfaceUnavailableException
          ? GpuSurfaceStatus.unsupported
          : GpuSurfaceStatus.error;
      _emit();
      return null;
    }
  }

  Future<void> resize({
    required int width,
    required int height,
    required double scaleFactor,
  }) async {
    _requireReady('resize');
    _validateDimensions(width, height);
    _validateScaleFactor(scaleFactor);
    final id = _surfaceId!;
    try {
      await host.resizeSurface(
        id,
        width: width,
        height: height,
        scaleFactor: scaleFactor,
      );
    } catch (e) {
      _recordError(e);
      rethrow;
    }
    _width = width;
    _height = height;
    _scaleFactor = scaleFactor;
    // Pending frames were rendered for the old dimensions.
    _dropPending();
    _generation++;
    _emit();
  }

  /// Submit an `rgba8888` frame for presentation.
  ///
  /// While a previous [host.presentFrame] call is in flight, only the newest
  /// pending frame is kept; replacing a pending frame increments
  /// [droppedFrames]. The returned future completes once the drain loop for the
  /// current burst has finished (or throws if the host present fails, leaving
  /// the controller in [GpuSurfaceStatus.error]).
  Future<void> presentFrame({
    required int width,
    required int height,
    required Uint8List bytes,
    String format = kGpuSurfaceFormatRgba8888,
    int? sequence,
  }) {
    _requireReady('present a frame to');
    _validateDimensions(width, height);
    if (format != kGpuSurfaceFormatRgba8888) {
      throw ArgumentError.value(format, 'format', 'only rgba8888 is supported');
    }
    final expected = width * height * 4;
    if (bytes.length != expected) {
      throw ArgumentError.value(
        bytes.length,
        'bytes',
        'expected $expected bytes for ${width}x$height rgba8888 frame',
      );
    }
    final int seq;
    if (sequence == null) {
      _nextSequence++;
      seq = _nextSequence;
    } else {
      if (sequence < 0) {
        throw ArgumentError.value(sequence, 'sequence', 'must be >= 0');
      }
      seq = sequence;
      _nextSequence = math.max(_nextSequence, seq);
    }

    if (_pending != null) {
      _droppedFrames++;
    }
    _pending = _PendingFrame(
      sequence: seq,
      width: width,
      height: height,
      bytes: bytes,
      format: format,
      generation: _generation,
    );

    if (!_draining) {
      _drainFuture = _drain();
    }
    return _drainFuture!;
  }

  void _dropPending() {
    if (_pending != null) {
      _pending = null;
      _droppedFrames++;
    }
  }

  Future<void> _drain() async {
    _draining = true;
    try {
      while (_pending != null) {
        final frame = _pending!;
        _pending = null;
        if (frame.generation != _generation || _status != GpuSurfaceStatus.ready) {
          _droppedFrames++;
          _emit();
          continue;
        }
        final id = _surfaceId;
        if (id == null) {
          throw StateError('gpu surface has no surfaceId');
        }
        _inFlight = true;
        _emit();
        try {
          await host.presentFrame(
            id,
            width: frame.width,
            height: frame.height,
            bytes: frame.bytes,
            format: frame.format,
            sequence: frame.sequence,
          );
        } catch (e) {
          final translated = _translateError(e);
          _inFlight = false;
          _pending = null;
          _status = GpuSurfaceStatus.error;
          _error = translated.message;
          _emit();
          throw translated;
        }
        _inFlight = false;
        _lastSequence = frame.sequence;
        _presentedFrames++;
        _error = null;
        _emit();
      }
    } finally {
      _inFlight = false;
      _draining = false;
      _drainFuture = null;
    }
  }

  Future<void> setVisible(bool visible) async {
    _requireReady('set visibility of');
    final id = _surfaceId!;
    try {
      await host.setVisible(id, visible);
    } catch (e) {
      _recordError(e);
      rethrow;
    }
    _visible = visible;
    _emit();
  }

  /// Recover from a lost GPU device. Pending frames are dropped and the device
  /// is re-initialized by the host while keeping the surface id and sequence
  /// monotonic.
  Future<void> recoverDevice() async {
    _requireNotDisposed('recover');
    if (_status != GpuSurfaceStatus.ready && _status != GpuSurfaceStatus.error) {
      throw StateError('cannot recover gpu surface in status ${_status.name}');
    }
    final id = _surfaceId;
    if (id == null) {
      throw StateError('gpu surface has no surfaceId to recover');
    }
    _dropPending();
    _generation++;
    _status = GpuSurfaceStatus.recovering;
    _error = null;
    _emit();
    try {
      await host.recoverDevice(id);
    } catch (e) {
      _recordError(e);
      rethrow;
    }
    _status = GpuSurfaceStatus.ready;
    _error = null;
    _emit();
  }

  /// Release the surface. Best-effort: the controller always ends in
  /// [GpuSurfaceStatus.disposed]; a host error is recorded in [error].
  Future<void> dispose() async {
    if (_status == GpuSurfaceStatus.disposed) return;
    _dropPending();
    _generation++;
    final id = _surfaceId;
    if (id != null) {
      try {
        await host.disposeSurface(id);
      } catch (e) {
        _error = _errorMessage(e);
      }
    }
    _surfaceId = null;
    _textureId = null;
    _status = GpuSurfaceStatus.disposed;
    _emit();
  }

  void _recordError(Object e) {
    final translated = _translateError(e);
    _error = translated.message;
    _status = GpuSurfaceStatus.error;
    _emit();
  }

  /// Closes the state stream. Call after [dispose] when the controller is no
  /// longer needed.
  Future<void> close() async {
    if (!_stateController.isClosed) {
      await _stateController.close();
    }
  }
}
