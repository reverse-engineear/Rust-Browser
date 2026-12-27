// Native platform MSE (Media Source Extensions) MethodChannel adapter.
//
// The Dart layer speaks a small, platform-neutral protocol (version 1) to
// native runner plugins over the `rust_browser/mse` MethodChannel:
//
// | method | request | response |
// |---|---|---|
// | `probeCapabilities` | `{protocolVersion, forceRefresh?}` | capability map |
// | `createSession` | `{protocolVersion, mime?, autoPlay?, sessionId?}` | session map/string |
// | `createSourceBuffer` | `{protocolVersion, sessionId, mime, encrypted?, sourceBufferId?}` | source buffer map/string |
// | `appendBuffer` | `{protocolVersion, sessionId, sourceBufferId/sbId, bytes/base64, byteLength?, mime?}` | append result map |
// | `addKey` | `{protocolVersion, sessionId, keyIdHex, keyHex, ivHex?}` | key result map |
// | `removeRange` | `{protocolVersion, sessionId, sourceBufferId?, startSec, endSec}` | state map |
// | `setDuration` | `{protocolVersion, sessionId, duration}` | state map |
// | `endOfStream` | `{protocolVersion, sessionId, error?}` | state map |
// | `play` / `pause` | `{protocolVersion, sessionId}` | state map |
// | `seek` | `{protocolVersion, sessionId, positionMs}` | state map |
// | `getPosition` | `{protocolVersion, sessionId}` | `{positionMs, durationMs, state}` |
// | `getState` | `{protocolVersion, sessionId}` | state map |
// | `closeSession` | `{protocolVersion, sessionId}` | `{closed: true, ...}` |
// | `release` | `{protocolVersion}` | `{ok: true, released?}` |
// | `takeVideoFrame` | `{protocolVersion, sessionId, consume?}` | `{available, frameBridge, width, height, format, bytesBase64, ptsMs, durationMs}` or `{available: false}` |
// | `setVolume` | `{protocolVersion, sessionId, volume}` | state map (`volume`) |
// | `mute` | `{protocolVersion, sessionId, muted}` | state map (`muted`) |
//
// Native -> Dart notifications are method calls on the same channel named
// `mseEvents` with a map payload
// `{protocolVersion, type, sessionId?, sourceBufferId?, positionMs?,
//   durationMs?, readyState?, state?, message?, code?}`. `type` is one of
// `sourceopen`, `updateend`, `error`, `ended`, `stateChanged`,
// `durationChanged`, `streamStart`, `position`. Frames are pulled via
// `takeVideoFrame` when the native backend reports `frameBridge: true`.
//
// Missing native plugins degrade to honest `available: false` capabilities and
// [NativeMsePlayerController] falls back to the existing FFmpeg-backed
// [MsePlayerController]. Session operations raise [NativeMseException] with
// stable codes (`MISSING_PLUGIN`, `INVALID_ARGS`, `NOT_IMPLEMENTED`, ...).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'media_capabilities.dart';
import 'mse_player.dart';

const String kNativeMseChannelName = 'rust_browser/mse';
const int kNativeMseProtocolVersion = 1;
const String kNativeMseEventMethod = 'mseEvents';
const int kNativeMseDefaultMaxAppendBytes = 8 * 1024 * 1024;
const int kNativeMseDefaultMaxSessionBytes = 64 * 1024 * 1024;
const int kNativeMseDefaultMaxSourceBuffers = 8;
const int kNativeMseDefaultMaxVideoFrameBytes = 16 * 1024 * 1024;
const int kNativeMseMaxVideoFrameDimension = 8192;

const String _mseHexDigits = '0123456789abcdef';

String nativeMseBytesToHex(List<int> bytes) {
  final out = StringBuffer();
  for (final b in bytes) {
    final v = b & 0xff;
    out.write(_mseHexDigits[v >> 4]);
    out.write(_mseHexDigits[v & 0x0f]);
  }
  return out.toString();
}

String nativeMseBytesToBase64(List<int> bytes) =>
    base64Encode(bytes is Uint8List ? bytes : Uint8List.fromList(bytes));

String nativeMseNormalizeHex(Object? value) {
  if (value == null) return '';
  if (value is Uint8List) return nativeMseBytesToHex(value);
  if (value is ByteData) {
    return nativeMseBytesToHex(
      value.buffer.asUint8List(value.offsetInBytes, value.lengthInBytes),
    );
  }
  if (value is List<int>) return nativeMseBytesToHex(value);
  if (value is List) {
    return nativeMseBytesToHex(
      value.map((e) => e is num ? e.toInt() & 0xff : 0).toList(),
    );
  }
  if (value is String) {
    var s = value.trim();
    if (s.isEmpty) return '';
    if (s.startsWith('0x') || s.startsWith('0X')) s = s.substring(2);
    s = s.replaceAll(RegExp(r'\s+'), '');
    if (s.isNotEmpty && RegExp(r'^[0-9a-fA-F]+$').hasMatch(s)) {
      if (s.length.isOdd) s = '0$s';
      return s.toLowerCase();
    }
    if (s.startsWith('base64:')) {
      try {
        return nativeMseBytesToHex(base64Decode(s.substring(7)));
      } catch (_) {
        return '';
      }
    }
    try {
      final decoded = base64Decode(s);
      if (decoded.isNotEmpty) return nativeMseBytesToHex(decoded);
    } catch (_) {}
  }
  return '';
}

Uint8List nativeMseDecodeBytes(Object? value) {
  if (value == null) return Uint8List(0);
  if (value is Uint8List) return Uint8List.fromList(value);
  if (value is ByteData) {
    return Uint8List.fromList(
      value.buffer.asUint8List(value.offsetInBytes, value.lengthInBytes),
    );
  }
  if (value is List<int>) return Uint8List.fromList(value);
  if (value is List) {
    final out = Uint8List(value.length);
    for (var i = 0; i < value.length; i++) {
      final e = value[i];
      out[i] = e is num ? e.toInt() & 0xff : int.tryParse('$e') ?? 0;
    }
    return out;
  }
  if (value is String) {
    final s = value.trim();
    if (s.isEmpty) return Uint8List(0);
    if (s.startsWith('base64:')) {
      try {
        return Uint8List.fromList(base64Decode(s.substring(7)));
      } catch (_) {
        return Uint8List(0);
      }
    }
    final hex = nativeMseNormalizeHex(s);
    if (hex.isNotEmpty && RegExp(r'^[0-9a-f]+$').hasMatch(hex)) {
      // Prefer base64 when the string contains base64 padding/characters that
      // are not hexadecimal; otherwise treat as hex.
      if (!RegExp(r'^[0-9a-f]+$').hasMatch(s.replaceAll(RegExp(r'\s+'), ''))) {
        try {
          return Uint8List.fromList(base64Decode(s));
        } catch (_) {}
      }
      final out = Uint8List(hex.length ~/ 2);
      for (var i = 0; i < out.length; i++) {
        out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
      }
      return out;
    }
    try {
      return Uint8List.fromList(base64Decode(s));
    } catch (_) {}
    return Uint8List(0);
  }
  return Uint8List(0);
}

String currentNativeMsePlatformName() {
  try {
    if (Platform.isAndroid) return 'android';
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isIOS) return 'ios';
  } catch (_) {}
  return 'unknown';
}

String _mseStr(dynamic value, [String fallback = '']) {
  if (value == null) return fallback;
  final s = value.toString().trim();
  return s.isEmpty ? fallback : s;
}

bool _mseBool(dynamic value, [bool fallback = false]) {
  if (value == null) return fallback;
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final s = value.trim().toLowerCase();
    if (s == 'true' || s == '1' || s == 'yes' || s == 'on') return true;
    if (s == 'false' || s == '0' || s == 'no' || s == 'off' || s == '') {
      return false;
    }
  }
  return fallback;
}

int _mseInt(dynamic value, [int fallback = 0]) {
  if (value == null) return fallback;
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim()) ?? fallback;
  return fallback;
}

double _mseDouble(dynamic value, [double fallback = 0.0]) {
  if (value == null) return fallback;
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value.trim()) ?? fallback;
  return fallback;
}

Map<String, dynamic> _mseMap(dynamic raw) {
  final out = <String, dynamic>{};
  if (raw is Map) {
    raw.forEach((k, v) {
      if (k != null) out[k.toString()] = v;
    });
  }
  return out;
}

dynamic _mseFirst(Map<String, dynamic> map, List<String> keys) {
  for (final key in keys) {
    if (map.containsKey(key) && map[key] != null) return map[key];
  }
  return null;
}

