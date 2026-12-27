// Native MSE (Media Source Extensions) playback bridge.
//
// The Rust engine (media.rs) exposes `mse_session_*` FFI symbols that append
// SourceBuffer chunks to a temporary fMP4/WebM container and probe codec /
// duration / dimensions with FFmpeg. This controller drives those sessions and
// reuses the existing FFmpeg `PlayerController` to decode the accumulated temp
// file into RGBA frames. Symbols are looked up lazily and tolerated when an
// older engine library does not export them (`mseSupported == false`).

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../engine/engine.dart';
import 'media_capabilities.dart';
import 'native_mse_channel.dart';
import 'player_controller.dart';

const String defaultMseMime = 'video/mp4; codecs="avc1.42E01E, mp4a.40.2"';

// ---------------------------------------------------------------------------
// C ABI bindings
// ---------------------------------------------------------------------------

typedef _MseNewC = Uint64 Function();
typedef _MseNewD = int Function();
typedef _MseAddSbC = Int32 Function(Uint64, Uint32, Pointer<Uint8>);
typedef _MseAddSbD = int Function(int, int, Pointer<Uint8>);
typedef _MseAppendC = Int32 Function(
    Uint64, Uint32, Pointer<Uint8>, Pointer<Uint8>, Uint64);
typedef _MseAppendD = int Function(
    int, int, Pointer<Uint8>, Pointer<Uint8>, int);
typedef _MseRemoveRangeC = Int32 Function(Uint64, Uint32, Double, Double);
typedef _MseRemoveRangeD = int Function(int, int, double, double);
typedef _MseAbortC = Int32 Function(Uint64, Uint32);
typedef _MseAbortD = int Function(int, int);
typedef _MseChangeTypeC = Int32 Function(Uint64, Uint32, Pointer<Uint8>);
typedef _MseChangeTypeD = int Function(int, int, Pointer<Uint8>);
typedef _MseEosC = Int32 Function(Uint64, Pointer<Uint8>);
typedef _MseEosD = int Function(int, Pointer<Uint8>);
typedef _MseCloseC = Int32 Function(Uint64);
typedef _MseCloseD = int Function(int);
typedef _MseSetDurationC = Int32 Function(Uint64, Double);
typedef _MseSetDurationD = int Function(int, double);
typedef _MseStateC = Pointer<Uint8> Function(Uint64);
typedef _MseStateD = Pointer<Uint8> Function(int);
typedef _MsePathC = Pointer<Uint8> Function(Uint64);
typedef _MsePathD = Pointer<Uint8> Function(int);
typedef _MseSbPathC = Pointer<Uint8> Function(Uint64, Uint32);
typedef _MseSbPathD = Pointer<Uint8> Function(int, int);
typedef _MseLastErrorC = Pointer<Uint8> Function();
typedef _MseLastErrorD = Pointer<Uint8> Function();
typedef _MseFreeStringC = Void Function(Pointer<Uint8>);
typedef _MseFreeStringD = void Function(Pointer<Uint8>);
typedef _MseSupportC = Int32 Function(Pointer<Uint8>);
typedef _MseSupportD = int Function(Pointer<Uint8>);
typedef _MseAddKeyC = Int32 Function(Uint64, Pointer<Uint8>, Pointer<Uint8>);
typedef _MseAddKeyD = int Function(int, Pointer<Uint8>, Pointer<Uint8>);
typedef _MseMallocC = Pointer<Uint8> Function(Int64);
typedef _MseMallocD = Pointer<Uint8> Function(int);
typedef _MseLibcFreeC = Void Function(Pointer<Uint8>);
typedef _MseLibcFreeD = void Function(Pointer<Uint8>);

DynamicLibrary _openMseLibc() {
  if (Platform.isLinux) return DynamicLibrary.open('libc.so.6');
  if (Platform.isAndroid) {
    for (final name in ['libc.so', 'libc.so.6']) {
      try {
        return DynamicLibrary.open(name);
      } catch (_) {}
    }
    return DynamicLibrary.process();
  }
  if (Platform.isWindows) {
    for (final name in ['ucrtbase.dll', 'msvcrt.dll']) {
      try {
        return DynamicLibrary.open(name);
      } catch (_) {}
    }
    return DynamicLibrary.process();
  }
  return DynamicLibrary.process();
}

final DynamicLibrary _mseLibc = _openMseLibc();
final _MseMallocD _mseMalloc =
    _mseLibc.lookupFunction<_MseMallocC, _MseMallocD>('malloc');
final _MseLibcFreeD _mseLibcFree =
    _mseLibc.lookupFunction<_MseLibcFreeC, _MseLibcFreeD>('free');

