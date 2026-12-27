// EME / CDM models, PSSH helpers, and platform CDM adapter selection.
//
// Honest status: the bundled CDM path is FFmpeg external-key CENC decryption
// (`MseSession::add_key`). Native platform CDMs (Android MediaDrm/Media3,
// Windows Media Foundation/PlayReady, Apple FairPlay) are probed and described
// but not bundled; license acquisition requires an external key map or a host
// supplied `onLicenseRequest` responder.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../drm/persistent_license_store.dart';
import 'media_capabilities.dart';
import 'mse_player.dart';
import 'native_cdm_channel.dart';

// ---------------------------------------------------------------------------
// Hex helpers
// ---------------------------------------------------------------------------

const String _hexDigits = '0123456789abcdef';

String emeBytesToHex(List<int> bytes) {
  final out = StringBuffer();
  for (final b in bytes) {
    final v = b & 0xff;
    out.write(_hexDigits[v >> 4]);
    out.write(_hexDigits[v & 0x0f]);
  }
  return out.toString();
}

String emeNormalizeHex(Object? value) {
  if (value == null) return '';
  if (value is String) {
    var s = value.trim();
    if (s.startsWith('0x') || s.startsWith('0X')) s = s.substring(2);
    s = s.replaceAll(RegExp(r'\s+'), '');
    if (s.length.isOdd && RegExp(r'^[0-9a-fA-F]+$').hasMatch(s)) {
      s = '0$s';
    }
    return s.toLowerCase();
  }
  if (value is Uint8List) return emeBytesToHex(value);
  if (value is List<int>) return emeBytesToHex(value);
  if (value is List) {
    return emeBytesToHex(
      value.map((e) => e is num ? e.toInt() : int.tryParse('$e') ?? 0).toList(),
    );
  }
  return value.toString();
}

