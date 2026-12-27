// Media capability probing, external DRM key validation, and the platform
// playback backend abstraction.
//
// The Rust engine exports `media_codec_capabilities_json()` (FFmpeg
// `-decoders` / `-demuxers` probing plus honest DRM/platform-CDM status) and
// `media_codec_capabilities_free_string`. The FFI lookup is lazy and optional:
// an older engine library degrades to a conservative fallback capability set.

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import '../engine/engine.dart';

// ---------------------------------------------------------------------------
// External content key model (EME/CDM -> FFmpeg CENC decrypt)
// ---------------------------------------------------------------------------

/// A 16-byte key id + 16-byte content key pair supplied by an EME/CDM license
/// or a host app. Both values are normalized to lowercase 32-char hex.
class MediaDrmKey {
  final String kidHex;
  final String keyHex;

  const MediaDrmKey._({required this.kidHex, required this.keyHex});

  factory MediaDrmKey.parse(String kidHex, String keyHex) {
    return MediaDrmKey._(
      kidHex: _normalizeHex16(kidHex, 'key id'),
      keyHex: _normalizeHex16(keyHex, 'content key'),
    );
  }

  static String _normalizeHex16(String value, String what) {
    final trimmed = value.trim();
    var stripped = trimmed;
    if (stripped.startsWith('0x') || stripped.startsWith('0X')) {
      stripped = stripped.substring(2);
    }
    if (stripped.length != 32) {
      throw FormatException(
        '$what must be 16 bytes (32 hex chars), got ${stripped.length} chars',
        value,
      );
    }
    if (!RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(stripped)) {
      throw FormatException('$what must be hexadecimal', value);
    }
    return stripped.toLowerCase();
  }

  Uint8List get kidBytes => _hexToBytes(kidHex);
  Uint8List get keyBytes => _hexToBytes(keyHex);

  static Uint8List _hexToBytes(String hex) {
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  @override
  String toString() => 'MediaDrmKey(kid: $kidHex)';
}

// ---------------------------------------------------------------------------
// Capability models
// ---------------------------------------------------------------------------

class DrmKeySystemCapability {
  final String name;
  final bool available;
  final String mode;
  final bool externalKeys;
  final bool decrypt;
  final bool platformCdm;
  final bool softwareCdm;
  final String notes;

  const DrmKeySystemCapability({
    required this.name,
    required this.available,
    required this.mode,
    required this.externalKeys,
    required this.decrypt,
    required this.platformCdm,
    required this.softwareCdm,
    required this.notes,
  });

  bool get usesExternalKeys => available && externalKeys;

  factory DrmKeySystemCapability.fromJson(
    String name,
    Map<String, dynamic> j,
  ) {
    final available = _asBool(j['available']);
    final mode = j['mode']?.toString() ??
        (available ? 'external_keys' : 'none');
    return DrmKeySystemCapability(
      name: name,
      available: available,
      mode: mode,
      externalKeys: j.containsKey('externalKeys')
          ? _asBool(j['externalKeys'])
          : available,
      decrypt: j.containsKey('decrypt') ? _asBool(j['decrypt']) : available,
      platformCdm: _asBool(j['platformCdm']),
      softwareCdm: _asSoftwareCdm(j['softwareCdm']),
      notes: j['notes']?.toString() ?? '',
    );
  }

  factory DrmKeySystemCapability.unavailable(String name) {
    return DrmKeySystemCapability(
      name: name,
      available: false,
      mode: 'none',
      externalKeys: false,
      decrypt: false,
      platformCdm: false,
      softwareCdm: false,
      notes: 'capability probe unavailable',
    );
  }

  static bool _asSoftwareCdm(dynamic value) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) {
      final v = value.trim().toLowerCase();
      return v.isNotEmpty && v != 'false' && v != 'none' && v != '0';
    }
    return false;
  }
}

class MediaCodecCapabilities {
  final String backend;
  final bool ffmpegAvailable;
  final Map<String, bool> video;
  final Map<String, bool> audio;
  final Map<String, bool> containers;
  final Map<String, DrmKeySystemCapability> drm;
  final bool platformCdmAvailable;
  final List<String> platformCdmSystems;
  final String platformCdmNote;
  final bool supportsEncryptedMse;
  final String notes;

