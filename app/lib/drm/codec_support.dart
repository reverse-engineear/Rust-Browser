// DRM downloader codec support matrix + FFmpeg capability probing.
//
// Supported codec families (DASH `@codecs`, HLS `CODECS`, MP4 sample entries):
//
//   Video                          Feature codecs          FFmpeg decoders
//   -----------------------------  ----------------------  ---------------------
//   H.264 / AVC (avc1/avc3)        avc1.42E01E, avc1.64001f h264
//   HEVC (hvc1/hev1/dvh1/dvhe)     hvc1.1.6.L93.B0         hevc
//   VP9 (vp09/vp9)                 vp09.00.10.08           vp9, libvpx-vp9
//   AV1 (av01)                     av01.0.04M.08           libdav1d, av1, libaom-av1
//   AAC (mp4a.40.x)                mp4a.40.2               aac
//   Opus (opus)                    opus                    opus, libopus
//   Dolby Digital AC-3 (ac-3)      ac-3                    ac3
//   Dolby Digital Plus (ec-3)      ec-3                    eac3
//
// `probeFfmpegDecoders` inspects `ffmpeg -hide_banner -decoders` so callers
// can detect missing decoders. `ffmpegCodecArgs` returns the extra flags
// needed when stream-copying codecs into MP4 (HEVC `hvc1` tag, experimental
// strict mode for Opus/VP9 in MP4). The Rust engine's drm.rs mirrors this
// matrix and applies the same flags when remuxing/muxing.

import 'dart:io';

enum DrmCodecFamily {
  avc,
  hevc,
  vp9,
  av1,
  aac,
  opus,
  ac3,
  eac3,
  unknown,
}

class CodecSupportInfo {
  final DrmCodecFamily family;
  final String name;
  final bool isVideo;
  final List<String> codecStrings;
  final List<String> ffmpegDecoders;
  final List<String> sampleEntries;
  final bool drmCbcsSupported;

  const CodecSupportInfo({
    required this.family,
    required this.name,
    required this.isVideo,
    required this.codecStrings,
    required this.ffmpegDecoders,
    required this.sampleEntries,
    this.drmCbcsSupported = true,
  });

  bool get isAudio => !isVideo;
}

const List<CodecSupportInfo> kDrmCodecSupportMatrix = <CodecSupportInfo>[
  CodecSupportInfo(
    family: DrmCodecFamily.avc,
    name: 'H.264/AVC',
    isVideo: true,
    codecStrings: ['avc1', 'avc3', 'h264', 'avc'],
    ffmpegDecoders: ['h264'],
    sampleEntries: ['avc1', 'avc3'],
  ),
  CodecSupportInfo(
    family: DrmCodecFamily.hevc,
    name: 'HEVC/H.265',
    isVideo: true,
    codecStrings: ['hvc1', 'hev1', 'dvh1', 'dvhe', 'hevc', 'h265'],
    ffmpegDecoders: ['hevc'],
    sampleEntries: ['hvc1', 'hev1'],
  ),
  CodecSupportInfo(
    family: DrmCodecFamily.vp9,
    name: 'VP9',
    isVideo: true,
    codecStrings: ['vp09', 'vp9'],
    ffmpegDecoders: ['vp9', 'libvpx-vp9'],
    sampleEntries: ['vp09'],
  ),
  CodecSupportInfo(
    family: DrmCodecFamily.av1,
    name: 'AV1',
    isVideo: true,
    codecStrings: ['av01', 'av1'],
    ffmpegDecoders: ['libdav1d', 'av1', 'libaom-av1'],
    sampleEntries: ['av01'],
  ),
  CodecSupportInfo(
    family: DrmCodecFamily.aac,
    name: 'AAC',
    isVideo: false,
    codecStrings: ['mp4a', 'aac'],
    ffmpegDecoders: ['aac'],
    sampleEntries: ['mp4a'],
  ),
  CodecSupportInfo(
    family: DrmCodecFamily.opus,
    name: 'Opus',
    isVideo: false,
    codecStrings: ['opus'],
    ffmpegDecoders: ['opus', 'libopus'],
    sampleEntries: ['Opus'],
  ),
  CodecSupportInfo(
    family: DrmCodecFamily.ac3,
    name: 'AC-3',
    isVideo: false,
    codecStrings: ['ac-3', 'ac3'],
    ffmpegDecoders: ['ac3'],
    sampleEntries: ['ac-3'],
  ),
  CodecSupportInfo(
    family: DrmCodecFamily.eac3,
    name: 'E-AC-3',
    isVideo: false,
    codecStrings: ['ec-3', 'eac3'],
    ffmpegDecoders: ['eac3'],
    sampleEntries: ['ec-3'],
  ),
];

