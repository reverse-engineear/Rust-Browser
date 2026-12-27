import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/drm/persistent_license_store.dart';
import 'package:rust_browser/drm/platform_keystore.dart';
import 'package:rust_browser/drm/secure_license_store.dart';

const String _kid = 'aabbccddeeff00112233445566778899';
const String _contentKey = '00112233445566778899aabbccddeeff';
const String _opaqueMarker = 'opaque-secret-license-payload-marker';

StoredLicense _license({String id = 'lic-1'}) {
  return StoredLicense(
    id: id,
    keySystem: 'com.widevine.alpha',
    sessionId: 'session-$id',
    serverUrl: 'https://license.example.test/widevine',
    keys: const <StoredKey>[
      StoredKey(kid: _kid, key: _contentKey, iv: '0102030405060708'),
    ],
    opaqueLicense: Uint8List.fromList(utf8.encode(_opaqueMarker)),
    issuedAt: DateTime.utc(2026, 1, 1),
    updatedAt: DateTime.utc(2026, 1, 1),
    metadata: const <String, dynamic>{'label': 'secret-metadata'},
  );
}

Map<String, dynamic> _stringKeyMap(Object? raw) {
  final out = <String, dynamic>{};
  if (raw is Map) {
    raw.forEach((key, value) {
      if (key != null) out['$key'] = value;
    });
  }
  return out;
}

List<int>? _bytesFromArg(Map<String, dynamic> args, String base) {
  final direct = args['${base}Bytes'] ?? args[base];
  if (direct is Uint8List) return direct;
  if (direct is List) return direct.cast<int>();
  final b64 = args['${base}Base64'] as String?;
  if (b64 != null) return base64Decode(b64);
  if (direct is String) return base64Decode(direct);
  return null;
}

/// Pure-Dart fake platform keystore with authenticated (tamper-detecting)
/// encryption. It exercises the MethodChannel protocol, not real AES-GCM.
class FakeKeystoreChannel {
  final Map<String, List<int>> keys = <String, List<int>>{};
  final List<String> calls = <String>[];
  final List<String> deletedAliases = <String>[];
  bool available = true;
  String? unavailableReason;
  String? unavailableCode;
  bool returnBytesMixed = false;
  bool failNextEncrypt = false;

  static const int _mask = 0xffffffffffffffff;
  final Random _random = Random.secure();

