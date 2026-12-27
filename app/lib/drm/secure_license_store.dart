// Platform-keystore-protected persistent DRM license store.
//
// `EncryptedLicenseFileBackend` wraps the existing atomic JSON license store
// document in an authenticated encryption envelope produced by
// [PlatformKeystore] (Android Keystore AES-GCM, iOS Keychain + CryptoKit
// AES-GCM, Windows DPAPI). The file format is:
//
//   magic (8 bytes "RBLSTORE") | format version u8 | algorithm (len u16 + utf8)
//   | alias (len u16 + utf8) | nonce (len u16 + bytes)
//   | tag/mac (len u16 + bytes) | ciphertext (len u32 + bytes)
//
// All length prefixes are big-endian. The platform encryption binds the
// ciphertext to the keystore key (and Windows DPAPI alias entropy); the header
// records the alias and algorithm needed for decryption. Writes use the same
// same-directory temp file + flush + atomic rename + POSIX 0600 pattern as the
// plaintext backend.
//
// Honest caveat: if the platform keystore is unavailable and the caller
// explicitly opts in with `allowInsecurePlaintextFallback: true`, the store
// falls back to the legacy plaintext `0600` file and exposes a warning; this is
// NOT encrypted at rest. If an encrypted file already exists and the keystore
// is unavailable, opening in plaintext fallback is refused so encrypted data is
// never quarantined/destroyed by a plaintext parser.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'platform_keystore.dart';
import 'persistent_license_store.dart';

/// Magic bytes at the start of an encrypted license store file.
const List<int> secureLicenseStoreMagic = <int>[
  0x52, 0x42, 0x4C, 0x53, 0x54, 0x4F, 0x52, 0x45, // "RBLSTORE"
];

/// Current encrypted license store envelope version.
const int secureLicenseStoreFormatVersion = 1;

const int _maxHeaderStringBytes = 512;
const int _maxNonceBytes = 1024;
const int _maxMacBytes = 1024;
const int _maxCiphertextBytes = 64 * 1024 * 1024;

/// Thrown when the platform keystore is temporarily/currently unavailable and
/// the store must not be quarantined or rewritten with plaintext.
class LicenseStoreBackendUnavailableException extends LicenseStoreException {
  final String? code;
  final bool missingPlugin;

  const LicenseStoreBackendUnavailableException(
    super.message, {
    this.code,
    this.missingPlugin = false,
  });

  @override
  String toString() =>
      'LicenseStoreBackendUnavailableException(${code ?? "UNAVAILABLE"}): '
      '$message';
}

/// Thrown when an encrypted backend finds a valid plaintext store and the
/// caller did not opt in to migration.
class LicenseStoreMigrationRequiredException extends LicenseStoreException {
  const LicenseStoreMigrationRequiredException(super.message);

  @override
  String toString() => 'LicenseStoreMigrationRequiredException: $message';
}

/// Encrypted backend format/decryption/corruption failures.
class LicenseStoreEncryptionException extends LicenseStoreException {
  final String code;
  final Object? cause;

  const LicenseStoreEncryptionException(
    this.code,
    super.message, {
    this.cause,
  });

  @override
  String toString() => 'LicenseStoreEncryptionException($code): $message';
}

/// Decrypted/encoded store envelope. Header fields: magic, version, algorithm,
/// alias, nonce, mac/tag and ciphertext.
class EncryptedLicenseEnvelope {
  final int version;
  final String algorithm;
  final String alias;
  final Uint8List nonce;
  final Uint8List mac;
  final Uint8List ciphertext;

  EncryptedLicenseEnvelope({
    this.version = secureLicenseStoreFormatVersion,
    required this.algorithm,
    required this.alias,
    required List<int> nonce,
    required List<int> mac,
    required List<int> ciphertext,
  })  : nonce = Uint8List.fromList(nonce),
        mac = Uint8List.fromList(mac),
        ciphertext = Uint8List.fromList(ciphertext);

  factory EncryptedLicenseEnvelope.fromCiphertext({
    required KeystoreCiphertext payload,
    required String alias,
  }) {
    return EncryptedLicenseEnvelope(
      algorithm: payload.algorithm,
      alias: alias,
      nonce: payload.nonce,
      mac: payload.mac,
      ciphertext: payload.ciphertext,
    );
  }

