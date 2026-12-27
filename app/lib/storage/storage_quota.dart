/// Storage quota accounting, LRU eviction planning and browser-data size
/// estimation utilities for the Flutter shell.
///
/// Standalone pure Dart: no Flutter imports and no direct FFI dependency, so
/// the same logic can be unit tested and reused by the shell or sync layer.
library;

import 'dart:convert';

/// Default storage quota used by the engine and shell (5 MiB).
const int defaultStorageQuotaBytes = 5 * 1024 * 1024;

const int bytesPerKiB = 1024;
const int bytesPerMiB = 1024 * 1024;
const int bytesPerGiB = 1024 * 1024 * 1024;

/// High-level browser storage categories tracked by quota accounting.
enum StorageCategory {
  cookies,
  localStorage,
  history,
  cache,
  other,
}

/// UTF-8 byte length of [value]. Dart's `String.length` counts UTF-16 code
/// units, which undercounts multi-byte characters for storage quotas.
int utf8ByteLength(String value) => utf8.encode(value).length;

/// Approximate byte cost of one localStorage entry: UTF-8 key + value.
int storageEntryBytes(String key, String value) =>
    utf8ByteLength(key) + utf8ByteLength(value);

/// Total approximate UTF-8 bytes of a localStorage map.
int computeStorageUsageBytes(Map<String, String> entries) {
  var total = 0;
  entries.forEach((key, value) {
    total += storageEntryBytes(key, value);
  });
  return total;
}

/// Formats [bytes] using binary units (1024-based), e.g. `1.5 KB`.
String formatBytes(int bytes, {int decimals = 1}) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB', 'PB'];
  if (bytes < bytesPerKiB) return '$bytes B';
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= bytesPerKiB && unit < units.length - 1) {
    value /= bytesPerKiB;
    unit++;
  }
  final places = decimals < 0 ? 0 : decimals;
  return '${value.toStringAsFixed(places)} ${units[unit]}';
}

/// Alias for [formatBytes] with a descriptive name.
String formatByteSize(int bytes, {int decimals = 1}) =>
    formatBytes(bytes, decimals: decimals);

/// Classifies a storage key/top-level browser_data field into a category.
StorageCategory classifyStorageCategory(String key) {
  final normalized =
      key.trim().toLowerCase().replaceAll('_', '').replaceAll('-', '');
  if (normalized == 'cookie' || normalized == 'cookies') {
    return StorageCategory.cookies;
  }
  if (normalized == 'localstorage' ||
      normalized == 'sessionstorage' ||
      normalized == 'storage') {
    return StorageCategory.localStorage;
  }
  if (normalized == 'history' || normalized == 'historylog') {
    return StorageCategory.history;
  }
  if (normalized.contains('cache')) {
    return StorageCategory.cache;
  }
  return StorageCategory.other;
}

/// One entry selected for eviction by an [EvictionPlan].
class EvictionPlanEntry {
  final String key;
  final String value;
  final int bytes;
  final int lastUsed;
  final StorageCategory category;

  const EvictionPlanEntry({
    required this.key,
    required this.value,
    required this.bytes,
    required this.lastUsed,
    this.category = StorageCategory.localStorage,
  });

  Map<String, dynamic> toJson() => {
        'key': key,
        'value': value,
        'bytes': bytes,
        'lastUsed': lastUsed,
        'category': category.name,
      };
}

/// Preview (or result) of an LRU eviction pass. Planned entries are ordered
/// from least- to most-recently used.
class EvictionPlan {
  final int targetBytes;
  final int beforeBytes;
  final int afterBytes;
  final int bytesReclaimed;
  final List<EvictionPlanEntry> entries;
  final Set<String> protectedKeys;

  const EvictionPlan({
    required this.targetBytes,
    required this.beforeBytes,
    required this.afterBytes,
    required this.bytesReclaimed,
    required this.entries,
    this.protectedKeys = const {},
  });

  bool get withinQuota => afterBytes <= targetBytes;
  bool get isEmpty => entries.isEmpty;
  int get removedCount => entries.length;

  /// Alias for [entries].
  List<EvictionPlanEntry> get evicted => entries;

  List<String> get evictedKeys =>
      entries.map((e) => e.key).toList(growable: false);

