// PCM buffer and WAV encode/decode utilities shared by the offline WebAudio
// renderer, the audio output backends and the JS WebAudio bridge.
//
// Everything here is pure Dart (dart:typed_data / dart:math only) so it works
// in unit tests without Flutter bindings or native libraries.

import 'dart:math' as math;
import 'dart:typed_data';

/// Sample encodings supported by [encodeWav] / [WavFileAudioOutput].
enum WavSampleFormat { pcm16, pcm24, pcm32, float32 }

extension WavSampleFormatInfo on WavSampleFormat {
  int get bitsPerSample {
    switch (this) {
      case WavSampleFormat.pcm16:
        return 16;
      case WavSampleFormat.pcm24:
        return 24;
      case WavSampleFormat.pcm32:
        return 32;
      case WavSampleFormat.float32:
        return 32;
    }
  }

  int get bytesPerSample => bitsPerSample ~/ 8;

  bool get isFloat => this == WavSampleFormat.float32;

  /// WAVE format tag: 1 = PCM integer, 3 = IEEE float.
  int get formatTag => isFloat ? 3 : 1;

  String get label => isFloat ? 'float32' : 'pcm$bitsPerSample';
}

/// Parses `pcm16`, `pcm24`, `pcm32`, `float32` and a few common aliases.
WavSampleFormat parseWavSampleFormat(String? value) {
  switch ((value ?? 'pcm16').trim().toLowerCase()) {
    case 'pcm16':
    case 's16':
    case 's16le':
    case 'int16':
      return WavSampleFormat.pcm16;
    case 'pcm24':
    case 's24':
    case 's24le':
    case 'int24':
      return WavSampleFormat.pcm24;
    case 'pcm32':
    case 's32':
    case 's32le':
    case 'int32':
      return WavSampleFormat.pcm32;
    case 'float32':
    case 'f32':
    case 'f32le':
      return WavSampleFormat.float32;
    default:
      throw ArgumentError.value(value, 'value', 'unsupported WAV sample format');
  }
}

/// Clamps a float sample to [-1, 1] and quantizes it to signed PCM with [bits]
/// bits (e.g. 16 or 24). Negative full scale is `-2^(bits-1)`, positive full
/// scale is `2^(bits-1)-1`. NaN is encoded as silence.
int quantizePcm(double sample, int bits) {
  final scale = 1 << (bits - 1);
  final minValue = -scale;
  final maxValue = scale - 1;
  double clamped;
  if (sample.isNaN) {
    clamped = 0.0;
  } else if (sample <= -1.0) {
    clamped = -1.0;
  } else if (sample >= 1.0) {
    clamped = 1.0;
  } else {
    clamped = sample;
  }
  final q = (clamped * scale).round();
  if (q < minValue) return minValue;
  if (q > maxValue) return maxValue;
  return q;
}

/// Converts planar float channels into a planar [PcmBuffer].
///
/// Channels must be non-empty and all have the same frame count.
class PcmBuffer {
  final int sampleRate;
  final List<Float32List> _channels;

  PcmBuffer._(this.sampleRate, this._channels);

  /// Wraps [channels] (non-interleaved, float32 in [-1, 1] nominally).
  ///
  /// Set [copy] to detach from the caller's lists.
  factory PcmBuffer.fromPlanar(
    List<Float32List> channels,
    int sampleRate, {
    bool copy = false,
  }) {
    if (sampleRate <= 0) {
      throw ArgumentError.value(sampleRate, 'sampleRate', 'must be > 0');
    }
    if (channels.isEmpty) {
      throw ArgumentError.value(
          channels.length, 'channels', 'at least one channel is required');
    }
    final frames = channels.first.length;
    for (var c = 0; c < channels.length; c++) {
      if (channels[c].length != frames) {
        throw ArgumentError(
            'channel $c has ${channels[c].length} frames; expected $frames');
      }
    }
    final owned = <Float32List>[
      for (final channel in channels)
        copy ? Float32List.fromList(channel) : channel,
    ];
    return PcmBuffer._(sampleRate, List<Float32List>.unmodifiable(owned));
  }