T _mseWithCString<T>(String value, T Function(Pointer<Uint8>) body) {
  final bytes = utf8.encode(value);
  final buf = _mseMalloc(bytes.length + 1);
  final view = buf.asTypedList(bytes.length + 1);
  view.setAll(0, bytes);
  view[bytes.length] = 0;
  try {
    return body(buf);
  } finally {
    _mseLibcFree(buf);
  }
}

String _mseReadCString(Pointer<Uint8> ptr) {
  if (ptr == nullptr) return '';
  final bytes = <int>[];
  var i = 0;
  while (true) {
    final b = ptr[i];
    if (b == 0) break;
    bytes.add(b);
    i++;
  }
  return utf8.decode(bytes, allowMalformed: true);
}

class _MseApi {
  final _MseNewD sessionNew;
  final _MseAddSbD addSourceBuffer;
  final _MseAppendD appendChunk;
  final _MseRemoveRangeD removeRange;
  final _MseAbortD abort;
  final _MseChangeTypeD changeType;
  final _MseEosD endOfStream;
  final _MseCloseD closeSession;
  final _MseSetDurationD setDuration;
  final _MseStateD stateJson;
  final _MsePathD sourcePath;
  final _MseSbPathD sourceBufferPath;
  final _MseLastErrorD lastError;
  final _MseFreeStringD freeString;
  final _MseSupportD isTypeSupported;
  final _MseAddKeyD? addKey;

  const _MseApi({
    required this.sessionNew,
    required this.addSourceBuffer,
    required this.appendChunk,
    required this.removeRange,
    required this.abort,
    required this.changeType,
    required this.endOfStream,
    required this.closeSession,
    required this.setDuration,
    required this.stateJson,
    required this.sourcePath,
    required this.sourceBufferPath,
    required this.lastError,
    required this.freeString,
    required this.isTypeSupported,
    this.addKey,
  });

  static _MseApi? tryLoad() {
    try {
      final lib = engineLibrary();
      _MseAddKeyD? addKey;
      for (final name in const ['media_mse_add_key', 'mse_session_add_key']) {
        try {
          addKey = lib.lookupFunction<_MseAddKeyC, _MseAddKeyD>(name);
          break;
        } catch (_) {}
      }
      return _MseApi(
        sessionNew:
            lib.lookupFunction<_MseNewC, _MseNewD>('mse_session_new'),
        addSourceBuffer: lib.lookupFunction<_MseAddSbC, _MseAddSbD>(
            'mse_session_add_source_buffer'),
        appendChunk: lib.lookupFunction<_MseAppendC, _MseAppendD>(
            'mse_session_append_chunk'),
        removeRange: lib.lookupFunction<_MseRemoveRangeC, _MseRemoveRangeD>(
            'mse_session_remove_range'),
        abort: lib.lookupFunction<_MseAbortC, _MseAbortD>('mse_session_abort'),
        changeType: lib.lookupFunction<_MseChangeTypeC, _MseChangeTypeD>(
            'mse_session_change_type'),
        endOfStream: lib.lookupFunction<_MseEosC, _MseEosD>(
            'mse_session_end_of_stream'),
        closeSession:
            lib.lookupFunction<_MseCloseC, _MseCloseD>('mse_session_close'),
        setDuration: lib.lookupFunction<_MseSetDurationC, _MseSetDurationD>(
            'mse_session_set_duration'),
        stateJson:
            lib.lookupFunction<_MseStateC, _MseStateD>('mse_session_state'),
        sourcePath:
            lib.lookupFunction<_MsePathC, _MsePathD>('mse_source_path'),
        sourceBufferPath: lib.lookupFunction<_MseSbPathC, _MseSbPathD>(
            'mse_source_buffer_path'),
        lastError: lib.lookupFunction<_MseLastErrorC, _MseLastErrorD>(
            'mse_session_last_error'),
        freeString: lib
            .lookupFunction<_MseFreeStringC, _MseFreeStringD>('mse_free_string'),
        isTypeSupported: lib.lookupFunction<_MseSupportC, _MseSupportD>(
            'mse_is_type_supported'),
        addKey: addKey,
      );
    } catch (_) {
      return null;
    }
  }

  String takeLastError() {
    final ptr = lastError();
    if (ptr == nullptr) return 'unknown MSE error';
    final message = _mseReadCString(ptr);
    freeString(ptr);
    return message.isEmpty ? 'unknown MSE error' : message;
  }

  String takeString(Pointer<Uint8> ptr) {
    if (ptr == nullptr) return '';
    final value = _mseReadCString(ptr);
    freeString(ptr);
    return value;
  }