  double get reclaimedFraction =>
      beforeBytes <= 0 ? 0 : bytesReclaimed / beforeBytes;

  Map<String, dynamic> toJson() => {
        'targetBytes': targetBytes,
        'beforeBytes': beforeBytes,
        'afterBytes': afterBytes,
        'bytesReclaimed': bytesReclaimed,
        'withinQuota': withinQuota,
        'protectedKeys': protectedKeys.toList()..sort(),
        'entries': entries.map((e) => e.toJson()).toList(growable: false),
      };
}

/// Estimated bytes and entry count for one [StorageCategory].
class StorageCategoryUsage {
  final StorageCategory category;
  final int bytes;
  final int entries;

  const StorageCategoryUsage({
    required this.category,
    required this.bytes,
    required this.entries,
  });

  Map<String, dynamic> toJson() => {
        'category': category.name,
        'bytes': bytes,
        'entries': entries,
      };
}

/// Result of estimating a `browser_data.json`-shaped snapshot against a quota.
class StorageUsageReport {
  final int totalBytes;
  final int quotaBytes;
  final Map<StorageCategory, int> bytesByCategory;
  final Map<StorageCategory, int> entriesByCategory;

  const StorageUsageReport({
    required this.totalBytes,
    required this.quotaBytes,
    required this.bytesByCategory,
    required this.entriesByCategory,
  });

  bool get overQuota => totalBytes > quotaBytes;
  int get remainingBytes =>
      totalBytes >= quotaBytes ? 0 : quotaBytes - totalBytes;

  double get usageFraction {
    if (quotaBytes <= 0) return totalBytes > 0 ? 1 : 0;
    return totalBytes / quotaBytes;
  }

  int bytesFor(StorageCategory category) => bytesByCategory[category] ?? 0;
  int entriesFor(StorageCategory category) =>
      entriesByCategory[category] ?? 0;

  List<StorageCategoryUsage> get categories => [
        for (final category in StorageCategory.values)
          StorageCategoryUsage(
            category: category,
            bytes: bytesFor(category),
            entries: entriesFor(category),
          ),
      ];

  String get formattedTotal => formatBytes(totalBytes);
  String get formattedQuota => formatBytes(quotaBytes);

  Map<String, dynamic> toJson() => {
        'totalBytes': totalBytes,
        'quotaBytes': quotaBytes,
        'overQuota': overQuota,
        'usageFraction': usageFraction,
        'bytesByCategory': {
          for (final entry in bytesByCategory.entries)
            entry.key.name: entry.value,
        },
        'entriesByCategory': {
          for (final entry in entriesByCategory.entries)
            entry.key.name: entry.value,
        },
      };
}

class _Measure {
  final int bytes;
  final int entries;
  const _Measure(this.bytes, this.entries);
}

/// Quota manager for a `Map<String, String>` storage namespace with LRU
/// metadata. Direct mutations of [entries] are supported; call [touch] (or
/// [getItem]) when reads should refresh the LRU order.
class StorageQuotaManager {
  final Map<String, String> entries;
  final Map<String, int> lastUsed;
  final Set<String> protectedKeys;
  int quotaBytes;
  int _clock;

  StorageQuotaManager({
    Map<String, String>? entries,
    Map<String, int>? lastUsed,
    Set<String>? protectedKeys,
    int quotaBytes = defaultStorageQuotaBytes,
  })  : entries = Map<String, String>.from(entries ?? const {}),
        lastUsed = Map<String, int>.from(lastUsed ?? const {}),
        protectedKeys = Set<String>.from(protectedKeys ?? const {}),
        quotaBytes = quotaBytes < 0 ? 0 : quotaBytes,
        _clock = 0 {
    var maxTick = 0;
    for (final key in this.entries.keys) {
      final tick = this.lastUsed[key] ?? 0;
      if (tick > maxTick) maxTick = tick;
    }
    for (final tick in this.lastUsed.values) {
      if (tick > maxTick) maxTick = tick;
    }
    _clock = maxTick;
  }

  static int entryBytes(String key, String value) =>
      storageEntryBytes(key, value);

  static int usageBytesOf(Map<String, String> entries) =>
      computeStorageUsageBytes(entries);

