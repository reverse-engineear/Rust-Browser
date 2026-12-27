// PulseAudio native playback output (pure Dart, no external packages).
//
// Speaks the PulseAudio `protocol-native` directly over a Unix domain socket
// (PULSE_SERVER / XDG_RUNTIME_DIR -> pulse/native). The wire codec lives in
// `pulse_protocol.dart`; this file implements the transport, cookie loading,
// handshake (AUTH + SET_CLIENT_NAME), playback stream lifecycle
// (CREATE/WRITE/seek/flush/drain/delete) and the shared capability/playback
// helpers used by the WebAudio bridge.
//
// Scope: PCM playback only (S16LE / FLOAT32LE), copied over the socket (no
// SHM/memfd/srbchannel), default sink only. PipeWire servers that expose the
// PulseAudio compatibility socket work through the same protocol.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'audio_output.dart';
import 'pcm.dart';
import 'pulse_protocol.dart';

/// Size of a PulseAudio native auth cookie in bytes
/// (`PA_NATIVE_COOKIE_LENGTH`).
const int pulseNativeCookieLength = 256;

/// Normal volume (`PA_VOLUME_NORM`) used for created playback streams.
const int pulseVolumeNorm = 0x10000;

/// Default maximum incoming/outgoing frame size (16 MiB).
const int pulseDefaultMaxFrameSize = pulseMaxFrameSize;

// ---------------------------------------------------------------------------
// Errors / state
// ---------------------------------------------------------------------------

/// Error raised by PulseAudio protocol operations or server ERROR replies.
class PulseAudioException implements Exception {
  const PulseAudioException(
    this.message, {
    this.code,
    this.command,
    this.cause,
  });

  final String message;

  /// PulseAudio error code (`pa_error_code_t`) when this came from the server.
  final int? code;

  /// Human-readable command name associated with the failure, if known.
  final String? command;

  final Object? cause;

  Map<String, Object?> toJson() => <String, Object?>{
        'message': message,
        if (code != null) 'code': code,
        if (code != null) 'errorName': pulseErrorName(code!),
        if (command != null) 'command': command,
        if (cause != null) 'cause': cause.toString(),
      };

  @override
  String toString() {
    final codePart = code == null ? '' : ' [code $code: ${pulseErrorName(code!)}]';
    final cmdPart = command == null ? '' : ' during $command';
    return 'PulseAudioException$cmdPart$codePart: $message';
  }
}

/// Thrown when an in-flight write/drain is cancelled via [PulseAudioOutput.cancel].
class PulseAudioCancelled implements Exception {
  const PulseAudioCancelled([this.message = 'PulseAudio playback cancelled']);

  final String message;

  @override
  String toString() => 'PulseAudioCancelled: $message';
}

enum PulseOutputState {
  disconnected,
  connecting,
  ready,
  streaming,
  draining,
  failed,
}

/// Result of CREATE_PLAYBACK_STREAM and `GET_PLAYBACK_STREAM`-style metadata.
class PulsePlaybackStreamInfo {
  const PulsePlaybackStreamInfo({
    required this.channel,
    required this.streamIndex,
    required this.sinkInputIndex,
    required this.missingBytes,
    required this.maxLength,
    required this.tLength,
    required this.prebuf,
    required this.minReq,
    required this.sampleSpec,
    this.channelMap,
    this.deviceName,
    this.suspended = false,
    this.sinkLatencyUs,
  });

  /// Client/pstream channel used for PCM memblock frames and stream commands.
  final int channel;

  /// Server-side stream index.
  final int streamIndex;

  /// Server-side sink-input index.
  final int sinkInputIndex;

  final int missingBytes;
  final int maxLength;
  final int tLength;
  final int prebuf;
  final int minReq;
  final PulseSampleSpec sampleSpec;
  final PulseChannelMap? channelMap;
  final String? deviceName;
  final bool suspended;
  final int? sinkLatencyUs;

  Map<String, Object?> toJson() => <String, Object?>{
        'channel': channel,
        'streamIndex': streamIndex,
        'sinkInputIndex': sinkInputIndex,
        'missingBytes': missingBytes,
        'maxLength': maxLength,
        'tLength': tLength,
        'prebuf': prebuf,
        'minReq': minReq,
        'sampleSpec': sampleSpec.toJson(),
        if (channelMap != null) 'channelMap': channelMap!.positions,
        if (deviceName != null) 'deviceName': deviceName,
        'suspended': suspended,
        if (sinkLatencyUs != null) 'sinkLatencyUs': sinkLatencyUs,
      };

  @override
  String toString() => 'PulsePlaybackStreamInfo(channel: $channel, '
      'streamIndex: $streamIndex, sinkInputIndex: $sinkInputIndex, '
      'sampleSpec: $sampleSpec, device: $deviceName)';
}

// ---------------------------------------------------------------------------
// Transport
// ---------------------------------------------------------------------------

/// Injectable byte transport for the PulseAudio native protocol.
///
/// [input] must emit arbitrary chunks (the frame decoder is incremental);
/// [add]/[flush] send encoded frames to the server.
abstract class PulseSocketTransport {
  Future<void> connect();

  Stream<Uint8List> get input;

  void add(List<int> bytes);

  Future<void> flush();

  Future<void> close();
}

/// Alias kept short for callers/tests.
typedef PulseTransport = PulseSocketTransport;

/// Factory producing a fresh transport for each connection/reconnect attempt.
typedef PulseTransportFactory = PulseSocketTransport Function();

/// Real `dart:io` Unix domain socket transport.
class UnixSocketPulseTransport implements PulseSocketTransport {
  UnixSocketPulseTransport(
    this.socketPath, {
    this.connectTimeout = const Duration(seconds: 3),
  });

  final String socketPath;
  final Duration connectTimeout;
  Socket? _socket;

