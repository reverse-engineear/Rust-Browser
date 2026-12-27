// Dart client for the native platform keystore MethodChannel
// (`rust_browser/keystore`, protocol version 1).
//
// Native backends:
//   * Android: `KeystorePlugin.kt` (AndroidKeyStore AES-256/GCM, non-exportable
//     keys, randomized IV per encryption).
//   * iOS: `KeystorePlugin.swift` (Keychain-stored 256-bit key with
//     `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` + CryptoKit AES-GCM).
//   * Windows: `keystore_plugin.cpp` (DPAPI user-scope encryption with the
//     alias as optional entropy).
//   * Linux/other: no native plugin is registered; calls normalize to an
//     honest `available: false` / `MissingPluginException` result so callers
//     can choose an explicit plaintext fallback or refuse to persist.
//
// The Dart layer normalizes byte arguments/responses across platforms (raw
// byte lists, `Uint8List`, `ByteData`, base64 and hex strings) and never logs
// plaintext or key material.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';

const String platformKeystoreChannelName = 'rust_browser/keystore';
const int platformKeystoreProtocolVersion = 1;

/// Default alias used for the persistent DRM license store key.
const String defaultLicenseStoreKeyAlias = 'rust_browser.drm.license_store.v1';

/// Default algorithm label written into encrypted store headers when a native
/// backend does not report its own algorithm name.
const String defaultPlatformKeystoreAlgorithm = 'AES-256-GCM';

final RegExp _aliasPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$');

/// Validates a keystore alias. Throws [ArgumentError] when invalid.
String validateKeystoreAlias(String alias) {
  final value = alias.trim();
  if (!_aliasPattern.hasMatch(value)) {
    throw ArgumentError.value(
      alias,
      'alias',
      'Keystore alias must be 1-128 chars of [A-Za-z0-9._:-]',
    );
  }
  return value;
}

/// Base class for keystore failures with stable error codes.
class KeystoreException implements Exception {
  final String code;
  final String message;
  final Object? details;
  final bool missingPlugin;

  const KeystoreException(
    this.code,
    this.message, {
    this.details,
    this.missingPlugin = false,
  });

  bool get isUnavailable =>
      missingPlugin ||
      code == 'MISSING_PLUGIN' ||
      code == 'KEYSTORE_UNAVAILABLE' ||
      code == 'UNSUPPORTED';

  bool get isKeyMissing =>
      code == 'KEY_NOT_FOUND' || code == 'NO_KEY' || code == 'KEY_MISSING';

  bool get isAuthFailure =>
      code == 'AUTH_FAILED' ||
      code == 'BAD_TAG' ||
      code == 'DECRYPT_FAILED' ||
      code == 'INVALID_CIPHERTEXT';

  @override
  String toString() => 'KeystoreException($code): $message';
}

/// Thrown when a keystore operation requires an available platform plugin but
/// the plugin is missing or the platform keystore is unavailable.
class KeystoreUnavailableException extends KeystoreException {
  const KeystoreUnavailableException(
    super.code,
    super.message, {
    super.details,
    super.missingPlugin = false,
  });

  factory KeystoreUnavailableException.fromAvailability(
    KeystoreAvailability availability,
  ) {
    return KeystoreUnavailableException(
      availability.code ?? 'KEYSTORE_UNAVAILABLE',
      availability.reason ?? 'Platform keystore is unavailable',
      missingPlugin: availability.missingPlugin,
    );
  }
}

/// Result of `isAvailable` / availability portion of `getInfo`.
class KeystoreAvailability {
  final bool available;
  final String platform;
  final String backend;
  final String? reason;
  final String? code;
  final bool missingPlugin;
  final bool hardwareBacked;
  final bool secureEnclave;
  final String algorithm;
  final String? keyProtection;

  const KeystoreAvailability({
    required this.available,
    required this.platform,
    required this.backend,
    this.reason,
    this.code,
    this.missingPlugin = false,
    this.hardwareBacked = false,
    this.secureEnclave = false,
    this.algorithm = defaultPlatformKeystoreAlgorithm,
    this.keyProtection,
  });