  /// Allocates a silent buffer.
  factory PcmBuffer.silence({
    required int channels,
    required int frames,
    required int sampleRate,
  }) {
    if (channels <= 0) {
      throw ArgumentError.value(channels, 'channels', 'must be > 0');
    }
    if (frames < 0) {
      throw ArgumentError.value(frames, 'frames', 'must be >= 0');
    }
    return PcmBuffer.fromPlanar(
      List<Float32List>.generate(channels, (_) => Float32List(frames)),
      sampleRate,
    );
  }

  /// Builds a buffer from interleaved float32 samples.
  factory PcmBuffer.fromFloat32(
    Float32List interleaved, {
    required int channels,
    required int sampleRate,
  }) {
    if (channels <= 0) {
      throw ArgumentError.value(channels, 'channels', 'must be > 0');
    }
    final frames = interleaved.length ~/ channels;
    final out = List<Float32List>.generate(channels, (_) => Float32List(frames));
    for (var f = 0; f < frames; f++) {
      final base = f * channels;
      for (var c = 0; c < channels; c++) {
        out[c][f] = interleaved[base + c];
      }
    }
    return PcmBuffer.fromPlanar(out, sampleRate);
  }

  /// Builds a buffer from interleaved signed 16-bit PCM samples.
  factory PcmBuffer.fromInt16(
    Int16List interleaved, {
    required int channels,
    required int sampleRate,
  }) {
    if (channels <= 0) {
      throw ArgumentError.value(channels, 'channels', 'must be > 0');
    }
    final frames = interleaved.length ~/ channels;
    final out = List<Float32List>.generate(channels, (_) => Float32List(frames));
    for (var f = 0; f < frames; f++) {
      final base = f * channels;
      for (var c = 0; c < channels; c++) {
        out[c][f] = interleaved[base + c] / 32768.0;
      }
    }
    return PcmBuffer.fromPlanar(out, sampleRate);
  }

  /// Decodes a RIFF/WAVE byte stream. Throws [FormatException] for malformed
  /// or unsupported input.
  factory PcmBuffer.fromWav(Uint8List wavBytes) => decodeWav(wavBytes);

  List<Float32List> get channels => _channels;

  int get channelCount => _channels.length;

  int get frameCount => _channels.first.length;

  double get durationSeconds => frameCount / sampleRate;

  Duration get duration =>
      Duration(microseconds: (frameCount * 1000000 / sampleRate).round());

  bool get isEmpty => frameCount == 0;

  Float32List channel(int index) {
    RangeError.checkValidIndex(index, _channels, 'channel');
    return _channels[index];
  }

  /// Interleaved float32 samples (channels last).
  Float32List toInterleavedFloat32() {
    final channels = channelCount;
    final frames = frameCount;
    final out = Float32List(frames * channels);
    for (var f = 0; f < frames; f++) {
      final base = f * channels;
      for (var c = 0; c < channels; c++) {
        out[base + c] = _channels[c][f];
      }
    }
    return out;
  }

  /// Interleaved little-endian IEEE float32 bytes.
  Uint8List toInterleavedFloat32Bytes() {
    final channels = channelCount;
    final frames = frameCount;
    final out = Uint8List(frames * channels * 4);
    final bd = ByteData.view(out.buffer, out.offsetInBytes, out.lengthInBytes);
    var off = 0;
    for (var f = 0; f < frames; f++) {
      for (var c = 0; c < channels; c++) {
        bd.setFloat32(off, _channels[c][f], Endian.little);
        off += 4;
      }
    }
    return out;
  }

  /// Interleaved signed 16-bit PCM with clamping to [-1, 1].
  Int16List toInterleavedInt16() {
    final channels = channelCount;
    final frames = frameCount;
    final out = Int16List(frames * channels);
    var off = 0;
    for (var f = 0; f < frames; f++) {
      for (var c = 0; c < channels; c++) {
        out[off++] = quantizePcm(_channels[c][f], 16);
      }
    }
    return out;
  }