  /// Alias for [usageBytesOf].
  static int computeUsageBytes(Map<String, String> entries) =>
      computeStorageUsageBytes(entries);

  int get usageBytes => computeStorageUsageBytes(entries);
  int get totalBytes => usageBytes;
  int get entryCount => entries.length;
  double get usageFraction {
    if (quotaBytes <= 0) return usageBytes > 0 ? 1 : 0;
    return usageBytes / quotaBytes;
  }

  bool get overQuota => usageBytes > quotaBytes;
  String get formattedUsage => formatBytes(usageBytes);
  String get formattedQuota => formatBytes(quotaBytes);

  int _nextTick() => ++_clock;

  /// Refreshes the LRU timestamp for [key] if it exists.
  bool touch(String key) {
    if (!entries.containsKey(key)) {
      lastUsed.remove(key);
      return false;
    }
    lastUsed[key] = _nextTick();
    return true;
  }

  /// Reads [key] and refreshes its LRU timestamp.
  String? getItem(String key) {
    if (!entries.containsKey(key)) return null;
    lastUsed[key] = _nextTick();
    return entries[key];
  }

  bool containsKey(String key) => entries.containsKey(key);

  /// Protects (or unprotects) [key] from automatic LRU eviction.
  void protect(String key, [bool protected = true]) {
    if (protected) {
      protectedKeys.add(key);
    } else {
      protectedKeys.remove(key);
    }
  }

  void unprotect(String key) => protectedKeys.remove(key);
  bool isProtected(String key) => protectedKeys.contains(key);

  /// Least-recently-used key, optionally skipping protected keys.
  String? oldestKey({bool includeProtected = true}) {
    String? bestKey;
    var bestTick = 1 << 62;
    for (final key in entries.keys) {
      if (!includeProtected && protectedKeys.contains(key)) continue;
      final tick = lastUsed[key] ?? 0;
      if (bestKey == null ||
          tick < bestTick ||
          (tick == bestTick && key.compareTo(bestKey) < 0)) {
        bestKey = key;
        bestTick = tick;
      }
    }
    return bestKey;
  }

  /// Computes an eviction preview without mutating [entries].
  EvictionPlan planEviction(
    int targetBytes, {
    Set<String>? protectedKeys,
  }) {
    final target = targetBytes < 0 ? 0 : targetBytes;
    final protected = <String>{...this.protectedKeys, ...?protectedKeys};
    final before = usageBytes;
    final sortedKeys = entries.keys.toList()
      ..sort((a, b) {
        final ta = lastUsed[a] ?? 0;
        final tb = lastUsed[b] ?? 0;
        final tickCmp = ta.compareTo(tb);
        return tickCmp != 0 ? tickCmp : a.compareTo(b);
      });

    var remaining = before;
    var reclaimed = 0;
    final planned = <EvictionPlanEntry>[];
    for (final key in sortedKeys) {
      if (remaining <= target) break;
      if (protected.contains(key)) continue;
      final value = entries[key]!;
      final bytes = storageEntryBytes(key, value);
      planned.add(EvictionPlanEntry(
        key: key,
        value: value,
        bytes: bytes,
        lastUsed: lastUsed[key] ?? 0,
      ));
      remaining -= bytes;
      if (remaining < 0) remaining = 0;
      reclaimed += bytes;
    }
    return EvictionPlan(
      targetBytes: target,
      beforeBytes: before,
      afterBytes: before - reclaimed,
      bytesReclaimed: reclaimed,
      entries: List<EvictionPlanEntry>.unmodifiable(planned),
      protectedKeys: Set<String>.unmodifiable(protected),
    );
  }

  /// Alias for [planEviction].
  EvictionPlan previewEviction(
    int targetBytes, {
    Set<String>? protectedKeys,
  }) =>
      planEviction(targetBytes, protectedKeys: protectedKeys);

  /// Evicts least-recently-used non-protected entries until usage is at or
  /// below [targetBytes]. Returns the number of removed entries. When
  /// [dryRun] is true nothing is mutated but the planned count is returned.
  int evictTo(
    int targetBytes, {
    Set<String>? protectedKeys,
    bool dryRun = false,
  }) {
    final plan = planEviction(targetBytes, protectedKeys: protectedKeys);
    if (!dryRun) {
      for (final entry in plan.entries) {
        entries.remove(entry.key);
        lastUsed.remove(entry.key);
      }
    }
    return plan.entries.length;
  }

