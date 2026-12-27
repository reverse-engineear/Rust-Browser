// Persistent-license helpers for the FairPlay and PlayReady protocol codecs.
//
// These adapters bridge the protocol-level results (`FairPlayCkcUnwrapResult`,
// `FairPlayKeyExchange`, `PlayReadyLicenseResult`, `PlayReadySoapResponse`) to
// [PersistentLicenseStore] records under the canonical EME key systems
// `com.apple.fps` and `com.microsoft.playready`.

import 'dart:convert';
import 'dart:typed_data';

import '../engine/engine.dart' show DrmKey;
import 'fairplay_binary.dart';
import 'persistent_license_store.dart';
import 'playready_soap.dart';

const String kFairPlayPersistentKeySystem = 'com.apple.fps';
const String kPlayReadyPersistentKeySystem = 'com.microsoft.playready';

String _normHex(Object? value) {
  if (value == null) return '';
  if (value is Uint8List) return normalizeStoredLicenseHex(value);
  if (value is List<int>) return normalizeStoredLicenseHex(value);
  return normalizeStoredLicenseHex(value);
}

StoredKey storedKeyFromDrmKey(DrmKey key, {String iv = ''}) => StoredKey(
      kid: _normHex(key.kid),
      key: _normHex(key.key),
      iv: _normHex(iv),
      type: key.type.trim().isEmpty ? 'CONTENT' : key.type.toUpperCase(),
    );

List<StoredKey> storedKeysFromDrmKeys(Iterable<DrmKey> keys) {
  final byId = <String, StoredKey>{};
  final order = <String>[];
  for (final key in keys) {
    final stored = storedKeyFromDrmKey(key);
    if (stored.key.isEmpty) continue;
    final id = '${stored.kid}:${stored.type}';
    if (!byId.containsKey(id)) order.add(id);
    byId[id] = stored;
  }
  return List<StoredKey>.unmodifiable(
    order.map((id) => byId[id]!).toList(growable: false),
  );
}

List<DrmKey> drmKeysFromStoredLicense(StoredLicense license) {
  final out = <DrmKey>[];
  for (final key in license.keys) {
    if (key.key.isEmpty) continue;
    out.add(DrmKey(
      kid: key.kid,
      key: key.key,
      type: key.type.isEmpty ? 'CONTENT' : key.type,
    ));
  }
  return List<DrmKey>.unmodifiable(out);
}

/// Stores/reloads FairPlay CKC-derived content keys.
class FairPlayPersistentLicenseAdapter {
  final PersistentLicenseStore store;
  final String keySystem;
  final String defaultServerUrl;
  final String? defaultOrigin;

  const FairPlayPersistentLicenseAdapter(
    this.store, {
    this.keySystem = kFairPlayPersistentKeySystem,
    this.defaultServerUrl = '',
    this.defaultOrigin,
  });

  String _licenseId(String sessionId, String kid) {
    final s = sessionId.trim().isNotEmpty
        ? sessionId.trim()
        : (kid.trim().isNotEmpty ? kid.trim() : 'fairplay');
    return '$keySystem::$s';
  }

