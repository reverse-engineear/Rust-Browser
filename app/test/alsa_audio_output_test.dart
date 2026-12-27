import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/audio/alsa_output.dart';
import 'package:rust_browser/audio/audio_output.dart';
import 'package:rust_browser/audio/pcm.dart';
import 'package:rust_browser/audio/web_audio_bridge.dart';

typedef _OpenFn = int Function(
    Pointer<Pointer<Void>> handleOut, String device, bool nonBlock);
typedef _SetParamsFn = int Function(Pointer<Void> handle, int format,
    int access, int channels, int rate, int softResample, int latencyUs);
typedef _WriteFn = int Function(
    Pointer<Void> handle, Pointer<Void> buffer, int frames);
typedef _HandleIntFn = int Function(Pointer<Void> handle);
typedef _RecoverFn = int Function(
    Pointer<Void> handle, int errorCode, bool silent);
typedef _AvailFn = int Function(Pointer<Void> handle);

/// Pure-Dart fake of the native ALSA binding surface. It never dereferences
/// handle pointers, but it does read PCM bytes from the real staging buffer
/// allocated by [AlsaAudioOutput], so formatting/chunking can be asserted.
class _FakeAlsaBindings implements AlsaBindings {
  @override
  String get libraryName => 'fake-libasound';

  @override
  bool get hasDeviceNameHints => true;

  final List<String> events = <String>[];
  final List<List<int>> writtenChunks = <List<int>>[];
  final List<int> writeFrameCounts = <int>[];
  final List<int> recoverErrors = <int>[];
  final List<bool> recoverSilent = <bool>[];
  final Map<int, String> errorStrings = <int, String>{
    -2: 'No such file or directory',
    -5: 'Input/output error',
    -13: 'Permission denied',
    -22: 'Invalid argument',
    -32: 'Broken pipe',
  };

  List<String> hints = <String>['default', 'hw:0,0'];
  bool hintsThrow = false;

  _OpenFn? openFn;
  _SetParamsFn? setParamsFn;
  _WriteFn? writeFn;
  _RecoverFn? recoverFn;
  _HandleIntFn? drainFn;
  _HandleIntFn? dropFn;
  _HandleIntFn? closeFn;
  _HandleIntFn? prepareFn;
  _AvailFn? availUpdateFn;

  int? lastFormat;
  int? lastAccess;
  int? lastChannels;
  int? lastRate;
  int? lastSoftResample;
  int? lastLatencyUs;
  int lastOpenNonBlock = -1;
  String? lastDevice;
  int _nextHandle = 0x1000;
  int _bytesPerFrame = 2;

  @override
  int pcmOpen(Pointer<Pointer<Void>> handleOut, String device,
      {required bool nonBlock}) {
    lastDevice = device;
    lastOpenNonBlock = nonBlock ? 1 : 0;
    if (openFn != null) return openFn!(handleOut, device, nonBlock);
    final handle = Pointer<Void>.fromAddress(_nextHandle);
    _nextHandle += 0x10;
    handleOut.value = handle;
    events.add('open:$device:${nonBlock ? 'nonblock' : 'blocking'}');
    return 0;
  }

  @override
  int pcmSetParams(
    Pointer<Void> handle, {
    required int format,
    required int access,
    required int channels,
    required int rate,
    required int softResample,
    required int latencyUs,
  }) {
    lastFormat = format;
    lastAccess = access;
    lastChannels = channels;
    lastRate = rate;
    lastSoftResample = softResample;
    lastLatencyUs = latencyUs;
    _bytesPerFrame = (format == AlsaPcmFormat.float32Le.alsaFormat ? 4 : 2) *
        channels;
    events.add('setParams:$format:$access:$channels:$rate:'
        '$softResample:$latencyUs');
    if (setParamsFn != null) {
      return setParamsFn!(
          handle, format, access, channels, rate, softResample, latencyUs);
    }
    return 0;
  }

  int recordWrite(Pointer<Void> buffer, int frames) {
    final bytes = frames * _bytesPerFrame;
    writtenChunks.add(buffer.cast<Uint8>().asTypedList(bytes).toList());
    writeFrameCounts.add(frames);
    events.add('write:$frames');
    return frames;
  }

  List<int> readNativeBytes(Pointer<Void> buffer, int frames) =>
      buffer.cast<Uint8>().asTypedList(frames * _bytesPerFrame).toList();

  @override
  int pcmWritei(Pointer<Void> handle, Pointer<Void> buffer, int frames) {
    if (writeFn != null) return writeFn!(handle, buffer, frames);
    return recordWrite(buffer, frames);
  }

  @override
  int pcmRecover(Pointer<Void> handle, int errorCode,
      {required bool silent}) {
    recoverErrors.add(errorCode);
    recoverSilent.add(silent);
    events.add('recover:$errorCode:${silent ? 1 : 0}');
    if (recoverFn != null) return recoverFn!(handle, errorCode, silent);
    return 0;
  }

  @override
  int pcmDrain(Pointer<Void> handle) {
    events.add('drain');
    return drainFn?.call(handle) ?? 0;
  }