  /// Interleaved little-endian signed 16-bit PCM bytes.
  Uint8List toInterleavedInt16Bytes() {
    final channels = channelCount;
    final frames = frameCount;
    final out = Uint8List(frames * channels * 2);
    final bd = ByteData.view(out.buffer, out.offsetInBytes, out.lengthInBytes);
    var off = 0;
    for (var f = 0; f < frames; f++) {
      for (var c = 0; c < channels; c++) {
        bd.setInt16(off, quantizePcm(_channels[c][f], 16), Endian.little);
        off += 2;
      }
    }
    return out;
  }

  PcmBuffer clone() => PcmBuffer.fromPlanar(_channels, sampleRate, copy: true);

  /// Linear-interpolation resampling to [targetSampleRate].
  PcmBuffer resample(int targetSampleRate) {
    if (targetSampleRate <= 0) {
      throw ArgumentError.value(targetSampleRate, 'targetSampleRate');
    }
    if (targetSampleRate == sampleRate) return clone();
    final resampled =
        resampleChannelData(_channels, sampleRate, targetSampleRate);
    return PcmBuffer.fromPlanar(resampled, targetSampleRate);
  }

  /// Channel-count conversion using WebAudio-style speaker mixing (or plain
  /// discrete copy/drop when [interpretation] is `'discrete'`).
  PcmBuffer remix(int targetChannels, {String interpretation = 'speakers'}) {
    final remixed =
        remixChannelData(_channels, targetChannels, interpretation: interpretation);
    return PcmBuffer.fromPlanar(remixed, sampleRate);
  }

  PcmBuffer mixToMono() => remix(1);

  PcmBuffer mixToStereo() => remix(2);

  /// Extracts frames `[startFrame, endFrame)`.
  PcmBuffer slice(int startFrame, [int? endFrame]) {
    final frames = frameCount;
    final start = startFrame.clamp(0, frames);
    final end = (endFrame ?? frames).clamp(start, frames);
    return PcmBuffer.fromPlanar(
      <Float32List>[
        for (final c in _channels) c.sublist(start, end),
      ],
      sampleRate,
    );
  }

  double peakAmplitude() {
    var peak = 0.0;
    for (final c in _channels) {
      for (final v in c) {
        final a = v.abs();
        if (a.isNaN) continue;
        if (a > peak) peak = a;
      }
    }
    return peak;
  }

  /// Root-mean-square across all channels/frames.
  double rms() {
    var sum = 0.0;
    var count = 0;
    for (final c in _channels) {
      for (final v in c) {
        if (v.isNaN) continue;
        sum += v * v;
        count++;
      }
    }
    return count == 0 ? 0.0 : math.sqrt(sum / count);
  }

  /// Encodes this buffer as a RIFF/WAVE file (44-byte canonical header).
  Uint8List toWav({WavSampleFormat format = WavSampleFormat.pcm16}) =>
      encodeWav(this, format: format);
}

/// Metadata parsed from a RIFF/WAVE header.
class WavInfo {
  const WavInfo({
    required this.formatTag,
    required this.channels,
    required this.sampleRate,
    required this.bitsPerSample,
    required this.blockAlign,
    required this.dataOffset,
    required this.dataSize,
    required this.frames,
  });

  /// 1 = integer PCM, 3 = IEEE float (extensible headers are resolved).
  final int formatTag;
  final int channels;
  final int sampleRate;
  final int bitsPerSample;
  final int blockAlign;

  /// Byte offset of the first sample in the `data` chunk.
  final int dataOffset;

  /// Clamped byte length of the `data` chunk.
  final int dataSize;
  final int frames;

  bool get isFloat => formatTag == 3;

  int get bytesPerSample => bitsPerSample ~/ 8;

  double get durationSeconds => frames / sampleRate;
}