  Future<Object?> handle(MethodCall call) async {
    calls.add(call.method);
    final args = _stringKeyMap(call.arguments);
    switch (call.method) {
      case 'isAvailable':
        if (!available) {
          return <String, dynamic>{
            'available': false,
            'platform': 'test',
            'backend': 'fake_keystore',
            'reason': unavailableReason ?? 'fake keystore unavailable',
            if (unavailableCode != null) 'code': unavailableCode,
            'algorithm': 'AES-256-GCM',
          };
        }
        return <String, dynamic>{
          'available': true,
          'platform': 'test',
          'backend': 'fake_keystore',
          'algorithm': 'AES-256-GCM',
          'hardwareBacked': false,
        };
      case 'getInfo':
        final alias = args['alias'] as String?;
        return <String, dynamic>{
          'available': available,
          'platform': 'test',
          'backend': 'fake_keystore',
          'algorithm': 'AES-256-GCM',
          if (!available) 'reason': unavailableReason ?? 'unavailable',
          if (alias != null) 'alias': alias,
          if (alias != null) 'aliasExists': keys.containsKey(alias),
        };
      case 'generateKey':
        final alias = args['alias'] as String;
        var created = false;
        if (!keys.containsKey(alias)) {
          keys[alias] = List<int>.generate(
            32,
            (_) => _random.nextInt(256),
            growable: false,
          );
          created = true;
        }
        return <String, dynamic>{
          'ok': true,
          'alias': alias,
          'created': created,
          'algorithm': 'AES-256-GCM',
        };
      case 'deleteKey':
        final alias = args['alias'] as String;
        final existed = keys.remove(alias) != null;
        if (existed) deletedAliases.add(alias);
        return <String, dynamic>{
          'ok': true,
          'alias': alias,
          'deleted': existed,
        };
      case 'encrypt':
        if (failNextEncrypt) {
          failNextEncrypt = false;
          throw PlatformException(code: 'ENCRYPT_FAILED', message: 'injected');
        }
        final alias = args['alias'] as String;
        final key = keys[alias];
        if (key == null) {
          throw PlatformException(
            code: 'KEY_NOT_FOUND',
            message: 'missing fake key',
          );
        }
        final plaintext = _bytesFromArg(args, 'plaintext');
        if (plaintext == null) {
          throw PlatformException(code: 'INVALID_ARGS', message: 'plaintext');
        }
        final nonce = List<int>.generate(
          12,
          (_) => _random.nextInt(256),
          growable: false,
        );
        final ciphertext = _xorStream(key, nonce, plaintext);
        final mac = _tag(key, nonce, ciphertext);
        if (returnBytesMixed) {
          return <String, dynamic>{
            'ciphertextBase64': base64Encode(ciphertext),
            'nonceBytes': nonce,
            'macBase64': base64Encode(mac),
            'algorithm': 'AES-256-GCM',
          };
        }
        return <String, dynamic>{
          'ciphertextBase64': base64Encode(ciphertext),
          'nonceBase64': base64Encode(nonce),
          'macBase64': base64Encode(mac),
          'algorithm': 'AES-256-GCM',
        };
      case 'decrypt':
        final alias = args['alias'] as String;
        final key = keys[alias];
        if (key == null) {
          throw PlatformException(
            code: 'KEY_NOT_FOUND',
            message: 'missing fake key',
          );
        }
        final ciphertext = _bytesFromArg(args, 'ciphertext');
        final nonce = _bytesFromArg(args, 'nonce');
        final mac = _bytesFromArg(args, 'mac');
        if (ciphertext == null || nonce == null || mac == null) {
          throw PlatformException(code: 'INVALID_ARGS', message: 'fields');
        }
        if (!_tagEquals(mac, _tag(key, nonce, ciphertext))) {
          throw PlatformException(
            code: 'AUTH_FAILED',
            message: 'fake GCM tag mismatch',
          );
        }
        final plaintext = _xorStream(key, nonce, ciphertext);
        if (returnBytesMixed) {
          return <String, dynamic>{
            'plaintextBytes': plaintext,
          };
        }
        return <String, dynamic>{
          'plaintextBase64': base64Encode(plaintext),
        };
      default:
        throw MissingPluginException('unknown fake method ${call.method}');
    }
  }

  static List<int> _xorStream(List<int> key, List<int> nonce, List<int> data) {
    var state = 0x9e3779b97f4a7c15;
    for (final b in key) {
      state = ((state ^ b) * 0x100000001b3) & _mask;
    }
    for (final b in nonce) {
      state = ((state ^ b) * 0x100000001b3) & _mask;
    }
    final out = List<int>.filled(data.length, 0);
    for (var i = 0; i < data.length; i++) {
      state ^= (state << 13) & _mask;
      state ^= state >> 7;
      state ^= (state << 17) & _mask;
      state &= _mask;
      out[i] = data[i] ^ ((state ^ (state >> 32)) & 0xff);
    }
    return out;
  }

  static List<int> _tag(List<int> key, List<int> nonce, List<int> ct) {
    var h1 = 0xcbf29ce484222325;
    var h2 = 0x84222325cbf29ce4;
    void mix(int b) {
      h1 = ((h1 ^ b) * 0x100000001b3) & _mask;
      h2 = ((h2 + b + 0x9e3779b97f4a7c15) * 0x94d049bb133111eb) & _mask;
      h2 ^= h2 >> 29;
    }

    for (final b in key) {
      mix(b);
    }
    mix(0xff);
    for (final b in nonce) {
      mix(b);
    }
    mix(0xfe);
    for (final b in ct) {
      mix(b);
    }
    final out = <int>[];
    for (var i = 0; i < 8; i++) {
      out.add((h1 >> (i * 8)) & 0xff);
    }
    for (var i = 0; i < 8; i++) {
      out.add((h2 >> (i * 8)) & 0xff);
    }
    return out;
  }