  int appendBufferBytes(int sessionId, int sourceBufferId, String mime, Uint8List data) {
    final buf = _mseMalloc(data.isEmpty ? 1 : data.length);
    if (data.isNotEmpty) {
      buf.asTypedList(data.length).setAll(0, data);
    }
    try {
      return _mseWithCString(
        mime,
        (mimePtr) => appendChunk(
          sessionId,
          sourceBufferId,
          mimePtr,
          buf,
          data.length,
        ),
      );
    } finally {
      _mseLibcFree(buf);
    }
  }

  MseState? readState(int sessionId) {
    final ptr = stateJson(sessionId);
    if (ptr == nullptr) return null;
    final text = takeString(ptr);
    if (text.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) return MseState.fromJson(decoded);
    } catch (_) {}
    return null;
  }
}

_MseApi? _cachedMseApi;
bool _mseApiAttempted = false;

_MseApi? _loadMseApi() {
  if (!_mseApiAttempted) {
    _mseApiAttempted = true;
    _cachedMseApi = _MseApi.tryLoad();
  }
  return _cachedMseApi;
}

/// True when the loaded Rust engine exports the native MSE backend symbols.
bool get mseSupported => _loadMseApi() != null;

/// True when the loaded engine exports the external-key encrypted MSE bridge
/// (`media_mse_add_key` / `mse_session_add_key`).
bool get mseEncryptedSupported => _loadMseApi()?.addKey != null;

/// Probes a MIME/codec string against FFmpeg's decoder table (via the native
/// engine). Returns false when the MSE backend symbols are unavailable.
bool mseIsTypeSupported(String mime) {
  if (mime.trim().isEmpty) return false;
  final api = _loadMseApi();
  if (api == null) return false;
  return _mseWithCString(mime, (p) => api.isTypeSupported(p)) != 0;
}

// ---------------------------------------------------------------------------
// State models
// ---------------------------------------------------------------------------

class MseSourceBufferState {
  final int id;
  final String mime;
  final String path;
  final int bytes;
  final int chunks;
  final bool removed;
  final bool updating;

  const MseSourceBufferState({
    required this.id,
    required this.mime,
    required this.path,
    required this.bytes,
    required this.chunks,
    required this.removed,
    required this.updating,
  });

  factory MseSourceBufferState.fromJson(Map<String, dynamic> j) {
    return MseSourceBufferState(
      id: (j['id'] as num?)?.toInt() ?? 0,
      mime: j['mime'] as String? ?? '',
      path: j['path'] as String? ?? '',
      bytes: (j['bytes'] as num?)?.toInt() ?? 0,
      chunks: (j['chunks'] as num?)?.toInt() ?? 0,
      removed: j['removed'] == true,
      updating: j['updating'] == true,
    );
  }
}

class MseState {
  final int id;
  final String readyState;
  final double duration;
  final double durationMs;
  final String? error;
  final String tempPath;
  final String rawTempPath;
  final bool encrypted;
  final int keyCount;
  final bool decrypted;
  final bool decoding;
  final int width;
  final int height;
  final int bytesWritten;
  final int chunks;
  final List<List<double>> buffered;
  final List<MseSourceBufferState> sourceBuffers;
  final bool ended;
  final bool closed;

  const MseState({
    required this.id,
    required this.readyState,
    required this.duration,
    required this.durationMs,
    required this.error,
    required this.tempPath,
    this.rawTempPath = '',
    this.encrypted = false,
    this.keyCount = 0,
    this.decrypted = false,
    required this.decoding,
    required this.width,
    required this.height,
    required this.bytesWritten,
    required this.chunks,
    required this.buffered,
    required this.sourceBuffers,
    required this.ended,
    required this.closed,
  });

  factory MseState.fromJson(Map<String, dynamic> j) {
    final ranges = <List<double>>[];
    final rawBuffered = j['buffered'];
    if (rawBuffered is List) {
      for (final r in rawBuffered) {
        if (r is List && r.length >= 2) {
          final a = (r[0] as num?)?.toDouble() ?? 0.0;
          final b = (r[1] as num?)?.toDouble() ?? 0.0;
          ranges.add(<double>[a, b]);
        }
      }
    }
    final sbs = <MseSourceBufferState>[];
    final rawSbs = j['sourceBuffers'];
    if (rawSbs is List) {
      for (final sb in rawSbs) {
        if (sb is Map<String, dynamic>) {
          sbs.add(MseSourceBufferState.fromJson(sb));
        }
      }
    }
    final err = j['error'];
    return MseState(
      id: (j['id'] as num?)?.toInt() ?? 0,
      readyState: j['readyState'] as String? ?? 'closed',
      duration: (j['duration'] as num?)?.toDouble() ?? 0.0,
      durationMs: (j['durationMs'] as num?)?.toDouble() ?? 0.0,
      error: err == null ? null : '$err',
      tempPath: j['tempPath'] as String? ?? '',
      rawTempPath: j['rawTempPath'] as String? ?? '',
      encrypted: j['encrypted'] == true,
      keyCount: (j['keyCount'] as num?)?.toInt() ?? 0,
      decrypted: j['decrypted'] == true,
      decoding: j['decoding'] == true,
      width: (j['width'] as num?)?.toInt() ?? 0,
      height: (j['height'] as num?)?.toInt() ?? 0,
      bytesWritten: (j['bytesWritten'] as num?)?.toInt() ?? 0,
      chunks: (j['chunks'] as num?)?.toInt() ?? 0,
      buffered: ranges,
      sourceBuffers: sbs,
      ended: j['ended'] == true,
      closed: j['closed'] == true,
    );
  }