  factory KeystoreAvailability.fromMap(Map<String, dynamic> map) {
    final available = _readBool(map, const ['available', 'isAvailable', 'ok']);
    return KeystoreAvailability(
      available: available ?? false,
      platform: (map['platform'] ?? 'unknown').toString(),
      backend: (map['backend'] ?? 'unavailable').toString(),
      reason: map['reason']?.toString(),
      code: map['code']?.toString(),
      missingPlugin: map['missingPlugin'] == true,
      hardwareBacked: map['hardwareBacked'] == true,
      secureEnclave: map['secureEnclave'] == true,
      algorithm:
          (map['algorithm'] ?? map['alg'] ?? defaultPlatformKeystoreAlgorithm)
              .toString(),
      keyProtection: map['keyProtection']?.toString(),
    );
  }

  factory KeystoreAvailability.unavailable({
    String? platform,
    String? reason,
    String? code,
    bool missingPlugin = false,
  }) {
    return KeystoreAvailability(
      available: false,
      platform: platform ?? Platform.operatingSystem,
      backend: 'unavailable',
      reason: reason ?? 'Platform keystore unavailable',
      code: code ?? (missingPlugin ? 'MISSING_PLUGIN' : 'KEYSTORE_UNAVAILABLE'),
      missingPlugin: missingPlugin,
    );
  }

  Map<String, dynamic> toMap() => <String, dynamic>{
        'available': available,
        'platform': platform,
        'backend': backend,
        if (reason != null) 'reason': reason,
        if (code != null) 'code': code,
        'missingPlugin': missingPlugin,
        'hardwareBacked': hardwareBacked,
        'secureEnclave': secureEnclave,
        'algorithm': algorithm,
        if (keyProtection != null) 'keyProtection': keyProtection,
      };

  @override
  String toString() => 'KeystoreAvailability(available=$available, '
      'platform=$platform, backend=$backend, reason=$reason)';
}

/// Result of `getInfo`.
class KeystoreInfo {
  final KeystoreAvailability availability;
  final String? alias;
  final bool? aliasExists;
  final String? algorithm;
  final String? keyProtection;
  final Map<String, dynamic> extra;

  const KeystoreInfo({
    required this.availability,
    this.alias,
    this.aliasExists,
    this.algorithm,
    this.keyProtection,
    this.extra = const <String, dynamic>{},
  });

  bool get available => availability.available;

  @override
  String toString() => 'KeystoreInfo(available=$available, alias=$alias, '
      'aliasExists=$aliasExists, algorithm=$algorithm)';
}

/// Ciphertext, nonce and authentication tag returned by `encrypt`.
class KeystoreCiphertext {
  final Uint8List ciphertext;
  final Uint8List nonce;
  final Uint8List mac;
  final String algorithm;

  KeystoreCiphertext({
    required List<int> ciphertext,
    required List<int> nonce,
    required List<int> mac,
    this.algorithm = defaultPlatformKeystoreAlgorithm,
  })  : ciphertext = Uint8List.fromList(ciphertext),
        nonce = Uint8List.fromList(nonce),
        mac = Uint8List.fromList(mac);

  factory KeystoreCiphertext.fromMap(Map<String, dynamic> map) {
    final ciphertext = _readBytesField(map, const [
      'ciphertextBytes',
      'ciphertextBase64',
      'ciphertext',
      'data',
    ]);
    final nonce = _readBytesField(map, const [
      'nonceBytes',
      'nonceBase64',
      'nonce',
      'ivBytes',
      'ivBase64',
      'iv',
    ]);
    final mac = _readBytesField(map, const [
      'macBytes',
      'macBase64',
      'mac',
      'tagBytes',
      'tagBase64',
      'tag',
      'authTagBytes',
      'authTagBase64',
      'authTag',
    ]);
    if (ciphertext == null || nonce == null || mac == null) {
      throw const KeystoreException(
        'INVALID_RESPONSE',
        'Keystore encrypt response is missing ciphertext, nonce or mac',
      );
    }
    final algorithm = _readString(map, const ['algorithm', 'alg']) ??
        defaultPlatformKeystoreAlgorithm;
    return KeystoreCiphertext(
      ciphertext: ciphertext,
      nonce: nonce,
      mac: mac,
      algorithm: algorithm,
    );
  }

  Map<String, dynamic> toMap() => <String, dynamic>{
        'ciphertextBase64': base64Encode(ciphertext),
        'nonceBase64': base64Encode(nonce),
        'macBase64': base64Encode(mac),
        'algorithm': algorithm,
      };