List<String> _mseStringList(dynamic value) {
  if (value == null) return <String>[];
  if (value is String) {
    final s = value.trim();
    if (s.isEmpty) return <String>[];
    if (s.startsWith('[')) {
      try {
        return _mseStringList(jsonDecode(s));
      } catch (_) {}
    }
    return s
        .split(RegExp(r'[,;\s]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
  }
  if (value is Iterable) {
    return value
        .map((e) => e?.toString().trim() ?? '')
        .where((e) => e.isNotEmpty)
        .toList();
  }
  return <String>[];
}

/// Canonicalizes a MIME/codec string for support comparison (case-insensitive,
/// whitespace tolerant).
String canonicalNativeMseMime(String mime) {
  var s = mime.trim().toLowerCase();
  if (s.isEmpty) return '';
  s = s.replaceAll(RegExp(r'\s+'), '');
  s = s.replaceAll('"', '');
  return s;
}

class NativeMseCapabilities {
  final bool available;
  final String platform;
  final String backend;
  final int protocolVersion;
  final bool supportsSourceBuffer;
  final bool supportsPlayback;
  final bool supportsSeek;
  final bool supportsPositionEvents;
  final bool supportsEncrypted;
  final bool encryptedFallback;
  final bool fallbackAvailable;
  final bool supportsMediaDrm;
  final bool supportsVideoSurface;
  final bool frameBridge;
  final bool eventPump;
  final bool supportsVolume;
  final bool media3Available;
  final bool exoPlayerAvailable;
  final int maxAppendBytes;
  final int maxSessionBytes;
  final int maxSourceBuffers;
  final List<String> supportedMimeTypes;
  final Map<String, bool> codecs;
  final String notes;
  final String? reason;
  final bool missingPlugin;
  final Map<String, Object?> raw;

  const NativeMseCapabilities({
    required this.available,
    required this.platform,
    this.backend = 'none',
    this.protocolVersion = kNativeMseProtocolVersion,
    this.supportsSourceBuffer = false,
    this.supportsPlayback = false,
    this.supportsSeek = false,
    this.supportsPositionEvents = false,
    this.supportsEncrypted = false,
    this.encryptedFallback = false,
    this.fallbackAvailable = false,
    this.supportsMediaDrm = false,
    this.supportsVideoSurface = false,
    this.frameBridge = false,
    this.eventPump = false,
    this.supportsVolume = false,
    this.media3Available = false,
    this.exoPlayerAvailable = false,
    this.maxAppendBytes = kNativeMseDefaultMaxAppendBytes,
    this.maxSessionBytes = kNativeMseDefaultMaxSessionBytes,
    this.maxSourceBuffers = kNativeMseDefaultMaxSourceBuffers,
    this.supportedMimeTypes = const <String>[],
    this.codecs = const <String, bool>{},
    this.notes = '',
    this.reason,
    this.missingPlugin = false,
    this.raw = const <String, Object?>{},
  });

  factory NativeMseCapabilities.unavailable({
    String? platform,
    String backend = 'unavailable',
    String notes = 'Native MSE plugin unavailable',
    String? reason,
    bool missingPlugin = false,
    bool fallbackAvailable = true,
  }) {
    return NativeMseCapabilities(
      available: false,
      platform: (platform ?? currentNativeMsePlatformName()).toLowerCase(),
      backend: backend,
      supportsSourceBuffer: false,
      supportsPlayback: false,
      supportsSeek: false,
      supportsPositionEvents: false,
      supportsEncrypted: false,
      encryptedFallback: false,
      fallbackAvailable: fallbackAvailable,
      notes: notes,
      reason: reason ?? notes,
      missingPlugin: missingPlugin,
    );
  }

  factory NativeMseCapabilities.fromMap(
    Map<dynamic, dynamic> input, {
    bool missingPlugin = false,
  }) {
    final map = _mseMap(input);
    final platform = _mseStr(
      _mseFirst(map, const ['platform', 'platformName', 'platform_name']),
      currentNativeMsePlatformName(),
    ).toLowerCase();
    final rawBackend = _mseStr(
      _mseFirst(map, const [
        'backend',
        'implementation',
        'adapterId',
        'adapter_id',
      ]),
    );
    final defaultBackend = platform == 'android'
        ? 'android_mediaplayer'
        : platform == 'windows'
            ? 'windows_media_foundation'
            : platform == 'linux'
                ? 'linux_gstreamer'
                : 'native';
    final backend = rawBackend.isEmpty ? defaultBackend : rawBackend;
    final rawAvailable = _mseFirst(map, const [
      'available',
      'nativeAvailable',
      'supported',
      'supportsMse',
    ]);
    final rawSourceBuffer = _mseFirst(map, const [
      'supportsSourceBuffer',
      'supports_source_buffer',
      'sourceBuffer',
    ]);
    final available = rawAvailable != null
        ? _mseBool(rawAvailable, false)
        : _mseBool(rawSourceBuffer, false);
    final supportsSourceBuffer = rawSourceBuffer != null
        ? _mseBool(rawSourceBuffer, available)
        : available;
    final supportsPlayback = _mseBool(
      _mseFirst(map, const ['supportsPlayback', 'supports_playback', 'playback']),
      available && supportsSourceBuffer,
    );
    final supportsSeek = _mseBool(
      _mseFirst(map, const ['supportsSeek', 'supports_seek']),
      supportsPlayback,
    );
    final supportsPositionEvents = _mseBool(
      _mseFirst(map, const [
        'supportsPositionEvents',
        'supports_position_events',
        'positionEvents',
      ]),
      supportsPlayback,
    );
    final supportsEncrypted = _mseBool(
      _mseFirst(map, const [
        'supportsEncrypted',
        'supports_encrypted',
        'supportsEncryptedMse',
        'supports_encrypted_mse',
        'supportsExternalKeys',
      ]),
      false,
    );
    final encryptedFallback = _mseBool(
      _mseFirst(map, const [
        'encryptedFallback',
        'encrypted_fallback',
        'externalKeyFallback',
        'external_key_fallback',
        'ffmpegExternalKeys',
      ]),
      false,
    );
    final fallbackAvailable = _mseBool(
      _mseFirst(map, const [
        'fallbackAvailable',
        'fallback_available',
        'ffmpegFallback',
        'ffmpeg_fallback',
        'ffmpegAvailable',
      ]),
      false,
    );
    final supportsMediaDrm = _mseBool(
      _mseFirst(map, const [
        'supportsMediaDrm',
        'supports_media_drm',
        'mediaDrmAvailable',
        'supportsPlatformCdm',
        'platformCdm',
      ]),
      false,
    );
    final supportsVideoSurface = _mseBool(
      _mseFirst(map, const [
        'supportsVideoSurface',
        'supports_video_surface',
        'videoSurface',
        'supportsSurface',
      ]),
      false,
    );
    final frameBridge = _mseBool(
      _mseFirst(map, const [
        'frameBridge',
        'frame_bridge',
        'supportsVideoFrameBridge',
        'supports_video_frame_bridge',
        'videoFrameBridge',
      ]),
      false,
    );
    final eventPump = _mseBool(
      _mseFirst(map, const [
        'eventPump',
        'event_pump',
        'gstreamerBusEvents',
        'supportsEventPump',
      ]),
      false,
    );
    final supportsVolume = _mseBool(
      _mseFirst(map, const ['supportsVolume', 'supports_volume', 'volume']),
      false,
    );
    final maxAppend = _mseInt(
      _mseFirst(map, const [
        'maxAppendBytes',
        'max_append_bytes',
        'maxAppendSize',
        'maxBytesPerAppend',
      ]),
      kNativeMseDefaultMaxAppendBytes,
    );
    final maxSession = _mseInt(
      _mseFirst(map, const [
        'maxSessionBytes',
        'max_session_bytes',
        'maxBytesPerSession',
        'sessionByteCap',
      ]),
      kNativeMseDefaultMaxSessionBytes,
    );
    final maxBuffers = _mseInt(
      _mseFirst(map, const [
        'maxSourceBuffers',
        'max_source_buffers',
        'sourceBufferLimit',
      ]),
      kNativeMseDefaultMaxSourceBuffers,
    );
    final mimeTypes = <String>[];
    for (final raw in const [
      'supportedMimeTypes',
      'supported_mime_types',
      'mimeTypes',
      'mime_types',
      'supportedTypes',
    ].map((key) => map[key])) {
      for (final mime in _mseStringList(raw)) {
        if (!mimeTypes.contains(mime)) mimeTypes.add(mime);
      }
    }
    final codecs = <String, bool>{};
    final rawCodecs = _mseFirst(map, const ['codecs', 'codecSupport', 'codec_support']);
    if (rawCodecs is Map) {
      rawCodecs.forEach((k, v) {
        if (k == null) return;
        codecs[k.toString()] = _mseBool(v, false);
      });
    }
    final notes = _mseStr(_mseFirst(map, const ['notes', 'note']));
    final reason = _mseStr(_mseFirst(map, const ['reason', 'error']));
    return NativeMseCapabilities(
      available: available,
      platform: platform,
      backend: backend,
      protocolVersion: _mseInt(
        _mseFirst(map, const ['protocolVersion', 'protocol_version']),
        kNativeMseProtocolVersion,
      ),
      supportsSourceBuffer: supportsSourceBuffer,
      supportsPlayback: supportsPlayback,
      supportsSeek: supportsSeek,
      supportsPositionEvents: supportsPositionEvents,
      supportsEncrypted: supportsEncrypted,
      encryptedFallback: encryptedFallback,
      fallbackAvailable: fallbackAvailable,
      supportsMediaDrm: supportsMediaDrm,
      supportsVideoSurface: supportsVideoSurface,
      frameBridge: frameBridge,
      eventPump: eventPump,
      supportsVolume: supportsVolume,
      media3Available: _mseBool(
        _mseFirst(map, const ['media3Available', 'media3_available', 'hasMedia3']),
        false,
      ),
      exoPlayerAvailable: _mseBool(
        _mseFirst(map, const [
          'exoPlayerAvailable',
          'exoplayer_available',
          'hasExoPlayer',
        ]),
        false,
      ),
      maxAppendBytes:
          maxAppend > 0 ? maxAppend : kNativeMseDefaultMaxAppendBytes,
      maxSessionBytes:
          maxSession > 0 ? maxSession : kNativeMseDefaultMaxSessionBytes,
      maxSourceBuffers:
          maxBuffers > 0 ? maxBuffers : kNativeMseDefaultMaxSourceBuffers,
      supportedMimeTypes: List<String>.unmodifiable(mimeTypes),
      codecs: Map<String, bool>.unmodifiable(codecs),
      notes: notes.isNotEmpty ? notes : reason,
      reason: reason.isEmpty ? null : reason,
      missingPlugin: missingPlugin,
      raw: Map<String, Object?>.unmodifiable(map),
    );
  }

  bool isTypeSupported(String mime) {
    if (!available) return false;
    final target = canonicalNativeMseMime(mime);
    if (target.isEmpty) return false;
    if (supportedMimeTypes.isEmpty) return false;
    for (final supported in supportedMimeTypes) {
      if (canonicalNativeMseMime(supported) == target) return true;
    }
    // A container-only entry (e.g. "video/mp4") covers codec-qualified
    // requests for the same container when asked.
    final container = target.split(';').first;
    for (final supported in supportedMimeTypes) {
      final canonical = canonicalNativeMseMime(supported);
      if (canonical == container) return true;
    }
    return false;
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'protocolVersion': protocolVersion,
        'available': available,
        'platform': platform,
        'backend': backend,
        'supportsSourceBuffer': supportsSourceBuffer,
        'supportsPlayback': supportsPlayback,
        'supportsSeek': supportsSeek,
        'supportsPositionEvents': supportsPositionEvents,
        'supportsEncrypted': supportsEncrypted,
        'encryptedFallback': encryptedFallback,
        'fallbackAvailable': fallbackAvailable,
        'supportsMediaDrm': supportsMediaDrm,
        'supportsVideoSurface': supportsVideoSurface,
        'frameBridge': frameBridge,
        'eventPump': eventPump,
        'supportsVolume': supportsVolume,
        'media3Available': media3Available,
        'exoPlayerAvailable': exoPlayerAvailable,
        'maxAppendBytes': maxAppendBytes,
        'maxSessionBytes': maxSessionBytes,
        'maxSourceBuffers': maxSourceBuffers,
        'supportedMimeTypes': supportedMimeTypes,
        'codecs': codecs,
        'notes': notes,
        if (reason != null) 'reason': reason,
        'missingPlugin': missingPlugin,
      };
}

class NativeMseSession {
  final String sessionId;
  final String mime;
  final String state;
  final Map<String, Object?> raw;

  const NativeMseSession({
    required this.sessionId,
    this.mime = '',
    this.state = 'open',
    this.raw = const <String, Object?>{},
  });

  factory NativeMseSession.fromResponse(
    dynamic response, {
    String mime = '',
    String? requestedSessionId,
  }) {
    if (response is String) {
      final id = response.trim();
      if (id.isEmpty) {
        throw const NativeMseException(
          operation: 'createSession',
          code: 'INVALID_RESPONSE',
          message: 'Native MSE returned an empty session id',
        );
      }
      return NativeMseSession(sessionId: id, mime: mime);
    }
    if (response is Map) {
      final map = _mseMap(response);
      if (map['available'] == false ||
          map['ok'] == false ||
          map['error'] != null) {
        throw NativeMseException(
          operation: 'createSession',
          code: _mseStr(map['code'], 'UNAVAILABLE'),
          message: _mseStr(
            _mseFirst(map, const ['message', 'reason', 'error', 'notes']),
            'Native MSE session creation failed',
          ),
          details: map,
          fallbackAvailable: _mseFallbackSignal(map),
        );
      }
      final id = _mseStr(
        _mseFirst(map, const ['sessionId', 'session_id', 'id']),
        requestedSessionId ?? '',
      );
      if (id.isEmpty) {
        throw const NativeMseException(
          operation: 'createSession',
          code: 'INVALID_RESPONSE',
          message: 'Native MSE session response is missing sessionId',
        );
      }
      return NativeMseSession(
        sessionId: id,
        mime: _mseStr(map['mime'], mime),
        state: _mseStr(map['state'], 'open'),
        raw: Map<String, Object?>.unmodifiable(map),
      );
    }
    throw const NativeMseException(
      operation: 'createSession',
      code: 'INVALID_RESPONSE',
      message: 'Native MSE session response is not a map or session id string',
    );
  }
}

class NativeMseSourceBuffer {
  final int id;
  final String mime;
  final bool encrypted;
  final Map<String, Object?> raw;

  const NativeMseSourceBuffer({
    required this.id,
    required this.mime,
    this.encrypted = false,
    this.raw = const <String, Object?>{},
  });

  factory NativeMseSourceBuffer.fromResponse(
    dynamic response, {
    required String mime,
    required bool encrypted,
    int? requestedId,
  }) {
    if (response == null) {
      return NativeMseSourceBuffer(
        id: requestedId ?? 1,
        mime: mime,
        encrypted: encrypted,
      );
    }
    if (response is bool) {
      if (!response) {
        throw const NativeMseException(
          operation: 'createSourceBuffer',
          code: 'SOURCE_BUFFER_FAILED',
          message: 'Native MSE createSourceBuffer returned false',
        );
      }
      return NativeMseSourceBuffer(
        id: requestedId ?? 1,
        mime: mime,
        encrypted: encrypted,
      );
    }
    if (response is num) {
      return NativeMseSourceBuffer(
        id: response.toInt(),
        mime: mime,
        encrypted: encrypted,
      );
    }
    if (response is String) {
      final id = int.tryParse(response.trim());
      if (id == null) {
        throw const NativeMseException(
          operation: 'createSourceBuffer',
          code: 'INVALID_RESPONSE',
          message: 'Native MSE createSourceBuffer returned a non-numeric id',
        );
      }
      return NativeMseSourceBuffer(id: id, mime: mime, encrypted: encrypted);
    }
    if (response is Map) {
      final map = _mseMap(response);
      if (map['available'] == false ||
          map['ok'] == false ||
          map['error'] != null) {
        throw NativeMseException(
          operation: 'createSourceBuffer',
          code: _mseStr(map['code'], 'SOURCE_BUFFER_FAILED'),
          message: _mseStr(
            _mseFirst(map, const ['message', 'reason', 'error', 'notes']),
            'Native MSE createSourceBuffer failed',
          ),
          details: map,
          fallbackAvailable: _mseFallbackSignal(map),
        );
      }
      final id = _mseInt(
        _mseFirst(map, const [
          'sourceBufferId',
          'source_buffer_id',
          'sbId',
          'sb_id',
          'id',
        ]),
        requestedId ?? 1,
      );
      return NativeMseSourceBuffer(
        id: id > 0 ? id : (requestedId ?? 1),
        mime: _mseStr(map['mime'], mime),
        encrypted: _mseBool(map['encrypted'], encrypted),
        raw: Map<String, Object?>.unmodifiable(map),
      );
    }
    throw const NativeMseException(
      operation: 'createSourceBuffer',
      code: 'INVALID_RESPONSE',
      message: 'Native MSE createSourceBuffer response has unsupported type',
    );
  }
}

class NativeMsePosition {
  final String sessionId;
  final double positionMs;
  final double durationMs;
  final String state;
  final Map<String, Object?> raw;

  const NativeMsePosition({
    this.sessionId = '',
    this.positionMs = 0.0,
    this.durationMs = 0.0,
    this.state = '',
    this.raw = const <String, Object?>{},
  });

  factory NativeMsePosition.fromResponse(
    dynamic response, {
    String sessionId = '',
  }) {
    if (response is num) {
      return NativeMsePosition(
        sessionId: sessionId,
        positionMs: response.toDouble(),
      );
    }
    if (response is Map) {
      final map = _mseMap(response);
      if (map['error'] != null || map['available'] == false) {
        throw NativeMseException(
          operation: 'getPosition',
          code: _mseStr(map['code'], 'POSITION_FAILED'),
          message: _mseStr(
            _mseFirst(map, const ['message', 'reason', 'error', 'notes']),
            'Native MSE getPosition failed',
          ),
          details: map,
          fallbackAvailable: _mseFallbackSignal(map),
        );
      }
      final pos = _mseDouble(
        _mseFirst(map, const [
          'positionMs',
          'position_ms',
          'currentPositionMs',
          'currentTimeMs',
        ]),
        0.0,
      );
      final dur = _mseDouble(
        _mseFirst(map, const [
          'durationMs',
          'duration_ms',
          'mediaDurationMs',
        ]),
        0.0,
      );
      return NativeMsePosition(
        sessionId: _mseStr(
          _mseFirst(map, const ['sessionId', 'session_id']),
          sessionId,
        ),
        positionMs: pos,
        durationMs: dur,
        state: _mseStr(
          _mseFirst(map, const ['state', 'playbackState', 'status']),
        ),
        raw: Map<String, Object?>.unmodifiable(map),
      );
    }
    return NativeMsePosition(sessionId: sessionId);
  }
}

String nativeMseNormalizeFrameFormat(String raw) {
  final compact = raw.trim().toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
  switch (compact) {
    case 'RGBA':
      return 'RGBA';
    case 'BGRA':
      return 'BGRA';
    case 'ARGB':
      return 'ARGB';
    case 'ABGR':
      return 'ABGR';
    case 'I420':
    case 'YUV420':
    case 'YUV420P':
      return 'I420';
    case 'YV12':
      return 'YV12';
    case 'NV12':
      return 'NV12';
    default:
      return compact;
  }
}

NativeMseException _nativeFrameError(
  String message, [
  Map<String, Object?>? raw,
]) {
  return NativeMseException(
    operation: 'takeVideoFrame',
    code: 'INVALID_FRAME',
    message: message,
    details: raw == null ? null : Map<String, Object?>.unmodifiable(raw),
  );
}

/// Decoded video frame returned by `takeVideoFrame` on backends with an
/// appsink frame bridge (Linux GStreamer). Payload sizes are validated against
/// the declared width/height/format and bounded by [maxBytes].
class NativeMseFrame {
  final String sessionId;
  final int width;
  final int height;
  final String format;
  final Uint8List bytes;
  final double ptsMs;
  final double durationMs;
  final int frameSerial;
  final String path;
  final Map<String, Object?> raw;

  const NativeMseFrame({
    this.sessionId = '',
    required this.width,
    required this.height,
    required this.format,
    required this.bytes,
    this.ptsMs = 0.0,
    this.durationMs = 0.0,
    this.frameSerial = 0,
    this.path = '',
    this.raw = const <String, Object?>{},
  });

  static int expectedByteLength(String format, int width, int height) {
    if (width <= 0 ||
        height <= 0 ||
        width > kNativeMseMaxVideoFrameDimension ||
        height > kNativeMseMaxVideoFrameDimension) {
      return -1;
    }
    final fmt = nativeMseNormalizeFrameFormat(format);
    final pixels = width * height;
    switch (fmt) {
      case 'RGBA':
      case 'BGRA':
      case 'ARGB':
      case 'ABGR':
        return pixels * 4;
      case 'I420':
      case 'YV12':
      case 'NV12':
        if (width.isOdd || height.isOdd) return -1;
        return pixels + pixels ~/ 2;
      default:
        return -1;
    }
  }

  bool get isRgba {
    final fmt = nativeMseNormalizeFrameFormat(format);
    return fmt == 'RGBA' || fmt == 'BGRA' || fmt == 'ARGB' || fmt == 'ABGR';
  }

  bool get isI420 {
    final fmt = nativeMseNormalizeFrameFormat(format);
    return fmt == 'I420' || fmt == 'YV12' || fmt == 'NV12';
  }

  bool get isValid {
    final expected = expectedByteLength(format, width, height);
    return expected > 0 && bytes.length == expected;
  }

  static Uint8List _readFrameFile(String path, int maxBytes) {
    if (!path.startsWith('/') ||
        path.contains('..') ||
        path.contains('\x00')) {
      throw _nativeFrameError('Frame path is not a safe absolute path');
    }
    final sep = Platform.pathSeparator;
    if (!path.contains('${sep}rust_browser_mse$sep')) {
      throw _nativeFrameError(
        'Frame path is outside the secure rust_browser_mse temp directory',
      );
    }
    final file = File(path);
    if (!file.existsSync()) {
      throw _nativeFrameError('Frame temp file does not exist');
    }
    final length = file.lengthSync();
    if (length <= 0 || length > maxBytes) {
      throw _nativeFrameError(
        'Frame temp file size $length exceeds cap $maxBytes',
      );
    }
    final raf = file.openSync(mode: FileMode.read);
    try {
      return Uint8List.fromList(raf.readSync(length));
    } finally {
      raf.closeSync();
    }
  }

  /// Parses a native `takeVideoFrame` response. Returns `null` when the
  /// backend reports `available: false`/`hasFrame: false` or reports no frame.
  static NativeMseFrame? tryParse(
    dynamic response, {
    String fallbackSessionId = '',
    int maxBytes = kNativeMseDefaultMaxVideoFrameBytes,
  }) {
    if (response == null) return null;
    if (response is! Map) {
      throw _nativeFrameError(
        'Native video frame response is not a map (${response.runtimeType})',
      );
    }
    final map = _mseMap(response);
    if (map['ok'] == false) {
      throw NativeMseException(
        operation: 'takeVideoFrame',
        code: _mseStr(map['code'], 'FRAME_FAILED'),
        message: _mseStr(
          _mseFirst(map, const ['message', 'reason', 'error', 'notes']),
          'Native MSE takeVideoFrame failed',
        ),
        details: map,
        fallbackAvailable: _mseFallbackSignal(map),
      );
    }
    if (map.containsKey('available') && !_mseBool(map['available'], false)) {
      return null;
    }
    if (map.containsKey('hasFrame') && !_mseBool(map['hasFrame'], false)) {
      return null;
    }
    final hasPayload = map.containsKey('bytesBase64') ||
        map.containsKey('bytes_base64') ||
        map.containsKey('frameBase64') ||
        map.containsKey('bytes') ||
        map.containsKey('path') ||
        map.containsKey('framePath') ||
        map.containsKey('frame_path');
    if (!hasPayload) return null;
    final width = _mseInt(
      _mseFirst(map, const ['width', 'videoWidth']),
      0,
    );
    final height = _mseInt(
      _mseFirst(map, const ['height', 'videoHeight']),
      0,
    );
    if (width <= 0 ||
        height <= 0 ||
        width > kNativeMseMaxVideoFrameDimension ||
        height > kNativeMseMaxVideoFrameDimension) {
      throw _nativeFrameError(
        'Invalid video frame dimensions ${width}x$height',
        map,
      );
    }
    final format = nativeMseNormalizeFrameFormat(
      _mseStr(_mseFirst(map, const ['format', 'pixelFormat', 'pixel_format'])),
    );
    if (format.isEmpty) {
      throw _nativeFrameError('Video frame is missing pixel format', map);
    }
    final expected = expectedByteLength(format, width, height);
    if (expected <= 0) {
      throw _nativeFrameError(
        'Unsupported video frame format $format or odd I420 dimensions '
        '${width}x$height',
        map,
      );
    }
    if (expected > maxBytes) {
      throw _nativeFrameError(
        'Video frame $format ${width}x$height ($expected bytes) exceeds cap '
        '$maxBytes',
        map,
      );
    }
    Uint8List bytes = Uint8List(0);
    String path = '';
    final rawBase64 = _mseFirst(
      map,
      const ['bytesBase64', 'bytes_base64', 'frameBase64', 'base64'],
    );
    if (rawBase64 is String && rawBase64.trim().isNotEmpty) {
      try {
        bytes = Uint8List.fromList(base64Decode(rawBase64.trim()));
      } catch (e) {
        throw _nativeFrameError('Invalid base64 video frame payload: $e', map);
      }
    } else if (map['bytes'] != null) {
      bytes = nativeMseDecodeBytes(map['bytes']);
    } else {
      path = _mseStr(
        _mseFirst(map, const ['path', 'framePath', 'frame_path']),
      );
      if (path.isNotEmpty) {
        bytes = _readFrameFile(path, maxBytes);
      }
    }
    if (bytes.isEmpty) {
      throw _nativeFrameError('Video frame payload is empty', map);
    }
    if (bytes.length > maxBytes) {
      throw _nativeFrameError(
        'Video frame payload ${bytes.length} bytes exceeds cap $maxBytes',
        map,
      );
    }
    if (bytes.length != expected) {
      throw _nativeFrameError(
        'Video frame payload ${bytes.length} bytes does not match $format '
        '${width}x$height expected $expected bytes',
        map,
      );
    }
    final declaredLength = _mseInt(
      _mseFirst(map, const ['byteLength', 'byte_length']),
      bytes.length,
    );
    if (declaredLength > 0 && declaredLength != bytes.length) {
      throw _nativeFrameError(
        'Video frame byteLength $declaredLength does not match payload '
        '${bytes.length} bytes',
        map,
      );
    }
    return NativeMseFrame(
      sessionId: _mseStr(
        _mseFirst(map, const ['sessionId', 'session_id']),
        fallbackSessionId,
      ),
      width: width,
      height: height,
      format: format,
      bytes: bytes,
      ptsMs: _mseDouble(
        _mseFirst(map, const ['ptsMs', 'pts_ms', 'pts']),
        0.0,
      ),
      durationMs: _mseDouble(
        _mseFirst(map, const ['durationMs', 'duration_ms']),
        0.0,
      ),
      frameSerial: _mseInt(
        _mseFirst(map, const ['frameSerial', 'frame_serial', 'serial']),
        0,
      ),
      path: path,
      raw: Map<String, Object?>.unmodifiable(map),
    );
  }

  factory NativeMseFrame.fromResponse(
    dynamic response, {
    String fallbackSessionId = '',
    int maxBytes = kNativeMseDefaultMaxVideoFrameBytes,
  }) {
    final frame = tryParse(
      response,
      fallbackSessionId: fallbackSessionId,
      maxBytes: maxBytes,
    );
    if (frame == null) {
      throw const NativeMseException(
        operation: 'takeVideoFrame',
        code: 'NO_FRAME',
        message: 'Native MSE returned no video frame',
      );
    }
    return frame;
  }
}

class NativeMseEvent {
  final String type;
  final String sessionId;
  final int? sourceBufferId;
  final double? positionMs;
  final double? durationMs;
  final String readyState;
  final String message;
  final String code;
  final Map<String, Object?> raw;

  const NativeMseEvent({
    required this.type,
    this.sessionId = '',
    this.sourceBufferId,
    this.positionMs,
    this.durationMs,
    this.readyState = '',
    this.message = '',
    this.code = '',
    this.raw = const <String, Object?>{},
  });

  factory NativeMseEvent.fromMap(Map<dynamic, dynamic> input) {
    var map = _mseMap(input);
    final nested = map['event'];
    if (nested is Map) {
      map = <String, dynamic>{..._mseMap(nested), ...map}..remove('event');
    }
    final rawType = _mseStr(
      _mseFirst(map, const ['type', 'eventType', 'event_type', 'kind']),
      'event',
    );
    final compact =
        rawType.toLowerCase().replaceAll('_', '').replaceAll('-', '');
    String type;
    switch (compact) {
      case 'sourceopen':
        type = 'sourceopen';
        break;
      case 'updateend':
        type = 'updateend';
        break;
      case 'error':
        type = 'error';
        break;
      case 'ended':
        type = 'ended';
        break;
      case 'statechanged':
        type = 'stateChanged';
        break;
      case 'durationchanged':
        type = 'durationChanged';
        break;
      case 'streamstart':
        type = 'streamStart';
        break;
      case 'position':
      case 'positionchanged':
        type = 'position';
        break;
      default:
        type = rawType;
    }
    final rawSb = _mseFirst(map, const [
      'sourceBufferId',
      'source_buffer_id',
      'sbId',
      'sb_id',
    ]);
    final rawPos = _mseFirst(map, const ['positionMs', 'position_ms']);
    final rawSec = _mseFirst(map, const ['currentTime', 'position']);
    double? positionMs;
    if (rawPos != null) {
      positionMs = _mseDouble(rawPos, 0.0);
    } else if (rawSec != null) {
      positionMs = _mseDouble(rawSec, 0.0) * 1000.0;
    }
    final rawDur = _mseFirst(map, const ['durationMs', 'duration_ms']);
    final rawDurSec = map['duration'];
    double? durationMs;
    if (rawDur != null) {
      durationMs = _mseDouble(rawDur, 0.0);
    } else if (rawDurSec != null) {
      durationMs = _mseDouble(rawDurSec, 0.0) * 1000.0;
    }
    return NativeMseEvent(
      type: type,
      sessionId: _mseStr(
        _mseFirst(map, const ['sessionId', 'session_id']),
      ),
      sourceBufferId: rawSb == null ? null : _mseInt(rawSb, 0),
      positionMs: positionMs,
      durationMs: durationMs,
      readyState: _mseStr(
        _mseFirst(map, const ['readyState', 'ready_state']),
      ),
      message: _mseStr(
        _mseFirst(map, const ['message', 'reason', 'error']),
      ),
      code: _mseStr(map['code']),
      raw: Map<String, Object?>.unmodifiable(map),
    );
  }

  bool get isError => type == 'error';
}

class NativeMseException implements Exception {
  final String operation;
  final String code;
  final String message;
  final Object? details;
  final bool missingPlugin;
  final bool fallbackAvailable;

  const NativeMseException({
    required this.operation,
    required this.code,
    required this.message,
    this.details,
    this.missingPlugin = false,
    this.fallbackAvailable = false,
  });

  @override
  String toString() =>
      'NativeMseException($operation [$code]): $message'
      '${details == null ? '' : ' details=$details'}';
}

bool _mseFallbackSignal(Object? details) {
  if (details is Map) {
    final map = _mseMap(details);
    for (final key in const [
      'fallback',
      'fallbackAvailable',
      'externalKeyFallback',
      'ffmpegExternalKeys',
      'ffmpegFallback',
      'nativeMseFallback',
    ]) {
      final value = map[key];
      if (value == true) return true;
      if (value is String &&
          (value.toLowerCase().contains('ffmpeg') ||
              value.toLowerCase().contains('external'))) {
        return true;
      }
    }
  }
  return false;
}

List<List<double>> _parseMseBuffered(dynamic raw) {
  final out = <List<double>>[];
  if (raw is List) {
    for (final item in raw) {
      if (item is List && item.length >= 2) {
        out.add(<double>[
          _mseDouble(item[0], 0.0),
          _mseDouble(item[1], 0.0),
        ]);
      } else if (item is Map) {
        final m = _mseMap(item);
        out.add(<double>[
          _mseDouble(_mseFirst(m, const ['start', 'begin', 'from']), 0.0),
          _mseDouble(_mseFirst(m, const ['end', 'to']), 0.0),
        ]);
      }
    }
  }
  return out;
}

List<MseSourceBufferState> _parseMseSourceBuffers(
  dynamic raw, [
  List<MseSourceBufferState> previous = const <MseSourceBufferState>[],
]) {
  final out = <MseSourceBufferState>[];
  if (raw is List) {
    for (final item in raw) {
      if (item is Map) {
        final m = _mseMap(item);
        out.add(MseSourceBufferState(
          id: _mseInt(
            _mseFirst(m, const [
              'id',
              'sourceBufferId',
              'source_buffer_id',
              'sbId',
            ]),
            0,
          ),
          mime: _mseStr(m['mime']),
          path: _mseStr(m['path']),
          bytes: _mseInt(
            _mseFirst(m, const ['bytes', 'bytesWritten', 'bytes_written']),
            0,
          ),
          chunks: _mseInt(m['chunks'], 0),
          removed: _mseBool(m['removed'], false),
          updating: _mseBool(m['updating'], false),
        ));
      }
    }
  }
  if (out.isEmpty && previous.isNotEmpty) return previous;
  return out;
}

/// Normalizes a native `getState` / append / event map into the shared
/// [MseState] model used by [MseControllerLike].
MseState nativeMseStateFromMap(
  dynamic raw, {
  int id = 1,
  MseState? previous,
  String fallbackReadyState = 'open',
  bool? fallbackEncrypted,
  int? fallbackKeyCount,
  double? fallbackDurationMs,
  double? fallbackWidth,
  double? fallbackHeight,
}) {
  var map = _mseMap(raw);
  final nested = map['state'];
  if (nested is Map) {
    map = <String, dynamic>{...map, ..._mseMap(nested)};
  }
  String readyState = _mseStr(
    _mseFirst(map, const ['readyState', 'ready_state']),
  );
  if (readyState.isEmpty) {
    final stateText = map['state'];
    if (stateText is String) {
      final lower = stateText.toLowerCase();
      if (lower == 'open' || lower == 'ended' || lower == 'closed') {
        readyState = lower;
      }
    }
  }
  if (readyState.isEmpty) {
    readyState =
        previous?.readyState ?? (fallbackReadyState.isEmpty ? 'open' : fallbackReadyState);
  }
  double duration = 0.0;
  final rawDuration = map['duration'];
  final rawDurationMs = _mseFirst(map, const ['durationMs', 'duration_ms']);
  if (rawDuration != null) {
    duration = _mseDouble(rawDuration, 0.0);
  } else if (rawDurationMs != null) {
    duration = _mseDouble(rawDurationMs, 0.0) / 1000.0;
  } else if (previous != null) {
    duration = previous.duration;
  }
  double durationMs;
  if (rawDurationMs != null) {
    durationMs = _mseDouble(rawDurationMs, 0.0);
  } else if (duration > 0 || rawDuration != null) {
    durationMs = duration * 1000.0;
  } else {
    durationMs = previous?.durationMs ??
        fallbackDurationMs ??
        (duration * 1000.0);
  }
  String? error;
  if (map.containsKey('error')) {
    final rawErr = map['error'];
    if (rawErr == true) {
      error = _mseStr(map['message'], 'Native MSE error');
    } else {
      final text = _mseStr(rawErr);
      error = text.isEmpty ? null : text;
    }
  } else if (map.containsKey('code') &&
      _mseStr(map['code']).isNotEmpty &&
      map['code'] != 0 &&
      map['code'] != '0') {
    error = _mseStr(
      _mseFirst(map, const ['message', 'reason']),
      _mseStr(map['code']),
    );
  } else if (map.containsKey('message') &&
      _mseBool(_mseFirst(map, const ['failed', 'isError']), false)) {
    error = _mseStr(map['message']);
  } else {
    error = previous?.error;
  }
  final bufferedRaw = _mseFirst(map, const ['buffered', 'bufferedRanges']);
  final buffered = bufferedRaw != null
      ? _parseMseBuffered(bufferedRaw)
      : (previous?.buffered ?? const <List<double>>[]);
  final sourceBuffersRaw =
      _mseFirst(map, const ['sourceBuffers', 'source_buffers']);
  final sourceBuffers = sourceBuffersRaw != null
      ? _parseMseSourceBuffers(sourceBuffersRaw, previous?.sourceBuffers ?? const [])
      : (previous?.sourceBuffers ?? const <MseSourceBufferState>[]);
  final ended = _mseBool(
    map['ended'],
    readyState == 'ended' || (previous?.ended ?? false) && !map.containsKey('readyState'),
  );
  final closed = _mseBool(
    map['closed'],
    readyState == 'closed' ||
        (previous?.closed ?? false) && !map.containsKey('readyState'),
  );
  final width = _mseInt(
    _mseFirst(map, const ['width', 'videoWidth']),
    previous?.width ?? (fallbackWidth?.toInt() ?? 0),
  );
  final height = _mseInt(
    _mseFirst(map, const ['height', 'videoHeight']),
    previous?.height ?? (fallbackHeight?.toInt() ?? 0),
  );
  final bytesWritten = _mseInt(
    _mseFirst(map, const [
      'bytesWritten',
      'bytes_written',
      'totalBytes',
      'bytes',
    ]),
    previous?.bytesWritten ?? 0,
  );
  final chunks = _mseInt(map['chunks'], previous?.chunks ?? 0);
  return MseState(
    id: _mseInt(
      _mseFirst(map, const ['id', 'numericId']),
      previous?.id ?? id,
    ),
    readyState: readyState,
    duration: duration,
    durationMs: durationMs,
    error: error,
    tempPath: _mseStr(
      _mseFirst(map, const ['tempPath', 'temp_path', 'sourcePath']),
      previous?.tempPath ?? '',
    ),
    rawTempPath: _mseStr(map['rawTempPath'], previous?.rawTempPath ?? ''),
    encrypted: _mseBool(
      map['encrypted'],
      previous?.encrypted ?? fallbackEncrypted ?? false,
    ),
    keyCount: _mseInt(
      _mseFirst(map, const ['keyCount', 'key_count']),
      previous?.keyCount ?? fallbackKeyCount ?? 0,
    ),
    decrypted: _mseBool(
      map['decrypted'],
      previous?.decrypted ?? false,
    ),
    decoding: _mseBool(
      _mseFirst(map, const ['decoding', 'playing']),
      previous?.decoding ?? false,
    ),
    width: width,
    height: height,
    bytesWritten: bytesWritten,
    chunks: chunks,
    buffered: buffered,
    sourceBuffers: sourceBuffers,
    ended: ended,
    closed: closed,
  );
}

/// Safe Dart wrapper around the `rust_browser/mse` MethodChannel.
class NativeMseChannel {
  NativeMseChannel({
    MethodChannel? channel,
    bool listenEvents = true,
  })  : _channel = channel ?? const MethodChannel(kNativeMseChannelName),
        _listenEvents = listenEvents {
    if (_listenEvents) {
      _channel.setMethodCallHandler(_handleNativeCall);
    }
  }

  final MethodChannel _channel;
  final bool _listenEvents;
  final StreamController<NativeMseEvent> _events =
      StreamController<NativeMseEvent>.broadcast();
  final Map<String, StreamController<NativeMseEvent>> _eventTypeControllers =
      <String, StreamController<NativeMseEvent>>{};
  bool _disposed = false;

  Stream<NativeMseEvent> get events => _events.stream;
  bool get isDisposed => _disposed;
  MethodChannel get methodChannel => _channel;

  /// Per-type filtered event stream backed by an events map. Supports
  /// `updateend`, `ended`, `error`, `stateChanged`, `durationChanged`,
  /// `position`, `sourceopen`, `streamStart`, or `*` for all events.
  Stream<NativeMseEvent> eventsFor(String type) {
    final key = type.trim();
    final normalized = key.toLowerCase().replaceAll('_', '').replaceAll('-', '');
    final canonical = normalized == 'durationchanged'
        ? 'durationChanged'
        : normalized == 'statechanged'
            ? 'stateChanged'
            : normalized == 'streamstart'
                ? 'streamStart'
                : key;
    final mapKey = canonical.isEmpty ? '*' : canonical;
    var controller = _eventTypeControllers[mapKey];
    if (controller == null || controller.isClosed) {
      controller = StreamController<NativeMseEvent>.broadcast();
      _eventTypeControllers[mapKey] = controller;
    }
    return controller.stream;
  }

  void _dispatchEvent(NativeMseEvent event) {
    if (!_events.isClosed) _events.add(event);
    final wildcard = _eventTypeControllers['*'];
    if (wildcard != null && !wildcard.isClosed) wildcard.add(event);
    final specific = _eventTypeControllers[event.type];
    if (specific != null && !specific.isClosed) specific.add(event);
  }

  Future<void> _handleNativeCall(MethodCall call) async {
    if (_disposed) return;
    if (call.method != kNativeMseEventMethod && call.method != 'mseEvent') {
      return;
    }
    final args = call.arguments;
    if (args is! Map) return;
    try {
      final event = NativeMseEvent.fromMap(args);
      _dispatchEvent(event);
    } catch (_) {
      // Ignore malformed native events; explicit getState/getPosition remains
      // authoritative.
    }
  }

  Map<String, Object?> _baseArgs([Map<String, Object?>? extra]) {
    return <String, Object?>{
      'protocolVersion': kNativeMseProtocolVersion,
      if (extra != null) ...extra,
    };
  }

  Future<Object?> _invoke(
    String operation,
    Map<String, Object?> args,
  ) async {
    if (_disposed) {
      throw NativeMseException(
        operation: operation,
        code: 'DISPOSED',
        message: 'NativeMseChannel is disposed',
      );
    }
    try {
      return await _channel.invokeMethod<Object?>(operation, _baseArgs(args));
    } on MissingPluginException catch (e) {
      throw NativeMseException(
        operation: operation,
        code: 'MISSING_PLUGIN',
        message: 'Native MSE plugin ($kNativeMseChannelName) is not registered: '
            '${e.message ?? 'MissingPluginException'}',
        missingPlugin: true,
        fallbackAvailable: true,
      );
    } on PlatformException catch (e) {
      throw NativeMseException(
        operation: operation,
        code: e.code,
        message: e.message ?? e.code,
        details: e.details,
        missingPlugin:
            e.code == 'MISSING_PLUGIN' || e.code == 'NOT_IMPLEMENTED',
        fallbackAvailable: _mseFallbackSignal(e.details) ||
            e.code == 'NOT_IMPLEMENTED' ||
            e.code == 'UNSUPPORTED' && _mseFallbackSignal(e.details),
      );
    } on NativeMseException {
      rethrow;
    } catch (e) {
      throw NativeMseException(
        operation: operation,
        code: 'CHANNEL_ERROR',
        message: '$e',
      );
    }
  }

  /// Probes native platform MSE capabilities. Never throws: missing plugins,
  /// platform exceptions and malformed responses normalize to honest
  /// unavailable [NativeMseCapabilities] with `missingPlugin`/`fallbackAvailable`.
  Future<NativeMseCapabilities> probeCapabilities({bool refresh = false}) async {
    try {
      final response = await _channel.invokeMethod<Object?>(
        'probeCapabilities',
        _baseArgs(<String, Object?>{
          if (refresh) 'forceRefresh': true,
        }),
      );
      if (response == null) {
        return NativeMseCapabilities.unavailable(
          notes: 'Native MSE probe returned no capabilities',
          reason: 'empty probe response',
        );
      }
      if (response is bool) {
        final platform = currentNativeMsePlatformName();
        final backend = platform == 'android'
            ? 'android_mediaplayer'
            : platform == 'windows'
                ? 'windows_media_foundation'
                : platform == 'linux'
                    ? 'linux_gstreamer'
                    : 'native';
        return NativeMseCapabilities(
          available: response,
          platform: platform,
          backend: backend,
          supportsSourceBuffer: response,
          supportsPlayback: response,
          supportsSeek: response,
          supportsPositionEvents: response,
          notes: response
              ? 'Native MSE probe reported availability'
              : 'Native MSE probe reported unavailable',
          fallbackAvailable: true,
        );
      }
      if (response is Map) {
        return NativeMseCapabilities.fromMap(response);
      }
      return NativeMseCapabilities.unavailable(
        notes: 'Native MSE probe returned an unsupported response type '
            '(${response.runtimeType})',
      );
    } on MissingPluginException catch (e) {
      return NativeMseCapabilities.unavailable(
        notes: 'Native MSE plugin ($kNativeMseChannelName) is not registered; '
            'FFmpeg MSE fallback applies',
        reason: 'MissingPluginException: ${e.message ?? ''}'.trim(),
        missingPlugin: true,
      );
    } on PlatformException catch (e) {
      return NativeMseCapabilities.unavailable(
        backend: 'error',
        notes: 'Native MSE probe failed (${e.code}): ${e.message ?? ''}',
        reason: e.message ?? e.code,
        missingPlugin: e.code == 'MISSING_PLUGIN' || e.code == 'NOT_IMPLEMENTED',
      );
    } catch (e) {
      return NativeMseCapabilities.unavailable(
        backend: 'error',
        notes: 'Native MSE probe failed: $e',
        reason: '$e',
      );
    }
  }

  Future<NativeMseCapabilities> probe({bool refresh = false}) =>
      probeCapabilities(refresh: refresh);

  Future<NativeMseSession> createSession({
    String mime = '',
    bool autoPlay = true,
    String? sessionId,
  }) async {
    final response = await _invoke('createSession', <String, Object?>{
      if (mime.trim().isNotEmpty) 'mime': mime.trim(),
      'autoPlay': autoPlay,
      if (sessionId != null && sessionId.trim().isNotEmpty)
        'sessionId': sessionId.trim(),
    });
    return NativeMseSession.fromResponse(
      response,
      mime: mime.trim(),
      requestedSessionId: sessionId,
    );
  }

  Future<NativeMseSourceBuffer> createSourceBuffer({
    required String sessionId,
    required String mime,
    bool encrypted = false,
    int? sourceBufferId,
  }) async {
    final effectiveMime = mime.trim();
    if (sessionId.trim().isEmpty) {
      throw const NativeMseException(
        operation: 'createSourceBuffer',
        code: 'INVALID_ARGS',
        message: 'createSourceBuffer requires a sessionId',
      );
    }
    if (effectiveMime.isEmpty) {
      throw const NativeMseException(
        operation: 'createSourceBuffer',
        code: 'INVALID_ARGS',
        message: 'createSourceBuffer requires a non-empty mime type',
      );
    }
    final response = await _invoke('createSourceBuffer', <String, Object?>{
      'sessionId': sessionId,
      'mime': effectiveMime,
      'encrypted': encrypted,
      if (sourceBufferId != null && sourceBufferId > 0)
        'sourceBufferId': sourceBufferId,
    });
    return NativeMseSourceBuffer.fromResponse(
      response,
      mime: effectiveMime,
      encrypted: encrypted,
      requestedId: sourceBufferId,
    );
  }

  Future<Map<String, Object?>> appendBuffer({
    required String sessionId,
    required int sourceBufferId,
    required Uint8List bytes,
    String? mime,
    int maxAppendBytes = kNativeMseDefaultMaxAppendBytes,
  }) async {
    if (sessionId.trim().isEmpty) {
      throw const NativeMseException(
        operation: 'appendBuffer',
        code: 'INVALID_ARGS',
        message: 'appendBuffer requires a sessionId',
      );
    }
    if (sourceBufferId <= 0) {
      throw const NativeMseException(
        operation: 'appendBuffer',
        code: 'INVALID_ARGS',
        message: 'appendBuffer requires a positive sourceBufferId',
      );
    }
    if (maxAppendBytes > 0 && bytes.length > maxAppendBytes) {
      throw NativeMseException(
        operation: 'appendBuffer',
        code: 'PAYLOAD_TOO_LARGE',
        message: 'appendBuffer payload ${bytes.length} bytes exceeds cap '
            '$maxAppendBytes',
      );
    }
    final response = await _invoke('appendBuffer', <String, Object?>{
      'sessionId': sessionId,
      'sourceBufferId': sourceBufferId,
      'sbId': sourceBufferId,
      'bytes': bytes,
      'base64': base64Encode(bytes),
      'byteLength': bytes.length,
      if (mime != null && mime.trim().isNotEmpty) 'mime': mime.trim(),
    });
    return _normalizeResult('appendBuffer', response);
  }

  Future<Map<String, Object?>> addKey({
    required String sessionId,
    required String keyIdHex,
    required String keyHex,
    String? ivHex,
  }) async {
    if (sessionId.trim().isEmpty) {
      throw const NativeMseException(
        operation: 'addKey',
        code: 'INVALID_ARGS',
        message: 'addKey requires a sessionId',
      );
    }
    String normalizeKey(String raw, String what, {List<int> lengths = const [32]}) {
      var s = raw.trim();
      if (s.startsWith('0x') || s.startsWith('0X')) s = s.substring(2);
      if (!RegExp(r'^[0-9a-fA-F]+$').hasMatch(s) || s.length.isOdd) {
        throw NativeMseException(
          operation: 'addKey',
          code: 'INVALID_ARGS',
          message: '$what must be hexadecimal',
        );
      }
      if (!lengths.contains(s.length)) {
        throw NativeMseException(
          operation: 'addKey',
          code: 'INVALID_ARGS',
          message: '$what must be ${lengths.map((l) => l ~/ 2).join('/')} bytes',
        );
      }
      return s.toLowerCase();
    }

    final kid = normalizeKey(keyIdHex, 'keyIdHex');
    final key = normalizeKey(keyHex, 'keyHex');
    String? iv;
    if (ivHex != null && ivHex.trim().isNotEmpty) {
      iv = normalizeKey(ivHex, 'ivHex', lengths: const [16, 32]);
    }
    final response = await _invoke('addKey', <String, Object?>{
      'sessionId': sessionId,
      'keyIdHex': kid,
      'keyHex': key,
      if (iv != null) 'ivHex': iv,
    });
    return _normalizeResult('addKey', response);
  }

  Future<Map<String, Object?>> removeRange({
    required String sessionId,
    int? sourceBufferId,
    required double startSec,
    required double endSec,
  }) async {
    if (!startSec.isFinite || !endSec.isFinite || startSec < 0 || endSec <= startSec) {
      throw const NativeMseException(
        operation: 'removeRange',
        code: 'INVALID_ARGS',
        message: 'removeRange requires finite 0 <= startSec < endSec',
      );
    }
    final response = await _invoke('removeRange', <String, Object?>{
      'sessionId': sessionId,
      if (sourceBufferId != null && sourceBufferId > 0)
        'sourceBufferId': sourceBufferId,
      'startSec': startSec,
      'endSec': endSec,
    });
    return _normalizeResult('removeRange', response);
  }

  Future<Map<String, Object?>> setDuration(
    String sessionId,
    double seconds,
  ) async {
    if (!seconds.isFinite || seconds < 0 || seconds > 86400) {
      throw const NativeMseException(
        operation: 'setDuration',
        code: 'INVALID_ARGS',
        message: 'setDuration requires a finite duration in [0, 86400] seconds',
      );
    }
    final response = await _invoke('setDuration', <String, Object?>{
      'sessionId': sessionId,
      'duration': seconds,
      'durationSeconds': seconds,
      'durationMs': seconds * 1000.0,
    });
    return _normalizeResult('setDuration', response);
  }

  Future<Map<String, Object?>> endOfStream({
    required String sessionId,
    String? error,
  }) async {
    final response = await _invoke('endOfStream', <String, Object?>{
      'sessionId': sessionId,
      if (error != null && error.trim().isNotEmpty) 'error': error.trim(),
    });
    return _normalizeResult('endOfStream', response);
  }

  Future<Map<String, Object?>> play({required String sessionId}) async {
    final response = await _invoke('play', <String, Object?>{
      'sessionId': sessionId,
    });
    return _normalizeResult('play', response);
  }

  Future<Map<String, Object?>> pause({required String sessionId}) async {
    final response = await _invoke('pause', <String, Object?>{
      'sessionId': sessionId,
    });
    return _normalizeResult('pause', response);
  }

  Future<Map<String, Object?>> seek({
    required String sessionId,
    required double positionMs,
  }) async {
    if (!positionMs.isFinite || positionMs < 0) {
      throw const NativeMseException(
        operation: 'seek',
        code: 'INVALID_ARGS',
        message: 'seek requires a finite non-negative positionMs',
      );
    }
    final response = await _invoke('seek', <String, Object?>{
      'sessionId': sessionId,
      'positionMs': positionMs,
      'positionSeconds': positionMs / 1000.0,
    });
    return _normalizeResult('seek', response);
  }

  Future<NativeMsePosition> getPosition({required String sessionId}) async {
    final response = await _invoke('getPosition', <String, Object?>{
      'sessionId': sessionId,
    });
    return NativeMsePosition.fromResponse(response, sessionId: sessionId);
  }

  Future<MseState> getState({
    required String sessionId,
    int numericId = 1,
    MseState? previous,
    String fallbackReadyState = 'open',
    bool? fallbackEncrypted,
    int? fallbackKeyCount,
  }) async {
    final response = await _invoke('getState', <String, Object?>{
      'sessionId': sessionId,
    });
    if (response is Map) {
      final map = _mseMap(response);
      if (map['available'] == false ||
          map['ok'] == false ||
          (map['error'] != null && _mseStr(map['error']).isNotEmpty)) {
        throw NativeMseException(
          operation: 'getState',
          code: _mseStr(map['code'], 'STATE_FAILED'),
          message: _mseStr(
            _mseFirst(map, const ['message', 'reason', 'error', 'notes']),
            'Native MSE getState failed',
          ),
          details: map,
          fallbackAvailable: _mseFallbackSignal(map),
        );
      }
    }
    return nativeMseStateFromMap(
      response,
      id: numericId,
      previous: previous,
      fallbackReadyState: fallbackReadyState,
      fallbackEncrypted: fallbackEncrypted,
      fallbackKeyCount: fallbackKeyCount,
    );
  }

  Future<Map<String, Object?>> closeSession(String sessionId) async {
    final response = await _invoke('closeSession', <String, Object?>{
      'sessionId': sessionId,
    });
    final map = _normalizeResult('closeSession', response);
    map['closed'] = true;
    return map;
  }

  /// Pulls the latest decoded video frame from the native frame bridge.
  /// Returns `null` when no frame is queued or the backend honestly reports
  /// `frameBridge: false` / `available: false`.
  Future<NativeMseFrame?> takeVideoFrame({
    required String sessionId,
    bool consume = true,
    int maxBytes = kNativeMseDefaultMaxVideoFrameBytes,
  }) async {
    if (sessionId.trim().isEmpty) {
      throw const NativeMseException(
        operation: 'takeVideoFrame',
        code: 'INVALID_ARGS',
        message: 'takeVideoFrame requires a sessionId',
      );
    }
    if (maxBytes <= 0) {
      throw const NativeMseException(
        operation: 'takeVideoFrame',
        code: 'INVALID_ARGS',
        message: 'takeVideoFrame maxBytes must be positive',
      );
    }
    final response = await _invoke('takeVideoFrame', <String, Object?>{
      'sessionId': sessionId.trim(),
      'consume': consume,
    });
    return NativeMseFrame.tryParse(
      response,
      fallbackSessionId: sessionId.trim(),
      maxBytes: maxBytes,
    );
  }

  Future<Map<String, Object?>> setVolume({
    required String sessionId,
    required double volume,
  }) async {
    if (!volume.isFinite || volume < 0.0 || volume > 1.0) {
      throw const NativeMseException(
        operation: 'setVolume',
        code: 'INVALID_ARGS',
        message: 'setVolume requires a finite volume in [0, 1]',
      );
    }
    final response = await _invoke('setVolume', <String, Object?>{
      'sessionId': sessionId,
      'volume': volume,
    });
    return _normalizeResult('setVolume', response);
  }

  Future<Map<String, Object?>> mute({
    required String sessionId,
    required bool muted,
  }) async {
    final response = await _invoke('mute', <String, Object?>{
      'sessionId': sessionId,
      'muted': muted,
    });
    return _normalizeResult('mute', response);
  }

  Future<Map<String, Object?>> setMuted({
    required String sessionId,
    required bool muted,
  }) =>
      mute(sessionId: sessionId, muted: muted);

  Future<Map<String, Object?>> release() async {
    final response = await _invoke('release', const <String, Object?>{});
    return _normalizeResult('release', response);
  }

  Map<String, Object?> _normalizeResult(String operation, dynamic response) {
    if (response == null) return <String, Object?>{'ok': true};
    if (response is bool) return <String, Object?>{'ok': response};
    if (response is Map) {
      final map = Map<String, dynamic>.from(_mseMap(response));
      if (map['available'] == false ||
          map['ok'] == false ||
          (map['error'] != null && _mseStr(map['error']).isNotEmpty)) {
        throw NativeMseException(
          operation: operation,
          code: _mseStr(map['code'], 'OPERATION_FAILED'),
          message: _mseStr(
            _mseFirst(map, const ['message', 'reason', 'error', 'notes']),
            'Native MSE $operation failed',
          ),
          details: map,
          fallbackAvailable: _mseFallbackSignal(map),
        );
      }
      return Map<String, Object?>.from(map);
    }
    return <String, Object?>{'ok': true, 'value': response};
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    if (_listenEvents) {
      try {
        _channel.setMethodCallHandler(null);
      } catch (_) {}
    }
    for (final controller in _eventTypeControllers.values) {
      if (!controller.isClosed) await controller.close();
    }
    _eventTypeControllers.clear();
    if (!_events.isClosed) await _events.close();
  }
}

/// Convenience top-level capability probe mirroring the FFmpeg `mseSupported`
/// probe, but for the native platform MSE plugin.
Future<NativeMseCapabilities> probeNativeMseCapabilities({
  NativeMseChannel? channel,
  bool refresh = false,
}) async {
  if (channel != null) return channel.probeCapabilities(refresh: refresh);
  final temp = NativeMseChannel();
  try {
    return await temp.probeCapabilities(refresh: refresh);
  } finally {
    unawaited(temp.dispose());
  }
}

int _nativeMseControllerSeq = 0;

/// Native platform MSE controller implementing [MseControllerLike].
///
/// On initialization it probes the `rust_browser/mse` plugin, creates a native
/// media session and primary SourceBuffer, and wires `mseEvents` back into
/// [MseState]. When the plugin is missing, unavailable, or fails during
/// initialization, and [allowFallback] is true, it transparently delegates to
/// the existing FFmpeg-backed [MsePlayerController] (or [fallbackFactory]).
class NativeMsePlayerController extends ChangeNotifier
    implements MseControllerLike {
  NativeMsePlayerController({
    NativeMseChannel? channel,
    String mime = defaultMseMime,
    this.width = 480,
    this.height = 270,
    this.sourceBufferId = 1,
    this.autoPlay = true,
    this.allowFallback = true,
    NativeMseCapabilities? capabilities,
    MseControllerLike Function()? fallbackFactory,
    this.disposeChannelOnDispose = false,
  })  : _channel = channel ?? NativeMseChannel(),
        _ownsChannel = channel == null,
        _effectiveMime = mime.trim().isEmpty ? defaultMseMime : mime.trim(),
        _capabilities = capabilities,
        _fallbackFactory = fallbackFactory,
        _sourceBufferId = sourceBufferId > 0 ? sourceBufferId : 1,
        _sessionIdInt = ++_nativeMseControllerSeq {
    _wantPlaying = autoPlay;
    _ready = _initialize();
  }

  final NativeMseChannel _channel;
  final bool _ownsChannel;
  final int width;
  final int height;
  final int sourceBufferId;
  final bool autoPlay;
  final bool allowFallback;
  final MseControllerLike Function()? _fallbackFactory;
  final bool disposeChannelOnDispose;

  String _effectiveMime;
  int _sourceBufferId;
  int _sessionIdInt;
  NativeMseCapabilities? _capabilities;
  MseControllerLike? _fallback;
  StreamSubscription<NativeMseEvent>? _eventSub;
  final StreamController<NativeMseFrame> _frameController =
      StreamController<NativeMseFrame>.broadcast();
  NativeMseFrame? _lastFrame;
  Timer? _frameTimer;
  bool _framePolling = false;
  int _frameCount = 0;
  double _volume = 1.0;
  bool _muted = false;
  late final Future<void> _ready;

  bool _disposed = false;
  bool _initializing = true;
  bool _sessionReady = false;
  bool _supported = false;
  bool _usingFallback = false;
  bool _closed = false;
  bool _encrypted = false;
  bool _playing = false;
  bool _wantPlaying = false;
  int _keyCount = 0;
  int _updateEndCount = 0;
  double _positionMs = 0.0;
  double _durationMs = 0.0;
  String _readyState = 'closed';
  String? _nativeSessionId;
  String? _error;
  String? _fallbackReason;
  MseState? _state;

  MseState? get state => _usingFallback ? _fallback?.state : _state;
  NativeMseCapabilities? get capabilities => _capabilities;
  NativeMseCapabilities? get nativeCapabilities => _capabilities;
  String? get nativeSessionId => _nativeSessionId;
  bool get usingFallback => _usingFallback;
  MseControllerLike? get fallbackController => _fallback;
  String get backend => _usingFallback ? 'ffmpeg' : 'native';
  Future<void> get ready => _ready;
  bool get isInitialized => !_initializing;
  String get readyState =>
      _usingFallback ? (_fallback?.state?.readyState ?? 'closed') : _readyState;
  double get positionMs {
    if (_usingFallback) {
      final fb = _fallback;
      if (fb is MsePlayerController) return fb.positionMs;
    }
    return _positionMs;
  }

  bool get playing {
    if (_usingFallback) {
      final fb = _fallback;
      if (fb is MsePlayerController) return fb.playing;
      return _playing;
    }
    return _playing;
  }
  int get updateEndCount => _updateEndCount;
  Stream<NativeMseEvent> get events => _channel.events;
  bool get frameBridge => _usingFallback ? false : (_capabilities?.frameBridge ?? false);
  NativeMseFrame? get lastFrame => _usingFallback ? null : _lastFrame;
  Stream<NativeMseFrame> get frameStream => _frameController.stream;
  int get frameSerial => _lastFrame?.frameSerial ?? 0;
  int get frameCount => _frameCount;
  bool get framePolling => _framePolling;
  double get volume {
    if (_usingFallback) {
      final fb = _fallback;
      if (fb is MsePlayerController) return fb.volume;
    }
    return _volume;
  }
  bool get muted {
    if (_usingFallback) {
      final fb = _fallback;
      if (fb is MsePlayerController) return fb.muted;
    }
    return _muted;
  }
  String? get fallbackReason => _fallbackReason;
  String get platformBackend =>
      _usingFallback ? 'ffmpeg' : (_capabilities?.backend ?? 'native');

  @override
  bool get supported {
    if (_usingFallback) return _fallback?.supported ?? false;
    if (_initializing) return true;
    return _supported;
  }

  @override
  bool get sessionReady {
    if (_usingFallback) return _fallback?.sessionReady ?? false;
    return _sessionReady;
  }

  @override
  String? get error {
    if (_usingFallback) {
      final fb = _fallback;
      if (fb == null) return _error;
      final e = fb.error;
      if (e != null) return e;
      return fb.supported ? null : (_fallbackReason ?? _error);
    }
    return _error;
  }

  @override
  String get mime =>
      _usingFallback ? (_fallback?.mime ?? _effectiveMime) : _effectiveMime;

  @override
  bool get isClosed =>
      _closed ||
      (_usingFallback
          ? (_fallback?.isClosed ?? false)
          : (_state?.closed ?? false));

  @override
  bool get supportsEncrypted => _usingFallback
      ? (_fallback?.supportsEncrypted ?? false)
      : (_capabilities?.supportsEncrypted ?? false);

  @override
  bool get encrypted =>
      _usingFallback ? (_fallback?.encrypted ?? false) : _encrypted;

  @override
  int get keyCount => _usingFallback ? (_fallback?.keyCount ?? 0) : _keyCount;

  @override
  int? get sessionId =>
      _usingFallback ? _fallback?.sessionId : _sessionIdInt;

  @override
  double get durationMs => _usingFallback
      ? (_fallback?.durationMs ?? 0.0)
      : (_state?.durationMs ?? _durationMs);

  @override
  String? get tempPath =>
      _usingFallback ? _fallback?.tempPath : null;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> _initialize() async {
    try {
      final caps =
          _capabilities ?? await _channel.probeCapabilities(refresh: true);
      if (_disposed) return;
      _capabilities = caps;
      if (!_isMimeAllowedBy(caps)) {
        await _activateFallback(
          'Native MSE MIME type "$_effectiveMime" is not supported '
          '(backend ${caps.backend})',
        );
        return;
      }
      if (!caps.available ||
          caps.missingPlugin ||
          !caps.supportsSourceBuffer) {
        await _activateFallback(
          caps.reason ??
              (caps.notes.isNotEmpty
                  ? caps.notes
                  : 'Native MSE backend unavailable; using FFmpeg fallback'),
        );
        return;
      }
      _eventSub = _channel.events.listen(_handleEvent);
      final session = await _channel.createSession(
        mime: _effectiveMime,
        autoPlay: autoPlay,
      );
      if (_disposed) {
        try {
          await _channel.closeSession(session.sessionId);
        } catch (_) {}
        return;
      }
      _nativeSessionId = session.sessionId;
      _sessionIdInt = int.tryParse(session.sessionId) ?? _sessionIdInt;
      final sb = await _channel.createSourceBuffer(
        sessionId: session.sessionId,
        mime: _effectiveMime,
        encrypted: false,
        sourceBufferId: _sourceBufferId,
      );
      if (_disposed) {
        try {
          await _channel.closeSession(session.sessionId);
        } catch (_) {}
        return;
      }
      _sourceBufferId = sb.id;
      _sessionReady = true;
      _supported = true;
      _initializing = false;
      _readyState = 'open';
      _error = null;
      try {
        final st = await _channel.getState(
          sessionId: session.sessionId,
          numericId: _sessionIdInt,
          previous: _state,
          fallbackReadyState: 'open',
          fallbackEncrypted: _encrypted,
          fallbackKeyCount: _keyCount,
        );
        if (!_disposed) _applyState(st);
      } catch (_) {
        // Initial state query is best-effort; append/events/getState remain
        // authoritative.
      }
      if (autoPlay && !_disposed) {
        try {
          final res = await _channel.play(sessionId: session.sessionId);
          _playing = _responsePlaying(res) ?? true;
          _applyResponseState(res, fallbackReadyState: _readyState);
        } catch (_) {
          // Playback intent is preserved in autoPlay; callers can retry play().
        }
      }
      _notify();
    } on NativeMseException catch (e) {
      await _handleInitFailure('Native MSE init failed: ${e.message}', e);
    } catch (e) {
      await _handleInitFailure('Native MSE init failed: $e', null);
    }
  }

  bool _isMimeAllowedBy(NativeMseCapabilities caps) {
    if (!caps.available) return true;
    if (caps.supportedMimeTypes.isEmpty) return true;
    return caps.isTypeSupported(_effectiveMime);
  }

  Future<void> _handleInitFailure(String reason, Object? cause) async {
    if (_disposed) return;
    final sessionId = _nativeSessionId;
    if (sessionId != null) {
      try {
        await _channel.closeSession(sessionId);
      } catch (_) {}
      _nativeSessionId = null;
    }
    await _eventSub?.cancel();
    _eventSub = null;
    if (allowFallback) {
      await _activateFallback(reason, cause);
    } else {
      _error = reason;
      _supported = false;
      _initializing = false;
      _sessionReady = false;
      _notify();
    }
  }

  Future<void> _activateFallback(String reason, [Object? cause]) async {
    if (_disposed) return;
    await _eventSub?.cancel();
    _eventSub = null;
    _fallbackReason = reason;
    _supported = false;
    _sessionReady = false;
    _initializing = false;
    _error = null;
    if (cause is NativeMseException && cause.fallbackAvailable) {
      _fallbackReason = '$reason (FFmpeg external-key fallback available)';
    }
    if (!allowFallback) {
      _usingFallback = false;
      _fallback = null;
      _error = reason;
      _notify();
      return;
    }
    _usingFallback = true;
    try {
      final factory = _fallbackFactory ??
          () => MsePlayerController(
                mime: _effectiveMime,
                width: width,
                height: height,
                sourceBufferId: _sourceBufferId,
                autoPlay: autoPlay,
              );
      final fb = factory();
      _fallback = fb;
      if (fb is ChangeNotifier) {
        (fb as ChangeNotifier).addListener(_onFallbackChanged);
      }
      _supported = fb.supported;
      _sessionReady = fb.sessionReady;
      final fbError = fb.error;
      _error = fbError ?? (fb.supported ? null : _fallbackReason);
    } catch (e) {
      _error = '$reason (FFmpeg fallback failed: $e)';
      _supported = false;
      _sessionReady = false;
    }
    _notify();
  }

  void _onFallbackChanged() {
    if (_disposed) return;
    _supported = _fallback?.supported ?? false;
    _sessionReady = _fallback?.sessionReady ?? false;
    _notify();
  }

  void _applyState(MseState st) {
    _state = st;
    _readyState = st.readyState;
    _encrypted = st.encrypted;
    _keyCount = st.keyCount;
    if (st.durationMs > 0 || st.duration > 0) {
      _durationMs = st.durationMs;
    }
    if (st.closed) _sessionReady = false;
  }

  MseState _parseState(
    dynamic raw, {
    String? fallbackReadyState,
    bool clearError = false,
    bool? fallbackEncrypted,
    int? fallbackKeyCount,
  }) {
    var map = _mseMap(raw);
    if (clearError && !map.containsKey('error')) {
      map['error'] = null;
    }
    return nativeMseStateFromMap(
      map,
      id: _sessionIdInt,
      previous: _state,
      fallbackReadyState: fallbackReadyState ?? _readyState,
      fallbackEncrypted: fallbackEncrypted ?? _encrypted,
      fallbackKeyCount: fallbackKeyCount ?? _keyCount,
    );
  }

  bool? _responsePlaying(Map<String, dynamic> map) {
    if (map.containsKey('playing')) return _mseBool(map['playing'], false);
    final stateText = _mseStr(
      _mseFirst(map, const ['state', 'playbackState', 'playback_state']),
    ).toLowerCase();
    if (stateText == 'playing') return true;
    if (stateText == 'paused' || stateText == 'ended' || stateText == 'idle') {
      return false;
    }
    return null;
  }

  void _applyResponseState(
    Map<String, Object?> response, {
    String? fallbackReadyState,
    bool clearError = false,
    double? positionMs,
  }) {
    final st = _parseState(
      response,
      fallbackReadyState: fallbackReadyState,
      clearError: clearError,
    );
    _applyState(st);
    if (positionMs != null) _positionMs = positionMs;
    final pos = _mseFirst(response, const ['positionMs', 'position_ms']);
    if (pos != null) _positionMs = _mseDouble(pos, _positionMs);
    final dur = _mseFirst(response, const ['durationMs', 'duration_ms']);
    if (dur != null) _durationMs = _mseDouble(dur, _durationMs);
    final play = _responsePlaying(response);
    if (play != null) _playing = play;
  }

  void _handleEvent(NativeMseEvent event) {
    if (_disposed) return;
    final nativeId = _nativeSessionId;
    if (event.sessionId.isNotEmpty &&
        nativeId != null &&
        event.sessionId != nativeId) {
      return;
    }
    if (_usingFallback || nativeId == null) return;
    final raw = Map<String, dynamic>.from(_mseMap(event.raw));
    if (event.readyState.isNotEmpty) raw['readyState'] = event.readyState;
    if (event.durationMs != null) raw['durationMs'] = event.durationMs;
    switch (event.type) {
      case 'sourceopen':
        _readyState = 'open';
        _error = null;
        raw['readyState'] = 'open';
        raw['error'] = null;
        _applyState(_parseState(
          raw,
          fallbackReadyState: 'open',
          clearError: true,
        ));
        break;
      case 'updateend':
        _updateEndCount++;
        raw['readyState'] = _readyState == 'closed' ? 'open' : _readyState;
        if (event.sourceBufferId != null) {
          raw['sourceBufferId'] = event.sourceBufferId;
        }
        _applyState(_parseState(raw, clearError: true));
        break;
      case 'error':
        final message = event.message.isNotEmpty
            ? event.message
            : (event.code.isNotEmpty ? event.code : 'Native MSE error');
        _error = message;
        _readyState = 'error';
        raw['readyState'] = 'error';
        raw['error'] = message;
        raw['message'] = message;
        _applyState(_parseState(raw, fallbackReadyState: 'error'));
        _playing = false;
        _stopFramePollingInternal();
        break;
      case 'ended':
        _readyState = 'ended';
        _playing = false;
        _stopFramePollingInternal();
        raw['readyState'] = 'ended';
        raw['ended'] = true;
        _applyState(_parseState(raw, fallbackReadyState: 'ended'));
        break;
      case 'durationChanged':
        final durationMs = event.durationMs ??
            _mseDouble(
              _mseFirst(raw, const ['durationMs', 'duration_ms']),
              _durationMs,
            );
        _durationMs = durationMs;
        final rawSeconds = raw['duration'];
        if (rawSeconds != null) {
          _durationMs = _mseDouble(rawSeconds, durationMs / 1000.0) * 1000.0;
        }
        raw['durationMs'] = _durationMs;
        raw['duration'] = _durationMs / 1000.0;
        _applyState(_parseState(raw, clearError: true));
        break;
      case 'streamStart':
        raw['streamStart'] = true;
        _applyState(_parseState(raw, clearError: true));
        break;
      case 'stateChanged':
        final st = _parseState(raw);
        _applyState(st);
        if (event.readyState.isNotEmpty) _readyState = event.readyState;
        final play = _responsePlaying(raw);
        if (play != null) _playing = play;
        break;
      case 'position':
        if (event.positionMs != null) _positionMs = event.positionMs!;
        if (event.durationMs != null) _durationMs = event.durationMs!;
        final rawDurSec = raw['duration'];
        if (rawDurSec != null) {
          _durationMs = _mseDouble(rawDurSec, _durationMs / 1000.0) * 1000.0;
        }
        _applyState(_parseState(raw, clearError: true));
        break;
      default:
        _applyState(_parseState(raw));
    }
    _notify();
  }

  Future<void> _ensureReady() async {
    if (_disposed) {
      throw StateError('Native MSE controller has been disposed');
    }
    await _ready;
    if (_disposed) {
      throw StateError('Native MSE controller has been disposed');
    }
  }

  Future<void> _ensureNativeSession() async {
    await _ensureReady();
    if (_usingFallback) return;
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
  }

  @override
  Future<void> addSourceBuffer(int sourceBufferId, String mime) async {
    await _ensureNativeSession();
    if (_usingFallback) {
      return _fallback!.addSourceBuffer(sourceBufferId, mime);
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    final effectiveMime = mime.trim();
    if (effectiveMime.isEmpty) {
      throw StateError('MSE addSourceBuffer requires a MIME type');
    }
    try {
      final sb = await _channel.createSourceBuffer(
        sessionId: _nativeSessionId!,
        mime: effectiveMime,
        encrypted: false,
        sourceBufferId: sourceBufferId > 0 ? sourceBufferId : null,
      );
      _error = null;
      _state = _parseState(<String, Object?>{
        'error': null,
        'sourceBuffers': <Object?>[
          ...?_state?.sourceBuffers.map((s) => <String, Object?>{
                'id': s.id,
                'mime': s.mime,
                'bytes': s.bytes,
                'chunks': s.chunks,
                'removed': s.removed,
                'updating': s.updating,
              }),
          <String, Object?>{
            'id': sb.id,
            'mime': sb.mime,
            'encrypted': sb.encrypted,
            'bytes': 0,
            'chunks': 0,
          },
        ],
      }, clearError: true);
      _notify();
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      throw StateError('MSE addSourceBuffer failed: ${e.message}');
    }
  }

  @override
  Future<void> appendBuffer(
    Uint8List data, {
    String? mime,
    int? sourceBufferId,
  }) async {
    await _ensureNativeSession();
    if (_usingFallback) {
      return _fallback!.appendBuffer(
        data,
        mime: mime,
        sourceBufferId: sourceBufferId,
      );
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    final effectiveMime = (mime ?? _effectiveMime).trim();
    final sbId = sourceBufferId ?? _sourceBufferId;
    try {
      final response = await _channel.appendBuffer(
        sessionId: _nativeSessionId!,
        sourceBufferId: sbId,
        bytes: data,
        mime: effectiveMime.isEmpty ? null : effectiveMime,
        maxAppendBytes: _capabilities?.maxAppendBytes ??
            kNativeMseDefaultMaxAppendBytes,
      );
      _error = null;
      _applyResponseState(
        response,
        fallbackReadyState: _readyState == 'closed' ? 'open' : _readyState,
        clearError: true,
      );
      _notify();
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      throw StateError('MSE appendBuffer failed: ${e.message}');
    }
  }

  Future<void> appendHex(
    String dataHex, {
    String? mime,
    int? sourceBufferId,
  }) async {
    final Uint8List bytes;
    try {
      final clean = dataHex.trim();
      bytes = Uint8List(clean.length ~/ 2);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
      }
    } catch (e) {
      throw StateError('invalid MSE hex payload: $e');
    }
    await appendBuffer(bytes, mime: mime, sourceBufferId: sourceBufferId);
  }

  @override
  Future<void> addKey(String kidHex, String keyHex) async {
    await _ensureNativeSession();
    if (_usingFallback) {
      return _fallback!.addKey(kidHex, keyHex);
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    final key = MediaDrmKey.parse(kidHex, keyHex);
    try {
      final response = await _channel.addKey(
        sessionId: _nativeSessionId!,
        keyIdHex: key.kidHex,
        keyHex: key.keyHex,
      );
      final ok = response['ok'] != false &&
          response['available'] != false &&
          response['supported'] != false &&
          response['injected'] != false;
      final fallbackSignal = _mseFallbackSignal(response) ||
          response['fallback'] == true && response['injected'] == false;
      if (!ok || fallbackSignal) {
        final message = _mseStr(
          _mseFirst(response, const [
            'message',
            'reason',
            'fallbackReason',
            'error',
          ]),
          'Native MSE backend cannot inject content keys; '
              'FFmpeg external-key fallback required',
        );
        _error = message;
        _notify();
        throw UnsupportedError(
          'Native MSE encrypted key injection unavailable: $message '
          '(FFmpeg external-key fallback available)',
        );
      }
      _error = null;
      _encrypted = true;
      _keyCount = _mseInt(
        _mseFirst(response, const ['keyCount', 'key_count']),
        _keyCount + 1,
      );
      _state = _parseState(
        <String, Object?>{
          ...response,
          'error': null,
          'encrypted': true,
          'keyCount': _keyCount,
        },
        clearError: true,
      );
      _notify();
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      final fallback = e.fallbackAvailable ||
          e.code == 'NOT_IMPLEMENTED' ||
          e.code == 'UNSUPPORTED' ||
          e.code == 'KEY_INJECTION_UNSUPPORTED' ||
          e.code == 'UNSUPPORTED_KEY_SYSTEM';
      if (fallback) {
        throw UnsupportedError(
          'Native MSE encrypted key injection unavailable: ${e.message} '
          '(FFmpeg external-key fallback available)',
        );
      }
      throw StateError('MSE addKey failed: ${e.message}');
    }
  }

  @override
  Future<void> removeRange(
    double startSec,
    double endSec, {
    int? sourceBufferId,
  }) async {
    await _ensureNativeSession();
    if (_usingFallback) {
      return _fallback!.removeRange(startSec, endSec, sourceBufferId: sourceBufferId);
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    try {
      final response = await _channel.removeRange(
        sessionId: _nativeSessionId!,
        sourceBufferId: sourceBufferId ?? _sourceBufferId,
        startSec: startSec,
        endSec: endSec,
      );
      _error = null;
      _applyResponseState(response, clearError: true);
      _notify();
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      throw StateError('MSE removeRange failed: ${e.message}');
    }
  }

  @override
  Future<void> abort({int? sourceBufferId}) async {
    await _ensureNativeSession();
    if (_usingFallback) {
      return _fallback!.abort(sourceBufferId: sourceBufferId);
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    final duration = durationMs;
    if (duration > 0) {
      await removeRange(
        0.0,
        duration / 1000.0,
        sourceBufferId: sourceBufferId ?? _sourceBufferId,
      );
    } else {
      _notify();
    }
  }

  @override
  Future<void> changeType(String mime, {int? sourceBufferId}) async {
    await _ensureNativeSession();
    if (_usingFallback) {
      return _fallback!.changeType(mime, sourceBufferId: sourceBufferId);
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    final effectiveMime = mime.trim();
    if (effectiveMime.isEmpty) {
      throw StateError('MSE changeType requires a MIME type');
    }
    throw UnsupportedError(
      'Native MSE protocol v1 does not support changeType; '
      'create a new SourceBuffer instead',
    );
  }

  @override
  Future<void> setDuration(double seconds) async {
    await _ensureNativeSession();
    if (_usingFallback) return _fallback!.setDuration(seconds);
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    try {
      final response = await _channel.setDuration(_nativeSessionId!, seconds);
      _error = null;
      _durationMs = seconds * 1000.0;
      _applyResponseState(
        <String, Object?>{...response, 'duration': seconds},
        clearError: true,
      );
      _notify();
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      throw StateError('MSE setDuration failed: ${e.message}');
    }
  }

  @override
  Future<void> endOfStream({String? error}) async {
    await _ensureNativeSession();
    if (_usingFallback) return _fallback!.endOfStream(error: error);
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    try {
      final response =
          await _channel.endOfStream(sessionId: _nativeSessionId!, error: error);
      final errText = error?.trim() ?? '';
      _error = errText.isEmpty ? null : errText;
      _readyState = errText.isEmpty ? 'ended' : 'error';
      _playing = false;
      _applyResponseState(
        <String, Object?>{
          ...response,
          'readyState': _readyState,
          'ended': errText.isEmpty,
        },
        fallbackReadyState: _readyState,
        clearError: errText.isEmpty,
      );
      if (errText.isNotEmpty) _error = errText;
      _notify();
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      throw StateError('MSE endOfStream failed: ${e.message}');
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _wantPlaying = false;
    _playing = false;
    _stopFramePollingInternal();
    await _eventSub?.cancel();
    _eventSub = null;
    if (_usingFallback) {
      try {
        await _fallback?.close();
      } catch (_) {}
      _sessionReady = false;
      _notify();
      return;
    }
    final id = _nativeSessionId;
    if (id != null) {
      try {
        await _channel.closeSession(id);
      } catch (_) {}
    }
    _sessionReady = false;
    _readyState = 'closed';
    final st = _state;
    if (st != null) {
      _state = MseState(
        id: st.id,
        readyState: 'closed',
        duration: st.duration,
        durationMs: st.durationMs,
        error: st.error,
        tempPath: st.tempPath,
        rawTempPath: st.rawTempPath,
        encrypted: st.encrypted,
        keyCount: st.keyCount,
        decrypted: st.decrypted,
        decoding: false,
        width: st.width,
        height: st.height,
        bytesWritten: st.bytesWritten,
        chunks: st.chunks,
        buffered: st.buffered,
        sourceBuffers: st.sourceBuffers,
        ended: false,
        closed: true,
      );
    }
    _notify();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _closed = true;
    _wantPlaying = false;
    _stopFramePollingInternal();
    if (!_frameController.isClosed) unawaited(_frameController.close());
    final sub = _eventSub;
    _eventSub = null;
    if (sub != null) unawaited(sub.cancel());
    final fb = _fallback;
    if (fb != null) {
      if (fb is ChangeNotifier) {
        (fb as ChangeNotifier).removeListener(_onFallbackChanged);
      }
      try {
        fb.dispose();
      } catch (_) {}
    }
    final id = _nativeSessionId;
    if (id != null) {
      unawaited(_channel.closeSession(id).catchError((_) => <String, Object?>{}));
    }
    if (_ownsChannel || disposeChannelOnDispose) {
      unawaited(() async {
        try {
          await _channel.release();
        } catch (_) {}
        await _channel.dispose();
      }());
    }
    super.dispose();
  }

  // ---- Native playback controls / state refresh ----------------------------

  Future<void> play() async {
    await _ensureNativeSession();
    if (_usingFallback) {
      final fb = _fallback;
      if (fb is MsePlayerController) fb.play();
      _wantPlaying = true;
      _playing = true;
      _notify();
      return;
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    try {
      final response = await _channel.play(sessionId: _nativeSessionId!);
      _error = null;
      _wantPlaying = true;
      _playing = _responsePlaying(response) ?? true;
      _applyResponseState(response, clearError: true);
      _notify();
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      throw StateError('MSE play failed: ${e.message}');
    }
  }

  Future<void> pause() async {
    await _ensureNativeSession();
    if (_usingFallback) {
      final fb = _fallback;
      if (fb is MsePlayerController) fb.pause();
      _wantPlaying = false;
      _playing = false;
      _notify();
      return;
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    try {
      final response = await _channel.pause(sessionId: _nativeSessionId!);
      _error = null;
      _wantPlaying = false;
      _playing = false;
      _applyResponseState(response, clearError: true);
      _notify();
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      throw StateError('MSE pause failed: ${e.message}');
    }
  }

  Future<void> togglePlay() => _wantPlaying ? pause() : play();

  Future<void> seek(double positionMs) async {
    if (!positionMs.isFinite || positionMs < 0) {
      throw StateError('MSE seek requires a finite non-negative position');
    }
    await _ensureNativeSession();
    if (_usingFallback) {
      final fb = _fallback;
      if (fb is MsePlayerController) fb.seekTo(positionMs);
      _positionMs = positionMs;
      _notify();
      return;
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    try {
      final response = await _channel.seek(
        sessionId: _nativeSessionId!,
        positionMs: positionMs,
      );
      _error = null;
      _positionMs = positionMs;
      _applyResponseState(response, clearError: true, positionMs: positionMs);
      _notify();
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      throw StateError('MSE seek failed: ${e.message}');
    }
  }

  Future<void> seekTo(double positionMs) => seek(positionMs);

  Future<NativeMsePosition> getPosition() async {
    await _ensureNativeSession();
    if (_usingFallback) {
      return NativeMsePosition(
        sessionId: '',
        positionMs: _positionMs,
        durationMs: durationMs,
      );
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    try {
      final pos = await _channel.getPosition(sessionId: _nativeSessionId!);
      _positionMs = pos.positionMs;
      if (pos.durationMs > 0) _durationMs = pos.durationMs;
      _notify();
      return pos;
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      throw StateError('MSE getPosition failed: ${e.message}');
    }
  }

  void _stopFramePollingInternal() {
    _framePolling = false;
    _frameTimer?.cancel();
    _frameTimer = null;
  }

  /// Pulls one decoded video frame from the native appsink frame bridge (Linux
  /// GStreamer). Emits it on [frameStream] and updates [lastFrame]. Returns
  /// `null` when the frame bridge is unavailable or no frame is queued.
  Future<NativeMseFrame?> takeVideoFrame({bool consume = true}) async {
    await _ensureNativeSession();
    if (_usingFallback) return null;
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    if (!frameBridge) return null;
    try {
      final frame = await _channel.takeVideoFrame(
        sessionId: _nativeSessionId!,
        consume: consume,
      );
      if (frame != null) {
        _lastFrame = frame;
        _frameCount++;
        if (!_frameController.isClosed) _frameController.add(frame);
        _notify();
      }
      return frame;
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      throw StateError('MSE takeVideoFrame failed: ${e.message}');
    }
  }

  Future<NativeMseFrame?> pollFrame({bool consume = true}) =>
      takeVideoFrame(consume: consume);

  /// Starts periodic frame polling. No-op when disposed or already polling.
  void startFramePolling({
    Duration interval = const Duration(milliseconds: 50),
  }) {
    if (_disposed || _framePolling) return;
    final effective = interval <= Duration.zero
        ? const Duration(milliseconds: 50)
        : interval;
    _framePolling = true;
    _frameTimer = Timer.periodic(effective, (_) {
      if (_disposed || _usingFallback || _closed) return;
      takeVideoFrame().then((_) {}, onError: (_) {});
    });
  }

  void stopFramePolling() {
    _stopFramePollingInternal();
  }

  Future<void> setVolume(double volume) async {
    if (!volume.isFinite || volume < 0.0 || volume > 1.0) {
      throw StateError('MSE setVolume requires a finite volume in [0, 1]');
    }
    await _ensureNativeSession();
    if (_usingFallback) {
      final fb = _fallback;
      if (fb is MsePlayerController) fb.setVolume(volume);
      _volume = volume;
      _notify();
      return;
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    try {
      final response = await _channel.setVolume(
        sessionId: _nativeSessionId!,
        volume: volume,
      );
      _volume = _mseDouble(response['volume'], volume);
      _muted = _mseBool(response['muted'], _muted);
      _error = null;
      _applyResponseState(response, clearError: true);
      _notify();
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      throw StateError('MSE setVolume failed: ${e.message}');
    }
  }

  Future<void> setMuted(bool muted) async {
    await _ensureNativeSession();
    if (_usingFallback) {
      final fb = _fallback;
      if (fb is MsePlayerController && fb.muted != muted) fb.toggleMute();
      _muted = muted;
      _notify();
      return;
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_closed || _nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    try {
      final response = await _channel.mute(
        sessionId: _nativeSessionId!,
        muted: muted,
      );
      _muted = _mseBool(response['muted'], muted);
      _volume = _mseDouble(response['volume'], _volume);
      _error = null;
      _applyResponseState(response, clearError: true);
      _notify();
    } on NativeMseException catch (e) {
      _error = e.message;
      _notify();
      throw StateError('MSE mute failed: ${e.message}');
    }
  }

  Future<void> mute(bool muted) => setMuted(muted);

  Future<void> toggleMuted() => setMuted(!_muted);

  Future<MseState?> refreshState({bool notify = true}) async {
    await _ensureNativeSession();
    if (_usingFallback) {
      if (_fallback is MsePlayerController) {
        (_fallback as MsePlayerController).refreshState(notify: notify);
      }
      if (notify) _notify();
      return _fallback?.state;
    }
    if (_disposed) throw StateError('Native MSE controller has been disposed');
    if (_nativeSessionId == null) {
      throw StateError('MSE session is closed');
    }
    try {
      final st = await _channel.getState(
        sessionId: _nativeSessionId!,
        numericId: _sessionIdInt,
        previous: _state,
        fallbackReadyState: _readyState,
        fallbackEncrypted: _encrypted,
        fallbackKeyCount: _keyCount,
      );
      _error = st.error ?? _error;
      _applyState(st);
      if (notify) _notify();
      return _state;
    } on NativeMseException catch (e) {
      _error = e.message;
      if (notify) _notify();
      throw StateError('MSE getState failed: ${e.message}');
    }
  }

  Future<MseState?> getState() => refreshState();
}