Uint8List _headerBytes({
  required int channels,
  required int sampleRate,
  required int dataBytes,
  required WavSampleFormat format,
}) {
  final bytesPerSample = format.bytesPerSample;
  final blockAlign = channels * bytesPerSample;
  final out = Uint8List(44);
  final bd = ByteData.view(out.buffer, out.offsetInBytes, out.lengthInBytes);
  out.setAll(0, 'RIFF'.codeUnits);
  bd.setUint32(4, 36 + dataBytes, Endian.little);
  out.setAll(8, 'WAVE'.codeUnits);
  out.setAll(12, 'fmt '.codeUnits);
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, format.formatTag, Endian.little);
  bd.setUint16(22, channels, Endian.little);
  bd.setUint32(24, sampleRate, Endian.little);
  bd.setUint32(28, sampleRate * blockAlign, Endian.little);
  bd.setUint16(32, blockAlign, Endian.little);
  bd.setUint16(34, format.bitsPerSample, Endian.little);
  out.setAll(36, 'data'.codeUnits);
  bd.setUint32(40, dataBytes, Endian.little);
  return out;
}

/// Canonical 44-byte WAV header (useful for streaming writers that patch sizes
/// after the data has been written).
Uint8List buildWavHeader({
  required int channels,
  required int sampleRate,
  required int dataBytes,
  WavSampleFormat format = WavSampleFormat.pcm16,
}) =>
    _headerBytes(
      channels: channels,
      sampleRate: sampleRate,
      dataBytes: dataBytes,
      format: format,
    );

/// Encodes planar float channels into raw interleaved sample bytes (no RIFF
/// header) for [format]. Integer formats clamp to [-1, 1]; `float32` keeps
/// finite values as-is and turns NaN into 0.
Uint8List encodeInterleavedSamples(
  List<Float32List> channels,
  WavSampleFormat format,
) {
  if (channels.isEmpty) {
    throw ArgumentError.value(channels.length, 'channels', 'must be > 0');
  }
  final channelCount = channels.length;
  final frames = channels.first.length;
  for (var c = 1; c < channelCount; c++) {
    if (channels[c].length != frames) {
      throw ArgumentError('channel $c has ${channels[c].length} frames; '
          'expected $frames');
    }
  }
  final bytesPerSample = format.bytesPerSample;
  final out = Uint8List(frames * channelCount * bytesPerSample);
  final bd = ByteData.view(out.buffer, out.offsetInBytes, out.lengthInBytes);
  var off = 0;
  switch (format) {
    case WavSampleFormat.pcm16:
      for (var f = 0; f < frames; f++) {
        for (var c = 0; c < channelCount; c++) {
          bd.setInt16(off, quantizePcm(channels[c][f], 16), Endian.little);
          off += 2;
        }
      }
      break;
    case WavSampleFormat.pcm24:
      for (var f = 0; f < frames; f++) {
        for (var c = 0; c < channelCount; c++) {
          final q = quantizePcm(channels[c][f], 24);
          out[off] = q & 0xFF;
          out[off + 1] = (q >> 8) & 0xFF;
          out[off + 2] = (q >> 16) & 0xFF;
          off += 3;
        }
      }
      break;
    case WavSampleFormat.pcm32:
      for (var f = 0; f < frames; f++) {
        for (var c = 0; c < channelCount; c++) {
          bd.setInt32(off, quantizePcm(channels[c][f], 32), Endian.little);
          off += 4;
        }
      }
      break;
    case WavSampleFormat.float32:
      for (var f = 0; f < frames; f++) {
        for (var c = 0; c < channelCount; c++) {
          final v = channels[c][f];
          bd.setFloat32(off, v.isFinite ? v : 0.0, Endian.little);
          off += 4;
        }
      }
      break;
  }
  return out;
}

/// Encodes [buffer] as a canonical 44-byte-header RIFF/WAVE file.
Uint8List encodeWav(
  PcmBuffer buffer, {
  WavSampleFormat format = WavSampleFormat.pcm16,
}) {
  final data = encodeInterleavedSamples(buffer.channels, format);
  final header = _headerBytes(
    channels: buffer.channelCount,
    sampleRate: buffer.sampleRate,
    dataBytes: data.length,
    format: format,
  );
  final out = Uint8List(header.length + data.length);
  out.setRange(0, header.length, header);
  out.setRange(header.length, out.length, data);
  return out;
}

String _fourCc(Uint8List bytes, int offset) =>
    String.fromCharCodes(bytes, offset, offset + 4);