  KeystoreCiphertext toCiphertext() => KeystoreCiphertext(
        ciphertext: ciphertext,
        nonce: nonce,
        mac: mac,
        algorithm: algorithm,
      );

  /// Encodes the binary envelope. Throws [ArgumentError] on oversized fields.
  Uint8List encode() {
    final algBytes = utf8.encode(algorithm);
    final aliasBytes = utf8.encode(alias);
    if (algBytes.isEmpty || algBytes.length > _maxHeaderStringBytes) {
      throw ArgumentError('Invalid envelope algorithm length');
    }
    if (aliasBytes.isEmpty || aliasBytes.length > _maxHeaderStringBytes) {
      throw ArgumentError('Invalid envelope alias length');
    }
    if (nonce.length > _maxNonceBytes || mac.length > _maxMacBytes) {
      throw ArgumentError('Envelope nonce/mac too large');
    }
    if (ciphertext.length > _maxCiphertextBytes) {
      throw ArgumentError('Envelope ciphertext too large');
    }
    final builder = BytesBuilder(copy: false);
    builder.add(secureLicenseStoreMagic);
    builder.addByte(version);
    _addUint16(builder, algBytes.length);
    builder.add(algBytes);
    _addUint16(builder, aliasBytes.length);
    builder.add(aliasBytes);
    _addUint16(builder, nonce.length);
    builder.add(nonce);
    _addUint16(builder, mac.length);
    builder.add(mac);
    final len = ByteData(4)..setUint32(0, ciphertext.length, Endian.big);
    builder.add(len.buffer.asUint8List());
    builder.add(ciphertext);
    return builder.toBytes();
  }

  /// Decodes and strictly validates a binary envelope.
  static EncryptedLicenseEnvelope decode(List<int> bytes) {
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    var offset = 0;
    if (data.length < secureLicenseStoreMagic.length + 1) {
      throw const LicenseStoreEncryptionException(
        'corrupt_format',
        'Encrypted license store is truncated',
      );
    }
    for (var i = 0; i < secureLicenseStoreMagic.length; i++) {
      if (data[i] != secureLicenseStoreMagic[i]) {
        throw const LicenseStoreEncryptionException(
          'corrupt_format',
          'Encrypted license store magic mismatch',
        );
      }
    }
    offset = secureLicenseStoreMagic.length;
    final version = data[offset++];
    if (version != secureLicenseStoreFormatVersion) {
      throw LicenseStoreEncryptionException(
        'unsupported_version',
        'Unsupported encrypted license store format version: $version',
      );
    }

    int remaining() => data.length - offset;

    int readUint16() {
      if (remaining() < 2) {
        throw const LicenseStoreEncryptionException(
          'corrupt_format',
          'Encrypted license store header is truncated',
        );
      }
      final value = (data[offset] << 8) | data[offset + 1];
      offset += 2;
      return value;
    }

    Uint8List readField(int maxLength) {
      final length = readUint16();
      if (length > maxLength || remaining() < length) {
        throw const LicenseStoreEncryptionException(
          'corrupt_format',
          'Encrypted license store field length is invalid',
        );
      }
      final out = Uint8List.fromList(data.sublist(offset, offset + length));
      offset += length;
      return out;
    }

    final algorithmBytes = readField(_maxHeaderStringBytes);
    final aliasBytes = readField(_maxHeaderStringBytes);
    final nonce = readField(_maxNonceBytes);
    final mac = readField(_maxMacBytes);
    if (remaining() < 4) {
      throw const LicenseStoreEncryptionException(
        'corrupt_format',
        'Encrypted license store ciphertext length is truncated',
      );
    }
    final cipherLen = (data[offset] << 24) |
        (data[offset + 1] << 16) |
        (data[offset + 2] << 8) |
        data[offset + 3];
    offset += 4;
    if (cipherLen > _maxCiphertextBytes || remaining() != cipherLen) {
      throw const LicenseStoreEncryptionException(
        'corrupt_format',
        'Encrypted license store ciphertext length mismatch',
      );
    }
    final ciphertext = Uint8List.fromList(data.sublist(offset));
    final String algorithm;
    final String alias;
    try {
      algorithm = utf8.decode(algorithmBytes);
      alias = utf8.decode(aliasBytes);
    } on FormatException catch (e) {
      throw LicenseStoreEncryptionException(
        'corrupt_format',
        'Encrypted license store header is not valid UTF-8',
        cause: e,
      );
    }
    if (algorithm.trim().isEmpty) {
      throw const LicenseStoreEncryptionException(
        'corrupt_format',
        'Encrypted license store header has empty algorithm',
      );
    }
    try {
      validateKeystoreAlias(alias);
    } on ArgumentError catch (e) {
      throw LicenseStoreEncryptionException(
        'corrupt_format',
        'Encrypted license store header has invalid alias',
        cause: e,
      );
    }
    return EncryptedLicenseEnvelope(
      version: version,
      algorithm: algorithm,
      alias: alias,
      nonce: nonce,
      mac: mac,
      ciphertext: ciphertext,
    );
  }