CodecSupportInfo? codecSupportInfo(DrmCodecFamily family) {
  for (final info in kDrmCodecSupportMatrix) {
    if (info.family == family) return info;
  }
  return null;
}

/// Split an HLS/DASH codec list (`"avc1.64001f,mp4a.40.2"` or space-separated)
/// into normalized lowercase codec strings.
List<String> parseCodecList(String codecs) {
  final out = <String>[];
  for (final raw in codecs.split(RegExp(r'[,\s]+'))) {
    var c = raw.trim();
    if (c.length >= 2 &&
        ((c.startsWith('"') && c.endsWith('"')) ||
            (c.startsWith("'") && c.endsWith("'")))) {
      c = c.substring(1, c.length - 1).trim();
    }
    c = c.toLowerCase();
    if (c.isNotEmpty) out.add(c);
  }
  return out;
}

/// Classify a single codec string (RFC 6381 `avc1.64001f`, `hvc1...`, etc.).
DrmCodecFamily classifyDrmCodec(String codec) {
  final c = codec.trim().toLowerCase();
  if (c.isEmpty) return DrmCodecFamily.unknown;
  if (c.startsWith('avc1') || c.startsWith('avc3') || c == 'h264' || c == 'avc') {
    return DrmCodecFamily.avc;
  }
  if (c.startsWith('hvc1') ||
      c.startsWith('hev1') ||
      c.startsWith('dvh1') ||
      c.startsWith('dvhe') ||
      c == 'hevc' ||
      c == 'h265' ||
      c == 'hevc') {
    return DrmCodecFamily.hevc;
  }
  if (c.startsWith('vp09') || c == 'vp9' || c.startsWith('vp9.')) {
    return DrmCodecFamily.vp9;
  }
  if (c.startsWith('av01') || c == 'av1') return DrmCodecFamily.av1;
  if (c.startsWith('mp4a') || c == 'aac') return DrmCodecFamily.aac;
  if (c.startsWith('opus')) return DrmCodecFamily.opus;
  if (c == 'ac-3' || c.startsWith('ac-3.') || c == 'ac3' || c.startsWith('ac3.')) {
    return DrmCodecFamily.ac3;
  }
  if (c == 'ec-3' || c.startsWith('ec-3.') || c == 'eac3' || c.startsWith('eac3.')) {
    return DrmCodecFamily.eac3;
  }
  return DrmCodecFamily.unknown;
}

class FfmpegDecoderProbe {
  final bool ffmpegAvailable;
  final Set<String> decoders;
  final String? error;

  const FfmpegDecoderProbe({
    required this.ffmpegAvailable,
    this.decoders = const {},
    this.error,
  });

  bool hasDecoder(String name) => decoders.contains(name.toLowerCase());
  bool hasAnyDecoder(Iterable<String> names) =>
      names.any((n) => hasDecoder(n));

  bool supportsFamily(DrmCodecFamily family) {
    final info = codecSupportInfo(family);
    if (info == null) return false;
    if (!ffmpegAvailable) return true; // cannot probe; allow known matrix
    return hasAnyDecoder(info.ffmpegDecoders);
  }
}

/// Probe `ffmpeg -hide_banner -decoders` synchronously. If FFmpeg is missing,
/// returns `ffmpegAvailable=false` and callers fall back to the static matrix.
FfmpegDecoderProbe probeFfmpegDecoders({String ffmpegPath = 'ffmpeg'}) {
  try {
    final result = Process.runSync(
      ffmpegPath,
      const ['-hide_banner', '-decoders'],
      stdoutEncoding: systemEncoding,
      stderrEncoding: systemEncoding,
    );
    if (result.exitCode != 0) {
      return FfmpegDecoderProbe(
        ffmpegAvailable: false,
        error: 'ffmpeg exited ${result.exitCode}',
      );
    }
    final decoders = <String>{};
    for (final line in (result.stdout as String).split('\n')) {
      final m = RegExp(r'^\s*[A-Z.]{6}\s+([A-Za-z0-9_\-]+)').firstMatch(line);
      if (m != null) {
        decoders.add(m.group(1)!.toLowerCase());
      }
    }
    return FfmpegDecoderProbe(ffmpegAvailable: true, decoders: decoders);
  } catch (e) {
    return FfmpegDecoderProbe(ffmpegAvailable: false, error: '$e');
  }
}