  bool get isOpen => readyState == 'open';
  bool get isEnded => readyState == 'ended';
  bool get isClosed => readyState == 'closed';
}

// ---------------------------------------------------------------------------
// Controller / segment play helper
// ---------------------------------------------------------------------------

/// Minimal controller surface used by the EME/MSE JS bridge. [MsePlayerController]
/// implements it for the native FFmpeg-backed MSE session; tests can provide a
/// lightweight fake controller without loading the engine library.
abstract class MseControllerLike {
  bool get supported;
  bool get sessionReady;
  String? get error;
  String get mime;
  bool get isClosed;
  bool get supportsEncrypted;
  bool get encrypted;
  int get keyCount;
  int? get sessionId;
  double get durationMs;
  String? get tempPath;
  MseState? get state;

  Future<void> appendBuffer(Uint8List data, {
    String? mime,
    int? sourceBufferId,
  });
  Future<void> addKey(String kidHex, String keyHex);
  Future<void> addSourceBuffer(int sourceBufferId, String mime);
  Future<void> removeRange(double startSec, double endSec, {int? sourceBufferId});
  Future<void> abort({int? sourceBufferId});
  Future<void> changeType(String mime, {int? sourceBufferId});
  Future<void> setDuration(double seconds);
  Future<void> endOfStream({String? error});
  Future<void> close();
  void dispose();
}

/// Drives one Rust `MseSession` and decodes its temp container with the shared
/// FFmpeg `PlayerController`. Every successful append reopens the FFmpeg player
/// on the updated temp file while preserving position, rate, volume and
/// play/pause intent.
class MsePlayerController extends ChangeNotifier implements MseControllerLike {
  final int width;
  final int height;
  final int sourceBufferId;
  final _MseApi? _api;

  String _mime;
  int? _sessionId;
  MseState? _state;
  String? _error;
  bool _closed = false;
  bool _disposed = false;
  bool _wantPlaying;
  bool _restarting = false;
  double _pendingSeekMs = 0.0;

  PlayerController? _player;
  StreamSubscription<Uint8List>? _playerFrameSub;
  final StreamController<Uint8List> _frameController =
      StreamController<Uint8List>.broadcast();
  Uint8List? _lastFrameBytes;

  MsePlayerController({
    String mime = defaultMseMime,
    this.width = 480,
    this.height = 270,
    this.sourceBufferId = 1,
    bool autoPlay = true,
  })  : _mime = mime,
        _wantPlaying = autoPlay,
        _api = _loadMseApi() {
    final api = _api;
    if (api == null) {
      _error = 'MSE backend is not supported by the loaded engine library';
      return;
    }
    final id = api.sessionNew();
    if (id == 0) {
      _error = api.takeLastError();
      return;
    }
    _sessionId = id;
    final sbId = sourceBufferId > 0 ? sourceBufferId : 1;
    final rc = _mseWithCString(
      _mime,
      (p) => api.addSourceBuffer(id, sbId, p),
    );
    if (rc != 0) {
      _error = api.takeLastError();
    }
    _refreshState(notify: false);
  }

  bool get supported => _api != null;
  bool get sessionReady => _api != null && _sessionId != null;
  bool get supportsEncrypted => _api?.addKey != null;
  MediaCodecCapabilities get codecCapabilities => probeMediaCodecCapabilities();
  bool get encrypted => _state?.encrypted ?? false;
  int get keyCount => _state?.keyCount ?? 0;
  int? get sessionId => _sessionId;
  MseState? get state => _state;
  String get readyState => _state?.readyState ?? (_error != null ? 'error' : 'closed');
  String? get error => _error;
  String? get tempPath {
    final p = _state?.tempPath;
    return (p == null || p.isEmpty) ? null : p;
  }