  static void _addUint16(BytesBuilder builder, int value) {
    builder.addByte((value >> 8) & 0xff);
    builder.addByte(value & 0xff);
  }
}

/// Atomic encrypted file backend implementing [LicenseStoreBackend].
///
/// The plaintext JSON document is passed through [PlatformKeystore.encrypt]
/// for the configured alias (Option A: direct platform AEAD for the blob; keys
/// are non-exportable platform keys, not Dart-managed data keys). On POSIX the
/// resulting file has mode `0600`.
class EncryptedLicenseFileBackend implements LicenseStoreBackend {
  final String path;
  final PlatformKeystore keystore;
  final bool ownerOnlyPermissions;
  String alias;
  final int maxPlaintextBytes;

  Future<void> _tail = Future<void>.value();
  int _tempCounter = 0;
  int _randomSeed = 0;
  int readCount = 0;
  int writeCount = 0;
  int reencryptCount = 0;

  EncryptedLicenseFileBackend(
    this.path, {
    required this.keystore,
    required this.alias,
    this.ownerOnlyPermissions = true,
    this.maxPlaintextBytes = _maxCiphertextBytes,
  });

  File get _file => File(path);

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

  @override
  Future<String?> read() {
    return _serialized(() async {
      readCount++;
      final file = _file;
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) return null;
      if (bytes.length > _maxCiphertextBytes + 8192) {
        throw const LicenseStoreEncryptionException(
          'corrupt_format',
          'Encrypted license store file exceeds size cap',
        );
      }
      EncryptedLicenseEnvelope envelope;
      try {
        envelope = EncryptedLicenseEnvelope.decode(bytes);
      } on LicenseStoreEncryptionException {
        rethrow;
      } catch (e) {
        throw LicenseStoreEncryptionException(
          'corrupt_format',
          'Encrypted license store envelope is malformed: $e',
          cause: e,
        );
      }
      Uint8List plaintext;
      try {
        plaintext = await keystore.decrypt(
          envelope.alias,
          envelope.toCiphertext(),
        );
      } on KeystoreException catch (e) {
        throw _mapKeystoreError(e, decrypting: true);
      }
      if (plaintext.length > maxPlaintextBytes) {
        throw const LicenseStoreEncryptionException(
          'limit_exceeded',
          'Decrypted license store exceeds size cap',
        );
      }
      try {
        return utf8.decode(plaintext);
      } on FormatException catch (e) {
        throw LicenseStoreEncryptionException(
          'corrupt_plaintext',
          'Decrypted license store is not valid UTF-8',
          cause: e,
        );
      }
    });
  }

  @override
  Future<void> write(String data) {
    return _serialized(() async {
      final plaintext = Uint8List.fromList(utf8.encode(data));
      if (plaintext.length > maxPlaintextBytes) {
        throw LicenseStoreEncryptionException(
          'limit_exceeded',
          'License store plaintext exceeds size cap ($maxPlaintextBytes bytes)',
        );
      }
      KeystoreCiphertext encrypted;
      try {
        encrypted = await _encryptWithKeyRecovery(plaintext);
      } on KeystoreException catch (e) {
        throw _mapKeystoreError(e, decrypting: false);
      }
      final envelope = EncryptedLicenseEnvelope.fromCiphertext(
        payload: encrypted,
        alias: alias,
      );
      final encoded = envelope.encode();
      await _writeBytesAtomic(encoded);
      writeCount++;
    });
  }

  Future<KeystoreCiphertext> _encryptWithKeyRecovery(
    Uint8List plaintext,
  ) async {
    try {
      return await keystore.encrypt(alias, plaintext);
    } on KeystoreException catch (e) {
      if (!e.isKeyMissing) rethrow;
      // The platform key was removed (for example after an app data restore).
      // Generate a fresh key and encrypt the new document; existing encrypted
      // files were already quarantined/reported as undecryptable by read().
      await keystore.generateKey(alias);
      return keystore.encrypt(alias, plaintext);
    }
  }

  Future<void> _writeBytesAtomic(Uint8List bytes) async {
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
      await raf.writeFrom(bytes);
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
  }

  Future<void> _chmodOwnerOnly(String targetPath) async {
    final result = await Process.run('chmod', <String>['600', targetPath]);
    if (result.exitCode != 0) {
      throw FileSystemException(
        'Failed to set 0600 permissions on encrypted license store file '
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

  /// Re-encrypts the existing file under [newAlias] (or the same alias for a
  /// fresh nonce) without changing the license payload. Returns the alias that
  /// was previously recorded in the file header.
  Future<String?> rotateKey(String newAlias) {
    return _serialized(() async {
      final normalized = validateKeystoreAlias(newAlias);
      final file = _file;
      if (!await file.exists()) {
        await keystore.generateKey(normalized);
        final old = alias;
        alias = normalized;
        return old;
      }
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) {
        await keystore.generateKey(normalized);
        final old = alias;
        alias = normalized;
        return old;
      }
      final envelope = EncryptedLicenseEnvelope.decode(bytes);
      final oldAlias = envelope.alias;
      final Uint8List plaintext;
      try {
        plaintext = await keystore.decrypt(
          oldAlias,
          envelope.toCiphertext(),
        );
      } on KeystoreException catch (e) {
        throw _mapKeystoreError(e, decrypting: true);
      }
      KeystoreCiphertext encrypted;
      try {
        await keystore.generateKey(normalized);
        encrypted = await keystore.encrypt(normalized, plaintext);
      } on KeystoreException catch (e) {
        throw _mapKeystoreError(e, decrypting: false);
      }
      final next = EncryptedLicenseEnvelope.fromCiphertext(
        payload: encrypted,
        alias: normalized,
      );
      await _writeBytesAtomic(next.encode());
      alias = normalized;
      reencryptCount++;
      return oldAlias;
    });
  }

  /// Re-encrypts the current file with a fresh nonce using the same key.
  Future<void> reencrypt() {
    return _serialized(() async {
      final file = _file;
      if (!await file.exists()) return;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) return;
      final envelope = EncryptedLicenseEnvelope.decode(bytes);
      final Uint8List plaintext;
      try {
        plaintext = await keystore.decrypt(
          envelope.alias,
          envelope.toCiphertext(),
        );
      } on KeystoreException catch (e) {
        throw _mapKeystoreError(e, decrypting: true);
      }
      KeystoreCiphertext encrypted;
      try {
        encrypted = await _encryptWithKeyRecovery(plaintext);
      } on KeystoreException catch (e) {
        throw _mapKeystoreError(e, decrypting: false);
      }
      final next = EncryptedLicenseEnvelope.fromCiphertext(
        payload: encrypted,
        alias: alias,
      );
      await _writeBytesAtomic(next.encode());
      reencryptCount++;
    });
  }

  @override
  Future<void> close() async {
    await _tail;
  }

  LicenseStoreEncryptionException _mapKeystoreError(
    KeystoreException error, {
    required bool decrypting,
  }) {
    if (error.isUnavailable) {
      throw LicenseStoreBackendUnavailableException(
        error.message,
        code: error.code,
        missingPlugin: error.missingPlugin,
      );
    }
    if (error.isKeyMissing) {
      return LicenseStoreEncryptionException(
        'key_missing',
        'Platform keystore key is missing for license store: '
            '${error.code}: ${error.message}',
        cause: error,
      );
    }
    if (decrypting) {
      return LicenseStoreEncryptionException(
        'decrypt_failed',
        'Encrypted license store failed decryption/authentication: '
            '${error.code}: ${error.message}',
        cause: error,
      );
    }
    return LicenseStoreEncryptionException(
      'encrypt_failed',
      'Encrypted license store encryption failed: '
          '${error.code}: ${error.message}',
      cause: error,
    );
  }
}