  /// Persists an unwrapped CKC result (content key + content IV + metadata).
  Future<StoredLicense> storeCkcResult(
    FairPlayCkcUnwrapResult result, {
    required String sessionId,
    String? assetId,
    String? serverUrl,
    String? origin,
    DateTime? issuedAt,
    DateTime? expiresAt,
    StoredLicensePolicy? policy,
    Uint8List? ckcBytes,
    String? keySetId,
    Map<String, dynamic>? metadata,
  }) {
    final kid = _normHex(result.key.kid);
    final storedKey = StoredKey(
      kid: kid,
      key: _normHex(result.key.key),
      iv: _normHex(result.contentIv),
      type: result.key.type.trim().isEmpty
          ? 'CONTENT'
          : result.key.type.toUpperCase(),
    );
    final meta = result.metadata;
    return store.save(StoredLicense(
      id: _licenseId(sessionId, kid),
      keySystem: keySystem,
      sessionId: sessionId,
      keySetId: keySetId,
      serverUrl: (serverUrl ?? defaultServerUrl).trim(),
      origin: origin ?? defaultOrigin,
      licenseType: StoredLicense.licenseTypePersistent,
      keys: <StoredKey>[storedKey],
      policy: policy ?? StoredLicensePolicy(expiresAt: expiresAt),
      issuedAt: issuedAt ?? DateTime.now().toUtc(),
      opaqueLicense: ckcBytes,
      metadata: <String, dynamic>{
        'format': 'fairplay-ckc',
        if (assetId != null) 'assetId': assetId,
        if (result.key.kid.isNotEmpty) 'keyId': result.key.kid.toLowerCase(),
        'hasEncryptedCk': meta.hasEncryptedCk,
        'hasExtendedCk': meta.hasExtendedCk,
        'hasR1': meta.hasR1,
        'hasOfflineKey': meta.offlineKey != null,
        if (meta.duration != null)
          'durationHex': normalizeStoredLicenseHex(meta.duration),
        if (meta.hdcp != null) 'hdcpHex': normalizeStoredLicenseHex(meta.hdcp),
        if (meta.securityLevelRequired != null)
          'securityLevelRequiredHex':
              normalizeStoredLicenseHex(meta.securityLevelRequired),
        if (ckcBytes != null) 'ckcLength': ckcBytes.length,
        ...?metadata,
      },
    ));
  }

  /// Persists the result of a completed [FairPlayKeyExchange].
  Future<StoredLicense> storeExchangeResult(
    FairPlayKeyExchange exchange, {
    required String sessionId,
    String? assetId,
    String? serverUrl,
    String? origin,
    DateTime? issuedAt,
    DateTime? expiresAt,
    StoredLicensePolicy? policy,
    String? keySetId,
    Map<String, dynamic>? metadata,
  }) {
    final keys = storedKeysFromDrmKeys(exchange.keys);
    final resolvedAssetId = assetId ?? exchange.keyRequest.assetId;
    final ckc = exchange.ckcBytes;
    return store.save(StoredLicense(
      id: _licenseId(sessionId, keys.isNotEmpty ? keys.first.kid : ''),
      keySystem: keySystem,
      sessionId: sessionId,
      keySetId: keySetId,
      serverUrl: (serverUrl ?? defaultServerUrl).trim(),
      origin: origin ?? defaultOrigin,
      licenseType: StoredLicense.licenseTypePersistent,
      keys: keys,
      policy: policy ?? StoredLicensePolicy(expiresAt: expiresAt),
      issuedAt: issuedAt ?? DateTime.now().toUtc(),
      opaqueLicense: ckc,
      metadata: <String, dynamic>{
        'format': 'fairplay-ckc',
        if (resolvedAssetId != null) 'assetId': resolvedAssetId,
        if (exchange.keyRequest.keyId != null)
          'keyId': exchange.keyRequest.keyId!.toLowerCase(),
        'state': exchange.state.name,
        if (ckc != null) 'ckcLength': ckc.length,
        if (exchange.ckcMessage != null) 'ckcVersion': exchange.ckcMessage!.version,
        ...?metadata,
      },
    ));
  }

  Future<List<DrmKey>> reloadKeys({
    String? sessionId,
    String? kid,
    String? assetId,
    String? origin,
    bool allowExpired = false,
    DateTime? now,
  }) async {
    StoredLicense? license;
    if (sessionId != null && sessionId.trim().isNotEmpty) {
      license = await store.findBySession(
        keySystem: keySystem,
        sessionId: sessionId,
        origin: origin,
        usableOnly: !allowExpired,
        now: now,
      );
    }
    if (license == null && assetId != null && assetId.isNotEmpty) {
      final candidates = await store.list(
        keySystem: keySystem,
        origin: origin,
        usable: allowExpired ? null : true,
        includeExpired: allowExpired,
        now: now,
      );
      for (final candidate in candidates) {
        if (candidate.metadata['assetId']?.toString() == assetId) {
          license = candidate;
          break;
        }
      }
    }
    if (license == null && kid != null && kid.isNotEmpty) {
      final normalized = _normHex(kid);
      final candidates = await store.list(
        keySystem: keySystem,
        origin: origin,
        usable: allowExpired ? null : true,
        includeExpired: allowExpired,
        now: now,
      );
      for (final candidate in candidates) {
        if (candidate.keyIds.contains(normalized)) {
          license = candidate;
          break;
        }
      }
    }
    if (license == null) return const <DrmKey>[];
    return drmKeysFromStoredLicense(license);
  }