  const MediaCodecCapabilities({
    required this.backend,
    required this.ffmpegAvailable,
    required this.video,
    required this.audio,
    required this.containers,
    required this.drm,
    required this.platformCdmAvailable,
    required this.platformCdmSystems,
    required this.platformCdmNote,
    required this.supportsEncryptedMse,
    required this.notes,
  });

  /// Conservative capability set used when the engine library lacks the
  /// capability symbols or returns malformed JSON.
  factory MediaCodecCapabilities.fallback() {
    final video = <String, bool>{
      for (final k in const ['h264', 'hevc', 'vp8', 'vp9', 'av1']) k: false,
    };
    final audio = <String, bool>{
      for (final k in const ['aac', 'opus', 'mp3', 'ac3', 'eac3', 'flac'])
        k: false,
    };
    final containers = <String, bool>{
      for (final k in const ['mp4', 'webm', 'mkv', 'hls', 'dash']) k: false,
    };
    final drm = <String, DrmKeySystemCapability>{
      for (final k in const ['widevine', 'fairplay', 'playready'])
        k: DrmKeySystemCapability.unavailable(k),
    };
    return MediaCodecCapabilities(
      backend: 'unavailable',
      ffmpegAvailable: false,
      video: Map.unmodifiable(video),
      audio: Map.unmodifiable(audio),
      containers: Map.unmodifiable(containers),
      drm: Map.unmodifiable(drm),
      platformCdmAvailable: false,
      platformCdmSystems: const [],
      platformCdmNote: 'capability probe unavailable',
      supportsEncryptedMse: false,
      notes: 'fallback: native capability symbols unavailable',
    );
  }