enum _FileState { missingOrEmpty, encrypted, plaintextJson, other }

Future<_FileState> _inspectFileState(String path) async {
  final file = File(path);
  if (!await file.exists()) return _FileState.missingOrEmpty;
  final bytes = await file.readAsBytes();
  if (bytes.isEmpty) return _FileState.missingOrEmpty;
  if (bytes.length >= secureLicenseStoreMagic.length) {
    var matches = true;
    for (var i = 0; i < secureLicenseStoreMagic.length; i++) {
      if (bytes[i] != secureLicenseStoreMagic[i]) {
        matches = false;
        break;
      }
    }
    if (matches) return _FileState.encrypted;
  }
  try {
    final text = utf8.decode(bytes);
    final decoded = jsonDecode(text);
    if (decoded is Map && decoded['licenses'] is List) {
      return _FileState.plaintextJson;
    }
  } catch (_) {}
  return _FileState.other;
}

void _validatePlaintextLicenseDocument(String text) {
  final decoded = jsonDecode(text);
  if (decoded is! Map) {
    throw const LicenseStoreEncryptionException(
      'migration_failed',
      'Plaintext license store root is not a JSON object',
    );
  }
  final version = decoded['schemaVersion'] ?? decoded['schema_version'];
  if (version != null &&
      (version is! num || version.toInt() != persistentLicenseSchemaVersion)) {
    throw LicenseStoreEncryptionException(
      'migration_failed',
      'Unsupported plaintext license store schemaVersion: $version',
    );
  }
  final rawLicenses = decoded['licenses'];
  if (rawLicenses is! List) {
    throw const LicenseStoreEncryptionException(
      'migration_failed',
      'Plaintext license store is missing licenses list',
    );
  }
  for (final item in rawLicenses) {
    if (item is! Map) {
      throw const LicenseStoreEncryptionException(
        'migration_failed',
        'Plaintext license store entry is not an object',
      );
    }
    final license = StoredLicense.fromJson(Map<String, dynamic>.from(item));
    if (license.id.trim().isEmpty) {
      throw const LicenseStoreEncryptionException(
        'migration_failed',
        'Plaintext license store entry has empty id',
      );
    }
  }
}