/// Parses RIFF/WAVE chunk metadata and locates the `data` payload.
///
/// Supports integer PCM (8/16/24/32-bit), IEEE float32 and
/// `WAVE_FORMAT_EXTENSIBLE` wrappers around those formats.
WavInfo readWavInfo(Uint8List bytes) {
  if (bytes.length < 12) {
    throw const FormatException('WAV data is shorter than 12 bytes');
  }
  if (_fourCc(bytes, 0) != 'RIFF' || _fourCc(bytes, 8) != 'WAVE') {
    throw const FormatException('missing RIFF/WAVE signature');
  }
  final bd = ByteData.view(bytes.buffer, bytes.offsetInBytes, bytes.lengthInBytes);
  int? formatTag;
  int? channels;
  int? sampleRate;
  int? bitsPerSample;
  int? blockAlign;
  int? dataOffset;
  int? dataSize;

  var pos = 12;
  while (pos + 8 <= bytes.length) {
    final id = _fourCc(bytes, pos);
    final size = bd.getUint32(pos + 4, Endian.little);
    final body = pos + 8;
    if (body > bytes.length) break;
    if (id == 'fmt ') {
      if (size < 16 || body + 16 > bytes.length) {
        throw const FormatException('truncated fmt chunk');
      }
      formatTag = bd.getUint16(body, Endian.little);
      channels = bd.getUint16(body + 2, Endian.little);
      sampleRate = bd.getUint32(body + 4, Endian.little);
      blockAlign = bd.getUint16(body + 12, Endian.little);
      bitsPerSample = bd.getUint16(body + 14, Endian.little);
      if (formatTag == 0xFFFE) {
        if (size < 40 || body + 40 > bytes.length) {
          throw const FormatException('truncated WAVE_FORMAT_EXTENSIBLE chunk');
        }
        // The first two bytes of the SubFormat GUID hold the actual format tag.
        formatTag = bd.getUint16(body + 24, Endian.little);
      }
    } else if (id == 'data') {
      dataOffset = body;
      final available = bytes.length - body;
      // Streaming writers sometimes leave a placeholder size; clamp to the
      // bytes that actually exist.
      dataSize = size > available ? available : size;
      break;
    }
    final advance = size + (size & 1);
    final next = body + advance;
    if (next <= pos || next > bytes.length) {
      // Malformed trailing chunk; keep whatever was parsed so far.
      break;
    }
    pos = next;
  }

  if (formatTag == null || channels == null || sampleRate == null) {
    throw const FormatException('WAV fmt chunk is missing');
  }
  if (dataOffset == null || dataSize == null) {
    throw const FormatException('WAV data chunk is missing');
  }
  if (channels <= 0 || channels > 64) {
    throw FormatException('unsupported WAV channel count: $channels');
  }
  if (sampleRate <= 0) {
    throw FormatException('invalid WAV sample rate: $sampleRate');
  }
  final bits = bitsPerSample ?? 0;
  final supported = formatTag == 1
      ? const {8, 16, 24, 32}.contains(bits)
      : formatTag == 3 && bits == 32;
  if (!supported) {
    throw FormatException(
        'unsupported WAV encoding: formatTag=$formatTag bits=$bits');
  }
  final bytesPerSample = bits ~/ 8;
  final frameBytes = channels * bytesPerSample;
  final frames = dataSize ~/ frameBytes;
  return WavInfo(
    formatTag: formatTag,
    channels: channels,
    sampleRate: sampleRate,
    bitsPerSample: bits,
    blockAlign: blockAlign == null || blockAlign == 0 ? frameBytes : blockAlign,
    dataOffset: dataOffset,
    dataSize: frames * frameBytes,
    frames: frames,
  );
}

