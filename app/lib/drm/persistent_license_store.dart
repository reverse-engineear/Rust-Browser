// Persistent DRM license / content-key storage for EME, native platform CDMs
// and the protocol-level FairPlay/PlayReady helpers.
//
// Security caveat: by default this store persists licenses and content keys as
// JSON in a regular file (mode 0600 on POSIX). It is **not** hardware-backed,
// not encrypted at rest and not protected against a compromised user account or
// process with the same privileges. Use `PersistentLicenseStore.file(...,
// secure: true)` / `SecureLicenseStore.open(...)` from
// `secure_license_store.dart` to wrap the same JSON document with platform
// keystore AES-GCM/DPAPI encryption (see `platform_keystore.dart`); explicit
// plaintext fallback remains honest and unencrypted.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'platform_keystore.dart';
import 'secure_license_store.dart';

/// Current JSON schema version written for each license and for the store
/// document.
const int persistentLicenseSchemaVersion = 1;

const String storedLicenseStatusActive = 'active';
const String storedLicenseStatusExpired = 'expired';
const String storedLicenseStatusRevoked = 'revoked';
const String storedLicenseStatusReleased = 'released';

const Object _unset = Object();

String normalizeStoredLicenseKeySystem(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return '';
  final lower = value.toLowerCase();
  switch (lower) {
    case 'widevine':
    case 'com.widevine.alpha':
    case 'edef8ba9-79d6-4ace-a3c8-27dcd51d21ed':
      return 'com.widevine.alpha';
    case 'playready':
    case 'com.microsoft.playready':
    case 'com.microsoft.playready.recommendation':
    case '9a04f079-9840-4286-ab92-e65be0885f95':
      return 'com.microsoft.playready';
    case 'fairplay':
    case 'com.apple.fps':
    case 'com.apple.fps.1_0':
    case '94ce86fb-07ff-4f43-adb8-93d2fa968ca2':
      return 'com.apple.fps';
    case 'clearkey':
    case 'org.w3.clearkey':
    case 'webkit-org.w3.clearkey':
    case 'e2719d58-a985-b3c9-781a-b030af78d30e':
      return 'org.w3.clearkey';
    default:
      return value;
  }
}

String normalizeStoredLicenseType(String? raw) {
  final lower = (raw ?? '').trim().toLowerCase();
  if (lower.isEmpty) return 'temporary';
  if (lower == 'persistent' ||
      lower == 'persistent-license' ||
      lower == 'persistent_license' ||
      lower == 'offline') {
    return 'persistent';
  }
  return 'temporary';
}

String normalizeStoredLicenseHex(Object? value) {
  if (value == null) return '';
  if (value is Uint8List) return _bytesToHex(value);
  if (value is List<int>) return _bytesToHex(value);
  var s = value.toString().trim();
  if (s.isEmpty) return '';
  if (s.startsWith('0x') || s.startsWith('0X')) s = s.substring(2);
  s = s.replaceAll(RegExp(r'[\s\-]'), '');
  if (s.startsWith('base64:')) {
    try {
      return _bytesToHex(base64Decode(s.substring(7)));
    } catch (_) {
      return '';
    }
  }
  if (RegExp(r'^[0-9a-fA-F]+$').hasMatch(s)) {
    if (s.length.isOdd) s = '0$s';
    return s.toLowerCase();
  }
  return value.toString();
}

String _bytesToHex(List<int> bytes) {
  const digits = '0123456789abcdef';
  final out = StringBuffer();
  for (final b in bytes) {
    final v = b & 0xff;
    out.write(digits[v >> 4]);
    out.write(digits[v & 0x0f]);
  }
  return out.toString();
}

/// Origin (`scheme://host[:port]`) derived from a license server URL, or
/// empty when the URL has no authority.
String persistentLicenseOriginFromUrl(String? url) {
  final raw = (url ?? '').trim();
  if (raw.isEmpty) return '';
  final uri = Uri.tryParse(raw);
  if (uri == null || !uri.hasScheme || !uri.hasAuthority) return '';
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return '';
  return uri.origin;
}

DateTime? _parseDate(dynamic value) {
  if (value == null) return null;
  if (value is DateTime) return value.toUtc();
  if (value is num) {
    // Heuristic: values far below year 2286 in seconds vs millis.
    final n = value.toInt();
    return DateTime.fromMillisecondsSinceEpoch(
      n.abs() < 100000000000 ? n * 1000 : n,
      isUtc: true,
    );
  }
  final text = value.toString().trim();
  if (text.isEmpty) return null;
  final asInt = int.tryParse(text);
  if (asInt != null) return _parseDate(asInt);
  final parsed = DateTime.tryParse(text);
  if (parsed == null) {
    throw FormatException('Invalid date in stored license: $value');
  }
  return parsed.toUtc();
}

String? _dateToJson(DateTime? value) => value?.toUtc().toIso8601String();

Duration? _readDuration(
  Map<String, dynamic> map,
  List<String> keyBaseNames,
) {
  for (final base in keyBaseNames) {
    final seconds = map['${base}Seconds'] ?? map['${base}_seconds'];
    if (seconds is num) {
      return Duration(milliseconds: (seconds * 1000).round());
    }
    final millis = map['${base}Ms'] ??
        map['${base}_ms'] ??
        map['${base}Millis'] ??
        map['${base}_millis'];
    if (millis is num) {
      return Duration(milliseconds: millis.round());
    }
  }
  return null;
}

void _writeDuration(
  Map<String, dynamic> out,
  String base,
  Duration? value,
) {
  if (value == null) return;
  final ms = value.inMilliseconds;
  if (ms % 1000 == 0) {
    out['${base}Seconds'] = ms ~/ 1000;
  } else {
    out['${base}Seconds'] = ms / 1000.0;
  }
}

/// A single content key (or other DRM key) persisted for a license.
class StoredKey {
  final String kid;
  final String key;
  final String iv;
  final String type;

  const StoredKey({
    required this.kid,
    required this.key,
    this.iv = '',
    this.type = 'CONTENT',
  });

  factory StoredKey.fromJson(Map<String, dynamic> json) {
    final kid = normalizeStoredLicenseHex(
      json['kid'] ?? json['kidHex'] ?? json['keyId'] ?? json['key_id'],
    );
    final key = normalizeStoredLicenseHex(
      json['key'] ?? json['keyHex'] ?? json['contentKey'],
    );
    final iv = normalizeStoredLicenseHex(json['iv'] ?? json['ivHex']);
    final typeRaw = (json['type'] ?? json['keyType'] ?? 'CONTENT')
        .toString()
        .trim();
    return StoredKey(
      kid: kid,
      key: key,
      iv: iv,
      type: typeRaw.isEmpty ? 'CONTENT' : typeRaw.toUpperCase(),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'kid': kid,
        'key': key,
        if (iv.isNotEmpty) 'iv': iv,
        'type': type,
      };

  StoredKey copyWith({String? kid, String? key, String? iv, String? type}) =>
      StoredKey(
        kid: kid ?? this.kid,
        key: key ?? this.key,
        iv: iv ?? this.iv,
        type: type ?? this.type,
      );

  bool matchesKid(String otherKid) {
    final a = normalizeStoredLicenseHex(kid);
    final b = normalizeStoredLicenseHex(otherKid);
    return a.isNotEmpty && a == b && type.toUpperCase() == 'CONTENT';
  }

  @override
  String toString() =>
      'StoredKey(kid=$kid, type=$type, iv=${iv.isEmpty ? "-" : iv}, '
      'key=${key.isEmpty ? "<none>" : "***"})';
}

/// License policy / expiration metadata.
class StoredLicensePolicy {
  final DateTime? expiresAt;
  final DateTime? playbackExpiresAt;
  final Duration? licenseDuration;
  final Duration? playbackDuration;
  final Duration? rentalDuration;
  final Duration? renewalDelay;
  final String? outputProtection;
  final bool? persistable;
  final Map<String, dynamic> extra;