class _ResolvedBackend {
  final LicenseStoreBackend backend;
  final KeystoreAvailability availability;
  final bool encryptionActive;
  final String? warning;
  final bool migratedFromPlaintext;

  const _ResolvedBackend({
    required this.backend,
    required this.availability,
    required this.encryptionActive,
    required this.warning,
    required this.migratedFromPlaintext,
  });
}

Future<_ResolvedBackend> _resolveBackend({
  required String path,
  required PlatformKeystore keystore,
  required String alias,
  required bool allowInsecurePlaintextFallback,
  required bool migratePlaintext,
}) async {
  final normalizedAlias = validateKeystoreAlias(alias);
  final availability = await keystore.isAvailable();
  if (availability.available) {
    try {
      await keystore.generateKey(normalizedAlias);
    } on KeystoreException catch (e) {
      // Key setup failure means the keystore is not usable for this store;
      // route through the honest unavailable/fallback path instead of letting
      // the store misclassify it as a corrupt file.
      return _resolveUnavailable(
        path: path,
        availability: KeystoreAvailability.unavailable(
          platform: availability.platform,
          reason: e.message,
          code: e.code,
          missingPlugin: e.missingPlugin,
        ),
        allowInsecurePlaintextFallback: allowInsecurePlaintextFallback,
      );
    }

    final state = await _inspectFileState(path);
    var migrated = false;
    if (state == _FileState.plaintextJson) {
      if (!migratePlaintext) {
        throw const LicenseStoreMigrationRequiredException(
          'Plaintext license store found at path; reopen with '
          'migratePlaintext: true to encrypt it in place',
        );
      }
      final plaintextText = await File(path).readAsString();
      _validatePlaintextLicenseDocument(plaintextText);
      final encryptedBackend = EncryptedLicenseFileBackend(
        path,
        keystore: keystore,
        alias: normalizedAlias,
      );
      try {
        await encryptedBackend.write(plaintextText);
      } catch (e) {
        throw LicenseStoreEncryptionException(
          'migration_failed',
          'Failed to encrypt plaintext license store during migration: $e',
          cause: e,
        );
      }
      migrated = true;
      return _ResolvedBackend(
        backend: encryptedBackend,
        availability: availability,
        encryptionActive: true,
        warning: null,
        migratedFromPlaintext: migrated,
      );
    }
    return _ResolvedBackend(
      backend: EncryptedLicenseFileBackend(
        path,
        keystore: keystore,
        alias: normalizedAlias,
      ),
      availability: availability,
      encryptionActive: true,
      warning: null,
      migratedFromPlaintext: false,
    );
  }
  return _resolveUnavailable(
    path: path,
    availability: availability,
    allowInsecurePlaintextFallback: allowInsecurePlaintextFallback,
  );
}

