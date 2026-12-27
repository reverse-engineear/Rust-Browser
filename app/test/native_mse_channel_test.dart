import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/media/mse_player.dart';
import 'package:rust_browser/media/native_mse_channel.dart';

const String _kid = 'aabbccddeeff00112233445566778899';
const String _key = '00112233445566778899aabbccddeeff';
const String _defaultMime = defaultMseMime;

class _MseMock {
  _MseMock({required this.channel});
  final MethodChannel channel;
  final List<MethodCall> calls = <MethodCall>[];
  final Map<String, FutureOr<Object?> Function(MethodCall call)> handlers =
      <String, FutureOr<Object?> Function(MethodCall call)>{};

  void on(String method, FutureOr<Object?> Function(MethodCall call) handler) {
    handlers[method] = handler;
  }

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      final handler = handlers[call.method];
      if (handler == null) {
        throw MissingPluginException('No mock handler for ${call.method}');
      }
      return await handler(call);
    });
  }

  void uninstall() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  }

  List<String> get methods => calls.map((c) => c.method).toList();
}

Map<String, Object?> _args(MethodCall call) {
  if (call.arguments is! Map) return <String, Object?>{};
  return Map<String, Object?>.from(call.arguments as Map);
}

Map<String, Object?> _probeMap({
  String platform = 'android',
  String backend = 'android_mediaplayer',
  bool available = true,
  List<String>? mimeTypes,
  bool supportsEncrypted = true,
  bool fallbackAvailable = true,
  String notes = 'mock native MSE probe',
}) {
  return <String, Object?>{
    'protocolVersion': kNativeMseProtocolVersion,
    'platform': platform,
    'backend': backend,
    'available': available,
    'supportsSourceBuffer': available,
    'supportsPlayback': available,
    'supportsSeek': available,
    'supportsPositionEvents': available,
    'supportsEncrypted': supportsEncrypted,
    'encryptedFallback': true,
    'externalKeyFallback': true,
    'fallbackAvailable': fallbackAvailable,
    'supportsMediaDrm': supportsEncrypted,
    'supportsVideoSurface': false,
    'media3Available': false,
    'exoPlayerAvailable': false,
    'maxAppendBytes': kNativeMseDefaultMaxAppendBytes,
    'maxSessionBytes': kNativeMseDefaultMaxSessionBytes,
    'maxSourceBuffers': kNativeMseDefaultMaxSourceBuffers,
    'supportedMimeTypes': mimeTypes ??
        <String>[
          _defaultMime,
          'video/mp4; codecs="avc1.42E01E"',
          'video/webm; codecs="vp9, opus"',
        ],
    'codecs': <String, Object?>{
      'video.h264': true,
      'audio.aac': true,
    },
    'notes': notes,
  };
}

Map<String, Object?> _stateMap({
  String sessionId = 'mse-1',
  String readyState = 'open',
  double durationMs = 0.0,
  String? error,
  int bytesWritten = 0,
  int chunks = 0,
  bool encrypted = false,
  int keyCount = 0,
  bool closed = false,
}) {
  return <String, Object?>{
    'protocolVersion': kNativeMseProtocolVersion,
    'ok': true,
    'sessionId': sessionId,
    'mime': _defaultMime,
    'readyState': readyState,
    'duration': durationMs / 1000.0,
    'durationMs': durationMs,
    'error': error,
    'encrypted': encrypted,
    'keyCount': keyCount,
    'decrypted': encrypted && keyCount > 0,
    'decoding': false,
    'width': 320,
    'height': 180,
    'bytesWritten': bytesWritten,
    'chunks': chunks,
    'buffered': <Object?>[
      <Object?>[0.0, durationMs > 0 ? durationMs / 1000.0 : 1.0],
    ],
    'sourceBuffers': <Object?>[
      <String, Object?>{
        'id': 1,
        'mime': _defaultMime,
        'path': '',
        'bytes': bytesWritten,
        'chunks': chunks,
        'removed': false,
        'updating': false,
      },
    ],
    'ended': readyState == 'ended',
    'closed': closed || readyState == 'closed',
    'state': 'idle',
    'playbackState': 'idle',
    'playing': false,
    'positionMs': 0.0,
    'tempPath': '',
  };
}