  const StoredLicensePolicy({
    this.expiresAt,
    this.playbackExpiresAt,
    this.licenseDuration,
    this.playbackDuration,
    this.rentalDuration,
    this.renewalDelay,
    this.outputProtection,
    this.persistable,
    this.extra = const <String, dynamic>{},
  });

  factory StoredLicensePolicy.fromJson(Map<String, dynamic> json) {
    final extra = <String, dynamic>{};
    for (final entry in json.entries) {
      if (!_policyKnownKeys.contains(entry.key)) {
        extra[entry.key] = entry.value;
      }
    }
    final rawExtra = json['extra'];
    if (rawExtra is Map) {
      rawExtra.forEach((k, v) => extra['$k'] = v);
    }
    return StoredLicensePolicy(
      expiresAt:
          _parseDate(json['expiresAt'] ?? json['expires_at'] ?? json['expiration']),
      playbackExpiresAt: _parseDate(
        json['playbackExpiresAt'] ?? json['playback_expires_at'],
      ),
      licenseDuration: _readDuration(json, const ['licenseDuration']),
      playbackDuration: _readDuration(json, const ['playbackDuration']),
      rentalDuration: _readDuration(json, const ['rentalDuration']),
      renewalDelay: _readDuration(json, const ['renewalDelay']),
      outputProtection: (json['outputProtection'] ?? json['output_protection'])
          ?.toString(),
      persistable: json['persistable'] is bool
          ? json['persistable'] as bool
          : null,
      extra: Map<String, dynamic>.unmodifiable(extra),
    );
  }

  static const Set<String> _policyKnownKeys = <String>{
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

  Map<String, dynamic> toJson() {
    final out = <String, dynamic>{
      if (expiresAt != null) 'expiresAt': _dateToJson(expiresAt),
      if (playbackExpiresAt != null)
        'playbackExpiresAt': _dateToJson(playbackExpiresAt),
      if (outputProtection != null) 'outputProtection': outputProtection,
      if (persistable != null) 'persistable': persistable,
    };
    _writeDuration(out, 'licenseDuration', licenseDuration);
    _writeDuration(out, 'playbackDuration', playbackDuration);
    _writeDuration(out, 'rentalDuration', rentalDuration);
    _writeDuration(out, 'renewalDelay', renewalDelay);
    if (extra.isNotEmpty) out['extra'] = extra;
    return out;
  }

  StoredLicensePolicy copyWith({
    DateTime? expiresAt,
    DateTime? playbackExpiresAt,
    Duration? licenseDuration,
    Duration? playbackDuration,
    Duration? rentalDuration,
    Duration? renewalDelay,
    String? outputProtection,
    bool? persistable,
    Map<String, dynamic>? extra,
  }) {
    return StoredLicensePolicy(
      expiresAt: expiresAt ?? this.expiresAt,
      playbackExpiresAt: playbackExpiresAt ?? this.playbackExpiresAt,
      licenseDuration: licenseDuration ?? this.licenseDuration,
      playbackDuration: playbackDuration ?? this.playbackDuration,
      rentalDuration: rentalDuration ?? this.rentalDuration,
      renewalDelay: renewalDelay ?? this.renewalDelay,
      outputProtection: outputProtection ?? this.outputProtection,
      persistable: persistable ?? this.persistable,
      extra: extra ?? this.extra,
    );
  }

  DateTime? renewalAt(DateTime issuedAt) {
    if (renewalDelay != null && !renewalDelay!.isNegative) {
      return issuedAt.add(renewalDelay!);
    }
    return null;
  }
}

/// A persisted DRM license/key record.
class StoredLicense {
  static const int schemaVersion = persistentLicenseSchemaVersion;
  static const String licenseTypePersistent = 'persistent';
  static const String licenseTypeTemporary = 'temporary';

  final String id;
  final String keySystem;
  final String sessionId;
  final String? keySetId;
  final String serverUrl;
  final String origin;
  final String licenseType; // persistent | temporary
  final List<StoredKey> keys;
  final StoredLicensePolicy policy;
  final DateTime issuedAt;
  final DateTime updatedAt;
  final DateTime? lastUsedAt;
  final int usageCount;
  final int renewalCount;
  final String status;
  final DateTime? revokedAt;
  final String? revocationReason;
  final Map<String, dynamic> metadata;
  final Uint8List? opaqueLicense;

  StoredLicense({
    required this.id,
    required String keySystem,
    this.sessionId = '',
    this.keySetId,
    String serverUrl = '',
    String? origin,
    String licenseType = licenseTypePersistent,
    List<StoredKey> keys = const <StoredKey>[],
    StoredLicensePolicy policy = const StoredLicensePolicy(),
    DateTime? expiresAt,
    DateTime? issuedAt,
    DateTime? updatedAt,
    DateTime? lastUsedAt,
    this.usageCount = 0,
    this.renewalCount = 0,
    this.status = storedLicenseStatusActive,
    DateTime? revokedAt,
    this.revocationReason,
    Map<String, dynamic> metadata = const <String, dynamic>{},
    Uint8List? opaqueLicense,
    String? opaqueLicenseBase64,
  })  : keySystem = normalizeStoredLicenseKeySystem(keySystem),
        serverUrl = serverUrl.trim(),
        licenseType = normalizeStoredLicenseType(licenseType),
        origin = (origin != null && origin.trim().isNotEmpty)
            ? origin.trim()
            : persistentLicenseOriginFromUrl(serverUrl),
        keys = List<StoredKey>.unmodifiable(keys),
        policy = expiresAt != null ? policy.copyWith(expiresAt: expiresAt) : policy,
        issuedAt = (issuedAt ?? DateTime.now()).toUtc(),
        updatedAt = (updatedAt ?? issuedAt ?? DateTime.now()).toUtc(),
        lastUsedAt = lastUsedAt?.toUtc(),
        revokedAt = revokedAt?.toUtc(),
        metadata = Map<String, dynamic>.unmodifiable(metadata),
        opaqueLicense = opaqueLicense != null
            ? Uint8List.fromList(opaqueLicense)
            : (opaqueLicenseBase64 != null && opaqueLicenseBase64.trim().isNotEmpty
                ? Uint8List.fromList(base64Decode(opaqueLicenseBase64.trim()))
                : null);