  factory MediaCodecCapabilities.fromJsonString(String raw) {
    if (raw.trim().isEmpty) return MediaCodecCapabilities.fallback();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return MediaCodecCapabilities.fromJson(decoded);
      }
      if (decoded is Map) {
        return MediaCodecCapabilities.fromJson(
          Map<String, dynamic>.from(decoded),
        );
      }
    } catch (_) {
      // Malformed native payload -> graceful fallback below.
    }
    return MediaCodecCapabilities.fallback();
  }

  factory MediaCodecCapabilities.fromJson(Map<String, dynamic> j) {
    final drm = <String, DrmKeySystemCapability>{};
    final rawDrm = j['drm'];
    if (rawDrm is Map) {
      rawDrm.forEach((key, value) {
        final name = key.toString().toLowerCase();
        if (value is Map<String, dynamic>) {
          drm[name] = DrmKeySystemCapability.fromJson(name, value);
        } else if (value is Map) {
          drm[name] = DrmKeySystemCapability.fromJson(
            name,
            Map<String, dynamic>.from(value),
          );
        } else if (value is bool) {
          drm[name] = DrmKeySystemCapability(
            name: name,
            available: value,
            mode: value ? 'external_keys' : 'none',
            externalKeys: value,
            decrypt: value,
            platformCdm: false,
            softwareCdm: false,
            notes: '',
          );
        }
      });
    }
    var platformCdmAvailable = false;
    var platformCdmNote = '';
    final systems = <String>[];
    final rawPlatform = j['platformCdm'];
    if (rawPlatform is Map) {
      platformCdmAvailable = _asBool(rawPlatform['available']);
      platformCdmNote = rawPlatform['note']?.toString() ?? '';
      final rawSystems = rawPlatform['systems'];
      if (rawSystems is List) {
        for (final s in rawSystems) {
          final name = s?.toString().trim() ?? '';
          if (name.isNotEmpty) systems.add(name);
        }
      }
    }
    return MediaCodecCapabilities(
      backend: j['backend']?.toString() ?? 'unknown',
      ffmpegAvailable: _asBool(j['ffmpegAvailable']),
      video: Map.unmodifiable(_parseBoolMap(j['video'])),
      audio: Map.unmodifiable(_parseBoolMap(j['audio'])),
      containers: Map.unmodifiable(_parseBoolMap(j['containers'])),
      drm: Map.unmodifiable(drm),
      platformCdmAvailable: platformCdmAvailable,
      platformCdmSystems: List.unmodifiable(systems),
      platformCdmNote: platformCdmNote,
      supportsEncryptedMse: _asBool(j['supportsEncryptedMse']),
      notes: j['notes']?.toString() ?? '',
    );
  }

  static Map<String, bool> _parseBoolMap(dynamic value) {
    final out = <String, bool>{};
    if (value is Map) {
      value.forEach((k, v) {
        final key = k.toString().toLowerCase();
        if (v is bool) {
          out[key] = v;
        } else if (v is num) {
          out[key] = v != 0;
        } else if (v is String) {
          out[key] = v.toLowerCase() == 'true' || v == '1';
        }
      });
    }
    return out;
  }

  bool get available => ffmpegAvailable;

  String get backendLabel {
    if (backend == 'ffmpeg') return ffmpegAvailable ? 'FFmpeg' : 'FFmpeg (unavailable)';
    if (backend == 'unavailable') return 'Unavailable';
    return backend;
  }

  bool supportsVideo(String codec) => _lookup(video, codec, _videoAliases);
  bool supportsAudio(String codec) => _lookup(audio, codec, _audioAliases);
  bool supportsContainer(String container) =>
      _lookup(containers, container, const <String, String>{});

  DrmKeySystemCapability? drmSystem(String name) =>
      drm[name.trim().toLowerCase()];

  bool supportsDrm(String name, {bool externalKeysOnly = false}) {
    final status = drmSystem(name);
    if (status == null || !status.available) return false;
    return externalKeysOnly ? status.externalKeys : true;
  }

  bool get anyPlatformCdm =>
      platformCdmAvailable || drm.values.any((d) => d.platformCdm);

  List<String> get supportedVideoCodecs =>
      video.entries.where((e) => e.value).map((e) => e.key).toList();

  List<String> get supportedAudioCodecs =>
      audio.entries.where((e) => e.value).map((e) => e.key).toList();

  List<String> get supportedContainers =>
      containers.entries.where((e) => e.value).map((e) => e.key).toList();

  List<String> get externalKeyDrmSystems => drm.values
      .where((d) => d.usesExternalKeys)
      .map((d) => d.name)
      .toList();

  static const Map<String, String> _videoAliases = <String, String>{
    'avc': 'h264',
    'avc1': 'h264',
    'h.264': 'h264',
    'h264': 'h264',
    'hevc': 'hevc',
    'hvc1': 'hevc',
    'h.265': 'hevc',
    'vp8': 'vp8',
    'vp9': 'vp9',
    'av1': 'av1',
  };

  static const Map<String, String> _audioAliases = <String, String>{
    'aac': 'aac',
    'mp4a': 'aac',
    'opus': 'opus',
    'mp3': 'mp3',
    'ac3': 'ac3',
    'ac-3': 'ac3',
    'eac3': 'eac3',
    'ec3': 'eac3',
    'ec-3': 'eac3',
    'flac': 'flac',
  };

  static bool _lookup(
    Map<String, bool> map,
    String raw,
    Map<String, String> aliases,
  ) {
    final key = raw.trim().toLowerCase();
    if (key.isEmpty) return false;
    return map[aliases[key] ?? key] ?? false;
  }
}

bool _asBool(dynamic value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final v = value.trim().toLowerCase();
    return v == 'true' || v == '1' || v == 'yes';
  }
  return false;
}

// ---------------------------------------------------------------------------
// Native capability probe FFI
// ---------------------------------------------------------------------------

typedef _CapJsonC = Pointer<Uint8> Function();
typedef _CapJsonD = Pointer<Uint8> Function();
typedef _CapFreeC = Void Function(Pointer<Uint8>);
typedef _CapFreeD = void Function(Pointer<Uint8>);

class _CapabilitiesApi {
  final _CapJsonD _json;
  final _CapFreeD? _free;

  const _CapabilitiesApi(this._json, this._free);

  static _CapabilitiesApi? tryLoad() {
    try {
      final lib = engineLibrary();
      final json = lib.lookupFunction<_CapJsonC, _CapJsonD>(
        'media_codec_capabilities_json',
      );
      _CapFreeD? free;
      for (final name in const [
        'media_codec_capabilities_free_string',
        'mse_free_string',
      ]) {
        try {
          free = lib.lookupFunction<_CapFreeC, _CapFreeD>(name);
          break;
        } catch (_) {}
      }
      return _CapabilitiesApi(json, free);
    } catch (_) {
      return null;
    }
  }