  Future<StoredLicense?> find({
    required String sessionId,
    String? origin,
    bool usableOnly = true,
    DateTime? now,
  }) =>
      store.findBySession(
        keySystem: keySystem,
        sessionId: sessionId,
        origin: origin,
        usableOnly: usableOnly,
        now: now,
      );
}

/// Stores/reloads PlayReady SOAP license clear keys and metadata.
class PlayReadyPersistentLicenseAdapter {
  final PersistentLicenseStore store;
  final String keySystem;
  final String defaultServerUrl;
  final String? defaultOrigin;

  const PlayReadyPersistentLicenseAdapter(
    this.store, {
    this.keySystem = kPlayReadyPersistentKeySystem,
    this.defaultServerUrl = '',
    this.defaultOrigin,
  });

  String _licenseId(String sessionId, String kid) {
    final s = sessionId.trim().isNotEmpty
        ? sessionId.trim()
        : (kid.trim().isNotEmpty ? kid.trim() : 'playready');
    return '$keySystem::$s';
  }

  /// Persists a [PlayReadyLicenseResult] (for example from
  /// `PlayReadyLicenseClient.acquireLicense`).
  Future<StoredLicense> storeLicenseResult(
    PlayReadyLicenseResult result, {
    required String sessionId,
    String? serverUrl,
    String? origin,
    DateTime? issuedAt,
    DateTime? expiresAt,
    StoredLicensePolicy? policy,
    String? keySetId,
    Map<String, dynamic>? metadata,
    bool includeRawResponseXml = false,
  }) {
    final keys = storedKeysFromDrmKeys(result.keys);
    final firstKid = keys.isNotEmpty
        ? keys.first.kid
        : (result.keyIds.isNotEmpty ? _normHex(result.keyIds.first) : '');
    final effectiveExpiresAt = expiresAt ?? result.expiration;
    Uint8List? opaque;
    if (result.licenseBlobs.isNotEmpty) {
      opaque = Uint8List.fromList(result.licenseBlobs.first);
    } else if (result.rawResponseXml != null &&
        result.rawResponseXml!.trim().isNotEmpty) {
      opaque = Uint8List.fromList(utf8.encode(result.rawResponseXml!));
    }
    return store.save(StoredLicense(
      id: _licenseId(sessionId, firstKid),
      keySystem: keySystem,
      sessionId: sessionId,
      keySetId: keySetId,
      serverUrl: (serverUrl ?? defaultServerUrl).trim(),
      origin: origin ?? defaultOrigin,
      licenseType: StoredLicense.licenseTypePersistent,
      keys: keys,
      policy: policy ?? StoredLicensePolicy(expiresAt: effectiveExpiresAt),
      issuedAt: issuedAt ?? DateTime.now().toUtc(),
      opaqueLicense: opaque,
      metadata: <String, dynamic>{
        'format': 'playready-soap',
        'keyIds': result.keyIds.map(_normHex).where((k) => k.isNotEmpty).toList(),
        'sealedCdmDetected': result.sealedCdmDetected,
        'licenseBlobCount': result.licenseBlobs.length,
        if (result.transactionId != null)
          'transactionId': result.transactionId,
        if (result.licenseNonce != null) 'licenseNonce': result.licenseNonce,
        if (result.responseId != null) 'responseId': result.responseId,
        if (result.customData != null) 'customData': result.customData,
        if (result.httpStatus != null) 'httpStatus': result.httpStatus,
        if (includeRawResponseXml && result.rawResponseXml != null)
          'rawResponseXml': result.rawResponseXml,
        if (result.rawResponseXml != null)
          'rawResponseXmlLength': result.rawResponseXml!.length,
        ...?metadata,
      },
    ));
  }