  @override
  int pcmDrop(Pointer<Void> handle) {
    events.add('drop');
    return dropFn?.call(handle) ?? 0;
  }

  @override
  int pcmClose(Pointer<Void> handle) {
    events.add('close:${handle.address}');
    return closeFn?.call(handle) ?? 0;
  }

  @override
  int pcmPrepare(Pointer<Void> handle) {
    events.add('prepare');
    return prepareFn?.call(handle) ?? 0;
  }

  @override
  int pcmAvailUpdate(Pointer<Void> handle) {
    events.add('availUpdate');
    return availUpdateFn?.call(handle) ?? 128;
  }

  @override
  String strerror(int code) => errorStrings[code] ?? 'fake ALSA error $code';

  @override
  List<String> deviceNameHints({String iface = 'pcm'}) {
    if (hintsThrow) throw StateError('hint failure');
    return List<String>.of(hints);
  }
}

AlsaAudioOutput _outputWith(_FakeAlsaBindings fake, {int maxRecoveries = 4}) =>
    AlsaAudioOutput(
      bindingsLoader: () => fake,
      maxConsecutiveRecoveries: maxRecoveries,
    );

List<int> _leInt16Bytes(Int16List samples) {
  final out = Uint8List(samples.length * 2);
  final bd = ByteData.sublistView(out);
  for (var i = 0; i < samples.length; i++) {
    bd.setInt16(i * 2, samples[i], Endian.little);
  }
  return out.toList();
}

Int16List _decodeLeInt16(List<int> bytes) {
  final data = Uint8List.fromList(bytes);
  final bd = ByteData.sublistView(data);
  final out = Int16List(bytes.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = bd.getInt16(i * 2, Endian.little);
  }
  return out;
}

Float32List _decodeLeFloat32(List<int> bytes) {
  final data = Uint8List.fromList(bytes);
  final bd = ByteData.sublistView(data);
  final out = Float32List(bytes.length ~/ 4);
  for (var i = 0; i < out.length; i++) {
    out[i] = bd.getFloat32(i * 4, Endian.little);
  }
  return out;
}

