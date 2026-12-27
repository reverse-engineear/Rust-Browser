import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/audio/alsa_output.dart';
import 'package:rust_browser/audio/audio_output.dart';
import 'package:rust_browser/audio/pcm.dart';
import 'package:rust_browser/audio/pulse_output.dart';
import 'package:rust_browser/audio/pulse_protocol.dart';
import 'package:rust_browser/audio/web_audio_bridge.dart';

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

String _decodeText(Uint8List bytes) => utf8.decode(bytes, allowMalformed: true);

/// Fake PulseAudio server implementing [PulseSocketTransport]. It decodes
/// outgoing client frames with the real protocol codec and replies with
/// encoded control frames; tests can inspect every command/memblock.
class _FakePulseTransport implements PulseSocketTransport {
  _FakePulseTransport({
    this.expectedCookie,
    this.connectError,
    this.createErrorCode,
    this.malformedOnCommand,
    this.malformedMode,
    this.holdDrain = false,
  });

  final List<int>? expectedCookie;
  final int serverVersion = pulseProtocolVersion;
  final Object? connectError;
  final int? createErrorCode;
  final int? malformedOnCommand;
  final String? malformedMode; // 'oversized' or 'badframe'
  final bool holdDrain;

  final StreamController<Uint8List> _incoming =
      StreamController<Uint8List>.broadcast();
  final _PulseFrameDecoderHelper _helper = _PulseFrameDecoderHelper();
  final List<String> events = <String>[];
  final List<List<int>> writePayloads = <List<int>>[];
  final List<PulsePacketHeader> writeHeaders = <PulsePacketHeader>[];

  int? authProtocol;
  List<int>? authCookie;
  Map<String, String>? clientProplist;
  PulseSampleSpec? createdSpec;
  PulseChannelMap? createdMap;
  String? createdSinkName;
  int? createdMaxLength;
  int? createdTLength;
  int? createdPrebuf;
  int? createdMinReq;
  bool? createdCorked;
  List<int>? createdVolume;
  Map<String, String>? createdProplist;
  int? createdNFormats;
  int? createdSinkIndex;

  bool connected = false;
  bool closed = false;
  bool flushThrows = false;
  int _clientIndex = 77;
  int _streamChannel = 5;
  int _streamIndex = 42;
  int _sinkIndex = 3;
  int? heldDrainTag;
  final Completer<void> drainSeen = Completer<void>();
  Completer<void>? _drainReplyCompleter;

  @override
  Future<void> connect() async {
    if (connectError != null) throw connectError!;
    connected = true;
  }

  @override
  Stream<Uint8List> get input => _incoming.stream;

  @override
  Future<void> flush() async {
    if (flushThrows) throw StateError('fake flush failure');
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    if (!_incoming.isClosed) {
      unawaited(_incoming.close());
    }
  }

  /// Simulates the server dropping the connection.
  void dropConnection() {
    if (!_incoming.isClosed) {
      unawaited(_incoming.close());
    }
  }

  /// Completes a held DRAIN_PLAYBACK_STREAM reply.
  void replyHeldDrain() {
    final tag = heldDrainTag;
    if (tag == null) return;
    heldDrainTag = null;
    _sendReply(tag, PulseTagStruct());
  }

  @override
  void add(List<int> bytes) {
    if (closed) throw StateError('fake transport is closed');
    final frames = _helper.add(bytes);
    for (final frame in frames) {
      if (frame.isControl) {
        _handleControl(frame);
      } else {
        writeHeaders.add(frame.header);
        writePayloads.add(List<int>.from(frame.payload));
        events.add('write:${frame.payload.length}');
      }
    }
  }

  void _sendRaw(List<int> bytes) {
    if (!_incoming.isClosed) _incoming.add(Uint8List.fromList(bytes));
  }

  void _sendControl(int command, int tag, PulseTagStruct body) {
    _sendRaw(PulseWire.encodeControlCommand(command, tag, body: body.toBytes()));
  }

  void _sendReply(int tag, PulseTagStruct body) =>
      _sendControl(PulseCommand.reply, tag, body);

  void _sendError(int tag, int code) =>
      _sendControl(PulseCommand.error, tag, PulseTagStruct()..putU32(code));

  void _maybeMalform(int command, int tag) {
    if (malformedOnCommand != command) return;
    if (malformedMode == 'oversized') {
      _sendRaw(PulsePacketHeader(length: pulseMaxFrameSize + 1).encode());
    } else {
      // Control frame with a truncated command/tag tagstruct.
      final payload = Uint8List.fromList(<int>[PulseTagType.u32, 0, 0, 0]);
      _sendRaw(PulsePacketHeader(
        length: payload.length,
        channel: PulsePacketHeader.controlChannel,
      ).encode());
      _sendRaw(payload);
    }
  }