  @override
  Future<void> connect() async {
    if (_socket != null) return;
    try {
      final address = InternetAddress(socketPath, type: InternetAddressType.unix);
      _socket = await Socket.connect(address, 0, timeout: connectTimeout);
    } on SocketException catch (e) {
      throw AudioBackendUnavailable(
        backend: 'pulse',
        reason: 'could not connect to PulseAudio socket "$socketPath": '
            '${e.message}',
        details: <String, Object?>{
          'socketPath': socketPath,
          if (e.osError != null) 'osError': e.osError!.message,
        },
      );
    } on TimeoutException {
      throw AudioBackendUnavailable(
        backend: 'pulse',
        reason: 'timed out connecting to PulseAudio socket "$socketPath" '
            'after ${connectTimeout.inMilliseconds} ms',
        details: <String, Object?>{'socketPath': socketPath},
      );
    } catch (e) {
      throw AudioBackendUnavailable(
        backend: 'pulse',
        reason: 'could not connect to PulseAudio socket "$socketPath": $e',
        details: <String, Object?>{'socketPath': socketPath},
      );
    }
  }

  @override
  Stream<Uint8List> get input {
    final socket = _socket;
    if (socket == null) {
      throw StateError('UnixSocketPulseTransport is not connected');
    }
    return socket;
  }

  @override
  void add(List<int> bytes) {
    final socket = _socket;
    if (socket == null) {
      throw StateError('UnixSocketPulseTransport is not connected');
    }
    socket.add(bytes);
  }

  @override
  Future<void> flush() async {
    final socket = _socket;
    if (socket == null) return;
    await socket.flush();
  }

  @override
  Future<void> close() async {
    final socket = _socket;
    _socket = null;
    if (socket == null) return;
    try {
      socket.destroy();
    } catch (_) {
      // Best-effort close.
    }
  }
}

// ---------------------------------------------------------------------------
// Environment helpers (server socket + auth cookie)
// ---------------------------------------------------------------------------

String? _unixPathFromServerSpec(String spec) {
  var s = spec.trim();
  if (s.isEmpty) return null;
  if (s.startsWith('{') && s.endsWith('}')) {
    s = s.substring(1, s.length - 1).trim();
  }
  if (s.startsWith('unix:')) {
    var path = s.substring('unix:'.length);
    if (path.startsWith('//')) path = path.substring(2);
    return path.isEmpty ? null : path;
  }
  if (s.startsWith('/')) return s;
  return null;
}

int? _readCurrentUid() {
  try {
    final status = File('/proc/self/status').readAsStringSync();
    for (final line in status.split('\n')) {
      if (line.startsWith('Uid:')) {
        final parts = line.substring(4).trim().split(RegExp(r'\s+'));
        if (parts.isNotEmpty) return int.tryParse(parts[0]);
      }
    }
  } catch (_) {}
  return null;
}

/// Resolves the PulseAudio Unix socket path from the environment.
///
/// Precedence: explicit `PULSE_SERVER` (only `unix:` or absolute Unix paths
/// are supported; a space-separated list uses the first Unix entry), then
/// `$XDG_RUNTIME_DIR/pulse/native`, then `/run/user/<uid>/pulse/native`.
/// Returns null when no Unix socket path can be determined (e.g. TCP server
/// specification only).
String? resolvePulseServerPath({
  Map<String, String>? environment,
  int? uid,
}) {
  final env = environment ?? Platform.environment;
  final rawServer = env['PULSE_SERVER']?.trim();
  if (rawServer != null && rawServer.isNotEmpty) {
    for (final token in rawServer.split(RegExp(r'\s+'))) {
      final path = _unixPathFromServerSpec(token);
      if (path != null) return path;
    }
    return null;
  }
  final runtime = env['XDG_RUNTIME_DIR']?.trim();
  if (runtime != null && runtime.isNotEmpty) {
    return '$runtime/pulse/native';
  }
  final resolvedUid = uid ?? int.tryParse(env['UID'] ?? '') ?? _readCurrentUid();
  if (resolvedUid != null) {
    return '/run/user/$resolvedUid/pulse/native';
  }
  return null;
}