  @override
  String toString() => 'KeystoreCiphertext(ciphertext=${ciphertext.length}B, '
      'nonce=${nonce.length}B, mac=${mac.length}B, algorithm=$algorithm)';
}

/// Dart client for the `rust_browser/keystore` MethodChannel protocol v1.
class PlatformKeystore {
  static const MethodChannel defaultChannel =
      MethodChannel(platformKeystoreChannelName);

  final MethodChannel channel;

  PlatformKeystore({MethodChannel? channel})
      : channel = channel ?? defaultChannel;

  Future<KeystoreAvailability> isAvailable() async {
    try {
      final raw = await channel.invokeMethod<Object?>(
        'isAvailable',
        <String, dynamic>{'protocolVersion': platformKeystoreProtocolVersion},
      );
      if (raw == null) {
        return KeystoreAvailability.unavailable(
          reason: 'Native keystore returned no availability result',
        );
      }
      if (raw is bool) {
        return KeystoreAvailability(
          available: raw,
          platform: Platform.operatingSystem,
          backend: raw ? 'platform' : 'unavailable',
          reason: raw ? null : 'Native keystore reported unavailable',
        );
      }
      if (raw is Map) {
        return KeystoreAvailability.fromMap(_stringKeyMap(raw));
      }
      return KeystoreAvailability.unavailable(
        reason: 'Unexpected isAvailable response: ${raw.runtimeType}',
      );
    } on MissingPluginException catch (e) {
      return KeystoreAvailability.unavailable(
        reason:
            'Native keystore plugin is not registered (${e.message ?? 'missing plugin'})',
        code: 'MISSING_PLUGIN',
        missingPlugin: true,
      );
    } on PlatformException catch (e) {
      return KeystoreAvailability.unavailable(
        reason: e.message ?? 'Platform keystore error',
        code: e.code,
      );
    } catch (e) {
      return KeystoreAvailability.unavailable(
        reason: 'Platform keystore probe failed: $e',
      );
    }
  }

  Future<KeystoreInfo> getInfo({String? alias}) async {
    final normalizedAlias = alias == null ? null : validateKeystoreAlias(alias);
    try {
      final raw = await channel.invokeMethod<Object?>(
        'getInfo',
        <String, dynamic>{
          'protocolVersion': platformKeystoreProtocolVersion,
          if (normalizedAlias != null) 'alias': normalizedAlias,
        },
      );
      if (raw is Map) {
        final map = _stringKeyMap(raw);
        final availability = KeystoreAvailability.fromMap(map);
        final aliasExists = _readBool(
          map,
          const ['aliasExists', 'exists', 'keyExists', 'keyPresent'],
        );
        return KeystoreInfo(
          availability: availability,
          alias: normalizedAlias ?? map['alias']?.toString(),
          aliasExists: aliasExists,
          algorithm: _readString(map, const ['algorithm', 'alg']) ??
              availability.algorithm,
          keyProtection: map['keyProtection']?.toString(),
          extra: map,
        );
      }
      final availability = await isAvailable();
      return KeystoreInfo(
        availability: availability,
        alias: normalizedAlias,
        algorithm: availability.algorithm,
      );
    } on MissingPluginException catch (e) {
      return KeystoreInfo(
        availability: KeystoreAvailability.unavailable(
          reason:
              'Native keystore plugin is not registered (${e.message ?? 'missing plugin'})',
          code: 'MISSING_PLUGIN',
          missingPlugin: true,
        ),
        alias: normalizedAlias,
      );
    } on PlatformException catch (e) {
      return KeystoreInfo(
        availability: KeystoreAvailability.unavailable(
          reason: e.message ?? 'Platform keystore error',
          code: e.code,
        ),
        alias: normalizedAlias,
      );
    } catch (e) {
      return KeystoreInfo(
        availability: KeystoreAvailability.unavailable(
          reason: 'Platform keystore getInfo failed: $e',
        ),
        alias: normalizedAlias,
      );
    }
  }