/// Decodes a RIFF/WAVE byte stream into planar float channels.
///
/// Integer PCM is divided by its full-scale magnitude (`2^(bits-1)`) so
/// `-32768` maps to `-1.0`; float WAV values are passed through unchanged.
PcmBuffer decodeWav(Uint8List bytes) {
  final info = readWavInfo(bytes);
  final bd = ByteData.view(bytes.buffer, bytes.offsetInBytes, bytes.lengthInBytes);
  final channels =
      List<Float32List>.generate(info.channels, (_) => Float32List(info.frames));
  final bytesPerSample = info.bytesPerSample;
  final frameBytes = info.channels * bytesPerSample;
  final base = info.dataOffset;
  for (var f = 0; f < info.frames; f++) {
    final frameOffset = base + f * frameBytes;
    for (var c = 0; c < info.channels; c++) {
      final off = frameOffset + c * bytesPerSample;
      double value;
      if (info.isFloat) {
        value = bd.getFloat32(off, Endian.little);
      } else {
        switch (info.bitsPerSample) {
          case 8:
            value = (bytes[off] - 128) / 128.0;
            break;
          case 16:
            value = bd.getInt16(off, Endian.little) / 32768.0;
            break;
          case 24:
            var raw = bytes[off] | (bytes[off + 1] << 8) | (bytes[off + 2] << 16);
            if ((raw & 0x800000) != 0) raw -= 0x1000000;
            value = raw / 8388608.0;
            break;
          case 32:
            value = bd.getInt32(off, Endian.little) / 2147483648.0;
            break;
          default:
            throw FormatException('unsupported PCM bit depth ${info.bitsPerSample}');
        }
      }
      channels[c][f] = value;
    }
  }
  return PcmBuffer._(
      info.sampleRate, List<Float32List>.unmodifiable(channels));
}

/// Linear-interpolation resampling over planar channel data.
List<Float32List> resampleChannelData(
  List<Float32List> channels,
  int sourceSampleRate,
  int targetSampleRate,
) {
  if (sourceSampleRate <= 0) {
    throw ArgumentError.value(sourceSampleRate, 'sourceSampleRate');
  }
  if (targetSampleRate <= 0) {
    throw ArgumentError.value(targetSampleRate, 'targetSampleRate');
  }
  if (channels.isEmpty) return const <Float32List>[];
  final inFrames = channels.first.length;
  for (var c = 1; c < channels.length; c++) {
    if (channels[c].length != inFrames) {
      throw ArgumentError('all channels must have the same frame count');
    }
  }
  if (sourceSampleRate == targetSampleRate) {
    return <Float32List>[for (final c in channels) Float32List.fromList(c)];
  }
  final outFrames = (inFrames * targetSampleRate / sourceSampleRate).round();
  final out = List<Float32List>.generate(
      channels.length, (_) => Float32List(outFrames));
  if (inFrames == 0) return out;
  if (inFrames == 1) {
    for (var c = 0; c < channels.length; c++) {
      out[c].fillRange(0, outFrames, channels[c][0]);
    }
    return out;
  }
  final ratio = sourceSampleRate / targetSampleRate;
  for (var c = 0; c < channels.length; c++) {
    final src = channels[c];
    final dst = out[c];
    for (var i = 0; i < outFrames; i++) {
      final pos = i * ratio;
      if (pos >= inFrames - 1) {
        dst[i] = src[inFrames - 1];
        continue;
      }
      final i0 = pos.floor();
      final frac = pos - i0;
      final a = src[i0];
      final b = src[i0 + 1];
      dst[i] = a + (b - a) * frac;
    }
  }
  return out;
}