  /// Applies LRU eviction against [quotaBytes] (or an override) and returns
  /// the plan describing what was removed.
  EvictionPlan enforceQuota({
    int? quotaBytes,
    Set<String>? protectedKeys,
  }) {
    final target = (quotaBytes ?? this.quotaBytes) < 0
        ? 0
        : (quotaBytes ?? this.quotaBytes);
    final plan = planEviction(target, protectedKeys: protectedKeys);
    for (final entry in plan.entries) {
      entries.remove(entry.key);
      lastUsed.remove(entry.key);
    }
    return plan;
  }

  /// Updates [quotaBytes] and enforces it immediately. Returns evicted count.
  int setQuota(int bytes) {
    quotaBytes = bytes < 0 ? 0 : bytes;
    return evictTo(quotaBytes);
  }

  /// Writes `key = value`, evicting LRU non-protected entries if needed to
  /// fit the quota. Returns `false` (leaving entries untouched) if the write
  /// cannot fit. Protected keys are never evicted and may exceed the quota.
  bool setItem(String key, String value, {int? quotaBytes}) {
    final target = quotaBytes == null
        ? this.quotaBytes
        : (quotaBytes < 0 ? 0 : quotaBytes);
    final isProtected = protectedKeys.contains(key);
    final previous = entries[key];
    final previousTick = lastUsed[key];
    final newEntryBytes = storageEntryBytes(key, value);
    final baseWithoutKey =
        usageBytes - (previous == null ? 0 : storageEntryBytes(key, previous));

    if (!isProtected && baseWithoutKey + newEntryBytes > target) {
      if (newEntryBytes > target) return false;
      final budgetForExisting = target - newEntryBytes;
      final candidates = entries.keys
          .where((k) => k != key && !protectedKeys.contains(k))
          .toList()
        ..sort((a, b) {
          final ta = lastUsed[a] ?? 0;
          final tb = lastUsed[b] ?? 0;
          final tickCmp = ta.compareTo(tb);
          return tickCmp != 0 ? tickCmp : a.compareTo(b);
        });
      var remaining = baseWithoutKey;
      final toEvict = <String>[];
      for (final candidate in candidates) {
        if (remaining <= budgetForExisting) break;
        toEvict.add(candidate);
        remaining -= storageEntryBytes(candidate, entries[candidate]!);
      }
      if (remaining > budgetForExisting) {
        return false;
      }
      for (final candidate in toEvict) {
        entries.remove(candidate);
        lastUsed.remove(candidate);
      }
    }

    entries[key] = value;
    lastUsed[key] = _nextTick();
    if (usageBytes > target) {
      // Protected keys remain; evict other non-protected LRU entries to make
      // as much room as possible. A non-protected write must fit exactly.
      final postPlan = planEviction(target);
      for (final entry in postPlan.entries) {
        entries.remove(entry.key);
        lastUsed.remove(entry.key);
      }
      if (!isProtected && usageBytes > target) {
        // Defensive rollback; pre-computation above should prevent this.
        if (previous == null) {
          entries.remove(key);
        } else {
          entries[key] = previous;
        }
        if (previousTick == null) {
          lastUsed.remove(key);
        } else {
          lastUsed[key] = previousTick;
        }
        return false;
      }
    }
    return true;
  }

  /// Alias for [setItem].
  bool put(String key, String value, {int? quotaBytes}) =>
      setItem(key, value, quotaBytes: quotaBytes);

  bool removeItem(String key) {
    lastUsed.remove(key);
    return entries.remove(key) != null;
  }

  void clear() {
    entries.clear();
    lastUsed.clear();
  }

  Map<String, String> snapshot() => Map<String, String>.from(entries);

  Map<String, dynamic> toJson() => {
        'entries': Map<String, String>.from(entries),
        'bytes': usageBytes,
        'quotaBytes': quotaBytes,
        'lastUsed': Map<String, int>.from(lastUsed),
        'protectedKeys': protectedKeys.toList()..sort(),
      };