  String get mime => _mime;
  bool get decoding => _state?.decoding ?? false;
  bool get isClosed => _closed || (_state?.isClosed ?? false);
  double get durationSeconds => _state?.duration ?? 0.0;
  double get durationMs =>
      _player?.durationMs ?? (_state?.durationMs ?? 0.0);
  double get positionMs => _player?.positionMs ?? _pendingSeekMs;
  bool get playing => _player?.playing ?? false;
  double get rate => _player?.rate ?? 1.0;
  double get volume => _player?.volume ?? 1.0;
  bool get muted => _player?.muted ?? false;

  /// The underlying FFmpeg-backed player for the current temp file. Replaced
  /// whenever chunks are appended; safe to pass to the existing player widgets.
  PlayerController? get player => _player;
  ui.Image? get image => _player?.image;
  Uint8List? get lastFrameBytes => _player?.lastFrameBytes ?? _lastFrameBytes;
  int get frameSerial => _player?.frameSerial ?? 0;
  Stream<Uint8List> get frameStream => _frameController.stream;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _refreshState({bool notify = true}) {
    final api = _api;
    final id = _sessionId;
    if (api == null || id == null) return;
    final st = api.readState(id);
    if (st != null) {
      _state = st;
      if (st.error != null && st.error!.isNotEmpty) {
        _error = st.error;
      }
    }
    if (notify) _notify();
  }

  MseState? refreshState({bool notify = true}) {
    _refreshState(notify: notify);
    return _state;
  }

  /// Register an additional SourceBuffer on the native session. The primary
  /// buffer id supplied to the constructor is already registered.
  @override
  Future<void> addSourceBuffer(int sourceBufferId, String mime) async {
    if (_disposed) throw StateError('MSE controller has been disposed');
    final api = _api;
    if (api == null) {
      throw UnsupportedError(
          'MSE backend is not supported by the loaded engine library');
    }
    if (_closed || _sessionId == null) {
      throw StateError('MSE session is closed');
    }
    final effectiveMime = mime.trim();
    if (effectiveMime.isEmpty) {
      throw StateError('MSE addSourceBuffer requires a MIME type');
    }
    final rc = _mseWithCString(
      effectiveMime,
      (p) => api.addSourceBuffer(_sessionId!, sourceBufferId, p),
    );
    if (rc != 0) {
      final message = api.takeLastError();
      _error = message;
      _refreshState(notify: false);
      _notify();
      throw StateError('MSE addSourceBuffer failed: $message');
    }
    _error = null;
    _refreshState(notify: false);
    _notify();
  }

  /// Append an init segment or media segment for [sourceBufferId] (defaults to
  /// the controller's primary buffer). Throws [StateError] on native failure
  /// and [UnsupportedError] when the engine lacks MSE symbols.
  Future<void> appendBuffer(
    Uint8List data, {
    String? mime,
    int? sourceBufferId,
  }) async {
    if (_disposed) throw StateError('MSE controller has been disposed');
    final api = _api;
    if (api == null) {
      throw UnsupportedError(
          'MSE backend is not supported by the loaded engine library');
    }
    if (_closed || _sessionId == null) {
      throw StateError('MSE session is closed');
    }
    final effectiveMime = (mime ?? _mime).trim();
    final sbId = sourceBufferId ?? this.sourceBufferId;
    final rc = api.appendBufferBytes(
      _sessionId!,
      sbId,
      effectiveMime,
      data,
    );
    if (rc != 0) {
      final message = api.takeLastError();
      _error = message;
      _refreshState(notify: false);
      _notify();
      throw StateError('MSE appendBuffer failed: $message');
    }
    _error = null;
    _refreshState(notify: false);
    _syncPlayer();
    _notify();
  }