/// Adds [source] into [target], converting channel counts on the fly.
///
/// `speakers` interpretation (default, matching WebAudio's default):
/// * same channel count: direct sum
/// * mono -> stereo: duplicated to L/R with unity gain
/// * stereo -> mono: `0.5 * (L + R)`
/// * mono -> more than 2 channels: duplicated to every channel
/// * stereo -> more than 2 channels: copied to the first two, rest silent
/// * 4 -> 2 (L, R, SL, SR): `L + 0.5*SL`, `R + 0.5*SR`
/// * 6 -> 2 (L, R, C, LFE, SL, SR): `L + 0.7071*C + 0.5*SL`,
///   `R + 0.7071*C + 0.5*SR` (LFE dropped)
/// * anything -> mono (>2 channels): arithmetic mean of all channels
/// * other multi-channel mismatches: copy the matching channels, drop extras
///   or zero-fill (no silent matrix claims beyond the cases above).
///
/// `discrete` interpretation copies/drops channels by index without mixing.
void addRemixedChannels(
  List<Float32List> target,
  List<Float32List> source, {
  String interpretation = 'speakers',
}) {
  final dstN = target.length;
  final srcN = source.length;
  if (dstN == 0 || srcN == 0) return;
  final frames = math.min(target[0].length, source[0].length);
  if (frames <= 0) return;

  if (srcN == dstN) {
    for (var c = 0; c < dstN; c++) {
      final t = target[c];
      final s = source[c];
      for (var i = 0; i < frames; i++) {
        t[i] += s[i];
      }
    }
    return;
  }

  if (interpretation == 'discrete') {
    final n = math.min(srcN, dstN);
    for (var c = 0; c < n; c++) {
      final t = target[c];
      final s = source[c];
      for (var i = 0; i < frames; i++) {
        t[i] += s[i];
      }
    }
    return;
  }

  if (dstN == 1) {
    if (srcN == 2) {
      final a = source[0];
      final b = source[1];
      final t = target[0];
      for (var i = 0; i < frames; i++) {
        t[i] += 0.5 * (a[i] + b[i]);
      }
    } else {
      final gain = 1.0 / srcN;
      final t = target[0];
      for (var c = 0; c < srcN; c++) {
        final s = source[c];
        for (var i = 0; i < frames; i++) {
          t[i] += s[i] * gain;
        }
      }
    }
    return;
  }

  if (srcN == 1) {
    final s = source[0];
    for (var c = 0; c < dstN; c++) {
      final t = target[c];
      for (var i = 0; i < frames; i++) {
        t[i] += s[i];
      }
    }
    return;
  }

  if (dstN == 2) {
    final tL = target[0];
    final tR = target[1];
    if (srcN == 4) {
      final l = source[0];
      final r = source[1];
      final sl = source[2];
      final sr = source[3];
      for (var i = 0; i < frames; i++) {
        tL[i] += l[i] + 0.5 * sl[i];
        tR[i] += r[i] + 0.5 * sr[i];
      }
      return;
    }
    if (srcN == 6) {
      final l = source[0];
      final r = source[1];
      final c = source[2];
      final sl = source[4];
      final sr = source[5];
      for (var i = 0; i < frames; i++) {
        tL[i] += l[i] + 0.7071067811865476 * c[i] + 0.5 * sl[i];
        tR[i] += r[i] + 0.7071067811865476 * c[i] + 0.5 * sr[i];
      }
      return;
    }
    final l = source[0];
    final r = source[1];
    for (var i = 0; i < frames; i++) {
      tL[i] += l[i];
      tR[i] += r[i];
    }
    for (var c = 2; c < srcN; c++) {
      final s = source[c];
      final gain = c == 2 ? 0.7071067811865476 : 0.5;
      for (var i = 0; i < frames; i++) {
        tL[i] += s[i] * gain;
        tR[i] += s[i] * gain;
      }
    }
    return;
  }

  // dstN > 2 (or other combinations): straight one-to-one copy of the
  // overlapping channels; up-mix from stereo leaves surround channels silent.
  if (srcN == 2) {
    for (var c = 0; c < 2 && c < dstN; c++) {
      final t = target[c];
      final s = source[c];
      for (var i = 0; i < frames; i++) {
        t[i] += s[i];
      }
    }
    return;
  }
  final n = math.min(srcN, dstN);
  for (var c = 0; c < n; c++) {
    final t = target[c];
    final s = source[c];
    for (var i = 0; i < frames; i++) {
      t[i] += s[i];
    }
  }
}

/// Allocates remixed channel buffers for [channels]; see
/// [addRemixedChannels] for the mixing rules.
List<Float32List> remixChannelData(
  List<Float32List> channels,
  int targetChannels, {
  String interpretation = 'speakers',
}) {
  if (targetChannels <= 0) {
    throw ArgumentError.value(targetChannels, 'targetChannels', 'must be > 0');
  }
  if (channels.isEmpty) {
    throw ArgumentError.value(channels.length, 'channels', 'must be > 0');
  }
  final frames = channels.first.length;
  final target =
      List<Float32List>.generate(targetChannels, (_) => Float32List(frames));
  addRemixedChannels(target, channels, interpretation: interpretation);
  return target;
}