class _FakeFallbackController extends ChangeNotifier
    implements MseControllerLike {
  @override
  bool supported = true;
  @override
  bool sessionReady = true;
  @override
  String? error;
  @override
  String mime = _defaultMime;
  @override
  bool isClosed = false;
  @override
  bool supportsEncrypted = true;
  @override
  bool encrypted = false;
  @override
  int keyCount = 0;
  @override
  int? sessionId = 42;
  @override
  double durationMs = 0.0;
  @override
  String? tempPath = '/tmp/fake-mse.mp4';
  @override
  MseState? state;

  final List<String> calls = <String>[];
  bool disposed = false;

  @override
  Future<void> appendBuffer(Uint8List data,
      {String? mime, int? sourceBufferId}) async {
    calls.add('appendBuffer:${data.length}:$mime:${sourceBufferId ?? 1}');
    state = MseState(
      id: 1,
      readyState: 'open',
      duration: 1.0,
      durationMs: durationMs > 0 ? durationMs : 1000.0,
      error: null,
      tempPath: tempPath ?? '',
      decoding: false,
      width: 320,
      height: 180,
      bytesWritten: data.length,
      chunks: 1,
      buffered: const <List<double>>[
        <double>[0.0, 1.0]
      ],
      sourceBuffers: const <MseSourceBufferState>[],
      ended: false,
      closed: false,
    );
  }

  @override
  Future<void> addKey(String kidHex, String keyHex) async {
    calls.add('addKey:$kidHex:$keyHex');
    encrypted = true;
    keyCount++;
  }

  @override
  Future<void> addSourceBuffer(int sourceBufferId, String mime) async {
    calls.add('addSourceBuffer:$sourceBufferId:$mime');
  }

  @override
  Future<void> removeRange(double startSec, double endSec,
      {int? sourceBufferId}) async {
    calls.add('removeRange:$startSec:$endSec:${sourceBufferId ?? 1}');
  }

  @override
  Future<void> abort({int? sourceBufferId}) async {
    calls.add('abort:${sourceBufferId ?? 1}');
  }

  @override
  Future<void> changeType(String mime, {int? sourceBufferId}) async {
    calls.add('changeType:$mime:${sourceBufferId ?? 1}');
    this.mime = mime;
  }

  @override
  Future<void> setDuration(double seconds) async {
    calls.add('setDuration:$seconds');
    durationMs = seconds * 1000.0;
  }

  @override
  Future<void> endOfStream({String? error}) async {
    calls.add('endOfStream:${error ?? ''}');
  }

  @override
  Future<void> close() async {
    calls.add('close');
    isClosed = true;
    sessionReady = false;
  }

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(kNativeMseChannelName);
  late _MseMock mock;

  setUp(() {
    mock = _MseMock(channel: channel);
  });

  tearDown(() async {
    mock.uninstall();
  });

  group('NativeMseCapabilities normalization', () {
    test('normalizes camel/snake aliases and MIME support matching', () {
      final caps = NativeMseCapabilities.fromMap(<String, Object?>{
        'platform_name': 'Android',
        'implementation': 'android_mediaplayer',
        'nativeAvailable': true,
        'supports_source_buffer': true,
        'supports_playback': true,
        'supports_seek': true,
        'supports_position_events': true,
        'supports_encrypted_mse': true,
        'external_key_fallback': true,
        'ffmpeg_fallback': true,
        'supports_media_drm': true,
        'supports_video_surface': false,
        'media3_available': true,
        'max_append_bytes': 1234,
        'max_session_bytes': 5678,
        'max_source_buffers': 3,
        'supported_mime_types': <Object?>[
          'video/mp4; codecs="avc1.42E01E"',
          'video/mp4',
        ],
        'codec_support': <String, Object?>{
          'h264': true,
          'vp9': 0,
        },
        'note': 'probe note',
      });
      expect(caps.available, isTrue);
      expect(caps.platform, 'android');
      expect(caps.backend, 'android_mediaplayer');
      expect(caps.protocolVersion, kNativeMseProtocolVersion);
      expect(caps.supportsSourceBuffer, isTrue);
      expect(caps.supportsPlayback, isTrue);
      expect(caps.supportsSeek, isTrue);
      expect(caps.supportsPositionEvents, isTrue);
      expect(caps.supportsEncrypted, isTrue);
      expect(caps.encryptedFallback, isTrue);
      expect(caps.fallbackAvailable, isTrue);
      expect(caps.supportsMediaDrm, isTrue);
      expect(caps.media3Available, isTrue);
      expect(caps.maxAppendBytes, 1234);
      expect(caps.maxSessionBytes, 5678);
      expect(caps.maxSourceBuffers, 3);
      expect(caps.supportedMimeTypes, hasLength(2));
      expect(caps.codecs['h264'], isTrue);
      expect(caps.codecs['vp9'], isFalse);
      expect(caps.notes, 'probe note');
      expect(caps.isTypeSupported('VIDEO/MP4; CODECS="AVC1.42E01E"'), isTrue);
      expect(
        caps.isTypeSupported('video/webm; codecs="vp9, opus"'),
        isFalse,
      );
      expect(
        canonicalNativeMseMime(' Video/MP4 ; codecs="AVC1.42E01E" '),
        'video/mp4;codecs=avc1.42e01e',
      );
      final json = caps.toJson();
      expect(json['available'], isTrue);
      expect(json['maxSourceBuffers'], 3);
      expect(json['protocolVersion'], kNativeMseProtocolVersion);
    });

    test('unavailable defaults and map normalization are honest', () {
      final caps = NativeMseCapabilities.unavailable(platform: 'linux');
      expect(caps.available, isFalse);
      expect(caps.supportsSourceBuffer, isFalse);
      expect(caps.supportsPlayback, isFalse);
      expect(caps.fallbackAvailable, isTrue);
      expect(caps.missingPlugin, isFalse);
      expect(caps.platform, 'linux');
      expect(caps.isTypeSupported(_defaultMime), isFalse);

      final unavailable = NativeMseCapabilities.fromMap(<String, Object?>{
        'platform': 'windows',
        'backend': 'windows_media_foundation',
        'available': false,
        'reason': 'Media Foundation unavailable',
        'supported_mime_types': <Object?>['video/mp4'],
      });
      expect(unavailable.available, isFalse);
      expect(unavailable.supportsSourceBuffer, isFalse);
      expect(unavailable.reason, 'Media Foundation unavailable');
      expect(unavailable.notes, 'Media Foundation unavailable');
      expect(unavailable.isTypeSupported('video/mp4'), isFalse);
    });

    test('byte/hex helpers normalize payload aliases', () {
      expect(nativeMseBytesToHex(<int>[0, 15, 255]), '000fff');
      expect(
        nativeMseBytesToBase64(<int>[1, 2, 3]),
        base64Encode(<int>[1, 2, 3]),
      );
      expect(nativeMseNormalizeHex('0xDeAd BeEf'), 'deadbeef');
      expect(nativeMseNormalizeHex(<int>[1, 255]), '01ff');
      expect(nativeMseNormalizeHex('base64:AQID'), '010203');
      expect(nativeMseDecodeBytes('0102ff'), <int>[1, 2, 255]);
      expect(nativeMseDecodeBytes('base64:AQID'), <int>[1, 2, 3]);
      expect(nativeMseDecodeBytes(Uint8List.fromList(<int>[9, 8])), <int>[9, 8]);
      expect(nativeMseDecodeBytes(<int>[7, 6]), <int>[7, 6]);
    });
  });

  group('NativeMseChannel probe and protocol', () {
    test('probeCapabilities normalizes native results and refresh flag',
        () async {
      mock.on('probeCapabilities', (call) {
        expect(_args(call)['protocolVersion'], kNativeMseProtocolVersion);
        return _probeMap(notes: 'x');
      });
      mock.install();
      final mse = NativeMseChannel(channel: channel);
      addTearDown(mse.dispose);

      final caps = await mse.probeCapabilities(refresh: true);
      expect(caps.available, isTrue);
      expect(caps.platform, 'android');
      expect(caps.backend, 'android_mediaplayer');
      expect(caps.isTypeSupported(_defaultMime), isTrue);
      expect(_args(mock.calls.last)['forceRefresh'], isTrue);

      final again = await mse.probe();
      expect(again.available, isTrue);
      expect(mock.methods, <String>['probeCapabilities', 'probeCapabilities']);
    });

    test('MissingPluginException degrades probe and throws typed session errors',
        () async {
      mock.uninstall();
      final mse = NativeMseChannel(channel: channel);
      addTearDown(mse.dispose);

      final caps = await mse.probeCapabilities();
      expect(caps.available, isFalse);
      expect(caps.missingPlugin, isTrue);
      expect(caps.fallbackAvailable, isTrue);
      expect(caps.notes.toLowerCase(), contains('not registered'));

      await expectLater(
        mse.createSession(mime: _defaultMime),
        throwsA(isA<NativeMseException>()
            .having((e) => e.operation, 'operation', 'createSession')
            .having((e) => e.code, 'code', 'MISSING_PLUGIN')
            .having((e) => e.missingPlugin, 'missingPlugin', isTrue)
            .having((e) => e.fallbackAvailable, 'fallback', isTrue)),
      );
      await expectLater(
        mse.appendBuffer(
          sessionId: 's',
          sourceBufferId: 1,
          bytes: Uint8List(0),
        ),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'MISSING_PLUGIN')),
      );
    });

    test('PlatformException probe becomes unavailable and maps fallback signal',
        () async {
      mock.on('probeCapabilities', (_) {
        throw PlatformException(code: 'PROBE_FAILED', message: 'probe crashed');
      });
      mock.on('createSession', (_) {
        throw PlatformException(
          code: 'UNAVAILABLE',
          message: 'native unavailable',
          details: <String, Object?>{
            'fallback': 'ffmpeg_external_keys',
            'ffmpegExternalKeys': true,
          },
        );
      });
      mock.on('appendBuffer', (_) {
        return <String, Object?>{
          'ok': false,
          'code': 'PAYLOAD_TOO_LARGE',
          'message': 'too large',
        };
      });
      mock.install();
      final mse = NativeMseChannel(channel: channel);
      addTearDown(mse.dispose);

      final caps = await mse.probeCapabilities();
      expect(caps.available, isFalse);
      expect(caps.backend, 'error');
      expect(caps.notes, contains('PROBE_FAILED'));

      await expectLater(
        mse.createSession(mime: _defaultMime),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'UNAVAILABLE')
            .having((e) => e.fallbackAvailable, 'fallback', isTrue)),
      );
      await expectLater(
        mse.appendBuffer(
          sessionId: 's',
          sourceBufferId: 1,
          bytes: Uint8List.fromList(<int>[1]),
        ),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'PAYLOAD_TOO_LARGE')
            .having((e) => e.message, 'message', contains('too large'))),
      );
    });

    test('session lifecycle methods normalize requests and responses',
        () async {
      final bytes = Uint8List.fromList(<int>[0, 15, 16, 255]);
      mock.on('createSession', (call) {
        final args = _args(call);
        expect(args['protocolVersion'], kNativeMseProtocolVersion);
        expect(args['mime'], _defaultMime);
        expect(args['autoPlay'], true);
        expect(args['sessionId'], 'mse-1');
        return <String, Object?>{
          'ok': true,
          'sessionId': 'mse-1',
          'mime': _defaultMime,
          'state': 'open',
        };
      });
      mock.on('createSourceBuffer', (call) {
        final args = _args(call);
        expect(args['sessionId'], 'mse-1');
        expect(args['mime'], _defaultMime);
        expect(args['encrypted'], true);
        expect(args['sourceBufferId'], 1);
        return <String, Object?>{
          'ok': true,
          'sourceBufferId': 1,
          'mime': _defaultMime,
          'encrypted': true,
        };
      });
      mock.on('appendBuffer', (call) {
        final args = _args(call);
        expect(args['sessionId'], 'mse-1');
        expect(args['sourceBufferId'], 1);
        expect(args['sbId'], 1);
        expect(args['base64'], base64Encode(bytes));
        expect(args['byteLength'], bytes.length);
        expect(args['mime'], _defaultMime);
        expect((args['bytes'] as List).cast<int>(), bytes);
        return <String, Object?>{
          'ok': true,
          'readyState': 'open',
          'bytesWritten': bytes.length,
          'chunks': 1,
          'durationMs': 1000.0,
          'state': _stateMap(
            bytesWritten: bytes.length,
            chunks: 1,
            durationMs: 1000.0,
          ),
        };
      });
      mock.on('addKey', (call) {
        final args = _args(call);
        expect(args['sessionId'], 'mse-1');
        expect(args['keyIdHex'], _kid);
        expect(args['keyHex'], _key);
        expect(args['ivHex'], '0102030405060708');
        return <String, Object?>{
          'ok': true,
          'injected': true,
          'keyCount': 1,
          'encrypted': true,
          'decrypted': true,
        };
      });
      mock.on('removeRange', (call) {
        final args = _args(call);
        expect(args['sessionId'], 'mse-1');
        expect(args['sourceBufferId'], 1);
        expect(args['startSec'], 0.25);
        expect(args['endSec'], 0.75);
        return _stateMap(durationMs: 1000.0, bytesWritten: bytes.length);
      });
      mock.on('setDuration', (call) {
        final args = _args(call);
        expect(args['sessionId'], 'mse-1');
        expect(args['duration'], 2.5);
        return _stateMap(durationMs: 2500.0);
      });
      mock.on('endOfStream', (call) {
        final args = _args(call);
        expect(args['sessionId'], 'mse-1');
        expect(args['error'], isNull);
        return _stateMap(readyState: 'ended', durationMs: 1000.0);
      });
      mock.on('play', (call) {
        expect(_args(call)['sessionId'], 'mse-1');
        return <String, Object?>{
          'ok': true,
          'playing': true,
          'playbackState': 'playing',
          'state': 'playing',
          'positionMs': 0.0,
          'durationMs': 1000.0,
        };
      });
      mock.on('pause', (call) {
        expect(_args(call)['sessionId'], 'mse-1');
        return <String, Object?>{
          'ok': true,
          'playing': false,
          'playbackState': 'paused',
          'state': 'paused',
        };
      });
      mock.on('seek', (call) {
        final args = _args(call);
        expect(args['sessionId'], 'mse-1');
        expect(args['positionMs'], 500.0);
        expect(args['positionSeconds'], 0.5);
        return <String, Object?>{
          'ok': true,
          'positionMs': 500.0,
          'durationMs': 1000.0,
          'playing': true,
        };
      });
      mock.on('getPosition', (call) {
        expect(_args(call)['sessionId'], 'mse-1');
        return <String, Object?>{
          'sessionId': 'mse-1',
          'positionMs': 750.0,
          'durationMs': 1500.0,
          'state': 'playing',
        };
      });
      mock.on('getState', (call) {
        expect(_args(call)['sessionId'], 'mse-1');
        return _stateMap(
          sessionId: 'mse-1',
          durationMs: 1500.0,
          bytesWritten: 4,
          chunks: 1,
          encrypted: true,
          keyCount: 1,
        );
      });
      mock.on('closeSession', (call) {
        expect(_args(call)['sessionId'], 'mse-1');
        return <String, Object?>{'ok': true, 'closed': true};
      });
      mock.on('release', (_) => <String, Object?>{'ok': true, 'released': 1});
      mock.install();

      final mse = NativeMseChannel(channel: channel);
      addTearDown(mse.dispose);

      final session = await mse.createSession(
        mime: _defaultMime,
        autoPlay: true,
        sessionId: 'mse-1',
      );
      expect(session.sessionId, 'mse-1');
      expect(session.mime, _defaultMime);
      expect(session.state, 'open');

      final sb = await mse.createSourceBuffer(
        sessionId: session.sessionId,
        mime: _defaultMime,
        encrypted: true,
        sourceBufferId: 1,
      );
      expect(sb.id, 1);
      expect(sb.encrypted, isTrue);

      final append = await mse.appendBuffer(
        sessionId: session.sessionId,
        sourceBufferId: sb.id,
        bytes: bytes,
        mime: _defaultMime,
      );
      expect(append['ok'], isTrue);
      expect(append['bytesWritten'], bytes.length);

      final key = await mse.addKey(
        sessionId: session.sessionId,
        keyIdHex: '0x$_kid',
        keyHex: _key,
        ivHex: '0102030405060708',
      );
      expect(key['injected'], isTrue);
      expect(key['keyCount'], 1);

      final removed = await mse.removeRange(
        sessionId: session.sessionId,
        sourceBufferId: 1,
        startSec: 0.25,
        endSec: 0.75,
      );
      expect(removed['ok'], isTrue);

      final duration = await mse.setDuration(session.sessionId, 2.5);
      expect(duration['ok'], isTrue);

      final ended = await mse.endOfStream(sessionId: session.sessionId);
      expect(ended['readyState'], 'ended');

      final play = await mse.play(sessionId: session.sessionId);
      expect(play['playing'], isTrue);
      final pause = await mse.pause(sessionId: session.sessionId);
      expect(pause['playing'], isFalse);
      final seek = await mse.seek(
        sessionId: session.sessionId,
        positionMs: 500.0,
      );
      expect(seek['positionMs'], 500.0);

      final pos = await mse.getPosition(sessionId: session.sessionId);
      expect(pos.positionMs, 750.0);
      expect(pos.durationMs, 1500.0);
      expect(pos.state, 'playing');

      final state = await mse.getState(
        sessionId: session.sessionId,
        numericId: 7,
        previous: null,
      );
      expect(state.id, 7);
      expect(state.bytesWritten, 4);
      expect(state.chunks, 1);
      expect(state.encrypted, isTrue);
      expect(state.keyCount, 1);
      expect(state.width, 320);
      expect(state.height, 180);
      expect(state.buffered.single, <double>[0.0, 1.5]);

      final closed = await mse.closeSession(session.sessionId);
      expect(closed['closed'], isTrue);
      final released = await mse.release();
      expect(released['ok'], isTrue);

      expect(
        mock.methods,
        containsAllInOrder(<String>[
          'createSession',
          'createSourceBuffer',
          'appendBuffer',
          'addKey',
          'removeRange',
          'setDuration',
          'endOfStream',
          'play',
          'pause',
          'seek',
          'getPosition',
          'getState',
          'closeSession',
          'release',
        ]),
      );
    });

    test('argument validation rejects malformed requests before invoking',
        () async {
      mock.install();
      final mse = NativeMseChannel(channel: channel);
      addTearDown(mse.dispose);

      await expectLater(
        mse.createSourceBuffer(sessionId: 's', mime: ' '),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_ARGS')),
      );
      await expectLater(
        mse.appendBuffer(
          sessionId: 's',
          sourceBufferId: 0,
          bytes: Uint8List.fromList(<int>[1]),
        ),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_ARGS')),
      );
      await expectLater(
        mse.appendBuffer(
          sessionId: 's',
          sourceBufferId: 1,
          bytes: Uint8List(9),
          maxAppendBytes: 8,
        ),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'PAYLOAD_TOO_LARGE')),
      );
      await expectLater(
        mse.addKey(sessionId: 's', keyIdHex: 'zz', keyHex: _key),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_ARGS')),
      );
      await expectLater(
        mse.removeRange(
          sessionId: 's',
          startSec: 1.0,
          endSec: 1.0,
        ),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_ARGS')),
      );
      await expectLater(
        mse.setDuration('s', double.infinity),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_ARGS')),
      );
      await expectLater(
        mse.seek(sessionId: 's', positionMs: -1.0),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'INVALID_ARGS')),
      );
      expect(mock.calls, isEmpty);

      await mse.dispose();
      await expectLater(
        mse.createSession(mime: _defaultMime),
        throwsA(isA<NativeMseException>()
            .having((e) => e.code, 'code', 'DISPOSED')),
      );
    });

    test('events normalize mseEvents/mseEvent payloads and ignore other calls',
        () async {
      mock.install();
      final mse = NativeMseChannel(channel: channel);
      addTearDown(mse.dispose);
      const codec = StandardMethodCodec();

      Future<void> platformEvent(String method, Object? args) async {
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
          kNativeMseChannelName,
          codec.encodeMethodCall(MethodCall(method, args)),
          (_) {},
        );
      }

      await platformEvent('unrelatedCall', <String, Object?>{'type': 'error'});
      final first = mse.events.first;
      await platformEvent('mseEvents', <String, Object?>{
        'protocolVersion': kNativeMseProtocolVersion,
        'type': 'update_end',
        'sessionId': 'mse-1',
        'sourceBufferId': 1,
        'bytesWritten': 12,
        'readyState': 'open',
      });
      final update = await first.timeout(const Duration(seconds: 2));
      expect(update.type, 'updateend');
      expect(update.sessionId, 'mse-1');
      expect(update.sourceBufferId, 1);
      expect(update.readyState, 'open');

      final second = mse.events.first;
      await platformEvent('mseEvents', <String, Object?>{
        'type': 'error',
        'event': <String, Object?>{
          'sessionId': 'mse-1',
          'message': 'decode failed',
          'code': 'DECODE_ERROR',
        },
      });
      final error = await second.timeout(const Duration(seconds: 2));
      expect(error.type, 'error');
      expect(error.isError, isTrue);
      expect(error.message, 'decode failed');
      expect(error.code, 'DECODE_ERROR');

      final third = mse.events.first;
      await platformEvent('mseEvent', <String, Object?>{
        'eventType': 'position_changed',
        'sessionId': 'mse-1',
        'positionMs': 250.0,
        'durationMs': 1000.0,
      });
      final pos = await third.timeout(const Duration(seconds: 2));
      expect(pos.type, 'position');
      expect(pos.positionMs, 250.0);
      expect(pos.durationMs, 1000.0);
    });
  });

  group('NativeMsePlayerController', () {
    void installHappyHandlers({bool supportsEncrypted = true}) {
      mock.on('probeCapabilities', (_) => _probeMap(
            supportsEncrypted: supportsEncrypted,
          ));
      mock.on('createSession', (_) => <String, Object?>{
            'ok': true,
            'sessionId': 'mse-1',
            'mime': _defaultMime,
            'state': 'open',
          });
      mock.on('createSourceBuffer', (call) => <String, Object?>{
            'ok': true,
            'sourceBufferId': _args(call)['sourceBufferId'] ?? 1,
            'mime': _defaultMime,
            'encrypted': false,
          });
      mock.on('getState', (_) => _stateMap());
      mock.on('play', (_) => <String, Object?>{
            'ok': true,
            'playing': true,
            'playbackState': 'playing',
            'state': 'playing',
            'durationMs': 1000.0,
          });
      mock.on('pause', (_) => <String, Object?>{
            'ok': true,
            'playing': false,
            'playbackState': 'paused',
            'state': 'paused',
          });
      mock.on('seek', (call) => <String, Object?>{
            'ok': true,
            'positionMs': _args(call)['positionMs'],
            'durationMs': 1000.0,
          });
      mock.on('getPosition', (_) => <String, Object?>{
            'positionMs': 125.0,
            'durationMs': 1000.0,
            'state': 'paused',
          });
      mock.on('appendBuffer', (call) {
        final args = _args(call);
        return <String, Object?>{
          'ok': true,
          'sessionId': 'mse-1',
          'sourceBufferId': args['sourceBufferId'],
          'bytesWritten': args['byteLength'],
          'chunks': 1,
          'readyState': 'open',
          'durationMs': 1000.0,
          'state': _stateMap(
            bytesWritten: args['byteLength'] as int,
            chunks: 1,
            durationMs: 1000.0,
          ),
        };
      });
      mock.on('addKey', (_) => <String, Object?>{
            'ok': true,
            'injected': true,
            'keyCount': 1,
            'encrypted': true,
            'decrypted': true,
          });
      mock.on('removeRange', (_) => _stateMap(durationMs: 1000.0));
      mock.on('setDuration', (call) => _stateMap(
            durationMs: (_args(call)['duration'] as num).toDouble() * 1000.0,
          ));
      mock.on('endOfStream', (_) => _stateMap(
            readyState: 'ended',
            durationMs: 1000.0,
          ));
      mock.on('closeSession', (_) => <String, Object?>{'ok': true, 'closed': true});
      mock.on('release', (_) => <String, Object?>{'ok': true});
      mock.install();
    }

    test('drives native session, events, keys and playback state', () async {
      installHappyHandlers();
      final nativeChannel = NativeMseChannel(channel: channel);
      addTearDown(nativeChannel.dispose);
      final controller = NativeMsePlayerController(
        channel: nativeChannel,
        mime: _defaultMime,
        autoPlay: false,
      );
      addTearDown(controller.dispose);

      await controller.ready;
      expect(controller.usingFallback, isFalse);
      expect(controller.backend, 'native');
      expect(controller.supported, isTrue);
      expect(controller.sessionReady, isTrue);
      expect(controller.nativeSessionId, 'mse-1');
      expect(controller.capabilities?.platform, 'android');
      expect(controller.error, isNull);
      expect(controller.readyState, 'open');

      final events = <NativeMseEvent>[];
      final sub = controller.events.listen(events.add);
      addTearDown(sub.cancel);

      await controller.appendBuffer(Uint8List.fromList(<int>[1, 2, 3, 4]));
      expect(controller.state?.bytesWritten, 4);
      expect(controller.state?.chunks, 1);
      expect(controller.durationMs, 1000.0);
      final appendCall = mock.calls.firstWhere((c) => c.method == 'appendBuffer');
      expect(_args(appendCall)['sourceBufferId'], 1);
      expect(_args(appendCall)['bytes'], <int>[1, 2, 3, 4]);

      await controller.addKey(_kid, _key);
      expect(controller.encrypted, isTrue);
      expect(controller.keyCount, 1);
      expect(controller.supportsEncrypted, isTrue);
      final keyCall = mock.calls.firstWhere((c) => c.method == 'addKey');
      expect(_args(keyCall)['keyIdHex'], _kid);
      expect(_args(keyCall)['keyHex'], _key);

      await controller.addSourceBuffer(2, 'audio/mp4; codecs="mp4a.40.2"');
      expect(
        mock.calls.where((c) => c.method == 'createSourceBuffer').length,
        2,
      );
      await controller.removeRange(0.1, 0.2, sourceBufferId: 1);
      await controller.abort(sourceBufferId: 1);
      await controller.setDuration(2.5);
      expect(controller.durationMs, 2500.0);
      await expectLater(
        controller.changeType('audio/mp4; codecs="mp4a.40.2"'),
        throwsUnsupportedError,
      );

      await controller.play();
      expect(controller.playing, isTrue);
      await controller.pause();
      expect(controller.playing, isFalse);
      await controller.seek(500.0);
      expect(controller.positionMs, 500.0);
      final pos = await controller.getPosition();
      expect(pos.positionMs, 125.0);
      expect(controller.positionMs, 125.0);

      const codec = StandardMethodCodec();
      Future<void> platformEvent(String method, Object? args) async {
        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
          kNativeMseChannelName,
          codec.encodeMethodCall(MethodCall(method, args)),
          (_) {},
        );
      }

      await platformEvent('mseEvents', <String, Object?>{
        'type': 'updateend',
        'sessionId': 'mse-1',
        'sourceBufferId': 1,
        'bytesWritten': 8,
        'chunks': 2,
        'readyState': 'open',
      });
      await Future<void>.delayed(Duration.zero);
      expect(controller.updateEndCount, 1);
      expect(controller.state?.chunks, 2);

      await platformEvent('mseEvents', <String, Object?>{
        'type': 'position',
        'sessionId': 'mse-1',
        'positionMs': 300.0,
        'durationMs': 1000.0,
      });
      await Future<void>.delayed(Duration.zero);
      expect(controller.positionMs, 300.0);

      await controller.endOfStream();
      expect(controller.readyState, 'ended');

      await controller.refreshState();
      expect(controller.state, isNotNull);

      await controller.close();
      expect(controller.isClosed, isTrue);
      expect(controller.sessionReady, isFalse);
      await expectLater(
        controller.appendBuffer(Uint8List.fromList(<int>[1])),
        throwsStateError,
      );
      expect(
        mock.methods,
        containsAllInOrder(<String>[
          'probeCapabilities',
          'createSession',
          'createSourceBuffer',
          'getState',
        ]),
      );
    });

    test('surfaces native errors and unsupported key injection fallback',
        () async {
      installHappyHandlers();
      mock.on('addKey', (_) {
        throw PlatformException(
          code: 'KEY_INJECTION_UNSUPPORTED',
          message: 'MediaDrm raw injection unavailable',
          details: <String, Object?>{
            'fallback': 'ffmpeg_external_keys',
            'ffmpegExternalKeys': true,
          },
        );
      });
      mock.on('appendBuffer', (_) {
        throw PlatformException(code: 'IO_ERROR', message: 'disk full');
      });
      final nativeChannel = NativeMseChannel(channel: channel);
      addTearDown(nativeChannel.dispose);
      final controller = NativeMsePlayerController(
        channel: nativeChannel,
        mime: _defaultMime,
        autoPlay: false,
      );
      addTearDown(controller.dispose);
      await controller.ready;

      await expectLater(
        controller.addKey(_kid, _key),
        throwsA(isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('FFmpeg'),
        )),
      );
      await expectLater(
        controller.appendBuffer(Uint8List.fromList(<int>[1])),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'message', contains('disk full'))),
      );
      expect(controller.error, contains('disk full'));
    });

    test('unsupported MIME and missing plugin fall back to fake controller',
        () async {
      mock.on('probeCapabilities', (_) => _probeMap(
            mimeTypes: <String>['video/webm; codecs="vp9"'],
          ));
      mock.install();
      final nativeChannel = NativeMseChannel(channel: channel);
      addTearDown(nativeChannel.dispose);
      final fallback = _FakeFallbackController();
      final controller = NativeMsePlayerController(
        channel: nativeChannel,
        mime: _defaultMime,
        autoPlay: false,
        fallbackFactory: () => fallback,
      );
      addTearDown(controller.dispose);
      await controller.ready;
      expect(controller.usingFallback, isTrue);
      expect(controller.backend, 'ffmpeg');
      expect(controller.fallbackController, same(fallback));
      expect(controller.fallbackReason, contains('not supported'));
      expect(controller.supported, isTrue);
      expect(controller.sessionReady, isTrue);
      expect(mock.methods, <String>['probeCapabilities']);

      await controller.appendBuffer(
        Uint8List.fromList(<int>[1, 2]),
        mime: _defaultMime,
        sourceBufferId: 1,
      );
      await controller.addKey(_kid, _key);
      await controller.addSourceBuffer(2, 'video/webm');
      await controller.removeRange(0.0, 1.0, sourceBufferId: 1);
      await controller.abort(sourceBufferId: 1);
      await controller.changeType('video/webm');
      await controller.setDuration(3.0);
      await controller.endOfStream();
      expect(fallback.calls, contains('appendBuffer:2:$_defaultMime:1'));
      expect(fallback.calls, contains('addKey:$_kid:$_key'));
      expect(fallback.calls, contains('addSourceBuffer:2:video/webm'));
      expect(fallback.calls, contains('removeRange:0.0:1.0:1'));
      expect(fallback.calls, contains('abort:1'));
      expect(fallback.calls, contains('changeType:video/webm:1'));
      expect(fallback.calls, contains('setDuration:3.0'));
      expect(fallback.calls, contains('endOfStream:'));
      await controller.close();
      expect(fallback.isClosed, isTrue);
    });

    test('missing plugin falls back by default and fails honestly when disabled',
        () async {
      mock.uninstall();
      final ch1 = NativeMseChannel(channel: channel);
      addTearDown(ch1.dispose);
      final fallback = _FakeFallbackController();
      final controller = NativeMsePlayerController(
        channel: ch1,
        mime: _defaultMime,
        autoPlay: false,
        fallbackFactory: () => fallback,
      );
      addTearDown(controller.dispose);
      await controller.ready;
      expect(controller.usingFallback, isTrue);
      expect(controller.fallbackReason, contains('MissingPluginException'));
      expect(controller.error, isNull);

      final ch2 = NativeMseChannel(channel: channel);
      addTearDown(ch2.dispose);
      final noFallback = NativeMsePlayerController(
        channel: ch2,
        mime: _defaultMime,
        autoPlay: false,
        allowFallback: false,
      );
      addTearDown(noFallback.dispose);
      await noFallback.ready;
      expect(noFallback.usingFallback, isFalse);
      expect(noFallback.supported, isFalse);
      expect(noFallback.sessionReady, isFalse);
      expect(noFallback.error, contains('MissingPluginException'));
    });

    test('createMseController helper prefers native and async helper falls back',
        () async {
      installHappyHandlers();
      final nativeChannel = NativeMseChannel(channel: channel);
      addTearDown(nativeChannel.dispose);
      final controller = createMseController(
        mime: _defaultMime,
        sourceBufferId: 1,
        autoPlay: false,
        channel: nativeChannel,
      );
      addTearDown(controller.dispose);
      expect(controller, isA<NativeMsePlayerController>());
      await (controller as NativeMsePlayerController).ready;
      expect(controller.usingFallback, isFalse);

      mock.on('probeCapabilities', (_) => _probeMap(available: false));
      final asyncController = await createMseControllerAsync(
        mime: _defaultMime,
        sourceBufferId: 1,
        autoPlay: false,
      );
      addTearDown(asyncController.dispose);
      expect(asyncController, isA<MsePlayerController>());
    });
  });
}
