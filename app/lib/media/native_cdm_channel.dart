// Native platform CDM MethodChannel adapter (`rust_browser/cdm`).
//
// The Dart layer speaks a small, platform-neutral protocol to native runner
// plugins:
//
// | method | request | response |
// |---|---|---|
// | `probeCapabilities` | `{protocolVersion, forceRefresh?}` | capability map |
// | `createSession` / `openSession` | `{protocolVersion, keySystem, initDataHex/initData, initDataType, mime, sessionType, sessionId?}` | session map/string |
// | `generateRequest` | `{protocolVersion, sessionId, initDataHex/initData, initDataType, mime, keyType?, scopeHex?}` | key request map |
// | `updateLicense` | `{protocolVersion, sessionId, responseHex/responseBytes}` | key status map |
// | `getKeyStatus` | `{protocolVersion, sessionId}` | key status map |
// | `closeSession` | `{protocolVersion, sessionId}` | response |
// | `release` | `{protocolVersion}` | response |
//
// Native -> Dart notifications are delivered as method calls on the same
// channel named `cdmEvents` with a map payload
// `{protocolVersion, type, sessionId?, keyIdHex?, status?, message?, code?}`.
//
// Binary payloads are accepted from native as a byte list (`Uint8List`),
// lowercase hex under `*Hex` keys (or common aliases), or base64. The Dart
// side sends both hex and byte forms for compatibility with all platforms.
// Missing native plugins degrade to honest `available: false` capabilities;
// session operations raise [NativeCdmException] with code `MISSING_PLUGIN`.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

const String kNativeCdmChannelName = 'rust_browser/cdm';
const int kNativeCdmProtocolVersion = 1;

const String kCdmKeySystemWidevine = 'com.widevine.alpha';
const String kCdmKeySystemPlayReady = 'com.microsoft.playready';
const String kCdmKeySystemClearKey = 'org.w3.clearkey';
const String kCdmKeySystemFairPlay = 'com.apple.fps';

const String _hexDigits = '0123456789abcdef';

/// Canonicalizes common EME key-system aliases to their standard identifiers.
String normalizeNativeCdmKeySystem(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return '';
  final lower = value.toLowerCase();
  switch (lower) {
    case 'widevine':
    case 'com.widevine.alpha':
    case 'edef8ba9-79d6-4ace-a3c8-27dcd51d21ed':
      return kCdmKeySystemWidevine;
    case 'playready':
    case 'com.microsoft.playready':
    case 'com.microsoft.playready.recommendation':
    case '9a04f079-9840-4286-ab92-e65be0885f95':
      return kCdmKeySystemPlayReady;
    case 'clearkey':
    case 'org.w3.clearkey':
    case 'webkit-org.w3.clearkey':
    case 'e2719d58-a985-b3c9-781a-b030af78d30e':
      return kCdmKeySystemClearKey;
    case 'fairplay':
    case 'com.apple.fps':
    case 'com.apple.fps.1_0':
    case '94ce86fb-07ff-4f43-adb8-93d2fa968ca2':
      return kCdmKeySystemFairPlay;
    default:
      return value;
  }
}

String nativeCdmBytesToHex(List<int> bytes) {
  final out = StringBuffer();
  for (final b in bytes) {
    final v = b & 0xff;
    out.write(_hexDigits[v >> 4]);
    out.write(_hexDigits[v & 0x0f]);
  }
  return out.toString();
}

String nativeCdmNormalizeHex(Object? value) {
  if (value == null) return '';
  if (value is Uint8List) return nativeCdmBytesToHex(value);
  if (value is ByteData) {
    return nativeCdmBytesToHex(
      value.buffer.asUint8List(value.offsetInBytes, value.lengthInBytes),
    );
  }
  if (value is List<int>) return nativeCdmBytesToHex(value);
  if (value is List) {
    return nativeCdmBytesToHex(
      value.map((e) => e is num ? e.toInt() : int.tryParse('$e') ?? 0).toList(),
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
        return nativeCdmBytesToHex(base64Decode(s.substring(7)));
      } catch (_) {
        return '';
      }
    }
    try {
      final decoded = base64Decode(s);
      if (decoded.isNotEmpty) return nativeCdmBytesToHex(decoded);
    } catch (_) {}
    return '';
  }
  return '';
}

/// Decodes arbitrary native byte payloads into a [Uint8List].
Uint8List nativeCdmDecodeBytes(Object? value) {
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
    final hex = nativeCdmNormalizeHex(value);
    if (hex.isEmpty) return Uint8List(0);
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }
  return Uint8List(0);
}

String currentNativeCdmPlatformName() {
  try {
    if (Platform.isAndroid) return 'android';
    if (Platform.isWindows) return 'windows';
    if (Platform.isLinux) return 'linux';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isIOS) return 'ios';
  } catch (_) {}
  return 'unknown';
}