  /// Convenience for feeding hex payloads straight from the JS MSE queue
  /// (`engine_js_take_mse_chunks` `dataHex` field).
  Future<void> appendHex(
    String dataHex, {
    String? mime,
    int? sourceBufferId,
  }) async {
    final Uint8List bytes;
    try {
      final clean = dataHex.trim();
      bytes = Uint8List(clean.length ~/ 2);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
      }
    } catch (e) {
      throw StateError('invalid MSE hex payload: $e');
    }
    await appendBuffer(bytes, mime: mime, sourceBufferId: sourceBufferId);
  }

  /// Supply an external content key (EME/CDM key id + key, 16 bytes hex each)
  /// for encrypted MSE chunks. On success the native session decrypts /
  /// repackages its temp container and reopens the FFmpeg player. Throws
  /// [UnsupportedError] when the engine lacks key support, [FormatException]
  /// for invalid hex, and [StateError] with the native error for a wrong key.
  Future<void> addKey(String kidHex, String keyHex) async {
    if (_disposed) throw StateError('MSE controller has been disposed');
    final api = _api;
    if (api == null) {
      throw UnsupportedError(
          'MSE backend is not supported by the loaded engine library');
    }
    final addKeyFn = api.addKey;
    if (addKeyFn == null) {
      throw UnsupportedError(
          'Encrypted MSE key support is missing from the loaded engine library');
    }
    if (_closed || _sessionId == null) {
      throw StateError('MSE session is closed');
    }
    final key = MediaDrmKey.parse(kidHex, keyHex);
    final rc = _mseWithCString(
      key.kidHex,
      (kidPtr) => _mseWithCString(
        key.keyHex,
        (keyPtr) => addKeyFn(_sessionId!, kidPtr, keyPtr),
      ),
    );
    if (rc != 0) {
      final message = api.takeLastError();
      _refreshState(notify: false);
      _error = message.isNotEmpty
          ? message
          : (_state?.error ?? 'MSE addKey failed');
      _notify();
      throw StateError('MSE addKey failed: $_error');
    }
    _error = null;
    _refreshState(notify: false);
    if (_state?.error != null && _state!.error!.isNotEmpty) {
      _error = _state!.error;
    }
    _syncPlayer();
    _notify();
  }

  void _syncPlayer() {
    final path = tempPath;
    if (path == null) return;
    final old = _player;
    final prevPos = old?.positionMs ?? _pendingSeekMs;
    final prevRate = old?.rate ?? 1.0;
    final prevVolume = old?.volume ?? 1.0;
    final prevMuted = old?.muted ?? false;
    final prevFullscreen = old?.fullscreen ?? false;
    final prevPip = old?.pip ?? false;

    _restarting = true;
    _playerFrameSub?.cancel();
    _playerFrameSub = null;
    old?.removeListener(_onPlayerChanged);
    old?.dispose();
    PlayerController fresh;
    try {
      fresh = PlayerController(
        path,
        width: width,
        height: height,
        autoPlay: false,
      );
    } catch (e) {
      _restarting = false;
      _player = null;
      _error = 'Failed to open MSE temp file: $e';
      return;
    }
    _player = fresh;
    fresh.addListener(_onPlayerChanged);
    _playerFrameSub = fresh.frameStream.listen(_onPlayerFrame);
    if ((prevRate - 1.0).abs() > 0.001) fresh.setRate(prevRate);
    if (prevMuted) fresh.toggleMute();
    if ((prevVolume - 1.0).abs() > 0.001) fresh.setVolume(prevVolume);
    if (prevFullscreen) fresh.setFullscreen(true);
    if (prevPip) fresh.setPip(true);
    if (prevPos > 20.0) fresh.seekTo(prevPos);
    if (_wantPlaying) {
      fresh.play();
    }
    _restarting = false;
  }

  void _onPlayerFrame(Uint8List bytes) {
    if (_disposed) return;
    _lastFrameBytes = bytes;
    if (!_frameController.isClosed) {
      _frameController.add(bytes);
    }
  }

  void _onPlayerChanged() {
    if (_disposed) return;
    final p = _player;
    if (!_restarting && p != null) {
      // Only mirror explicit user play/pause changes. A streaming temp file
      // may temporarily hit EOF (or contain only the init segment), which
      // pauses the FFmpeg process but must not clear our play intent.
      if (p.durationMs > 0) {
        final atEnd = p.positionMs >= p.durationMs - 80.0;
        if (!atEnd) _wantPlaying = p.playing;
      }
    }
    _notify();
  }

  Future<void> removeRange(
    double startSec,
    double endSec, {
    int? sourceBufferId,
  }) async {
    if (_disposed) throw StateError('MSE controller has been disposed');
    final api = _api;
    if (api == null) {
      throw UnsupportedError(
          'MSE backend is not supported by the loaded engine library');
    }
    if (_closed || _sessionId == null) {
      throw StateError('MSE session is closed');
    }
    final rc = api.removeRange(
      _sessionId!,
      sourceBufferId ?? this.sourceBufferId,
      startSec,
      endSec,
    );
    if (rc != 0) {
      final message = api.takeLastError();
      _error = message;
      _refreshState(notify: false);
      _notify();
      throw StateError('MSE removeRange failed: $message');
    }
    _refreshState(notify: false);
    _notify();
  }

  Future<void> abort({int? sourceBufferId}) async {
    if (_disposed) throw StateError('MSE controller has been disposed');
    final api = _api;
    if (api == null) {
      throw UnsupportedError(
          'MSE backend is not supported by the loaded engine library');
    }
    if (_closed || _sessionId == null) {
      throw StateError('MSE session is closed');
    }
    final rc = api.abort(
      _sessionId!,
      sourceBufferId ?? this.sourceBufferId,
    );
    if (rc != 0) {
      final message = api.takeLastError();
      _error = message;
      _refreshState(notify: false);
      _notify();
      throw StateError('MSE abort failed: $message');
    }
    _refreshState(notify: false);
    _notify();
  }

  Future<void> changeType(String mime, {int? sourceBufferId}) async {
    if (_disposed) throw StateError('MSE controller has been disposed');
    final api = _api;
    if (api == null) {
      throw UnsupportedError(
          'MSE backend is not supported by the loaded engine library');
    }
    if (_closed || _sessionId == null) {
      throw StateError('MSE session is closed');
    }
    final rc = _mseWithCString(
      mime,
      (p) => api.changeType(
        _sessionId!,
        sourceBufferId ?? this.sourceBufferId,
        p,
      ),
    );
    if (rc != 0) {
      final message = api.takeLastError();
      _error = message;
      _refreshState(notify: false);
      _notify();
      throw StateError('MSE changeType failed: $message');
    }
    _mime = mime.trim();
    _refreshState(notify: false);
    _notify();
  }

  Future<void> setDuration(double seconds) async {
    if (_disposed) throw StateError('MSE controller has been disposed');
    final api = _api;
    if (api == null) {
      throw UnsupportedError(
          'MSE backend is not supported by the loaded engine library');
    }
    if (_closed || _sessionId == null) {
      throw StateError('MSE session is closed');
    }
    final rc = api.setDuration(_sessionId!, seconds);
    if (rc != 0) {
      final message = api.takeLastError();
      _error = message;
      _refreshState(notify: false);
      _notify();
      throw StateError('MSE setDuration failed: $message');
    }
    _refreshState(notify: false);
    _notify();
  }

  Future<void> endOfStream({String? error}) async {
    if (_disposed) throw StateError('MSE controller has been disposed');
    final api = _api;
    if (api == null) {
      throw UnsupportedError(
          'MSE backend is not supported by the loaded engine library');
    }
    if (_closed || _sessionId == null) {
      throw StateError('MSE session is closed');
    }
    final errText = error?.trim() ?? '';
    final rc = errText.isEmpty
        ? api.endOfStream(_sessionId!, nullptr)
        : _mseWithCString(
            errText,
            (p) => api.endOfStream(_sessionId!, p),
          );
    if (rc != 0) {
      final message = api.takeLastError();
      _error = message;
      _refreshState(notify: false);
      _notify();
      throw StateError('MSE endOfStream failed: $message');
    }
    _refreshState(notify: false);
    _notify();
  }

  String? sourcePathFor(int sourceBufferId) {
    final api = _api;
    final id = _sessionId;
    if (api == null || id == null) return null;
    final path = api.takeString(api.sourceBufferPath(id, sourceBufferId));
    return path.isEmpty ? null : path;
  }

  // ---- playback controls forwarded to the active PlayerController --------

  void play() {
    if (_closed) return;
    _wantPlaying = true;
    _player?.play();
    _notify();
  }

  void pause() {
    _wantPlaying = false;
    _player?.pause();
    _notify();
  }

  void togglePlay() {
    if (_player?.playing ?? false) {
      pause();
    } else {
      play();
    }
  }

  void seekTo(double ms) {
    _pendingSeekMs = ms;
    _player?.seekTo(ms);
    _notify();
  }

  void skipBy(double deltaMs) => seekTo(positionMs + deltaMs);

  void setRate(double value) {
    _player?.setRate(value);
    _notify();
  }

  void cycleRate() {
    _player?.cycleRate();
    _notify();
  }

  void setVolume(double value) {
    _player?.setVolume(value);
    _notify();
  }

  void toggleMute() {
    _player?.toggleMute();
    _notify();
  }

  void setFullscreen(bool value) {
    _player?.setFullscreen(value);
    _notify();
  }

  void setPip(bool value) {
    _player?.setPip(value);
    _notify();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _wantPlaying = false;
    _restarting = true;
    _playerFrameSub?.cancel();
    _playerFrameSub = null;
    _player?.removeListener(_onPlayerChanged);
    _player?.dispose();
    _player = null;
    final api = _api;
    final id = _sessionId;
    if (api != null && id != null) {
      try {
        final rc = api.closeSession(id);
        if (rc == 0) {
          final st = api.readState(id);
          if (st != null) _state = st;
        }
      } catch (_) {}
    }
    _restarting = false;
    _notify();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (!_closed) {
      _closed = true;
      _playerFrameSub?.cancel();
      _playerFrameSub = null;
      _player?.removeListener(_onPlayerChanged);
      _player?.dispose();
      _player = null;
      final api = _api;
      final id = _sessionId;
      if (api != null && id != null) {
        try {
          api.closeSession(id);
        } catch (_) {}
      }
    }
    unawaited(_frameController.close());
    super.dispose();
  }
}