Future<_ResolvedBackend> _resolveUnavailable({
  required String path,
  required KeystoreAvailability availability,
  required bool allowInsecurePlaintextFallback,
}) async {
  final state = await _inspectFileState(path);
  if (state == _FileState.encrypted) {
    throw LicenseStoreBackendUnavailableException(
      'Platform keystore unavailable (${availability.reason ?? availability.code}) '
      'but an encrypted license store exists; refusing plaintext fallback',
      code: availability.code,
      missingPlugin: availability.missingPlugin,
    );
  }
  if (!allowInsecurePlaintextFallback) {
    throw KeystoreUnavailableException.fromAvailability(availability);
  }
  final warning = 'Platform keystore unavailable '
      '(${availability.reason ?? availability.code ?? "unavailable"}); '
      'falling back to 0600 PLAINTEXT license store - NOT encrypted at rest '
      'and not hardware-backed.';
  return _ResolvedBackend(
    backend: FileLicenseStoreBackend(path),
    availability: availability,
    encryptionActive: false,
    warning: warning,
    migratedFromPlaintext: false,
  );
}

/// Lazy backend used by `PersistentLicenseStore.file(..., secure: true)`.
///
/// The keystore probe runs on the first read/write because Dart constructors
/// cannot await platform channels. After resolution, [encryptionActive] and
/// [warning] expose honest security status (for example plaintext fallback).
class LazySecureLicenseBackend implements LicenseStoreBackend {
  final String path;
  final PlatformKeystore keystore;
  final String alias;
  final bool allowInsecurePlaintextFallback;
  final bool migratePlaintext;

  LicenseStoreBackend? _delegate;
  Future<LicenseStoreBackend>? _pending;
  KeystoreAvailability? _availability;
  bool _encryptionActive = false;
  bool _migratedFromPlaintext = false;
  bool _resolved = false;
  String? _warning;

  LazySecureLicenseBackend({
    required this.path,
    PlatformKeystore? keystore,
    this.alias = defaultLicenseStoreKeyAlias,
    this.allowInsecurePlaintextFallback = false,
    this.migratePlaintext = false,
  }) : keystore = keystore ?? PlatformKeystore();

  KeystoreAvailability? get availability => _availability;
  bool get encryptionActive => _encryptionActive;
  bool get migratedFromPlaintext => _migratedFromPlaintext;
  bool get resolved => _resolved;
  String? get warning => _warning;
  LicenseStoreBackend? get delegate => _delegate;

  Future<LicenseStoreBackend> _ensureDelegate() {
    final existing = _delegate;
    if (existing != null) return Future<LicenseStoreBackend>.value(existing);
    final pending = _pending;
    if (pending != null) return pending;
    final future = _resolve();
    _pending = future;
    return future;
  }

  Future<LicenseStoreBackend> _resolve() async {
    try {
      final resolved = await _resolveBackend(
        path: path,
        keystore: keystore,
        alias: alias,
        allowInsecurePlaintextFallback: allowInsecurePlaintextFallback,
        migratePlaintext: migratePlaintext,
      );
      _delegate = resolved.backend;
      _availability = resolved.availability;
      _encryptionActive = resolved.encryptionActive;
      _warning = resolved.warning;
      _migratedFromPlaintext = resolved.migratedFromPlaintext;
      _resolved = true;
      return resolved.backend;
    } on KeystoreException catch (e) {
      if (e is KeystoreUnavailableException) {
        throw LicenseStoreBackendUnavailableException(
          e.message,
          code: e.code,
          missingPlugin: e.missingPlugin,
        );
      }
      rethrow;
    }
  }

  @override
  Future<String?> read() async {
    final backend = await _ensureDelegate();
    return backend.read();
  }

  @override
  Future<void> write(String data) async {
    final backend = await _ensureDelegate();
    return backend.write(data);
  }