/// Resolves the primary PulseAudio cookie file path.
///
/// Precedence: `PULSE_COOKIE`, then `$XDG_CONFIG_HOME/pulse/cookie`, then
/// `$HOME/.config/pulse/cookie`.
String? resolvePulseCookiePath({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  final explicit = env['PULSE_COOKIE']?.trim();
  if (explicit != null && explicit.isNotEmpty) return explicit;
  final configHome = env['XDG_CONFIG_HOME']?.trim();
  if (configHome != null && configHome.isNotEmpty) {
    return '$configHome/pulse/cookie';
  }
  final home = env['HOME']?.trim();
  if (home != null && home.isNotEmpty) {
    return '$home/.config/pulse/cookie';
  }
  return null;
}

List<String> _pulseCookieCandidates(Map<String, String> env) {
  final explicit = env['PULSE_COOKIE']?.trim();
  if (explicit != null && explicit.isNotEmpty) return <String>[explicit];
  final candidates = <String>[];
  final primary = resolvePulseCookiePath(environment: env);
  if (primary != null) candidates.add(primary);
  final home = env['HOME']?.trim();
  if (home != null && home.isNotEmpty) {
    final fallback = '$home/.pulse-cookie';
    if (!candidates.contains(fallback)) candidates.add(fallback);
  }
  return candidates;
}

/// Loads the 256-byte PulseAudio auth cookie, padding/truncating to
/// [pulseNativeCookieLength] bytes and returning all-zero bytes when no cookie
/// file exists or is readable (the server may still authorize via peer UID
/// credentials, otherwise it replies with `PA_ERR_ACCESS`).
Uint8List loadPulseCookie({
  Map<String, String>? environment,
  String? cookiePath,
}) {
  final env = environment ?? Platform.environment;
  final candidates = cookiePath != null
      ? <String>[cookiePath]
      : _pulseCookieCandidates(env);
  for (final candidate in candidates) {
    try {
      final bytes = File(candidate).readAsBytesSync();
      if (bytes.isEmpty) continue;
      final out = Uint8List(pulseNativeCookieLength);
      final count = math.min(bytes.length, pulseNativeCookieLength);
      out.setRange(0, count, bytes, 0);
      return out;
    } catch (_) {
      // Try the next candidate; missing cookies are not fatal here.
    }
  }
  return Uint8List(pulseNativeCookieLength);
}

// ---------------------------------------------------------------------------
// PulseAudio output
// ---------------------------------------------------------------------------

/// Native PulseAudio playback output over an injectable socket transport.
///
/// A single instance owns one connection and at most one playback stream.
/// Everything is async: [writeBytes]/[writeInt16]/[writeFloat32]/[writeBuffer]
/// chunk PCM to the server and yield to the event loop between chunks.
class PulseAudioOutput {
  PulseAudioOutput({
    PulseSocketTransport? transport,
    PulseTransportFactory? transportFactory,
    String? serverPath,
    List<int>? cookie,
    this.clientName = 'rust_browser',
    String? streamName,
    this.commandTimeout = const Duration(seconds: 5),
    this.probeTimeout = const Duration(seconds: 2),
    Duration? drainTimeout,
    int? chunkFrames,
    Map<String, String>? environment,
    int? uid,
    this.maxFrameSize = pulseMaxFrameSize,
  })  : _transportFactory =
            transportFactory ?? (transport != null ? (() => transport) : null),
        _serverPath = serverPath,
        _cookieOverride = cookie == null ? null : List<int>.unmodifiable(cookie),
        _streamName = streamName ?? clientName,
        _drainTimeout = drainTimeout ?? const Duration(seconds: 60),
        _defaultChunkFrames = chunkFrames,
        _environment = environment,
        _uid = uid {
    if (_cookieOverride != null &&
        _cookieOverride.length > pulseNativeCookieLength) {
      throw ArgumentError.value(cookie!.length, 'cookie',
          'PulseAudio cookie must be at most $pulseNativeCookieLength bytes');
    }
    if (chunkFrames != null && chunkFrames <= 0) {
      throw ArgumentError.value(chunkFrames, 'chunkFrames', 'must be > 0');
    }
  }

  final PulseTransportFactory? _transportFactory;
  final String? _serverPath;
  final List<int>? _cookieOverride;
  final String _streamName;
  final Map<String, String>? _environment;
  final int? _uid;

  final String clientName;
  final Duration commandTimeout;
  final Duration probeTimeout;
  final Duration _drainTimeout;
  final int? _defaultChunkFrames;
  final int maxFrameSize;

  PulseSocketTransport? _transport;
  StreamSubscription<Uint8List>? _subscription;
  PulseFrameDecoder _decoder = PulseFrameDecoder();
  final Map<int, Completer<PulseTagStructReader>> _pending =
      <int, Completer<PulseTagStructReader>>{};

  PulseOutputState _state = PulseOutputState.disconnected;
  int _nextTagValue = 1;
  int _clientIndex = 0;
  int _serverVersion = 0;
  int _effectiveVersion = 0;
  String? _resolvedPath;
  int? _channel;
  PulsePlaybackStreamInfo? _streamInfo;
  PulseSampleFormat? _streamFormat;
  int? _sampleRate;
  int? _channels;
  int? _chunkFrames;
  // Last successfully created stream configuration kept across transport
  // failures so reconnect() can reopen the same stream.
  PulseSampleFormat? _lastStreamFormat;
  int? _lastSampleRate;
  int? _lastChannels;
  int? _lastChunkFrames;
  int? _drainTag;
  bool _cancelRequested = false;
  bool _closing = false;
  bool _hasPendingSeek = false;
  int _pendingSeekOffset = 0;
  PulseSeekMode _pendingSeekMode = PulseSeekMode.relative;
  Object? _lastError;
  Future<void>? _connectFuture;
  Future<void> _sendQueue = Future<void>.value();

  PulseOutputState get state => _state;
  bool get isConnected =>
      _transport != null &&
      (_state == PulseOutputState.ready ||
          _state == PulseOutputState.streaming ||
          _state == PulseOutputState.draining);
  bool get isOpen =>
      _channel != null &&
      (_state == PulseOutputState.streaming ||
          _state == PulseOutputState.draining);
  int? get channel => _channel;
  PulsePlaybackStreamInfo? get streamInfo => _streamInfo;
  PulseSampleFormat? get sampleFormat => _streamFormat;
  int? get sampleRate => _sampleRate;
  int? get channels => _channels;
  int? get chunkFrames => _chunkFrames;
  int? get serverVersion => _serverVersion == 0 ? null : _serverVersion;
  int? get clientIndex => _clientIndex == 0 ? null : _clientIndex;
  Object? get lastError => _lastError;
  String? get connectedPath => _resolvedPath;
  bool get hasPendingSeek => _hasPendingSeek;

  int _nextTag() {
    final t = _nextTagValue;
    _nextTagValue = _nextTagValue >= 0xffffffff ? 1 : _nextTagValue + 1;
    return t;
  }

  PulseSocketTransport _createTransport() {
    final factory = _transportFactory;
    if (factory != null) {
      return factory();
    }
    final path = _serverPath ??
        resolvePulseServerPath(environment: _environment, uid: _uid);
    if (path == null) {
      throw const AudioBackendUnavailable(
        backend: 'pulse',
        reason: 'no PulseAudio Unix socket path found: PULSE_SERVER is unset '
            'or not a unix: path and XDG_RUNTIME_DIR is not set',
      );
    }
    _resolvedPath = path;
    return UnixSocketPulseTransport(path, connectTimeout: commandTimeout);
  }

  Uint8List _resolveCookie() {
    final override = _cookieOverride;
    if (override != null) return Uint8List.fromList(override);
    return loadPulseCookie(environment: _environment);
  }

  Future<T> _serializedSend<T>(Future<T> Function() action) {
    final previous = _sendQueue;
    final done = Completer<void>();
    _sendQueue = done.future;
    return previous.then((_) => action()).whenComplete(() {
      if (!done.isCompleted) done.complete();
    });
  }

  Future<void> _sendRaw(Uint8List frame) {
    return _serializedSend<void>(() async {
      final transport = _transport;
      if (transport == null) {
        throw const AudioBackendUnavailable(
          backend: 'pulse',
          reason: 'PulseAudio transport is not connected',
        );
      }
      try {
        transport.add(frame);
        await transport.flush();
      } catch (e) {
        final wrapped = PulseAudioException(
          'failed to send ${frame.length} byte(s) to PulseAudio server: $e',
          cause: e,
        );
        _lastError = wrapped;
        throw wrapped;
      }
    });
  }

  Future<void> connect() {
    if (isConnected) return Future<void>.value();
    final inFlight = _connectFuture;
    if (inFlight != null) return inFlight;
    final future = _doConnect();
    _connectFuture = future;
    return future.whenComplete(() {
      if (identical(_connectFuture, future)) _connectFuture = null;
    });
  }

  Future<void> _doConnect() async {
    _state = PulseOutputState.connecting;
    _lastError = null;
    _cancelRequested = false;
    _closing = false;
    _decoder.reset();
    PulseSocketTransport? transport;
    try {
      transport = _createTransport();
      _transport = transport;
      await transport.connect().timeout(commandTimeout);
      _subscription = transport.input.listen(
        _onData,
        onError: _onTransportError,
        onDone: _onTransportDone,
        cancelOnError: false,
      );
      await _handshake();
      _state = PulseOutputState.ready;
    } catch (e) {
      _lastError = e;
      _state = PulseOutputState.failed;
      await _teardown(markDisconnected: false);
      if (e is AudioBackendUnavailable) rethrow;
      if (e is PulseAudioException) rethrow;
      if (e is TimeoutException) {
        throw PulseAudioException(
          'PulseAudio connection timed out after ${commandTimeout.inMilliseconds} ms',
          cause: e,
        );
      }
      throw PulseAudioException('PulseAudio connection failed: $e', cause: e);
    }
  }

  Future<void> _handshake() async {
    final cookie = _resolveCookie();
    final authBody = PulseTagStruct()
      ..putU32(pulseProtocolVersion)
      ..putArbitrary(cookie);
    final authReply = await _command(PulseCommand.auth, authBody);
    final rawVersion = authReply.readU32();
    final version = rawVersion & pulseProtocolVersionMask;
    if (version < 8) {
      throw PulseAudioException(
        'server protocol version $version is too old (minimum 8)',
        code: 17,
        command: PulseCommand.name(PulseCommand.auth),
      );
    }
    _serverVersion = version;
    _effectiveVersion = math.min(pulseProtocolVersion, version);

    final nameBody = PulseTagStruct();
    if (_effectiveVersion >= 13) {
      nameBody.putProplist(<String, Object>{
        'application.name': clientName,
        'application.process.binary': 'rust_browser',
        'media.name': _streamName,
      });
    } else {
      nameBody.putString(clientName);
    }
    final nameReply =
        await _command(PulseCommand.setClientName, nameBody);
    if (_effectiveVersion >= 13) {
      _clientIndex = nameReply.readU32();
    }
  }

  Future<PulseTagStructReader> _command(
    int command,
    PulseTagStruct body, {
    Duration? timeout,
    int? overrideTag,
  }) async {
    if (_transport == null) {
      throw PulseAudioException(
        'cannot send ${PulseCommand.name(command)}: not connected',
        command: PulseCommand.name(command),
      );
    }
    final tag = overrideTag ?? _nextTag();
    final frame = PulseWire.encodeControlCommand(
      command,
      tag,
      body: body.toBytes(),
    );
    final completer = Completer<PulseTagStructReader>();
    _pending[tag] = completer;
    try {
      await _sendRaw(frame);
    } catch (e) {
      _pending.remove(tag);
      rethrow;
    }
    try {
      return await completer.future.timeout(timeout ?? commandTimeout);
    } on TimeoutException {
      _pending.remove(tag);
      throw PulseAudioException(
        'timed out waiting for ${PulseCommand.name(command)} reply after '
        '${(timeout ?? commandTimeout).inMilliseconds} ms',
        command: PulseCommand.name(command),
      );
    } finally {
      _pending.remove(tag);
    }
  }

  void _onData(Uint8List chunk) {
    if (_closing) return;
    try {
      final frames = _decoder.add(chunk);
      for (final frame in frames) {
        _handleFrame(frame);
      }
    } on PulseProtocolException catch (e) {
      _fatal(PulseAudioException(
        'protocol error: ${e.message}',
        code: 7,
        cause: e,
      ));
    } on PulseAudioException catch (e) {
      _fatal(e);
    } catch (e) {
      _fatal(PulseAudioException('failed to process server frame: $e', cause: e));
    }
  }

  void _handleFrame(PulseFrame frame) {
    if (!frame.isControl) {
      // The server sends memblock frames only for record/SHM-related flows;
      // this client only creates playback streams, so ignore unsolicited data.
      if (frame.payload.length > maxFrameSize) {
        throw PulseProtocolException(
            'incoming memblock payload too large: ${frame.payload.length}');
      }
      return;
    }
    final message = frame.controlMessage();
    if (message == null) return;
    if (message.command == PulseCommand.reply ||
        message.command == PulseCommand.error) {
      final completer = _pending.remove(message.tag);
      if (completer == null || completer.isCompleted) return;
      if (message.command == PulseCommand.error) {
        int code = 0;
        try {
          code = message.bodyReader().readU32();
        } on PulseProtocolException {
          code = 0;
        }
        completer.completeError(PulseAudioException(
          'server returned error for tag ${message.tag}: ${pulseErrorName(code)}',
          code: code,
        ));
      } else {
        completer.complete(message.bodyReader());
      }
      return;
    }
    if (message.command == PulseCommand.playbackStreamKilled) {
      try {
        final killedChannel = message.bodyReader().readU32();
        if (killedChannel == _channel) {
          final error = PulseAudioException(
            'playback stream $killedChannel was killed by the server',
            code: 12,
            command: PulseCommand.name(message.command),
          );
          _lastError = error;
          _state = PulseOutputState.failed;
          _failPending(error);
        }
      } on PulseProtocolException catch (e) {
        throw PulseProtocolException(
            'malformed PLAYBACK_STREAM_KILLED: ${e.message}');
      }
      return;
    }
    // Other server notifications/requests (UNDERFLOW, REQUEST, ...) are
    // intentionally ignored; playback pushes PCM from the client.
  }

  void _failPending(Object error) {
    final pending = List<MapEntry<int, Completer<PulseTagStructReader>>>.from(
        _pending.entries);
    _pending.clear();
    _drainTag = null;
    for (final entry in pending) {
      final completer = entry.value;
      if (!completer.isCompleted) completer.completeError(error);
    }
  }

  void _fatal(PulseAudioException error) {
    _lastError = error;
    if (_state != PulseOutputState.disconnected) {
      _state = PulseOutputState.failed;
    }
    _failPending(error);
    unawaited(_teardown(markDisconnected: false));
  }

  void _onTransportError(Object error) {
    if (_closing) return;
    final wrapped = PulseAudioException(
      'PulseAudio transport error: $error',
      code: 25,
      cause: error,
    );
    _lastError = wrapped;
    _state = PulseOutputState.failed;
    _failPending(wrapped);
    unawaited(_teardown(markDisconnected: false));
  }

  void _onTransportDone() {
    if (_closing) return;
    final state = _state;
    if (state == PulseOutputState.disconnected) return;
    final wrapped = PulseAudioException(
      'PulseAudio connection terminated by server',
      code: 11,
    );
    _lastError = wrapped;
    if (state != PulseOutputState.failed) _state = PulseOutputState.failed;
    _failPending(wrapped);
    unawaited(_teardown(markDisconnected: false));
  }

  Future<void> _teardown({bool markDisconnected = true}) async {
    if (_closing) return;
    _closing = true;
    try {
      final subscription = _subscription;
      _subscription = null;
      if (subscription != null) {
        try {
          await subscription.cancel();
        } catch (_) {}
      }
      final transport = _transport;
      _transport = null;
      if (transport != null) {
        try {
          await transport.close();
        } catch (_) {}
      }
      _failPending(PulseAudioException(
        'PulseAudio connection is closed',
        code: 11,
      ));
      _channel = null;
      _streamInfo = null;
      _streamFormat = null;
      _sampleRate = null;
      _channels = null;
      _chunkFrames = null;
      _drainTag = null;
      _hasPendingSeek = false;
      _decoder = PulseFrameDecoder(maxFrameSize: maxFrameSize);
      if (markDisconnected) _state = PulseOutputState.disconnected;
    } finally {
      _closing = false;
    }
  }

  /// Creates a playback stream. Calls [connect] automatically if needed.
  Future<PulsePlaybackStreamInfo> createPlaybackStream({
    int sampleRate = 44100,
    int channels = 2,
    PulseSampleFormat format = PulseSampleFormat.s16Le,
    String? streamName,
    String? sinkName,
    int? maxLength,
    int? tLength,
    int? prebuf,
    int? minReq,
    int? chunkFrames,
  }) async {
    if (!isConnected) {
      await connect();
    }
    if (_channel != null) {
      throw StateError('PulseAudio playback stream is already open');
    }
    if (sampleRate <= 0) {
      throw ArgumentError.value(sampleRate, 'sampleRate', 'must be > 0');
    }
    if (channels < 1 || channels > 8) {
      throw ArgumentError.value(
          channels, 'channels', 'PulseAudio output supports 1..8 channels');
    }
    if (chunkFrames != null && chunkFrames <= 0) {
      throw ArgumentError.value(chunkFrames, 'chunkFrames', 'must be > 0');
    }
    final spec = PulseSampleSpec(
      format: format.protocolValue,
      channels: channels,
      rate: sampleRate,
    );
    final map = PulseChannelMap.defaultForChannels(channels);
    final mediaName = streamName ?? _streamName;
    final v = _effectiveVersion;
    final body = PulseTagStruct();
    if (v < 13) body.putString(mediaName);
    body
      ..putSampleSpec(spec)
      ..putChannelMap(map)
      ..putU32(pulseInvalidIndex)
      ..putString(sinkName)
      ..putU32(maxLength ?? 0xffffffff)
      ..putBoolean(false)
      ..putU32(tLength ?? 0xffffffff)
      ..putU32(prebuf ?? 0xffffffff)
      ..putU32(minReq ?? 0xffffffff)
      ..putU32(0)
      ..putCVolume(List<int>.filled(channels, pulseVolumeNorm));
    if (v >= 12) {
      for (var i = 0; i < 7; i++) {
        body.putBoolean(false);
      }
    }
    if (v >= 13) {
      body
        ..putBoolean(false) // muted
        ..putBoolean(false) // adjust_latency
        ..putProplist(<String, Object>{
          'media.name': mediaName,
          'application.name': clientName,
        });
    }
    if (v >= 14) {
      body
        ..putBoolean(true) // volume_set
        ..putBoolean(false); // early_requests
    }
    if (v >= 15) {
      body
        ..putBoolean(false) // muted_set
        ..putBoolean(false) // dont_inhibit_auto_suspend
        ..putBoolean(false); // fail_on_suspend
    }
    if (v >= 17) body.putBoolean(false); // relative_volume
    if (v >= 18) body.putBoolean(false); // passthrough
    if (v >= 21) body.putU8(0); // n_formats

    final reply =
        await _command(PulseCommand.createPlaybackStream, body);
    final channel = reply.readU32();
    if (channel == pulseInvalidIndex) {
      throw const PulseAudioException(
        'server returned invalid playback stream channel',
        code: 7,
      );
    }
    final streamIndex = reply.readU32();
    final missing = reply.readU32();
    var rMaxLength = 0;
    var rTLength = 0;
    var rPrebuf = 0;
    var rMinReq = 0;
    PulseSampleSpec? serverSpec;
    PulseChannelMap? serverMap;
    String? deviceName;
    var suspended = false;
    int? sinkLatencyUs;
    if (v >= 9) {
      try {
        rMaxLength = reply.readU32();
        rTLength = reply.readU32();
        rPrebuf = reply.readU32();
        rMinReq = reply.readU32();
      } on PulseProtocolException {
        // Tolerate shorter replies from minimal test doubles.
      }
    }
    if (v >= 12) {
      try {
        serverSpec = reply.readSampleSpec();
        serverMap = reply.readChannelMap();
        reply.readU32(); // sink index
        deviceName = reply.readString();
        suspended = reply.readBoolean();
      } on PulseProtocolException {
        serverSpec = null;
        serverMap = null;
        deviceName = null;
        suspended = false;
      }
    }
    if (v >= 13) {
      try {
        sinkLatencyUs = reply.readUsec();
      } on PulseProtocolException {
        sinkLatencyUs = null;
      }
    }
    if (v >= 21) {
      try {
        // Negotiated format info: tag 'f', u8 encoding, proplist. We don't
        // request alternative encodings, so tolerate absence/extra fields.
        if (!reply.isAtEnd && reply.nextTag == PulseTagType.formatInfo) {
          reply.readFormatInfo();
        }
      } on PulseProtocolException {
        // Ignore malformed optional tail; stream is already created.
      }
    }

    _channel = channel;
    _streamFormat = format;
    _sampleRate = sampleRate;
    _channels = channels;
    _chunkFrames = chunkFrames ??
        _defaultChunkFrames ??
        math.max(1, sampleRate ~/ 50);
    _lastStreamFormat = format;
    _lastSampleRate = sampleRate;
    _lastChannels = channels;
    _lastChunkFrames = _chunkFrames;
    _hasPendingSeek = false;
    _cancelRequested = false;
    _streamInfo = PulsePlaybackStreamInfo(
      channel: channel,
      streamIndex: streamIndex,
      sinkInputIndex: 0,
      missingBytes: missing,
      maxLength: rMaxLength,
      tLength: rTLength,
      prebuf: rPrebuf,
      minReq: rMinReq,
      sampleSpec: serverSpec ?? spec,
      channelMap: serverMap ?? map,
      deviceName: deviceName,
      suspended: suspended,
      sinkLatencyUs: sinkLatencyUs,
    );
    _state = PulseOutputState.streaming;
    return _streamInfo!;
  }

  /// Connects if needed and creates a playback stream.
  Future<PulsePlaybackStreamInfo> open({
    int sampleRate = 44100,
    int channels = 2,
    PulseSampleFormat format = PulseSampleFormat.s16Le,
    String? streamName,
    String? sinkName,
    int? maxLength,
    int? tLength,
    int? prebuf,
    int? minReq,
    int? chunkFrames,
  }) async {
    if (!isConnected) await connect();
    return createPlaybackStream(
      sampleRate: sampleRate,
      channels: channels,
      format: format,
      streamName: streamName,
      sinkName: sinkName,
      maxLength: maxLength,
      tLength: tLength,
      prebuf: prebuf,
      minReq: minReq,
      chunkFrames: chunkFrames,
    );
  }

  int get _frameSize {
    final format = _streamFormat;
    final ch = _channels;
    if (format == null || ch == null) {
      throw StateError('PulseAudio playback stream is not open');
    }
    return format.bytesPerSample * ch;
  }

  void _requireStream(String operation) {
    if (!isOpen || _channel == null) {
      throw StateError(
          'PulseAudio stream is not open for $operation (state: ${_state.name})');
    }
  }

  /// Buffers an absolute or relative seek to be attached to the next
  /// [writeBytes]/[writeInt16]/[writeFloat32]/[writeBuffer] call.
  ///
  /// PulseAudio protocol-native carries seek mode/offset in the memblock
  /// frame header rather than a separate SEEK command.
  Future<void> seek(
    int offset, {
    PulseSeekMode mode = PulseSeekMode.absolute,
  }) async {
    _requireStream('seek');
    if (offset % _frameSize != 0) {
      throw ArgumentError(
          'seek offset $offset is not aligned to frame size $_frameSize');
    }
    _pendingSeekOffset = offset;
    _pendingSeekMode = mode;
    _hasPendingSeek = true;
  }

  Future<int> writeBytes(
    Uint8List bytes, {
    int offset = 0,
    PulseSeekMode seekMode = PulseSeekMode.relative,
  }) async {
    _requireStream('write');
    final format = _streamFormat;
    final ch = _channels;
    final rate = _sampleRate;
    if (format == null || ch == null || rate == null) {
      throw StateError('PulseAudio playback stream is not open');
    }
    final frameSize = format.bytesPerSample * ch;
    if (bytes.length % frameSize != 0) {
      throw ArgumentError(
          'PCM buffer has ${bytes.length} bytes, not a multiple of frame size '
          '$frameSize (channels: $ch, ${format.name})');
    }
    if (offset % frameSize != 0) {
      throw ArgumentError(
          'write offset $offset is not aligned to frame size $frameSize');
    }
    final totalFrames = bytes.length ~/ frameSize;
    if (totalFrames == 0) return 0;

    final framesPerChunk = _chunkFrames ?? math.max(1, rate ~/ 50);
    final chunkBytes = framesPerChunk * frameSize;
    var firstPendingOffset = _pendingSeekOffset;
    var firstPendingMode = _pendingSeekMode;
    var usePendingSeek = _hasPendingSeek;
    _hasPendingSeek = false;

    final channel = _channel!;
    var byteOffset = 0;
    while (byteOffset < bytes.length) {
      if (_cancelRequested) {
        throw const PulseAudioCancelled();
      }
      if (_channel != channel || !isOpen) {
        throw StateError(
            'PulseAudio stream was closed or failed during write '
            '(state: ${_state.name})');
      }
      final length = math.min(chunkBytes, bytes.length - byteOffset);
      final slice = Uint8List.sublistView(bytes, byteOffset, byteOffset + length);
      final int frameOffset;
      final PulseSeekMode mode;
      if (byteOffset == 0) {
        if (usePendingSeek) {
          frameOffset = firstPendingOffset;
          mode = firstPendingMode;
          usePendingSeek = false;
        } else {
          frameOffset = offset;
          mode = seekMode;
        }
        // Make pending-seek variables effectively final for analyzer.
        firstPendingOffset = 0;
        firstPendingMode = PulseSeekMode.relative;
      } else {
        frameOffset = 0;
        mode = PulseSeekMode.relative;
      }
      final frame = PulseWire.encodeMemblockFrame(
        channel,
        slice,
        offset: frameOffset,
        seekMode: mode.protocolValue,
      );
      await _sendRaw(frame);
      byteOffset += length;
      if (byteOffset < bytes.length) {
        // Yield so UI work / cancellation can run between chunks.
        await Future<void>.delayed(Duration.zero);
      }
    }
    return totalFrames;
  }

  Future<int> writeInt16(
    Int16List samples, {
    int offset = 0,
    PulseSeekMode seekMode = PulseSeekMode.relative,
  }) {
    final bytes = Uint8List(samples.length * 2);
    final bd = ByteData.view(bytes.buffer, bytes.offsetInBytes, bytes.lengthInBytes);
    var pos = 0;
    for (final sample in samples) {
      bd.setInt16(pos, sample, Endian.little);
      pos += 2;
    }
    return writeBytes(bytes, offset: offset, seekMode: seekMode);
  }

  Future<int> writeFloat32(
    Float32List samples, {
    int offset = 0,
    PulseSeekMode seekMode = PulseSeekMode.relative,
  }) {
    final bytes = Uint8List(samples.length * 4);
    final bd = ByteData.view(bytes.buffer, bytes.offsetInBytes, bytes.lengthInBytes);
    var pos = 0;
    for (final sample in samples) {
      bd.setFloat32(pos, sample, Endian.little);
      pos += 4;
    }
    return writeBytes(bytes, offset: offset, seekMode: seekMode);
  }

  /// Alias for [writeBytes].
  Future<int> write(
    List<int> bytes, {
    int offset = 0,
    PulseSeekMode seekMode = PulseSeekMode.relative,
  }) {
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    return writeBytes(data, offset: offset, seekMode: seekMode);
  }

  /// Resamples/remixes a planar [PcmBuffer] to the stream format and writes it.
  Future<int> writeBuffer(PcmBuffer buffer) async {
    _requireStream('writeBuffer');
    var prepared = buffer;
    final rate = _sampleRate!;
    final ch = _channels!;
    if (prepared.sampleRate != rate) {
      prepared = prepared.resample(rate);
    }
    if (prepared.channelCount != ch) {
      prepared = prepared.remix(ch);
    }
    if (_streamFormat == PulseSampleFormat.s16Le) {
      return writeInt16(prepared.toInterleavedInt16());
    }
    return writeFloat32(prepared.toInterleavedFloat32());
  }

  /// Requests a server-side flush of buffered PCM (`FLUSH_PLAYBACK_STREAM`).
  Future<void> flush() async {
    _requireStream('flush');
    final body = PulseTagStruct()..putU32(_channel!);
    await _command(PulseCommand.flushPlaybackStream, body);
    _hasPendingSeek = false;
  }

  /// Waits until buffered PCM has been played (`DRAIN_PLAYBACK_STREAM`).
  Future<void> drain() async {
    _requireStream('drain');
    final channel = _channel!;
    final tag = _nextTag();
    final body = PulseTagStruct()..putU32(channel);
    final frame =
        PulseWire.encodeControlCommand(PulseCommand.drainPlaybackStream, tag,
            body: body.toBytes());
    final completer = Completer<PulseTagStructReader>();
    _pending[tag] = completer;
    _drainTag = tag;
    _state = PulseOutputState.draining;
    try {
      await _sendRaw(frame);
      await completer.future.timeout(_drainTimeout);
      if (_cancelRequested) throw const PulseAudioCancelled();
    } on TimeoutException {
      throw PulseAudioException(
        'timed out draining playback stream after '
        '${_drainTimeout.inMilliseconds} ms',
        command: PulseCommand.name(PulseCommand.drainPlaybackStream),
      );
    } on PulseAudioException {
      if (_cancelRequested) throw const PulseAudioCancelled();
      rethrow;
    } finally {
      _pending.remove(tag);
      if (_drainTag == tag) _drainTag = null;
      if (_state == PulseOutputState.draining) {
        _state = _channel == channel
            ? PulseOutputState.streaming
            : PulseOutputState.ready;
      }
    }
  }

  /// Deletes the current playback stream (`DELETE_PLAYBACK_STREAM`).
  Future<void> deletePlaybackStream() async {
    final channel = _channel;
    if (channel == null) return;
    final body = PulseTagStruct()..putU32(channel);
    try {
      await _command(PulseCommand.deletePlaybackStream, body);
    } finally {
      if (_channel == channel) {
        _channel = null;
        _streamInfo = null;
        _streamFormat = null;
        _sampleRate = null;
        _channels = null;
        _chunkFrames = null;
        _lastStreamFormat = null;
        _lastSampleRate = null;
        _lastChannels = null;
        _lastChunkFrames = null;
        _hasPendingSeek = false;
        if (_state == PulseOutputState.streaming ||
            _state == PulseOutputState.draining) {
          _state = _transport != null
              ? PulseOutputState.ready
              : PulseOutputState.disconnected;
        }
      }
    }
  }

  /// Cancels active playback: aborts a pending write/drain and asks the server
  /// to flush buffered PCM. Safe to call when idle.
  Future<void> cancel() async {
    _cancelRequested = true;
    final drainTag = _drainTag;
    if (drainTag != null) {
      final completer = _pending.remove(drainTag);
      if (completer != null && !completer.isCompleted) {
        completer.completeError(const PulseAudioCancelled());
      }
      _drainTag = null;
    }
    final channel = _channel;
    if (channel != null && isConnected) {
      try {
        await _command(
          PulseCommand.flushPlaybackStream,
          PulseTagStruct()..putU32(channel),
          timeout: const Duration(seconds: 1),
        );
      } catch (_) {
        // Best effort during cancellation.
      }
    }
  }

  /// Closes the stream (if open) and disconnects. Idempotent.
  Future<void> close() async {
    if (_transport == null &&
        _state == PulseOutputState.disconnected) {
      return;
    }
    final wasConnected = _transport != null && !_closing;
    if (wasConnected && _channel != null && isConnected) {
      try {
        await deletePlaybackStream();
      } catch (_) {
        // Best effort cleanup; connection may already be broken.
      }
    }
    // Never send PA_COMMAND_EXIT: on PulseAudio that asks the server core to
    // shut down. Dropping the socket (EOF) is the client disconnect path.
    await _teardown(markDisconnected: true);
    _lastStreamFormat = null;
    _lastSampleRate = null;
    _lastChannels = null;
    _lastChunkFrames = null;
  }

  Future<void> dispose() => close();

  /// Reconnects after a transport/protocol failure and reopens the playback
  /// stream with the previously used parameters when [reopenStream] is true.
  Future<void> reconnect({
    int maxAttempts = 1,
    Duration retryDelay = const Duration(milliseconds: 50),
    bool reopenStream = true,
  }) async {
    if (maxAttempts < 1) {
      throw ArgumentError.value(maxAttempts, 'maxAttempts', 'must be >= 1');
    }
    final previousFormat = _lastStreamFormat ?? _streamFormat;
    final previousRate = _lastSampleRate ?? _sampleRate;
    final previousChannels = _lastChannels ?? _channels;
    final previousChunkFrames = _lastChunkFrames ?? _chunkFrames;
    final shouldReopen = reopenStream &&
        previousFormat != null &&
        previousRate != null &&
        previousChannels != null;
    if (_transport != null) {
      if (isConnected && _channel != null) {
        try {
          await deletePlaybackStream();
        } catch (_) {}
      }
      await _teardown(markDisconnected: true);
    }
    _state = PulseOutputState.disconnected;
    _lastError = null;
    Object? lastFailure;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        await connect();
        if (shouldReopen) {
          await createPlaybackStream(
            sampleRate: previousRate,
            channels: previousChannels,
            format: previousFormat,
            chunkFrames: previousChunkFrames,
          );
        }
        return;
      } catch (e) {
        lastFailure = e;
        if (attempt < maxAttempts) {
          await Future<void>.delayed(retryDelay);
        }
      }
    }
    _lastError = lastFailure;
    if (lastFailure != null) throw lastFailure;
  }

  /// Probes the server by connecting and completing the native handshake.
  ///
  /// Never throws; reports honest capability: `directPlayback` is true only
  /// when the PulseAudio native protocol handshake succeeded. Stream creation
  /// and audible speaker output are not independently verified by the probe.
  Future<AudioDeviceCapability> probe() async {
    final probeOutput = PulseAudioOutput(
      transportFactory: _transportFactory,
      serverPath: _serverPath,
      cookie: _cookieOverride,
      clientName: clientName,
      streamName: _streamName,
      commandTimeout: probeTimeout,
      probeTimeout: probeTimeout,
      environment: _environment,
      uid: _uid,
      maxFrameSize: maxFrameSize,
    );
    final started = DateTime.now();
    try {
      await probeOutput.connect().timeout(probeTimeout);
      final version = probeOutput.serverVersion;
      final path = probeOutput.connectedPath;
      return AudioDeviceCapability(
        backend: 'pulse',
        available: true,
        devices: const <String>['default'],
        reason: 'PulseAudio native protocol handshake succeeded'
            '${path == null ? '' : ' on $path'}'
            ' (protocol v${version ?? "?"}); '
            'playback stream creation and audible output are not independently '
            'verified by the probe',
        directPlayback: true,
        details: <String, Object?>{
          if (path != null) 'socketPath': path,
          if (version != null) 'serverVersion': version,
          if (probeOutput.clientIndex != null)
            'clientIndex': probeOutput.clientIndex,
          'elapsedMs': DateTime.now().difference(started).inMilliseconds,
        },
      );
    } catch (e) {
      final path = probeOutput.connectedPath ??
          _serverPath ??
          resolvePulseServerPath(environment: _environment, uid: _uid);
      return AudioDeviceCapability(
        backend: 'pulse',
        available: false,
        devices: const <String>[],
        reason: e is AudioBackendUnavailable
            ? e.reason
            : 'PulseAudio native handshake failed: $e',
        directPlayback: false,
        details: <String, Object?>{
          if (path != null) 'socketPath': path,
          'error': e.toString(),
          'elapsedMs': DateTime.now().difference(started).inMilliseconds,
        },
      );
    } finally {
      try {
        await probeOutput.close();
      } catch (_) {}
    }
  }

  /// Convenience one-shot playback: connects, creates a stream, writes the
  /// buffer, drains, deletes the stream and disconnects. Never throws; maps
  /// failures to [PlaybackResult] statuses (`completed`, `cancelled`, `failed`,
  /// `unavailable` for missing/unreachable socket).
  Future<PlaybackResult> playBuffer(
    PcmBuffer buffer, {
    PulseSampleFormat format = PulseSampleFormat.s16Le,
    int? sampleRate,
    int? channels,
    String? streamName,
    String? sinkName,
    int? chunkFrames,
  }) async {
    final rate = sampleRate ?? buffer.sampleRate;
    final ch = channels ?? buffer.channelCount;
    try {
      await open(
        sampleRate: rate,
        channels: ch,
        format: format,
        streamName: streamName,
        sinkName: sinkName,
        chunkFrames: chunkFrames,
      );
      await writeBuffer(buffer);
      await drain();
      return PlaybackResult(
        status: PlaybackStatus.completed,
        exitCode: 0,
        message: 'PulseAudio wrote ${buffer.frameCount} frames to the default '
            'sink and drained; the server accepted the stream but audible '
            'speaker output is not independently verified',
      );
    } on AudioBackendUnavailable catch (e) {
      return PlaybackResult(
        status: PlaybackStatus.unavailable,
        message: e.toString(),
      );
    } on PulseAudioCancelled catch (e) {
      return PlaybackResult(
        status: PlaybackStatus.cancelled,
        message: e.message,
      );
    } on PulseAudioException catch (e) {
      return PlaybackResult(status: PlaybackStatus.failed, message: e.toString());
    } catch (e) {
      return PlaybackResult(
        status: PlaybackStatus.failed,
        message: 'PulseAudio playback failed: $e',
      );
    } finally {
      try {
        await close();
      } catch (_) {}
    }
  }
}