Uint8List emeHexToBytes(String? hex) {
  var clean = (hex ?? '').trim();
  if (clean.startsWith('0x') || clean.startsWith('0X')) {
    clean = clean.substring(2);
  }
  clean = clean.replaceAll(RegExp(r'\s+'), '');
  if (clean.isEmpty) return Uint8List(0);
  if (clean.length.isOdd) clean = '0$clean';
  if (!RegExp(r'^[0-9a-fA-F]+$').hasMatch(clean)) {
    throw FormatException('invalid hex payload', hex);
  }
  final out = Uint8List(clean.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

// ---------------------------------------------------------------------------
// EME request / response models
// ---------------------------------------------------------------------------

/// One EME control operation queued by page script
/// (`engine_js_drain_eme_requests`).
class EmeHostRequest {
  final int id;
  final String type;
  final String keySystem;
  final String sessionId;
  final String initDataType;
  final String initDataHex;
  final String sessionType;
  final String dataHex;

  const EmeHostRequest({
    required this.id,
    required this.type,
    this.keySystem = '',
    this.sessionId = '',
    this.initDataType = '',
    this.initDataHex = '',
    this.sessionType = '',
    this.dataHex = '',
  });

  factory EmeHostRequest.fromJson(Map<String, dynamic> j) {
    int asInt(dynamic v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;
    String asStr(dynamic v) => v == null ? '' : '$v';
    return EmeHostRequest(
      id: asInt(j['id']),
      type: asStr(j['type']),
      keySystem: asStr(j['keySystem'] ?? j['key_system']),
      sessionId: asStr(j['sessionId'] ?? j['session_id']),
      initDataType: asStr(j['initDataType'] ?? j['init_data_type']),
      initDataHex: asStr(j['initDataHex'] ?? j['init_data_hex']),
      sessionType: asStr(j['sessionType'] ?? j['session_type']),
      dataHex: asStr(j['dataHex'] ?? j['data_hex']),
    );
  }

  String get normalizedType => type.trim().toLowerCase();
  Uint8List get initDataBytes => emeSafeHex(initDataHex);
  Uint8List get dataBytes => emeSafeHex(dataHex);

  /// Key ids parsed from init data (PSSH v1 / WidevineCencHeader / PlayReady /
  /// `keyids` 16-byte chunks).
  List<String> get keyIds =>
      parseEmeInitData(initDataType, initDataBytes).keyIds;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'type': type,
        'keySystem': keySystem,
        'sessionId': sessionId,
        'initDataType': initDataType,
        'initDataHex': initDataHex,
        'sessionType': sessionType,
        'dataHex': dataHex,
      };

  @override
  String toString() => 'EmeHostRequest($type #$id $keySystem $sessionId)';
}

Uint8List emeSafeHex(String? hex) {
  try {
    return emeHexToBytes(hex);
  } catch (_) {
    return Uint8List(0);
  }
}

/// An EME host message (`license-request`, `license-renewal`,
/// `license-release`) pushed back to JS via `jsEmeMessage`.
class EmeHostMessage {
  final String type;
  final Uint8List bytes;

  EmeHostMessage({required this.type, required Uint8List bytes})
      : bytes = Uint8List.fromList(bytes);

  factory EmeHostMessage.fromJson(Map<String, dynamic> j) {
    final type = (j['type'] ??
            j['messageType'] ??
            j['message_type'] ??
            'license-renewal')
        .toString();
    Uint8List bytes = Uint8List(0);
    if (j['bytes'] is List<int>) {
      bytes = Uint8List.fromList(j['bytes'] as List<int>);
    } else if (j['bytes'] is Uint8List) {
      bytes = Uint8List.fromList(j['bytes'] as Uint8List);
    } else if (j['dataHex'] != null || j['data_hex'] != null) {
      bytes = emeSafeHex((j['dataHex'] ?? j['data_hex']).toString());
    } else if (j['hex'] != null) {
      bytes = emeSafeHex(j['hex'].toString());
    } else if (j['data'] != null) {
      final data = j['data'];
      if (data is List<int>) {
        bytes = Uint8List.fromList(data);
      } else if (data is String) {
        final s = data.trim();
        if (RegExp(r'^[0-9a-fA-F]+$').hasMatch(s) && s.length.isEven) {
          bytes = emeSafeHex(s);
        } else {
          bytes = Uint8List.fromList(utf8.encode(data));
        }
      }
    }
    return EmeHostMessage(type: type, bytes: bytes);
  }

  String get hex => emeBytesToHex(bytes);

  @override
  String toString() => 'EmeHostMessage($type, ${bytes.length} bytes)';
}

/// Result returned by a license responder / external key provider.
class EmeLicenseResponse {
  /// Raw license/response bytes as lowercase hex (passed to `jsEmeLicense`).
  final String? licenseHex;

  /// Raw license/response bytes (alternative to [licenseHex]).
  final Uint8List? licenseBytes;

  /// External content keys (KID + key) to install into MSE sessions.
  final List<MediaDrmKey> keys;

  /// Optional EME host messages to dispatch via `jsEmeMessage`.
  final List<EmeHostMessage> messages;

  /// Key status for installed keys (`usable` by default).
  final String status;

  /// When set, the bridge rejects the pending EME request via `jsEmeError`.
  final String? error;

  /// Optional single host message convenience (`license-renewal`, etc.).
  final String? messageType;
  final Uint8List? messageBytes;

  /// Key statuses reported by a native platform CDM session (key id hex →
  /// normalized EME status, e.g. `usable`, `expired`, `output-restricted`).
  /// Unlike [keys] these may not include raw content keys; they still map to
  /// `jsEmeKeyStatus` updates.
  final Map<String, String> keyStatuses;

  /// Native CDM session id when a native session handled this license.
  final String? nativeSessionId;

  /// True when the response was produced through a native CDM session.
  final bool nativeSessionUsed;

  /// Set when a native session failed/was unavailable and the external-key
  /// FFmpeg path was used instead. Callers should expose this in status.
  final String? fallbackReason;

  /// Machine-readable native error code (for example `UNSUPPORTED`,
  /// `UNAVAILABLE`, `LICENSE_REJECTED`) when [error] came from a native
  /// operation.
  final String? errorCode;

  /// License server URL when known (persisted with persistent licenses).
  final String? serverUrl;

  /// Parsed license policy/expiration metadata when supplied by a responder.
  final StoredLicensePolicy? licensePolicy;

  /// Native key-set id returned by an offline/persistent license update.
  final String? keySetId;

  /// Stable persistent session id for a stored offline license.
  final String? persistentSessionId;

  const EmeLicenseResponse({
    this.licenseHex,
    this.licenseBytes,
    this.keys = const [],
    this.messages = const [],
    this.status = 'usable',
    this.error,
    this.messageType,
    this.messageBytes,
    this.keyStatuses = const <String, String>{},
    this.nativeSessionId,
    this.nativeSessionUsed = false,
    this.fallbackReason,
    this.errorCode,
    this.serverUrl,
    this.licensePolicy,
    this.keySetId,
    this.persistentSessionId,
  });

  factory EmeLicenseResponse.keys(Iterable<MediaDrmKey> keys,
      {String? licenseHex, Uint8List? licenseBytes, String status = 'usable'}) {
    return EmeLicenseResponse(
      keys: List<MediaDrmKey>.unmodifiable(keys),
      licenseHex: licenseHex,
      licenseBytes: licenseBytes,
      status: status,
    );
  }

  factory EmeLicenseResponse.error(String message, {String? code}) =>
      EmeLicenseResponse(error: message, errorCode: code);

  String? get resolvedLicenseHex {
    if (licenseHex != null) return emeNormalizeHex(licenseHex);
    if (licenseBytes != null) return emeBytesToHex(licenseBytes!);
    return null;
  }

  bool get hasKeys => keys.isNotEmpty;
}

/// Minimal structural interface implemented by `DrmLicenseService`
/// (`drm/license_service.dart`). Keeping it here avoids a media -> drm service
/// import cycle while letting every [PlatformCdmAdapter] accept a license
/// service as an alternative transport/responder.
abstract class EmeLicenseServiceLike {
  Future<EmeLicenseResponse> requestEmeLicense(
    EmeHostRequest request, {
    String? url,
    Map<String, String>? headers,
    Object? body,
  });

  Future<void> close();
}

EmeLicenseRequestCallback? _serviceBackedResponder(
  EmeLicenseRequestCallback? responder,
  EmeLicenseServiceLike? service,
) {
  if (responder != null) return responder;
  if (service == null) return null;
  return (EmeHostRequest request) async {
    try {
      return await service.requestEmeLicense(request);
    } catch (e) {
      return EmeLicenseResponse.error('$e');
    }
  };
}

/// Callback that turns an EME license request into a license response and/or
/// external key set. May return a hex/byte license, `EmeLicenseResponse`,
/// `Map`, `Set<MediaDrmKey>`, or `null`.
typedef EmeLicenseRequestCallback = FutureOr<Object?> Function(
    EmeHostRequest request);

/// Alias kept for callers that prefer `responder` terminology.
typedef EmeLicenseResponder = EmeLicenseRequestCallback;

typedef EmeExternalKeyProvider = Iterable<MediaDrmKey> Function(
    EmeHostRequest request);

List<MediaDrmKey> _parseKeyMap(Map? raw) {
  final out = <MediaDrmKey>[];
  if (raw == null) return out;
  raw.forEach((k, v) {
    final kid = k.toString();
    if (v is String) {
      try {
        out.add(MediaDrmKey.parse(kid, v));
      } catch (_) {}
    } else if (v is Map) {
      final m = Map<String, dynamic>.from(v);
      final key = m['key'] ?? m['keyHex'] ?? m['key_hex'];
      final kid2 = m['kid'] ?? m['keyId'] ?? m['key_id'] ?? kid;
      if (key != null) {
        try {
          out.add(MediaDrmKey.parse('$kid2', '$key'));
        } catch (_) {}
      }
    }
  });
  return out;
}

List<MediaDrmKey> _parseKeyCollection(dynamic raw) {
  final out = <MediaDrmKey>[];
  if (raw == null) return out;
  if (raw is Map) return _parseKeyMap(raw);
  if (raw is MediaDrmKey) return <MediaDrmKey>[raw];
  if (raw is String) {
    final s = raw.trim();
    // "kid:key" or "kid=key" or JSON list/map string.
    if (s.startsWith('{') || s.startsWith('[')) {
      try {
        return _parseKeyCollection(jsonDecode(s));
      } catch (_) {}
    }
    final parts = s.split(RegExp(r'[:=,\s]+')).where((p) => p.isNotEmpty).toList();
    if (parts.length >= 2) {
      for (var i = 0; i + 1 < parts.length; i += 2) {
        try {
          out.add(MediaDrmKey.parse(parts[i], parts[i + 1]));
        } catch (_) {}
      }
    }
    return out;
  }
  if (raw is List) {
    for (final item in raw) {
      if (item is MediaDrmKey) {
        out.add(item);
      } else if (item is Map) {
        final m = Map<String, dynamic>.from(item);
        final kid = m['kid'] ?? m['keyId'] ?? m['key_id'] ?? m['keyid'];
        final key = m['key'] ?? m['keyHex'] ?? m['key_hex'] ?? m['contentKey'];
        if (kid != null && key != null) {
          try {
            out.add(MediaDrmKey.parse('$kid', '$key'));
          } catch (_) {}
        } else {
          out.addAll(_parseKeyCollection(item));
        }
      } else if (item is String) {
        out.addAll(_parseKeyCollection(item));
      }
    }
    return out;
  }
  if (raw is Iterable) {
    for (final item in raw) {
      if (item is MediaDrmKey) out.add(item);
    }
  }
  return out;
}

String? _licenseHexFromString(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return '';
  if (s.startsWith('0x') || s.startsWith('0X')) s = s.substring(2);
  if (RegExp(r'^[0-9a-fA-F]+$').hasMatch(s) && s.length.isEven) {
    return s.toLowerCase();
  }
  // Try base64 license server payloads.
  try {
    final decoded = base64Decode(s);
    if (decoded.isNotEmpty) return emeBytesToHex(decoded);
  } catch (_) {}
  return emeBytesToHex(utf8.encode(raw));
}

Uint8List? _bytesFromAny(dynamic v) {
  if (v == null) return null;
  if (v is Uint8List) return Uint8List.fromList(v);
  if (v is List<int>) return Uint8List.fromList(v);
  if (v is String) {
    final clean = v.trim();
    if (clean.startsWith('base64:')) {
      try {
        return Uint8List.fromList(base64Decode(clean.substring(7)));
      } catch (_) {
        return null;
      }
    }
    if (RegExp(r'^[0-9a-fA-F]+$').hasMatch(clean) && clean.length.isEven) {
      return emeSafeHex(clean);
    }
    try {
      return Uint8List.fromList(base64Decode(clean));
    } catch (_) {
      return Uint8List.fromList(utf8.encode(v));
    }
  }
  return null;
}

StoredLicensePolicy? _storedPolicyFromResponseMap(Map<String, dynamic> m) {
  final rawPolicy = m['licensePolicy'] ?? m['license_policy'] ?? m['policy'];
  if (rawPolicy is Map) {
    final copied = Map<String, dynamic>.from(rawPolicy);
    // Only pass policy fields so unrelated envelope keys do not leak into
    // `extra`.
    const allowed = <String>{
      'expiresAt',
      'expires_at',
      'expiration',
      'playbackExpiresAt',
      'playback_expires_at',
      'licenseDurationSeconds',
      'license_duration_seconds',
      'licenseDurationMs',
      'license_duration_ms',
      'playbackDurationSeconds',
      'playback_duration_seconds',
      'playbackDurationMs',
      'playback_duration_ms',
      'rentalDurationSeconds',
      'rental_duration_seconds',
      'rentalDurationMs',
      'rental_duration_ms',
      'renewalDelaySeconds',
      'renewal_delay_seconds',
      'renewalDelayMs',
      'renewal_delay_ms',
      'outputProtection',
      'output_protection',
      'persistable',
      'extra',
    };
    final filtered = <String, dynamic>{
      for (final entry in copied.entries)
        if (allowed.contains(entry.key)) entry.key: entry.value,
    };
    if (filtered.isNotEmpty) return StoredLicensePolicy.fromJson(filtered);
  }
  final policyMap = <String, dynamic>{};
  for (final key in const <String>[
    'expiresAt',
    'expires_at',
    'expiration',
    'playbackExpiresAt',
    'playback_expires_at',
    'licenseDurationSeconds',
    'license_duration_seconds',
    'licenseDurationMs',
    'license_duration_ms',
    'playbackDurationSeconds',
    'playback_duration_seconds',
    'playbackDurationMs',
    'playback_duration_ms',
    'rentalDurationSeconds',
    'rental_duration_seconds',
    'rentalDurationMs',
    'rental_duration_ms',
    'renewalDelaySeconds',
    'renewal_delay_seconds',
    'renewalDelayMs',
    'renewal_delay_ms',
    'outputProtection',
    'output_protection',
    'persistable',
  ]) {
    if (m.containsKey(key)) policyMap[key] = m[key];
  }
  if (policyMap.isEmpty) return null;
  return StoredLicensePolicy.fromJson(policyMap);
}

/// Normalizes arbitrary responder output into an [EmeLicenseResponse].
EmeLicenseResponse? normalizeEmeLicenseResponse(
  Object? raw, [
  EmeHostRequest? request,
]) {
  if (raw == null) return null;
  if (raw is EmeLicenseResponse) return raw;
  if (raw is MediaDrmKey || raw is Iterable<MediaDrmKey>) {
    return EmeLicenseResponse(keys: _parseKeyCollection(raw));
  }
  if (raw is Uint8List || raw is List<int>) {
    final list = raw as List<int>;
    if (list.isNotEmpty && (list.first == 0x7b || list.first == 0x5b)) {
      try {
        final decoded = jsonDecode(utf8.decode(list));
        final parsed = normalizeEmeLicenseResponse(decoded, request);
        if (parsed != null) return parsed;
      } catch (_) {}
    }
    return EmeLicenseResponse(
      licenseBytes: Uint8List.fromList(list),
    );
  }
  if (raw is String) {
    final s = raw.trim();
    if (s.startsWith('{') || s.startsWith('[')) {
      try {
        final decoded = jsonDecode(s);
        return normalizeEmeLicenseResponse(decoded, request);
      } catch (_) {}
    }
    // A "kid:key"
    if (RegExp(r'^[0-9a-fA-F]{32}\s*[:=]\s*[0-9a-fA-F]{32}$')
        .hasMatch(s)) {
      return EmeLicenseResponse(keys: _parseKeyCollection(s));
    }
    return EmeLicenseResponse(licenseHex: _licenseHexFromString(s));
  }
  if (raw is Map) {
    final m = Map<String, dynamic>.from(raw);
    final errorRaw = m['error'];
    final error = errorRaw is String && errorRaw.trim().isNotEmpty
        ? errorRaw.trim()
        : (errorRaw == true ? 'license request failed' : null);
    String? licenseHex;
    Uint8List? licenseBytes;
    final directHex =
        m['licenseHex'] ?? m['license_hex'] ?? m['responseHex'];
    if (directHex != null) {
      licenseHex = _licenseHexFromString('$directHex');
    }
    final directBytes =
        m['licenseBytes'] ?? m['license_bytes'] ?? m['responseBytes'];
    if (directBytes != null) {
      licenseBytes = _bytesFromAny(directBytes);
    }
    final b64 = m['licenseBase64'] ?? m['license_b64'] ?? m['license_base64'];
    if (licenseHex == null && licenseBytes == null && b64 is String) {
      try {
        licenseBytes = Uint8List.fromList(base64Decode(b64));
      } catch (_) {}
    }
    final license = m['license'] ?? m['response'] ?? m['licenseResponse'];
    if (licenseHex == null && licenseBytes == null && license != null) {
      if (license is Map) {
        final nested = normalizeEmeLicenseResponse(license, request);
        if (nested != null) return nested;
      } else if (license is List<int>) {
        licenseBytes = Uint8List.fromList(license);
      } else if (license is String) {
        licenseHex = _licenseHexFromString(license);
      }
    }
    final keys = <MediaDrmKey>[];
    for (final field in const [
      'keyMap',
      'key_map',
      'keys',
      'externalKeys',
      'external_keys',
      'contentKeys',
    ]) {
      if (m[field] != null) keys.addAll(_parseKeyCollection(m[field]));
    }
    final kid = m['kid'] ?? m['keyId'] ?? m['key_id'] ?? m['keyid'];
    final key = m['key'] ?? m['keyHex'] ?? m['key_hex'] ?? m['contentKey'];
    if (kid != null && key != null) {
      try {
        keys.add(MediaDrmKey.parse('$kid', '$key'));
      } catch (_) {}
    }
    final messages = <EmeHostMessage>[];
    final rawMessages = m['messages'] ?? m['hostMessages'];
    if (rawMessages is List) {
      for (final item in rawMessages) {
        if (item is EmeHostMessage) {
          messages.add(item);
        } else if (item is Map) {
          messages.add(EmeHostMessage.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final msgType = m['messageType'] ?? m['message_type'];
    Uint8List? msgBytes;
    final rawMsg = m['messageBytes'] ??
        m['message_bytes'] ??
        m['messageHex'] ??
        m['message_hex'];
    if (rawMsg != null) msgBytes = _bytesFromAny(rawMsg);
    String status = (m['status'] ??
            m['keyStatus'] ??
            m['key_status'] ??
            'usable')
        .toString();
    if (status.trim().isEmpty) status = 'usable';
    final keyStatuses = <String, String>{};
    final rawStatuses =
        m['keyStatuses'] ?? m['key_statuses'] ?? m['statuses'];
    if (rawStatuses is Map) {
      rawStatuses.forEach((k, v) {
        final kid = emeNormalizeHex('$k');
        if (kid.isEmpty) return;
        keyStatuses[kid] = normalizeNativeCdmKeyStatus(v);
      });
    } else if (rawStatuses is List) {
      for (final item in rawStatuses) {
        if (item is! Map) continue;
        final sm = Map<String, dynamic>.from(item);
        final kid = emeNormalizeHex(
          sm['keyIdHex'] ?? sm['key_id_hex'] ?? sm['kid'] ?? sm['keyId'],
        );
        if (kid.isEmpty) continue;
        keyStatuses[kid] = normalizeNativeCdmKeyStatus(
          sm['status'] ?? sm['keyStatus'] ?? sm['key_status'],
        );
      }
    }
    final serverUrl = (m['serverUrl'] ??
            m['server_url'] ??
            m['licenseServerUrl'] ??
            m['license_server_url'])
        ?.toString()
        .trim();
    final keySetId = (m['keySetIdHex'] ??
            m['key_set_id_hex'] ??
            m['keySetId'] ??
            m['key_set_id'])
        ?.toString()
        .trim();
    final persistentSessionId = (m['persistentSessionId'] ??
            m['persistent_session_id'])
        ?.toString()
        .trim();
    return EmeLicenseResponse(
      licenseHex: licenseHex,
      licenseBytes: licenseBytes,
      keys: List<MediaDrmKey>.unmodifiable(keys),
      messages: List<EmeHostMessage>.unmodifiable(messages),
      status: status,
      error: error,
      messageType: msgType?.toString(),
      messageBytes: msgBytes,
      keyStatuses: Map<String, String>.unmodifiable(keyStatuses),
      errorCode: (m['errorCode'] ?? m['error_code'] ?? m['code'])?.toString(),
      nativeSessionId: (m['nativeSessionId'] ?? m['native_session_id'])
          ?.toString(),
      nativeSessionUsed: m['nativeSessionUsed'] == true ||
          m['native_session_used'] == true,
      fallbackReason:
          (m['fallbackReason'] ?? m['fallback_reason'])?.toString(),
      serverUrl:
          (serverUrl != null && serverUrl.isNotEmpty) ? serverUrl : null,
      licensePolicy: _storedPolicyFromResponseMap(m),
      keySetId: (keySetId != null && keySetId.isNotEmpty) ? keySetId : null,
      persistentSessionId: (persistentSessionId != null &&
              persistentSessionId.isNotEmpty)
          ? persistentSessionId
          : null,
    );
  }
  return null;
}

// ---------------------------------------------------------------------------
// PSSH / initData parsing
// ---------------------------------------------------------------------------

const String widevineSystemId = 'edef8ba9-79d6-4ace-a3c8-27dcd51d21ed';
const String playReadySystemId = '9a04f079-9840-4286-ab92-e65be0885f95';
const String fairPlaySystemId = '94ce86fb-07ff-4f43-adb8-93d2fa968ca2';

String _bytesToUuid(List<int> bytes) {
  if (bytes.length != 16) return '';
  final h = emeBytesToHex(bytes);
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-'
      '${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

class EmeInitDataInfo {
  final String initDataType;
  final List<String> keyIds;
  final List<String> systemIds;
  final List<Uint8List> psshInitData;

  const EmeInitDataInfo({
    required this.initDataType,
    this.keyIds = const [],
    this.systemIds = const [],
    this.psshInitData = const [],
  });

  bool get isEmpty => keyIds.isEmpty && systemIds.isEmpty && psshInitData.isEmpty;
}

class _Mp4Box {
  final int start;
  final int size;
  final int headerSize;
  final String type;
  const _Mp4Box(this.start, this.size, this.headerSize, this.type);
  int get bodyStart => start + headerSize;
  int get end => start + size;
}

List<_Mp4Box> _parseBoxes(Uint8List data, int start, int end, int depth) {
  final out = <_Mp4Box>[];
  if (depth > 8) return out;
  final bd = ByteData.sublistView(data);
  var off = start;
  while (off + 8 <= end) {
    int size = bd.getUint32(off, Endian.big);
    final type = String.fromCharCodes(data.sublist(off + 4, off + 8));
    var header = 8;
    if (size == 1) {
      if (off + 16 > end) break;
      final hi = bd.getUint32(off + 8, Endian.big);
      final lo = bd.getUint32(off + 12, Endian.big);
      size = (hi << 32) | lo;
      header = 16;
    } else if (size == 0) {
      size = end - off;
    }
    if (size < header || off + size > end) break;
    final box = _Mp4Box(off, size, header, type);
    out.add(box);
    if (const {'moov', 'trak', 'mdia', 'minf', 'stbl', 'moof', 'traf'}
        .contains(type)) {
      out.addAll(_parseBoxes(data, box.bodyStart, box.end, depth + 1));
    }
    off += size;
  }
  return out;
}

List<String> _parseWidevineCencHeader(Uint8List data) {
  final out = <String>[];
  var i = 0;
  int readVarint() {
    var result = 0;
    var shift = 0;
    while (i < data.length && shift < 64) {
      final b = data[i++];
      result |= (b & 0x7f) << shift;
      if ((b & 0x80) == 0) break;
      shift += 7;
    }
    return result;
  }

  try {
    while (i < data.length) {
      final tag = readVarint();
      final field = tag >> 3;
      final wire = tag & 7;
      if (wire == 0) {
        readVarint();
      } else if (wire == 1) {
        i += 8;
      } else if (wire == 2) {
        final len = readVarint();
        if (len < 0 || i + len > data.length) break;
        if (field == 2 && len == 16) {
          final kid = emeBytesToHex(data.sublist(i, i + len));
          if (!out.contains(kid)) out.add(kid);
        }
        i += len;
      } else if (wire == 5) {
        i += 4;
      } else {
        break;
      }
    }
  } catch (_) {}
  return out;
}

String _normalizePlayReadyKid(String value) {
  var t = value.trim();
  if (t.isEmpty) return '';
  var hex = t.replaceAll(RegExp(r'[{}]'), '').replaceAll('-', '');
  if (hex.length == 32 && RegExp(r'^[0-9a-fA-F]{32}$').hasMatch(hex)) {
    return hex.toLowerCase();
  }
  try {
    final b = base64Decode(t);
    if (b.length == 16) return emeBytesToHex(b);
  } catch (_) {}
  return '';
}

List<String> _parsePlayReadyKids(Uint8List data) {
  final out = <String>[];
  String decodeUtf16(List<int> bytes) {
    if (bytes.length < 2) return '';
    final units = <int>[];
    for (var i = 0; i + 1 < bytes.length; i += 2) {
      final u = bytes[i] | (bytes[i + 1] << 8);
      if (u != 0 && u != 0xfeff) units.add(u);
    }
    try {
      return String.fromCharCodes(units);
    } catch (_) {
      return '';
    }
  }

  final text = decodeUtf16(data);
  for (final m in RegExp(
    r'<KID[^>]*>\s*([^<]+?)\s*</KID>',
    caseSensitive: false,
  ).allMatches(text)) {
    final kid = _normalizePlayReadyKid(m.group(1) ?? '');
    if (kid.isNotEmpty && !out.contains(kid)) out.add(kid);
  }
  if (out.isEmpty) {
    for (final m in RegExp(
      r'\{?[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}?',
    ).allMatches(text)) {
      final kid = _normalizePlayReadyKid(m.group(0)!);
      if (kid.isNotEmpty && !out.contains(kid)) out.add(kid);
    }
  }
  return out;
}

List<String> _scanHexKidsInText(Uint8List data) {
  final out = <String>[];
  if (data.isEmpty) return out;
  String text;
  try {
    text = utf8.decode(data, allowMalformed: true);
  } catch (_) {
    text = latin1.decode(data, allowInvalid: true);
  }
  for (final m in RegExp(r'[0-9a-fA-F]{32}').allMatches(text)) {
    final kid = m.group(0)!.toLowerCase();
    if (!out.contains(kid)) out.add(kid);
  }
  return out;
}

/// Parses EME init data (`keyids`, full `pssh` boxes, WidevineCencHeader, or
/// PlayReady PRO headers) and extracts content key ids where possible.
EmeInitDataInfo parseEmeInitData(String initDataType, Uint8List data) {
  final type = initDataType.trim().toLowerCase();
  final keyIds = <String>[];
  final systemIds = <String>[];
  final psshData = <Uint8List>[];

  void addKid(String kid) {
    if (kid.length == 32 && !keyIds.contains(kid)) keyIds.add(kid);
  }

  if (data.isEmpty) {
    return EmeInitDataInfo(initDataType: type);
  }

  if (type == 'keyids' || type == 'key-ids') {
    if (data.length % 16 == 0 && data.isNotEmpty) {
      for (var off = 0; off + 16 <= data.length; off += 16) {
        addKid(emeBytesToHex(data.sublist(off, off + 16)));
      }
    }
    if (keyIds.isEmpty) {
      for (final kid in _scanHexKidsInText(data)) {
        addKid(kid);
      }
    }
    return EmeInitDataInfo(
      initDataType: type,
      keyIds: List<String>.unmodifiable(keyIds),
    );
  }

  // Look for MP4 pssh boxes (top-level or nested in moov).
  final boxes = _parseBoxes(data, 0, data.length, 0);
  final psshBoxes = boxes.where((b) => b.type == 'pssh').toList();
  for (final box in psshBoxes) {
    if (box.size < 32) continue;
    final bd = ByteData.sublistView(data);
    final body = box.bodyStart;
    if (body + 24 > box.end) continue;
    final version = data[body];
    final sysBytes = data.sublist(body + 4, body + 20);
    final sysId = _bytesToUuid(sysBytes);
    if (sysId.isNotEmpty && !systemIds.contains(sysId)) systemIds.add(sysId);
    var pos = body + 20;
    if (version > 0) {
      if (pos + 4 > box.end) continue;
      final count = bd.getUint32(pos, Endian.big);
      pos += 4;
      for (var i = 0; i < count && pos + 16 <= box.end; i++) {
        addKid(emeBytesToHex(data.sublist(pos, pos + 16)));
        pos += 16;
      }
    }
    if (pos + 4 <= box.end) {
      final dataSize = bd.getUint32(pos, Endian.big);
      pos += 4;
      if (pos + dataSize <= box.end) {
        final payload = Uint8List.fromList(data.sublist(pos, pos + dataSize));
        psshData.add(payload);
        if (sysId == widevineSystemId) {
          for (final kid in _parseWidevineCencHeader(payload)) {
            addKid(kid);
          }
        } else if (sysId == playReadySystemId) {
          for (final kid in _parsePlayReadyKids(payload)) {
            addKid(kid);
          }
        }
      }
    }
  }

  // Raw WidevineCencHeader without a pssh wrapper.
  if (psshBoxes.isEmpty) {
    for (final kid in _parseWidevineCencHeader(data)) {
      if (data.length >= 2 && (data[0] == 0x08 || data[0] == 0x10)) addKid(kid);
    }
  }

  // Raw PlayReady Object / UTF-16LE header.
  if (psshBoxes.isEmpty) {
    final prKids = _parsePlayReadyKids(data);
    if (prKids.length > 0) {
      for (final kid in prKids) addKid(kid);
      if (!systemIds.contains(playReadySystemId)) {
        systemIds.add(playReadySystemId);
      }
    }
  }

  if (keyIds.isEmpty) {
    if (data.length == 16) {
      addKid(emeBytesToHex(data));
    } else if (data.length % 16 == 0 && data.length <= 64) {
      // Raw key ids list (some pages pass it as cenc/sinf init data).
      for (var off = 0; off + 16 <= data.length; off += 16) {
        final chunk = data.sublist(off, off + 16);
        if (chunk.any((b) => b != 0)) addKid(emeBytesToHex(chunk));
      }
    }
    if (keyIds.isEmpty) {
      for (final kid in _scanHexKidsInText(data)) {
        addKid(kid);
      }
    }
  }

  return EmeInitDataInfo(
    initDataType: type,
    keyIds: List<String>.unmodifiable(keyIds),
    systemIds: List<String>.unmodifiable(systemIds),
    psshInitData: List<Uint8List>.unmodifiable(psshData),
  );
}

// ---------------------------------------------------------------------------
// Platform CDM adapter abstraction
// ---------------------------------------------------------------------------

class CdmCapabilities {
  final String id;
  final String displayName;
  final String platform;
  final String mode; // external_keys | platform_cdm | none
  final bool available;
  final bool platformSupported;
  final bool platformDetected;
  final bool supportsPlatformCdm;
  final bool supportsExternalKeys;
  final bool supportsEncryptedMse;
  final List<String> keySystems;
  final String notes;

  const CdmCapabilities({
    required this.id,
    required this.displayName,
    required this.platform,
    required this.mode,
    required this.available,
    required this.platformSupported,
    this.platformDetected = false,
    required this.supportsPlatformCdm,
    required this.supportsExternalKeys,
    this.supportsEncryptedMse = false,
    this.keySystems = const [],
    this.notes = '',
  });

  bool get externalKeysOnly =>
      available && supportsExternalKeys && !supportsPlatformCdm;

  String? get primaryKeySystem =>
      keySystems.isNotEmpty ? keySystems.first : null;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'displayName': displayName,
        'platform': platform,
        'mode': mode,
        'available': available,
        'platformSupported': platformSupported,
        'platformDetected': platformDetected,
        'supportsPlatformCdm': supportsPlatformCdm,
        'supportsExternalKeys': supportsExternalKeys,
        'supportsEncryptedMse': supportsEncryptedMse,
        'keySystems': keySystems,
        'notes': notes,
      };
}

/// Deterministic id used when persisting a platform-CDm EME license.
String cdmPersistentLicenseId({
  required String keySystem,
  String? sessionId,
  String? keySetId,
}) {
  final ks = normalizeNativeCdmKeySystem(keySystem);
  final session = (sessionId ?? '').trim();
  final keySet = (keySetId ?? '').trim();
  final suffix = session.isNotEmpty
      ? session
      : (keySet.isNotEmpty ? keySet : 'default');
  return '$ks::$suffix';
}

/// A host CDM/license adapter. Implementations either broker platform CDM
/// license exchanges or resolve externally supplied content keys for FFmpeg
/// CENC decryption.
abstract class PlatformCdmAdapter {
  const PlatformCdmAdapter();

  /// Optional persistent license store attached to this adapter.
  PersistentLicenseStore? get licenseStore => null;

  /// Optional high-level license service (`DrmLicenseService`) used as a
  /// fallback responder when no explicit responder is supplied.
  EmeLicenseServiceLike? get licenseService => null;

  CdmCapabilities get capabilities;

  String get id => capabilities.id;
  String get displayName => capabilities.displayName;
  String get platform => capabilities.platform;
  String get mode => capabilities.mode;
  bool get available => capabilities.available;
  bool get platformSupported => capabilities.platformSupported;
  bool get platformDetected => capabilities.platformDetected;
  bool get supportsPlatformCdm => capabilities.supportsPlatformCdm;
  bool get supportsExternalKeys => capabilities.supportsExternalKeys;
  bool get supportsEncryptedMse => capabilities.supportsEncryptedMse;
  List<String> get keySystems => capabilities.keySystems;
  String get notes => capabilities.notes;

  /// Acquires license bytes and/or external content keys for [request].
  Future<EmeLicenseResponse?> acquireLicense(
    EmeHostRequest request, {
    EmeLicenseRequestCallback? responder,
    Iterable<MediaDrmKey> externalKeys = const [],
    Map<String, String>? keyMap,
  });

  Future<List<MediaDrmKey>> resolveKeys(
    EmeHostRequest request, {
    EmeLicenseRequestCallback? responder,
    Iterable<MediaDrmKey> externalKeys = const [],
    Map<String, String>? keyMap,
  });

  /// Installs external keys into an MSE controller (FFmpeg CENC decrypt path).
  Future<void> applyKeys(
      MseControllerLike controller, Iterable<MediaDrmKey> keys) async {
    for (final key in keys) {
      await controller.addKey(key.kidHex, key.keyHex);
    }
  }

  /// Looks up a usable stored license for [keySystem] (session id and/or key
  /// ids). Returns null when no store is attached or the license is
  /// expired/revoked.
  Future<StoredLicense?> lookupStoredLicense({
    required String keySystem,
    String? sessionId,
    String? origin,
    List<String> keyIds = const <String>[],
    DateTime? now,
    bool touch = false,
  }) async {
    final store = licenseStore;
    if (store == null) return null;
    final found = await store.findMatching(
      keySystem: keySystem,
      sessionId: sessionId,
      origin: origin,
      keyIds: keyIds,
      now: now,
    );
    if (found == null) return null;
    if (touch) {
      return await store.markUsed(found.id, at: now) ?? found;
    }
    return found;
  }

  /// Lists stored licenses for this adapter's store.
  Future<List<StoredLicense>> listStoredLicenses({
    String? keySystem,
    String? origin,
    bool usableOnly = false,
    DateTime? now,
  }) async {
    final store = licenseStore;
    if (store == null) return const <StoredLicense>[];
    return store.list(
      keySystem: keySystem,
      origin: origin,
      usable: usableOnly ? true : null,
      includeExpired: !usableOnly,
      includeRevoked: !usableOnly,
      now: now,
    );
  }

  /// Persistent (key-set or session) ids of stored usable licenses.
  Future<List<String>> persistentSessionIds({
    String? keySystem,
    String? origin,
    DateTime? now,
  }) async {
    final licenses = await listStoredLicenses(
      keySystem: keySystem,
      origin: origin,
      usableOnly: true,
      now: now,
    );
    final ids = <String>[];
    for (final license in licenses) {
      final keySet = license.keySetId?.trim() ?? '';
      final id = keySet.isNotEmpty ? keySet : license.sessionId.trim();
      if (id.isNotEmpty && !ids.contains(id)) ids.add(id);
    }
    return List<String>.unmodifiable(ids);
  }

  Future<StoredLicense?> persistStoredLicense(StoredLicense license) async {
    final store = licenseStore;
    if (store == null) return null;
    return store.save(license);
  }

  List<StoredKey> _storedKeysFromMediaKeys(Iterable<MediaDrmKey> keys) {
    final byId = <String, StoredKey>{};
    final order = <String>[];
    for (final key in keys) {
      final kid = normalizeStoredLicenseHex(key.kidHex);
      final value = normalizeStoredLicenseHex(key.keyHex);
      if (value.isEmpty) continue;
      final id = '$kid:CONTENT';
      if (!byId.containsKey(id)) order.add(id);
      byId[id] = StoredKey(kid: kid, key: value, type: 'CONTENT');
    }
    return List<StoredKey>.unmodifiable(
      order.map((id) => byId[id]!).toList(growable: false),
    );
  }

  bool _storedLicenseMatchesResponse(
    StoredLicense existing,
    List<StoredKey> keys,
    Uint8List? opaque,
    StoredLicensePolicy? policy,
  ) {
    if (!existing.isUsable()) return false;
    if (opaque != null) {
      final old = existing.opaqueLicense;
      if (old == null || old.length != opaque.length) return false;
      for (var i = 0; i < opaque.length; i++) {
        if (old[i] != opaque[i]) return false;
      }
    }
    if (keys.isNotEmpty) {
      if (existing.keys.length != keys.length) return false;
      for (final key in keys) {
        final match = existing.keys.where(
          (e) => e.kid == key.kid && e.type == key.type,
        );
        if (match.isEmpty) return false;
        if (match.first.key != key.key || match.first.iv != key.iv) {
          return false;
        }
      }
    }
    if (policy?.expiresAt != null) {
      final old = existing.expiresAt;
      if (old == null || !old.isAtSameMomentAs(policy!.expiresAt!)) {
        return false;
      }
    }
    return true;
  }

  /// Persists an EME license response when `persistent-license` was requested.
  Future<StoredLicense?> persistEmeLicense({
    required EmeHostRequest request,
    required EmeLicenseResponse response,
    Iterable<MediaDrmKey> extraKeys = const <MediaDrmKey>[],
    String? requestedSessionId,
    String? nativeSessionId,
    String? keySetId,
    String? serverUrl,
    Map<String, dynamic> metadata = const <String, dynamic>{},
    DateTime? issuedAt,
  }) async {
    final store = licenseStore;
    if (store == null || !_isPersistentSessionType(request.sessionType)) {
      return null;
    }
    final keySystemRaw = request.keySystem.trim().isNotEmpty
        ? request.keySystem
        : (capabilities.primaryKeySystem ?? '');
    if (keySystemRaw.trim().isEmpty) return null;
    final keySystem = normalizeNativeCdmKeySystem(keySystemRaw);
    final sessionId = (requestedSessionId ?? request.sessionId).trim();
    final effectiveKeySet = (keySetId ?? response.keySetId ?? '').trim();
    final nativeId = (nativeSessionId ?? '').trim();
    final sessionForStore = sessionId.isNotEmpty
        ? sessionId
        : (effectiveKeySet.isNotEmpty ? effectiveKeySet : nativeId);
    final storedKeys = _storedKeysFromMediaKeys(<MediaDrmKey>[
      ...extraKeys,
      ...response.keys,
    ]);
    Uint8List? opaque;
    if (response.licenseBytes != null) {
      opaque = Uint8List.fromList(response.licenseBytes!);
    } else if (response.licenseHex != null &&
        response.licenseHex!.trim().isNotEmpty) {
      try {
        opaque = emeHexToBytes(response.licenseHex!);
      } catch (_) {}
    }
    final statuses = <String, String>{};
    response.keyStatuses.forEach((kid, status) {
      final normalizedKid = normalizeStoredLicenseHex(kid);
      if (normalizedKid.isEmpty) return;
      final normalized = normalizeNativeCdmKeyStatus(status);
      statuses[normalizedKid] =
          normalized.isEmpty ? 'usable' : normalized;
    });
    for (final key in storedKeys) {
      if (key.kid.isNotEmpty) statuses.putIfAbsent(key.kid, () => 'usable');
    }
    final keyIds = <String>[...statuses.keys];
    for (final key in storedKeys) {
      if (key.kid.isNotEmpty && !keyIds.contains(key.kid)) keyIds.add(key.kid);
    }
    StoredLicense? existing;
    if (sessionForStore.isNotEmpty) {
      existing = await store.findBySession(
        keySystem: keySystem,
        sessionId: sessionForStore,
        usableOnly: false,
      );
    }
    if (existing == null && effectiveKeySet.isNotEmpty) {
      existing = await store.findBySession(
        keySystem: keySystem,
        sessionId: effectiveKeySet,
        usableOnly: false,
      );
    }
    final policy = response.licensePolicy;
    final effectiveServer = serverUrl ?? response.serverUrl;
    final meta = <String, dynamic>{
      'format': 'eme-adapter',
      if (sessionId.isNotEmpty) 'requestedSessionId': sessionId,
      if (nativeId.isNotEmpty) 'nativeSessionId': nativeId,
      if (effectiveKeySet.isNotEmpty) 'keySetId': effectiveKeySet,
      if (keyIds.isNotEmpty) 'keyIds': keyIds,
      if (statuses.isNotEmpty) 'keyStatuses': statuses,
      ...metadata,
    };
    if (existing != null) {
      final matches = _storedLicenseMatchesResponse(
        existing,
        storedKeys,
        opaque,
        policy,
      );
      if (matches) {
        return store.save(existing.copyWith(
          metadata: <String, dynamic>{...existing.metadata, ...meta},
          policy: policy ?? existing.policy,
          serverUrl: effectiveServer ?? existing.serverUrl,
          keySetId: effectiveKeySet.isNotEmpty
              ? effectiveKeySet
              : existing.keySetId,
        ));
      }
      return store.renew(
        existing.id,
        keys: storedKeys.isEmpty ? null : storedKeys,
        opaqueLicense: opaque,
        policy: policy,
        serverUrl: effectiveServer,
        metadata: meta,
        issuedAt: issuedAt,
      );
    }
    final id = cdmPersistentLicenseId(
      keySystem: keySystem,
      sessionId: sessionForStore.isEmpty ? keySystem : sessionForStore,
      keySetId: effectiveKeySet,
    );
    return store.save(StoredLicense(
      id: id,
      keySystem: keySystem,
      sessionId: sessionForStore,
      keySetId: effectiveKeySet.isNotEmpty ? effectiveKeySet : null,
      serverUrl: (effectiveServer ?? '').trim(),
      licenseType: StoredLicense.licenseTypePersistent,
      keys: storedKeys,
      policy: policy ?? const StoredLicensePolicy(),
      issuedAt: issuedAt ?? DateTime.now().toUtc(),
      opaqueLicense: opaque,
      metadata: meta,
    ));
  }

  /// Removes matching stored license(s), returning the removed count.
  Future<int> removeStoredLicense({
    String? id,
    String? keySystem,
    String? sessionId,
    String? origin,
    String? keySetId,
  }) async {
    final store = licenseStore;
    if (store == null) return 0;
    if (id != null && id.trim().isNotEmpty) {
      return (await store.remove(id.trim())) ? 1 : 0;
    }
    var removed = 0;
    final ks = (keySystem ?? '').trim();
    if (ks.isNotEmpty) {
      removed += await store.removeBySession(
        keySystem: ks,
        sessionId: sessionId,
        origin: origin,
      );
    } else if (sessionId != null && sessionId.trim().isNotEmpty) {
      removed += await store.removeBySession(
        keySystem: '',
        sessionId: sessionId,
        origin: origin,
      );
    }
    if (keySetId != null &&
        keySetId.trim().isNotEmpty &&
        keySetId.trim() != (sessionId ?? '').trim()) {
      removed += await store.removeBySession(
        keySystem: ks,
        sessionId: keySetId,
        origin: origin,
      );
    }
    return removed;
  }

  Future<bool> isStoredLicenseUsable({
    required String keySystem,
    String? sessionId,
    String? origin,
    List<String> keyIds = const <String>[],
    DateTime? now,
  }) async {
    final found = await lookupStoredLicense(
      keySystem: keySystem,
      sessionId: sessionId,
      origin: origin,
      keyIds: keyIds,
      now: now,
    );
    return found != null && found.isUsable(now);
  }
}

List<MediaDrmKey> _mergeKeys(
  EmeHostRequest request,
  List<MediaDrmKey> keys,
) {
  final byKid = <String, MediaDrmKey>{};
  for (final key in keys) {
    byKid[key.kidHex] = key;
  }
  var all = byKid.values.toList();
  final requestedKids = request.keyIds;
  if (requestedKids.isNotEmpty && all.isNotEmpty) {
    final matching =
        all.where((k) => requestedKids.contains(k.kidHex)).toList();
    if (matching.isNotEmpty) all = matching;
  }
  return all;
}

Future<EmeLicenseResponse?> _resolveWithExternalKeys(
  EmeHostRequest request, {
  EmeLicenseRequestCallback? responder,
  Iterable<MediaDrmKey> externalKeys = const [],
  Map<String, String>? keyMap,
}) async {
  EmeLicenseResponse? response;
  if (responder != null) {
    final raw = await Future<Object?>.sync(() => responder(request));
    response = normalizeEmeLicenseResponse(raw, request);
  }
  final collected = <MediaDrmKey>[];
  collected.addAll(externalKeys);
  collected.addAll(_parseKeyMap(keyMap));
  if (response != null) {
    collected.addAll(response.keys);
  }
  final merged = _mergeKeys(request, collected);
  if (response == null && merged.isEmpty) return null;
  if (response == null) {
    return EmeLicenseResponse(keys: List<MediaDrmKey>.unmodifiable(merged));
  }
  if (merged.isEmpty) return response;
  return EmeLicenseResponse(
    licenseHex: response.licenseHex,
    licenseBytes: response.licenseBytes,
    keys: List<MediaDrmKey>.unmodifiable(merged),
    messages: response.messages,
    status: response.status,
    error: response.error,
    messageType: response.messageType,
    messageBytes: response.messageBytes,
    keyStatuses: response.keyStatuses,
    nativeSessionId: response.nativeSessionId,
    nativeSessionUsed: response.nativeSessionUsed,
    fallbackReason: response.fallbackReason,
    errorCode: response.errorCode,
    serverUrl: response.serverUrl,
    licensePolicy: response.licensePolicy,
    keySetId: response.keySetId,
    persistentSessionId: response.persistentSessionId,
  );
}

/// Resolves a license through the external-key/FFmpeg fallback path without
/// requiring a specific platform adapter. Used by the bridge when a native
/// platform CDM adapter is unavailable or fails with `UNSUPPORTED`/
/// `UNAVAILABLE`.
Future<EmeLicenseResponse?> resolveExternalLicense(
  EmeHostRequest request, {
  EmeLicenseRequestCallback? responder,
  Iterable<MediaDrmKey> externalKeys = const [],
  Map<String, String>? keyMap,
}) {
  return _resolveWithExternalKeys(
    request,
    responder: responder,
    externalKeys: externalKeys,
    keyMap: keyMap,
  );
}

/// External-key CDM adapter: resolves keys from a host responder/key map and
/// installs them into the native MSE session for FFmpeg CENC decryption.
class ExternalKeyCdmAdapter extends PlatformCdmAdapter {
  final MediaCodecCapabilities codecCapabilities;
  final Iterable<MediaDrmKey> defaultKeys;
  final Map<String, String>? defaultKeyMap;
  final String _platform;
  @override
  final PersistentLicenseStore? licenseStore;
  @override
  final EmeLicenseServiceLike? licenseService;

  ExternalKeyCdmAdapter({
    MediaCodecCapabilities? codecCapabilities,
    this.defaultKeys = const [],
    this.defaultKeyMap,
    String? platform,
    this.licenseStore,
    this.licenseService,
  })  : codecCapabilities = codecCapabilities ?? probeMediaCodecCapabilities(),
        _platform = platform ?? platformName();

  @override
  CdmCapabilities get capabilities {
    final caps = codecCapabilities;
    final available = caps.ffmpegAvailable || caps.supportsEncryptedMse;
    final systems = caps.externalKeyDrmSystems.isNotEmpty
        ? caps.externalKeyDrmSystems
        : (available ? const ['widevine', 'fairplay', 'playready'] : const []);
    return CdmCapabilities(
      id: 'ffmpeg_external_keys',
      displayName: 'FFmpeg external keys',
      platform: _platform,
      mode: available ? 'external_keys' : 'none',
      available: available,
      platformSupported: true,
      platformDetected: caps.ffmpegAvailable,
      supportsPlatformCdm: false,
      supportsExternalKeys: available,
      supportsEncryptedMse: caps.supportsEncryptedMse || available,
      keySystems: List<String>.unmodifiable(systems),
      notes: available
          ? 'External content keys + FFmpeg CENC decrypt; no platform CDM/license server bundled'
          : 'FFmpeg unavailable or capability symbols missing; external-key decrypt unavailable',
    );
  }

  @override
  Future<EmeLicenseResponse?> acquireLicense(
    EmeHostRequest request, {
    EmeLicenseRequestCallback? responder,
    Iterable<MediaDrmKey> externalKeys = const [],
    Map<String, String>? keyMap,
  }) async {
    final combined = <MediaDrmKey>[
      ...defaultKeys,
      ...externalKeys,
    ];
    final mergedMap = <String, String>{
      ...?defaultKeyMap,
      ...?keyMap,
    };
    final response = await _resolveWithExternalKeys(
      request,
      responder: _serviceBackedResponder(responder, licenseService),
      externalKeys: combined,
      keyMap: mergedMap.isEmpty ? null : mergedMap,
    );
    if (response != null &&
        response.error == null &&
        licenseStore != null &&
        _isPersistentSessionType(request.sessionType)) {
      try {
        await persistEmeLicense(
          request: request,
          response: response,
          extraKeys: combined,
        );
      } catch (_) {
        // Persistence failure must not fabricate success; callers that need
        // durable persistence should inspect the store or use the native hook.
      }
    }
    return response;
  }

  @override
  Future<List<MediaDrmKey>> resolveKeys(
    EmeHostRequest request, {
    EmeLicenseRequestCallback? responder,
    Iterable<MediaDrmKey> externalKeys = const [],
    Map<String, String>? keyMap,
  }) async {
    final response = await acquireLicense(
      request,
      responder: responder,
      externalKeys: externalKeys,
      keyMap: keyMap,
    );
    return response?.keys ?? const <MediaDrmKey>[];
  }

  @override
  Future<void> applyKeys(
      MseControllerLike controller, Iterable<MediaDrmKey> keys) async {
    if (!supportsEncryptedMse) {
      throw UnsupportedError(
          'Encrypted MSE key support is unavailable: ${capabilities.notes}');
    }
    await super.applyKeys(controller, keys);
  }
}

/// Fallback adapter when neither a platform CDM nor FFmpeg external-key decrypt
/// is available. A host responder or explicit external keys may still be used
/// for testing/laboratory flows, but no platform CDM is claimed.
class NoPlatformCdmAdapter extends PlatformCdmAdapter {
  final String _platform;
  @override
  final PersistentLicenseStore? licenseStore;
  @override
  final EmeLicenseServiceLike? licenseService;

  NoPlatformCdmAdapter({
    String? platform,
    this.licenseStore,
    this.licenseService,
  }) : _platform = platform ?? platformName();

  @override
  CdmCapabilities get capabilities => CdmCapabilities(
        id: 'none',
        displayName: 'No CDM',
        platform: _platform,
        mode: 'none',
        available: false,
        platformSupported: true,
        platformDetected: false,
        supportsPlatformCdm: false,
        supportsExternalKeys: false,
        supportsEncryptedMse: false,
        keySystems: const [],
        notes:
            'No platform CDM or FFmpeg external-key decrypt available; encrypted playback cannot be decrypted',
      );

  @override
  Future<EmeLicenseResponse?> acquireLicense(
    EmeHostRequest request, {
    EmeLicenseRequestCallback? responder,
    Iterable<MediaDrmKey> externalKeys = const [],
    Map<String, String>? keyMap,
  }) async {
    final effectiveResponder =
        _serviceBackedResponder(responder, licenseService);
    if (effectiveResponder == null &&
        externalKeys.isEmpty &&
        (keyMap == null || keyMap.isEmpty)) {
      return null;
    }
    final response = await _resolveWithExternalKeys(
      request,
      responder: effectiveResponder,
      externalKeys: externalKeys,
      keyMap: keyMap,
    );
    if (response != null &&
        response.error == null &&
        licenseStore != null &&
        _isPersistentSessionType(request.sessionType)) {
      try {
        await persistEmeLicense(
          request: request,
          response: response,
        );
      } catch (_) {}
    }
    return response;
  }

  @override
  Future<List<MediaDrmKey>> resolveKeys(
    EmeHostRequest request, {
    EmeLicenseRequestCallback? responder,
    Iterable<MediaDrmKey> externalKeys = const [],
    Map<String, String>? keyMap,
  }) async {
    final response = await acquireLicense(
      request,
      responder: responder,
      externalKeys: externalKeys,
      keyMap: keyMap,
    );
    return response?.keys ?? const <MediaDrmKey>[];
  }
}

bool _isPersistentSessionType(String? sessionType) {
  final t = (sessionType ?? '').trim().toLowerCase();
  return t == 'persistent-license' ||
      t == 'persistent' ||
      t == 'persistent_license' ||
      t == 'offline';
}

List<MediaDrmKey> _mediaDrmKeysFromStoredLicense(StoredLicense license) {
  final out = <MediaDrmKey>[];
  final seen = <String>{};
  for (final key in license.keys) {
    try {
      final parsed = MediaDrmKey.parse(key.kid, key.key);
      if (seen.add(parsed.kidHex)) out.add(parsed);
    } catch (_) {
      // Non-content or malformed stored key: skip rather than fabricate.
    }
  }
  return out;
}

Map<String, String> _storedKeyStatusMap(StoredLicense license) {
  final out = <String, String>{};
  final raw = license.metadata['keyStatuses'] ?? license.metadata['key_statuses'];
  if (raw is Map) {
    raw.forEach((kid, status) {
      final normalizedKid = emeNormalizeHex('$kid');
      if (normalizedKid.isEmpty) return;
      final normalized = normalizeNativeCdmKeyStatus(status);
      out[normalizedKid] =
          (normalized.isEmpty || normalized == 'unknown') ? 'usable' : normalized;
    });
  }
  for (final kid in license.keyIds) {
    out.putIfAbsent(kid, () => 'usable');
  }
  return out;
}

class _NativePersistentSessionContext {
  final String keySystem;
  final String requestedSessionId;
  final String sessionType;

  const _NativePersistentSessionContext({
    required this.keySystem,
    required this.requestedSessionId,
    required this.sessionType,
  });
}

String _storedPersistentNativeId(StoredLicense license) {
  final keySet = license.keySetId?.trim() ?? '';
  if (keySet.isNotEmpty) return keySet;
  final metaKeySet = license.metadata['keySetId']?.toString().trim() ?? '';
  if (metaKeySet.isNotEmpty) return metaKeySet;
  final session = license.sessionId.trim();
  if (session.isNotEmpty) return session;
  final native = license.metadata['nativeSessionId']?.toString().trim() ?? '';
  if (native.isNotEmpty) return native;
  return license.id;
}

/// Adapter for a native platform CDM surface (Android MediaDrm, Windows
/// Media Foundation/PlayReady, Linux GStreamer skeleton).
///
/// When a [channel] is supplied and capabilities advertise a usable platform
/// CDM (`available && supportsPlatformCdm`), the adapter drives native
/// sessions (`createSession`/`generateRequest`/`updateLicense`/`getKeyStatus`/
/// `closeSession`) and feeds a responder-supplied license into the native CDM.
/// Otherwise it degrades to the external-key/FFmpeg fallback path.
///
/// When [licenseStore] is supplied, `persistent-license` sessions load stored
/// licenses/keyset ids, persist keys/license metadata after `updateLicense` and
/// remove stored entries on `removeSession`. Expired/revoked entries are never
/// returned as usable.
class NativePlatformCdmAdapter extends PlatformCdmAdapter {
  @override
  final CdmCapabilities capabilities;
  final NativeCdmChannel? _channel;
  final NativeCdmCapabilities? nativeProbe;
  @override
  final PersistentLicenseStore? licenseStore;
  @override
  final EmeLicenseServiceLike? licenseService;
  final Map<String, _NativePersistentSessionContext> _persistentContexts =
      <String, _NativePersistentSessionContext>{};

  NativePlatformCdmAdapter(
    this.capabilities, {
    NativeCdmChannel? channel,
    this.nativeProbe,
    this.licenseStore,
    this.licenseService,
  }) : _channel = channel;

  NativeCdmChannel? get channel => _channel;

  void _recordPersistentContext(
    NativeCdmSession session,
    String keySystem,
    String sessionType,
  ) {
    if (!_isPersistentSessionType(sessionType)) return;
    final ks = normalizeNativeCdmKeySystem(keySystem);
    final existing = _persistentContexts[session.sessionId];
    _persistentContexts[session.sessionId] = _NativePersistentSessionContext(
      keySystem: ks.isNotEmpty ? ks : keySystem,
      requestedSessionId: existing?.requestedSessionId ?? '',
      sessionType: sessionType,
    );
  }

  Stream<NativeCdmEvent> get events =>
      _channel?.events ?? const Stream<NativeCdmEvent>.empty();

  bool get nativeSessionsAvailable =>
      capabilities.available &&
      capabilities.supportsPlatformCdm &&
      _channel != null;

  bool supportsKeySystem(String keySystem) {
    final normalized = normalizeNativeCdmKeySystem(keySystem);
    if (normalized.isEmpty) return false;
    if (capabilities.keySystems
        .any((k) => normalizeNativeCdmKeySystem(k) == normalized)) {
      return true;
    }
    return nativeProbe?.supportsKeySystem(normalized) ?? false;
  }

  /// Loads a stored, usable license for [keySystem] (expiration/revocation
  /// checked by the store). Does not open a native session.
  Future<StoredLicense?> loadStoredLicense({
    required String keySystem,
    String? sessionId,
    String? origin,
    List<String> keyIds = const <String>[],
    bool touch = false,
    DateTime? now,
  }) =>
      lookupStoredLicense(
        keySystem: keySystem,
        sessionId: sessionId,
        origin: origin,
        keyIds: keyIds,
        touch: touch,
        now: now,
      );

  List<StoredKey> _storedKeysFromNative({
    NativeCdmLicenseResult? licenseResult,
    Iterable<MediaDrmKey> mediaKeys = const <MediaDrmKey>[],
    Map<String, String> statuses = const <String, String>{},
  }) {
    final byId = <String, StoredKey>{};
    final order = <String>[];
    void add(StoredKey key) {
      if (key.key.isEmpty) return;
      final kid = normalizeStoredLicenseHex(key.kid);
      final type = key.type.isEmpty ? 'CONTENT' : key.type.toUpperCase();
      final id = '$kid:$type';
      if (!byId.containsKey(id)) order.add(id);
      byId[id] = key.copyWith(kid: kid, type: type);
    }

    for (final key in mediaKeys) {
      add(StoredKey(
        kid: key.kidHex,
        key: key.keyHex,
        type: 'CONTENT',
      ));
    }
    final raw = licenseResult?.raw;
    final rawKeys = raw?['keys'];
    if (rawKeys is List) {
      for (final item in rawKeys) {
        if (item is! Map) continue;
        final m = Map<String, dynamic>.from(item);
        final kid = normalizeStoredLicenseHex(
          m['keyIdHex'] ?? m['key_id_hex'] ?? m['kid'] ?? m['keyId'] ?? m['key_id'],
        );
        final key = normalizeStoredLicenseHex(
          m['key'] ?? m['keyHex'] ?? m['key_hex'] ?? m['contentKey'],
        );
        if (key.isEmpty) continue;
        add(StoredKey(
          kid: kid,
          key: key,
          iv: normalizeStoredLicenseHex(m['iv'] ?? m['ivHex']),
          type: (m['type'] ?? 'CONTENT').toString(),
        ));
      }
    }
    // Also synthesize placeholder entries only if a raw key value is present in
    // licenseResult.keys response entries.
    for (final entry in licenseResult?.keys ?? const <Map<String, Object?>>[]) {
      final kid = normalizeStoredLicenseHex(
        entry['keyIdHex'] ?? entry['kid'] ?? entry['keyId'],
      );
      final key = normalizeStoredLicenseHex(
        entry['key'] ?? entry['keyHex'] ?? entry['contentKey'],
      );
      if (kid.isEmpty || key.isEmpty) continue;
      add(StoredKey(
        kid: kid,
        key: key,
        iv: normalizeStoredLicenseHex(entry['iv']),
        type: (entry['type'] ?? 'CONTENT').toString(),
      ));
    }
    // Sealed native CDMs may hold keys without exposing raw bytes; those key
    // ids are preserved via keyStatuses metadata instead of fabricated keys.
    return List<StoredKey>.unmodifiable(
      order.map((id) => byId[id]!).toList(growable: false),
    );
  }

  /// Persists a native license response when `persistent-license` was
  /// requested. Existing records for the same session are renewed/updated.
  Future<StoredLicense?> persistNativeLicense({
    required String keySystem,
    required String nativeSessionId,
    String? requestedSessionId,
    String? keySetId,
    String? serverUrl,
    String? origin,
    String? licenseHex,
    Uint8List? licenseBytes,
    Iterable<MediaDrmKey> keyMaterial = const <MediaDrmKey>[],
    NativeCdmLicenseResult? licenseResult,
    Map<String, String> keyStatuses = const <String, String>{},
    Map<String, dynamic> metadata = const <String, dynamic>{},
    DateTime? issuedAt,
    DateTime? expiresAt,
    StoredLicensePolicy? policy,
  }) async {
    final store = licenseStore;
    if (store == null) return null;
    final ks = normalizeNativeCdmKeySystem(keySystem);
    final requested = (requestedSessionId ?? '').trim();
    final keySet = (keySetId ?? licenseResult?.keySetIdHex ?? '').trim();
    final nativeId = nativeSessionId.trim();
    final sessionForStore = requested.isNotEmpty
        ? requested
        : (keySet.isNotEmpty ? keySet : nativeId);
    final storedKeys = _storedKeysFromNative(
      licenseResult: licenseResult,
      mediaKeys: keyMaterial,
      statuses: keyStatuses,
    );
    final allKeyIds = <String>[];
    for (final kid in keyStatuses.keys) {
      final normalized = normalizeStoredLicenseHex(kid);
      if (normalized.isNotEmpty && !allKeyIds.contains(normalized)) {
        allKeyIds.add(normalized);
      }
    }
    for (final key in storedKeys) {
      if (key.kid.isNotEmpty && !allKeyIds.contains(key.kid)) {
        allKeyIds.add(key.kid);
      }
    }
    final keyStatusMap = <String, String>{};
    keyStatuses.forEach((kid, status) {
      final normalizedKid = normalizeStoredLicenseHex(kid);
      if (normalizedKid.isEmpty) return;
      keyStatusMap[normalizedKid] = normalizeNativeCdmKeyStatus(status);
    });
    for (final kid in allKeyIds) {
      keyStatusMap.putIfAbsent(kid, () => 'usable');
    }
    Uint8List? opaque;
    if (licenseBytes != null) {
      opaque = Uint8List.fromList(licenseBytes);
    } else if (licenseHex != null && licenseHex.trim().isNotEmpty) {
      try {
        opaque = emeHexToBytes(licenseHex);
      } catch (_) {}
    }
    final id = cdmPersistentLicenseId(
      keySystem: ks,
      sessionId: sessionForStore.isEmpty ? nativeId : sessionForStore,
      keySetId: keySet,
    );
    StoredLicense? existing = await store.get(id);
    if (existing == null && requested.isNotEmpty) {
      existing = await store.findBySession(
        keySystem: ks,
        sessionId: requested,
        usableOnly: false,
      );
    }
    if (existing == null && keySet.isNotEmpty) {
      existing = await store.findBySession(
        keySystem: ks,
        sessionId: keySet,
        usableOnly: false,
      );
    }
    if (existing == null && nativeId.isNotEmpty) {
      existing = await store.findBySession(
        keySystem: ks,
        sessionId: nativeId,
        usableOnly: false,
      );
    }
    final meta = <String, dynamic>{
      'format': 'native-cdm',
      if (nativeId.isNotEmpty) 'nativeSessionId': nativeId,
      if (requested.isNotEmpty) 'requestedSessionId': requested,
      if (keySet.isNotEmpty) 'keySetId': keySet,
      if (allKeyIds.isNotEmpty) 'keyIds': allKeyIds,
      if (keyStatusMap.isNotEmpty) 'keyStatuses': keyStatusMap,
      if (licenseResult != null) 'nativeState': licenseResult.state,
      ...metadata,
    };
    if (existing != null) {
      return store.renew(
        existing.id,
        keys: storedKeys.isEmpty ? null : storedKeys,
        replaceKeys: false,
        opaqueLicense: opaque,
        policy: policy,
        expiresAt: expiresAt,
        serverUrl: serverUrl,
        metadata: meta,
        issuedAt: issuedAt,
      );
    }
    return store.save(StoredLicense(
      id: id,
      keySystem: ks,
      sessionId: sessionForStore,
      keySetId: keySet.isNotEmpty ? keySet : null,
      serverUrl: (serverUrl ?? '').trim(),
      origin: origin,
      licenseType: StoredLicense.licenseTypePersistent,
      keys: storedKeys,
      policy: policy ?? StoredLicensePolicy(expiresAt: expiresAt),
      issuedAt: issuedAt ?? DateTime.now().toUtc(),
      opaqueLicense: opaque,
      metadata: meta,
    ));
  }

  /// Opens a native session for a stored, usable persistent license (using the
  /// stored key-set id/session id) and touches usage metadata.
  Future<NativeCdmSession?> loadPersistentSession({
    required String keySystem,
    String? sessionId,
    String? origin,
    List<String> keyIds = const <String>[],
    Object? initData,
    String? initDataHex,
    String initDataType = '',
    String mime = 'video/mp4',
    bool touch = true,
    DateTime? now,
  }) async {
    if (!nativeSessionsAvailable) return null;
    final stored = await lookupStoredLicense(
      keySystem: keySystem,
      sessionId: sessionId,
      origin: origin,
      keyIds: keyIds,
      now: now,
    );
    if (stored == null) return null;
    final session = await _openOrCreateSessionRaw(
      keySystem: stored.keySystem,
      initData: initData,
      initDataHex: initDataHex,
      initDataType: initDataType,
      mime: mime,
      sessionType: 'persistent-license',
      sessionId: _storedPersistentNativeId(stored),
    );
    _persistentContexts[session.sessionId] = _NativePersistentSessionContext(
      keySystem: stored.keySystem,
      requestedSessionId: (sessionId ?? stored.sessionId).trim(),
      sessionType: 'persistent-license',
    );
    if (touch) {
      try {
        await licenseStore?.markUsed(stored.id, at: now);
      } catch (_) {}
    }
    return session;
  }

  Future<EmeLicenseResponse?> _responseFromStoredLicense(
    EmeHostRequest request,
    StoredLicense stored,
  ) async {
    final keys = _mediaDrmKeysFromStoredLicense(stored);
    var statuses = _storedKeyStatusMap(stored);
    String? nativeSessionId;
    String? fallbackReason;
    if (nativeSessionsAvailable) {
      try {
        final session = await _openOrCreateSessionRaw(
          keySystem: stored.keySystem,
          initData: request.initDataBytes,
          initDataHex: request.initDataHex,
          initDataType: request.initDataType,
          mime: 'video/mp4',
          sessionType: 'persistent-license',
          sessionId: _storedPersistentNativeId(stored),
        );
        nativeSessionId = session.sessionId;
        try {
          final snapshot = await _requireChannel('getKeyStatus')
              .getKeyStatus(session.sessionId);
          if (snapshot.statuses.isNotEmpty) {
            statuses = <String, String>{...snapshot.statuses};
          }
        } catch (_) {}
      } catch (e) {
        fallbackReason = 'Stored native license load failed: '
            '${e is NativeCdmException ? '${e.code}: ${e.message}' : e}';
      }
    }
    if (nativeSessionId == null && keys.isEmpty) return null;
    try {
      await licenseStore?.markUsed(stored.id);
    } catch (_) {}
    final licenseBytes = stored.opaqueLicense;
    final licenseHex = licenseBytes == null ? null : emeBytesToHex(licenseBytes);
    final usable = statuses.values.any((s) => s.trim().toLowerCase() == 'usable');
    final renewalDue = stored.needsRenewal();
    final messages = <EmeHostMessage>[];
    if (renewalDue) {
      messages.add(EmeHostMessage(
        type: 'license-renewal',
        bytes: Uint8List.fromList(licenseBytes ?? Uint8List(0)),
      ));
    }
    return EmeLicenseResponse(
      licenseHex: licenseHex,
      licenseBytes: licenseBytes == null ? null : Uint8List.fromList(licenseBytes),
      keys: List<MediaDrmKey>.unmodifiable(keys),
      messages: List<EmeHostMessage>.unmodifiable(messages),
      status: usable ? 'usable' : 'license-acquired',
      keyStatuses: Map<String, String>.unmodifiable(statuses),
      nativeSessionId: nativeSessionId,
      nativeSessionUsed: nativeSessionId != null,
      fallbackReason: fallbackReason,
      serverUrl: stored.serverUrl.isEmpty ? null : stored.serverUrl,
      licensePolicy: stored.policy,
      keySetId: stored.keySetId,
      persistentSessionId: (stored.keySetId?.trim().isNotEmpty ?? false)
          ? stored.keySetId
          : (stored.sessionId.trim().isNotEmpty ? stored.sessionId : null),
    );
  }

  /// Closes a native session and optionally removes its persisted license.
  Future<int> removeSession(
    String sessionId, {
    String? keySystem,
    String? requestedSessionId,
    bool closeNative = true,
  }) async {
    var removed = 0;
    if (licenseStore != null) {
      removed += await removeStoredLicense(
        keySystem: keySystem,
        sessionId: requestedSessionId ?? sessionId,
      );
      if (requestedSessionId != null &&
          requestedSessionId.trim().isNotEmpty &&
          requestedSessionId != sessionId) {
        removed += await removeStoredLicense(
          keySystem: keySystem,
          sessionId: sessionId,
        );
      }
    }
    if (closeNative) {
      try {
        await closeSession(sessionId);
      } catch (_) {}
    }
    return removed;
  }

  Future<int> removePersistentLicense({
    String? id,
    String? keySystem,
    String? sessionId,
    String? origin,
    String? keySetId,
  }) =>
      removeStoredLicense(
        id: id,
        keySystem: keySystem,
        sessionId: sessionId,
        origin: origin,
        keySetId: keySetId,
      );

  NativeCdmChannel _requireChannel(String operation) {
    final channel = _channel;
    if (channel == null) {
      throw NativeCdmException(
        operation: operation,
        code: 'MISSING_PLUGIN',
        message: 'Native platform CDM channel is not attached '
            '(${capabilities.id}); using fallback: ${capabilities.notes}',
        missingPlugin: true,
        fallbackAvailable: capabilities.supportsExternalKeys,
      );
    }
    return channel;
  }

  Future<NativeCdmCapabilities> probeCapabilities({bool refresh = false}) {
    final channel = _channel;
    if (channel == null) {
      return Future<NativeCdmCapabilities>.value(
        NativeCdmCapabilities.unavailable(
          platform: capabilities.platform,
          backend: capabilities.id,
          notes: capabilities.notes,
          missingPlugin: true,
        ),
      );
    }
    return channel.probeCapabilities(refresh: refresh);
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
    final session = await _requireChannel('createSession').createSession(
      keySystem: keySystem,
      initData: initData,
      initDataHex: initDataHex,
      initDataType: initDataType,
      mime: mime,
      sessionType: sessionType,
      sessionId: sessionId,
    );
    _recordPersistentContext(session, keySystem, sessionType);
    final existing = _persistentContexts[session.sessionId];
    if (existing != null && (sessionId ?? '').trim().isNotEmpty) {
      _persistentContexts[session.sessionId] = _NativePersistentSessionContext(
        keySystem: existing.keySystem,
        requestedSessionId: sessionId!.trim(),
        sessionType: existing.sessionType,
      );
    }
    return session;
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
    final session = await _requireChannel('openSession').openSession(
      keySystem: keySystem,
      initData: initData,
      initDataHex: initDataHex,
      initDataType: initDataType,
      mime: mime,
      sessionType: sessionType,
      sessionId: sessionId,
    );
    _recordPersistentContext(session, keySystem, sessionType);
    final existing = _persistentContexts[session.sessionId];
    if (existing != null && (sessionId ?? '').trim().isNotEmpty) {
      _persistentContexts[session.sessionId] = _NativePersistentSessionContext(
        keySystem: existing.keySystem,
        requestedSessionId: sessionId!.trim(),
        sessionType: existing.sessionType,
      );
    }
    return session;
  }

  /// Opens a native session, falling back to `createSession` when the native
  /// plugin only implements the older method or reports `NOT_IMPLEMENTED`/
  /// `MISSING_PLUGIN`. Genuine license/session errors propagate.
  ///
  /// For `persistent-license` sessions with a license store attached, a stored
  /// usable license for the key system/session is loaded using its persisted
  /// key-set id/session id before the raw open call.
  Future<NativeCdmSession> openOrCreateSession({
    required String keySystem,
    Object? initData,
    String? initDataHex,
    String initDataType = '',
    String mime = '',
    String sessionType = 'temporary',
    String? sessionId,
  }) async {
    if (_isPersistentSessionType(sessionType) && licenseStore != null) {
      try {
        final stored = await lookupStoredLicense(
          keySystem: keySystem,
          sessionId: sessionId,
        );
        if (stored != null) {
          final persistedId = _storedPersistentNativeId(stored);
          if (persistedId.isNotEmpty) {
            return await _openOrCreateSessionRaw(
              keySystem: keySystem,
              initData: initData,
              initDataHex: initDataHex,
              initDataType: initDataType,
              mime: mime,
              sessionType: 'persistent-license',
              sessionId: persistedId,
            );
          }
        }
      } catch (_) {
        // Store lookup failure falls through to a fresh native session.
      }
    }
    return _openOrCreateSessionRaw(
      keySystem: keySystem,
      initData: initData,
      initDataHex: initDataHex,
      initDataType: initDataType,
      mime: mime,
      sessionType: sessionType,
      sessionId: sessionId,
    );
  }

  Future<NativeCdmSession> _openOrCreateSessionRaw({
    required String keySystem,
    Object? initData,
    String? initDataHex,
    String initDataType = '',
    String mime = '',
    String sessionType = 'temporary',
    String? sessionId,
  }) async {
    final channel = _requireChannel('openSession');
    NativeCdmSession session;
    try {
      session = await channel.openSession(
        keySystem: keySystem,
        initData: initData,
        initDataHex: initDataHex,
        initDataType: initDataType,
        mime: mime,
        sessionType: sessionType,
        sessionId: sessionId,
      );
    } on NativeCdmException catch (e) {
      const fallbackCodes = <String>{
        'NOT_IMPLEMENTED',
        'MISSING_PLUGIN',
        'UNSUPPORTED',
      };
      if (!fallbackCodes.contains(e.code)) rethrow;
      session = await channel.createSession(
        keySystem: keySystem,
        initData: initData,
        initDataHex: initDataHex,
        initDataType: initDataType,
        mime: mime,
        sessionType: sessionType,
        sessionId: sessionId,
      );
    }
    if (_isPersistentSessionType(sessionType)) {
      final ks = normalizeNativeCdmKeySystem(keySystem);
      _persistentContexts[session.sessionId] = _NativePersistentSessionContext(
        keySystem: ks.isNotEmpty ? ks : keySystem,
        requestedSessionId: (sessionId ?? '').trim(),
        sessionType: sessionType,
      );
    }
    return session;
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
    return _requireChannel('generateRequest').generateRequest(
      sessionId: sessionId,
      initData: initData,
      initDataHex: initDataHex,
      initDataType: initDataType,
      mime: mime,
      keyType: keyType,
      scope: scope,
      scopeHex: scopeHex,
    );
  }

  Future<NativeCdmLicenseResult> updateLicense({
    required String sessionId,
    Object? response,
    String? responseHex,
  }) async {
    final result = await _requireChannel('updateLicense').updateLicense(
      sessionId: sessionId,
      response: response,
      responseHex: responseHex,
    );
    final store = licenseStore;
    if (store != null) {
      try {
        Uint8List? updateBytes;
        var updateHex = responseHex;
        if (response is Uint8List) {
          updateBytes = Uint8List.fromList(response);
        } else if (response is List<int>) {
          updateBytes = Uint8List.fromList(response);
        } else if (updateHex == null &&
            response is String &&
            response.trim().isNotEmpty) {
          updateHex = response;
        }
        if (updateBytes == null &&
            updateHex != null &&
            updateHex.trim().isNotEmpty) {
          try {
            updateBytes = emeHexToBytes(updateHex);
          } catch (_) {}
        }
        final context = _persistentContexts[sessionId];
        if (context != null) {
          await persistNativeLicense(
            keySystem: context.keySystem,
            nativeSessionId: sessionId,
            requestedSessionId: context.requestedSessionId.isNotEmpty
                ? context.requestedSessionId
                : null,
            keySetId: result.keySetIdHex,
            licenseHex: updateHex,
            licenseBytes: updateBytes,
            licenseResult: result,
            keyStatuses: result.keyStatuses,
            metadata: <String, dynamic>{'nativeState': result.state},
          );
        } else {
          StoredLicense? existing;
          final licenses = await store.list();
          for (final license in licenses) {
            final nativeId = license.metadata['nativeSessionId']?.toString();
            if (license.sessionId == sessionId ||
                license.keySetId == sessionId ||
                nativeId == sessionId) {
              existing = license;
              break;
            }
          }
          if (existing != null) {
            await persistNativeLicense(
              keySystem: existing.keySystem,
              nativeSessionId: sessionId,
              requestedSessionId: existing.sessionId,
              keySetId: result.keySetIdHex ?? existing.keySetId,
              origin: existing.origin.isEmpty ? null : existing.origin,
              serverUrl: existing.serverUrl.isEmpty ? null : existing.serverUrl,
              licenseHex: updateHex,
              licenseBytes: updateBytes,
              licenseResult: result,
              keyStatuses: result.keyStatuses,
              metadata: <String, dynamic>{'nativeState': result.state},
            );
          }
        }
      } catch (_) {
        // Best-effort direct update persistence; callers with full context
        // (bridge/acquireLicense) persist explicitly.
      }
    }
    return result;
  }

  Future<NativeCdmKeyStatus> getKeyStatus(String sessionId) async {
    return _requireChannel('getKeyStatus').getKeyStatus(sessionId);
  }

  Future<void> closeSession(String sessionId) async {
    try {
      await _requireChannel('closeSession').closeSession(sessionId);
    } finally {
      _persistentContexts.remove(sessionId);
    }
  }

  Future<void> release() async {
    final channel = _channel;
    if (channel == null) return;
    await channel.release();
    _persistentContexts.clear();
  }

  @override
  Future<EmeLicenseResponse?> acquireLicense(
    EmeHostRequest request, {
    EmeLicenseRequestCallback? responder,
    Iterable<MediaDrmKey> externalKeys = const [],
    Map<String, String>? keyMap,
  }) async {
    if (!capabilities.available) return null;
    final effectiveResponder =
        _serviceBackedResponder(responder, licenseService);
    final channel = _channel;
    if (!capabilities.supportsPlatformCdm || channel == null) {
      return _resolveWithExternalKeys(
        request,
        responder: effectiveResponder,
        externalKeys: externalKeys,
        keyMap: keyMap,
      );
    }
    final requestedKeySystem = request.keySystem.trim().isNotEmpty
        ? normalizeNativeCdmKeySystem(request.keySystem)
        : (capabilities.keySystems.isNotEmpty
            ? normalizeNativeCdmKeySystem(capabilities.keySystems.first)
            : '');
    final keySystemSupported = requestedKeySystem.isNotEmpty &&
        supportsKeySystem(requestedKeySystem);
    final sessionType = request.sessionType.trim().isEmpty
        ? 'temporary'
        : request.sessionType.trim();
    final persistent = _isPersistentSessionType(sessionType);
    if (keySystemSupported && persistent && licenseStore != null) {
      try {
        final stored = await lookupStoredLicense(
          keySystem: requestedKeySystem,
          sessionId: request.sessionId.trim().isEmpty
              ? null
              : request.sessionId.trim(),
          keyIds: request.keyIds,
        );
        if (stored != null) {
          final storedResponse = await _responseFromStoredLicense(request, stored);
          if (storedResponse != null) return storedResponse;
        }
      } catch (_) {
        // Fall through to a fresh license acquisition.
      }
    }
    if (!keySystemSupported || effectiveResponder == null) {
      return _resolveWithExternalKeys(
        request,
        responder: effectiveResponder,
        externalKeys: externalKeys,
        keyMap: keyMap,
      );
    }

    EmeLicenseResponse? response;
    try {
      final raw = await Future<Object?>.sync(() => effectiveResponder(request));
      response = normalizeEmeLicenseResponse(raw, request);
    } catch (e) {
      if (externalKeys.isNotEmpty || (keyMap != null && keyMap.isNotEmpty)) {
        return _resolveWithExternalKeys(
          request,
          externalKeys: externalKeys,
          keyMap: keyMap,
        );
      }
      return EmeLicenseResponse.error(
        'Native CDM license responder failed: $e',
      );
    }
    if (response == null) {
      if (externalKeys.isNotEmpty || (keyMap != null && keyMap.isNotEmpty)) {
        return _resolveWithExternalKeys(
          request,
          externalKeys: externalKeys,
          keyMap: keyMap,
        );
      }
      return null;
    }
    if (response.error != null) return response;
    final licenseHex = response.resolvedLicenseHex;
    if (licenseHex == null || licenseHex.isEmpty) {
      if (response.keys.isNotEmpty) return response;
      return EmeLicenseResponse.error(
        'License responder returned no license bytes for native CDM',
      );
    }
    final licenseBytes = emeHexToBytes(licenseHex);
    String? sessionId;
    final combinedFallbackKeys = <MediaDrmKey>[
      ...externalKeys,
      ..._parseKeyMap(keyMap),
      ...response.keys,
    ];
    final mergedKeys = _mergeKeys(request, combinedFallbackKeys);
    try {
      final session = await openOrCreateSession(
        keySystem: requestedKeySystem,
        initData: request.initDataBytes,
        initDataHex: request.initDataHex,
        initDataType: request.initDataType,
        mime: 'video/mp4',
        sessionType: sessionType,
        sessionId: request.sessionId.trim().isEmpty
            ? null
            : request.sessionId.trim(),
      );
      sessionId = session.sessionId;
      await channel.generateRequest(
        sessionId: sessionId,
        initData: request.initDataBytes,
        initDataHex: request.initDataHex,
        initDataType: request.initDataType,
        mime: 'video/mp4',
        keyType: persistent ? 'offline' : 'streaming',
      );
      final licenseResult = await channel.updateLicense(
        sessionId: sessionId,
        response: licenseBytes,
        responseHex: licenseHex,
      );
      final keyStatus = await channel.getKeyStatus(sessionId);
      final statuses = <String, String>{...keyStatus.statuses};
      if (statuses.isEmpty && licenseResult.keyStatuses.isNotEmpty) {
        statuses.addAll(licenseResult.keyStatuses);
      }
      var status = keyStatus.overallStatus ?? response.status;
      if (status.isEmpty || status == 'unknown') status = response.status;
      StoredLicense? stored;
      if (persistent && licenseStore != null) {
        try {
          stored = await persistNativeLicense(
            keySystem: requestedKeySystem,
            nativeSessionId: sessionId,
            requestedSessionId: request.sessionId.trim().isEmpty
                ? null
                : request.sessionId.trim(),
            keySetId: licenseResult.keySetIdHex,
            serverUrl: response.serverUrl,
            licenseHex: licenseHex,
            licenseBytes: response.licenseBytes ?? licenseBytes,
            keyMaterial: mergedKeys.isNotEmpty ? mergedKeys : response.keys,
            licenseResult: licenseResult,
            keyStatuses: statuses,
            policy: response.licensePolicy,
            metadata: <String, dynamic>{'requestId': request.id},
          );
        } catch (e) {
          try {
            await channel.closeSession(sessionId);
          } catch (_) {}
          return EmeLicenseResponse.error(
            'Failed to persist persistent license: $e',
            code: 'LICENSE_STORE_FAILED',
          );
        }
      }
      final responseKeys = <MediaDrmKey>[];
      final seenKids = <String>{};
      void addResponseKey(MediaDrmKey key) {
        if (seenKids.add(key.kidHex)) responseKeys.add(key);
      }

      for (final key in (mergedKeys.isNotEmpty ? mergedKeys : response.keys)) {
        addResponseKey(key);
      }
      if (stored != null) {
        for (final key in _mediaDrmKeysFromStoredLicense(stored)) {
          addResponseKey(key);
        }
      }
      final keySetId = licenseResult.keySetIdHex ??
          stored?.keySetId ??
          stored?.metadata['keySetId']?.toString();
      return EmeLicenseResponse(
        licenseHex: response.licenseHex ?? licenseHex,
        licenseBytes: response.licenseBytes ?? licenseBytes,
        keys: List<MediaDrmKey>.unmodifiable(responseKeys),
        messages: response.messages,
        status: status,
        error: response.error,
        messageType: response.messageType,
        messageBytes: response.messageBytes,
        keyStatuses: Map<String, String>.unmodifiable(statuses),
        nativeSessionId: sessionId,
        nativeSessionUsed: true,
        serverUrl: response.serverUrl,
        licensePolicy: response.licensePolicy ?? stored?.policy,
        keySetId: keySetId,
        persistentSessionId: persistent
            ? (keySetId ??
                (stored?.sessionId.trim().isNotEmpty ?? false
                    ? stored!.sessionId
                    : sessionId))
            : null,
      );
    } catch (e) {
      if (sessionId != null) {
        try {
          await channel.closeSession(sessionId);
        } catch (_) {}
      }
      final code = e is NativeCdmException ? e.code : 'SESSION_FAILED';
      final hasFallback = externalKeys.isNotEmpty ||
          (keyMap != null && keyMap.isNotEmpty) ||
          response.keys.isNotEmpty;
      if (hasFallback) {
        final fallback = await _resolveWithExternalKeys(
          request,
          responder: effectiveResponder,
          externalKeys: <MediaDrmKey>[...externalKeys, ...response.keys],
          keyMap: keyMap,
        );
        if (fallback != null) {
          final fallbackReason =
              'Native CDM session failed [$code]: ${e is NativeCdmException ? e.message : e}';
          final fallbackResponse = EmeLicenseResponse(
            licenseHex: response.licenseHex,
            licenseBytes: response.licenseBytes,
            keys: fallback.keys,
            messages: response.messages,
            status: response.status,
            error: null,
            keyStatuses: response.keyStatuses,
            fallbackReason: fallbackReason,
            errorCode: code,
            serverUrl: response.serverUrl,
            licensePolicy: response.licensePolicy,
          );
          if (persistent && licenseStore != null && fallback.keys.isNotEmpty) {
            try {
              await persistNativeLicense(
                keySystem: requestedKeySystem,
                nativeSessionId: request.sessionId.trim(),
                requestedSessionId: request.sessionId.trim().isEmpty
                    ? null
                    : request.sessionId.trim(),
                serverUrl: response.serverUrl,
                licenseHex: response.resolvedLicenseHex,
                licenseBytes: response.licenseBytes,
                keyMaterial: fallback.keys,
                keyStatuses: response.keyStatuses,
                policy: response.licensePolicy,
                metadata: <String, dynamic>{
                  'fallbackReason': fallbackReason,
                  'fallbackCode': code,
                },
              );
            } catch (_) {}
          }
          return fallbackResponse;
        }
      }
      return EmeLicenseResponse.error(
        'Native CDM session failed: $e',
        code: code,
      );
    }
  }

  @override
  Future<List<MediaDrmKey>> resolveKeys(
    EmeHostRequest request, {
    EmeLicenseRequestCallback? responder,
    Iterable<MediaDrmKey> externalKeys = const [],
    Map<String, String>? keyMap,
  }) async {
    final response = await acquireLicense(
      request,
      responder: responder,
      externalKeys: externalKeys,
      keyMap: keyMap,
    );
    return response?.keys ?? const <MediaDrmKey>[];
  }
}

bool? _cachedGStreamer;
bool _gstreamerProbeDisabled = false;

bool _detectGStreamer({bool? forced}) {
  if (forced != null) return forced;
  if (_gstreamerProbeDisabled) return false;
  final cached = _cachedGStreamer;
  if (cached != null) return cached;
  var found = false;
  try {
    final result = Process.runSync('which', const ['gst-launch-1.0']);
    found = result.exitCode == 0;
  } catch (_) {
    found = false;
  }
  _cachedGStreamer = found;
  return found;
}

/// Selects the active CDM adapter and describes native platform probes.
///
/// Synchronous constructors without a [NativeCdmCapabilities] probe preserve
/// the historical honest "descriptor only" behaviour (native adapters report
/// `available: false` and FFmpeg external keys is selected). Async
/// [probeNativeCapabilities] / [describeAllNative] / [selectNative] query the
/// `rust_browser/cdm` MethodChannel and feed real native probe results into
/// [NativePlatformCdmAdapter] capabilities and session operations. If the
/// native plugin is missing or reports unavailable, selection falls back to
/// [ExternalKeyCdmAdapter] or [NoPlatformCdmAdapter].
class PlatformCdmRegistry {
  PlatformCdmRegistry._();

  static PlatformCdmAdapter? _current;
  static NativeCdmCapabilities? _cachedNativeProbe;
  static String? _cachedNativeProbePlatform;
  static NativeCdmChannel? _defaultNativeChannel;

  static String _detectPlatform({String? override}) {
    final p = (override ?? platformName()).trim().toLowerCase();
    return p;
  }

  static NativeCdmCapabilities? _matchingProbe(
    NativeCdmCapabilities? probe,
    String platform,
  ) {
    if (probe == null) return null;
    final probePlatform = probe.platform.trim().toLowerCase();
    if (probePlatform.isEmpty ||
        probePlatform == 'unknown' ||
        probePlatform == platform) {
      return probe;
    }
    return null;
  }

  static NativeCdmChannel _defaultChannel() {
    return _defaultNativeChannel ??= NativeCdmChannel();
  }

  static ExternalKeyCdmAdapter externalKeyAdapter({
    MediaCodecCapabilities? capabilities,
    String? platform,
    bool refresh = false,
    Iterable<MediaDrmKey> defaultKeys = const [],
    Map<String, String>? keyMap,
    PersistentLicenseStore? licenseStore,
    EmeLicenseServiceLike? licenseService,
  }) {
    final caps =
        capabilities ?? probeMediaCodecCapabilities(refresh: refresh);
    return ExternalKeyCdmAdapter(
      codecCapabilities: caps,
      platform: _detectPlatform(override: platform),
      defaultKeys: defaultKeys,
      defaultKeyMap: keyMap,
      licenseStore: licenseStore,
      licenseService: licenseService,
    );
  }

  static NativePlatformCdmAdapter androidAdapter({
    String? platform,
    Map<String, String>? environment,
    bool? hasMediaDrm,
    bool? hasMedia3,
    NativeCdmCapabilities? nativeProbe,
    NativeCdmChannel? channel,
    PersistentLicenseStore? licenseStore,
    EmeLicenseServiceLike? licenseService,
  }) {
    final plat = _detectPlatform(override: platform);
    final supported = plat == 'android';
    final env = environment ?? Platform.environment;
    final disabled = (env['MEDIA_EXOPLAYER'] ?? '').trim() == '0' ||
        (env['MEDIA_BACKEND'] ?? '').trim().toLowerCase() == 'ffmpeg';
    final probe = _matchingProbe(nativeProbe, 'android');
    if (probe != null) {
      final nativeAvailable = supported &&
          !disabled &&
          probe.available &&
          probe.supportsPlatformCdm;
      final supportsExternal = !disabled &&
          (probe.supportsExternalKeys || probe.externalKeyFallback);
      final detected = supported &&
          !disabled &&
          (probe.platformDetected ||
              nativeAvailable ||
              probe.keySystems.isNotEmpty ||
              supportsExternal);
      final notes = probe.notes.trim().isNotEmpty
          ? probe.notes.trim()
          : nativeAvailable
              ? 'Android MediaDrm platform CDM available via native plugin'
              : 'Android MediaDrm platform CDM unavailable; FFmpeg external keys fallback selected';
      return NativePlatformCdmAdapter(
        CdmCapabilities(
          id: 'android_mediadrm',
          displayName: 'Android MediaDrm / Media3',
          platform: probe.platform.isEmpty ? 'android' : probe.platform,
          mode: nativeAvailable
              ? 'platform_cdm'
              : (supportsExternal ? 'external_keys' : 'none'),
          available: nativeAvailable,
          platformSupported: supported,
          platformDetected: detected,
          supportsPlatformCdm: nativeAvailable,
          supportsExternalKeys: supportsExternal,
          supportsEncryptedMse: nativeAvailable || supportsExternal,
          keySystems: List<String>.unmodifiable(probe.keySystems),
          notes: notes,
        ),
        channel: channel,
        nativeProbe: probe,
        licenseStore: licenseStore,
        licenseService: licenseService,
      );
    }
    final detected = supported &&
        !disabled &&
        (hasMedia3 ?? hasMediaDrm ?? true);
    return NativePlatformCdmAdapter(
      CdmCapabilities(
        id: 'android_mediadrm',
        displayName: 'Android MediaDrm / Media3',
        platform: 'android',
        mode: 'none',
        available: false,
        platformSupported: supported,
        platformDetected: detected,
        supportsPlatformCdm: false,
        supportsExternalKeys: true,
        supportsEncryptedMse: false,
        keySystems: const ['com.widevine.alpha'],
        notes: !supported
            ? 'Android only; not present on $plat'
            : disabled
                ? 'Disabled by environment on Android'
                : detected
                    ? 'Android MediaDrm/Media3 platform detected; native CDM adapter not bundled (FFmpeg external keys selected)'
                    : 'Android MediaDrm/Media3 not detected; FFmpeg external keys selected',
      ),
      channel: channel,
      licenseStore: licenseStore,
      licenseService: licenseService,
    );
  }

  static NativePlatformCdmAdapter windowsAdapter({
    String? platform,
    Map<String, String>? environment,
    bool? hasMediaFoundation,
    bool? hasPlayReady,
    NativeCdmCapabilities? nativeProbe,
    NativeCdmChannel? channel,
    PersistentLicenseStore? licenseStore,
    EmeLicenseServiceLike? licenseService,
  }) {
    final plat = _detectPlatform(override: platform);
    final supported = plat == 'windows';
    final env = environment ?? Platform.environment;
    final disabled = (env['MEDIA_FOUNDATION'] ?? '').trim() == '0' ||
        (env['WEBVIEW2_AVAILABLE'] ?? '').trim() == '0' ||
        (env['MEDIA_BACKEND'] ?? '').trim().toLowerCase() == 'ffmpeg';
    final probe = _matchingProbe(nativeProbe, 'windows');
    if (probe != null) {
      final nativeAvailable = supported &&
          !disabled &&
          probe.available &&
          probe.supportsPlatformCdm;
      final supportsExternal = !disabled &&
          (probe.supportsExternalKeys || probe.externalKeyFallback);
      final detected = supported &&
          !disabled &&
          (probe.platformDetected ||
              nativeAvailable ||
              probe.keySystems.isNotEmpty ||
              supportsExternal);
      final notes = probe.notes.trim().isNotEmpty
          ? probe.notes.trim()
          : nativeAvailable
              ? 'Windows Media Foundation/PlayReady CDM available via native plugin'
              : 'Windows Media Foundation/PlayReady CDM unavailable; FFmpeg external keys fallback selected';
      return NativePlatformCdmAdapter(
        CdmCapabilities(
          id: 'windows_media_foundation',
          displayName: 'Media Foundation / PlayReady',
          platform: probe.platform.isEmpty ? 'windows' : probe.platform,
          mode: nativeAvailable
              ? 'platform_cdm'
              : (supportsExternal ? 'external_keys' : 'none'),
          available: nativeAvailable,
          platformSupported: supported,
          platformDetected: detected,
          supportsPlatformCdm: nativeAvailable,
          supportsExternalKeys: supportsExternal,
          supportsEncryptedMse: nativeAvailable || supportsExternal,
          keySystems: List<String>.unmodifiable(probe.keySystems),
          notes: notes,
        ),
        channel: channel,
        nativeProbe: probe,
        licenseStore: licenseStore,
        licenseService: licenseService,
      );
    }
    final detected = supported &&
        !disabled &&
        ((hasMediaFoundation ?? true) || (hasPlayReady ?? false));
    return NativePlatformCdmAdapter(
      CdmCapabilities(
        id: 'windows_media_foundation',
        displayName: 'Media Foundation / PlayReady',
        platform: 'windows',
        mode: 'none',
        available: false,
        platformSupported: supported,
        platformDetected: detected,
        supportsPlatformCdm: false,
        supportsExternalKeys: true,
        supportsEncryptedMse: false,
        keySystems: const ['com.microsoft.playready'],
        notes: !supported
            ? 'Windows only; not present on $plat'
            : disabled
                ? 'Disabled by environment on Windows'
                : detected
                    ? 'Windows Media Foundation/PlayReady platform detected; native CDM adapter not bundled (FFmpeg external keys selected)'
                    : 'Windows Media Foundation/PlayReady not detected; FFmpeg external keys selected',
      ),
      channel: channel,
      licenseStore: licenseStore,
      licenseService: licenseService,
    );
  }

  static NativePlatformCdmAdapter gstreamerAdapter({
    String? platform,
    Map<String, String>? environment,
    bool? hasGStreamer,
    bool? hasFfmpegExternalKeys,
    NativeCdmCapabilities? nativeProbe,
    NativeCdmChannel? channel,
    PersistentLicenseStore? licenseStore,
    EmeLicenseServiceLike? licenseService,
  }) {
    final plat = _detectPlatform(override: platform);
    final supported = plat == 'linux';
    final env = environment ?? Platform.environment;
    final disabled = (env['MEDIA_BACKEND'] ?? '').trim().toLowerCase() == 'ffmpeg';
    final probe = _matchingProbe(nativeProbe, 'linux');
    if (probe != null) {
      final nativeAvailable = supported &&
          !disabled &&
          probe.available &&
          probe.supportsPlatformCdm;
      final gstDetected = hasGStreamer ?? probe.gstreamerAvailable;
      final supportsExternal = !disabled &&
          (probe.supportsExternalKeys ||
              probe.ffmpegExternalKeys ||
              gstDetected ||
              (hasFfmpegExternalKeys ?? false));
      final supportsEncryptedMse = nativeAvailable ||
          (hasFfmpegExternalKeys ??
              (probe.supportsEncryptedMse || probe.ffmpegExternalKeys));
      final detected = supported &&
          !disabled &&
          (probe.platformDetected ||
              gstDetected ||
              probe.supportsExternalKeys ||
              probe.keySystems.isNotEmpty);
      final notes = probe.notes.trim().isNotEmpty
          ? probe.notes.trim()
          : nativeAvailable
              ? 'Linux GStreamer CDM session bridge available'
              : supportsExternal
                  ? 'GStreamer/FFmpeg libraries detected; no platform CDM bundled (FFmpeg external keys fallback)'
                  : 'GStreamer/FFmpeg libraries not detected; platform CDM unavailable';
      return NativePlatformCdmAdapter(
        CdmCapabilities(
          id: 'linux_gstreamer',
          displayName: 'GStreamer',
          platform: probe.platform.isEmpty ? 'linux' : probe.platform,
          mode: nativeAvailable
              ? 'platform_cdm'
              : (supportsExternal ? 'external_keys' : 'none'),
          available: nativeAvailable,
          platformSupported: supported,
          platformDetected: detected,
          supportsPlatformCdm: nativeAvailable,
          supportsExternalKeys: supportsExternal,
          supportsEncryptedMse: supportsEncryptedMse,
          keySystems: List<String>.unmodifiable(probe.keySystems),
          notes: notes,
        ),
        channel: channel,
        nativeProbe: probe,
        licenseStore: licenseStore,
        licenseService: licenseService,
      );
    }
    final detected = supported &&
        !disabled &&
        _detectGStreamer(forced: hasGStreamer);
    return NativePlatformCdmAdapter(
      CdmCapabilities(
        id: 'linux_gstreamer',
        displayName: 'GStreamer',
        platform: 'linux',
        mode: detected ? 'external_keys' : 'none',
        available: false,
        platformSupported: supported,
        platformDetected: detected,
        supportsPlatformCdm: false,
        supportsExternalKeys: detected,
        supportsEncryptedMse: hasFfmpegExternalKeys ?? false,
        keySystems: const [],
        notes: !supported
            ? 'Linux only; not present on $plat'
            : detected
                ? 'GStreamer tooling detected; no native CDM bridge bundled (FFmpeg external keys selected)'
                : 'GStreamer not detected; FFmpeg external keys selected',
      ),
      channel: channel,
      licenseStore: licenseStore,
      licenseService: licenseService,
    );
  }

  /// Describes all probed CDM adapter families. Native platform entries state
  /// their honest status; without a [nativeProbe] they remain
  /// `available: false` descriptors and FFmpeg external keys is the bundled
  /// decrypt path.
  static List<PlatformCdmAdapter> describeAll({
    MediaCodecCapabilities? capabilities,
    String? platform,
    Map<String, String>? environment,
    bool refresh = false,
    bool? hasMediaDrm,
    bool? hasMedia3,
    bool? hasMediaFoundation,
    bool? hasPlayReady,
    bool? hasGStreamer,
    bool? hasFfmpegExternalKeys,
    NativeCdmCapabilities? nativeProbe,
    NativeCdmChannel? nativeChannel,
    PersistentLicenseStore? licenseStore,
    EmeLicenseServiceLike? licenseService,
  }) {
    final external = externalKeyAdapter(
      capabilities: capabilities,
      platform: platform,
      refresh: refresh,
      licenseStore: licenseStore,
      licenseService: licenseService,
    );
    return <PlatformCdmAdapter>[
      external,
      androidAdapter(
        platform: platform,
        environment: environment,
        hasMediaDrm: hasMediaDrm,
        hasMedia3: hasMedia3,
        nativeProbe: nativeProbe,
        channel: nativeChannel,
        licenseStore: licenseStore,
        licenseService: licenseService,
      ),
      windowsAdapter(
        platform: platform,
        environment: environment,
        hasMediaFoundation: hasMediaFoundation,
        hasPlayReady: hasPlayReady,
        nativeProbe: nativeProbe,
        channel: nativeChannel,
        licenseStore: licenseStore,
        licenseService: licenseService,
      ),
      gstreamerAdapter(
        platform: platform,
        environment: environment,
        hasGStreamer: hasGStreamer,
        hasFfmpegExternalKeys: hasFfmpegExternalKeys ??
            external.capabilities.available,
        nativeProbe: nativeProbe,
        channel: nativeChannel,
        licenseStore: licenseStore,
        licenseService: licenseService,
      ),
    ];
  }

  static List<PlatformCdmAdapter> probe({
    MediaCodecCapabilities? capabilities,
    String? platform,
    Map<String, String>? environment,
    bool refresh = false,
    bool? hasMediaDrm,
    bool? hasMedia3,
    bool? hasMediaFoundation,
    bool? hasPlayReady,
    bool? hasGStreamer,
    bool? hasFfmpegExternalKeys,
    NativeCdmCapabilities? nativeProbe,
    NativeCdmChannel? nativeChannel,
    PersistentLicenseStore? licenseStore,
    EmeLicenseServiceLike? licenseService,
  }) =>
      describeAll(
        capabilities: capabilities,
        platform: platform,
        environment: environment,
        refresh: refresh,
        hasMediaDrm: hasMediaDrm,
        hasMedia3: hasMedia3,
        hasMediaFoundation: hasMediaFoundation,
        hasPlayReady: hasPlayReady,
        hasGStreamer: hasGStreamer,
        hasFfmpegExternalKeys: hasFfmpegExternalKeys,
        nativeProbe: nativeProbe,
        nativeChannel: nativeChannel,
        licenseStore: licenseStore,
        licenseService: licenseService,
      );

  /// Queries `rust_browser/cdm` `probeCapabilities` and caches the normalized
  /// result per platform. Missing native plugins normalize to an honest
  /// unavailable capability map rather than throwing.
  static Future<NativeCdmCapabilities> probeNativeCapabilities({
    NativeCdmChannel? channel,
    String? platform,
    bool refresh = false,
  }) async {
    final plat = _detectPlatform(override: platform);
    if (!refresh &&
        _cachedNativeProbe != null &&
        _cachedNativeProbePlatform == plat) {
      return _cachedNativeProbe!;
    }
    final temp = channel == null ? NativeCdmChannel(listenEvents: false) : null;
    final ch = channel ?? temp!;
    NativeCdmCapabilities caps;
    try {
      caps = await ch.probeCapabilities(refresh: refresh);
    } finally {
      if (temp != null) {
        await temp.dispose();
      }
    }
    _cachedNativeProbe = caps;
    _cachedNativeProbePlatform = plat;
    return caps;
  }

  /// Async variant of [describeAll] that probes the native CDM channel once and
  /// feeds the normalized result into matching platform adapters.
  static Future<List<PlatformCdmAdapter>> describeAllNative({
    MediaCodecCapabilities? capabilities,
    String? platform,
    Map<String, String>? environment,
    bool refresh = false,
    bool? hasMediaDrm,
    bool? hasMedia3,
    bool? hasMediaFoundation,
    bool? hasPlayReady,
    bool? hasGStreamer,
    bool? hasFfmpegExternalKeys,
    NativeCdmChannel? nativeChannel,
    NativeCdmCapabilities? nativeProbe,
    PersistentLicenseStore? licenseStore,
    EmeLicenseServiceLike? licenseService,
  }) async {
    final plat = _detectPlatform(override: platform);
    final probe = nativeProbe ??
        await probeNativeCapabilities(
          channel: nativeChannel,
          platform: plat,
          refresh: refresh,
        );
    return describeAll(
      capabilities: capabilities,
      platform: platform,
      environment: environment,
      refresh: refresh,
      hasMediaDrm: hasMediaDrm,
      hasMedia3: hasMedia3,
      hasMediaFoundation: hasMediaFoundation,
      hasPlayReady: hasPlayReady,
      hasGStreamer: hasGStreamer,
      hasFfmpegExternalKeys: hasFfmpegExternalKeys,
      nativeProbe: probe,
      nativeChannel: nativeChannel,
      licenseStore: licenseStore,
      licenseService: licenseService,
    );
  }

  /// Selects the active CDM adapter. When [nativeProbe] advertises a usable
  /// platform CDM for the current platform, the matching
  /// [NativePlatformCdmAdapter] is selected before the FFmpeg external-key
  /// fallback. Otherwise FFmpeg external keys is selected when available and a
  /// NoPlatform adapter is returned otherwise (honest no-CDM status).
  static PlatformCdmAdapter select({
    MediaCodecCapabilities? capabilities,
    String? platform,
    Map<String, String>? environment,
    bool refresh = false,
    bool? hasMediaDrm,
    bool? hasMedia3,
    bool? hasMediaFoundation,
    bool? hasPlayReady,
    bool? hasGStreamer,
    bool? hasFfmpegExternalKeys,
    NativeCdmCapabilities? nativeProbe,
    NativeCdmChannel? nativeChannel,
    PersistentLicenseStore? licenseStore,
    EmeLicenseServiceLike? licenseService,
  }) {
    final plat = _detectPlatform(override: platform);
    final env = environment ?? Platform.environment;
    final probe = _matchingProbe(nativeProbe, plat);
    if (probe != null &&
        probe.available &&
        probe.supportsPlatformCdm &&
        probe.keySystems.isNotEmpty) {
      NativePlatformCdmAdapter? native;
      if (plat == 'android') {
        native = androidAdapter(
          platform: plat,
          environment: env,
          nativeProbe: probe,
          channel: nativeChannel,
          licenseStore: licenseStore,
          licenseService: licenseService,
        );
      } else if (plat == 'windows') {
        native = windowsAdapter(
          platform: plat,
          environment: env,
          nativeProbe: probe,
          channel: nativeChannel,
          licenseStore: licenseStore,
          licenseService: licenseService,
        );
      } else if (plat == 'linux') {
        native = gstreamerAdapter(
          platform: plat,
          environment: env,
          hasGStreamer: hasGStreamer,
          hasFfmpegExternalKeys: hasFfmpegExternalKeys,
          nativeProbe: probe,
          channel: nativeChannel,
          licenseStore: licenseStore,
          licenseService: licenseService,
        );
      }
      if (native != null && native.available && native.supportsPlatformCdm) {
        return native;
      }
    }
    final external = externalKeyAdapter(
      capabilities: capabilities,
      platform: platform,
      refresh: refresh,
      licenseStore: licenseStore,
      licenseService: licenseService,
    );
    if (external.available) return external;
    return NoPlatformCdmAdapter(
      platform: plat,
      licenseStore: licenseStore,
      licenseService: licenseService,
    );
  }

  /// Async selection that probes the `rust_browser/cdm` MethodChannel and
  /// attaches a usable [NativeCdmChannel] to a selected native adapter.
  static Future<PlatformCdmAdapter> selectNative({
    MediaCodecCapabilities? capabilities,
    String? platform,
    Map<String, String>? environment,
    bool refresh = false,
    bool? hasMediaDrm,
    bool? hasMedia3,
    bool? hasMediaFoundation,
    bool? hasPlayReady,
    bool? hasGStreamer,
    bool? hasFfmpegExternalKeys,
    NativeCdmChannel? nativeChannel,
    NativeCdmCapabilities? nativeProbe,
    PersistentLicenseStore? licenseStore,
    EmeLicenseServiceLike? licenseService,
  }) async {
    final plat = _detectPlatform(override: platform);
    final channel = nativeChannel ?? _defaultChannel();
    final probe = nativeProbe ??
        await probeNativeCapabilities(
          channel: channel,
          platform: plat,
          refresh: refresh,
        );
    final selected = select(
      capabilities: capabilities,
      platform: platform,
      environment: environment,
      refresh: refresh,
      hasMediaDrm: hasMediaDrm,
      hasMedia3: hasMedia3,
      hasMediaFoundation: hasMediaFoundation,
      hasPlayReady: hasPlayReady,
      hasGStreamer: hasGStreamer,
      hasFfmpegExternalKeys: hasFfmpegExternalKeys,
      nativeProbe: probe,
      nativeChannel: channel,
      licenseStore: licenseStore,
      licenseService: licenseService,
    );
    _current = selected;
    return selected;
  }

  static PlatformCdmAdapter current({
    bool refresh = false,
    NativeCdmCapabilities? nativeProbe,
    NativeCdmChannel? nativeChannel,
    String? platform,
    Map<String, String>? environment,
    PersistentLicenseStore? licenseStore,
    EmeLicenseServiceLike? licenseService,
  }) {
    if (!refresh && nativeProbe == null && _current != null) {
      return _current!;
    }
    _current = select(
      refresh: refresh,
      platform: platform,
      environment: environment,
      nativeProbe: nativeProbe,
      nativeChannel: nativeChannel,
      licenseStore: licenseStore,
      licenseService: licenseService,
    );
    return _current!;
  }

  /// Async variant of [current] that includes native CDM probing.
  static Future<PlatformCdmAdapter> currentNative({
    bool refresh = false,
    NativeCdmChannel? nativeChannel,
    NativeCdmCapabilities? nativeProbe,
    MediaCodecCapabilities? capabilities,
    String? platform,
    Map<String, String>? environment,
    PersistentLicenseStore? licenseStore,
    EmeLicenseServiceLike? licenseService,
  }) async {
    if (!refresh &&
        nativeProbe == null &&
        _current != null &&
        _current is NativePlatformCdmAdapter) {
      return _current!;
    }
    final selected = await selectNative(
      capabilities: capabilities,
      platform: platform,
      environment: environment,
      refresh: refresh,
      nativeChannel: nativeChannel,
      nativeProbe: nativeProbe,
      licenseStore: licenseStore,
      licenseService: licenseService,
    );
    _current = selected;
    return selected;
  }

  static void resetForTesting() {
    _current = null;
    _cachedNativeProbe = null;
    _cachedNativeProbePlatform = null;
    final channel = _defaultNativeChannel;
    _defaultNativeChannel = null;
    if (channel != null) {
      channel.dispose();
    }
  }
}
