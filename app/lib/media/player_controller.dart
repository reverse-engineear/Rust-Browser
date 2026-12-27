// Single player controller shared by every presentation surface (inline card,
// floating PiP, fullscreen). There is exactly one Rust/FFmpeg player instance
// per media element; switching surfaces never reopens the stream.

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../engine/engine.dart';

String resolveDemoVideo() {
  final env = Platform.environment['DEMO_VIDEO'];
  final candidates = <String>[
    if (env != null && env.isNotEmpty) env,
    '${Directory.current.path}/demo.mp4',
    '/root/rust_browser/app/demo.mp4',
    '/root/rust_browser/demo.mp4',
  ];
  for (final candidate in candidates) {
    if (File(candidate).existsSync()) return candidate;
  }
  return candidates.first;
}

// ---------------------------------------------------------------------------
// Recording FFI bridge
//
// The Rust engine exports `media_recording_*` session functions in addition to
// the `player_*` handle API. `EnginePlayer` keeps its native handle private, so
// the Flutter layer drives recordings by session id with the current source and
// playback position. Symbols are looked up lazily and tolerated when absent
// (older engine builds simply report recording as unsupported).
// ---------------------------------------------------------------------------

typedef _RecStartC = Int32 Function(Uint64, Pointer<Uint8>, Double, Pointer<Uint8>);
typedef _RecStartD = int Function(int, Pointer<Uint8>, double, Pointer<Uint8>);
typedef _RecStopC = Pointer<Uint8> Function(Uint64);
typedef _RecStopD = Pointer<Uint8> Function(int);
typedef _RecIsActiveC = Int32 Function(Uint64);
typedef _RecIsActiveD = int Function(int);
typedef _RecLastErrorC = Pointer<Uint8> Function();
typedef _RecLastErrorD = Pointer<Uint8> Function();
typedef _RecFreeStringC = Void Function(Pointer<Uint8>);
typedef _RecFreeStringD = void Function(Pointer<Uint8>);
typedef _RecMallocC = Pointer<Uint8> Function(Int64);
typedef _RecMallocD = Pointer<Uint8> Function(int);
typedef _RecFreeC = Void Function(Pointer<Uint8>);
typedef _RecFreeD = void Function(Pointer<Uint8>);