  String readJson() {
    final ptr = _json();
    if (ptr == nullptr) return '';
    final bytes = <int>[];
    var i = 0;
    while (true) {
      final b = ptr[i];
      if (b == 0) break;
      bytes.add(b);
      i++;
    }
    final text = utf8.decode(bytes, allowMalformed: true);
    _free?.call(ptr);
    return text;
  }
}

_CapabilitiesApi? _capabilitiesApi;
bool _capabilitiesApiAttempted = false;
MediaCodecCapabilities? _cachedCapabilities;

_CapabilitiesApi? _loadCapabilitiesApi() {
  if (!_capabilitiesApiAttempted) {
    _capabilitiesApiAttempted = true;
    _capabilitiesApi = _CapabilitiesApi.tryLoad();
  }
  return _capabilitiesApi;
}

/// Probe the FFmpeg-backed capability matrix from the Rust engine. Gracefully
/// returns [MediaCodecCapabilities.fallback] when symbols are absent or the
/// payload cannot be parsed.
MediaCodecCapabilities probeMediaCodecCapabilities({bool refresh = false}) {
  if (!refresh && _cachedCapabilities != null) return _cachedCapabilities!;
  final api = _loadCapabilitiesApi();
  if (api == null) {
    _cachedCapabilities = MediaCodecCapabilities.fallback();
    return _cachedCapabilities!;
  }
  try {
    _cachedCapabilities = MediaCodecCapabilities.fromJsonString(api.readJson());
  } catch (_) {
    _cachedCapabilities = MediaCodecCapabilities.fallback();
  }
  return _cachedCapabilities!;
}

/// Clears cached capability probes/backend selection (tests only).
void resetMediaCapabilitiesForTesting() {
  _capabilitiesApiAttempted = false;
  _capabilitiesApi = null;
  _cachedCapabilities = null;
  MediaBackendRegistry.resetForTesting();
}

// ---------------------------------------------------------------------------
// Platform playback backend abstraction
// ---------------------------------------------------------------------------

class MediaBackendCapabilities {
  final String id;
  final String displayName;
  final String platform;
  final bool platformSupported;
  final bool available;
  final bool integrated;
  final bool supportsMse;
  final bool supportsEncryptedMse;
  final bool supportsExternalKeys;
  final bool supportsPlatformCdm;
  final String notes;

  const MediaBackendCapabilities({
    required this.id,
    required this.displayName,
    required this.platform,
    required this.platformSupported,
    required this.available,
    required this.integrated,
    required this.supportsMse,
    required this.supportsEncryptedMse,
    required this.supportsExternalKeys,
    required this.supportsPlatformCdm,
    required this.notes,
  });
}

/// A playback backend surface. The bundled implementation is FFmpeg software
/// decoding; native platform backends are described as capability descriptors
/// until their adapters are integrated.
abstract class PlatformMediaBackend {
  MediaBackendCapabilities get capabilities;
  MediaCodecCapabilities get codecCapabilities;

  String get id => capabilities.id;

  Future<void> play(String source, {Map<String, Object?>? options});

  Future<void> appendMse(
    Uint8List data, {
    String mime = 'video/mp4',
    int sourceBufferId = 1,
  });

  Future<void> addKey(String kidHex, String keyHex);

  Future<void> dispose();
}

String platformName() {
  if (Platform.isAndroid) return 'android';
  if (Platform.isWindows) return 'windows';
  if (Platform.isLinux) return 'linux';
  if (Platform.isMacOS) return 'macos';
  if (Platform.isIOS) return 'ios';
  return Platform.operatingSystem;
}

bool _envFlagIsZero(List<String> names) {
  final env = Platform.environment;
  for (final name in names) {
    if ((env[name] ?? '').trim() == '0') return true;
  }
  return false;
}

MediaBackendCapabilities ffmpegBackendCapabilities(
  MediaCodecCapabilities codecs,
) {
  final available = codecs.ffmpegAvailable;
  return MediaBackendCapabilities(
    id: 'ffmpeg',
    displayName: 'FFmpeg software',
    platform: platformName(),
    platformSupported: true,
    available: available,
    integrated: true,
    supportsMse: true,
    supportsEncryptedMse: codecs.supportsEncryptedMse || available,
    supportsExternalKeys: true,
    supportsPlatformCdm: false,
    notes: available
        ? 'FFmpeg subprocess decoder + CENC external-key decrypt'
        : 'FFmpeg unavailable or capability probe symbols missing',
  );
}