bool _asBool(dynamic value, [bool fallback = false]) {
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

String _asString(dynamic value, [String fallback = '']) {
  if (value == null) return fallback;
  final s = value.toString().trim();
  return s.isEmpty ? fallback : s;
}

List<String> _asStringList(dynamic value) {
  if (value == null) return <String>[];
  if (value is String) {
    final s = value.trim();
    if (s.isEmpty) return <String>[];
    if (s.startsWith('[')) {
      try {
        return _asStringList(jsonDecode(s));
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

Map<String, dynamic> _asStringMap(dynamic raw) {
  final out = <String, dynamic>{};
  if (raw is Map) {
    raw.forEach((k, v) {
      if (k == null) return;
      out[k.toString()] = v;
    });
  }
  return out;
}

dynamic _firstPresent(Map<String, dynamic> map, List<String> keys) {
  for (final key in keys) {
    if (map.containsKey(key) && map[key] != null) return map[key];
  }
  return null;
}

class NativeCdmKeySystemCapability {
  final String keySystem;
  final bool available;
  final String? securityLevel;
  final String notes;

  const NativeCdmKeySystemCapability({
    required this.keySystem,
    required this.available,
    this.securityLevel,
    this.notes = '',
  });

  Map<String, Object?> toJson() => <String, Object?>{
        'keySystem': keySystem,
        'available': available,
        if (securityLevel != null) 'securityLevel': securityLevel,
        if (notes.isNotEmpty) 'notes': notes,
      };
}

/// Normalized native `probeCapabilities` result.
class NativeCdmCapabilities {
  final bool available;
  final bool supportsPlatformCdm;
  final bool platformDetected;
  final String platform;
  final String backend;
  final List<String> keySystems;
  final Map<String, NativeCdmKeySystemCapability> systems;
  final bool supportsExternalKeys;
  final bool externalKeyFallback;
  final bool supportsEncryptedMse;
  final bool gstreamerAvailable;
  final bool ffmpegExternalKeys;
  final String? securityLevel;
  final String? runtimeVersion;
  final String notes;
  final String? reason;
  final bool missingPlugin;
  final Map<String, Object?> raw;

  const NativeCdmCapabilities({
    required this.available,
    required this.supportsPlatformCdm,
    this.platformDetected = false,
    required this.platform,
    this.backend = 'none',
    this.keySystems = const <String>[],
    this.systems = const <String, NativeCdmKeySystemCapability>{},
    this.supportsExternalKeys = false,
    this.externalKeyFallback = false,
    this.supportsEncryptedMse = false,
    this.gstreamerAvailable = false,
    this.ffmpegExternalKeys = false,
    this.securityLevel,
    this.runtimeVersion,
    this.notes = '',
    this.reason,
    this.missingPlugin = false,
    this.raw = const <String, Object?>{},
  });

  factory NativeCdmCapabilities.unavailable({
    String? platform,
    String backend = 'unavailable',
    String notes = 'Native CDM plugin unavailable',
    String? reason,
    bool missingPlugin = false,
  }) {
    return NativeCdmCapabilities(
      available: false,
      supportsPlatformCdm: false,
      platformDetected: false,
      platform: (platform ?? currentNativeCdmPlatformName()).toLowerCase(),
      backend: backend,
      supportsExternalKeys: false,
      externalKeyFallback: true,
      notes: notes,
      reason: reason ?? notes,
      missingPlugin: missingPlugin,
    );
  }

  factory NativeCdmCapabilities.fromMap(
    Map<dynamic, dynamic> input, {
    bool missingPlugin = false,
  }) {
    final map = _asStringMap(input);
    final platform = _asString(
      _firstPresent(map, const ['platform', 'platformName', 'platform_name']),
      currentNativeCdmPlatformName(),
    ).toLowerCase();
    final backend = _asString(
      _firstPresent(map, const ['backend', 'adapterId', 'adapter_id', 'implementation']),
      'native',
    );
    final systems = <String, NativeCdmKeySystemCapability>{};
    final rawSystems = _firstPresent(
      map,
      const ['systems', 'drmSystems', 'drm_systems', 'keySystemsMap'],
    );
    if (rawSystems is Map) {
      rawSystems.forEach((k, v) {
        if (k == null) return;
        final keySystem = normalizeNativeCdmKeySystem(k.toString());
        if (keySystem.isEmpty) return;
        if (v is Map) {
          final m = _asStringMap(v);
          final sec = _asString(_firstPresent(m, const ['securityLevel', 'security_level']));
          systems[keySystem] = NativeCdmKeySystemCapability(
            keySystem: keySystem,
            available: _asBool(
              _firstPresent(m, const ['available', 'supported', 'platformCdm']),
              true,
            ),
            securityLevel: sec.isEmpty ? null : sec,
            notes: _asString(_firstPresent(m, const ['notes', 'note', 'reason'])),
          );
        } else if (v is bool) {
          systems[keySystem] =
              NativeCdmKeySystemCapability(keySystem: keySystem, available: v);
        } else if (v is String) {
          systems[keySystem] = NativeCdmKeySystemCapability(
            keySystem: keySystem,
            available: _asBool(v, true),
          );
        }
      });
    }
    final keySystems = <String>[];
    void addKeySystem(String raw) {
      final normalized = normalizeNativeCdmKeySystem(raw);
      if (normalized.isEmpty) return;
      if (!keySystems.contains(normalized)) keySystems.add(normalized);
    }

    for (final rawKeySystems in const <String>[
      'keySystems',
      'key_systems',
      'supportedKeySystems',
      'drmKeySystem',
      'drmKeySystems',
      'drm_key_system',
      'drm_key_systems',
      'supportedSystems',
    ].map((key) => map[key])) {
      for (final ks in _asStringList(rawKeySystems)) {
        addKeySystem(ks);
      }
    }
    for (final entry in systems.entries) {
      if (entry.value.available) addKeySystem(entry.key);
    }

    final rawAvailable = _firstPresent(map, const ['available', 'nativeAvailable']);
    final rawPlatformCdm = _firstPresent(
      map,
      const ['supportsPlatformCdm', 'platformCdm', 'platform_cdm', 'supports_platform_cdm'],
    );
    final available = rawAvailable != null
        ? _asBool(rawAvailable, false)
        : _asBool(rawPlatformCdm, false);
    var supportsPlatformCdm = rawPlatformCdm != null
        ? _asBool(rawPlatformCdm, available)
        : available;
    if (available && rawPlatformCdm == null) supportsPlatformCdm = true;

    final supportsExternalKeys = _asBool(
      _firstPresent(map, const ['supportsExternalKeys', 'supports_external_keys']),
      false,
    );
    final externalKeyFallback = _asBool(
      _firstPresent(map, const [
        'externalKeyFallback',
        'external_key_fallback',
        'ffmpegFallback',
        'ffmpeg_fallback',
      ]),
      false,
    );
    final ffmpegExternalKeys = _asBool(
      _firstPresent(map, const [
        'ffmpegExternalKeys',
        'ffmpeg_external_keys',
        'ffmpegAvailable',
        'ffmpeg_available',
      ]),
      supportsExternalKeys,
    );
    final gstreamerAvailable = _asBool(
      _firstPresent(map, const [
        'gstreamerAvailable',
        'gstreamer_available',
        'hasGStreamer',
      ]),
      false,
    );
    final platformDetected = _asBool(
      _firstPresent(map, const ['platformDetected', 'platform_detected', 'detected']),
      available ||
          supportsPlatformCdm ||
          keySystems.isNotEmpty ||
          supportsExternalKeys ||
          gstreamerAvailable,
    );
    final notes = _asString(_firstPresent(map, const ['notes', 'note']));
    final reason = _asString(_firstPresent(map, const ['reason', 'error']));
    final securityLevel = _asString(
      _firstPresent(map, const ['securityLevel', 'security_level']),
    );
    final runtimeVersion = _asString(
      _firstPresent(map, const ['runtimeVersion', 'runtime_version', 'version']),
    );
    return NativeCdmCapabilities(
      available: available,
      supportsPlatformCdm: supportsPlatformCdm,
      platformDetected: platformDetected,
      platform: platform,
      backend: backend,
      keySystems: List<String>.unmodifiable(keySystems),
      systems: Map<String, NativeCdmKeySystemCapability>.unmodifiable(systems),
      supportsExternalKeys: supportsExternalKeys,
      externalKeyFallback: externalKeyFallback,
      supportsEncryptedMse: _asBool(
        _firstPresent(map, const ['supportsEncryptedMse', 'supports_encrypted_mse']),
        available || supportsExternalKeys || ffmpegExternalKeys,
      ),
      gstreamerAvailable: gstreamerAvailable,
      ffmpegExternalKeys: ffmpegExternalKeys,
      securityLevel: securityLevel.isEmpty ? null : securityLevel,
      runtimeVersion: runtimeVersion.isEmpty ? null : runtimeVersion,
      notes: notes.isNotEmpty ? notes : reason,
      reason: reason.isEmpty ? null : reason,
      missingPlugin: missingPlugin,
      raw: Map<String, Object?>.unmodifiable(map),
    );
  }

  String? get primaryKeySystem => keySystems.isNotEmpty ? keySystems.first : null;

  bool supportsKeySystem(String keySystem) {
    final target = normalizeNativeCdmKeySystem(keySystem);
    if (target.isEmpty) return false;
    if (keySystems.contains(target)) return true;
    final cap = systems[target];
    if (cap != null) return cap.available;
    return false;
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'protocolVersion': kNativeCdmProtocolVersion,
        'available': available,
        'supportsPlatformCdm': supportsPlatformCdm,
        'platformDetected': platformDetected,
        'platform': platform,
        'backend': backend,
        'keySystems': keySystems,
        'systems': {
          for (final entry in systems.entries) entry.key: entry.value.toJson(),
        },
        'supportsExternalKeys': supportsExternalKeys,
        'externalKeyFallback': externalKeyFallback,
        'supportsEncryptedMse': supportsEncryptedMse,
        'gstreamerAvailable': gstreamerAvailable,
        'ffmpegExternalKeys': ffmpegExternalKeys,
        if (securityLevel != null) 'securityLevel': securityLevel,
        if (runtimeVersion != null) 'runtimeVersion': runtimeVersion,
        'notes': notes,
        if (reason != null) 'reason': reason,
        'missingPlugin': missingPlugin,
      };
}

/// Normalized native CDM session descriptor.
class NativeCdmSession {
  final String sessionId;
  final String keySystem;
  final String sessionType;
  final String state;
  final String mime;
  final String? securityLevel;
  final Map<String, Object?> raw;

  const NativeCdmSession({
    required this.sessionId,
    required this.keySystem,
    this.sessionType = 'temporary',
    this.state = 'created',
    this.mime = '',
    this.securityLevel,
    this.raw = const <String, Object?>{},
  });

  factory NativeCdmSession.fromResponse(
    dynamic response, {
    required String keySystem,
    String sessionType = 'temporary',
    String mime = '',
    String? requestedSessionId,
  }) {
    if (response is String) {
      final id = response.trim();
      if (id.isEmpty) {
        throw const NativeCdmException(
          operation: 'createSession',
          code: 'INVALID_RESPONSE',
          message: 'Native CDM returned an empty session id',
        );
      }
      return NativeCdmSession(
        sessionId: id,
        keySystem: normalizeNativeCdmKeySystem(keySystem),
        sessionType: sessionType,
        mime: mime,
      );
    }
    if (response is Map) {
      final map = _asStringMap(response);
      final unavailable = map['available'] == false;
      if (unavailable || map['error'] != null) {
        throw NativeCdmException(
          operation: 'createSession',
          code: _asString(map['code'], 'UNAVAILABLE'),
          message: _asString(
            _firstPresent(map, const ['message', 'reason', 'error', 'notes']),
            'Native CDM session creation failed',
          ),
          details: map,
        );
      }
      final id = _asString(_firstPresent(map, const [
        'sessionId',
        'session_id',
        'id',
      ]), requestedSessionId ?? '');
      if (id.isEmpty) {
        throw const NativeCdmException(
          operation: 'createSession',
          code: 'INVALID_RESPONSE',
          message: 'Native CDM session response is missing sessionId',
        );
      }
      return NativeCdmSession(
        sessionId: id,
        keySystem: normalizeNativeCdmKeySystem(
          _asString(map['keySystem'] ?? map['key_system'], keySystem),
        ),
        sessionType: _asString(
          _firstPresent(map, const ['sessionType', 'session_type']),
          sessionType,
        ),
        state: _asString(map['state'], 'created'),
        mime: _asString(map['mime'], mime),
        securityLevel: _asString(
          _firstPresent(map, const ['securityLevel', 'security_level']),
        ).takeIfNotEmpty,
        raw: Map<String, Object?>.unmodifiable(map),
      );
    }
    throw const NativeCdmException(
      operation: 'createSession',
      code: 'INVALID_RESPONSE',
      message: 'Native CDM session response is not a map or session id string',
    );
  }
}

extension on String {
  String? get takeIfNotEmpty => isEmpty ? null : this;
}

/// Native key/license request returned by `generateRequest`.
class NativeCdmKeyRequest {
  final String sessionId;
  final String requestHex;
  final Uint8List requestBytes;
  final String requestType;
  final String defaultUrl;
  final Map<String, Object?> raw;

  const NativeCdmKeyRequest({
    required this.sessionId,
    required this.requestHex,
    required this.requestBytes,
    this.requestType = '',
    this.defaultUrl = '',
    this.raw = const <String, Object?>{},
  });

  bool get isEmpty => requestBytes.isEmpty;

  factory NativeCdmKeyRequest.fromResponse(
    dynamic response, {
    required String requestedSessionId,
  }) {
    if (response is Map) {
      final map = _asStringMap(response);
      if (map['error'] != null || map['available'] == false) {
        throw NativeCdmException(
          operation: 'generateRequest',
          code: _asString(map['code'], 'UNAVAILABLE'),
          message: _asString(
            _firstPresent(map, const ['message', 'reason', 'error', 'notes']),
            'Native CDM generateRequest failed',
          ),
          details: map,
        );
      }
      final bytes = _decodeBytesFromAliases(map, const [
        'requestBytes',
        'request_bytes',
        'request',
        'messageBytes',
        'message_bytes',
        'message',
        'data',
        'requestHex',
        'request_hex',
        'messageHex',
        'message_hex',
        'dataHex',
        'data_hex',
        'licenseRequestHex',
      ]);
      final hex = bytes.isEmpty
          ? nativeCdmNormalizeHex(_firstPresent(map, const [
              'requestHex',
              'request_hex',
              'messageHex',
              'message_hex',
              'dataHex',
              'data_hex',
              'licenseRequestHex',
            ]))
          : nativeCdmBytesToHex(bytes);
      return NativeCdmKeyRequest(
        sessionId: _asString(
          _firstPresent(map, const ['sessionId', 'session_id', 'id']),
          requestedSessionId,
        ),
        requestHex: hex,
        requestBytes: bytes,
        requestType: _asString(
          _firstPresent(map, const ['requestType', 'request_type', 'structure', 'keyRequestType']),
          '',
        ),
        defaultUrl: _asString(
          _firstPresent(map, const ['defaultUrl', 'default_url', 'url']),
          '',
        ),
        raw: Map<String, Object?>.unmodifiable(map),
      );
    }
    if (response is String || response is Uint8List || response is List<int>) {
      final bytes = nativeCdmDecodeBytes(response);
      return NativeCdmKeyRequest(
        sessionId: requestedSessionId,
        requestHex: nativeCdmBytesToHex(bytes),
        requestBytes: bytes,
      );
    }
    if (response == null) {
      return NativeCdmKeyRequest(
        sessionId: requestedSessionId,
        requestHex: '',
        requestBytes: Uint8List(0),
      );
    }
    throw const NativeCdmException(
      operation: 'generateRequest',
      code: 'INVALID_RESPONSE',
      message: 'Native CDM generateRequest response has unsupported type',
    );
  }
}

Uint8List _decodeBytesFromAliases(Map<String, dynamic> map, List<String> keys) {
  for (final key in keys) {
    if (!map.containsKey(key) || map[key] == null) continue;
    final value = map[key];
    if (value is String) {
      final s = value.trim();
      if (s.isEmpty) continue;
      final decoded = nativeCdmDecodeBytes(s);
      if (decoded.isNotEmpty) return decoded;
      continue;
    }
    final decoded = nativeCdmDecodeBytes(value);
    if (decoded.isNotEmpty) return decoded;
  }
  return Uint8List(0);
}

Map<String, String> _normalizeKeyStatusMap(dynamic raw) {
  final out = <String, String>{};
  if (raw is Map) {
    raw.forEach((k, v) {
      if (k == null) return;
      final key = k.toString().trim();
      if (key.isEmpty) return;
      out[key] = _normalizeCdmKeyStatus(v);
    });
  }
  return out;
}

String _normalizeCdmKeyStatus(dynamic value) {
  final raw = value?.toString().trim() ?? '';
  if (raw.isEmpty) return 'unknown';
  final lower = raw.toLowerCase();
  switch (lower) {
    case '0':
    case 'usable':
    case 'status_usable':
      return 'usable';
    case '1':
    case 'expired':
    case 'status_expired':
      return 'expired';
    case '2':
    case 'output-not-allowed':
    case 'output_not_allowed':
    case 'status_output_not_allowed':
      return 'output-not-allowed';
    case '3':
    case 'pending':
    case 'status_pending':
    case 'status_status_pending':
      return 'status-pending';
    case '4':
    case 'internal-error':
    case 'internal_error':
    case 'status_internal_error':
      return 'internal-error';
    case 'released':
    case 'status_released':
      return 'released';
    case 'output-downscaled':
    case 'output_downscaled':
      return 'output-downscaled';
    case 'output-restricted':
    case 'output_restricted':
      return 'output-restricted';
    default:
      return lower;
  }
}

String normalizeNativeCdmKeyStatus(dynamic value) =>
    _normalizeCdmKeyStatus(value);

List<Map<String, Object?>> _normalizeKeyEntries(
  dynamic rawKeys,
  Map<String, String> statuses,
) {
  final entries = <Map<String, Object?>>[];
  final seen = <String>{};
  void addEntry(String keyId, String status) {
    final kid = _normalizeKeyId(keyId);
    if (kid.isEmpty) return;
    statuses[kid] = status;
    if (seen.add(kid)) {
      entries.add(<String, Object?>{'keyIdHex': kid, 'status': status});
    }
  }

  if (rawKeys is List) {
    for (final item in rawKeys) {
      if (item is Map) {
        final m = _asStringMap(item);
        final kid = _asString(_firstPresent(m, const [
          'keyIdHex',
          'key_id_hex',
          'keyId',
          'key_id',
          'kid',
          'id',
          'keyIdBytes',
        ]));
        final status = _normalizeCdmKeyStatus(
          _firstPresent(m, const ['status', 'keyStatus', 'key_status']),
        );
        final normalizedKid = _normalizeKeyId(kid);
        if (normalizedKid.isNotEmpty) {
          statuses[normalizedKid] = status;
          if (seen.add(normalizedKid)) {
            entries.add(<String, Object?>{
              'keyIdHex': normalizedKid,
              'status': status,
            });
          }
        }
      }
    }
  }
  for (final entry in Map<String, String>.from(statuses).entries) {
    addEntry(entry.key, entry.value);
  }
  return entries;
}

String _normalizeKeyId(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return '';
  final hex = nativeCdmNormalizeHex(value);
  if (hex.isEmpty) return value;
  return hex;
}

/// Result of `updateLicense` / `provideKeyResponse`.
class NativeCdmLicenseResult {
  final String sessionId;
  final bool ok;
  final String? keySetIdHex;
  final Map<String, String> keyStatuses;
  final List<Map<String, Object?>> keys;
  final String state;
  final Map<String, Object?> raw;

  const NativeCdmLicenseResult({
    required this.sessionId,
    required this.ok,
    this.keySetIdHex,
    this.keyStatuses = const <String, String>{},
    this.keys = const <Map<String, Object?>>[],
    this.state = 'license-acquired',
    this.raw = const <String, Object?>{},
  });

  factory NativeCdmLicenseResult.fromResponse(
    dynamic response, {
    required String requestedSessionId,
  }) {
    if (response is Map) {
      final map = _asStringMap(response);
      if (map['error'] != null || map['ok'] == false || map['available'] == false) {
        throw NativeCdmException(
          operation: 'updateLicense',
          code: _asString(map['code'], 'LICENSE_REJECTED'),
          message: _asString(
            _firstPresent(map, const ['message', 'reason', 'error', 'notes']),
            'Native CDM rejected license response',
          ),
          details: map,
        );
      }
      final statuses = _normalizeKeyStatusMap(_firstPresent(map, const [
        'keyStatuses',
        'key_statuses',
        'statuses',
        'keyStatusMap',
        'key_status_map',
        'statusMap',
      ]));
      final entries = _normalizeKeyEntries(
        _firstPresent(map, const ['keys', 'keyStatusList', 'key_statuses_list']),
        statuses,
      );
      final keySetId = nativeCdmNormalizeHex(_firstPresent(map, const [
        'keySetIdHex',
        'key_set_id_hex',
        'keySetId',
        'key_set_id',
      ]));
      return NativeCdmLicenseResult(
        sessionId: _asString(
          _firstPresent(map, const ['sessionId', 'session_id', 'id']),
          requestedSessionId,
        ),
        ok: _asBool(_firstPresent(map, const ['ok', 'success']), true),
        keySetIdHex: keySetId.isEmpty ? null : keySetId,
        keyStatuses: Map<String, String>.unmodifiable(statuses),
        keys: List<Map<String, Object?>>.unmodifiable(entries),
        state: _asString(map['state'], 'license-acquired'),
        raw: Map<String, Object?>.unmodifiable(map),
      );
    }
    if (response == null || response == true) {
      return NativeCdmLicenseResult(
        sessionId: requestedSessionId,
        ok: true,
      );
    }
    if (response is String) {
      final hex = nativeCdmNormalizeHex(response);
      return NativeCdmLicenseResult(
        sessionId: requestedSessionId,
        ok: true,
        keySetIdHex: hex.isEmpty ? null : hex,
      );
    }
    throw const NativeCdmException(
      operation: 'updateLicense',
      code: 'INVALID_RESPONSE',
      message: 'Native CDM updateLicense response has unsupported type',
    );
  }
}

/// Key status snapshot returned by `getKeyStatus` or `updateLicense`.
class NativeCdmKeyStatus {
  final String sessionId;
  final Map<String, String> statuses;
  final List<Map<String, Object?>> keys;
  final String state;
  final Map<String, Object?> raw;

  const NativeCdmKeyStatus({
    required this.sessionId,
    this.statuses = const <String, String>{},
    this.keys = const <Map<String, Object?>>[],
    this.state = '',
    this.raw = const <String, Object?>{},
  });

  bool get hasUsableKey =>
      statuses.values.any((s) => s.trim().toLowerCase() == 'usable');

  String? get overallStatus {
    if (statuses.isEmpty) return null;
    for (final preferred in const [
      'output-not-allowed',
      'internal-error',
      'expired',
      'status-pending',
      'output-restricted',
      'released',
      'usable',
    ]) {
      if (statuses.values.contains(preferred)) return preferred;
    }
    return statuses.values.first;
  }

  factory NativeCdmKeyStatus.fromResponse(
    dynamic response, {
    required String requestedSessionId,
  }) {
    if (response is Map) {
      final map = _asStringMap(response);
      if (map['error'] != null || map['available'] == false) {
        throw NativeCdmException(
          operation: 'getKeyStatus',
          code: _asString(map['code'], 'KEY_STATUS_FAILED'),
          message: _asString(
            _firstPresent(map, const ['message', 'reason', 'error', 'notes']),
            'Native CDM key status query failed',
          ),
          details: map,
        );
      }
      final statuses = _normalizeKeyStatusMap(_firstPresent(map, const [
        'keyStatuses',
        'key_statuses',
        'statuses',
        'keyStatusMap',
        'key_status_map',
        'statusMap',
      ]));
      final entries = _normalizeKeyEntries(
        _firstPresent(map, const ['keys', 'keyStatusList']),
        statuses,
      );
      return NativeCdmKeyStatus(
        sessionId: _asString(
          _firstPresent(map, const ['sessionId', 'session_id', 'id']),
          requestedSessionId,
        ),
        statuses: Map<String, String>.unmodifiable(statuses),
        keys: List<Map<String, Object?>>.unmodifiable(entries),
        state: _asString(map['state']),
        raw: Map<String, Object?>.unmodifiable(map),
      );
    }
    if (response is String) {
      final normalized = _normalizeCdmKeyStatus(response);
      return NativeCdmKeyStatus(
        sessionId: requestedSessionId,
        statuses: <String, String>{'': normalized},
      );
    }
    if (response == null) {
      return NativeCdmKeyStatus(sessionId: requestedSessionId);
    }
    throw const NativeCdmException(
      operation: 'getKeyStatus',
      code: 'INVALID_RESPONSE',
      message: 'Native CDM getKeyStatus response has unsupported type',
    );
  }
}

/// Native -> Dart `cdmEvents` notification.
class NativeCdmEvent {
  final String type;
  final String sessionId;
  final String keyIdHex;
  final String status;
  final String message;
  final String code;
  final String? requestHex;
  final Map<String, Object?> raw;

  const NativeCdmEvent({
    required this.type,
    this.sessionId = '',
    this.keyIdHex = '',
    this.status = '',
    this.message = '',
    this.code = '',
    this.requestHex,
    this.raw = const <String, Object?>{},
  });

  factory NativeCdmEvent.fromMap(Map<dynamic, dynamic> input) {
    var map = _asStringMap(input);
    final nested = map['event'];
    if (nested is Map) {
      map = <String, dynamic>{..._asStringMap(nested), ...map}..remove('event');
    }
    var type = _asString(
      _firstPresent(map, const ['type', 'eventType', 'event_type', 'kind']),
      'event',
    );
    final lower = type.toLowerCase();
    if (lower == 'keystatus' ||
        lower == 'key-status' ||
        lower == 'key_status' ||
        lower == 'keystorechange' ||
        lower == 'key-store-change') {
      type = 'keyStatus';
    } else if (lower == 'sessioncreated' || lower == 'session-created') {
      type = 'sessionCreated';
    } else if (lower == 'sessionclosed' ||
        lower == 'session-closed' ||
        lower == 'session_closed') {
      type = 'sessionClosed';
    } else if (lower == 'keymessage' ||
        lower == 'key-message' ||
        lower == 'licenserequest' ||
        lower == 'license-request' ||
        lower == 'license_request' ||
        lower == 'message') {
      type = 'keyMessage';
    } else if (lower == 'licenserenewal' ||
        lower == 'license-renewal' ||
        lower == 'license_renewal' ||
        lower == 'renewal') {
      type = 'licenseRenewal';
    } else if (lower == 'sessionerror' || lower == 'cdmerror') {
      type = 'error';
    }
    final requestRaw = _firstPresent(map, const [
      'requestHex',
      'request_hex',
      'messageHex',
      'message_hex',
      'dataHex',
      'data_hex',
    ]);
    return NativeCdmEvent(
      type: type,
      sessionId: _asString(_firstPresent(map, const ['sessionId', 'session_id'])),
      keyIdHex: _normalizeKeyId(_asString(_firstPresent(map, const [
        'keyIdHex',
        'key_id_hex',
        'keyId',
        'key_id',
        'kid',
      ]))),
      status: _asString(_firstPresent(map, const ['status', 'keyStatus', 'key_status'])),
      message: _asString(_firstPresent(map, const ['message', 'reason', 'error'])),
      code: _asString(map['code']),
      requestHex: requestRaw == null ? null : nativeCdmNormalizeHex(requestRaw),
      raw: Map<String, Object?>.unmodifiable(map),
    );
  }
}

class NativeCdmException implements Exception {
  final String operation;
  final String code;
  final String message;
  final Object? details;
  final bool missingPlugin;
  final bool fallbackAvailable;

  const NativeCdmException({
    required this.operation,
    required this.code,
    required this.message,
    this.details,
    this.missingPlugin = false,
    this.fallbackAvailable = false,
  });

  @override
  String toString() =>
      'NativeCdmException($operation [$code]): $message'
      '${details == null ? '' : ' details=$details'}';
}

/// Safe Dart wrapper around the `rust_browser/cdm` MethodChannel.
class NativeCdmChannel {
  NativeCdmChannel({
    MethodChannel? channel,
    bool listenEvents = true,
  })  : _channel = channel ?? const MethodChannel(kNativeCdmChannelName),
        _listenEvents = listenEvents {
    if (_listenEvents) {
      _channel.setMethodCallHandler(_handleNativeCall);
    }
  }

  final MethodChannel _channel;
  final bool _listenEvents;
  final StreamController<NativeCdmEvent> _events =
      StreamController<NativeCdmEvent>.broadcast();
  bool _disposed = false;

  Stream<NativeCdmEvent> get events => _events.stream;

  bool get isDisposed => _disposed;

  Future<void> _handleNativeCall(MethodCall call) async {
    if (_disposed) return;
    if (call.method != 'cdmEvents' && call.method != 'cdmEvent') return;
    final args = call.arguments;
    if (args is! Map) return;
    try {
      final event = NativeCdmEvent.fromMap(args);
      if (!_events.isClosed) _events.add(event);
    } catch (_) {
      // Ignore malformed native events; the next explicit query returns the
      // authoritative session/key state.
    }
  }

  Map<String, Object?> _baseArgs([Map<String, Object?>? extra]) {
    return <String, Object?>{
      'protocolVersion': kNativeCdmProtocolVersion,
      if (extra != null) ...extra,
    };
  }

  Future<Object?> _invoke(
    String operation,
    Map<String, Object?> args,
  ) async {
    if (_disposed) {
      throw NativeCdmException(
        operation: operation,
        code: 'DISPOSED',
        message: 'NativeCdmChannel is disposed',
      );
    }
    try {
      return await _channel.invokeMethod<Object?>(
        operation,
        _baseArgs(args),
      );
    } on MissingPluginException catch (e) {
      throw NativeCdmException(
        operation: operation,
        code: 'MISSING_PLUGIN',
        message: 'Native CDM plugin ($kNativeCdmChannelName) is not registered: '
            '${e.message ?? 'MissingPluginException'}',
        missingPlugin: true,
        fallbackAvailable: true,
      );
    } on PlatformException catch (e) {
      throw NativeCdmException(
        operation: operation,
        code: e.code,
        message: e.message ?? e.code,
        details: e.details,
        missingPlugin: e.code == 'MISSING_PLUGIN' || e.code == 'NOT_IMPLEMENTED',
        fallbackAvailable: _fallbackSignal(e.details),
      );
    } on NativeCdmException {
      rethrow;
    } catch (e) {
      throw NativeCdmException(
        operation: operation,
        code: 'CHANNEL_ERROR',
        message: '$e',
      );
    }
  }

  bool _fallbackSignal(Object? details) {
    if (details is Map) {
      final fallback = details['fallback'] ?? details['externalKeyFallback'];
      if (fallback == true) return true;
      if (fallback is String && fallback.toLowerCase().contains('external')) {
        return true;
      }
      final ffmpeg = details['ffmpegExternalKeys'] ?? details['ffmpeg'];
      if (ffmpeg == true) return true;
    }
    return false;
  }

  /// Probes native platform CDM capabilities. Never throws: missing plugins,
  /// platform exceptions and malformed responses normalize to an honest
  /// unavailable [NativeCdmCapabilities].
  Future<NativeCdmCapabilities> probeCapabilities({bool refresh = false}) async {
    try {
      final response = await _channel.invokeMethod<Object?>(
        'probeCapabilities',
        _baseArgs(<String, Object?>{
          if (refresh) 'forceRefresh': true,
        }),
      );
      if (response == null) {
        return NativeCdmCapabilities.unavailable(
          notes: 'Native CDM probe returned no capabilities',
          reason: 'empty probe response',
        );
      }
      if (response is bool) {
        final platform = currentNativeCdmPlatformName();
        return NativeCdmCapabilities(
          available: response,
          supportsPlatformCdm: response,
          platformDetected: response,
          platform: platform,
          backend: platform == 'android'
              ? 'android_mediadrm'
              : platform == 'windows'
                  ? 'windows_media_foundation'
                  : platform == 'linux'
                      ? 'linux_gstreamer'
                      : 'native',
          keySystems: response
              ? const <String>[kCdmKeySystemWidevine]
              : const <String>[],
          notes: response
              ? 'Native CDM probe reported availability'
              : 'Native CDM probe reported unavailable',
        );
      }
      if (response is Map) {
        return NativeCdmCapabilities.fromMap(response);
      }
      return NativeCdmCapabilities.unavailable(
        notes: 'Native CDM probe returned an unsupported response type '
            '(${response.runtimeType})',
      );
    } on MissingPluginException catch (e) {
      return NativeCdmCapabilities.unavailable(
        notes: 'Native CDM plugin ($kNativeCdmChannelName) is not registered; '
            'FFmpeg external-key fallback applies',
        reason: 'MissingPluginException: ${e.message ?? ''}'.trim(),
        missingPlugin: true,
      );
    } on PlatformException catch (e) {
      return NativeCdmCapabilities.unavailable(
        backend: 'error',
        notes: 'Native CDM probe failed (${e.code}): ${e.message ?? ''}',
        reason: e.message ?? e.code,
        missingPlugin: e.code == 'MISSING_PLUGIN' || e.code == 'NOT_IMPLEMENTED',
      );
    } catch (e) {
      return NativeCdmCapabilities.unavailable(
        backend: 'error',
        notes: 'Native CDM probe failed: $e',
        reason: '$e',
      );
    }
  }

  /// Alias for [probeCapabilities].
  Future<NativeCdmCapabilities> probe({bool refresh = false}) =>
      probeCapabilities(refresh: refresh);

  void _addByteArgs(
    Map<String, Object?> args,
    Object? bytes,
    String? hex,
    String hexKey,
    String bytesKey,
  ) {
    String normalizedHex = '';
    Uint8List decoded = Uint8List(0);
    if (hex != null && hex.trim().isNotEmpty) {
      normalizedHex = nativeCdmNormalizeHex(hex);
      if (normalizedHex.isEmpty) {
        throw NativeCdmException(
          operation: 'encode',
          code: 'INVALID_ARGS',
          message: 'Invalid hex payload for $hexKey',
        );
      }
      decoded = nativeCdmDecodeBytes(normalizedHex);
    } else if (bytes != null) {
      decoded = nativeCdmDecodeBytes(bytes);
      normalizedHex = nativeCdmBytesToHex(decoded);
    }
    if (normalizedHex.isNotEmpty) {
      args[hexKey] = normalizedHex;
      args[bytesKey] = decoded;
    }
  }

  Future<NativeCdmSession> createSession({
    required String keySystem,
    Object? initData,
    String? initDataHex,
    String initDataType = '',
    String mime = '',
    String sessionType = 'temporary',
    String? sessionId,
  }) async {
    final args = <String, Object?>{
      'keySystem': keySystem,
      'initDataType': initDataType,
      'mime': mime,
      'sessionType': sessionType,
      if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
    };
    _addByteArgs(args, initData, initDataHex, 'initDataHex', 'initData');
    final response = await _invoke('createSession', args);
    return NativeCdmSession.fromResponse(
      response,
      keySystem: keySystem,
      sessionType: sessionType,
      mime: mime,
      requestedSessionId: sessionId,
    );
  }

  Future<NativeCdmSession> openSession({
    required String keySystem,
    Object? initData,
    String? initDataHex,
    String initDataType = '',
    String mime = '',
    String sessionType = 'temporary',
    String? sessionId,
  }) async {
    final args = <String, Object?>{
      'keySystem': keySystem,
      'initDataType': initDataType,
      'mime': mime,
      'sessionType': sessionType,
      if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
    };
    _addByteArgs(args, initData, initDataHex, 'initDataHex', 'initData');
    Object? response;
    try {
      response = await _invoke('openSession', args);
    } on NativeCdmException catch (e) {
      if (e.code != 'NOT_IMPLEMENTED') rethrow;
      response = await _invoke('createSession', args);
    }
    return NativeCdmSession.fromResponse(
      response,
      keySystem: keySystem,
      sessionType: sessionType,
      mime: mime,
      requestedSessionId: sessionId,
    );
  }

  Future<NativeCdmKeyRequest> generateRequest({
    required String sessionId,
    Object? initData,
    String? initDataHex,
    String initDataType = '',
    String mime = '',
    String keyType = '',
    Object? scope,
    String? scopeHex,
  }) async {
    final args = <String, Object?>{
      'sessionId': sessionId,
      'initDataType': initDataType,
      'mime': mime,
      if (keyType.isNotEmpty) 'keyType': keyType,
    };
    _addByteArgs(args, initData, initDataHex, 'initDataHex', 'initData');
    if (scope != null || (scopeHex != null && scopeHex.trim().isNotEmpty)) {
      _addByteArgs(args, scope, scopeHex, 'scopeHex', 'scope');
    }
    final response = await _invoke('generateRequest', args);
    return NativeCdmKeyRequest.fromResponse(
      response,
      requestedSessionId: sessionId,
    );
  }

  Future<NativeCdmLicenseResult> updateLicense({
    required String sessionId,
    Object? response,
    String? responseHex,
    String? operationName,
  }) async {
    final args = <String, Object?>{'sessionId': sessionId};
    _addByteArgs(args, response, responseHex, 'responseHex', 'responseBytes');
    // Also provide short aliases accepted by some native handlers/tests.
    if (args['responseHex'] != null) {
      args['licenseHex'] = args['responseHex'];
    }
    final raw = await _invoke(operationName ?? 'updateLicense', args);
    return NativeCdmLicenseResult.fromResponse(
      raw,
      requestedSessionId: sessionId,
    );
  }

  Future<NativeCdmKeyStatus> getKeyStatus(String sessionId) async {
    final raw = await _invoke('getKeyStatus', <String, Object?>{
      'sessionId': sessionId,
    });
    return NativeCdmKeyStatus.fromResponse(
      raw,
      requestedSessionId: sessionId,
    );
  }

  Future<void> closeSession(String sessionId) async {
    await _invoke('closeSession', <String, Object?>{'sessionId': sessionId});
  }

  Future<void> release() async {
    await _invoke('release', const <String, Object?>{});
  }

  /// Exposes the raw channel for registry/tests that need direct invocation.
  MethodChannel get methodChannel => _channel;

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    if (_listenEvents) {
      try {
        _channel.setMethodCallHandler(null);
      } catch (_) {}
    }
    if (!_events.isClosed) await _events.close();
  }
}