/// Creates an MSE controller for [mime], preferring the native platform MSE
/// plugin (`rust_browser/mse`) and transparently falling back to the
/// FFmpeg-backed [MsePlayerController] when the plugin is missing, unavailable
/// or rejects [mime].
///
/// The returned native controller initializes asynchronously; await
/// [NativeMsePlayerController.ready] (or listen for notifications) before
/// checking state. Pass [preferNative] false to keep the legacy FFmpeg-only
/// path synchronously (e.g. for callers that require a concrete
/// [MsePlayerController] for `MsePlayerUi`).
MseControllerLike createMseController({
  String mime = defaultMseMime,
  int width = 480,
  int height = 270,
  int sourceBufferId = 1,
  bool autoPlay = true,
  bool preferNative = true,
  NativeMseChannel? channel,
}) {
  final effectiveMime = mime.trim().isEmpty ? defaultMseMime : mime.trim();
  final sbId = sourceBufferId > 0 ? sourceBufferId : 1;
  if (!preferNative) {
    return MsePlayerController(
      mime: effectiveMime,
      width: width,
      height: height,
      autoPlay: autoPlay,
      sourceBufferId: sbId,
    );
  }
  return NativeMsePlayerController(
    channel: channel,
    mime: effectiveMime,
    width: width,
    height: height,
    sourceBufferId: sbId,
    autoPlay: autoPlay,
    allowFallback: true,
    fallbackFactory: () => MsePlayerController(
      mime: effectiveMime,
      width: width,
      height: height,
      autoPlay: autoPlay,
      sourceBufferId: sbId,
    ),
  );
}