  // -------------------------------------------------------------------------
  // browser_data.json snapshot estimation
  // -------------------------------------------------------------------------

  static _Measure _measureJsonValue(dynamic value) {
    if (value == null) return const _Measure(0, 0);
    final bytes = utf8ByteLength(jsonEncode(value));
    final entries = value is List
        ? value.length
        : value is Map
            ? value.length
            : 1;
    return _Measure(bytes, entries);
  }

  static _Measure _measureCookies(dynamic value) {
    if (value == null) return const _Measure(0, 0);
    if (value is List) {
      var bytes = 0;
      for (final item in value) {
        bytes += item is String
            ? utf8ByteLength(item)
            : utf8ByteLength(jsonEncode(item));
      }
      return _Measure(bytes, value.length);
    }
    if (value is Map) {
      var bytes = 0;
      value.forEach((k, v) {
        final vs = v is String ? v : jsonEncode(v);
        bytes += storageEntryBytes('$k', vs);
      });
      return _Measure(bytes, value.length);
    }
    final text = '$value';
    return _Measure(utf8ByteLength(text), text.isEmpty ? 0 : 1);
  }

  static _Measure _measureLocalStorage(dynamic value) {
    if (value == null) return const _Measure(0, 0);
    if (value is Map) {
      var bytes = 0;
      value.forEach((k, v) {
        final vs = v is String ? v : jsonEncode(v);
        bytes += storageEntryBytes('$k', vs);
      });
      return _Measure(bytes, value.length);
    }
    if (value is List) {
      var bytes = 0;
      for (final item in value) {
        if (item is Map && item.containsKey('key')) {
          final k = '${item['key'] ?? ''}';
          final v = item['value'];
          bytes += storageEntryBytes(k, v is String ? v : '${v ?? ''}');
        } else {
          bytes += utf8ByteLength(jsonEncode(item));
        }
      }
      return _Measure(bytes, value.length);
    }
    final text = '$value';
    return _Measure(utf8ByteLength(text), text.isEmpty ? 0 : 1);
  }

  static _Measure _measureBrowserValue(String key, dynamic value) {
    switch (classifyStorageCategory(key)) {
      case StorageCategory.cookies:
        return _measureCookies(value);
      case StorageCategory.localStorage:
        return _measureLocalStorage(value);
      case StorageCategory.history:
      case StorageCategory.cache:
      case StorageCategory.other:
        return _measureJsonValue(value);
    }
  }

  /// Estimates a `browser_data.json` snapshot's bytes per storage category.
  static StorageUsageReport analyzeBrowserData(
    Map<String, dynamic> browserData, {
    int quotaBytes = defaultStorageQuotaBytes,
  }) {
    final bytesByCategory = <StorageCategory, int>{
      for (final category in StorageCategory.values) category: 0,
    };
    final entriesByCategory = <StorageCategory, int>{
      for (final category in StorageCategory.values) category: 0,
    };
    var total = 0;
    browserData.forEach((key, value) {
      final category = classifyStorageCategory(key);
      final measured = _measureBrowserValue(key, value);
      bytesByCategory[category] =
          (bytesByCategory[category] ?? 0) + measured.bytes;
      entriesByCategory[category] =
          (entriesByCategory[category] ?? 0) + measured.entries;
      total += measured.bytes;
    });
    return StorageUsageReport(
      totalBytes: total,
      quotaBytes: quotaBytes < 0 ? 0 : quotaBytes,
      bytesByCategory: Map<StorageCategory, int>.unmodifiable(bytesByCategory),
      entriesByCategory:
          Map<StorageCategory, int>.unmodifiable(entriesByCategory),
    );
  }

  /// Alias for [analyzeBrowserData].
  static StorageUsageReport estimateBrowserData(
    Map<String, dynamic> browserData, {
    int quotaBytes = defaultStorageQuotaBytes,
  }) =>
      analyzeBrowserData(browserData, quotaBytes: quotaBytes);

  /// Total estimated bytes for a `browser_data.json` snapshot.
  static int estimateBrowserDataBytes(Map<String, dynamic> browserData) =>
      analyzeBrowserData(browserData).totalBytes;
}