  /// Parses a PlayReady SOAP response's clear-key license blobs and stores
  /// the resulting keys/metadata.
  Future<StoredLicense> storeSoapResponse(
    PlayReadySoapResponse response, {
    required String sessionId,
    String? serverUrl,
    String? origin,
    DateTime? issuedAt,
    DateTime? expiresAt,
    StoredLicensePolicy? policy,
    String? keySetId,
    Map<String, dynamic>? metadata,
  }) {
    final keys = <DrmKey>[];
    final keyIds = <String>[];
    DateTime? expiration = response.expiration;
    String? customData = response.customData;
    var sealed = false;
    final seen = <String>{};
    for (final blob in response.licenseBlobs) {
      final parsed = parsePlayReadyLicenseBlob(blob);
      sealed = sealed || parsed.sealedCdm;
      for (final key in parsed.keys) {
        final sig = '${_normHex(key.kid)}:${_normHex(key.key)}:${key.type}';
        if (!seen.add(sig)) continue;
        keys.add(key);
        final kid = _normHex(key.kid);
        if (kid.isNotEmpty && !keyIds.contains(kid)) keyIds.add(kid);
      }
      for (final kid in parsed.keyIds) {
        final normalized = _normHex(kid);
        if (normalized.isNotEmpty && !keyIds.contains(normalized)) {
          keyIds.add(normalized);
        }
      }
      if (parsed.expiration != null &&
          (expiration == null || parsed.expiration!.isBefore(expiration))) {
        expiration = parsed.expiration;
      }
      customData ??= parsed.customData;
    }
    final result = PlayReadyLicenseResult(
      keys: keys,
      keyIds: keyIds,
      expiration: expiration,
      customData: customData,
      transactionId: response.transactionId,
      licenseNonce: response.licenseNonce,
      responseId: response.responseId,
      sealedCdmDetected: sealed,
      licenseBlobs: response.licenseBlobs,
      rawResponseXml: response.rawXml,
    );
    return storeLicenseResult(
      result,
      sessionId: sessionId,
      serverUrl: serverUrl,
      origin: origin,
      issuedAt: issuedAt,
      expiresAt: expiresAt,
      policy: policy,
      keySetId: keySetId,
      metadata: metadata,
    );
  }

  Future<List<DrmKey>> reloadKeys({
    String? sessionId,
    String? kid,
    String? origin,
    bool allowExpired = false,
    DateTime? now,
  }) async {
    StoredLicense? license;
    if (sessionId != null && sessionId.trim().isNotEmpty) {
      license = await store.findBySession(
        keySystem: keySystem,
        sessionId: sessionId,
        origin: origin,
        usableOnly: !allowExpired,
        now: now,
      );
    }
    if (license == null && kid != null && kid.isNotEmpty) {
      final normalized = _normHex(kid);
      final candidates = await store.list(
        keySystem: keySystem,
        origin: origin,
        usable: allowExpired ? null : true,
        includeExpired: allowExpired,
        now: now,
      );
      for (final candidate in candidates) {
        if (candidate.keyIds.contains(normalized)) {
          license = candidate;
          break;
        }
      }
    }
    if (license == null) return const <DrmKey>[];
    return drmKeysFromStoredLicense(license);
  }

  Future<StoredLicense?> find({
    required String sessionId,
    String? origin,
    bool usableOnly = true,
    DateTime? now,
  }) =>
      store.findBySession(
        keySystem: keySystem,
        sessionId: sessionId,
        origin: origin,
        usableOnly: usableOnly,
        now: now,
      );
}