MediaBackendCapabilities exoPlayerBackendCapabilities() {
  final supported = Platform.isAndroid;
  final disabled = _envFlagIsZero(const [
        'MEDIA_EXOPLAYER',
        'EXOPLAYER_AVAILABLE',
      ]) ||
      (Platform.environment['MEDIA_BACKEND'] ?? '').toLowerCase() == 'ffmpeg';
  final available = supported && !disabled;
  return MediaBackendCapabilities(
    id: 'exoplayer',
    displayName: 'ExoPlayer / Media3',
    platform: 'android',
    platformSupported: supported,
    available: available,
    integrated: false,
    supportsMse: true,
    supportsEncryptedMse: true,
    supportsExternalKeys: true,
    supportsPlatformCdm: true,
    notes: !supported
        ? 'Android only; not present on ${platformName()}'
        : available
            ? 'Android Media3 platform detected; native adapter not bundled'
            : 'Disabled by environment on Android',
  );
}

MediaBackendCapabilities mediaFoundationBackendCapabilities() {
  final supported = Platform.isWindows;
  final disabled = _envFlagIsZero(const [
        'MEDIA_FOUNDATION',
        'WEBVIEW2_AVAILABLE',
      ]) ||
      (Platform.environment['MEDIA_BACKEND'] ?? '').toLowerCase() == 'ffmpeg';
  final available = supported && !disabled;
  return MediaBackendCapabilities(
    id: 'media_foundation',
    displayName: 'Media Foundation / WebView2',
    platform: 'windows',
    platformSupported: supported,
    available: available,
    integrated: false,
    supportsMse: true,
    supportsEncryptedMse: true,
    supportsExternalKeys: true,
    supportsPlatformCdm: true,
    notes: !supported
        ? 'Windows only; not present on ${platformName()}'
        : available
            ? 'Windows Media Foundation/WebView2 detected; native adapter not bundled'
            : 'Disabled by environment on Windows',
  );
}

bool? _gstreamerDetected;

bool _hasGStreamerBinary() {
  final cached = _gstreamerDetected;
  if (cached != null) return cached;
  var found = false;
  try {
    final result = Process.runSync('which', const ['gst-launch-1.0']);
    found = result.exitCode == 0;
  } catch (_) {
    found = false;
  }
  _gstreamerDetected = found;
  return found;
}

MediaBackendCapabilities gstreamerBackendCapabilities() {
  final supported = Platform.isLinux;
  final env = Platform.environment;
  final flag = (env['GSTREAMER_AVAILABLE'] ?? '').trim().toLowerCase();
  final disabled = flag == '0' ||
      (env['MEDIA_BACKEND'] ?? '').trim().toLowerCase() == 'ffmpeg';
  final detected = flag == '1' || (!disabled && _hasGStreamerBinary());
  final available = supported && !disabled && detected;
  return MediaBackendCapabilities(
    id: 'gstreamer',
    displayName: 'GStreamer',
    platform: 'linux',
    platformSupported: supported,
    available: available,
    integrated: false,
    supportsMse: false,
    supportsEncryptedMse: false,
    supportsExternalKeys: true,
    supportsPlatformCdm: false,
    notes: !supported
        ? 'Linux only; not present on ${platformName()}'
        : available
            ? 'GStreamer tooling detected; native adapter not bundled'
            : 'GStreamer not detected (set GSTREAMER_AVAILABLE=1 to override)',
  );
}

/// FFmpeg software backend. `play` / `appendMse` are lightweight in-process
/// stubs (the existing PlayerController / MsePlayerController perform the real
/// subprocess decoding) that record intent for capability routing and tests.
class FfmpegMediaBackend extends PlatformMediaBackend {
  @override
  final MediaCodecCapabilities codecCapabilities;
  @override
  final MediaBackendCapabilities capabilities;