  void _handleControl(PulseFrame frame) {
    final message = frame.controlMessage()!;
    final tag = message.tag;
    final reader = message.bodyReader();
    final command = message.command;
    switch (command) {
      case PulseCommand.auth:
        authProtocol = reader.readU32();
        authCookie = List<int>.from(reader.readArbitrary());
        events.add('auth');
        _maybeMalform(command, tag);
        if (malformedOnCommand == command) return;
        if (expectedCookie != null &&
            !_bytesEqual(authCookie!, expectedCookie!)) {
          _sendError(tag, 1);
          return;
        }
        _sendReply(tag, PulseTagStruct()..putU32(serverVersion));
        break;
      case PulseCommand.setClientName:
        if (serverVersion >= 13) {
          final props = reader.readProplist();
          clientProplist = <String, String>{
            for (final e in props.entries) e.key: _decodeText(e.value),
          };
        } else {
          clientProplist = <String, String>{'application.name': reader.readString() ?? ''};
        }
        events.add('setClientName');
        _maybeMalform(command, tag);
        if (malformedOnCommand == command) return;
        if (serverVersion >= 13) {
          _sendReply(tag, PulseTagStruct()..putU32(_clientIndex));
        } else {
          _sendReply(tag, PulseTagStruct());
        }
        break;
      case PulseCommand.createPlaybackStream:
        events.add('create');
        if (serverVersion < 13) reader.readString();
        final spec = reader.readSampleSpec();
        final map = reader.readChannelMap();
        final sinkIndex = reader.readU32();
        final sinkName = reader.readString();
        final maxLength = reader.readU32();
        final corked = reader.readBoolean();
        final tlength = reader.readU32();
        final prebuf = reader.readU32();
        final minreq = reader.readU32();
        reader.readU32(); // syncid
        final volume = reader.readCVolume();
        if (serverVersion >= 12) {
          for (var i = 0; i < 7; i++) {
            reader.readBoolean();
          }
        }
        Map<String, String>? props;
        if (serverVersion >= 13) {
          reader.readBoolean();
          reader.readBoolean();
          final p = reader.readProplist();
          props = <String, String>{
            for (final e in p.entries) e.key: _decodeText(e.value),
          };
        }
        if (serverVersion >= 14) {
          reader.readBoolean();
          reader.readBoolean();
        }
        if (serverVersion >= 15) {
          reader.readBoolean();
          reader.readBoolean();
          reader.readBoolean();
        }
        if (serverVersion >= 17) reader.readBoolean();
        if (serverVersion >= 18) reader.readBoolean();
        int? nFormats;
        if (serverVersion >= 21) nFormats = reader.readU8();
        reader.ensureEof();
        createdSpec = spec;
        createdMap = map;
        createdSinkIndex = sinkIndex;
        createdSinkName = sinkName;
        createdMaxLength = maxLength;
        createdCorked = corked;
        createdTLength = tlength;
        createdPrebuf = prebuf;
        createdMinReq = minreq;
        createdVolume = volume;
        createdProplist = props;
        createdNFormats = nFormats;
        _maybeMalform(command, tag);
        if (malformedOnCommand == command) return;
        if (createErrorCode != null) {
          _sendError(tag, createErrorCode!);
          return;
        }
        final reply = PulseTagStruct()
          ..putU32(_streamChannel)
          ..putU32(_streamIndex)
          ..putU32(0)
          ..putU32(maxLength)
          ..putU32(tlength == 0xffffffff ? 4096 : tlength)
          ..putU32(prebuf)
          ..putU32(minreq)
          ..putSampleSpec(spec)
          ..putChannelMap(map)
          ..putU32(_sinkIndex)
          ..putString('fake_sink')
          ..putBoolean(false)
          ..putUsec(12000);
        if (serverVersion >= 21) {
          reply.putFormatInfo(1, <String, Object>{'format.sample_format': 's16le'});
        }
        _sendReply(tag, reply);
        break;
      case PulseCommand.flushPlaybackStream:
        reader.readU32();
        events.add('flush');
        _sendReply(tag, PulseTagStruct());
        break;
      case PulseCommand.drainPlaybackStream:
        reader.readU32();
        events.add('drain');
        if (!drainSeen.isCompleted) drainSeen.complete();
        if (holdDrain) {
          heldDrainTag = tag;
          if (_drainReplyCompleter != null && !_drainReplyCompleter!.isCompleted) {
            _drainReplyCompleter!.complete();
          }
        } else {
          _sendReply(tag, PulseTagStruct());
        }
        break;
      case PulseCommand.deletePlaybackStream:
        reader.readU32();
        events.add('delete');
        _sendReply(tag, PulseTagStruct());
        break;
      default:
        events.add('other:$command');
        _sendReply(tag, PulseTagStruct());
    }
  }
}

class _PulseFrameDecoderHelper {
  final PulseFrameDecoder _decoder = PulseFrameDecoder();
  List<PulseFrame> add(List<int> bytes) => _decoder.add(bytes);
}

/// Minimal ALSA subclass overriding all FFI-touching methods so bridge tests
/// stay pure Dart.
class _FakeAlsaOutput extends AlsaAudioOutput {
  _FakeAlsaOutput({this.playResult});

  final PlaybackResult? playResult;
  int playCalls = 0;
  int cancelCalls = 0;
  bool closed = false;

  @override
  Future<AudioDeviceCapability> probe({
    String? device = 'default',
    bool nonBlock = true,
  }) async => const AudioDeviceCapability(
        backend: 'alsa',
        available: true,
        devices: <String>['default'],
        reason: 'fake ALSA probe succeeded',
        directPlayback: true,
      );

  @override
  Future<PlaybackResult> playBuffer(
    PcmBuffer buffer, {
    String device = 'default',
    AlsaPcmFormat format = AlsaPcmFormat.s16Le,
    int? sampleRate,
    int? channels,
    int latencyUs = 200000,
    bool softResample = true,
    int? chunkFrames,
  }) async {
    playCalls++;
    return playResult ??
        PlaybackResult(
          status: PlaybackStatus.completed,
          exitCode: 0,
          message: 'ALSA fake wrote ${buffer.frameCount} frames',
        );
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
  }

  @override
  Future<void> close({bool drain = false}) async {
    closed = true;
  }
}