  static bool _tagEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(platformKeystoreChannelName);

  late Directory tempDir;
  late FakeKeystoreChannel fake;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('secure_license_store_');
    fake = FakeKeystoreChannel();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, fake.handle);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  void removeKeystorePlugin() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  }

  String pathOf(String name) => '${tempDir.path}/$name';

  test('PlatformKeystore fake channel roundtrip and normalization', () async {
    final keystore = PlatformKeystore();
    final availability = await keystore.isAvailable();
    expect(availability.available, isTrue);
    expect(availability.backend, 'fake_keystore');
    expect(availability.hardwareBacked, isFalse);

    await keystore.generateKey('alias.one');
    await keystore.generateKey('alias.one'); // idempotent
    expect(fake.keys.keys.where((k) => k == 'alias.one').length, 1);

    final plaintext = Uint8List.fromList(utf8.encode('hello drm license'));
    final payload = await keystore.encrypt('alias.one', plaintext);
    expect(payload.ciphertext, isNot(equals(plaintext)));
    expect(payload.nonce.length, 12);
    expect(payload.mac.length, 16);

    final decrypted = await keystore.decrypt('alias.one', payload);
    expect(utf8.decode(decrypted), 'hello drm license');

    // Mixed bytes/base64 response normalization.
    fake.returnBytesMixed = true;
    final mixedPayload = await keystore.encrypt('alias.one', plaintext);
    expect(mixedPayload.nonce.length, 12);
    expect(mixedPayload.mac.length, 16);
    final mixedPlain = await keystore.decrypt('alias.one', mixedPayload);
    expect(utf8.decode(mixedPlain), 'hello drm license');
    fake.returnBytesMixed = false;

    final info = await keystore.getInfo(alias: 'alias.one');
    expect(info.available, isTrue);
    expect(info.aliasExists, isTrue);
    expect(info.algorithm, 'AES-256-GCM');

    expect(await keystore.deleteKey('alias.one'), isTrue);
    expect(await keystore.deleteKey('alias.one'), isFalse);
    expect(
      () => keystore.encrypt('alias.one', plaintext),
      throwsA(
        isA<KeystoreException>().having((e) => e.code, 'code', 'KEY_NOT_FOUND'),
      ),
    );
  });

  test('missing platform plugin is reported honestly', () async {
    removeKeystorePlugin();
    final keystore = PlatformKeystore();
    final availability = await keystore.isAvailable();
    expect(availability.available, isFalse);
    expect(availability.missingPlugin, isTrue);
    expect(availability.code, 'MISSING_PLUGIN');

    final failures = await keystore.isAvailable();
    expect(failures.reason, contains('not registered'));

    final path = pathOf('unavailable.json');
    await expectLater(
      SecureLicenseStore.open(
        path: path,
        keystore: keystore,
        allowInsecurePlaintextFallback: false,
      ),
      throwsA(isA<KeystoreUnavailableException>()),
    );
    expect(File(path).existsSync(), isFalse);

    final fallback = await SecureLicenseStore.open(
      path: path,
      keystore: keystore,
      allowInsecurePlaintextFallback: true,
    );
    expect(fallback.encryptionActive, isFalse);
    expect(fallback.warning, isNotNull);
    expect(fallback.warning!.toLowerCase(), contains('plaintext'));
    expect(fallback.warning!.toLowerCase(), contains('not encrypted'));
    await fallback.init();
    await fallback.store.save(_license());
    final raw = File(path).readAsStringSync();
    expect(raw, contains('"licenses"'));
    expect(raw, contains(_contentKey));
    if (!Platform.isWindows) {
      expect(File(path).statSync().mode & 0x1ff, 0x180); // 0600
    }
    await fallback.close();
  });

  test('encrypted store save/load/exists across new instances', () async {
    final path = pathOf('licenses.enc');
    final keystore = PlatformKeystore();
    final secure = await SecureLicenseStore.open(
      path: path,
      keystore: keystore,
    );
    expect(secure.encryptionActive, isTrue);
    expect(secure.warning, isNull);
    await secure.init();
    await secure.store.save(_license());
    expect(await secure.store.get('lic-1'), isNotNull);
    await secure.close();

    final rawBytes = File(path).readAsBytesSync();
    expect(
      rawBytes.sublist(0, secureLicenseStoreMagic.length),
      equals(secureLicenseStoreMagic),
    );
    final rawText = utf8.decode(rawBytes, allowMalformed: true);
    expect(rawText, isNot(contains(_contentKey)));
    expect(rawText, isNot(contains(_opaqueMarker)));
    expect(rawText, isNot(contains('secret-metadata')));
    expect(rawText, isNot(contains('"licenses"')));

    final envelope = EncryptedLicenseEnvelope.decode(rawBytes);
    expect(envelope.version, secureLicenseStoreFormatVersion);
    expect(envelope.algorithm, 'AES-256-GCM');
    expect(envelope.alias, defaultLicenseStoreKeyAlias);
    expect(envelope.nonce.length, 12);
    expect(envelope.mac.length, 16);
    expect(envelope.ciphertext, isNotEmpty);
    if (!Platform.isWindows) {
      expect(File(path).statSync().mode & 0x1ff, 0x180); // 0600
    }

    // Reopen with fresh Dart objects; fake keystore state persists via channel.
    final reopened = await SecureLicenseStore.open(
      path: path,
      keystore: PlatformKeystore(),
    );
    await reopened.init();
    expect(await reopened.store.length, 1);
    final loaded = await reopened.store.get('lic-1');
    expect(loaded, isNotNull);
    expect(loaded!.keys.single.kid, _kid);
    expect(loaded.keys.single.key, _contentKey);
    expect(utf8.decode(loaded.opaqueLicense!), _opaqueMarker);
    expect(loaded.metadata['label'], 'secret-metadata');
    expect(await reopened.store.get('lic-1'), isNotNull);
    expect(await reopened.store.get('missing'), isNull);

    // Deletion (license removal) persists through the encrypted file.
    expect(await reopened.store.remove('lic-1'), isTrue);
    await reopened.close();
    final third = await SecureLicenseStore.open(
      path: path,
      keystore: PlatformKeystore(),
    );
    await third.init();
    expect(await third.store.length, 0);
    await third.close();

    // Backend file deletion removes the encrypted file.
    final backend = EncryptedLicenseFileBackend(
      path,
      keystore: PlatformKeystore(),
      alias: defaultLicenseStoreKeyAlias,
    );
    await backend.write('{}');
    expect(File(path).existsSync(), isTrue);
    await backend.delete();
    expect(File(path).existsSync(), isFalse);
    expect(await backend.read(), isNull);
    await backend.close();
  });

  test('tampered ciphertext/tag is quarantined and recovered', () async {
    final path = pathOf('tampered.enc');
    final keystore = PlatformKeystore();
    final secure =
        await SecureLicenseStore.open(path: path, keystore: keystore);
    await secure.init();
    await secure.store.save(_license(id: 'lic-tamper'));
    await secure.close();

    // Flip one ciphertext byte; GCM/authenticated fake must reject it.
    final bytes = File(path).readAsBytesSync();
    final envelope = EncryptedLicenseEnvelope.decode(bytes);
    final tampered = Uint8List.fromList(bytes);
    tampered[tampered.length - 1] ^= 0x01;
    expect(
      () => EncryptedLicenseEnvelope.decode(tampered),
      returnsNormally,
    );
    expect(envelope.ciphertext.isNotEmpty, isTrue);
    File(path).writeAsBytesSync(tampered);

    final reopened =
        await SecureLicenseStore.open(path: path, keystore: keystore);
    await reopened.init();
    expect(reopened.store.lastRecoveryError, isNotNull);
    expect(reopened.store.lastRecoveryError, contains('Corrupt license store'));
    expect(reopened.store.lastQuarantinePath, isNotNull);
    expect(File(reopened.store.lastQuarantinePath!).existsSync(), isTrue);
    expect(await reopened.store.length, 0);
    expect(await reopened.store.get('lic-tamper'), isNull);
    // A fresh encrypted empty store was written after quarantine.
    expect(
      File(path).readAsBytesSync().sublist(0, secureLicenseStoreMagic.length),
      equals(secureLicenseStoreMagic),
    );
    // Recovery must not have leaked plaintext into the quarantined file.
    final quarantined = utf8.decode(
      File(reopened.store.lastQuarantinePath!).readAsBytesSync(),
      allowMalformed: true,
    );
    expect(quarantined, isNot(contains(_contentKey)));
    await reopened.close();
  });

  test('corrupt header/truncated file and garbage are recovered', () async {
    final path = pathOf('corrupt-header.enc');
    final keystore = PlatformKeystore();
    final secure =
        await SecureLicenseStore.open(path: path, keystore: keystore);
    await secure.init();
    await secure.store.save(_license(id: 'lic-header'));
    await secure.close();

    // Corrupt magic/header.
    final bytes = File(path).readAsBytesSync();
    final corrupt = Uint8List.fromList(bytes);
    corrupt[0] = corrupt[0] ^ 0xff;
    File(path).writeAsBytesSync(corrupt);

    final reopened =
        await SecureLicenseStore.open(path: path, keystore: keystore);
    await reopened.init();
    expect(reopened.store.lastRecoveryError, isNotNull);
    expect(reopened.store.lastQuarantinePath, isNotNull);
    expect(await reopened.store.length, 0);
    await reopened.close();

    // Truncated envelope.
    final path2 = pathOf('truncated.enc');
    final s2 = await SecureLicenseStore.open(path: path2, keystore: keystore);
    await s2.init();
    await s2.store.save(_license(id: 'lic-trunc'));
    await s2.close();
    final full = File(path2).readAsBytesSync();
    File(path2).writeAsBytesSync(full.sublist(0, full.length ~/ 2));
    final r2 = await SecureLicenseStore.open(path: path2, keystore: keystore);
    await r2.init();
    expect(r2.store.lastRecoveryError, isNotNull);
    expect(await r2.store.length, 0);
    await r2.close();

    // Plain garbage (not a valid envelope or JSON store) quarantines too.
    final path3 = pathOf('garbage.enc');
    File(path3).writeAsStringSync('not-a-license-store-at-all');
    final r3 = await SecureLicenseStore.open(path: path3, keystore: keystore);
    await r3.init();
    expect(r3.store.lastRecoveryError, isNotNull);
    expect(await r3.store.length, 0);
    await r3.close();
  });

  test('missing platform key quarantines old blob and recovers', () async {
    final path = pathOf('missing-key.enc');
    final keystore = PlatformKeystore();
    final secure =
        await SecureLicenseStore.open(path: path, keystore: keystore);
    await secure.init();
    await secure.store.save(_license(id: 'lic-key'));
    await secure.close();

    // Simulate OS/keystore key loss: open resolves and generates a new key,
    // then decrypting the old envelope fails with KEY_NOT_FOUND -> quarantine.
    fake.keys.clear();
    final reopened =
        await SecureLicenseStore.open(path: path, keystore: keystore);
    await reopened.init();
    expect(reopened.store.lastRecoveryError, isNotNull);
    expect(reopened.store.lastQuarantinePath, isNotNull);
    expect(await reopened.store.length, 0);
    expect(fake.keys.containsKey(defaultLicenseStoreKeyAlias), isTrue);
    // New store writes under the regenerated key.
    await reopened.store.save(_license(id: 'lic-new'));
    await reopened.close();
    final check = await SecureLicenseStore.open(path: path, keystore: keystore);
    await check.init();
    expect(await check.store.get('lic-new'), isNotNull);
    await check.close();
  });

  test('migration from plaintext store requires opt-in and encrypts in place',
      () async {
    final path = pathOf('migrate.json');
    final plain =
        PersistentLicenseStore(backend: FileLicenseStoreBackend(path));
    await plain.init();
    await plain.save(_license(id: 'lic-migrate'));
    await plain.close();
    final original = File(path).readAsStringSync();
    expect(original, contains(_contentKey));

    final keystore = PlatformKeystore();
    await expectLater(
      SecureLicenseStore.open(path: path, keystore: keystore),
      throwsA(isA<LicenseStoreMigrationRequiredException>()),
    );
    // Refused migration must leave the plaintext file untouched.
    expect(File(path).readAsStringSync(), original);

    final secure = await SecureLicenseStore.open(
      path: path,
      keystore: keystore,
      migratePlaintext: true,
    );
    expect(secure.migratedFromPlaintext, isTrue);
    expect(secure.encryptionActive, isTrue);
    await secure.init();
    final loaded = await secure.store.get('lic-migrate');
    expect(loaded, isNotNull);
    expect(loaded!.keys.single.key, _contentKey);
    expect(utf8.decode(loaded.opaqueLicense!), _opaqueMarker);
    await secure.close();

    final rawBytes = File(path).readAsBytesSync();
    expect(
      rawBytes.sublist(0, secureLicenseStoreMagic.length),
      equals(secureLicenseStoreMagic),
    );
    final rawText = utf8.decode(rawBytes, allowMalformed: true);
    expect(rawText, isNot(contains(_contentKey)));
    expect(rawText, isNot(contains(_opaqueMarker)));
    expect(
      Directory(tempDir.path)
          .listSync()
          .where((e) => e.path.contains('.corrupt.')),
      isEmpty,
    );

    // Reopen normally; no second migration needed.
    final again = await SecureLicenseStore.open(path: path, keystore: keystore);
    expect(again.migratedFromPlaintext, isFalse);
    await again.init();
    expect(await again.store.get('lic-migrate'), isNotNull);
    await again.close();
  });

  test('PersistentLicenseStore.file(secure: true) encrypts and migrates',
      () async {
    final path = pathOf('factory.enc');
    final store = PersistentLicenseStore.file(
      filePath: path,
      secure: true,
      keystore: PlatformKeystore(),
    );
    await store.init();
    await store.save(_license(id: 'lic-factory'));
    expect(store.secureBackend, isNotNull);
    expect(store.secureBackend!.encryptionActive, isTrue);
    expect(store.secureBackend!.warning, isNull);
    await store.close();

    expect(
      File(path).readAsBytesSync().sublist(0, secureLicenseStoreMagic.length),
      equals(secureLicenseStoreMagic),
    );
    expect(
      utf8.decode(File(path).readAsBytesSync(), allowMalformed: true),
      isNot(contains(_contentKey)),
    );

    final reopened = PersistentLicenseStore.file(
      filePath: path,
      secure: true,
      keystore: PlatformKeystore(),
    );
    await reopened.init();
    final loaded = await reopened.get('lic-factory');
    expect(loaded, isNotNull);
    expect(loaded!.keys.single.key, _contentKey);
    await reopened.close();

    // Factory migration from plaintext with explicit opt-in.
    final plainPath = pathOf('factory-migrate.json');
    final plain = PersistentLicenseStore.file(filePath: plainPath);
    await plain.init();
    await plain.save(_license(id: 'lic-plain'));
    await plain.close();
    final migrated = PersistentLicenseStore.file(
      filePath: plainPath,
      secure: true,
      keystore: PlatformKeystore(),
      migratePlaintext: true,
    );
    await migrated.init();
    expect(migrated.secureBackend!.migratedFromPlaintext, isTrue);
    expect(migrated.secureBackend!.encryptionActive, isTrue);
    expect(await migrated.get('lic-plain'), isNotNull);
    await migrated.close();
  });

  test(
      'factory secure without explicit fallback fails honestly when unavailable',
      () async {
    removeKeystorePlugin();
    final path = pathOf('factory-unavailable.enc');
    final store = PersistentLicenseStore.file(
      filePath: path,
      secure: true,
      keystore: PlatformKeystore(),
    );
    await expectLater(
      store.init(),
      throwsA(isA<LicenseStoreBackendUnavailableException>()),
    );
    expect(File(path).existsSync(), isFalse);
    await store.close(flush: false);

    final fallbackStore = PersistentLicenseStore.file(
      filePath: path,
      secure: true,
      keystore: PlatformKeystore(),
      allowInsecurePlaintextFallback: true,
    );
    await fallbackStore.init();
    expect(fallbackStore.secureBackend!.encryptionActive, isFalse);
    expect(fallbackStore.secureBackend!.warning, isNotNull);
    expect(
      fallbackStore.secureBackend!.warning!.toLowerCase(),
      contains('not encrypted'),
    );
    await fallbackStore.save(_license(id: 'lic-fallback'));
    await fallbackStore.close();
    expect(File(path).readAsStringSync(), contains(_contentKey));
    if (!Platform.isWindows) {
      expect(File(path).statSync().mode & 0x1ff, 0x180);
    }
  });

  test('encrypted store refuses plaintext fallback when keystore disappears',
      () async {
    final path = pathOf('no-downgrade.enc');
    final keystore = PlatformKeystore();
    final secure =
        await SecureLicenseStore.open(path: path, keystore: keystore);
    await secure.init();
    await secure.store.save(_license(id: 'lic-nodowngrade'));
    await secure.close();
    final originalBytes = File(path).readAsBytesSync();

    // Keystore becomes unavailable: even with fallback enabled, opening must
    // not quarantine/destroy the encrypted file via a plaintext parser.
    fake.available = false;
    fake.unavailableReason = 'keystore service down';
    fake.unavailableCode = 'KEYSTORE_UNAVAILABLE';
    await expectLater(
      SecureLicenseStore.open(
        path: path,
        keystore: keystore,
        allowInsecurePlaintextFallback: true,
      ),
      throwsA(isA<LicenseStoreBackendUnavailableException>()),
    );
    expect(File(path).readAsBytesSync(), equals(originalBytes));
    expect(
      Directory(tempDir.path)
          .listSync()
          .where((e) => e.path.contains('.corrupt.')),
      isEmpty,
    );

    fake.available = true;
    final reopened =
        await SecureLicenseStore.open(path: path, keystore: keystore);
    await reopened.init();
    expect(await reopened.store.get('lic-nodowngrade'), isNotNull);
    await reopened.close();
  });

  test('key rotation re-encrypts and optionally deletes old alias', () async {
    final path = pathOf('rotate.enc');
    final keystore = PlatformKeystore();
    final secure = await SecureLicenseStore.open(
      path: path,
      keystore: keystore,
      alias: 'alias.old',
    );
    await secure.init();
    await secure.store.save(_license(id: 'lic-rotate'));
    expect(fake.keys.containsKey('alias.old'), isTrue);

    final before =
        EncryptedLicenseEnvelope.decode(File(path).readAsBytesSync());
    await secure.rotateKey(newAlias: 'alias.new', deleteOldKey: true);
    expect(secure.alias, 'alias.new');
    expect(secure.lastKeyDeleteError, isNull);
    expect(fake.keys.containsKey('alias.new'), isTrue);
    expect(fake.keys.containsKey('alias.old'), isFalse);
    expect(fake.deletedAliases, contains('alias.old'));

    final after = EncryptedLicenseEnvelope.decode(File(path).readAsBytesSync());
    expect(after.alias, 'alias.new');
    expect(after.nonce, isNot(equals(before.nonce)));
    expect(after.ciphertext, isNot(equals(before.ciphertext)));
    // In-memory store still works after rotation.
    expect(await secure.store.get('lic-rotate'), isNotNull);
    await secure.close();

    // Old alias was deleted, so reopening with the old alias must not silently
    // decrypt old data; the new alias works.
    final reopenNew = await SecureLicenseStore.open(
      path: path,
      keystore: keystore,
      alias: 'alias.new',
    );
    await reopenNew.init();
    expect(await reopenNew.store.get('lic-rotate'), isNotNull);
    await reopenNew.close();

    // Re-encryption uses a fresh nonce without changing the license payload.
    final reopen = await SecureLicenseStore.open(
      path: path,
      keystore: keystore,
      alias: 'alias.new',
    );
    await reopen.init();
    final beforeReencrypt =
        EncryptedLicenseEnvelope.decode(File(path).readAsBytesSync());
    await reopen.reencrypt();
    final afterReencrypt =
        EncryptedLicenseEnvelope.decode(File(path).readAsBytesSync());
    expect(afterReencrypt.alias, 'alias.new');
    expect(afterReencrypt.nonce, isNot(equals(beforeReencrypt.nonce)));
    expect(
        afterReencrypt.ciphertext, isNot(equals(beforeReencrypt.ciphertext)));
    expect(await reopen.store.get('lic-rotate'), isNotNull);
    await reopen.close();
  });

  test('envelope encode/decode validates header fields', () {
    final envelope = EncryptedLicenseEnvelope(
      algorithm: 'AES-256-GCM',
      alias: 'alias.test',
      nonce: List<int>.filled(12, 0x11),
      mac: List<int>.filled(16, 0x22),
      ciphertext: List<int>.filled(32, 0x33),
    );
    final encoded = envelope.encode();
    final decoded = EncryptedLicenseEnvelope.decode(encoded);
    expect(decoded.version, secureLicenseStoreFormatVersion);
    expect(decoded.algorithm, 'AES-256-GCM');
    expect(decoded.alias, 'alias.test');
    expect(decoded.nonce, envelope.nonce);
    expect(decoded.mac, envelope.mac);
    expect(decoded.ciphertext, envelope.ciphertext);

    expect(
      () => EncryptedLicenseEnvelope.decode(<int>[]),
      throwsA(isA<LicenseStoreEncryptionException>()),
    );
    expect(
      () => EncryptedLicenseEnvelope.decode(encoded.sublist(0, 10)),
      throwsA(isA<LicenseStoreEncryptionException>()),
    );
    final badVersion = Uint8List.fromList(encoded);
    badVersion[secureLicenseStoreMagic.length] = 99;
    expect(
      () => EncryptedLicenseEnvelope.decode(badVersion),
      throwsA(
        isA<LicenseStoreEncryptionException>()
            .having((e) => e.code, 'code', 'unsupported_version'),
      ),
    );
    final trailing = Uint8List.fromList(<int>[...encoded, 0x00]);
    expect(
      () => EncryptedLicenseEnvelope.decode(trailing),
      throwsA(isA<LicenseStoreEncryptionException>()),
    );
  });

  test('decodeKeystoreBytes normalizes base64, bytes, ByteData and hex', () {
    final raw = Uint8List.fromList(<int>[0, 1, 2, 250, 255]);
    expect(decodeKeystoreBytes(raw), raw);
    expect(decodeKeystoreBytes(base64Encode(raw)), raw);
    expect(decodeKeystoreBytes('base64:${base64Encode(raw)}'), raw);
    expect(decodeKeystoreBytes(<int>[0, 1, 2, 250, 255]), raw);
    expect(
      decodeKeystoreBytes(ByteData.sublistView(raw)),
      raw,
    );
    expect(decodeKeystoreBytes('0x000102faff'), raw);
    expect(decodeKeystoreBytes(''), isEmpty);
    expect(decodeKeystoreBytes(<int>[256]), isNull);
    expect(decodeKeystoreBytes('not valid base64 !!!'), isNull);

    expect(
      () => validateKeystoreAlias('../escape'),
      throwsA(isA<ArgumentError>()),
    );
    expect(validateKeystoreAlias(' alias.ok_1 '), 'alias.ok_1');
  });

  test('encrypted store honors limits and rejects oversized plaintext',
      () async {
    final path = pathOf('small.enc');
    final secure = await SecureLicenseStore.open(
      path: path,
      keystore: PlatformKeystore(),
      maxTotalBytes: 512,
    );
    await secure.init();
    await expectLater(
      secure.store.save(_license()),
      throwsA(isA<LicenseStoreLimitException>()),
    );
    await secure.close();

    final backend = EncryptedLicenseFileBackend(
      pathOf('cap.enc'),
      keystore: PlatformKeystore(),
      alias: defaultLicenseStoreKeyAlias,
      maxPlaintextBytes: 4,
    );
    await backend.write('{}');
    expect(backend.writeCount, 1);
    await expectLater(
      backend.write('{"licenses":[]}'),
      throwsA(
        isA<LicenseStoreEncryptionException>()
            .having((e) => e.code, 'code', 'limit_exceeded'),
      ),
    );
    await backend.close();
  });
}
