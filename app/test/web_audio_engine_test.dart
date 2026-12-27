import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/audio/audio_graph.dart';
import 'package:rust_browser/audio/audio_output.dart';
import 'package:rust_browser/audio/pcm.dart';
import 'package:rust_browser/audio/web_audio_bridge.dart';

Float32List _sine({
  required int frames,
  required int sampleRate,
  double frequency = 440.0,
  double amplitude = 1.0,
}) {
  final out = Float32List(frames);
  for (var i = 0; i < frames; i++) {
    out[i] =
        amplitude * math.sin(2.0 * math.pi * frequency * i / sampleRate);
  }
  return out;
}

double _rms(Float32List samples, {int start = 0, int? end}) {
  final e = end ?? samples.length;
  var sum = 0.0;
  for (var i = start; i < e; i++) {
    sum += samples[i] * samples[i];
  }
  return math.sqrt(sum / (e - start));
}

double _peak(Float32List samples) {
  var p = 0.0;
  for (final v in samples) {
    final a = v.abs();
    if (a > p) p = a;
  }
  return p;
}

int _argMax(Float32List values) {
  var best = 0;
  for (var i = 1; i < values.length; i++) {
    if (values[i] > values[best]) best = i;
  }
  return best;
}

void main() {
  group('PCM/WAV', () {
    test('pcm16 WAV roundtrip preserves samples within quantization error', () {
      const sr = 8000;
      final frames = 200;
      final left = _sine(frames: frames, sampleRate: sr, frequency: 1000);
      final right = Float32List.fromList(left);
      for (var i = 0; i < frames; i++) {
        right[i] *= 0.5;
      }
      final buffer = PcmBuffer.fromPlanar([left, right], sr);
      final wav = encodeWav(buffer, format: WavSampleFormat.pcm16);
      expect(wav.length, 44 + frames * 2 * 2);
      final info = readWavInfo(wav);
      expect(info.formatTag, 1);
      expect(info.channels, 2);
      expect(info.sampleRate, sr);
      expect(info.bitsPerSample, 16);
      expect(info.frames, frames);
      expect(info.durationSeconds, closeTo(frames / sr, 1e-9));

      final decoded = decodeWav(wav);
      expect(decoded.channelCount, 2);
      expect(decoded.frameCount, frames);
      expect(decoded.sampleRate, sr);
      for (var c = 0; c < 2; c++) {
        for (var i = 0; i < frames; i++) {
          expect(decoded.channel(c)[i], closeTo(buffer.channel(c)[i], 1 / 32768 + 1e-6));
        }
      }
    });

    test('pcm24, pcm32 and float32 WAV formats roundtrip', () {
      final buffer = PcmBuffer.fromPlanar([
        Float32List.fromList([0.0, 0.25, -0.5, 0.999]),
        Float32List.fromList([-0.1, 0.9, -0.75, 0.0]),
      ], 48000);
      for (final format in [
        WavSampleFormat.pcm24,
        WavSampleFormat.pcm32,
        WavSampleFormat.float32,
      ]) {
        final wav = encodeWav(buffer, format: format);
        final info = readWavInfo(wav);
        expect(info.bitsPerSample, format.bitsPerSample);
        expect(info.isFloat, format.isFloat);
        final decoded = decodeWav(wav);
        final tolerance = format == WavSampleFormat.pcm24
            ? 1 / 8388608 + 1e-7
            : 1e-6;
        for (var c = 0; c < 2; c++) {
          for (var i = 0; i < 4; i++) {
            expect(decoded.channel(c)[i],
                closeTo(buffer.channel(c)[i], tolerance));
          }
        }
      }
    });

    test('parseWavSampleFormat accepts aliases and rejects unknown', () {
      expect(parseWavSampleFormat('s16'), WavSampleFormat.pcm16);
      expect(parseWavSampleFormat('F32LE'), WavSampleFormat.float32);
      expect(parseWavSampleFormat(null), WavSampleFormat.pcm16);
      expect(() => parseWavSampleFormat('mp3'), throwsArgumentError);
    });

    test('malformed WAV throws FormatException', () {
      expect(() => decodeWav(Uint8List.fromList([1, 2, 3])),
          throwsFormatException);
      final bad = Uint8List(20)..setAll(0, 'RIFF'.codeUnits);
      expect(() => decodeWav(bad), throwsFormatException);
    });

    test('PcmBuffer remix and resample basics', () {
      final stereo = PcmBuffer.fromPlanar([
        Float32List.fromList([1.0, 0.0]),
        Float32List.fromList([0.0, 1.0]),
      ], 1000);
      final mono = stereo.mixToMono();
      expect(mono.channel(0)[0], closeTo(0.5, 1e-7));
      expect(mono.channel(0)[1], closeTo(0.5, 1e-7));
      final doubled = stereo.resample(2000);
      expect(doubled.frameCount, 4);
    });
  });

  group('Audio graph basics', () {
    test('oscillator sine through gain renders expected amplitude', () async {
      const sr = 44100;
      final ctx = AudioContext(sampleRate: sr);
      await ctx.resume();
      expect(ctx.state, AudioContextState.running);

      final osc = ctx.createOscillator();
      final gain = ctx.createGain();
      osc.frequency.value = 440;
      gain.gain.value = 0.5;
      osc.connect(gain);
      gain.connect(ctx.destination);
      osc.start(0);

      final out = renderOffline(ctx, 4410);
      expect(out.channelCount, 2);
      expect(out.frameCount, 4410);
      expect(out.sampleRate, sr);
      // Skip the first fraction of a cycle for a stable RMS reading.
      final left = out.channel(0);
      final peak = _peak(left);
      expect(peak, closeTo(0.5, 0.02));
      expect(_rms(left, start: 100), closeTo(0.5 / math.sqrt(2), 0.03));
      expect(out.channel(1)[100], closeTo(left[100], 1e-6));

      // Frequency check through zero crossings of the 440 Hz sine.
      final crossings = <int>[];
      for (var i = 1; i < 4410; i++) {
        if (left[i - 1] <= 0 && left[i] > 0) crossings.add(i);
      }
      expect(crossings.length, greaterThanOrEqualTo(1));
      if (crossings.length >= 2) {
        final period = crossings[1] - crossings[0];
        expect(period, closeTo(sr / 440, 1.0));
      }
    });

    test('oscillator waveforms have expected shape and stop scheduling', () {
      const sr = 1000;
      for (final type in ['sine', 'square', 'sawtooth', 'triangle']) {
        final ctx = AudioContext(sampleRate: sr, channelCount: 1);
        final osc = ctx.createOscillator();
        osc.type = type;
        osc.frequency.value = 10; // period 100 samples
        osc.connect(ctx.destination);
        osc.start(0);
        final out = renderOffline(ctx, 400);
        final ch = out.channel(0);
        expect(_peak(ch), closeTo(1.0, 0.02), reason: type);

        // Second render is deterministic (node state reset).
        final out2 = renderOffline(ctx, 400);
        expect(out2.channel(0)[50], closeTo(ch[50], 1e-6), reason: type);
      }

      // Start/stop scheduling.
      final ctx = AudioContext(sampleRate: sr, channelCount: 1);
      final osc = ctx.createOscillator();
      osc.type = 'square';
      osc.frequency.value = 10;
      osc.connect(ctx.destination);
      osc.start(0.05); // 50 frames at 1000 Hz
      osc.stop(0.15); // 150 frames
      final out = renderOffline(ctx, 300).channel(0);
      expect(out[10], 0.0);
      expect(out[60].abs(), closeTo(1.0, 1e-9));
      expect(out[140].abs(), closeTo(1.0, 1e-9));
      expect(out[160], 0.0);
      expect(() => osc.start(), throwsStateError);
      expect(() => osc.type = 'noise', throwsArgumentError);
    });

    test('stereo panner routes mono input left/right/center', () {
      const sr = 1000;
      Float32List panRender(double pan, {int frames = 100}) {
        final ctx = AudioContext(sampleRate: sr);
        final osc = ctx.createOscillator();
        osc.type = 'square';
        osc.frequency.value = 5;
        final panner = ctx.createStereoPanner();
        panner.pan.value = pan;
        osc.connect(panner);
        panner.connect(ctx.destination);
        osc.start(0);
        return renderOffline(ctx, frames).toInterleavedFloat32();
      }

      final left = panRender(-1.0);
      expect(left[20].abs(), closeTo(1.0, 1e-6)); // L
      expect(left[21].abs(), closeTo(0.0, 1e-6)); // R

      final right = panRender(1.0);
      expect(right[20].abs(), closeTo(0.0, 1e-6));
      expect(right[21].abs(), closeTo(1.0, 1e-6));

      final center = panRender(0.0);
      expect(center[20].abs(), closeTo(math.sqrt1_2, 1e-4));
      expect(center[21].abs(), closeTo(math.sqrt1_2, 1e-4));

      // Automated pan ramp: left at t=0 to right at t=0.05.
      final ctx = AudioContext(sampleRate: sr);
      final osc = ctx.createOscillator();
      osc.type = 'square';
      osc.frequency.value = 5;
      final panner = ctx.createStereoPanner();
      panner.pan.setValueAtTime(-1.0, 0.0);
      panner.pan.linearRampToValueAtTime(1.0, 0.05);
      osc.connect(panner);
      panner.connect(ctx.destination);
      osc.start(0);
      final out = renderOffline(ctx, 100);
      expect(out.channel(0)[0].abs(), closeTo(1.0, 1e-6));
      expect(out.channel(1)[0].abs(), closeTo(0.0, 1e-6));
      expect(out.channel(0)[70].abs(), lessThan(0.05));
      expect(out.channel(1)[70].abs(), greaterThan(0.99));
    });

    test('delay line delays by configured time', () {
      const sr = 1000;
      final ctx = AudioContext(sampleRate: sr, channelCount: 1);
      final src = ctx.createConstantSource();
      src.offset.value = 1.0;
      final delay = ctx.createDelay(0.05);
      delay.delayTime.value = 0.01; // 10 frames
      src.connect(delay);
      delay.connect(ctx.destination);
      src.start(0);
      final out = renderOffline(ctx, 40, clip: false).channel(0);
      for (var i = 0; i < 10; i++) {
        expect(out[i], closeTo(0.0, 1e-9), reason: 'frame $i');
      }
      for (var i = 10; i < 40; i++) {
        expect(out[i], closeTo(1.0, 1e-9), reason: 'frame $i');
      }
    });

    test('biquad lowpass/highpass/bandpass/peaking filter behavior', () {
      const sr = 44100;
      const frames = 44100;

      double rmsFor(String type, double freq, double cutoff, double q,
          [double gain = 0]) {
        final ctx = AudioContext(sampleRate: sr, channelCount: 1);
        final osc = ctx.createOscillator();
        osc.type = 'sine';
        osc.frequency.value = freq;
        final filter = ctx.createBiquadFilter();
        filter.type = type;
        filter.frequency.value = cutoff;
        filter.q.value = q;
        filter.gain.value = gain;
        osc.connect(filter);
        filter.connect(ctx.destination);
        osc.start(0);
        final out = renderOffline(ctx, frames, clip: false).channel(0);
        // Skip the filter transient.
        return _rms(out, start: 4410);
      }

      final lowpassPass = rmsFor('lowpass', 500, 2000, 0.707);
      final lowpassStop = rmsFor('lowpass', 8000, 2000, 0.707);
      expect(lowpassPass, greaterThan(0.5));
      expect(lowpassStop, lessThan(0.1));
      expect(lowpassPass, greaterThan(lowpassStop * 5));

      final highpassPass = rmsFor('highpass', 8000, 2000, 0.707);
      final highpassStop = rmsFor('highpass', 500, 2000, 0.707);
      expect(highpassPass, greaterThan(0.5));
      expect(highpassStop, lessThan(0.1));

      final bandpassIn = rmsFor('bandpass', 2000, 2000, 4.0);
      final bandpassOut = rmsFor('bandpass', 500, 2000, 4.0);
      expect(bandpassIn, greaterThan(bandpassOut * 4));

      final peakBoost = rmsFor('peaking', 2000, 2000, 2.0, 12.0);
      final peakCut = rmsFor('peaking', 2000, 2000, 2.0, -12.0);
      expect(peakBoost, greaterThan(peakCut * 2));

      expect(() {
        final ctx = AudioContext();
        ctx.createBiquadFilter().type = 'bogus';
      }, throwsArgumentError);
    });

    test('channel splitter/merger routes and swaps channels', () {
      const sr = 1000;
      final ctx = AudioContext(sampleRate: sr);
      final c0 = ctx.createConstantSource()..offset.value = 0.25;
      final c1 = ctx.createConstantSource()..offset.value = 0.75;
      final merger = ctx.createChannelMerger(2);
      c0.connect(merger, input: 0);
      c1.connect(merger, input: 1);

      final splitter = ctx.createChannelSplitter(2);
      merger.connect(splitter);
      final swapped = ctx.createChannelMerger(2);
      splitter.connect(swapped, output: 1, input: 0);
      splitter.connect(swapped, output: 0, input: 1);
      swapped.connect(ctx.destination);
      c0.start(0);
      c1.start(0);

      final out = renderOffline(ctx, 20, clip: false);
      expect(out.channelCount, 2);
      expect(out.channel(0)[10], closeTo(0.75, 1e-6));
      expect(out.channel(1)[10], closeTo(0.25, 1e-6));
      expect(() => ctx.createChannelSplitter(0), throwsArgumentError);
      expect(() => ctx.createChannelMerger(33), throwsArgumentError);
    });

    test('waveshaper maps through curve and constant source schedules', () {
      const sr = 1000;
      final ctx = AudioContext(sampleRate: sr, channelCount: 1);
      final src = ctx.createConstantSource();
      src.offset.value = 0.5;
      final shaper = ctx.createWaveShaper();
      shaper.curve = Float32List.fromList([-1.0, 0.0, 1.0]);
      src.connect(shaper);
      shaper.connect(ctx.destination);
      src.start(0.0);
      src.stop(0.02);
      final out = renderOffline(ctx, 40, clip: false).channel(0);
      expect(out[5], closeTo(0.5, 1e-6));
      expect(out[25], closeTo(0.0, 1e-9));

      final inverted = ctx.createWaveShaper();
      inverted.curve = Float32List.fromList([1.0, 0.0, -1.0]);
      final ctx2 = AudioContext(sampleRate: sr, channelCount: 1);
      final src2 = ctx2.createConstantSource();
      src2.offset.value = 0.5;
      final shaper2 = ctx2.createWaveShaper();
      shaper2.curve = Float32List.fromList([1.0, 0.0, -1.0]);
      src2.connect(shaper2);
      shaper2.connect(ctx2.destination);
      src2.start(0);
      final out2 = renderOffline(ctx2, 10, clip: false).channel(0);
      expect(out2[5], closeTo(-0.5, 1e-6));
      expect(() => inverted.curve = Float32List(1), throwsArgumentError);
    });

    test('dynamics compressor attenuates loud signal', () {
      const sr = 44100;
      final ctx = AudioContext(sampleRate: sr, channelCount: 1);
      final src = ctx.createConstantSource();
      src.offset.value = 0.9;
      final comp = ctx.createDynamicsCompressor();
      comp.threshold.value = -24;
      comp.knee.value = 30;
      comp.ratio.value = 12;
      comp.attack.value = 0.003;
      comp.release.value = 0.25;
      src.connect(comp);
      comp.connect(ctx.destination);
      src.start(0);
      final out = renderOffline(ctx, 44100, clip: false).channel(0);
      final tailPeak = _peak(out.sublist(22050));
      expect(tailPeak, lessThan(0.3));
      expect(tailPeak, greaterThan(0.01));
      expect(comp.reduction, lessThan(-5.0));
    });
  });

  group('AudioParam automation', () {
    test('setValueAtTime + linear ramp is sample accurate', () {
      final p = AudioParam(defaultValue: 0.0)
        ..setValueAtTime(0.0, 0.0)
        ..linearRampToValueAtTime(1.0, 1.0);
      expect(p.valueAtTime(0.0), closeTo(0.0, 1e-9));
      expect(p.valueAtTime(0.25), closeTo(0.25, 1e-9));
      expect(p.valueAtTime(0.5), closeTo(0.5, 1e-9));
      expect(p.valueAtTime(1.0), closeTo(1.0, 1e-9));
      expect(p.valueAtTime(2.0), closeTo(1.0, 1e-9));
      expect(p.valueAtTime(-1.0), closeTo(0.0, 1e-9));
    });

    test('gain node linear ramp affects rendered samples', () {
      const sr = 1000;
      final ctx = AudioContext(sampleRate: sr, channelCount: 1);
      final src = ctx.createConstantSource();
      final gain = ctx.createGain();
      gain.gain.setValueAtTime(0.0, 0.0);
      gain.gain.linearRampToValueAtTime(1.0, 1.0);
      src.connect(gain);
      gain.connect(ctx.destination);
      src.start(0);
      final out = renderOffline(ctx, 1000, clip: false).channel(0);
      expect(out[0], closeTo(0.0, 1e-6));
      expect(out[250], closeTo(0.25, 0.002));
      expect(out[500], closeTo(0.5, 0.002));
      expect(out[999], closeTo(0.999, 0.002));
      for (var i = 601; i < 1000; i++) {
        expect(out[i], greaterThanOrEqualTo(out[i - 1] - 1e-9));
      }
    });

    test('exponential ramp interpolates geometrically', () {
      final p = AudioParam(defaultValue: 0.1)
        ..exponentialRampToValueAtTime(1.0, 1.0);
      expect(p.valueAtTime(0.0), closeTo(0.1, 1e-9));
      expect(p.valueAtTime(0.5), closeTo(math.sqrt(0.1), 1e-6));
      expect(p.valueAtTime(1.0), closeTo(1.0, 1e-9));

      // Same-sign negative ramp also works.
      final neg = AudioParam(defaultValue: -0.25)
        ..exponentialRampToValueAtTime(-1.0, 1.0);
      expect(neg.valueAtTime(0.5), closeTo(-0.5, 1e-6));

      // Zero target falls back to linear instead of NaN.
      final zero = AudioParam(defaultValue: 0.5)
        ..exponentialRampToValueAtTime(0.0, 1.0);
      expect(zero.valueAtTime(0.5), isNot(isNaN));
      expect(zero.valueAtTime(0.5), closeTo(0.25, 1e-9));
    });

    test('setTargetAtTime approaches target exponentially', () {
      const sr = 1000;
      final ctx = AudioContext(sampleRate: sr, channelCount: 1);
      final src = ctx.createConstantSource();
      final gain = ctx.createGain();
      gain.gain.value = 0.0;
      gain.gain.setTargetAtTime(1.0, 0.0, 0.1);
      src.connect(gain);
      gain.connect(ctx.destination);
      src.start(0);
      final out = renderOffline(ctx, 600, clip: false).channel(0);
      expect(out[0], closeTo(0.0, 1e-6));
      expect(out[100], closeTo(1.0 - math.exp(-1.0), 0.005));
      expect(out[300], closeTo(1.0 - math.exp(-3.0), 0.005));
      expect(out[599], greaterThan(0.99));
    });

    test('cancelScheduledValues removes future events and ramps', () {
      final p = AudioParam(defaultValue: 0.2)
        ..setValueAtTime(0.2, 0.0)
        ..setValueAtTime(0.9, 0.5)
        ..cancelScheduledValues(0.3);
      expect(p.valueAtTime(0.2), closeTo(0.2, 1e-9));
      expect(p.valueAtTime(0.6), closeTo(0.2, 1e-9));

      final ramp = AudioParam(defaultValue: 0.0)
        ..setValueAtTime(0.0, 0.0)
        ..linearRampToValueAtTime(1.0, 1.0)
        ..cancelScheduledValues(0.5);
      expect(ramp.valueAtTime(0.4), closeTo(0.0, 1e-9));
      expect(ramp.valueAtTime(0.75), closeTo(0.0, 1e-9));

      final held = AudioParam(defaultValue: 0.0)
        ..setValueAtTime(0.0, 0.0)
        ..linearRampToValueAtTime(1.0, 1.0)
        ..cancelAndHoldAtTime(0.5);
      expect(held.valueAtTime(0.25), closeTo(0.25, 1e-9));
      expect(held.valueAtTime(0.75), closeTo(0.5, 1e-9));
    });

    test('param clamps to min/max and ignores second concurrent event order', () {
      final p = AudioParam(
          defaultValue: 0.0, minValue: 0.0, maxValue: 1.0, value: 0.5);
      p.setValueAtTime(2.0, 0.0);
      expect(p.valueAtTime(0.0), 1.0);
      p.setValueAtTime(-3.0, 1.0);
      expect(p.valueAtTime(1.0), 0.0);
      expect(() => p.setTargetAtTime(1.0, 0.0, -1.0), throwsRangeError);
    });
  });

  group('Mixing, looping, clipping and guards', () {
    test('mixes multiple sources and clips to [-1, 1]', () {
      const sr = 1000;
      final ctx = AudioContext(sampleRate: sr, channelCount: 1);
      final a = ctx.createConstantSource()..offset.value = 0.3;
      final b = ctx.createConstantSource()..offset.value = 0.2;
      a.connect(ctx.destination);
      b.connect(ctx.destination);
      a.start(0);
      b.start(0);
      final mixed = renderOffline(ctx, 20, clip: false).channel(0);
      expect(mixed[5], closeTo(0.5, 1e-6));

      final loudA = ctx.createConstantSource()..offset.value = 1.0;
      final loudB = ctx.createConstantSource()..offset.value = 1.0;
      final ctx2 = AudioContext(sampleRate: sr, channelCount: 1);
      final l1 = ctx2.createConstantSource()..offset.value = 1.0;
      final l2 = ctx2.createConstantSource()..offset.value = 1.0;
      l1.connect(ctx2.destination);
      l2.connect(ctx2.destination);
      l1.start(0);
      l2.start(0);
      final clipped = renderOffline(ctx2, 20).channel(0);
      expect(clipped[5], 1.0);
      final unclipped = renderOffline(ctx2, 20, clip: false).channel(0);
      expect(unclipped[5], 2.0);
      expect(loudA.offset.value, 1.0);
      expect(loudB.offset.value, 1.0);
    });

    test('buffer source loops, respects rate/offset and stops', () {
      const sr = 1000;
      final buffer = PcmBuffer.fromPlanar([
        Float32List.fromList([0.1, 0.2, 0.3, 0.4]),
      ], sr, copy: true);

      final ctx = AudioContext(sampleRate: sr, channelCount: 1);
      final src = ctx.createBufferSource();
      src.buffer = buffer;
      src.loop = true;
      src.connect(ctx.destination);
      src.start(0);
      final out = renderOffline(ctx, 10, clip: false).channel(0);
      const expected = [0.1, 0.2, 0.3, 0.4, 0.1, 0.2, 0.3, 0.4, 0.1, 0.2];
      for (var i = 0; i < expected.length; i++) {
        expect(out[i], closeTo(expected[i], 1e-6), reason: 'frame $i');
      }

      // No loop: plays once then silence; offset starts later in buffer.
      final ctx2 = AudioContext(sampleRate: sr, channelCount: 1);
      final once = ctx2.createBufferSource();
      once.buffer = buffer;
      once.connect(ctx2.destination);
      once.start(0.001, 0.002); // starts at frame 1, offset 2 frames
      final out2 = renderOffline(ctx2, 8, clip: false).channel(0);
      expect(out2[0], closeTo(0.0, 1e-9));
      expect(out2[1], closeTo(0.3, 1e-6));
      expect(out2[2], closeTo(0.4, 1e-6));
      for (var i = 3; i < 8; i++) {
        expect(out2[i], closeTo(0.0, 1e-9));
      }

      // Double playback rate skips every other frame; stop cuts off.
      final ctx3 = AudioContext(sampleRate: sr, channelCount: 1);
      final fast = ctx3.createBufferSource();
      fast.buffer = buffer;
      final longBuffer = PcmBuffer.fromPlanar([
        Float32List.fromList([0.0, 0.25, 0.5, 0.75, 1.0, 0.5, 0.25, 0.0]),
      ], sr);
      fast.buffer = longBuffer;
      fast.playbackRate.value = 2.0;
      fast.connect(ctx3.destination);
      fast.start(0);
      fast.stop(0.003);
      final out3 = renderOffline(ctx3, 6, clip: false).channel(0);
      expect(out3[0], closeTo(0.0, 1e-6));
      expect(out3[1], closeTo(0.5, 1e-6));
      expect(out3[2], closeTo(1.0, 1e-6));
      expect(out3[3], closeTo(0.0, 1e-6));
      expect(out3[4], closeTo(0.0, 1e-6));
    });

    test('max frame guard, negative frames and bad params throw', () {
      final ctx = AudioContext(sampleRate: 1000, maxRenderFrames: 100);
      expect(() => renderOffline(ctx, -1), throwsArgumentError);
      expect(() => renderOffline(ctx, 101), throwsArgumentError);
      expect(() => renderOffline(ctx, 50, maxFrames: 10), throwsArgumentError);
      expect(renderOffline(ctx, 100).frameCount, 100);
      expect(() => AudioContext(sampleRate: 0), throwsArgumentError);
      expect(() => AudioContext(channelCount: 0), throwsArgumentError);
      expect(() => ctx.createDelay(-1), throwsArgumentError);
      final a = ctx.createGain();
      final b = ctx.createGain();
      expect(() => a.connect(b, output: 1), throwsRangeError);
      expect(() => a.connect(b, input: 2), throwsRangeError);
    });

    test('connect/disconnect stop routing and multiple connections sum', () {
      const sr = 1000;
      final ctx = AudioContext(sampleRate: sr, channelCount: 1);
      final src = ctx.createConstantSource()..offset.value = 0.25;
      final g = ctx.createGain()..gain.value = 1.0;
      src.connect(g);
      g.connect(ctx.destination);
      g.connect(ctx.destination);
      src.start(0);
      final doubled = renderOffline(ctx, 10, clip: false).channel(0);
      expect(doubled[5], closeTo(0.5, 1e-6));
      g.disconnect(ctx.destination);
      final silent = renderOffline(ctx, 10, clip: false).channel(0);
      expect(silent[5], closeTo(0.0, 1e-9));
    });
  });

  group('FFT and AnalyserNode', () {
    test('radix-2 FFT finds an exact bin tone', () {
      const n = 64;
      const bin = 8;
      final re = Float32List(n);
      final im = Float32List(n);
      for (var i = 0; i < n; i++) {
        re[i] = math.cos(2 * math.pi * bin * i / n);
      }
      fftRadix2(re, im);
      expect(math.sqrt(re[bin] * re[bin] + im[bin] * im[bin]),
          closeTo(n / 2, 1e-3));
      var otherMax = 0.0;
      for (var k = 0; k < n; k++) {
        if (k == bin || k == n - bin) continue;
        final m = math.sqrt(re[k] * re[k] + im[k] * im[k]);
        if (m > otherMax) otherMax = m;
      }
      expect(otherMax, lessThan(1e-2));
      expect(() => fftRadix2(Float32List(10), Float32List(10)),
          throwsArgumentError);
    });

    test('analyser FFT peak matches sine input frequency', () {
      const sr = 44100;
      const tone = 1000.0;
      const fftSize = 2048;
      final ctx = AudioContext(sampleRate: sr);
      final osc = ctx.createOscillator();
      osc.type = 'sine';
      osc.frequency.value = tone;
      final analyser = ctx.createAnalyser();
      analyser.fftSize = fftSize;
      analyser.smoothingTimeConstant = 0.0;
      analyser.minDecibels = -100;
      analyser.maxDecibels = 0;
      osc.connect(analyser);
      analyser.connect(ctx.destination);
      osc.start(0);

      renderOffline(ctx, sr ~/ 2);
      expect(analyser.frequencyBinCount, fftSize ~/ 2);
      final freqDb = Float32List(analyser.frequencyBinCount);
      analyser.getFloatFrequencyData(freqDb);
      final peakBin = _argMax(freqDb);
      final expectedBin = tone * fftSize / sr;
      expect((peakBin - expectedBin).abs(), lessThanOrEqualTo(2.0));
      expect(freqDb[peakBin], greaterThan(-12.0));

      final byteFreq = Uint8List(analyser.frequencyBinCount);
      analyser.getByteFrequencyData(byteFreq);
      expect(byteFreq[peakBin], greaterThan(180));
      // A far-away bin should be much quieter.
      final quietBin = (peakBin + 200) % analyser.frequencyBinCount;
      expect(freqDb[quietBin], lessThan(freqDb[peakBin] - 20));

      final timeData = Float32List(fftSize);
      analyser.getFloatTimeDomainData(timeData);
      expect(_peak(timeData), closeTo(1.0, 0.05));
      final byteTime = Uint8List(fftSize);
      analyser.getByteTimeDomainData(byteTime);
      expect(byteTime.reduce(math.max), greaterThan(240));
      expect(byteTime.reduce(math.min), lessThan(15));

      expect(() => analyser.fftSize = 1000, throwsArgumentError);
    });

    test('analyser node is a passthrough and handles silence', () {
      const sr = 1000;
      final ctx = AudioContext(sampleRate: sr, channelCount: 1);
      final src = ctx.createConstantSource()..offset.value = 0.4;
      final analyser = ctx.createAnalyser()..fftSize = 32;
      analyser.smoothingTimeConstant = 0.0;
      src.connect(analyser);
      analyser.connect(ctx.destination);
      src.start(0);
      final out = renderOffline(ctx, 100, clip: false).channel(0);
      expect(out[50], closeTo(0.4, 1e-6));
      final timeData = Float32List(32);
      analyser.getFloatTimeDomainData(timeData);
      expect(timeData.every((v) => (v - 0.4).abs() < 1e-5), isTrue);
    });
  });

  group('Audio output (WAV/ffmpeg)', () {
    test('WavFileAudioOutput writes and reads WAV files', () async {
      final dir = await Directory.systemTemp.createTemp('webaudio_wav_test_');
      try {
        final buffer = PcmBuffer.fromPlanar([
          _sine(frames: 100, sampleRate: 8000),
          Float32List(100),
        ], 8000);
        final out = const WavFileAudioOutput();
        expect(out.isAvailable, isTrue);
        expect(out.supportsRealTimePlayback, isFalse);

        final path = '${dir.path}${Platform.pathSeparator}out.wav';
        final file = await out.write(File(path), buffer,
            format: WavSampleFormat.pcm16);
        expect(await file.exists(), isTrue);
        final decoded = await out.read(file);
        expect(decoded.frameCount, 100);
        expect(decoded.channelCount, 2);
        expect(decoded.sampleRate, 8000);
        expect(decoded.channel(1).every((v) => v == 0.0), isTrue);
        expect(decoded.channel(0)[10],
            closeTo(buffer.channel(0)[10], 1 / 32768 + 1e-6));

        final viaHelper =
            await writeWavFile('${dir.path}/nested/helper.wav', buffer);
        expect(await viaHelper.exists(), isTrue);
        final readBack = await readWavFile(viaHelper.path);
        expect(readBack.frameCount, 100);
        expect(File(viaHelper.path).lengthSync(), 44 + 100 * 2 * 2);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('ffmpeg/ffplay probe uses injected runner and reports honesty', () async {
      final calls = <String>[];
      final fakeAvailable = FfmpegAudioOutput(
        processRunner: (exe, args) async {
          calls.add('$exe ${args.join(' ')}');
          return ProcessResult(0, 0, '$exe version 6.1\n', '');
        },
      );
      final probe = await fakeAvailable.probe();
      expect(probe.ffmpeg.available, isTrue);
      expect(probe.ffplay.available, isTrue);
      expect(probe.wavFile.available, isTrue);
      expect(probe.canPlay, isTrue);
      expect(probe.canWriteWav, isTrue);
      expect(probe.ffmpeg.version, contains('version 6.1'));
      expect(probe.deviceAvailabilityNote, contains('not verified'));
      expect(calls.length, 2);
      expect(probe.toJson()['canPlay'], isTrue);

      final fakeMissing = FfmpegAudioOutput(
        processRunner: (exe, args) async {
          throw ProcessException(exe, args, 'No such file or directory');
        },
      );
      final missing = await fakeMissing.probe();
      expect(missing.ffmpeg.available, isFalse);
      expect(missing.ffplay.available, isFalse);
      expect(missing.canPlay, isFalse);
      expect(missing.deviceAvailabilityNote, contains('No real-time audio'));
      expect(missing.ffplay.error, contains('could not start'));

      final file = await Directory.systemTemp.createTemp('webaudio_missing_');
      try {
        final wav = File('${file.path}/a.wav');
        final missingOut = FfmpegAudioOutput(ffplayExecutable: '/nonexistent/ffplay_xyz');
        final missingResult = await missingOut.playFile(wav);
        expect(missingResult.isFailure, isTrue); // file doesn't exist first
      } finally {
        await file.delete(recursive: true);
      }
    });

    test('playFile reports unavailable tool and cancel stops active process',
        () async {
      if (Platform.isWindows) return;
      final dir = await Directory.systemTemp.createTemp('webaudio_play_');
      try {
        const wav = WavFileAudioOutput();
        final buffer = PcmBuffer.silence(
            channels: 1, frames: 100, sampleRate: 8000);
        final wavFile = File('${dir.path}/silence.wav');
        await wav.write(wavFile, buffer);

        final unavailable = FfmpegAudioOutput(
          ffplayExecutable: '${dir.path}/definitely_missing_ffplay',
        );
        final result = await unavailable.playFile(wavFile);
        expect(result.isUnavailable, isTrue);
        expect(result.message, contains('ffplay unavailable'));

        // Fake ffplay script that ignores its arguments and sleeps.
        final script = File('${dir.path}/fake_ffplay.sh');
        await script.writeAsString('#!/bin/sh\nexec sleep 30\n');
        final chmod = await Process.run('chmod', ['+x', script.path]);
        if (chmod.exitCode != 0) return; // environment cannot chmod; skip
        final player = FfmpegAudioOutput(ffplayExecutable: script.path);
        final playFuture = player.playFile(wavFile);
        // Wait until the fake process is running.
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (!player.isPlaying && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(player.isPlaying, isTrue);
        await player.cancel();
        final cancelled = await playFuture;
        expect(cancelled.isCancelled, isTrue);
        expect(player.isPlaying, isFalse);
        await player.dispose();
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('live ffmpeg/ffplay probe is guarded and never throws', () async {
      if (Platform.environment['WEBAUDIO_SKIP_LIVE_PROBE'] == '1') return;
      final output = FfmpegAudioOutput(probeTimeout: const Duration(seconds: 2));
      final probe = await output.probe();
      // WAV writer is always available; external tools depend on the host.
      expect(probe.wavFile.available, isTrue);
      expect(probe.canWriteWav, isTrue);
      expect(probe.ffmpeg.available || probe.ffmpeg.error != null, isTrue);
      expect(probe.ffplay.available || probe.ffplay.error != null, isTrue);
      expect(probe.deviceAvailabilityNote, isNotEmpty);
    });
  });

  group('WebAudio bridge', () {
    test('declarative operations render PCM/WAV with analyser request',
        () async {
      final controller = WebAudioBridgeController();
      final messages = <Map<String, dynamic>>[];
      controller.onMessage = messages.add;
      final job = <String, dynamic>{
        'jobId': 'tone-1',
        'frames': 4410,
        'sampleRate': 44100,
        'operations': [
          {
            'type': 'createNode',
            'id': 'osc',
            'nodeType': 'oscillator',
            'waveType': 'sine',
            'frequency': 1000,
          },
          {'type': 'createNode', 'id': 'gain', 'nodeType': 'gain', 'gain': 0.25},
          {'type': 'connect', 'source': 'osc', 'destination': 'gain'},
          {'type': 'connect', 'source': 'gain', 'destination': 'destination'},
          {'type': 'start', 'node': 'osc', 'when': 0},
        ],
        'analysers': [],
      };
      final result = await controller.submitJob(job);
      expect(result.ok, isTrue);
      expect(result.jobId, 'tone-1');
      expect(result.pcm, isNotNull);
      expect(result.pcm!.frameCount, 4410);
      expect(result.wavBytes, isNotNull);
      expect(readWavInfo(result.wavBytes!).frames, 4410);
      expect(result.pcm!.peakAmplitude(), closeTo(0.25, 0.01));
      expect(messages.length, 1);
      expect(messages.first['type'], 'webaudio.result');
      expect(messages.first['wavBase64'], isA<String>());
      final decodedWav =
          decodeWav(base64Decode(messages.first['wavBase64'] as String));
      expect(decodedWav.frameCount, 4410);
      expect(controller.stats['completed'], 1);
      await controller.dispose();
    });

    test('automation, buffer source and analyser via operations', () async {
      final controller = WebAudioBridgeController();
      final buffer = PcmBuffer.fromPlanar([
        Float32List.fromList([0.2, 0.4, 0.2, 0.4]),
      ], 1000);
      final result = await controller.submitJob(<String, dynamic>{
        'jobId': 'ops-2',
        'frames': 2000,
        'sampleRate': 1000,
        'channelCount': 1,
        'operations': [
          {
            'type': 'createNode',
            'id': 'src',
            'nodeType': 'bufferSource',
            'loop': true,
            'buffer': {
              'channels': [
                [0.2, 0.4, 0.2, 0.4]
              ],
              'sampleRate': 1000,
            },
          },
          {'type': 'createNode', 'id': 'gain', 'nodeType': 'gain', 'gain': 0.0},
          {
            'type': 'automate',
            'node': 'gain',
            'param': 'gain',
            'method': 'setValueAtTime',
            'value': 0.0,
            'time': 0.0,
          },
          {
            'type': 'automate',
            'node': 'gain',
            'param': 'gain',
            'method': 'linearRampToValueAtTime',
            'value': 1.0,
            'time': 1.0,
          },
          {'type': 'connect', 'source': 'src', 'destination': 'gain'},
          {'type': 'connect', 'source': 'gain', 'destination': 'destination'},
          {'type': 'start', 'node': 'src', 'when': 0},
        ],
      });
      expect(result.ok, isTrue, reason: result.error);
      final ch = result.pcm!.channel(0);
      expect(ch[0], closeTo(0.0, 1e-6));
      expect(ch[500], closeTo(0.5 * (500 / 1000) * 0.4, 0.01));
      expect(buffer.frameCount, 4);

      // Render with analyser request through JSON job.
      final render = renderWebAudioJob(WebAudioJob.fromJson(<String, dynamic>{
        'id': 'analyser-job',
        'frames': 8192,
        'sampleRate': 8192,
        'channelCount': 1,
        'encodeWav': false,
        'operations': [
          {
            'type': 'createNode',
            'id': 'osc',
            'nodeType': 'oscillator',
            'frequency': 512, // exactly bin 512 with fftSize 1024
          },
          {
            'type': 'createNode',
            'id': 'an',
            'nodeType': 'analyser',
            'fftSize': 1024,
            'smoothingTimeConstant': 0.0,
          },
          {'type': 'connect', 'source': 'osc', 'destination': 'an'},
          {'type': 'connect', 'source': 'an', 'destination': 'destination'},
          {'type': 'start', 'node': 'osc'},
        ],
        'analyserRequests': [
          {'node': 'an', 'kind': 'frequency'}
        ],
      }));
      expect(render.ok, isTrue, reason: render.error);
      expect(render.wavBytes, isNull);
      final analysers = render.analysers!;
      final data = List<num>.from(
          (analysers['an'] as Map)['data'] as List);
      expect(data.length, 512);
      // 512 Hz at 8192 Hz sample rate with fftSize 1024 -> bin 64.
      final expectedBin = (512 * 1024 / 8192).round();
      var peak = 0;
      for (var i = 1; i < data.length; i++) {
        if (data[i] > data[peak]) peak = i;
      }
      expect(peak, expectedBin);
      await controller.dispose();
    });

    test('queue runs jobs sequentially, supports callbacks and cancel',
        () async {
      final delivered = <String>[];
      final controller = WebAudioBridgeController(
        maxQueueLength: 8,
        renderer: (job) {
          if (job.id == 'boom') {
            return WebAudioJobResult(
                jobId: job.id, ok: false, error: 'render failed');
          }
          final pcm = PcmBuffer.silence(
              channels: 2, frames: job.frames, sampleRate: job.sampleRate);
          return WebAudioJobResult(
            jobId: job.id,
            ok: true,
            pcm: pcm,
            wavBytes: encodeWav(pcm),
            frames: pcm.frameCount,
            sampleRate: pcm.sampleRate,
            channelCount: pcm.channelCount,
            durationSeconds: pcm.durationSeconds,
          );
        },
      );
      controller.onMessage = (msg) => delivered.add(msg['jobId'] as String);

      WebAudioJob makeJob(String id, [int frames = 10]) => WebAudioJob(
            id: id,
            operations: const [],
            frames: frames,
            sampleRate: 1000,
          );

      final f1 = controller.submitJob(makeJob('one'));
      final f2 = controller.submitJob(makeJob('two'));
      final f3 = controller.submitJob(makeJob('boom'));
      final f4 = controller.submitJob(makeJob('four'));
      final cancelFuture = controller.submitJob(makeJob('five'));
      final cancelResponse =
          controller.handleMessage({'type': 'webaudio.cancel', 'jobId': 'five'});
      expect(cancelResponse!['cancelled'], isTrue);
      final cancelled = await cancelFuture;
      expect(cancelled.isCancelled, isTrue);

      final results = await Future.wait([f1, f2, f3, f4]);
      expect(results[0].ok, isTrue);
      expect(results[1].ok, isTrue);
      expect(results[2].ok, isFalse);
      expect(results[2].error, contains('render failed'));
      expect(results[3].ok, isTrue);
      expect(delivered, containsAll(['one', 'two', 'boom', 'four']));
      expect(controller.stats['completed'], 3);
      expect(controller.stats['failed'], 1);
      expect(controller.stats['cancelled'], 1);

      // Invalid job and full queue produce failed results, not throws.
      final invalid = await controller.submitJob({'jobId': 'bad'});
      expect(invalid.ok, isFalse);
      expect(invalid.error, contains('invalid job'));

      // Envelope handling.
      final accepted = controller.handleMessage({
        'type': 'webaudio.render',
        'jobId': 'env-1',
        'job': {'frames': 5, 'operations': []},
      });
      expect(accepted!['type'], 'webaudio.accepted');
      expect(accepted['jobId'], 'env-1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(controller.lastResult('env-1')?.ok, isTrue);

      final cancelAllResponse =
          controller.handleMessage({'type': 'webaudio.cancelAll'});
      expect(cancelAllResponse!['type'], 'webaudio.cancelAll');
      await controller.dispose();
      final afterDispose = await controller.submitJob(makeJob('late'));
      expect(afterDispose.ok, isFalse);
      expect(afterDispose.error, contains('disposed'));
    });

    test('operation interpreter rejects malformed operations', () {
      final ctx = AudioContext(sampleRate: 1000);
      final interp = WebAudioOperationInterpreter(ctx);
      expect(() => interp.apply({'type': 'nope'}),
          throwsA(isA<WebAudioOpException>()));
      interp.apply({
        'type': 'createNode',
        'id': 'g',
        'nodeType': 'gain',
        'gain': 0.5,
      });
      expect(interp.nodes['g'], isA<GainNode>());
      expect(
          () => interp.apply({'type': 'createNode', 'id': 'g', 'nodeType': 'gain'}),
          throwsA(isA<WebAudioOpException>()));
      expect(
          () => interp.apply({
                'type': 'connect',
                'source': 'missing',
                'destination': 'destination'
              }),
          throwsA(isA<WebAudioOpException>()));
      expect(
          () => interp.apply({
                'type': 'setParam',
                'node': 'g',
                'param': 'nope',
                'value': 1
              }),
          throwsA(isA<WebAudioOpException>()));
      interp.apply({
        'type': 'setParam',
        'node': 'g',
        'param': 'gain',
        'value': 0.25,
      });
      expect((interp.nodes['g'] as GainNode).gain.value, 0.25);
    });
  });
}
