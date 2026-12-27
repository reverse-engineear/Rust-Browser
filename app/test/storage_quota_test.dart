import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/storage/storage_quota.dart';

void main() {
  group('byte accounting and formatting', () {
    test('uses UTF-8 byte lengths for keys and values', () {
      expect(utf8ByteLength('abc'), 3);
      expect(utf8ByteLength('é'), 2);
      expect(utf8ByteLength('🙂'), 4);
      expect(storageEntryBytes('é', '🙂'), 6);
      expect(
        computeStorageUsageBytes({'a': '1', 'é': '🙂'}),
        2 + 6,
      );
      final manager = StorageQuotaManager(entries: {'a': '1234', 'b': ''});
      expect(manager.usageBytes, storageEntryBytes('a', '1234') + 1);
      expect(manager.totalBytes, manager.usageBytes);
      expect(StorageQuotaManager.usageBytesOf({'k': 'v'}), 2);
      expect(StorageQuotaManager.computeUsageBytes({'k': 'v'}), 2);
    });

    test('formats bytes with binary units', () {
      expect(formatBytes(0), '0 B');
      expect(formatBytes(512), '512 B');
      expect(formatBytes(1024), '1.0 KB');
      expect(formatBytes(1536), '1.5 KB');
      expect(formatBytes(5 * bytesPerMiB), '5.0 MB');
      expect(formatBytes(2 * bytesPerGiB, decimals: 2), '2.00 GB');
      expect(formatByteSize(1024), '1.0 KB');
      expect(formatBytes(-10), '0 B');
    });

    test('classifies storage categories by top-level key', () {
      expect(classifyStorageCategory('cookies'), StorageCategory.cookies);
      expect(classifyStorageCategory('localStorage'),
          StorageCategory.localStorage);
      expect(classifyStorageCategory('local_storage'),
          StorageCategory.localStorage);
      expect(classifyStorageCategory('history'), StorageCategory.history);
      expect(classifyStorageCategory('httpCache'), StorageCategory.cache);
      expect(classifyStorageCategory('bookmarks'), StorageCategory.other);
    });
  });

  group('StorageQuotaManager LRU eviction', () {
    test('previews and evicts least-recently-used entries in order', () {
      final manager = StorageQuotaManager(quotaBytes: 100);
      expect(manager.setItem('a', '1'), isTrue);
      expect(manager.setItem('b', '22'), isTrue);
      expect(manager.setItem('c', '333'), isTrue);
      expect(manager.usageBytes, 9);

      // Touching "a" makes "b" the oldest entry.
      expect(manager.getItem('a'), '1');
      expect(manager.oldestKey(), 'b');

      final preview = manager.planEviction(7);
      expect(preview.evictedKeys, ['b']);
      expect(preview.beforeBytes, 9);
      expect(preview.bytesReclaimed, 3);
      expect(preview.afterBytes, 6);
      expect(preview.withinQuota, isTrue);
      // Preview must not mutate state.
      expect(manager.entries.keys, containsAll(['a', 'b', 'c']));

      expect(manager.evictTo(7), 1);
      expect(manager.entries.containsKey('b'), isFalse);
      expect(manager.entries.keys, containsAll(['a', 'c']));
      expect(manager.usageBytes, 6);
      expect(manager.lastUsed.containsKey('b'), isFalse);
    });

    test('evicts multiple entries oldest-first and handles ties', () {
      final manager = StorageQuotaManager(
        quotaBytes: 1000,
        entries: {'b': '22', 'a': '1', 'c': '333'},
        lastUsed: {'a': 1, 'b': 2, 'c': 3},
      );
      final plan = manager.planEviction(0);
      expect(plan.evictedKeys, ['a', 'b', 'c']);
      expect(plan.bytesReclaimed, 9);
      expect(plan.afterBytes, 0);
      expect(plan.withinQuota, isTrue);
      expect(plan.toJson()['entries'], hasLength(3));

      final dryCount = manager.evictTo(0, dryRun: true);
      expect(dryCount, 3);
      expect(manager.entries, hasLength(3));
      expect(manager.evictTo(0), 3);
      expect(manager.entries, isEmpty);
      expect(manager.lastUsed, isEmpty);
    });

    test('respects protected keys and allows them to exceed quota', () {
      final manager = StorageQuotaManager(
        quotaBytes: 1000,
        entries: {'old': '1234', 'keep': '12'},
        lastUsed: {'old': 1, 'keep': 2},
      );
      manager.protect('old');
      expect(manager.isProtected('old'), isTrue);
      final plan = manager.planEviction(0);
      expect(plan.evictedKeys, ['keep']);
      expect(manager.evictTo(0), 1);
      expect(manager.entries.containsKey('old'), isTrue);
      expect(manager.entries.containsKey('keep'), isFalse);

      manager.unprotect('old');
      expect(manager.isProtected('old'), isFalse);
      expect(manager.evictTo(0), 1);
      expect(manager.entries, isEmpty);

      final protectedManager = StorageQuotaManager(quotaBytes: 4);
      protectedManager.protect('keep');
      expect(protectedManager.setItem('keep', '123456'), isTrue);
      expect(protectedManager.usageBytes, greaterThan(4));
      expect(protectedManager.overQuota, isTrue);
      expect(protectedManager.evictTo(0), 0);
      expect(protectedManager.entries['keep'], '123456');

      final mixed = StorageQuotaManager(quotaBytes: 8);
      expect(mixed.setItem('other', '123'), isTrue);
      mixed.protect('keep');
      expect(mixed.setItem('keep', '1234'), isTrue);
      expect(mixed.entries.containsKey('other'), isFalse);
      expect(mixed.entries['keep'], '1234');
    });

    test('setItem evicts older entries when making room for a new one', () {
      final manager = StorageQuotaManager(quotaBytes: 10);
      expect(manager.setItem('a', '1234'), isTrue); // 5 bytes
      expect(manager.setItem('b', '5678'), isTrue); // 5 bytes, total 10
      expect(manager.getItem('a'), '1234'); // touch a
      expect(manager.setItem('c', 'xx'), isTrue); // needs 3 bytes; evicts b
      expect(manager.entries.containsKey('b'), isFalse);
      expect(manager.entries['a'], '1234');
      expect(manager.entries['c'], 'xx');
      expect(manager.usageBytes, lessThanOrEqualTo(10));
    });

    test('rejects writes that cannot fit and preserves prior state', () {
      final manager = StorageQuotaManager(quotaBytes: 6);
      expect(manager.setItem('k', '1234'), isTrue); // 5 bytes
      expect(manager.setItem('big', '12345678'), isFalse); // 11 bytes
      expect(manager.entries.containsKey('big'), isFalse);
      expect(manager.entries['k'], '1234');
      expect(manager.setItem('k', '1234567890'), isFalse); // 12 bytes
      expect(manager.entries['k'], '1234');
      expect(manager.usageBytes, 5);
    });

    test('setQuota immediately evicts to the new limit and clear resets', () {
      final manager = StorageQuotaManager(quotaBytes: 100);
      manager.setItem('a', '1');
      manager.setItem('b', '22');
      manager.setItem('c', '333');
      expect(manager.usageBytes, 9);
      expect(manager.setQuota(7), 1);
      expect(manager.quotaBytes, 7);
      expect(manager.usageBytes, lessThanOrEqualTo(7));

      final enforced = manager.enforceQuota(quotaBytes: 4);
      expect(enforced.bytesReclaimed, greaterThan(0));
      expect(manager.usageBytes, 4);
      manager.clear();
      expect(manager.entries, isEmpty);
      expect(manager.lastUsed, isEmpty);
      expect(manager.usageBytes, 0);
    });
  });

  group('browser_data snapshot estimation', () {
    test('estimates per-category bytes and quota status', () {
      final cookieA = 'sid=abc\texample.test\t/\t1';
      final cookieB = 'theme=dark\texample.test\t/\t0';
      final local = {'key1': 'value1', 'k2': 'v2'};
      final history = [
        {'url': 'https://example.test/', 'title': 'Home'},
      ];
      final cache = {
        'https://example.test/a.css': 'body { color: red; }',
      };
      final bookmarks = [
        {'url': 'https://example.test/', 'title': 'Example'},
      ];
      final data = <String, dynamic>{
        'cookies': [cookieA, cookieB],
        'localStorage': local,
        'history': history,
        'cache': cache,
        'bookmarks': bookmarks,
      };

      final report = StorageQuotaManager.analyzeBrowserData(
        data,
        quotaBytes: 100,
      );

      final expectedCookies = utf8ByteLength(cookieA) + utf8ByteLength(cookieB);
      final expectedLocal =
          storageEntryBytes('key1', 'value1') + storageEntryBytes('k2', 'v2');
      final expectedHistory = utf8ByteLength(jsonEncode(history));
      final expectedCache = utf8ByteLength(jsonEncode(cache));
      final expectedOther = utf8ByteLength(jsonEncode(bookmarks));

      expect(report.bytesFor(StorageCategory.cookies), expectedCookies);
      expect(report.entriesFor(StorageCategory.cookies), 2);
      expect(report.bytesFor(StorageCategory.localStorage), expectedLocal);
      expect(report.entriesFor(StorageCategory.localStorage), 2);
      expect(report.bytesFor(StorageCategory.history), expectedHistory);
      expect(report.entriesFor(StorageCategory.history), 1);
      expect(report.bytesFor(StorageCategory.cache), expectedCache);
      expect(report.entriesFor(StorageCategory.cache), 1);
      expect(report.bytesFor(StorageCategory.other), expectedOther);
      expect(report.entriesFor(StorageCategory.other), 1);

      final expectedTotal = expectedCookies +
          expectedLocal +
          expectedHistory +
          expectedCache +
          expectedOther;
      expect(report.totalBytes, expectedTotal);
      expect(report.quotaBytes, 100);
      expect(report.overQuota, isTrue);
      expect(report.usageFraction, greaterThan(1));
      expect(report.remainingBytes, 0);
      expect(report.categories, hasLength(StorageCategory.values.length));
      expect(report.toJson()['bytesByCategory'],
          containsPair('cookies', expectedCookies));
      expect(StorageQuotaManager.estimateBrowserDataBytes(data), expectedTotal);
      expect(
        StorageQuotaManager.estimateBrowserData(data, quotaBytes: 1000)
            .overQuota,
        isFalse,
      );
    });

    test('handles empty and non-quota snapshots without overflow', () {
      final empty = StorageQuotaManager.analyzeBrowserData({});
      expect(empty.totalBytes, 0);
      expect(empty.overQuota, isFalse);
      expect(empty.remainingBytes, defaultStorageQuotaBytes);
      expect(empty.formattedTotal, '0 B');
      expect(empty.formattedQuota, formatBytes(defaultStorageQuotaBytes));

      final snapshot = {
        'localStorage': [
          {'key': 'a', 'value': '1'},
          {'key': 'b', 'value': '22'},
        ],
      };
      final report = StorageQuotaManager.estimateBrowserData(snapshot);
      expect(report.bytesFor(StorageCategory.localStorage), 2 + 3);
      expect(report.entriesFor(StorageCategory.localStorage), 2);
      expect(report.overQuota, isFalse);
      expect(report.remainingBytes, defaultStorageQuotaBytes - 5);
    });
  });
}
