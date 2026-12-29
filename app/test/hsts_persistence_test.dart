import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/net/page_loader.dart';
import 'package:rust_browser/net/security.dart';

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('rb_hsts_test_');
  });

  tearDown(() async {
    try {
      await temp.delete(recursive: true);
    } catch (_) {}
  });

  group('PersistentHstsStore', () {
    test('records, persists, reloads and honors includeSubDomains/expiry',
        () {
      final now = DateTime.utc(2026, 1, 1, 12);
      final store = PersistentHstsStore(directory: temp.path);
      store.record(
        'Example.COM',
        parseHstsHeader('max-age=3600; includeSubDomains')!,
        now: now,
      );
      expect(store.isKnownHost('example.com', now: now), isTrue);
      expect(store.isKnownHost('cdn.example.com', now: now), isTrue);
      expect(store.isKnownHost('notexample.com', now: now), isFalse);
      expect(
        store.shouldUpgrade('http://cdn.example.com/a?x=1', now: now),
        isTrue,
      );
      expect(
        store.upgradeUrl('http://cdn.example.com/a?x=1', now: now),
        'https://cdn.example.com/a?x=1',
      );

      final file = File('${temp.path}/hsts.json');
      expect(file.existsSync(), isTrue);
      // Atomic temp+rename should not leave temp files behind.
      expect(
        temp
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.tmp'))
            .toList(),
        isEmpty,
      );

      final reloaded = PersistentHstsStore(directory: temp.path);
      expect(reloaded.isKnownHost('example.com', now: now), isTrue);
      expect(reloaded.isKnownHost('sub.example.com', now: now), isTrue);
      expect(reloaded.length, 1);

      // Expiry is honored across reloads.
      final expiredNow = now.add(const Duration(hours: 2));
      expect(reloaded.isKnownHost('example.com', now: expiredNow), isFalse);
      expect(reloaded.isKnownHost('sub.example.com', now: expiredNow), isFalse);

      final reloadedAgain = PersistentHstsStore(directory: temp.path);
      expect(reloadedAgain.length, 0);
    });

    test('does not extend HSTS to subdomains without includeSubDomains', () {
      final now = DateTime.utc(2026, 2, 1);
      final store = PersistentHstsStore(directory: temp.path);
      store.record(
        'plain.test',
        parseHstsHeader('max-age=120')!,
        now: now,
      );
      expect(store.isKnownHost('plain.test', now: now), isTrue);
      expect(store.isKnownHost('sub.plain.test', now: now), isFalse);

      final reloaded = PersistentHstsStore(directory: temp.path);
      expect(reloaded.isKnownHost('plain.test', now: now), isTrue);
      expect(reloaded.isKnownHost('sub.plain.test', now: now), isFalse);
    });

    test('max-age=0 removes entry and persists removal', () {
      final store = PersistentHstsStore(directory: temp.path);
      store.recordFromHeader('drop.test', 'max-age=600');
      expect(store.isKnownHost('drop.test'), isTrue);
      store.recordFromHeader('drop.test', 'max-age=0');
      expect(store.isKnownHost('drop.test'), isFalse);

      final reloaded = PersistentHstsStore(directory: temp.path);
      expect(reloaded.isKnownHost('drop.test'), isFalse);
      expect(reloaded.length, 0);
    });

    test('clear removes both memory and persisted file', () {
      final store = PersistentHstsStore(directory: temp.path);
      store.recordFromHeader('clear.test', 'max-age=600');
      expect(File('${temp.path}/hsts.json').existsSync(), isTrue);
      store.clear();
      expect(store.isKnownHost('clear.test'), isFalse);
      expect(File('${temp.path}/hsts.json').existsSync(), isFalse);

      final reloaded = PersistentHstsStore(directory: temp.path);
      expect(reloaded.isKnownHost('clear.test'), isFalse);
    });

    test('corrupt JSON is tolerated and can be overwritten', () {
      final file = File('${temp.path}/hsts.json');
      file.writeAsStringSync('{not valid json');
      final store = PersistentHstsStore(directory: temp.path);
      expect(store.length, 0);
      expect(store.isKnownHost('corrupt.test'), isFalse);

      store.recordFromHeader('corrupt.test', 'max-age=60');
      expect(store.isKnownHost('corrupt.test'), isTrue);
      final reloaded = PersistentHstsStore(directory: temp.path);
      expect(reloaded.isKnownHost('corrupt.test'), isTrue);
    });

    test('invalid individual entries are skipped while valid ones load', () {
      final now = DateTime.utc(2026, 3, 1);
      final file = File('${temp.path}/hsts.json');
      file.writeAsStringSync(
        '{"version":1,"entries":{'
        '"good.test":{"host":"good.test",'
        '"expiresAt":${now.add(const Duration(hours: 1)).millisecondsSinceEpoch},'
        '"includeSubDomains":true},'
        '"bad.test":{"host":"bad.test","expiresAt":"nope"},'
        '"alsoBad":42}}',
      );
      final store = PersistentHstsStore(directory: temp.path);
      expect(store.isKnownHost('good.test', now: now), isTrue);
      expect(store.isKnownHost('sub.good.test', now: now), isTrue);
      expect(store.isKnownHost('bad.test', now: now), isFalse);
    });

    test('supports directoryProvider injection', () {
      final store = PersistentHstsStore(directoryProvider: () => temp.path);
      store.recordFromHeader('provider.test', 'max-age=60');
      expect(File('${temp.path}/hsts.json').existsSync(), isTrue);
      final reloaded = PersistentHstsStore(directoryProvider: () => temp.path);
      expect(reloaded.isKnownHost('provider.test'), isTrue);
    });
  });

  group('PageLoader persistent HSTS wiring', () {
    late PersistentHstsStore originalStore;

    setUp(() {
      originalStore = PageLoader.hstsStore;
      PageLoader.httpCacheDirOverride = temp.path;
      PageLoader.setHstsStore(
        PersistentHstsStore(directoryProvider: () => temp.path),
      );
      PageLoader.clearSecurityState();
    });

    tearDown(() {
      PageLoader.clearSecurityState();
      PageLoader.setHstsStore(originalStore);
      PageLoader.httpCacheDirOverride = null;
    });

    test('persists across loader store instances and clears disk', () {
      PageLoader.recordHstsHeader(
        'loader.test',
        'max-age=120; includeSubDomains',
      );
      expect(PageLoader.isHstsHostKnown('loader.test'), isTrue);
      expect(PageLoader.isHstsHostKnown('cdn.loader.test'), isTrue);
      final file = File('${temp.path}/hsts.json');
      expect(file.existsSync(), isTrue);

      // Simulate a fresh loader instance using the same directory file.
      PageLoader.setHstsStore(PersistentHstsStore(directory: temp.path));
      expect(PageLoader.isHstsHostKnown('loader.test'), isTrue);
      expect(
        PageLoader.hstsUpgradeUrl('http://cdn.loader.test/path'),
        'https://cdn.loader.test/path',
      );

      PageLoader.recordHstsHeader('loader.test', 'max-age=0');
      expect(PageLoader.isHstsHostKnown('loader.test'), isFalse);
      final reloaded = PersistentHstsStore(directory: temp.path);
      expect(reloaded.isKnownHost('loader.test'), isFalse);

      PageLoader.recordHstsHeader('clear-loader.test', 'max-age=60');
      expect(file.existsSync(), isTrue);
      PageLoader.clearSecurityState();
      expect(file.existsSync(), isFalse);
      final afterClear = PersistentHstsStore(directory: temp.path);
      expect(afterClear.isKnownHost('clear-loader.test'), isFalse);
    });

    test('uses httpCacheDirOverride for default store directory', () {
      PageLoader.setHstsStore(originalStore);
      PageLoader.httpCacheDirOverride = temp.path;
      PageLoader.clearSecurityState();
      PageLoader.recordHstsHeader('override.test', 'max-age=60');
      expect(File('${temp.path}/hsts.json').existsSync(), isTrue);
      final reloaded = PersistentHstsStore(directory: temp.path);
      expect(reloaded.isKnownHost('override.test'), isTrue);
    });
  });
}