DynamicLibrary _openLibc() {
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

final DynamicLibrary _recLibc = _openLibc();
final _RecMallocD _recMalloc =
    _recLibc.lookupFunction<_RecMallocC, _RecMallocD>('malloc');
final _RecFreeD _recFree = _recLibc.lookupFunction<_RecFreeC, _RecFreeD>('free');

T _withCString<T>(String value, T Function(Pointer<Uint8>) body) {
  final bytes = utf8.encode(value);
  final buf = _recMalloc(bytes.length + 1);
  final view = buf.asTypedList(bytes.length + 1);
  view.setAll(0, bytes);
  view[bytes.length] = 0;
  try {
    return body(buf);
  } finally {
    _recFree(buf);
  }
}

String _readCString(Pointer<Uint8> ptr) {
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

class _RecordingApi {
  final _RecStartD start;
  final _RecStopD stop;
  final _RecIsActiveD isActive;
  final _RecLastErrorD lastError;
  final _RecFreeStringD freeString;

  const _RecordingApi({
    required this.start,
    required this.stop,
    required this.isActive,
    required this.lastError,
    required this.freeString,
  });

  static _RecordingApi? tryLoad() {
    try {
      final lib = engineLibrary();
      return _RecordingApi(
        start: lib.lookupFunction<_RecStartC, _RecStartD>('media_recording_start'),
        stop: lib.lookupFunction<_RecStopC, _RecStopD>('media_recording_stop'),
        isActive:
            lib.lookupFunction<_RecIsActiveC, _RecIsActiveD>('media_recording_is_active'),
        lastError:
            lib.lookupFunction<_RecLastErrorC, _RecLastErrorD>('media_recording_last_error'),
        freeString: lib
            .lookupFunction<_RecFreeStringC, _RecFreeStringD>('media_recording_free_string'),
      );
    } catch (_) {
      return null;
    }
  }

  String takeLastError() {
    final ptr = lastError();
    if (ptr == nullptr) return 'unknown recording error';
    final message = _readCString(ptr);
    freeString(ptr);
    return message.isEmpty ? 'unknown recording error' : message;
  }

  String takeString(Pointer<Uint8> ptr) {
    if (ptr == nullptr) return '';
    final value = _readCString(ptr);
    freeString(ptr);
    return value;
  }
}

/// Default recording destination: `./downloads/recording-<timestamp>.mp4`.
String defaultRecordingPath({DateTime? now}) {
  final dir = Directory('${Directory.current.path}/downloads');
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
  }
  final stamp = (now ?? DateTime.now()).millisecondsSinceEpoch;
  return '${dir.path}/recording-$stamp.mp4';
}

class PlayerController extends ChangeNotifier {
  static const List<double> rates = [0.5, 1.0, 1.5, 2.0];
  static int _nextRecordingSession = 1;

  final EnginePlayer _player;
  final String sourcePath;
  final int _recordingSessionId = _nextRecordingSession++;
  _RecordingApi? _recordingApi;
  ui.Image? image;
  double positionMs = 0.0;
  double durationMs = 0.0;
  double rate = 1.0;
  double volume = 1.0;
  bool muted = false;
  bool playing = false;
  bool fullscreen = false;
  bool pip = false;
  String? error;

  final StreamController<Uint8List> _frameController =
      StreamController<Uint8List>.broadcast();
  Stream<Uint8List> get frameStream => _frameController.stream;
  Uint8List? lastFrameBytes;
  int frameSerial = 0;

  bool _recording = false;
  String? _recordingPath;
  String? _recordingError;
  DateTime? _recordingStartedAt;

  Timer? _timer;
  int _decodeInFlight = 0;
  bool _disposed = false;

  PlayerController(String path,
      {int width = 480, int height = 270, bool autoPlay = true})
      : sourcePath = path,
        _player = EnginePlayer.open(path, width: width, height: height) {
    _recordingApi = _RecordingApi.tryLoad();
    durationMs = _player.durationMs;
    if (autoPlay) {
      _player.play();
      playing = true;
    }
    _timer = Timer.periodic(const Duration(milliseconds: 50), (_) => _tick());
  }

  bool get isRecording => _recording;
  bool get recordingSupported => _recordingApi != null;
  String? get recordingPath => _recordingPath;
  String? get recordingError => _recordingError;
  double get recordingElapsedMs {
    final started = _recordingStartedAt;
    if (!_recording || started == null) return 0.0;
    return DateTime.now().difference(started).inMilliseconds.toDouble();
  }

  /// Start recording the open source from the current playback position.
  /// An empty/[path] null [path] writes to [defaultRecordingPath].
  Future<void> startRecording([String? path]) async {
    if (_disposed) {
      throw StateError('Player has been disposed');
    }
    if (_recording) {
      final message = 'Recording already active';
      _setRecordingError(message);
      throw StateError(message);
    }
    final api = _recordingApi;
    if (api == null) {
      const message = 'Recording is not supported by the loaded engine library';
      _setRecordingError(message);
      throw UnsupportedError(message);
    }
    String output;
    try {
      final requested = path?.trim() ?? '';
      output = requested.isEmpty ? defaultRecordingPath() : requested;
      if (!output.contains('://')) {
        if (output.endsWith('/') || output.endsWith('\\')) {
          throw ArgumentError('Recording output path is a directory: $output');
        }
        final entityType = FileSystemEntity.typeSync(output);
        if (entityType == FileSystemEntityType.directory) {
          throw ArgumentError('Recording output path is a directory: $output');
        }
        final parent = File(output).parent;
        if (!parent.existsSync()) {
          parent.createSync(recursive: true);
        }
      }
    } catch (e) {
      _setRecordingError('$e');
      rethrow;
    }
    final rc = _withCString(
      sourcePath,
      (src) => _withCString(
        output,
        (dst) => api.start(_recordingSessionId, src, positionMs, dst),
      ),
    );
    if (rc != 0) {
      final message = api.takeLastError();
      _setRecordingError(message);
      throw StateError('Could not start recording: $message');
    }
    _recording = true;
    _recordingPath = output;
    _recordingError = null;
    _recordingStartedAt = DateTime.now();
    error = null;
    notifyListeners();
  }

  /// Stop recording and return the saved file path, or null when not recording.
  Future<String?> stopRecording() async {
    if (!_recording) return null;
    final api = _recordingApi;
    if (api == null) {
      _clearRecording();
      const message = 'Recording is not supported by the loaded engine library';
      _setRecordingError(message);
      throw UnsupportedError(message);
    }
    final ptr = api.stop(_recordingSessionId);
    if (ptr == nullptr) {
      final message = api.takeLastError();
      _clearRecording();
      _setRecordingError(message);
      throw StateError('Could not stop recording: $message');
    }
    final saved = api.takeString(ptr);
    _recording = false;
    _recordingStartedAt = null;
    _recordingError = null;
    _recordingPath = saved;
    error = null;
    notifyListeners();
    return saved;
  }

  void _setRecordingError(String message) {
    _recordingError = message;
    error = message;
    notifyListeners();
  }

  void _clearRecording() {
    _recording = false;
    _recordingStartedAt = null;
  }

  void _tick() {
    if (_disposed) return;
    final frame = _player.pollFrame();
    if (frame == null) return;
    positionMs = frame.ptsMs;
    if (frame.durationMs > 0) durationMs = frame.durationMs;

    final nowPlaying = _player.isPlaying();
    var changed = false;
    if (nowPlaying != playing) {
      playing = nowPlaying;
      changed = true;
    }

    final bytes = frame.bytes;
    if (bytes != null) {
      lastFrameBytes = bytes;
      frameSerial = frame.serial;
      if (!_frameController.isClosed) {
        _frameController.add(bytes);
      }
    }
    if (bytes != null && _decodeInFlight < 2) {
      _decodeInFlight++;
      final w = frame.width;
      final h = frame.height;
      ui.decodeImageFromPixels(bytes, w, h, ui.PixelFormat.rgba8888, (ui.Image decoded) {
        _decodeInFlight--;
        if (_disposed) {
          decoded.dispose();
          return;
        }
        final old = image;
        image = decoded;
        if (old != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
        }
        notifyListeners();
      });
    }
    if (changed || bytes == null || _recording) {
      notifyListeners();
    }
  }

  void play() {
    if (!playing) togglePlay();
  }

  void pause() {
    if (playing) togglePlay();
  }

  void togglePlay() {
    if (playing) {
      _player.pause();
      playing = false;
    } else {
      if (durationMs > 0 && positionMs >= durationMs - 80) {
        _player.seek(0.0);
        positionMs = 0.0;
      }
      _player.play();
      playing = true;
    }
    notifyListeners();
  }

  void seekTo(double ms) {
    final max = durationMs > 0 ? durationMs : ms;
    positionMs = ms.clamp(0.0, max);
    _player.seek(positionMs);
    notifyListeners();
  }

  /// ReVanced-style ±10s skip. Works on the same player instance.
  void skipBy(double deltaMs) {
    seekTo(positionMs + deltaMs);
  }

  void setRate(double value) {
    rate = value;
    _player.setRate(value);
    notifyListeners();
  }

  void cycleRate() {
    final index = rates.indexOf(rate);
    final next = rates[(index + 1) % rates.length];
    setRate(next);
  }

  /// 0.0 = muted, 1.0 = normal, up to 2.0 (boost).
  void setVolume(double value) {
    volume = value.clamp(0.0, 2.0);
    if (volume > 0.0) muted = false;
    _player.setVolume(muted ? 0.0 : volume);
    notifyListeners();
  }

  void toggleMute() {
    muted = !muted;
    _player.setVolume(muted ? 0.0 : volume);
    notifyListeners();
  }

  void setFullscreen(bool value) {
    fullscreen = value;
    if (value) pip = false;
    notifyListeners();
  }

  void setPip(bool value) {
    pip = value;
    if (value) fullscreen = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    if (_recording) {
      final api = _recordingApi;
      if (api != null) {
        try {
          final ptr = api.stop(_recordingSessionId);
          if (ptr != nullptr) api.takeString(ptr);
        } catch (_) {}
      }
      _clearRecording();
    }
    _player.dispose();
    image?.dispose();
    image = null;
    unawaited(_frameController.close());
    super.dispose();
  }
}