void main() {
  group('Pulse protocol codec', () {
    test('tagstruct round-trips all supported field kinds', () {
      final props = <String, Object>{
        'application.name': 'rust_browser',
        'blob': <int>[0, 1, 2, 250],
      };
      final writer = PulseTagStruct()
        ..putU32(0xdeadbeef)
        ..putU8(0xab)
        ..putU64(0x1122334455667788)
        ..putS64(-123456789)
        ..putBoolean(true)
        ..putBoolean(false)
        ..putString('hello')
        ..putString(null)
        ..putArbitrary(<int>[9, 8, 7])
        ..putTimeval(12, 345)
        ..putUsec(987654321)
        ..putVolume(pulseVolumeNorm)
        ..putCVolume(<int>[1, 2, 3])
        ..putSampleSpec(const PulseSampleSpec(
            format: 3, channels: 2, rate: 48000))
        ..putChannelMap(PulseChannelMap(const <int>[1, 2]))
        ..putProplist(props)
        ..putFormatInfo(1, <String, Object>{'format.sample_format': 's16le'});

      final reader = PulseTagStructReader(writer.toBytes());
      expect(reader.readU32(), 0xdeadbeef);
      expect(reader.readU8(), 0xab);
      expect(reader.readU64(), 0x1122334455667788);
      expect(reader.readS64(), -123456789);
      expect(reader.readBoolean(), isTrue);
      expect(reader.readBoolean(), isFalse);
      expect(reader.readString(), 'hello');
      expect(reader.readString(), isNull);
      expect(reader.readArbitrary(), <int>[9, 8, 7]);
      expect(reader.readTimevalUsec(), 12000345);
      expect(reader.readUsec(), 987654321);
      expect(reader.readVolume(), pulseVolumeNorm);
      expect(reader.readCVolume(), <int>[1, 2, 3]);
      final spec = reader.readSampleSpec();
      expect(spec.format, 3);
      expect(spec.channels, 2);
      expect(spec.rate, 48000);
      expect(spec.sampleFormat, PulseSampleFormat.s16Le);
      expect(spec.frameSize, 4);
      final map = reader.readChannelMap();
      expect(map.positions, <int>[1, 2]);
      final readProps = reader.readProplist();
      expect(_decodeText(readProps['application.name']!), 'rust_browser');
      expect(readProps['blob'], <int>[0, 1, 2, 250]);
      final fi = reader.readFormatInfo();
      expect(fi.encoding, 1);
      expect(_decodeText(fi.proplist['format.sample_format']!), 's16le');
      reader.ensureEof();
    });

    test('sample spec and channel map validate defaults', () {
      expect(PulseSampleFormat.tryFromProtocol(3), PulseSampleFormat.s16Le);
      expect(PulseSampleFormat.tryFromProtocol(5), PulseSampleFormat.float32Le);
      expect(PulseSampleFormat.tryFromProtocol(99), isNull);
      expect(PulseChannelMap.defaultForChannels(1).positions, <int>[0]);
      expect(PulseChannelMap.defaultForChannels(2).positions, <int>[1, 2]);
      expect(PulseChannelMap.defaultForChannels(6).positions.length, 6);
      expect(() => PulseChannelMap.defaultForChannels(0), throwsArgumentError);
      expect(() => PulseChannelMap.defaultForChannels(9), throwsArgumentError);
      expect(
          const PulseSampleSpec(format: 5, channels: 2, rate: 44100)
              .bytesPerSample,
          4);
    });

    test('malformed tagstructs throw PulseProtocolException safely', () {
      expect(() => PulseTagStructReader(Uint8List(0)).readU32(),
          throwsA(isA<PulseProtocolException>()));
      expect(
          () => PulseTagStructReader(
                  Uint8List.fromList(<int>[PulseTagType.u32, 0, 0, 0]))
              .readU32(),
          throwsA(isA<PulseProtocolException>()));
      // Unterminated string.
      final badString = PulseTagStruct()..putRawBytes(<int>[PulseTagType.string, 65]);
      expect(() => PulseTagStructReader(badString.toBytes()).readString(),
          throwsA(isA<PulseProtocolException>()));
      // Invalid UTF-8.
      final badUtf8 = PulseTagStruct()
        ..putRawBytes(<int>[PulseTagType.string, 0xff, 0xfe, 0]);
      expect(() => PulseTagStructReader(badUtf8.toBytes()).readString(),
          throwsA(isA<PulseProtocolException>()));
      // Arbitrary length exceeds maxFieldSize.
      final huge = Uint8List(5 + 4)
        ..[0] = PulseTagType.arbitrary
        ..[1] = 0
        ..[2] = 0
        ..[3] = 0
        ..[4] = 0
        ..[5] = 0;
      // Set high length bytes: 0x00100000 > max 1024.
      huge[1] = 0x00;
      huge[2] = 0x10;
      huge[3] = 0;
      huge[4] = 0;
      final reader = PulseTagStructReader(huge, maxFieldSize: 1024);
      expect(reader.readArbitrary, throwsA(isA<PulseProtocolException>()));
      // Proplist declared length mismatch.
      final builder = BytesBuilder();
      builder.addByte(PulseTagType.proplist);
      builder.addByte(PulseTagType.string);
      builder.add(utf8.encode('k'));
      builder.addByte(0);
      builder.addByte(PulseTagType.u32);
      builder.add(<int>[0, 0, 0, 9]);
      builder.addByte(PulseTagType.arbitrary);
      builder.add(<int>[0, 0, 0, 1, 0x41]);
      builder.addByte(PulseTagType.stringNull);
      expect(
          () => PulseTagStructReader(builder.toBytes()).readProplist(),
          throwsA(isA<PulseProtocolException>()));
      // Truncated cvolume / channel map.
      expect(
          () => PulseTagStructReader(
                  Uint8List.fromList(<int>[PulseTagType.cvolume, 2, 0, 0, 0, 1]))
              .readCVolume(),
          throwsA(isA<PulseProtocolException>()));
      expect(
          () => PulseTagStructReader(
                  Uint8List.fromList(<int>[PulseTagType.channelMap, 0]))
              .readChannelMap(),
          throwsA(isA<PulseProtocolException>()));
    });

    test('packet header and wire frames encode/decode big-endian fields', () {
      const header = PulsePacketHeader(
        length: 0x01020304,
        channel: 7,
        offsetHi: 0x11223344,
        offsetLo: 0x55667788,
        flags: 2,
      );
      final encoded = header.encode();
      expect(encoded.length, PulsePacketHeader.size);
      expect(encoded.sublist(0, 4), <int>[0x01, 0x02, 0x03, 0x04]);
      final decoded = PulsePacketHeader.decode(encoded);
      expect(decoded.length, header.length);
      expect(decoded.channel, 7);
      expect(decoded.offsetHi, 0x11223344);
      expect(decoded.offsetLo, 0x55667788);
      expect(decoded.offset, 0x1122334455667788);
      expect(decoded.signedOffset, 0x1122334455667788);
      expect(decoded.flags, 2);
      expect(decoded.isControl, isFalse);
      expect(PulsePacketHeader.controlChannel,
          pulseInvalidIndex);
      expect(() => PulsePacketHeader.decode(<int>[1, 2, 3]),
          throwsA(isA<PulseProtocolException>()));

      // Negative signed offset is encoded as two's complement.
      final negative = PulseWire.encodeFrame(
          channel: 5, payload: const <int>[1, 2], offset: -4, flags: 1);
      final negHeader = PulsePacketHeader.decode(negative);
      expect(negHeader.signedOffset, -4);
      expect(negHeader.offset, 0xfffffffffffffffc);
      expect(negHeader.length, 2);
      expect(negHeader.flags, 1);

      // Control command helper.
      final cmd = PulseWire.encodeControlCommand(
          PulseCommand.auth, 9, body: (PulseTagStruct()..putU32(32)).toBytes());
      final frame = PulseFrameDecoder().add(cmd).single;
      final msg = frame.controlMessage()!;
      expect(msg.command, PulseCommand.auth);
      expect(msg.tag, 9);
      expect(msg.bodyReader().readU32(), 32);
      expect(PulseSeekMode.fromProtocol(0), PulseSeekMode.relative);
      expect(PulseSeekMode.fromProtocol(3), PulseSeekMode.relativeEnd);
      expect(() => PulseSeekMode.fromProtocol(4),
          throwsA(isA<PulseProtocolException>()));
      expect(() => PulseWire.encodeMemblockFrame(
          pulseInvalidIndex, Uint8List(1)),
          throwsArgumentError);
      expect(() => PulseWire.encodeMemblockFrame(1, Uint8List(1), seekMode: 9),
          throwsArgumentError);
      expect(() => PulseWire.encodeFrame(
          channel: 1, payload: Uint8List(pulseMaxFrameSize + 1)),
          throwsArgumentError);
    });

    test('frame decoder handles arbitrary splits and rejects bad frames', () {
      final bytes = <int>[
        ...PulseWire.encodeControlCommand(
            PulseCommand.reply, 1, body: (PulseTagStruct()..putU32(7)).toBytes()),
        ...PulseWire.encodeMemblockFrame(3, Uint8List.fromList(<int>[1, 2, 3])),
      ];
      final decoder = PulseFrameDecoder();
      final frames = <PulseFrame>[];
      // Feed one byte at a time.
      for (final b in bytes) {
        frames.addAll(decoder.add(<int>[b]));
      }
      expect(frames.length, 2);
      expect(frames[0].isControl, isTrue);
      expect(frames[0].controlMessage()!.tag, 1);
      expect(frames[1].isControl, isFalse);
      expect(frames[1].header.channel, 3);
      expect(frames[1].payload, <int>[1, 2, 3]);
      expect(decoder.bufferedBytes, 0);

      // Oversized frame is rejected and clears buffer.
      final oversized = PulsePacketHeader(
        length: pulseMaxFrameSize + 1,
      ).encode();
      expect(() => decoder.add(oversized),
          throwsA(isA<PulseProtocolException>()));
      expect(decoder.bufferedBytes, 0);

      // Zero-length frame rejected.
      expect(
          () => decoder.add(PulsePacketHeader(length: 0).encode()),
          throwsA(isA<PulseProtocolException>()));
      // Control packet with nonzero flags rejected.
      expect(
          () => decoder.add(PulsePacketHeader(
                length: 8,
                flags: 1,
              ).encode()),
          throwsA(isA<PulseProtocolException>()));
      // Memblock with SHM flag bits rejected (client does not use SHM).
      expect(
          () => decoder.add(PulsePacketHeader(
                length: 4,
                channel: 1,
                flags: 0x40,
              ).encode()),
          throwsA(isA<PulseProtocolException>()));
    });
  });

  group('Pulse environment helpers', () {
    test('resolves Unix socket paths from PULSE_SERVER/XDG_RUNTIME_DIR/uid',
        () {
      expect(
          resolvePulseServerPath(environment: <String, String>{
            'PULSE_SERVER': 'unix:/tmp/pulse-test/native',
          }),
          '/tmp/pulse-test/native');
      expect(
          resolvePulseServerPath(environment: <String, String>{
            'PULSE_SERVER': 'unix:/tmp/pulse-test/native',
            'XDG_RUNTIME_DIR': '/run/user/1234',
          }),
          '/tmp/pulse-test/native');
      expect(
          resolvePulseServerPath(environment: <String, String>{
            'PULSE_SERVER': '{unix:/tmp/brace/native}',
          }),
          '/tmp/brace/native');
      expect(
          resolvePulseServerPath(environment: <String, String>{
            'PULSE_SERVER': '/tmp/abs/native',
          }),
          '/tmp/abs/native');
      expect(
          resolvePulseServerPath(environment: <String, String>{
            'PULSE_SERVER': 'unix:/tmp/one native',
          }),
          '/tmp/one');
      expect(
          resolvePulseServerPath(environment: <String, String>{
            'PULSE_SERVER': 'tcp:127.0.0.1:4713',
          }),
          isNull);
      expect(
          resolvePulseServerPath(environment: <String, String>{
            'PULSE_SERVER': '',
            'XDG_RUNTIME_DIR': '/run/user/1000',
          }),
          '/run/user/1000/pulse/native');
      expect(
          resolvePulseServerPath(environment: <String, String>{}, uid: 1001),
          '/run/user/1001/pulse/native');
    });

    test('resolves cookie paths and loads/normalizes cookie bytes', () async {
      expect(
          resolvePulseCookiePath(environment: <String, String>{
            'PULSE_COOKIE': '/secret/cookie',
            'XDG_CONFIG_HOME': '/cfg',
            'HOME': '/home/u',
          }),
          '/secret/cookie');
      expect(
          resolvePulseCookiePath(environment: <String, String>{
            'XDG_CONFIG_HOME': '/cfg',
            'HOME': '/home/u',
          }),
          '/cfg/pulse/cookie');
      expect(
          resolvePulseCookiePath(environment: <String, String>{
            'HOME': '/home/u',
          }),
          '/home/u/.config/pulse/cookie');

      final dir = await Directory.systemTemp.createTemp('pulse_cookie_test_');
      try {
        final cookieFile = File('${dir.path}/cookie');
        final payload = List<int>.generate(10, (i) => 0x40 + i);
        await cookieFile.writeAsBytes(payload);
        final loaded = loadPulseCookie(cookiePath: cookieFile.path);
        expect(loaded.length, pulseNativeCookieLength);
        expect(loaded.sublist(0, 10), payload);
        expect(loaded.sublist(10).every((b) => b == 0), isTrue);

        final fromEnv = loadPulseCookie(environment: <String, String>{
          'PULSE_COOKIE': cookieFile.path,
        });
        expect(fromEnv.sublist(0, 10), payload);

        // Missing cookie falls back to all zeroes (never throws).
        final missing = loadPulseCookie(
          cookiePath: '${dir.path}/missing',
          environment: <String, String>{'HOME': dir.path},
        );
        expect(missing.length, pulseNativeCookieLength);
        expect(missing.every((b) => b == 0), isTrue);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('Pulse native handshake and playback stream', () {
    test('authenticates with cookie override, creates stream, writes, drains, deletes',
        () async {
      final cookie = List<int>.generate(256, (i) => i & 0xff);
      final fake = _FakePulseTransport(expectedCookie: cookie);
      final out = PulseAudioOutput(
        transport: fake,
        cookie: cookie,
        clientName: 'test_client',
        streamName: 'test_stream',
        chunkFrames: 4,
      );
      await out.connect();
      expect(out.isConnected, isTrue);
      expect(out.state, PulseOutputState.ready);
      expect(out.serverVersion, pulseProtocolVersion);
      expect(out.clientIndex, 77);
      expect(fake.authProtocol, pulseProtocolVersion);
      expect(fake.authCookie, cookie);
      expect(fake.clientProplist?['application.name'], 'test_client');
      expect(fake.events, <String>['auth', 'setClientName']);

      final info = await out.createPlaybackStream(
        sampleRate: 48000,
        channels: 1,
        format: PulseSampleFormat.s16Le,
      );
      expect(out.isOpen, isTrue);
      expect(out.state, PulseOutputState.streaming);
      expect(out.channel, 5);
      expect(info.channel, 5);
      expect(info.streamIndex, 42);
      expect(info.sinkInputIndex, 0);
      expect(info.deviceName, 'fake_sink');
      expect(info.sinkLatencyUs, 12000);
      expect(info.sampleSpec.rate, 48000);
      expect(fake.createdSpec!.format, PulseSampleFormat.s16Le.protocolValue);
      expect(fake.createdSpec!.channels, 1);
      expect(fake.createdSpec!.rate, 48000);
      expect(fake.createdMap!.positions, <int>[0]);
      expect(fake.createdSinkIndex, pulseInvalidIndex);
      expect(fake.createdCorked, isFalse);
      expect(fake.createdVolume, <int>[pulseVolumeNorm]);
      expect(fake.createdProplist?['media.name'], 'test_stream');
      expect(fake.createdNFormats, 0);

      final samples = Int16List.fromList(
          List<int>.generate(10, (i) => i * 100 - 500));
      final written = await out.writeInt16(samples);
      expect(written, 10);
      // 4-frame chunks: 4, 4, 2 frames at 2 bytes/frame => 8, 8, 4 bytes.
      expect(fake.writePayloads.map((p) => p.length), <int>[8, 8, 4]);
      expect(fake.writeHeaders.length, 3);
      for (final h in fake.writeHeaders) {
        expect(h.channel, 5);
        expect(h.flags, 0);
        expect(h.signedOffset, 0);
        expect(h.isControl, isFalse);
      }
      final reassembled = <int>[];
      for (final p in fake.writePayloads) {
        reassembled.addAll(p);
      }
      final bd = ByteData.sublistView(Uint8List.fromList(reassembled));
      for (var i = 0; i < 10; i++) {
        expect(bd.getInt16(i * 2, Endian.little), samples[i]);
      }
      expect(fake.events.where((e) => e.startsWith('write:')).length, 3);

      await out.drain();
      expect(fake.events, contains('drain'));
      expect(out.state, PulseOutputState.streaming);
      await out.deletePlaybackStream();
      expect(fake.events.last, 'delete');
      expect(out.isOpen, isFalse);
      expect(out.channel, isNull);
      expect(out.state, PulseOutputState.ready);
      await out.close();
      expect(out.state, PulseOutputState.disconnected);
      expect(fake.closed, isTrue);
      // Never sends EXIT (which would ask PulseAudio core to shut down).
      expect(fake.events.where((e) => e.startsWith('other:')), isEmpty);
    });

    test('loads default cookie file via PULSE_COOKIE', () async {
      final dir = await Directory.systemTemp.createTemp('pulse_cookie_play_');
      try {
        final cookie = List<int>.generate(256, (i) => (i * 7) & 0xff);
        final file = File('${dir.path}/cookie');
        await file.writeAsBytes(cookie);
        final fake = _FakePulseTransport(expectedCookie: cookie);
        final out = PulseAudioOutput(
          transport: fake,
          environment: <String, String>{'PULSE_COOKIE': file.path},
        );
        await out.connect();
        expect(out.isConnected, isTrue);
        expect(fake.authCookie, cookie);
        await out.close();

        // Missing cookie file sends 256 zero bytes instead of crashing.
        final zeroFake = _FakePulseTransport(
            expectedCookie: List<int>.filled(pulseNativeCookieLength, 0));
        final zeroOut = PulseAudioOutput(
          transport: zeroFake,
          environment: <String, String>{
            'PULSE_COOKIE': '${dir.path}/does-not-exist',
          },
        );
        await zeroOut.connect();
        expect(zeroFake.authCookie, List<int>.filled(256, 0));
        await zeroOut.close();
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('float32 stream, pending seek, flush and chunk writes', () async {
      final fake = _FakePulseTransport();
      final out = PulseAudioOutput(transport: fake, chunkFrames: 2);
      await out.open(
        sampleRate: 44100,
        channels: 2,
        format: PulseSampleFormat.float32Le,
      );
      expect(fake.createdSpec!.format, PulseSampleFormat.float32Le.protocolValue);
      expect(fake.createdSpec!.channels, 2);

      // 6 stereo frames -> chunks of 2 frames = 8 samples = 32 bytes.
      final floats = Float32List.fromList(
          List<double>.generate(12, (i) => (i - 6) / 8.0));
      await out.seek(16, mode: PulseSeekMode.absolute);
      expect(out.hasPendingSeek, isTrue);
      final written = await out.writeFloat32(floats);
      expect(written, 6);
      expect(out.hasPendingSeek, isFalse);
      expect(fake.writePayloads.map((p) => p.length), <int>[16, 16, 16]);
      expect(fake.writeHeaders[0].signedOffset, 16);
      expect(fake.writeHeaders[0].flags, PulseSeekMode.absolute.protocolValue);
      expect(fake.writeHeaders[1].signedOffset, 0);
      expect(fake.writeHeaders[1].flags, 0);
      final bd = ByteData.sublistView(
          Uint8List.fromList(fake.writePayloads.expand((e) => e).toList()));
      for (var i = 0; i < 12; i++) {
        expect(bd.getFloat32(i * 4, Endian.little),
            closeTo(floats[i], 0.000001));
      }

      // Relative negative seek is carried on the next frame.
      await out.seek(-8, mode: PulseSeekMode.relative);
      await out.writeFloat32(Float32List.fromList(<double>[0.1, 0.2, 0.3, 0.4]));
      expect(fake.writeHeaders.last.signedOffset, -8);
      expect(fake.writeHeaders.last.flags, PulseSeekMode.relative.protocolValue);

      await out.flush();
      expect(fake.events, contains('flush'));
      expect(out.hasPendingSeek, isFalse);
      await out.close();
    });

    test('writeBuffer resamples/remixes/encodes and reports frame counts',
        () async {
      final fake = _FakePulseTransport();
      final out = PulseAudioOutput(transport: fake, chunkFrames: 1000);
      await out.open(
        sampleRate: 8000,
        channels: 1,
        format: PulseSampleFormat.s16Le,
      );
      // 100 stereo frames at 16000 Hz -> 50 mono frames at 8000 Hz.
      final buffer = PcmBuffer.fromPlanar(
        <Float32List>[
          Float32List.fromList(List<double>.filled(100, 0.5)),
          Float32List.fromList(List<double>.filled(100, -0.5)),
        ],
        16000,
      );
      final frames = await out.writeBuffer(buffer);
      expect(frames, 50);
      final totalBytes = fake.writePayloads.fold<int>(0, (a, b) => a + b.length);
      expect(totalBytes, 50 * 2);

      // Float32 stream uses 4 bytes per sample.
      final fake2 = _FakePulseTransport();
      final out2 = PulseAudioOutput(transport: fake2, chunkFrames: 1000);
      await out2.open(
        sampleRate: 8000,
        channels: 1,
        format: PulseSampleFormat.float32Le,
      );
      final buffer2 =
          PcmBuffer.silence(channels: 1, frames: 20, sampleRate: 8000);
      expect(await out2.writeBuffer(buffer2), 20);
      final total2 =
          fake2.writePayloads.fold<int>(0, (a, b) => a + b.length);
      expect(total2, 20 * 4);
      await out2.close();
    });

    test('fails honestly on server error, malformed and oversized replies',
        () async {
      // Server ERROR on CREATE_PLAYBACK_STREAM.
      final errFake = _FakePulseTransport(createErrorCode: 5);
      final errOut = PulseAudioOutput(transport: errFake);
      await errOut.connect();
      await expectLater(
        errOut.open(sampleRate: 8000, channels: 1),
        throwsA(isA<PulseAudioException>().having(
            (e) => e.code, 'code', 5)),
      );
      expect(errOut.isOpen, isFalse);
      expect(errOut.state, PulseOutputState.ready);
      await errOut.close();

      // Oversized frame during AUTH must fail connect safely.
      final oversized = _FakePulseTransport(
        malformedOnCommand: PulseCommand.auth,
        malformedMode: 'oversized',
      );
      final oversizedOut = PulseAudioOutput(transport: oversized);
      await expectLater(
          oversizedOut.connect(), throwsA(isA<PulseAudioException>()));
      expect(oversizedOut.state, PulseOutputState.failed);
      expect(oversizedOut.lastError, isA<PulseAudioException>());
      await oversizedOut.close();

      // Truncated/bad control tagstruct during SET_CLIENT_NAME.
      final bad = _FakePulseTransport(
        malformedOnCommand: PulseCommand.setClientName,
        malformedMode: 'badframe',
      );
      final badOut = PulseAudioOutput(transport: bad);
      await expectLater(badOut.connect(), throwsA(isA<PulseAudioException>()));
      expect(badOut.state, PulseOutputState.failed);
      await badOut.close();
    });

    test('async drain can be cancelled and playBuffer maps statuses',
        () async {
      final fake = _FakePulseTransport(holdDrain: true);
      final out = PulseAudioOutput(transport: fake, chunkFrames: 10);
      final pcm = PcmBuffer.fromPlanar(
        <Float32List>[Float32List.fromList(<double>[0.1, 0.2, 0.3, 0.4])],
        8000,
      );
      final playbackFuture = out.playBuffer(pcm);
      await fake.drainSeen.future.timeout(const Duration(seconds: 2));
      await out.cancel();
      final result = await playbackFuture;
      expect(result.status, PlaybackStatus.cancelled);
      expect(result.message, contains('cancelled'));
      expect(fake.events, contains('flush'));
      expect(fake.events, contains('delete'));
      expect(out.state, PulseOutputState.disconnected);

      // Server error create -> PlaybackStatus.failed.
      final failedOut = PulseAudioOutput(
          transport: _FakePulseTransport(createErrorCode: 5));
      final failed = await failedOut.playBuffer(pcm);
      expect(failed.status, PlaybackStatus.failed);
      expect(failed.message, contains('PulseAudioException'));

      // Connection unavailable -> PlaybackStatus.unavailable.
      final unavailableOut = PulseAudioOutput(
        transport: _FakePulseTransport(
          connectError: const AudioBackendUnavailable(
              backend: 'pulse', reason: 'socket missing'),
        ),
      );
      final unavailable = await unavailableOut.playBuffer(pcm);
      expect(unavailable.status, PlaybackStatus.unavailable);
      expect(unavailable.message, contains('socket missing'));
    });

    test('write chunk failure and reconnect reopen the previous stream',
        () async {
      final fake1 = _FakePulseTransport();
      final fake2 = _FakePulseTransport();
      final queue = <_FakePulseTransport>[fake1, fake2];
      final out = PulseAudioOutput(
        transportFactory: () => queue.removeAt(0),
        chunkFrames: 4,
      );
      await out.open(
        sampleRate: 8000,
        channels: 1,
        format: PulseSampleFormat.s16Le,
      );
      await out.writeInt16(Int16List.fromList(<int>[1, 2, 3, 4]));
      expect(out.isOpen, isTrue);

      fake1.dropConnection();
      // Allow stream onDone/error callback to mark the connection failed.
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(out.state, PulseOutputState.failed);
      expect(out.lastError, isA<PulseAudioException>());

      await out.reconnect();
      expect(out.isConnected, isTrue);
      expect(out.isOpen, isTrue);
      expect(out.sampleRate, 8000);
      expect(out.channels, 1);
      expect(out.sampleFormat, PulseSampleFormat.s16Le);
      expect(fake2.events, containsAll(<String>['auth', 'setClientName', 'create']));
      await out.writeInt16(Int16List.fromList(<int>[5, 6, 7, 8]));
      expect(fake2.writePayloads.isNotEmpty, isTrue);
      await out.close();
      expect(out.state, PulseOutputState.disconnected);
    });

    test('reconnect retries connection failures', () async {
      final fake1 = _FakePulseTransport(
          connectError: const AudioBackendUnavailable(
              backend: 'pulse', reason: 'first attempt failed'));
      final fake2 = _FakePulseTransport();
      final queue = <_FakePulseTransport>[fake1, fake2];
      final out = PulseAudioOutput(
        transportFactory: () => queue.removeAt(0),
      );
      await expectLater(
          out.reconnect(maxAttempts: 2, retryDelay: Duration.zero),
          completes);
      expect(out.isConnected, isTrue);
      await out.close();
    });
  });

  group('Pulse capability probe and WebAudio bridge integration', () {
    test('probe reports honest success/failure and unavailable socket',
        () async {
      final fake = _FakePulseTransport();
      final okOut = PulseAudioOutput(transport: fake);
      final okCap = await okOut.probe();
      expect(okCap.backend, 'pulse');
      expect(okCap.available, isTrue);
      expect(okCap.directPlayback, isTrue);
      expect(okCap.devices, <String>['default']);
      expect(okCap.reason, contains('handshake succeeded'));
      expect(okCap.details['serverVersion'], pulseProtocolVersion);
      // Probe opens a temporary connection and closes it.
      expect(fake.closed, isTrue);

      final badOut = PulseAudioOutput(
        transport: _FakePulseTransport(
          connectError: const AudioBackendUnavailable(
              backend: 'pulse', reason: 'no socket at /tmp/nope'),
        ),
      );
      final badCap = await badOut.probe();
      expect(badCap.backend, 'pulse');
      expect(badCap.available, isFalse);
      expect(badCap.directPlayback, isFalse);
      expect(badCap.reason, contains('no socket at /tmp/nope'));

      // A path PULSE_SERVER that cannot be a Unix socket yields an honest
      // unavailable probe without touching host sockets.
      final tcpOut = PulseAudioOutput(
        environment: <String, String>{'PULSE_SERVER': 'tcp:127.0.0.1:4713'},
      );
      final tcpCap = await tcpOut.probe();
      expect(tcpCap.available, isFalse);
      expect(tcpCap.reason, contains('Unix socket'));
    });

    test('controller prefers Pulse, falls back to ALSA then FFmpeg',
        () async {
      final fakes = <_FakePulseTransport>[];
      _FakePulseTransport makeFake({int? createErrorCode, Object? connectError}) {
        final f = _FakePulseTransport(
          createErrorCode: createErrorCode,
          connectError: connectError,
        );
        fakes.add(f);
        return f;
      }

      // Pulse preferred over ALSA.
      final pulseOut = PulseAudioOutput(
        transportFactory: () => makeFake(),
        chunkFrames: 100,
      );
      final alsa = _FakeAlsaOutput();
      final controller = WebAudioBridgeController(
        pulseAudioOutput: pulseOut,
        nativeAudioOutput: alsa,
        audioOutput: FfmpegAudioOutput(
          ffmpegExecutable: '/nonexistent/ffmpeg_xyz',
          ffplayExecutable: '/nonexistent/ffplay_xyz',
        ),
      );
      final job = <String, dynamic>{
        'jobId': 'pulse-preferred',
        'frames': 200,
        'sampleRate': 8000,
        'channelCount': 1,
        'play': true,
        'operations': <Map<String, dynamic>>[
          {
            'type': 'createNode',
            'id': 'osc',
            'nodeType': 'oscillator',
            'waveType': 'sine',
            'frequency': 440,
          },
          {'type': 'connect', 'source': 'osc', 'destination': 'destination'},
          {'type': 'start', 'node': 'osc', 'when': 0},
        ],
      };
      final result = await controller.submitJob(job);
      expect(result.ok, isTrue, reason: result.error);
      expect(result.playback!.status, PlaybackStatus.completed);
      expect(result.playback!.message, contains('PulseAudio wrote 200 frames'));
      expect(alsa.playCalls, 0);
      expect(fakes[0].events, containsAll(<String>['auth', 'create', 'drain', 'delete']));

      final probeMap = await controller.probeAudioBackend();
      expect(probeMap['selectedBackend'], 'pulse');
      expect(probeMap['hasDirectNativeOutput'], isTrue);
      expect((probeMap['pulse'] as Map)['directPlayback'], isTrue);
      expect(probeMap['combinedFfmpegProbe'], isA<Map>());
      await controller.dispose();
      expect(alsa.closed, isTrue);

      // Pulse fails -> ALSA fallback succeeds.
      final failingPulse = PulseAudioOutput(
        transportFactory: () => makeFake(createErrorCode: 5),
      );
      final alsa2 = _FakeAlsaOutput();
      final controller2 = WebAudioBridgeController(
        pulseAudioOutput: failingPulse,
        nativeAudioOutput: alsa2,
        audioOutput: FfmpegAudioOutput(
          ffmpegExecutable: '/nonexistent/ffmpeg_xyz',
          ffplayExecutable: '/nonexistent/ffplay_xyz',
        ),
      );
      final result2 = await controller2.submitJob(
          Map<String, dynamic>.from(job)..['jobId'] = 'alsa-fallback');
      expect(result2.ok, isTrue, reason: result2.error);
      expect(result2.playback!.status, PlaybackStatus.completed);
      expect(result2.playback!.message, contains('ALSA fake wrote'));
      expect(alsa2.playCalls, 1);
      await controller2.dispose();

      // Pulse and ALSA fail -> FFmpeg/ffplay unavailable with details.
      final failingPulse3 = PulseAudioOutput(
        transportFactory: () => makeFake(createErrorCode: 5),
      );
      final failingAlsa = _FakeAlsaOutput(
        playResult: const PlaybackResult(
          status: PlaybackStatus.failed,
          message: 'fake ALSA open failed',
        ),
      );
      final controller3 = WebAudioBridgeController(
        pulseAudioOutput: failingPulse3,
        nativeAudioOutput: failingAlsa,
        audioOutput: FfmpegAudioOutput(
          ffmpegExecutable: '/nonexistent/ffmpeg_xyz',
          ffplayExecutable: '/nonexistent/ffplay_xyz',
        ),
      );
      final result3 = await controller3.submitJob(
          Map<String, dynamic>.from(job)..['jobId'] = 'ffmpeg-fallback');
      expect(result3.ok, isTrue, reason: result3.error);
      expect(result3.playback!.status, PlaybackStatus.unavailable);
      expect(result3.playback!.message, contains('Pulse:'));
      expect(result3.playback!.message, contains('ALSA: fake ALSA open failed'));
      expect(result3.playback!.message, contains('ffplay unavailable'));
      await controller3.dispose();

      // Probe with Pulse unavailable still selects ALSA.
      final unavailablePulse = PulseAudioOutput(
        transportFactory: () => makeFake(
          connectError: const AudioBackendUnavailable(
              backend: 'pulse', reason: 'no pulse socket'),
        ),
      );
      final controller4 = WebAudioBridgeController(
        pulseAudioOutput: unavailablePulse,
        nativeAudioOutput: _FakeAlsaOutput(),
        audioOutput: FfmpegAudioOutput(
          ffmpegExecutable: '/nonexistent/ffmpeg_xyz',
          ffplayExecutable: '/nonexistent/ffplay_xyz',
        ),
      );
      final probe4 = await controller4.probeAudioBackend();
      expect(probe4['selectedBackend'], 'alsa');
      expect((probe4['pulse'] as Map)['available'], isFalse);
      await controller4.dispose();
    });

    test('probeNativeAudioBackends prefers native Pulse when supplied',
        () async {
      final fake = _FakePulseTransport();
      final pulse = PulseAudioOutput(transport: fake);
      final alsaFake = _FakeAlsaOutput();
      final probe = await probeNativeAudioBackends(
        alsa: alsaFake,
        pulseOutput: pulse,
        ffmpeg: FfmpegAudioOutput(
          processRunner: (exe, args) async =>
              ProcessResult(1, 0, '', 'missing $exe'),
        ),
        processRunner: (exe, args) async =>
            ProcessResult(1, 0, '', 'missing $exe'),
      );
      expect(probe.pulse.backend, 'pulse');
      expect(probe.pulse.available, isTrue);
      expect(probe.pulse.directPlayback, isTrue);
      expect(probe.alsa.available, isTrue);
      expect(probe.selectedBackend, 'pulse');
      expect(probe.hasDirectNativeOutput, isTrue);
      expect(probe.combinedFfmpegProbe.canPlayNative, isTrue);
      expect(probe.combinedFfmpegProbe.pulse?.backend, 'pulse');
      expect(probe.combinedFfmpegProbe.deviceAvailabilityNote,
          contains('pulse completed a native handshake/playback path'));
      expect(probe.toJson()['combinedFfmpegProbe'], isA<Map>());
    });
  });

  group('Live PulseAudio probe (guarded)', () {
    test('real native probe is honest and never throws', () async {
      if (Platform.environment['WEBAUDIO_SKIP_LIVE_PROBE'] == '1') return;
      final out = PulseAudioOutput(
        probeTimeout: const Duration(milliseconds: 500),
        commandTimeout: const Duration(milliseconds: 500),
      );
      final AudioDeviceCapability cap;
      try {
        cap = await out.probe();
      } catch (e) {
        fail('PulseAudioOutput.probe() threw on live host: $e');
      }
      expect(cap.backend, 'pulse');
      expect(cap.reason, isNotEmpty);
      expect(cap.devices, isA<List<String>>());
      if (cap.available) {
        expect(cap.directPlayback, isTrue);
        expect(cap.reason, contains('handshake succeeded'));
      } else {
        expect(cap.directPlayback, isFalse);
      }
    });
  });
}