/// Asynchronous variant of [createMseController] that probes the native plugin
/// first and returns a concrete FFmpeg [MsePlayerController] immediately when
/// native MSE is unavailable, so callers never observe a half-initialized
/// fallback controller.
Future<MseControllerLike> createMseControllerAsync({
  String mime = defaultMseMime,
  int width = 480,
  int height = 270,
  int sourceBufferId = 1,
  bool autoPlay = true,
  bool preferNative = true,
  NativeMseChannel? channel,
}) async {
  final effectiveMime = mime.trim().isEmpty ? defaultMseMime : mime.trim();
  final sbId = sourceBufferId > 0 ? sourceBufferId : 1;
  MsePlayerController ffmpeg() => MsePlayerController(
        mime: effectiveMime,
        width: width,
        height: height,
        autoPlay: autoPlay,
        sourceBufferId: sbId,
      );
  if (!preferNative) return ffmpeg();
  final probeChannel = channel ?? NativeMseChannel(listenEvents: false);
  NativeMseCapabilities caps;
  try {
    caps = await probeChannel.probeCapabilities(refresh: true);
  } finally {
    if (channel == null) await probeChannel.dispose();
  }
  final mimeAllowed = caps.supportedMimeTypes.isEmpty ||
      caps.isTypeSupported(effectiveMime);
  if (!caps.available ||
      caps.missingPlugin ||
      !caps.supportsSourceBuffer ||
      !mimeAllowed) {
    return ffmpeg();
  }
  final ownedChannel = channel ?? NativeMseChannel();
  final controller = NativeMsePlayerController(
    channel: ownedChannel,
    capabilities: caps,
    mime: effectiveMime,
    width: width,
    height: height,
    sourceBufferId: sbId,
    autoPlay: autoPlay,
    allowFallback: true,
    fallbackFactory: ffmpeg,
    disposeChannelOnDispose: channel == null,
  );
  await controller.ready;
  return controller;
}

/// Convenience wrapper that distinguishes init segments from media segments
/// while feeding an [MsePlayerController].
class MseSegmentPlayer {
  final MsePlayerController controller;
  final String mime;

  MseSegmentPlayer({
    this.mime = defaultMseMime,
    int width = 480,
    int height = 270,
    bool autoPlay = true,
    int sourceBufferId = 1,
  }) : controller = MsePlayerController(
          mime: mime,
          width: width,
          height: height,
          autoPlay: autoPlay,
          sourceBufferId: sourceBufferId,
        );

  Future<void> appendInit(Uint8List data) =>
      controller.appendBuffer(data, mime: mime);

  Future<void> appendMedia(Uint8List data) =>
      controller.appendBuffer(data, mime: mime);

  Future<void> appendSegment(Uint8List data) => appendMedia(data);

  Future<void> endOfStream({String? error}) =>
      controller.endOfStream(error: error);

  Future<void> addKey(String kidHex, String keyHex) =>
      controller.addKey(kidHex, keyHex);

  Future<void> removeRange(double startSec, double endSec) =>
      controller.removeRange(startSec, endSec);

  Future<void> close() => controller.close();

  void dispose() => controller.dispose();
}