  /// Generates (or returns the existing) key for [alias]. Native plugins must
  /// be idempotent and must not overwrite an existing key.
  Future<void> generateKey(String alias) async {
    final normalizedAlias = validateKeystoreAlias(alias);
    final Object? raw;
    try {
      raw = await channel.invokeMethod<Object?>(
        'generateKey',
        <String, dynamic>{
          'protocolVersion': platformKeystoreProtocolVersion,
          'alias': normalizedAlias,
        },
      );
    } on MissingPluginException catch (e) {
      throw KeystoreUnavailableException(
        'MISSING_PLUGIN',
        'Native keystore plugin is not registered (${e.message ?? 'missing plugin'})',
        missingPlugin: true,
      );
    } on PlatformException catch (e) {
      throw KeystoreException(
        e.code,
        e.message ?? 'generateKey failed',
        details: e.details,
      );
    }
    if (raw == false) {
      throw KeystoreException(
        'KEY_GENERATE_FAILED',
        'Native keystore refused to generate key for alias "$normalizedAlias"',
      );
    }
    if (raw is Map) {
      final map = _stringKeyMap(raw);
      final ok = _readBool(map, const ['ok', 'success']);
      if (ok == false) {
        throw KeystoreException(
          map['code']?.toString() ?? 'KEY_GENERATE_FAILED',
          map['reason']?.toString() ??
              'Native keystore failed to generate key for alias '
                  '"$normalizedAlias"',
        );
      }
    }
  }

  /// Encrypts [plaintext] using the platform key for [alias].
  Future<KeystoreCiphertext> encrypt(String alias, List<int> plaintext) async {
    final normalizedAlias = validateKeystoreAlias(alias);
    final bytes = Uint8List.fromList(plaintext);
    final Object? raw;
    try {
      raw = await channel.invokeMethod<Object?>(
        'encrypt',
        <String, dynamic>{
          'protocolVersion': platformKeystoreProtocolVersion,
          'alias': normalizedAlias,
          'plaintextBytes': bytes,
          'plaintextBase64': base64Encode(bytes),
          'plaintextLength': bytes.length,
        },
      );
    } on MissingPluginException catch (e) {
      throw KeystoreUnavailableException(
        'MISSING_PLUGIN',
        'Native keystore plugin is not registered (${e.message ?? 'missing plugin'})',
        missingPlugin: true,
      );
    } on PlatformException catch (e) {
      throw KeystoreException(
        e.code,
        e.message ?? 'encrypt failed',
        details: e.details,
      );
    }
    if (raw is Map) {
      return KeystoreCiphertext.fromMap(_stringKeyMap(raw));
    }
    throw const KeystoreException(
      'INVALID_RESPONSE',
      'Native keystore encrypt returned an unexpected response',
    );
  }

  /// Decrypts [payload] using the platform key for [alias].
  Future<Uint8List> decrypt(String alias, KeystoreCiphertext payload) async {
    final normalizedAlias = validateKeystoreAlias(alias);
    final Object? raw;
    try {
      raw = await channel.invokeMethod<Object?>(
        'decrypt',
        <String, dynamic>{
          'protocolVersion': platformKeystoreProtocolVersion,
          'alias': normalizedAlias,
          'ciphertextBytes': payload.ciphertext,
          'ciphertextBase64': base64Encode(payload.ciphertext),
          'nonceBytes': payload.nonce,
          'nonceBase64': base64Encode(payload.nonce),
          'macBytes': payload.mac,
          'macBase64': base64Encode(payload.mac),
          'algorithm': payload.algorithm,
        },
      );
    } on MissingPluginException catch (e) {
      throw KeystoreUnavailableException(
        'MISSING_PLUGIN',
        'Native keystore plugin is not registered (${e.message ?? 'missing plugin'})',
        missingPlugin: true,
      );
    } on PlatformException catch (e) {
      throw KeystoreException(
        e.code,
        e.message ?? 'decrypt failed',
        details: e.details,
      );
    }
    final bytes = _readBytesResult(raw);
    if (bytes == null) {
      throw const KeystoreException(
        'INVALID_RESPONSE',
        'Native keystore decrypt returned no plaintext',
      );
    }
    return bytes;
  }

  /// Deletes the key for [alias]. Returns true when a key was deleted.
  Future<bool> deleteKey(String alias) async {
    final normalizedAlias = validateKeystoreAlias(alias);
    try {
      final raw = await channel.invokeMethod<Object?>(
        'deleteKey',
        <String, dynamic>{
          'protocolVersion': platformKeystoreProtocolVersion,
          'alias': normalizedAlias,
        },
      );
      if (raw is bool) return raw;
      if (raw is Map) {
        final map = _stringKeyMap(raw);
        final deleted = _readBool(
          map,
          const ['deleted', 'removed', 'ok', 'success'],
        );
        return deleted ?? true;
      }
      return raw != null;
    } on MissingPluginException catch (e) {
      throw KeystoreUnavailableException(
        'MISSING_PLUGIN',
        'Native keystore plugin is not registered (${e.message ?? 'missing plugin'})',
        missingPlugin: true,
      );
    } on PlatformException catch (e) {
      throw KeystoreException(
        e.code,
        e.message ?? 'deleteKey failed',
        details: e.details,
      );
    }
  }
}