  String? currentSource;
  bool playing = false;
  bool pausing = false;
  int appendedChunks = 0;
  int appendedBytes = 0;
  String? lastMime;
  final List<MediaDrmKey> keys = <MediaDrmKey>[];

  factory FfmpegMediaBackend({MediaCodecCapabilities? codecs}) {
    final caps = codecs ?? probeMediaCodecCapabilities();
    return FfmpegMediaBackend._(caps, ffmpegBackendCapabilities(caps));
  }

  FfmpegMediaBackend._(this.codecCapabilities, this.capabilities);

  @override
  Future<void> play(String source, {Map<String, Object?>? options}) async {
    currentSource = source;
    playing = true;
    pausing = false;
  }

  @override
  Future<void> appendMse(
    Uint8List data, {
    String mime = 'video/mp4',
    int sourceBufferId = 1,
  }) async {
    appendedChunks++;
    appendedBytes += data.length;
    lastMime = mime;
  }

  @override
  Future<void> addKey(String kidHex, String keyHex) async {
    keys.add(MediaDrmKey.parse(kidHex, keyHex));
  }

  @override
  Future<void> dispose() async {
    playing = false;
    currentSource = null;
  }
}

class MediaBackendRegistry {
  MediaBackendRegistry._();

  static PlatformMediaBackend? _current;

  /// Capability descriptors for every backend family, including native
  /// platforms that are detected but not yet integrated.
  static List<MediaBackendCapabilities> describeAll() {
    final codecs = probeMediaCodecCapabilities();
    return <MediaBackendCapabilities>[
      ffmpegBackendCapabilities(codecs),
      exoPlayerBackendCapabilities(),
      mediaFoundationBackendCapabilities(),
      gstreamerBackendCapabilities(),
    ];
  }

  static List<MediaBackendCapabilities> get candidates => describeAll();

  /// Returns the active backend. FFmpeg software playback is the only bundled
  /// adapter; requests for native backends fall back here gracefully.
  static PlatformMediaBackend current() {
    final existing = _current;
    if (existing != null) return existing;
    final backend = FfmpegMediaBackend();
    _current = backend;
    return backend;
  }

  static MediaBackendCapabilities currentCapabilities() =>
      current().capabilities;

  static void resetForTesting() {
    final existing = _current;
    _current = null;
    if (existing != null) {
      try {
        existing.dispose();
      } catch (_) {}
    }
  }
}

// ---------------------------------------------------------------------------
// UI badge helper
// ---------------------------------------------------------------------------

String _drmDisplayName(String name) {
  switch (name.toLowerCase()) {
    case 'widevine':
      return 'Widevine';
    case 'fairplay':
      return 'FairPlay';
    case 'playready':
      return 'PlayReady';
    default:
      return name;
  }
}

/// Compact codec/DRM badge text, e.g. `FFmpeg · H.264/AAC · Widevine ext-keys`.
String mediaCapabilityBadgeText(
  MediaCodecCapabilities caps, {
  String? codecLabel,
  String? drmLabel,
}) {
  final parts = <String>[];
  final codecOverride = codecLabel?.trim() ?? '';
  if (codecOverride.isNotEmpty) {
    parts.add(codecOverride);
  } else {
    parts.add(caps.backendLabel);
    final video = <String>[
      if (caps.supportsVideo('h264')) 'H.264',
      if (caps.supportsVideo('hevc')) 'HEVC',
      if (caps.supportsVideo('vp9')) 'VP9',
      if (caps.supportsVideo('av1')) 'AV1',
    ];
    final audio = <String>[
      if (caps.supportsAudio('aac')) 'AAC',
      if (caps.supportsAudio('opus')) 'Opus',
      if (caps.supportsAudio('flac')) 'FLAC',
    ];
    if (video.isNotEmpty) parts.add(video.first);
    if (audio.isNotEmpty) parts.add(audio.first);
  }
  final drmOverride = drmLabel?.trim() ?? '';
  if (drmOverride.isNotEmpty) {
    parts.add(drmOverride);
  } else {
    final external = caps.externalKeyDrmSystems.map(_drmDisplayName).toList();
    if (external.isNotEmpty) {
      parts.add('${external.first} ext-keys');
    } else if (caps.anyPlatformCdm) {
      parts.add('platform CDM');
    }
  }
  return parts.join(' · ');
}
