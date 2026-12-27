import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/drm/drm_downloader.dart';

void main() {
  test('codec support matrix covers required video and audio codecs', () {
    final names = kDrmCodecSupportMatrix.map((e) => e.name).toList();
    expect(names, [
      'H.264/AVC',
      'HEVC/H.265',
      'VP9',
      'AV1',
      'AAC',
      'Opus',
      'AC-3',
      'E-AC-3',
    ]);
    expect(kDrmCodecSupportMatrix.where((e) => e.isVideo).length, 4);
    expect(kDrmCodecSupportMatrix.where((e) => e.isAudio).length, 4);
    expect(describeDrmCodecMatrix(), contains('H.264/AVC'));
    expect(describeDrmCodecMatrix(), contains('E-AC-3'));
  });

  test('classifyDrmCodec recognizes RFC6381 / HLS / FFmpeg names', () {
    expect(classifyDrmCodec('avc1.64001f'), DrmCodecFamily.avc);
    expect(classifyDrmCodec('avc3.42E01E'), DrmCodecFamily.avc);
    expect(classifyDrmCodec('h264'), DrmCodecFamily.avc);
    expect(classifyDrmCodec('hvc1.1.6.L93.B0'), DrmCodecFamily.hevc);
    expect(classifyDrmCodec('hev1.1.6.L93.B0'), DrmCodecFamily.hevc);
    expect(classifyDrmCodec('hevc'), DrmCodecFamily.hevc);
    expect(classifyDrmCodec('vp09.00.10.08'), DrmCodecFamily.vp9);
    expect(classifyDrmCodec('vp9'), DrmCodecFamily.vp9);
    expect(classifyDrmCodec('av01.0.04M.08'), DrmCodecFamily.av1);
    expect(classifyDrmCodec('av1'), DrmCodecFamily.av1);
    expect(classifyDrmCodec('mp4a.40.2'), DrmCodecFamily.aac);
    expect(classifyDrmCodec('aac'), DrmCodecFamily.aac);
    expect(classifyDrmCodec('opus'), DrmCodecFamily.opus);
    expect(classifyDrmCodec('ac-3'), DrmCodecFamily.ac3);
    expect(classifyDrmCodec('ac3'), DrmCodecFamily.ac3);
    expect(classifyDrmCodec('ec-3'), DrmCodecFamily.eac3);
    expect(classifyDrmCodec('eac3'), DrmCodecFamily.eac3);
    expect(classifyDrmCodec('stpp'), DrmCodecFamily.unknown);
    expect(classifyDrmCodec('wvtt'), DrmCodecFamily.unknown);
    expect(parseCodecList('avc1.64001f, mp4a.40.2'), ['avc1.64001f', 'mp4a.40.2']);
    expect(parseCodecList('"hvc1.1.6.L93.B0" opus'), ['hvc1.1.6.l93.b0', 'opus']);
  });

  test('validateDrmCodecs detects FFmpeg decoder availability', () {
    const probe = FfmpegDecoderProbe(
      ffmpegAvailable: true,
      decoders: {'h264', 'hevc', 'aac', 'opus', 'ac3'},
    );
    final ok = validateDrmCodecs(
      'avc1.64001f,hvc1.1.6.L93.B0,mp4a.40.2,opus,ac-3',
      probe: probe,
    );
    expect(ok.ok, isTrue);
    expect(ok.ffmpegProbed, isTrue);
    expect(ok.hasVideo, isTrue);
    expect(ok.hasAudio, isTrue);
    expect(ok.families, containsAll([
      DrmCodecFamily.avc,
      DrmCodecFamily.hevc,
      DrmCodecFamily.aac,
      DrmCodecFamily.opus,
      DrmCodecFamily.ac3,
    ]));

    final missing = validateDrmCodecs('avc1.64001f,av01.0.04M.08,ec-3',
        probe: probe);
    expect(missing.ok, isFalse);
    expect(missing.unsupportedByFfmpeg,
        containsAll([DrmCodecFamily.av1, DrmCodecFamily.eac3]));
    expect(missing.unknownCodecs, isEmpty);

    final unknown = validateDrmCodecs('avc1.64001f,stpp', probe: probe);
    expect(unknown.unknownCodecs, ['stpp']);
    expect(unknown.ok, isFalse);
  });

  test('FFmpeg flags: hvc1 tag for HEVC, strict experimental for Opus/VP9', () {
    expect(ffmpegCodecArgs('avc1.64001f,mp4a.40.2'), isEmpty);
    expect(ffmpegCodecArgs('hvc1.1.6.L93.B0'), ['-tag:v', 'hvc1']);
    expect(ffmpegCodecArgs('opus'), ['-strict', '-2']);
    expect(ffmpegCodecArgs('vp09.00.10.08'), ['-strict', '-2']);
    expect(ffmpegCodecArgs('hvc1.1.6.L93.B0,opus'),
        ['-tag:v', 'hvc1', '-strict', '-2']);
    expect(ffmpegCodecArgs('av01.0.04M.08,ec-3'), isEmpty);
  });

  test('probeFfmpegDecoders handles missing ffmpeg gracefully', () {
    final probe = probeFfmpegDecoders(ffmpegPath: '/nonexistent/ffmpeg');
    expect(probe.ffmpegAvailable, isFalse);
    // Known matrix codecs are allowed when FFmpeg cannot be probed.
    expect(probe.supportsFamily(DrmCodecFamily.hevc), isTrue);
    final validation = validateDrmCodecs('hvc1.1.6.L93.B0,ec-3', probe: probe);
    expect(validation.unsupportedByFfmpeg, isEmpty);
    expect(validation.ffmpegProbed, isFalse);
  });
}