class DrmCodecValidationResult {
  final List<String> codecs;
  final List<DrmCodecFamily> families;
  final List<String> unknownCodecs;
  final List<DrmCodecFamily> unsupportedByFfmpeg;
  final bool ffmpegProbed;
  final List<String> ffmpegArgs;

  const DrmCodecValidationResult({
    required this.codecs,
    required this.families,
    required this.unknownCodecs,
    required this.unsupportedByFfmpeg,
    required this.ffmpegProbed,
    required this.ffmpegArgs,
  });

  bool get ok => unknownCodecs.isEmpty && unsupportedByFfmpeg.isEmpty;
  bool get hasAudio => families.any(
      (f) => f != DrmCodecFamily.unknown && !codecSupportInfo(f)!.isVideo);
  bool get hasVideo => families.any(
      (f) => f != DrmCodecFamily.unknown && codecSupportInfo(f)!.isVideo);
}

/// Validate a manifest codec string against the support matrix and optional
/// FFmpeg decoder probe.
DrmCodecValidationResult validateDrmCodecs(
  String codecString, {
  FfmpegDecoderProbe? probe,
  bool probeFfmpeg = false,
}) {
  final codecs = parseCodecList(codecString);
  final families = <DrmCodecFamily>[];
  final unknown = <String>[];
  final unsupported = <DrmCodecFamily>[];
  final effectiveProbe = probe ?? (probeFfmpeg ? probeFfmpegDecoders() : null);
  for (final c in codecs) {
    final fam = classifyDrmCodec(c);
    if (fam == DrmCodecFamily.unknown) {
      unknown.add(c);
      continue;
    }
    if (!families.contains(fam)) {
      families.add(fam);
      if (effectiveProbe != null && !effectiveProbe.supportsFamily(fam)) {
        unsupported.add(fam);
      }
    }
  }
  return DrmCodecValidationResult(
    codecs: codecs,
    families: families,
    unknownCodecs: unknown,
    unsupportedByFfmpeg: unsupported,
    ffmpegProbed: effectiveProbe?.ffmpegAvailable ?? false,
    ffmpegArgs: ffmpegCodecArgsForFamilies(families),
  );
}

/// Extra FFmpeg flags for MP4 remux/mux with these codecs.
List<String> ffmpegCodecArgsForFamilies(Iterable<DrmCodecFamily> families) {
  final args = <String>[];
  void addUnique(String flag, String value) {
    for (var i = 0; i + 1 < args.length; i += 2) {
      if (args[i] == flag && args[i + 1] == value) return;
    }
    args.add(flag);
    args.add(value);
  }

  for (final f in families) {
    switch (f) {
      case DrmCodecFamily.hevc:
        // Apple-compatible HEVC tag in MP4.
        addUnique('-tag:v', 'hvc1');
        break;
      case DrmCodecFamily.opus:
      case DrmCodecFamily.vp9:
        // Opus / VP9 in MP4 are experimental in FFmpeg.
        addUnique('-strict', '-2');
        break;
      case DrmCodecFamily.avc:
      case DrmCodecFamily.av1:
      case DrmCodecFamily.aac:
      case DrmCodecFamily.ac3:
      case DrmCodecFamily.eac3:
      case DrmCodecFamily.unknown:
        break;
    }
  }
  return args;
}

List<String> ffmpegCodecArgs(String codecString) {
  final families = parseCodecList(codecString)
      .map(classifyDrmCodec)
      .where((f) => f != DrmCodecFamily.unknown)
      .toSet();
  return ffmpegCodecArgsForFamilies(families);
}

/// Human-readable matrix used for logs/UI diagnostics.
String describeDrmCodecMatrix() {
  final sb = StringBuffer('DRM codec support matrix:\n');
  for (final info in kDrmCodecSupportMatrix) {
    sb.writeln('  ${info.name} [${info.isVideo ? "video" : "audio"}]: '
        'strings=${info.codecStrings.join("/")} '
        'ffmpeg=${info.ffmpegDecoders.join("/")} '
        'cbcs=${info.drmCbcsSupported ? "yes" : "no"}');
  }
  return sb.toString().trimRight();
}