  @override
  Future<void> delete() async {
    final backend = await _ensureDelegate();
    return backend.delete();
  }

  @override
  Future<String?> quarantine({String? reason}) async {
    final backend = await _ensureDelegate();
    return backend.quarantine(reason: reason);
  }

  @override
  Future<void> close() async {
    final backend = _delegate;
    if (backend != null) await backend.close();
  }
}

/// A [PersistentLicenseStore] paired with its platform keystore status and
/// rotation/migration helpers.
class SecureLicenseStore {
  final PersistentLicenseStore store;
  final String path;
  final PlatformKeystore keystore;
  final KeystoreAvailability availability;
  final bool encryptionActive;
  final String? warning;
  final bool migratedFromPlaintext;
  String _alias;
  String? _lastKeyDeleteError;
  String? _lastWarning;

  SecureLicenseStore._({
    required this.store,
    required this.path,
    required this.keystore,
    required this.availability,
    required this.encryptionActive,
    required this.warning,
    required this.migratedFromPlaintext,
    required String alias,
  })  : _alias = alias,
        _lastWarning = warning;

  /// Resolves the keystore, optionally migrates a plaintext store in place,
  /// and returns a secure store. Does not load the store until [init] (or any
  /// store operation) is called.
  static Future<SecureLicenseStore> open({
    required String path,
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
  }) async {
    final ks = keystore ?? PlatformKeystore();
    final resolved = await _resolveBackend(
      path: path,
      keystore: ks,
      alias: alias,
      allowInsecurePlaintextFallback: allowInsecurePlaintextFallback,
      migratePlaintext: migratePlaintext,
    );
    final store = PersistentLicenseStore(
      backend: resolved.backend,
      writeDebounce: writeDebounce,
      maxEntries: maxEntries,
      maxTotalBytes: maxTotalBytes,
      maxOpaqueLicenseBytes: maxOpaqueLicenseBytes,
      maxKeysPerLicense: maxKeysPerLicense,
      clock: clock,
    );
    return SecureLicenseStore._(
      store: store,
      path: path,
      keystore: ks,
      availability: resolved.availability,
      encryptionActive: resolved.encryptionActive,
      warning: resolved.warning,
      migratedFromPlaintext: resolved.migratedFromPlaintext,
      alias: alias,
    );
  }

  Future<void> init() => store.init();
  Future<void> close({bool flush = true}) => store.close(flush: flush);
  Future<void> dispose({bool flush = true}) => store.dispose(flush: flush);

  String get alias => _alias;
  String? get lastKeyDeleteError => _lastKeyDeleteError;
  String? get lastWarning => _lastWarning;
  EncryptedLicenseFileBackend? get encryptedBackend =>
      store.backend is EncryptedLicenseFileBackend
          ? store.backend as EncryptedLicenseFileBackend
          : null;

  /// Rotates the store encryption key to [newAlias] (generating the new key
  /// first if needed), re-encrypting the current file with a fresh nonce.
  /// With [deleteOldKey] the previous keystore alias is deleted only after the
  /// re-encrypted file has been atomically written.
  Future<void> rotateKey({
    required String newAlias,
    bool deleteOldKey = false,
  }) async {
    final backend = encryptedBackend;
    if (!encryptionActive || backend == null) {
      throw const LicenseStoreException(
        'Cannot rotate key: secure encryption is not active for this store',
      );
    }
    final normalized = validateKeystoreAlias(newAlias);
    await store.flush();
    final oldAlias = await backend.rotateKey(normalized);
    _alias = normalized;
    if (deleteOldKey && oldAlias != null && oldAlias != normalized) {
      try {
        await keystore.deleteKey(oldAlias);
        _lastKeyDeleteError = null;
      } on KeystoreException catch (e) {
        _lastKeyDeleteError = '$e';
        _lastWarning = 'Rotated key to "$normalized" but failed to delete old '
            'key alias "$oldAlias": ${e.code}: ${e.message}';
      }
    }
  }

  /// Re-encrypts the existing file with a fresh nonce under the current alias.
  Future<void> reencrypt() async {
    final backend = encryptedBackend;
    if (!encryptionActive || backend == null) {
      throw const LicenseStoreException(
        'Cannot re-encrypt: secure encryption is not active for this store',
      );
    }
    await store.flush();
    await backend.reencrypt();
  }
}