  factory StoredLicense.fromJson(Map<String, dynamic> json) {
    final schema = json['schemaVersion'] ?? json['schema_version'];
    if (schema != null) {
      if (schema is! num || schema.toInt() != schemaVersion) {
        throw FormatException(
          'Unsupported stored license schemaVersion: $schema',
        );
      }
    }
    final rawKeys = json['keys'];
    final keys = <StoredKey>[];
    if (rawKeys is List) {
      for (final item in rawKeys) {
        if (item is Map) {
          keys.add(StoredKey.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    } else if (rawKeys is Map) {
      rawKeys.forEach((kid, value) {
        if (value is Map) {
          keys.add(StoredKey.fromJson(<String, dynamic>{
            'kid': '$kid',
            ...Map<String, dynamic>.from(value),
          }));
        } else if (value is String) {
          keys.add(StoredKey(
            kid: normalizeStoredLicenseHex(kid),
            key: normalizeStoredLicenseHex(value),
          ));
        }
      });
    }
    final rawPolicy = json['policy'];
    final policy = rawPolicy is Map
        ? StoredLicensePolicy.fromJson(Map<String, dynamic>.from(rawPolicy))
        : const StoredLicensePolicy();
    final rawMetadata = json['metadata'];
    final metadata = rawMetadata is Map
        ? Map<String, dynamic>.from(rawMetadata)
        : <String, dynamic>{};
    final revokedAt = _parseDate(json['revokedAt'] ?? json['revoked_at']);
    var status = (json['status'] ?? json['revocationStatus'] ?? '').toString();
    if (status.trim().isEmpty) {
      if (revokedAt != null || json['revoked'] == true) {
        status = storedLicenseStatusRevoked;
      } else {
        status = storedLicenseStatusActive;
      }
    }
    if ((revokedAt != null || json['revoked'] == true) &&
        status == storedLicenseStatusActive) {
      status = storedLicenseStatusRevoked;
    }
    final issuedAt = _parseDate(json['issuedAt'] ?? json['issued_at']) ??
        DateTime.now().toUtc();
    return StoredLicense(
      id: (json['id'] ?? '').toString(),
      keySystem: (json['keySystem'] ?? json['key_system'] ?? '').toString(),
      sessionId: (json['sessionId'] ?? json['session_id'] ?? '').toString(),
      keySetId: (json['keySetId'] ?? json['key_set_id'] ?? json['keySetIdHex'])
          ?.toString(),
      serverUrl:
          (json['serverUrl'] ?? json['server_url'] ?? json['licenseServerUrl'] ?? '')
              .toString(),
      origin: (json['origin'] as String?)?.trim(),
      licenseType:
          (json['licenseType'] ?? json['license_type'] ?? licenseTypePersistent)
              .toString(),
      keys: keys,
      policy: policy,
      expiresAt: _parseDate(
        json['expiresAt'] ?? json['expires_at'] ?? json['expiration'],
      ),
      issuedAt: issuedAt,
      updatedAt: _parseDate(json['updatedAt'] ?? json['updated_at']) ?? issuedAt,
      lastUsedAt: _parseDate(json['lastUsedAt'] ?? json['last_used_at']),
      usageCount: (json['usageCount'] ?? json['usage_count']) is num
          ? ((json['usageCount'] ?? json['usage_count']) as num).toInt()
          : 0,
      renewalCount: (json['renewalCount'] ?? json['renewal_count']) is num
          ? ((json['renewalCount'] ?? json['renewal_count']) as num).toInt()
          : 0,
      status: status,
      revokedAt: revokedAt,
      revocationReason:
          (json['revocationReason'] ?? json['revocation_reason'])?.toString(),
      metadata: metadata,
      opaqueLicenseBase64: (json['opaqueLicenseBase64'] ??
              json['opaque_license_base64'] ??
              json['opaqueLicense'])
          ?.toString(),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'schemaVersion': schemaVersion,
        'id': id,
        'keySystem': keySystem,
        'sessionId': sessionId,
        if (keySetId != null && keySetId!.isNotEmpty) 'keySetId': keySetId,
        'serverUrl': serverUrl,
        if (origin.isNotEmpty) 'origin': origin,
        'licenseType': licenseType,
        'keys': keys.map((k) => k.toJson()).toList(growable: false),
        'policy': policy.toJson(),
        if (expiresAt != null) 'expiresAt': _dateToJson(expiresAt),
        'issuedAt': _dateToJson(issuedAt),
        'updatedAt': _dateToJson(updatedAt),
        if (lastUsedAt != null) 'lastUsedAt': _dateToJson(lastUsedAt),
        'usageCount': usageCount,
        'renewalCount': renewalCount,
        'status': status,
        if (revokedAt != null) 'revokedAt': _dateToJson(revokedAt),
        if (revocationReason != null) 'revocationReason': revocationReason,
        'metadata': metadata,
        if (opaqueLicense != null)
          'opaqueLicenseBase64': base64Encode(opaqueLicense!),
      };

  bool get isPersistent => licenseType == licenseTypePersistent;

  String? get opaqueLicenseBase64 =>
      opaqueLicense == null ? null : base64Encode(opaqueLicense!);

  bool get isRevoked =>
      status == storedLicenseStatusRevoked || revokedAt != null;

  DateTime? get expiresAt {
    final explicit = policy.expiresAt;
    if (explicit != null) return explicit;
    if (policy.licenseDuration != null) {
      return issuedAt.add(policy.licenseDuration!);
    }
    return null;
  }

  DateTime? get playbackExpiresAt {
    final explicit = policy.playbackExpiresAt;
    if (explicit != null) return explicit;
    if (policy.playbackDuration != null) {
      final playbackStart = lastUsedAt ?? issuedAt;
      return playbackStart.add(policy.playbackDuration!);
    }
    return null;
  }

  bool isExpired([DateTime? now]) {
    final at = (now ?? DateTime.now()).toUtc();
    if (status == storedLicenseStatusExpired) return true;
    final exp = expiresAt;
    if (exp != null && !at.isBefore(exp.toUtc())) return true;
    final playbackExp = playbackExpiresAt;
    if (playbackExp != null && !at.isBefore(playbackExp.toUtc())) return true;
    return false;
  }

  bool isUsable([DateTime? now]) {
    if (isRevoked) return false;
    if (status == storedLicenseStatusReleased ||
        status == storedLicenseStatusExpired) {
      return false;
    }
    if (isExpired(now)) return false;
    return true;
  }

  /// True when the license is near/at expiry or its renewal delay elapsed.
  bool needsRenewal([DateTime? now, Duration lead = Duration.zero]) {
    final at = (now ?? DateTime.now()).toUtc();
    final renewal = policy.renewalAt(issuedAt);
    if (renewal != null && !at.isBefore(renewal.toUtc())) return true;
    final exp = expiresAt;
    if (exp != null && !at.add(lead).isBefore(exp.toUtc())) return true;
    final playbackExp = playbackExpiresAt;
    if (playbackExp != null && !at.add(lead).isBefore(playbackExp.toUtc())) {
      return true;
    }
    return false;
  }

  /// All known key ids for this license (from raw keys and keyStatus metadata).
  List<String> get keyIds {
    final out = <String>[];
    for (final key in keys) {
      final kid = normalizeStoredLicenseHex(key.kid);
      if (kid.isNotEmpty && !out.contains(kid)) out.add(kid);
    }
    for (final field in const ['keyIds', 'key_ids']) {
      final raw = metadata[field];
      if (raw is List) {
        for (final item in raw) {
          final kid = normalizeStoredLicenseHex(item);
          if (kid.isNotEmpty && !out.contains(kid)) out.add(kid);
        }
      }
    }
    final statuses = metadata['keyStatuses'] ?? metadata['key_statuses'];
    if (statuses is Map) {
      for (final key in statuses.keys) {
        final kid = normalizeStoredLicenseHex(key);
        if (kid.isNotEmpty && !out.contains(kid)) out.add(kid);
      }
    }
    return List<String>.unmodifiable(out);
  }

  StoredLicense copyWith({
    String? id,
    String? keySystem,
    String? sessionId,
    Object? keySetId = _unset,
    String? serverUrl,
    String? origin,
    String? licenseType,
    List<StoredKey>? keys,
    StoredLicensePolicy? policy,
    DateTime? issuedAt,
    DateTime? updatedAt,
    Object? lastUsedAt = _unset,
    int? usageCount,
    int? renewalCount,
    String? status,
    Object? revokedAt = _unset,
    Object? revocationReason = _unset,
    Map<String, dynamic>? metadata,
    Object? opaqueLicense = _unset,
  }) {
    return StoredLicense(
      id: id ?? this.id,
      keySystem: keySystem ?? this.keySystem,
      sessionId: sessionId ?? this.sessionId,
      keySetId: identical(keySetId, _unset)
          ? this.keySetId
          : keySetId as String?,
      serverUrl: serverUrl ?? this.serverUrl,
      origin: origin ?? this.origin,
      licenseType: licenseType ?? this.licenseType,
      keys: keys ?? this.keys,
      policy: policy ?? this.policy,
      issuedAt: issuedAt ?? this.issuedAt,
      updatedAt: updatedAt ?? this.updatedAt,
      lastUsedAt: identical(lastUsedAt, _unset)
          ? this.lastUsedAt
          : lastUsedAt as DateTime?,
      usageCount: usageCount ?? this.usageCount,
      renewalCount: renewalCount ?? this.renewalCount,
      status: status ?? this.status,
      revokedAt: identical(revokedAt, _unset)
          ? this.revokedAt
          : revokedAt as DateTime?,
      revocationReason: identical(revocationReason, _unset)
          ? this.revocationReason
          : revocationReason as String?,
      metadata: metadata ?? this.metadata,
      opaqueLicense: identical(opaqueLicense, _unset)
          ? this.opaqueLicense
          : opaqueLicense as Uint8List?,
    );
  }

  @override
  String toString() => 'StoredLicense($id, $keySystem, session=$sessionId, '
      'type=$licenseType, keys=${keys.length}, status=$status, '
      'origin=$origin)';
}

/// Base class for persistent license store errors.
class LicenseStoreException implements Exception {
  final String message;
  const LicenseStoreException(this.message);
  @override
  String toString() => 'LicenseStoreException: $message';
}

class LicenseStoreLimitException extends LicenseStoreException {
  const LicenseStoreLimitException(super.message);
}

class LicenseStoreClosedException extends LicenseStoreException {
  const LicenseStoreClosedException() : super('License store is closed');
}

/// Pluggable persistence backend used by [PersistentLicenseStore].
abstract class LicenseStoreBackend {
  Future<String?> read();
  Future<void> write(String data);
  Future<void> delete();

  /// Moves an unreadable/corrupted payload out of the way and returns the
  /// quarantine location when applicable.
  Future<String?> quarantine({String? reason});

  Future<void> close() async {}
}

/// In-memory backend for tests and ephemeral sessions.
class MemoryLicenseStoreBackend implements LicenseStoreBackend {
  String? _data;
  final List<String> quarantined = <String>[];
  int readCount = 0;
  int writeCount = 0;
  int deleteCount = 0;
  bool failWrites = false;

  String? get data => _data;
  set data(String? value) => _data = value;

  @override
  Future<String?> read() async {
    readCount++;
    return _data;
  }

  @override
  Future<void> write(String data) async {
    if (failWrites) {
      throw const FileSystemException('injected memory backend write failure');
    }
    writeCount++;
    _data = data;
  }

  @override
  Future<void> delete() async {
    deleteCount++;
    _data = null;
  }

  @override
  Future<String?> quarantine({String? reason}) async {
    final current = _data;
    if (current == null) return null;
    _data = null;
    quarantined.add(current);
    return 'memory://quarantine/${quarantined.length}';
  }

  @override
  Future<void> close() async {}
}

/// Atomic file backend: writes to a same-directory temp file, flushes, applies
/// owner-only permissions on POSIX before renaming over the target.
///
/// On POSIX the target file mode is `0600` (owner read/write only). Parent
/// directory permissions are left to the caller/app sandbox.
class FileLicenseStoreBackend implements LicenseStoreBackend {
  final String path;
  final bool ownerOnlyPermissions;

  FileLicenseStoreBackend(
    this.path, {
    this.ownerOnlyPermissions = true,
  });

  Future<void> _tail = Future<void>.value();
  int _tempCounter = 0;
  int _randomSeed = 0;
  int writeCount = 0;

  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  File get _file => File(path);

  @override
  Future<String?> read() {
    return _serialized(() async {
      final file = _file;
      if (!await file.exists()) return null;
      return file.readAsString();
    });
  }

  @override
  Future<void> write(String data) {
    return _serialized(() async {
      final target = _file;
      final dir = target.parent;
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final suffix = '${DateTime.now().microsecondsSinceEpoch}.'
          '${_tempCounter++}.${_randomSeed++}.${Random().nextInt(1 << 30)}';
      final tmp = File('$path.tmp.$suffix');
      RandomAccessFile? raf;
      try {
        raf = await tmp.open(mode: FileMode.writeOnly);
        await raf.writeString(data);
        await raf.flush();
        await raf.close();
        raf = null;
        if (!Platform.isWindows && ownerOnlyPermissions) {
          await _chmodOwnerOnly(tmp.path);
        }
        try {
          await tmp.rename(target.path);
        } on FileSystemException {
          // Windows cannot rename over an existing file reliably.
          if (Platform.isWindows) {
            if (await target.exists()) {
              await target.delete();
            }
            await tmp.rename(target.path);
          } else {
            rethrow;
          }
        }
        if (!Platform.isWindows && ownerOnlyPermissions) {
          await _chmodOwnerOnly(target.path);
        }
        writeCount++;
      } finally {
        if (raf != null) {
          try {
            await raf.close();
          } catch (_) {}
        }
        try {
          if (await tmp.exists()) await tmp.delete();
        } catch (_) {}
      }
    });
  }

  Future<void> _chmodOwnerOnly(String targetPath) async {
    final result = await Process.run('chmod', <String>['600', targetPath]);
    if (result.exitCode != 0) {
      throw FileSystemException(
        'Failed to set 0600 permissions on stored license file '
        '(chmod exit ${result.exitCode}): ${result.stderr}',
        targetPath,
      );
    }
  }

  @override
  Future<void> delete() {
    return _serialized(() async {
      final file = _file;
      if (await file.exists()) {
        await file.delete();
      }
    });
  }

  @override
  Future<String?> quarantine({String? reason}) {
    return _serialized(() async {
      final file = _file;
      if (!await file.exists()) return null;
      final stamp = DateTime.now().toUtc().microsecondsSinceEpoch;
      var targetPath = '$path.corrupt.$stamp';
      var n = 1;
      while (await File(targetPath).exists()) {
        targetPath = '$path.corrupt.$stamp.$n';
        n++;
      }
      try {
        await file.rename(targetPath);
      } on FileSystemException {
        await file.copy(targetPath);
        try {
          await file.delete();
        } catch (_) {}
      }
      return targetPath;
    });
  }

  @override
  Future<void> close() async {
    await _tail;
  }
}

/// Default per-user license store path (honest cache directory).
String defaultPersistentLicenseStorePath() {
  final env = Platform.environment;
  final home = env['HOME'] ?? env['USERPROFILE'];
  final xdg = env['XDG_DATA_HOME'];
  if (xdg != null && xdg.trim().isNotEmpty) {
    return '${xdg.trim()}/rust_browser/drm/licenses.json';
  }
  if (home != null && home.trim().isNotEmpty) {
    return '${home.trim()}/.local/share/rust_browser/drm/licenses.json';
  }
  return '${Directory.current.path}/.rust_browser_drm/licenses.json';
}

/// Persistent license/key store with atomic file persistence, bounded size,
/// expiration/revocation checks, key rotation/renewal and corrupt-file
/// quarantine.
class PersistentLicenseStore {
  static const int schemaVersion = persistentLicenseSchemaVersion;

  final LicenseStoreBackend backend;
  final Duration writeDebounce;
  final int maxEntries;
  final int maxTotalBytes;
  final int maxOpaqueLicenseBytes;
  final int maxKeysPerLicense;
  final DateTime Function() _clock;

  final Map<String, StoredLicense> _entries = <String, StoredLicense>{};
  Future<void> _tail = Future<void>.value();
  bool _loaded = false;
  bool _closed = false;
  bool _dirty = false;
  Timer? _debounceTimer;
  String? _lastError;
  String? _lastRecoveryError;
  String? _lastQuarantinePath;
  int _writeCount = 0;
  int _loadCount = 0;

  PersistentLicenseStore({
    LicenseStoreBackend? backend,
    String? filePath,
    this.writeDebounce = Duration.zero,
    this.maxEntries = 128,
    this.maxTotalBytes = 4 * 1024 * 1024,
    this.maxOpaqueLicenseBytes = 1024 * 1024,
    this.maxKeysPerLicense = 64,
    DateTime Function()? clock,
  })  : assert(maxEntries > 0),
        assert(maxTotalBytes > 0),
        assert(maxOpaqueLicenseBytes >= 0),
        assert(maxKeysPerLicense > 0),
        backend = backend ??
            FileLicenseStoreBackend(
              filePath ?? defaultPersistentLicenseStorePath(),
            ),
        _clock = clock ?? DateTime.now;

  /// Opens a file-backed store. With [secure] true the backend probes the
  /// platform keystore on first access and encrypts the JSON document with
  /// platform AES-GCM/DPAPI ([LazySecureLicenseBackend]); enable
  /// [allowInsecurePlaintextFallback] only when an explicit 0600 plaintext
  /// fallback (with an honest warning) is acceptable.
  factory PersistentLicenseStore.file({
    required String filePath,
    bool secure = false,
    PlatformKeystore? keystore,
    String alias = defaultLicenseStoreKeyAlias,
    bool allowInsecurePlaintextFallback = false,
    bool migratePlaintext = false,
    Duration writeDebounce = Duration.zero,
    int maxEntries = 128,
    int maxTotalBytes = 4 * 1024 * 1024,
    int maxOpaqueLicenseBytes = 1024 * 1024,
    int maxKeysPerLicense = 64,
    DateTime Function()? clock,
  }) {
    final LicenseStoreBackend backend = secure
        ? LazySecureLicenseBackend(
            path: filePath,
            keystore: keystore,
            alias: alias,
            allowInsecurePlaintextFallback: allowInsecurePlaintextFallback,
            migratePlaintext: migratePlaintext,
          )
        : FileLicenseStoreBackend(filePath);
    return PersistentLicenseStore(
      backend: backend,
      writeDebounce: writeDebounce,
      maxEntries: maxEntries,
      maxTotalBytes: maxTotalBytes,
      maxOpaqueLicenseBytes: maxOpaqueLicenseBytes,
      maxKeysPerLicense: maxKeysPerLicense,
      clock: clock,
    );
  }

  /// Honest status of the secure backend when created via
  /// [PersistentLicenseStore.file] with `secure: true`; null otherwise.
  LazySecureLicenseBackend? get secureBackend {
    final b = backend;
    return b is LazySecureLicenseBackend ? b : null;
  }

  String? get lastError => _lastError;
  String? get lastRecoveryError => _lastRecoveryError;
  String? get lastQuarantinePath => _lastQuarantinePath;
  int get writeCount => _writeCount;
  int get loadCount => _loadCount;
  bool get isClosed => _closed;
  bool get hasPendingWrites => _dirty;
  int get length => _entries.length;

  DateTime _now() => _clock().toUtc();

  Future<T> _run<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  void _ensureOpen() {
    if (_closed) throw const LicenseStoreClosedException();
  }

  String _encodeDocument([Map<String, StoredLicense>? source]) {
    final entries = source ?? _entries;
    return jsonEncode(<String, dynamic>{
      'schemaVersion': schemaVersion,
      'updatedAt': _dateToJson(_now()),
      'licenses':
          entries.values.map((license) => license.toJson()).toList(growable: false),
    });
  }

  Future<void> _loadInQueue() async {
    if (_loaded) return;
    _loadCount++;
    try {
      final raw = await backend.read();
      if (raw == null || raw.trim().isEmpty) {
        _loaded = true;
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        throw const FormatException('License store root is not a JSON object');
      }
      final map = Map<String, dynamic>.from(decoded);
      final version = map['schemaVersion'] ?? map['schema_version'];
      if (version != null &&
          (version is! num || version.toInt() != schemaVersion)) {
        throw FormatException(
          'Unsupported license store schemaVersion: $version',
        );
      }
      final rawLicenses = map['licenses'];
      if (rawLicenses is! List) {
        throw const FormatException('License store is missing licenses list');
      }
      final parsed = <String, StoredLicense>{};
      for (final item in rawLicenses) {
        if (item is! Map) {
          throw const FormatException('Stored license entry is not an object');
        }
        final license = StoredLicense.fromJson(Map<String, dynamic>.from(item));
        if (license.id.trim().isEmpty) {
          throw const FormatException('Stored license entry has empty id');
        }
        parsed[license.id] = license;
      }
      _validateMapLimits(parsed);
      final encoded = _encodeDocument(parsed);
      if (utf8.encode(encoded).length > maxTotalBytes) {
        throw LicenseStoreLimitException(
          'Stored license file exceeds maxTotalBytes=$maxTotalBytes',
        );
      }
      _entries
        ..clear()
        ..addAll(parsed);
      _loaded = true;
    } catch (e) {
      // Keystore-unavailable / migration-required failures are not corruption:
      // rethrow without quarantining or overwriting the stored file.
      if (e is LicenseStoreBackendUnavailableException ||
          e is LicenseStoreMigrationRequiredException) {
        _lastError = '$e';
        rethrow;
      }
      final recovery = 'Corrupt license store recovered: $e';
      _lastRecoveryError = recovery;
      _lastError = recovery;
      try {
        _lastQuarantinePath = await backend.quarantine(reason: recovery);
      } catch (qe) {
        _lastQuarantinePath = null;
        _lastRecoveryError = '$recovery (quarantine failed: $qe)';
      }
      _entries.clear();
      _loaded = true;
      _dirty = true;
      try {
        await _writeNowInQueue();
        _lastError = _lastRecoveryError;
      } catch (we) {
        _lastError = '$recovery (recovery write failed: $we)';
      }
    }
  }

  void _validateMapLimits(Map<String, StoredLicense> candidate) {
    if (candidate.length > maxEntries) {
      throw LicenseStoreLimitException(
        'License store entry cap exceeded: ${candidate.length} > $maxEntries',
      );
    }
    for (final license in candidate.values) {
      if (license.keys.length > maxKeysPerLicense) {
        throw LicenseStoreLimitException(
          'License ${license.id} has ${license.keys.length} keys, '
          'cap is $maxKeysPerLicense',
        );
      }
      final opaque = license.opaqueLicense?.length ?? 0;
      if (opaque > maxOpaqueLicenseBytes) {
        throw LicenseStoreLimitException(
          'License ${license.id} opaque payload is $opaque bytes, '
          'cap is $maxOpaqueLicenseBytes',
        );
      }
    }
  }

  void _validateCandidate(Map<String, StoredLicense> candidate) {
    _validateMapLimits(candidate);
    final encoded = _encodeDocument(candidate);
    final size = utf8.encode(encoded).length;
    if (size > maxTotalBytes) {
      throw LicenseStoreLimitException(
        'License store size cap exceeded: $size > $maxTotalBytes bytes',
      );
    }
  }

  Future<void> _writeNowInQueue() async {
    final encoded = _encodeDocument();
    try {
      await backend.write(encoded);
      _dirty = false;
      _writeCount++;
      _lastError = null;
    } catch (e) {
      _lastError = '$e';
      rethrow;
    }
  }

  Future<void> _persistAfterMutation({bool persistNow = true}) async {
    if (!persistNow) return;
    if (writeDebounce > Duration.zero) {
      _debounceTimer?.cancel();
      _debounceTimer = Timer(writeDebounce, () {
        _debounceTimer = null;
        unawaited(_run(() async {
          if (_closed || !_loaded || !_dirty) return;
          try {
            await _writeNowInQueue();
          } catch (_) {
            // Recorded in _lastError; a later flush()/save() retries.
          }
        }));
      });
      return;
    }
    await _writeNowInQueue();
  }

  Future<StoredLicense> _commitInQueue(
    StoredLicense license, {
    bool persistNow = true,
  }) async {
    final normalized = license.copyWith(updatedAt: _now());
    if (normalized.keys.length > maxKeysPerLicense) {
      throw LicenseStoreLimitException(
        'License has ${normalized.keys.length} keys, cap is $maxKeysPerLicense',
      );
    }
    final opaque = normalized.opaqueLicense?.length ?? 0;
    if (opaque > maxOpaqueLicenseBytes) {
      throw LicenseStoreLimitException(
        'Opaque license payload is $opaque bytes, cap is $maxOpaqueLicenseBytes',
      );
    }
    final candidate = <String, StoredLicense>{..._entries};
    candidate[normalized.id] = normalized;
    _validateCandidate(candidate);
    _entries[normalized.id] = normalized;
    _dirty = true;
    await _persistAfterMutation(persistNow: persistNow);
    return normalized;
  }

  /// Initializes/loads the store. Safe to call repeatedly.
  Future<void> init() => _run(() async {
        _ensureOpen();
        await _loadInQueue();
      });

  Future<void> open() => init();
  Future<void> load() => init();

  /// Inserts or replaces a license record by id.
  Future<StoredLicense> save(
    StoredLicense license, {
    bool persistNow = true,
  }) {
    return _run(() async {
      _ensureOpen();
      await _loadInQueue();
      if (license.id.trim().isEmpty) {
        throw const LicenseStoreException('StoredLicense.id must not be empty');
      }
      return _commitInQueue(license, persistNow: persistNow);
    });
  }

  Future<StoredLicense> put(
    StoredLicense license, {
    bool persistNow = true,
  }) =>
      save(license, persistNow: persistNow);

  Future<StoredLicense> upsert(
    StoredLicense license, {
    bool persistNow = true,
  }) =>
      save(license, persistNow: persistNow);

  Future<StoredLicense?> get(String id) {
    return _run(() async {
      await _loadInQueue();
      return _entries[id];
    });
  }

  Future<StoredLicense?> findById(String id) => get(id);

  Future<List<StoredLicense>> list({
    String? keySystem,
    String? origin,
    String? sessionId,
    bool? usable,
    bool includeExpired = true,
    bool includeRevoked = true,
    DateTime? now,
    int? limit,
  }) {
    return _run(() async {
      await _loadInQueue();
      final at = (now ?? _now()).toUtc();
      final ks = keySystem == null
          ? ''
          : normalizeStoredLicenseKeySystem(keySystem);
      final out = <StoredLicense>[];
      for (final license in _entries.values) {
        if (ks.isNotEmpty && license.keySystem != ks) continue;
        if (origin != null &&
            origin.trim().isNotEmpty &&
            license.origin.toLowerCase() != origin.trim().toLowerCase()) {
          continue;
        }
        if (sessionId != null &&
            sessionId.isNotEmpty &&
            !_sessionMatches(license, sessionId)) {
          continue;
        }
        final expired = license.isExpired(at);
        final revoked = license.isRevoked;
        if (usable == true && !license.isUsable(at)) continue;
        if (usable == false && license.isUsable(at)) continue;
        if (!includeExpired && expired) continue;
        if (!includeRevoked && revoked) continue;
        out.add(license);
        if (limit != null && out.length >= limit) break;
      }
      return out;
    });
  }

  Future<List<StoredLicense>> findByKeySystem(
    String keySystem, {
    String? origin,
    bool usableOnly = false,
    DateTime? now,
  }) =>
      list(
        keySystem: keySystem,
        origin: origin,
        usable: usableOnly ? true : null,
        includeExpired: !usableOnly,
        includeRevoked: !usableOnly,
        now: now,
      );

  Future<List<StoredLicense>> findByOrigin(
    String origin, {
    String? keySystem,
    bool usableOnly = false,
    DateTime? now,
  }) =>
      list(
        keySystem: keySystem,
        origin: origin,
        usable: usableOnly ? true : null,
        includeExpired: !usableOnly,
        includeRevoked: !usableOnly,
        now: now,
      );

  Future<List<StoredLicense>> findUsable({
    String? keySystem,
    String? origin,
    String? sessionId,
    List<String> keyIds = const <String>[],
    DateTime? now,
  }) {
    return _run(() async {
      await _loadInQueue();
      final at = (now ?? _now()).toUtc();
      final ks = keySystem == null
          ? ''
          : normalizeStoredLicenseKeySystem(keySystem);
      final wantedKids = keyIds
          .map(normalizeStoredLicenseHex)
          .where((k) => k.isNotEmpty)
          .toSet();
      final out = <StoredLicense>[];
      for (final license in _entries.values) {
        if (!license.isUsable(at)) continue;
        if (ks.isNotEmpty && license.keySystem != ks) continue;
        if (origin != null &&
            origin.trim().isNotEmpty &&
            license.origin.toLowerCase() != origin.trim().toLowerCase()) {
          continue;
        }
        if (sessionId != null &&
            sessionId.isNotEmpty &&
            !_sessionMatches(license, sessionId)) {
          continue;
        }
        if (wantedKids.isNotEmpty) {
          final known = license.keyIds;
          if (known.isNotEmpty && !known.any(wantedKids.contains)) continue;
        }
        out.add(license);
      }
      return out;
    });
  }

  Future<StoredLicense?> findBySession({
    required String keySystem,
    String? sessionId,
    String? origin,
    bool usableOnly = true,
    DateTime? now,
  }) {
    return _run(() async {
      await _loadInQueue();
      final at = (now ?? _now()).toUtc();
      final ks = normalizeStoredLicenseKeySystem(keySystem);
      for (final license in _entries.values) {
        if (ks.isNotEmpty && license.keySystem != ks) continue;
        if (origin != null &&
            origin.trim().isNotEmpty &&
            license.origin.toLowerCase() != origin.trim().toLowerCase()) {
          continue;
        }
        if (sessionId != null &&
            sessionId.isNotEmpty &&
            !_sessionMatches(license, sessionId)) {
          continue;
        }
        if (usableOnly && !license.isUsable(at)) continue;
        return license;
      }
      return null;
    });
  }

  /// Finds a usable stored license for a request, preferring an exact
  /// key-system/session match and then a matching content key id.
  Future<StoredLicense?> findMatching({
    required String keySystem,
    String? sessionId,
    String? origin,
    List<String> keyIds = const <String>[],
    DateTime? now,
  }) async {
    final exact = await findBySession(
      keySystem: keySystem,
      sessionId: sessionId,
      origin: origin,
      usableOnly: true,
      now: now,
    );
    if (exact != null) {
      if (keyIds.isEmpty) return exact;
      final wanted = keyIds.map(normalizeStoredLicenseHex).toSet()
        ..remove('');
      final known = exact.keyIds;
      if (wanted.isEmpty || known.isEmpty || known.any(wanted.contains)) {
        return exact;
      }
    }
    final candidates = await findUsable(
      keySystem: keySystem,
      origin: origin,
      keyIds: keyIds,
      now: now,
    );
    if (candidates.isEmpty) return null;
    if (keyIds.isEmpty && sessionId != null && sessionId.isNotEmpty) {
      // Fall back to session match even if origin differed.
      final fallback = await findBySession(
        keySystem: keySystem,
        sessionId: sessionId,
        usableOnly: true,
        now: now,
      );
      return fallback;
    }
    return candidates.first;
  }

  bool _sessionMatches(StoredLicense license, String sessionId) {
    final wanted = sessionId.trim();
    if (wanted.isEmpty) return true;
    if (license.sessionId == wanted ||
        license.id == wanted ||
        (license.keySetId != null && license.keySetId == wanted)) {
      return true;
    }
    for (final field in const [
      'nativeSessionId',
      'persistentSessionId',
      'requestedSessionId',
      'keySetId',
    ]) {
      final value = license.metadata[field];
      if (value != null && value.toString() == wanted) return true;
    }
    return false;
  }

  Future<bool> remove(String id, {bool persistNow = true}) {
    return _run(() async {
      _ensureOpen();
      await _loadInQueue();
      final existing = _entries.remove(id);
      if (existing == null) return false;
      _dirty = true;
      await _persistAfterMutation(persistNow: persistNow);
      return true;
    });
  }

  Future<int> removeBySession({
    required String keySystem,
    String? sessionId,
    String? origin,
    bool persistNow = true,
  }) {
    return _run(() async {
      _ensureOpen();
      await _loadInQueue();
      final ks = normalizeStoredLicenseKeySystem(keySystem);
      final ids = <String>[];
      for (final license in _entries.values) {
        if (ks.isNotEmpty && license.keySystem != ks) continue;
        if (origin != null &&
            origin.trim().isNotEmpty &&
            license.origin.toLowerCase() != origin.trim().toLowerCase()) {
          continue;
        }
        if (sessionId != null &&
            sessionId.isNotEmpty &&
            !_sessionMatches(license, sessionId)) {
          continue;
        }
        ids.add(license.id);
      }
      for (final id in ids) {
        _entries.remove(id);
      }
      if (ids.isNotEmpty) {
        _dirty = true;
        await _persistAfterMutation(persistNow: persistNow);
      }
      return ids.length;
    });
  }

  Future<void> clear({bool persistNow = true}) {
    return _run(() async {
      _ensureOpen();
      await _loadInQueue();
      _entries.clear();
      _dirty = true;
      await _persistAfterMutation(persistNow: persistNow);
    });
  }

  /// Marks a license as used (usage tracking).
  Future<StoredLicense?> markUsed(String id, {DateTime? at}) {
    return _run(() async {
      _ensureOpen();
      await _loadInQueue();
      final existing = _entries[id];
      if (existing == null) return null;
      final usedAt = (at ?? _now()).toUtc();
      return _commitInQueue(
        existing.copyWith(
          usageCount: existing.usageCount + 1,
          lastUsedAt: usedAt,
        ),
      );
    });
  }

  Future<StoredLicense?> touch(String id, {DateTime? at}) =>
      markUsed(id, at: at);

  Future<StoredLicense?> updateStatus(
    String id,
    String status, {
    String? reason,
    DateTime? revokedAt,
    bool persistNow = true,
  }) {
    return _run(() async {
      _ensureOpen();
      await _loadInQueue();
      final existing = _entries[id];
      if (existing == null) return null;
      final updated = existing.copyWith(
        status: status,
        revokedAt: status == storedLicenseStatusRevoked
            ? (revokedAt ?? _now())
            : existing.revokedAt,
        revocationReason:
            status == storedLicenseStatusRevoked ? (reason ?? existing.revocationReason) : existing.revocationReason,
        metadata: <String, dynamic>{
          ...existing.metadata,
        },
      );
      return _commitInQueue(updated, persistNow: persistNow);
    });
  }

  Future<StoredLicense?> revoke(
    String id, {
    String reason = 'revoked',
    DateTime? at,
    bool persistNow = true,
  }) {
    return updateStatus(
      id,
      storedLicenseStatusRevoked,
      reason: reason,
      revokedAt: at,
      persistNow: persistNow,
    );
  }

  /// Key rotation: merges incoming keys by KID (or replaces all when
  /// [replaceAll] is true), updating optional opaque/policy fields.
  Future<StoredLicense?> updateKeys(
    String id,
    Iterable<StoredKey> incoming, {
    bool replaceAll = false,
    Uint8List? opaqueLicense,
    String? opaqueLicenseBase64,
    StoredLicensePolicy? policy,
    DateTime? expiresAt,
    DateTime? issuedAt,
    String? serverUrl,
    Map<String, dynamic>? metadata,
    bool persistNow = true,
  }) {
    return _run(() async {
      _ensureOpen();
      await _loadInQueue();
      final existing = _entries[id];
      if (existing == null) return null;
      final merged = _mergeKeys(
        existing.keys,
        incoming,
        replaceAll: replaceAll,
      );
      var nextPolicy = policy ?? existing.policy;
      if (expiresAt != null) {
        nextPolicy = nextPolicy.copyWith(expiresAt: expiresAt);
      }
      final nextOpaque = opaqueLicense != null
          ? Uint8List.fromList(opaqueLicense)
          : (opaqueLicenseBase64 != null
              ? base64Decode(opaqueLicenseBase64.trim())
              : existing.opaqueLicense);
      final nextMetadata = metadata == null
          ? existing.metadata
          : <String, dynamic>{...existing.metadata, ...metadata};
      final updated = existing.copyWith(
        keys: merged,
        policy: nextPolicy,
        issuedAt: issuedAt ?? existing.issuedAt,
        serverUrl: serverUrl ?? existing.serverUrl,
        metadata: nextMetadata,
        opaqueLicense: nextOpaque,
      );
      return _commitInQueue(updated, persistNow: persistNow);
    });
  }

  List<StoredKey> _mergeKeys(
    List<StoredKey> existing,
    Iterable<StoredKey> incoming, {
    bool replaceAll = false,
  }) {
    if (replaceAll) {
      return _dedupeKeys(incoming);
    }
    final byIdentity = <String, StoredKey>{};
    final order = <String>[];
    String identity(StoredKey k) {
      final kid = normalizeStoredLicenseHex(k.kid);
      final type = k.type.toUpperCase();
      if (kid.isNotEmpty) return '$kid:$type';
      return 'key:${k.key}:$type';
    }

    for (final key in existing) {
      final id = identity(key);
      if (!byIdentity.containsKey(id)) order.add(id);
      byIdentity[id] = key;
    }
    for (final key in _dedupeKeys(incoming)) {
      final id = identity(key);
      if (!byIdentity.containsKey(id)) order.add(id);
      byIdentity[id] = key;
    }
    return List<StoredKey>.unmodifiable(
      order.map((id) => byIdentity[id]!).toList(growable: false),
    );
  }

  List<StoredKey> _dedupeKeys(Iterable<StoredKey> keys) {
    final byIdentity = <String, StoredKey>{};
    final order = <String>[];
    for (final key in keys) {
      final kid = normalizeStoredLicenseHex(key.kid);
      final type = key.type.toUpperCase();
      final id = kid.isNotEmpty ? '$kid:$type' : 'key:${key.key}:$type';
      if (!byIdentity.containsKey(id)) order.add(id);
      byIdentity[id] = key;
    }
    return List<StoredKey>.unmodifiable(
      order.map((id) => byIdentity[id]!).toList(growable: false),
    );
  }

  /// Renews an existing license: optionally merges rotated keys, updates
  /// policy/expiry/opaque payload, clears revocation and increments
  /// [StoredLicense.renewalCount].
  Future<StoredLicense?> renew(
    String id, {
    Iterable<StoredKey>? keys,
    bool replaceKeys = false,
    Uint8List? opaqueLicense,
    String? opaqueLicenseBase64,
    StoredLicensePolicy? policy,
    DateTime? expiresAt,
    DateTime? issuedAt,
    String? serverUrl,
    Map<String, dynamic>? metadata,
    DateTime? now,
    bool persistNow = true,
  }) {
    return _run(() async {
      _ensureOpen();
      await _loadInQueue();
      final existing = _entries[id];
      if (existing == null) return null;
      final at = (now ?? _now()).toUtc();
      final merged = keys == null
          ? existing.keys
          : _mergeKeys(existing.keys, keys, replaceAll: replaceKeys);
      var nextPolicy = policy ?? existing.policy;
      if (expiresAt != null) {
        nextPolicy = nextPolicy.copyWith(expiresAt: expiresAt);
      }
      final nextOpaque = opaqueLicense != null
          ? Uint8List.fromList(opaqueLicense)
          : (opaqueLicenseBase64 != null
              ? base64Decode(opaqueLicenseBase64.trim())
              : existing.opaqueLicense);
      final nextMetadata = <String, dynamic>{
        ...existing.metadata,
        ...?metadata,
        'lastRenewedAt': at.toIso8601String(),
      };
      final updated = existing.copyWith(
        keys: merged,
        policy: nextPolicy,
        issuedAt: issuedAt ?? at,
        serverUrl: serverUrl ?? existing.serverUrl,
        metadata: nextMetadata,
        opaqueLicense: nextOpaque,
        status: storedLicenseStatusActive,
        revokedAt: null,
        revocationReason: null,
        renewalCount: existing.renewalCount + 1,
      );
      return _commitInQueue(updated, persistNow: persistNow);
    });
  }

  /// Removes expired licenses (and optionally revoked ones).
  Future<int> prune({
    DateTime? now,
    bool removeRevoked = false,
    bool persistNow = true,
  }) {
    return _run(() async {
      _ensureOpen();
      await _loadInQueue();
      final at = (now ?? _now()).toUtc();
      final ids = <String>[];
      for (final license in _entries.values) {
        if (license.isExpired(at) ||
            (removeRevoked && license.isRevoked)) {
          ids.add(license.id);
        }
      }
      for (final id in ids) {
        _entries.remove(id);
      }
      if (ids.isNotEmpty) {
        _dirty = true;
        await _persistAfterMutation(persistNow: persistNow);
      }
      return ids.length;
    });
  }

  Future<int> pruneExpired({DateTime? now, bool persistNow = true}) =>
      prune(now: now, persistNow: persistNow);

  /// Forces any pending (debounced) write to disk.
  Future<void> flush() {
    return _run(() async {
      if (_closed) return;
      await _loadInQueue();
      _debounceTimer?.cancel();
      _debounceTimer = null;
      if (_dirty) {
        await _writeNowInQueue();
      }
    });
  }

  /// Cancels a pending debounced write without touching already persisted data.
  Future<void> cancelPendingWrite() {
    return _run(() async {
      _debounceTimer?.cancel();
      _debounceTimer = null;
    });
  }

  /// Flushes (unless [flush] is false), cancels timers and closes the backend.
  Future<void> close({bool flush = true}) {
    return _run(() async {
      if (_closed) return;
      try {
        if (!_loaded) {
          try {
            await _loadInQueue();
          } on LicenseStoreBackendUnavailableException catch (e) {
            _lastError = '$e';
          } on LicenseStoreMigrationRequiredException catch (e) {
            _lastError = '$e';
          }
        }
        _debounceTimer?.cancel();
        _debounceTimer = null;
        if (flush) {
          if (_dirty) await _writeNowInQueue();
        }
      } finally {
        _closed = true;
        try {
          await backend.close();
        } catch (_) {}
      }
    });
  }

  Future<void> dispose({bool flush = true}) => close(flush: flush);
}