void main() {
  group('ALSA probe and capability model', () {
    test('injected bindings report devices and successful open/no sound card',
        () async {
      final fake = _FakeAlsaBindings()..hints = ['default', 'hw:0,0'];
      final out = _outputWith(fake);
      final cap = await out.probe();
      expect(cap.backend, 'alsa');
      expect(cap.available, isTrue);
      expect(cap.directPlayback, isTrue);
      expect(cap.devices, containsAll(<String>['default', 'hw:0,0']));
      expect(cap.reason, contains('snd_pcm_open("default") succeeded'));
      expect(fake.lastOpenNonBlock, 1);
      expect(fake.events, contains('open:default:nonblock'));
      expect(fake.events.where((e) => e.startsWith('close:')).length, 1);
      expect(out.loadedLibrary, 'fake-libasound');
      expect(cap.toJson()['backend'], 'alsa');
      expect(cap.toJson()['available'], isTrue);
      expect(cap.toJson()['devices'], isA<List>());
      expect(cap.toJson()['reason'], isA<String>());
    });

    test('probe reports missing sound card honestly without throwing', () async {
      final fake = _FakeAlsaBindings()
        ..hints = ['null', 'default']
        ..openFn = ((handleOut, device, nonBlock) => -2);
      final out = _outputWith(fake);
      final cap = await out.probe();
      expect(cap.backend, 'alsa');
      expect(cap.available, isFalse);
      expect(cap.directPlayback, isFalse);
      // The ALSA "null" sink is not reported as a real playback device.
      expect(cap.devices, isNot(contains('null')));
      expect(cap.reason, contains('snd_pcm_open("default") failed'));
      expect(cap.reason, contains('No such file or directory'));
      expect(cap.reason, contains('code -2'));
      expect(cap.details['testedDevice'], 'default');
      expect(fake.events.where((e) => e.startsWith('close:')), isEmpty);

      final failingHints = _FakeAlsaBindings()
        ..hintsThrow = true
        ..openFn = ((handleOut, device, nonBlock) => -5);
      final cap2 = await _outputWith(failingHints).probe();
      expect(cap2.available, isFalse);
      expect(cap2.reason, contains('Input/output error'));
      expect(cap2.details['hintsError'], contains('hint failure'));
    });

    test('probe without test device reports hints as unverified', () async {
      final fake = _FakeAlsaBindings()..hints = ['default', 'hw:0,0'];
      final cap = await _outputWith(fake).probe(device: null);
      expect(cap.available, isTrue);
      expect(cap.directPlayback, isFalse);
      expect(cap.reason, contains('not test-opened'));
      expect(fake.events, isEmpty);
    });

    test('missing libasound yields AudioBackendUnavailable and unavailable probe',
        () async {
      final out = AlsaAudioOutput(bindingsLoader: () {
        throw const AudioBackendUnavailable(
          backend: 'alsa',
          reason: 'libasound not available (tried libasound.so.2)',
        );
      });
      final cap = await out.probe();
      expect(cap.backend, 'alsa');
      expect(cap.available, isFalse);
      expect(cap.devices, isEmpty);
      expect(cap.reason, contains('libasound not available'));
      expect(cap.details['unavailable'], isA<Map>());
      await expectLater(
        out.open(AlsaPcmFormat.s16Le, 48000, 2),
        throwsA(isA<AudioBackendUnavailable>()
            .having((e) => e.backend, 'backend', 'alsa')
            .having((e) => e.reason, 'reason', contains('libasound'))),
      );

      final generic = AlsaAudioOutput(bindingsLoader: () {
        throw StateError('loader boom');
      });
      final cap2 = await generic.probe();
      expect(cap2.available, isFalse);
      expect(cap2.reason, contains('failed to load libasound'));
      await expectLater(
        generic.open(AlsaPcmFormat.s16Le, 8000, 1),
        throwsA(isA<AudioBackendUnavailable>()),
      );
    });

    test('loadAlsaBindings with nonexistent soname throws unavailable', () {
      expect(
        () => loadAlsaBindings(
            sonames: const <String>['/nonexistent/libasound_xyz.so']),
        throwsA(isA<AudioBackendUnavailable>()
            .having((e) => e.backend, 'backend', 'alsa')
            .having((e) => e.reason, 'reason', contains('libasound'))),
      );
    });
  });

  group('ALSA open/write/drain/close state machine', () {
    test('streams S16_LE in chunks and tracks state transitions', () async {
      final fake = _FakeAlsaBindings();
      final out = _outputWith(fake);
      expect(out.state, AlsaOutputState.closed);
      expect(out.isOpen, isFalse);

      await out.open(
        AlsaPcmFormat.s16Le,
        8000,
        2,
        device: 'hw:0,0',
        latencyUs: 100000,
        softResample: false,
        chunkFrames: 4,
      );
      expect(out.state, AlsaOutputState.open);
      expect(out.isOpen, isTrue);
      expect(out.format, AlsaPcmFormat.s16Le);
      expect(out.sampleRate, 8000);
      expect(out.channels, 2);
      expect(out.chunkFrames, 4);
      expect(out.device, 'hw:0,0');
      expect(fake.lastFormat, 2); // SND_PCM_FORMAT_S16_LE
      expect(fake.lastAccess, 3); // SND_PCM_ACCESS_RW_INTERLEAVED
      expect(fake.lastChannels, 2);
      expect(fake.lastRate, 8000);
      expect(fake.lastSoftResample, 0);
      expect(fake.lastLatencyUs, 100000);
      expect(fake.lastOpenNonBlock, 0); // playback handle is blocking
      expect(fake.events.first, 'open:hw:0,0:blocking');

      // 10 frames => chunks of 4, 4, 2 frames (stereo => 2 samples/frame).
      final samples = Int16List.fromList(
          List<int>.generate(20, (i) => (i * 137 - 1000).clamp(-32768, 32767)));
      final written = await out.write(samples);
      expect(written, 10);
      expect(fake.writeFrameCounts, <int>[4, 4, 2]);
      expect(out.state, AlsaOutputState.open);
      final combined = <int>[];
      for (final chunk in fake.writtenChunks) {
        combined.addAll(chunk);
      }
      expect(combined, _leInt16Bytes(samples));
      expect(_decodeLeInt16(combined), samples);

      await out.drain();
      expect(fake.events.where((e) => e == 'drain').length, 1);
      expect(out.state, AlsaOutputState.open);

      await out.close();
      expect(out.state, AlsaOutputState.closed);
      expect(out.isOpen, isFalse);
      expect(fake.events.where((e) => e.startsWith('close:')).length, 1);
      expect(fake.events, contains('drop'));
      final eventsAtClose = fake.events.length;
      await out.close(); // idempotent
      expect(fake.events.length, eventsAtClose);
      await expectLater(out.write(Int16List(4)), throwsStateError);

      // Reopen after close resets the state and gets a fresh handle.
      await out.open(AlsaPcmFormat.s16Le, 8000, 1, chunkFrames: 2);
      expect(out.state, AlsaOutputState.open);
      await out.close();
      expect(out.state, AlsaOutputState.closed);
    });

    test('rejects invalid open arguments and double open', () async {
      final fake = _FakeAlsaBindings();
      final out = _outputWith(fake);
      await expectLater(
          out.open(AlsaPcmFormat.s16Le, 0, 2), throwsArgumentError);
      await expectLater(
          out.open(AlsaPcmFormat.s16Le, 8000, 0), throwsArgumentError);
      await expectLater(
          out.open(AlsaPcmFormat.s16Le, 8000, 2, latencyUs: 0),
          throwsArgumentError);
      await expectLater(
          out.open(AlsaPcmFormat.s16Le, 8000, 2, chunkFrames: 0),
          throwsArgumentError);

      await out.open(AlsaPcmFormat.s16Le, 8000, 2);
      await expectLater(
          out.open(AlsaPcmFormat.s16Le, 8000, 2), throwsStateError);
      await out.close();
    });

    test('open failure cleans up handle and maps snd_strerror', () async {
      final openFail = _FakeAlsaBindings()
        ..openFn = ((handleOut, device, nonBlock) => -5);
      final out1 = _outputWith(openFail);
      await expectLater(
        out1.open(AlsaPcmFormat.s16Le, 48000, 2, device: 'hw:9,0'),
        throwsA(isA<AlsaException>()
            .having((e) => e.operation, 'operation', 'snd_pcm_open')
            .having((e) => e.code, 'code', -5)
            .having((e) => e.message, 'message', 'Input/output error')
            .having((e) => e.device, 'device', 'hw:9,0')),
      );
      expect(out1.state, AlsaOutputState.closed);
      expect(out1.lastError?.code, -5);
      expect(openFail.events.where((e) => e.startsWith('close:')), isEmpty);

      final paramsFail = _FakeAlsaBindings()
        ..setParamsFn = ((handle, format, access, channels, rate, sr, lat) =>
            -22);
      final out2 = _outputWith(paramsFail);
      await expectLater(
        out2.open(AlsaPcmFormat.s16Le, 48000, 2),
        throwsA(isA<AlsaException>()
            .having((e) => e.operation, 'operation', 'snd_pcm_set_params')
            .having((e) => e.code, 'code', -22)
            .having((e) => e.message, 'message', 'Invalid argument')),
      );
      expect(out2.state, AlsaOutputState.closed);
      expect(out2.isOpen, isFalse);
      expect(paramsFail.events.where((e) => e.startsWith('close:')).length, 1);
    });

    test('template headers are not required and format constants match ALSA',
        () {
      expect(AlsaPcmFormat.s16Le.alsaFormat, 2);
      expect(AlsaPcmFormat.s16Le.bytesPerSample, 2);
      expect(AlsaPcmFormat.float32Le.alsaFormat, 14);
      expect(AlsaPcmFormat.float32Le.bytesPerSample, 4);
      expect(alsaAccessRwInterleaved, 3);
      expect(alsaStreamPlayback, 0);
      expect(alsaModeNonBlock, 1);
    });
  });

  group('PCM conversion and writeBuffer streaming', () {
    test('writeBuffer converts planar float to interleaved S16_LE with clamp',
        () async {
      final fake = _FakeAlsaBindings();
      final out = _outputWith(fake);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1, chunkFrames: 2);
      final buffer = PcmBuffer.fromPlanar(<Float32List>[
        Float32List.fromList(<double>[0.5, -0.5, 2.0, double.nan, 0.0]),
      ], 8000);
      final frames = await out.writeBuffer(buffer);
      expect(frames, 5);
      expect(fake.writeFrameCounts, <int>[2, 2, 1]);
      final bytes = fake.writtenChunks.expand((c) => c).toList();
      expect(_decodeLeInt16(bytes), <int>[16384, -16384, 32767, 0, 0]);
      await out.close();
    });

    test('writeBuffer resamples and remixes to the opened device format',
        () async {
      final fake = _FakeAlsaBindings();
      final out = _outputWith(fake);
      await out.open(AlsaPcmFormat.float32Le, 16000, 1, chunkFrames: 256);
      // 0.5 seconds of stereo 8 kHz constant 0.25 -> mono 16 kHz (8000 frames).
      final frames8k = 4000;
      final buffer = PcmBuffer.fromPlanar(<Float32List>[
        Float32List(frames8k)..fillRange(0, frames8k, 0.25),
        Float32List(frames8k)..fillRange(0, frames8k, 0.25),
      ], 8000);
      final written = await out.writeBuffer(buffer);
      expect(written, 8000);
      final bytes = fake.writtenChunks.expand((c) => c).toList();
      final floats = _decodeLeFloat32(bytes);
      expect(floats.length, 8000);
      expect(floats.first, closeTo(0.25, 1e-6));
      expect(floats[4000], closeTo(0.25, 1e-6));
      expect(floats.last, closeTo(0.25, 1e-6));
      await out.close();
    });

    test('writeFloat32 writes little-endian float32 and rejects format mismatch',
        () async {
      final fake = _FakeAlsaBindings();
      final out = _outputWith(fake);
      await out.open(AlsaPcmFormat.float32Le, 8000, 1, chunkFrames: 3);
      final values = Float32List.fromList(<double>[-1.0, 0.0, 0.5, 0.25]);
      final n = await out.writeFloat32(values);
      expect(n, 4);
      expect(fake.writeFrameCounts, <int>[3, 1]);
      final decoded = _decodeLeFloat32(fake.writtenChunks.expand((c) => c).toList());
      expect(decoded, values);

      await expectLater(out.write(Int16List(2)), throwsArgumentError);
      await expectLater(out.write(Uint8List(4)), throwsArgumentError);
      await out.close();

      // Odd interleaved length is rejected for stereo.
      final fake2 = _FakeAlsaBindings();
      final out2 = _outputWith(fake2);
      await out2.open(AlsaPcmFormat.s16Le, 8000, 2);
      await expectLater(out2.writeInt16(Int16List(3)), throwsArgumentError);
      await out2.close();
    });
  });

  group('ALSA cancel', () {
    test('cancel drops/closes, marks cancelled and blocks writes until reopen',
        () async {
      final fake = _FakeAlsaBindings();
      final out = _outputWith(fake);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1);
      await out.cancel();
      expect(out.state, AlsaOutputState.cancelled);
      expect(out.isOpen, isFalse);
      expect(fake.events, contains('drop'));
      expect(fake.events.where((e) => e.startsWith('close:')).length, 1);
      await expectLater(out.writeInt16(Int16List(4)), throwsStateError);
      await out.drain(); // no-op after cancel
      await out.cancel(); // idempotent
      expect(fake.events.where((e) => e == 'drop').length, 1);
      await out.close();
      expect(out.state, AlsaOutputState.closed);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1);
      expect(out.state, AlsaOutputState.open);
      await out.close();
    });

    test('cancel from inside a chunk aborts the rest of the stream', () async {
      final fake = _FakeAlsaBindings();
      late AlsaAudioOutput out;
      fake.writeFn = (handle, buffer, frames) {
        final result = fake.recordWrite(buffer, frames);
        if (fake.writeFrameCounts.length == 1) {
          unawaited(out.cancel());
        }
        return result;
      };
      out = _outputWith(fake);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1, chunkFrames: 2);
      await expectLater(out.writeInt16(Int16List(8)), throwsStateError);
      expect(fake.writeFrameCounts, <int>[2]);
      expect(out.state, AlsaOutputState.cancelled);
    });

    test('cancel swallows drop/close errors and still releases handle',
        () async {
      final fake = _FakeAlsaBindings()
        ..dropFn = ((handle) => throw StateError('drop failed'))
        ..closeFn = ((handle) => throw StateError('close failed'));
      final out = _outputWith(fake);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1);
      await out.cancel();
      expect(out.state, AlsaOutputState.cancelled);
      expect(out.isOpen, isFalse);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1);
      expect(out.state, AlsaOutputState.open);
      await out.close();
    });
  });

  group('ALSA error recovery', () {
    test('write recovers from underrun via snd_pcm_recover and retries chunk',
        () async {
      final fake = _FakeAlsaBindings();
      var calls = 0;
      fake.writeFn = (handle, buffer, frames) {
        calls++;
        if (calls == 1) return -32; // -EPIPE
        return fake.recordWrite(buffer, frames);
      };
      final out = _outputWith(fake);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1, chunkFrames: 4);
      final input = Int16List.fromList(<int>[1, 2, 3, 4]);
      final written = await out.write(input);
      expect(written, 4);
      expect(calls, 2);
      expect(fake.recoverErrors, <int>[-32]);
      expect(fake.recoverSilent, <bool>[true]);
      expect(fake.writeFrameCounts, <int>[4]);
      expect(_decodeLeInt16(fake.writtenChunks.single), input);
      expect(out.state, AlsaOutputState.open);
      expect(fake.events, contains('recover:-32:1'));
      await out.close();
    });

    test('failed recovery marks failed and throws AlsaException with cause',
        () async {
      final fake = _FakeAlsaBindings()
        ..writeFn = ((handle, buffer, frames) => -32)
        ..recoverFn = ((handle, code, silent) => -5);
      final out = _outputWith(fake);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1, chunkFrames: 4);
      await expectLater(
        out.writeInt16(Int16List(4)),
        throwsA(isA<AlsaException>()
            .having((e) => e.operation, 'operation', 'snd_pcm_writei')
            .having((e) => e.code, 'code', -32)
            .having((e) => e.recoveryCode, 'recoveryCode', -5)
            .having((e) => e.message, 'message', 'Broken pipe')
            .having((e) => e.recoveryMessage, 'recoveryMessage',
                'Input/output error')),
      );
      expect(out.state, AlsaOutputState.failed);
      expect(out.lastError?.recoveryCode, -5);
      await expectLater(out.writeInt16(Int16List(4)), throwsStateError);
      await expectLater(out.drain(), throwsStateError);
      await out.close();
      expect(out.state, AlsaOutputState.closed);
      expect(out.lastError?.toJson()['code'], -32);
    });

    test('recovery retries are bounded for persistent underruns', () async {
      final fake = _FakeAlsaBindings()
        ..writeFn = ((handle, buffer, frames) => -32)
        ..recoverFn = ((handle, code, silent) => 0);
      final out = _outputWith(fake, maxRecoveries: 2);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1, chunkFrames: 4);
      await expectLater(
        out.writeInt16(Int16List(4)),
        throwsA(isA<AlsaException>()
            .having((e) => e.operation, 'operation', 'snd_pcm_writei')
            .having((e) => e.message, 'message', contains('gave up'))),
      );
      expect(fake.recoverErrors.length, 3);
      expect(out.state, AlsaOutputState.failed);
      await out.close();
    });

    test('partial writes advance the frame offset and complete', () async {
      final fake = _FakeAlsaBindings();
      fake.writeFn = (handle, buffer, frames) {
        final take = frames > 2 ? 2 : frames;
        final bytes = fake.readNativeBytes(buffer, take);
        fake.writtenChunks.add(bytes);
        fake.writeFrameCounts.add(take);
        return take;
      };
      final out = _outputWith(fake);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1, chunkFrames: 4);
      final input = Int16List.fromList(<int>[10, 20, 30, 40, 50]);
      final written = await out.write(input);
      expect(written, 5);
      expect(fake.writeFrameCounts, <int>[2, 2, 1]);
      final combined = fake.writtenChunks.expand((c) => c).toList();
      expect(_decodeLeInt16(combined), input);
      await out.close();
    });

    test('persistent zero-frame writes fail instead of spinning', () async {
      final fake = _FakeAlsaBindings()
        ..writeFn = ((handle, buffer, frames) => 0);
      final out = _outputWith(fake);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1, chunkFrames: 4);
      await expectLater(
        out.writeInt16(Int16List(4)),
        throwsA(isA<AlsaException>()
            .having((e) => e.message, 'message', contains('0 frames'))),
      );
      expect(out.state, AlsaOutputState.failed);
      await out.close();
    });

    test('drain recovers once, prepare succeeds, availUpdate exposes frames',
        () async {
      final fake = _FakeAlsaBindings();
      var drainCalls = 0;
      fake.drainFn = (handle) {
        drainCalls++;
        return drainCalls == 1 ? -32 : 0;
      };
      final out = _outputWith(fake);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1);
      await out.prepare();
      expect(fake.events, contains('prepare'));
      expect(out.availableFrames(), 128);
      await out.drain();
      expect(drainCalls, 2);
      expect(fake.recoverErrors, <int>[-32]);
      expect(out.state, AlsaOutputState.open);
      await out.close();
    });

    test('close attempts cleanup and throws snd_pcm_close error', () async {
      final fake = _FakeAlsaBindings()..closeFn = ((handle) => -5);
      final out = _outputWith(fake);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1);
      await expectLater(
        out.close(),
        throwsA(isA<AlsaException>()
            .having((e) => e.operation, 'operation', 'snd_pcm_close')
            .having((e) => e.code, 'code', -5)),
      );
      expect(out.state, AlsaOutputState.closed);
      expect(out.isOpen, isFalse);
      final count = fake.events.length;
      await out.close();
      expect(fake.events.length, count);
    });

    test('recover helper returns false on closed/cancelled/failed recovery',
        () async {
      final fake = _FakeAlsaBindings()
        ..recoverFn = ((handle, code, silent) => -5);
      final out = _outputWith(fake);
      expect(out.recover(-32), isFalse);
      await out.open(AlsaPcmFormat.s16Le, 8000, 1);
      expect(out.recover(-32), isFalse);
      expect(out.state, AlsaOutputState.failed);
      await out.cancel();
      expect(out.recover(-32), isFalse);
    });
  });

  group('ALSA playBuffer integration', () {
    test('playBuffer completes, writes, drains and closes', () async {
      final fake = _FakeAlsaBindings();
      final out = _outputWith(fake);
      final buffer = PcmBuffer.fromPlanar(<Float32List>[
        Float32List.fromList(<double>[0.25, -0.25, 0.5, 0.0]),
      ], 8000);
      final result = await out.playBuffer(buffer, chunkFrames: 2);
      expect(result.status, PlaybackStatus.completed);
      expect(result.exitCode, 0);
      expect(result.isSuccess, isTrue);
      expect(result.message, contains('ALSA wrote 4 frames'));
      expect(fake.writeFrameCounts, <int>[2, 2]);
      expect(fake.events, contains('drain'));
      expect(fake.events.where((e) => e.startsWith('close:')).length, 1);
      expect(out.state, AlsaOutputState.closed);
      final decoded =
          _decodeLeInt16(fake.writtenChunks.expand((c) => c).toList());
      expect(decoded[0], 8192);
      expect(decoded[1], -8192);
      expect(decoded[2], 16384);
    });

    test('playBuffer maps device failure to failed, missing lib to unavailable',
        () async {
      final fake = _FakeAlsaBindings()
        ..openFn = ((handleOut, device, nonBlock) => -5);
      final failed = await _outputWith(fake).playBuffer(
          PcmBuffer.silence(channels: 1, frames: 10, sampleRate: 8000));
      expect(failed.status, PlaybackStatus.failed);
      expect(failed.isFailure, isTrue);
      expect(failed.message, contains('AlsaException'));
      expect(failed.message, contains('Input/output error'));

      final missing = AlsaAudioOutput(bindingsLoader: () {
        throw const AudioBackendUnavailable(
            backend: 'alsa', reason: 'libasound not available');
      });
      final unavailable = await missing.playBuffer(
          PcmBuffer.silence(channels: 1, frames: 10, sampleRate: 8000));
      expect(unavailable.status, PlaybackStatus.unavailable);
      expect(unavailable.isUnavailable, isTrue);
      expect(unavailable.message, contains('libasound not available'));
    });
  });

  group('Combined native backend probe', () {
    Future<ProcessResult> Function(String, List<String>) fakeRunner(
      Map<String, ProcessResult> responses, {
      List<String>? calls,
    }) {
      return (String exe, List<String> args) async {
        final cmd = '$exe ${args.join(' ')}';
        calls?.add(cmd);
        final response = responses[cmd];
        if (response == null) {
          throw ProcessException(exe, args, 'No such file or directory');
        }
        return response;
      };
    }

    test('reports ALSA/Pulse/PipeWire/FFmpeg and selects ALSA when usable',
        () async {
      final calls = <String>[];
      final fake = _FakeAlsaBindings()..hints = ['default', 'hw:0,0'];
      final alsa = _outputWith(fake);
      final runner = fakeRunner(<String, ProcessResult>{
        'pactl info': ProcessResult(
            0,
            0,
            'Server String: unix:/run/user/1000/pulse/native\n'
                'Default Sink: alsa_output.pci-0000_00_1f.3.analog-stereo\n',
            ''),
        'pw-cli info': ProcessResult(0, 1, '', 'pipewire not running'),
        'ffmpeg -version': ProcessResult(0, 0, 'ffmpeg version 6.1\n', ''),
        'ffplay -version': ProcessResult(0, 0, 'ffplay version 6.1\n', ''),
      }, calls: calls);
      final probe =
          await probeNativeAudioBackends(alsa: alsa, processRunner: runner);
      expect(probe.alsa.backend, 'alsa');
      expect(probe.alsa.available, isTrue);
      expect(probe.alsa.directPlayback, isTrue);
      expect(probe.pulse.backend, 'pulse');
      expect(probe.pulse.available, isTrue);
      expect(probe.pulse.directPlayback, isFalse);
      expect(probe.pulse.devices,
          <String>['alsa_output.pci-0000_00_1f.3.analog-stereo']);
      expect(probe.pulse.reason, contains('not implemented'));
      expect(probe.pipewire.backend, 'pipewire');
      expect(probe.pipewire.available, isFalse);
      expect(probe.pipewire.reason, contains('exited with code 1'));
      expect(probe.ffmpeg.canPlay, isTrue);
      expect(probe.ffmpeg.canTranscode, isTrue);
      expect(probe.selectedBackend, 'alsa');
      expect(probe.canPlayRealTime, isTrue);
      expect(probe.hasDirectNativeOutput, isTrue);
      expect(probe.combinedFfmpegProbe.canPlayNative, isTrue);
      expect(probe.combinedFfmpegProbe.canPlay, isTrue);
      expect(probe.combinedFfmpegProbe.deviceAvailabilityNote,
          contains('alsa opened a playback device directly'));
      final json = probe.toJson();
      expect(json['selectedBackend'], 'alsa');
      expect(json['alsa'], isA<Map>());
      expect(json['pulse'], isA<Map>());
      expect(json['pipewire'], isA<Map>());
      expect(json['ffmpeg'], isA<Map>());
      expect(calls, containsAll(<String>[
        'pactl info',
        'pw-cli info',
        'ffmpeg -version',
        'ffplay -version',
      ]));
      await alsa.close();
    });

    test('falls back to ffmpeg then wav when native backends are missing',
        () async {
      final fake = _FakeAlsaBindings()
        ..openFn = ((handleOut, device, nonBlock) => -13);
      final alsa = _outputWith(fake);
      final runner = fakeRunner(<String, ProcessResult>{
        'ffmpeg -version': ProcessResult(0, 0, 'ffmpeg version 6.1\n', ''),
        'ffplay -version': ProcessResult(0, 0, 'ffplay version 6.1\n', ''),
      });
      final fallbackFfmpeg = await probeNativeAudioBackends(
        alsa: alsa,
        processRunner: runner,
        pulseExecutable: 'missing_pactl',
        pipeWireExecutable: 'missing_pw_cli',
      );
      expect(fallbackFfmpeg.alsa.available, isFalse);
      expect(fallbackFfmpeg.alsa.reason, contains('Permission denied'));
      expect(fallbackFfmpeg.pulse.available, isFalse);
      expect(fallbackFfmpeg.pulse.reason, contains('could not start'));
      expect(fallbackFfmpeg.pipewire.available, isFalse);
      expect(fallbackFfmpeg.pipewire.reason, contains('could not start'));
      expect(fallbackFfmpeg.ffmpeg.canPlay, isTrue);
      expect(fallbackFfmpeg.selectedBackend, 'ffmpeg');
      expect(fallbackFfmpeg.hasDirectNativeOutput, isFalse);
      expect(fallbackFfmpeg.combinedFfmpegProbe.canPlayNative, isFalse);
      expect(fallbackFfmpeg.combinedFfmpegProbe.canPlay, isTrue);
      expect(fallbackFfmpeg.combinedFfmpegProbe.deviceAvailabilityNote,
          contains('ffplay found'));

      // All tools missing and ALSA unavailable => wav fallback.
      final noToolsRunner = fakeRunner(<String, ProcessResult>{});
      final wavOnly = await probeNativeAudioBackends(
        alsa: _outputWith(_FakeAlsaBindings()
          ..openFn = ((handleOut, device, nonBlock) => -2)),
        processRunner: noToolsRunner,
      );
      expect(wavOnly.selectedBackend, 'wav');
      expect(wavOnly.canPlayRealTime, isFalse);
      expect(wavOnly.ffmpeg.canPlay, isFalse);
      expect(wavOnly.combinedFfmpegProbe.deviceAvailabilityNote,
          contains('No real-time audio playback backend'));
      expect(wavOnly.combinedFfmpegProbe.deviceAvailabilityNote,
          contains('snd_pcm_open'));
      expect(wavOnly.combinedFfmpegProbe.toJson()['native'], isA<Map>());
      await alsa.close();
    });

    test('process probes time out gracefully', () async {
      final never = Completer<ProcessResult>();
      Future<ProcessResult> runner(String exe, List<String> args) => never.future;
      final probe = await probeNativeAudioBackends(
        alsa: _outputWith(_FakeAlsaBindings()
          ..openFn = ((handleOut, device, nonBlock) => -2)),
        processRunner: runner,
        processTimeout: const Duration(milliseconds: 25),
      );
      expect(probe.pulse.available, isFalse);
      expect(probe.pipewire.available, isFalse);
      expect(probe.pipewire.reason, contains('timed out'));
      expect(probe.ffmpeg.ffmpeg.available, isFalse);
      expect(probe.ffmpeg.ffmpeg.error, contains('timed out'));
      expect(probe.selectedBackend, 'wav');
    });
  });

  group('WebAudio bridge native playback wiring', () {
    test('controller uses ALSA for play=true and reports native probe',
        () async {
      final fake = _FakeAlsaBindings();
      final alsa = _outputWith(fake);
      final controller = WebAudioBridgeController(
        nativeAudioOutput: alsa,
        audioOutput: FfmpegAudioOutput(
          ffmpegExecutable: '/nonexistent/ffmpeg_xyz',
          ffplayExecutable: '/nonexistent/ffplay_xyz',
        ),
      );
      final result = await controller.submitJob(<String, dynamic>{
        'jobId': 'native-play',
        'frames': 800,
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
      });
      expect(result.ok, isTrue, reason: result.error);
      expect(result.playback, isNotNull);
      expect(result.playback!.status, PlaybackStatus.completed);
      expect(result.playback!.message, contains('ALSA wrote 800 frames'));
      expect(fake.writeFrameCounts.fold<int>(0, (a, b) => a + b), 800);
      expect(alsa.state, AlsaOutputState.closed);
      expect(fake.events, contains('drain'));

      final probe = await controller.probeAudioBackend();
      expect(probe['selectedBackend'], 'alsa');
      expect(probe['alsa'], isA<Map>());
      expect(probe['ffmpeg'], isA<Map>());
      await controller.dispose();
    });

    test('controller falls back to ffplay when ALSA open fails', () async {
      final fake = _FakeAlsaBindings()
        ..openFn = ((handleOut, device, nonBlock) => -5);
      final alsa = _outputWith(fake);
      final controller = WebAudioBridgeController(
        nativeAudioOutput: alsa,
        audioOutput: FfmpegAudioOutput(
          ffplayExecutable: '/nonexistent/ffplay_xyz',
        ),
      );
      final result = await controller.submitJob(<String, dynamic>{
        'jobId': 'fallback-play',
        'frames': 200,
        'sampleRate': 8000,
        'channelCount': 1,
        'play': true,
        'operations': <Map<String, dynamic>>[
          {
            'type': 'createNode',
            'id': 'osc',
            'nodeType': 'oscillator',
            'frequency': 440,
          },
          {'type': 'connect', 'source': 'osc', 'destination': 'destination'},
          {'type': 'start', 'node': 'osc', 'when': 0},
        ],
      });
      expect(result.ok, isTrue, reason: result.error);
      expect(result.playback, isNotNull);
      expect(result.playback!.status, PlaybackStatus.unavailable);
      expect(result.playback!.message, contains('ALSA:'));
      expect(result.playback!.message, contains('ffplay unavailable'));
      expect(alsa.state, AlsaOutputState.closed);
      await controller.dispose();
    });
  });

  group('Live ALSA probe (guarded)', () {
    test('real libasound probe is honest and never throws', () async {
      if (Platform.environment['WEBAUDIO_SKIP_LIVE_PROBE'] == '1') return;
      final out = AlsaAudioOutput();
      final AudioDeviceCapability cap;
      try {
        cap = await out.probe();
      } catch (e) {
        fail('AlsaAudioOutput.probe() threw on live host: $e');
      }
      expect(cap.backend, 'alsa');
      expect(cap.reason, isNotEmpty);
      expect(cap.devices, isA<List<String>>());
      expect(cap.devices, isNot(contains('null')));
      if (cap.available) {
        expect(cap.directPlayback, isTrue);
        expect(cap.reason, contains('snd_pcm_open("default") succeeded'));
      } else {
        expect(cap.directPlayback, isFalse);
        expect(cap.reason, contains('libasound'));
      }
    });
  });
}