// ---------------------------------------------------------------------------
// Normalization helpers
// ---------------------------------------------------------------------------

Map<String, dynamic> _stringKeyMap(Map<Object?, Object?> raw) {
  final out = <String, dynamic>{};
  raw.forEach((key, value) {
    if (key != null) out[key.toString()] = value;
  });
  return out;
}

bool? _readBool(Map<String, dynamic> map, List<String> keys) {
  for (final key in keys) {
    final value = map[key];
    if (value is bool) return value;
  }
  return null;
}

String? _readString(Map<String, dynamic> map, List<String> keys) {
  for (final key in keys) {
    final value = map[key];
    if (value is String && value.isNotEmpty) return value;
  }
  return null;
}

Uint8List? _readBytesField(Map<String, dynamic> map, List<String> keys) {
  for (final key in keys) {
    if (!map.containsKey(key)) continue;
    final value = map[key];
    final decoded = decodeKeystoreBytes(value);
    if (decoded != null) return decoded;
  }
  return null;
}

Uint8List? _readBytesResult(Object? raw) {
  if (raw is Map) {
    final map = _stringKeyMap(raw);
    return _readBytesField(map, const [
      'plaintextBytes',
      'plaintextBase64',
      'plaintext',
      'dataBytes',
      'data',
    ]);
  }
  return decodeKeystoreBytes(raw);
}

/// Normalizes a binary value received from a platform channel or JSON payload.
/// Accepts byte lists / `Uint8List`, `ByteData`, base64 strings (optionally
/// prefixed with `base64:`) and hex strings (optionally prefixed with `0x`).
Uint8List? decodeKeystoreBytes(Object? value) {
  if (value == null) return null;
  if (value is Uint8List) return Uint8List.fromList(value);
  if (value is ByteData) {
    return Uint8List.fromList(
      value.buffer.asUint8List(value.offsetInBytes, value.lengthInBytes),
    );
  }
  if (value is List) {
    final out = Uint8List(value.length);
    for (var i = 0; i < value.length; i++) {
      final item = value[i];
      if (item is! int || item < 0 || item > 255) return null;
      out[i] = item;
    }
    return out;
  }
  if (value is String) {
    var text = value.trim();
    if (text.isEmpty) return Uint8List(0);
    if (text.startsWith('base64:')) {
      text = text.substring(7).trim();
      try {
        return Uint8List.fromList(
            base64Decode(text.replaceAll(RegExp(r'\s+'), '')));
      } catch (_) {
        return null;
      }
    }
    var forceHex = false;
    if (text.startsWith('hex:')) {
      text = text.substring(4);
      forceHex = true;
    } else if (text.startsWith('0x') || text.startsWith('0X')) {
      text = text.substring(2);
      forceHex = true;
    }
    final compact = text.replaceAll(RegExp(r'\s+'), '');
    if (compact.isEmpty) return Uint8List(0);
    if (forceHex) {
      if (compact.length.isOdd ||
          !RegExp(r'^[0-9a-fA-F]+$').hasMatch(compact)) {
        return null;
      }
      try {
        return Uint8List.fromList(_decodeHex(compact));
      } catch (_) {
        return null;
      }
    }
    // Base64 is the canonical protocol encoding; hex is accepted as a
    // fallback for non-base64 even-length hex strings.
    try {
      return Uint8List.fromList(base64Decode(compact));
    } catch (_) {}
    if (compact.length.isEven && RegExp(r'^[0-9a-fA-F]+$').hasMatch(compact)) {
      try {
        return Uint8List.fromList(_decodeHex(compact));
      } catch (_) {}
    }
    return null;
  }
  return null;
}

List<int> _decodeHex(String hex) {
  final out = <int>[];
  for (var i = 0; i < hex.length; i += 2) {
    out.add(int.parse(hex.substring(i, i + 2), radix: 16));
  }
  return out;
}
