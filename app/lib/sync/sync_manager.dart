import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Version of the sync payload format understood by this build.
const int kSyncPayloadVersion = 1;

/// Error raised for any sync failure (network, HTTP, invalid payload, file).
///
/// Messages are intended to be shown directly to the user and never contain
/// auth tokens or saved passwords.
class SyncException implements Exception {
  final String message;

  const SyncException(this.message);

  @override
  String toString() => message;
}

/// Plain-data snapshot of the user's browser state that can be synced between
/// devices or exported to / imported from a JSON file.
///
/// JSON keys match the existing `browser_data.json` layout:
/// `bookmarks`, `history`, `passwords`, `searchEngine`, `zoom`, `extensions`,
/// plus sync metadata (`version`, `updatedAt`).
class SyncSnapshot {
  final int version;
  final DateTime updatedAt;
  final List<Map<String, String>> bookmarks;
  final List<Map<String, dynamic>> history;
  final List<Map<String, String>> savedPasswords;
  final String searchEngine;
  final double zoom;
  final List<Map<String, dynamic>> extensions;

  SyncSnapshot({
    this.version = kSyncPayloadVersion,
    DateTime? updatedAt,
    List<Map<String, String>> bookmarks = const [],
    List<Map<String, dynamic>> history = const [],
    List<Map<String, String>> savedPasswords = const [],
    this.searchEngine = 'duckduckgo',
    double zoom = 1.0,
    List<Map<String, dynamic>> extensions = const [],
  })  : updatedAt = (updatedAt ?? DateTime.now()).toUtc(),
        bookmarks = _copyStringMaps(bookmarks),
        history = _copyDynamicMaps(history),
        savedPasswords = _copyStringMaps(savedPasswords),
        zoom = zoom.clamp(0.5, 2.0).toDouble(),
        extensions = _copyDynamicMaps(extensions);

  /// Alias matching the `passwords` key in `browser_data.json`.
  List<Map<String, String>> get passwords => savedPasswords;

  /// Empty snapshot (epoch timestamp) used when a remote has no data yet.
  factory SyncSnapshot.empty() => SyncSnapshot(
        updatedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      );

  /// Parses a plain JSON-compatible map. Missing keys fall back to defaults.
  ///
  /// When [requireVersion] is true the map must contain a supported integer
  /// `version` field (used for remote payload validation).
  factory SyncSnapshot.fromJson(
    Map<String, dynamic> json, {
    bool requireVersion = false,
  }) {
    if (requireVersion || json.containsKey('version')) {
      if (!json.containsKey('version')) {
        throw const FormatException('Invalid sync payload: missing "version"');
      }
      final rawVersion = json['version'];
      if (rawVersion is! int) {
        throw const FormatException(
            'Invalid sync payload: "version" must be an integer');
      }
      if (rawVersion < 1 || rawVersion > kSyncPayloadVersion) {
        throw FormatException(
            'Unsupported sync payload version $rawVersion '
            '(supported: $kSyncPayloadVersion)');
      }
    }

    final rawBookmarks = _listField(json, 'bookmarks');
    final rawHistory = _listField(json, 'history');
    final rawPasswords =
        _listField(json, 'passwords', alias: 'savedPasswords');
    final rawExtensions = _listField(json, 'extensions');

    final version = json['version'] is int
        ? (json['version'] as int)
        : kSyncPayloadVersion;

    final updatedAt = _parseTime(json['updatedAt']) ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

    final searchEngine = json['searchEngine'] is String &&
            (json['searchEngine'] as String).trim().isNotEmpty
        ? json['searchEngine'] as String
        : 'duckduckgo';
    final zoom = json['zoom'] is num
        ? (json['zoom'] as num).toDouble()
        : 1.0;

    return SyncSnapshot(
      version: version,
      updatedAt: updatedAt,
      bookmarks: rawBookmarks.map(_stringMap).toList(),
      history: rawHistory.map(_dynamicMap).toList(),
      savedPasswords: rawPasswords.map(_stringMap).toList(),
      searchEngine: searchEngine,
      zoom: zoom,
      extensions: rawExtensions.map(_dynamicMap).toList(),
    );
  }

  /// Builds a snapshot from a decoded sync payload with version validation.
  static SyncSnapshot fromPayload(dynamic decoded,
      {bool requireVersion = true}) {
    if (decoded is! Map) {
      throw const FormatException(
          'Invalid sync payload: expected a JSON object');
    }
    final map = _dynamicMap(decoded);
    return SyncSnapshot.fromJson(map, requireVersion: requireVersion);
  }

  /// Plain JSON-compatible map suitable for `jsonEncode`.
  Map<String, dynamic> toJson() => {
        'version': version,
        'updatedAt': updatedAt.toUtc().toIso8601String(),
        'bookmarks': bookmarks.map((e) => Map<String, String>.from(e)).toList(),
        'history':
            history.map((e) => Map<String, dynamic>.from(e)).toList(),
        'passwords':
            savedPasswords.map((e) => Map<String, String>.from(e)).toList(),
        'searchEngine': searchEngine,
        'zoom': zoom,
        'extensions':
            extensions.map((e) => Map<String, dynamic>.from(e)).toList(),
      };

  /// Subset of `browser_data.json` keys owned by sync.
  Map<String, dynamic> toLocalData() => {
        'bookmarks': bookmarks.map((e) => Map<String, String>.from(e)).toList(),
        'history':
            history.map((e) => Map<String, dynamic>.from(e)).toList(),
        'passwords':
            savedPasswords.map((e) => Map<String, String>.from(e)).toList(),
        'searchEngine': searchEngine,
        'zoom': zoom,
        'extensions':
            extensions.map((e) => Map<String, dynamic>.from(e)).toList(),
      };

  SyncSnapshot copyWith({
    int? version,
    DateTime? updatedAt,
    List<Map<String, String>>? bookmarks,
    List<Map<String, dynamic>>? history,
    List<Map<String, String>>? savedPasswords,
    String? searchEngine,
    double? zoom,
    List<Map<String, dynamic>>? extensions,
  }) {
    return SyncSnapshot(
      version: version ?? this.version,
      updatedAt: updatedAt ?? this.updatedAt,
      bookmarks: bookmarks ?? this.bookmarks,
      history: history ?? this.history,
      savedPasswords: savedPasswords ?? this.savedPasswords,
      searchEngine: searchEngine ?? this.searchEngine,
      zoom: zoom ?? this.zoom,
      extensions: extensions ?? this.extensions,
    );
  }
}

/// Result of a [SyncManager.sync] run.
enum SyncOutcome {
  /// Remote and local were already identical; nothing was uploaded.
  upToDate,

  /// Local changes (or a brand-new remote) were uploaded.
  uploaded,

  /// Remote changes were merged with local changes and the result uploaded.
  mergedAndUploaded,

  /// Remote changes were pulled; local was already a superset so nothing needed
  /// to be uploaded.
  downloaded,
}

class SyncResult {
  final SyncSnapshot snapshot;
  final SyncOutcome outcome;
  final bool remoteExisted;
  final bool pushed;
  final bool changed;

  const SyncResult({
    required this.snapshot,
    required this.outcome,
    required this.remoteExisted,
    required this.pushed,
    required this.changed,
  });

  int get bookmarks => snapshot.bookmarks.length;
  int get history => snapshot.history.length;
  int get passwords => snapshot.savedPasswords.length;
  int get extensions => snapshot.extensions.length;
  DateTime get updatedAt => snapshot.updatedAt;

  Map<String, int> get counts => {
        'bookmarks': bookmarks,
        'history': history,
        'passwords': passwords,
        'extensions': extensions,
      };

  String get statusMessage {
    switch (outcome) {
      case SyncOutcome.upToDate:
        return 'Already up to date';
      case SyncOutcome.uploaded:
        return remoteExisted
            ? 'Uploaded local changes'
            : 'Uploaded data to new sync location';
      case SyncOutcome.mergedAndUploaded:
        return 'Merged local and remote changes';
      case SyncOutcome.downloaded:
        return 'Downloaded remote changes';
    }
  }
}

/// Manual / remote sync manager using only `dart:io` and `dart:convert`.
///
/// The manager never mutates the supplied local snapshot, so a network failure
/// can never lose local data. Tokens are only sent in the `Authorization`
/// header and are never logged or embedded in error messages.
class SyncManager {
  /// Optional default endpoint used when the per-call endpoint is null.
  final Uri? endpoint;

  /// Optional default bearer token used when the per-call token is null.
  final String? token;

  /// Timeout for each network phase (connect, request, response body).
  final Duration timeout;

  SyncManager({
    this.endpoint,
    this.token,
    this.timeout = const Duration(seconds: 15),
  });

  /// GETs and parses the remote snapshot.
  ///
  /// A 404, 204, or empty body yields an empty snapshot (treated as new).
  Future<SyncSnapshot> pull(Uri? endpoint, {String? token}) async {
    final remote = await _fetchRemote(_resolveEndpoint(endpoint), token);
    return remote ?? SyncSnapshot.empty();
  }

  /// PUTs [snapshot] as JSON to the endpoint.
  Future<SyncSnapshot> push(
      Uri? endpoint, SyncSnapshot snapshot, {String? token}) async {
    await _putRemote(_resolveEndpoint(endpoint), snapshot, token);
    return snapshot;
  }

  /// Pulls remote data, merges it with [local], and pushes the merged snapshot
  /// if the remote is missing or differs.
  ///
  /// Throws [SyncException] on network, HTTP, or payload errors. The caller's
  /// [local] snapshot is never modified.
  Future<SyncResult> sync(
      Uri? endpoint, SyncSnapshot local, {String? token}) async {
    final uri = _resolveEndpoint(endpoint);
    final remote = await _fetchRemote(uri, token);
    final remoteExisted = remote != null;

    final SyncSnapshot merged;
    if (remote == null) {
      merged = local.copyWith(
        version: kSyncPayloadVersion,
        updatedAt: DateTime.now().toUtc(),
      );
    } else {
      merged = mergeSnapshots(local, remote);
    }

    final remoteChanged = remote == null || !sameSnapshotData(merged, remote);
    final localChanged = !sameSnapshotData(merged, local);

    var pushed = false;
    if (remoteChanged) {
      await _putRemote(uri, merged, token);
      pushed = true;
    }

    final SyncOutcome outcome;
    if (!remoteExisted) {
      outcome = SyncOutcome.uploaded;
    } else if (remoteChanged) {
      outcome = localChanged
          ? SyncOutcome.mergedAndUploaded
          : SyncOutcome.uploaded;
    } else {
      outcome = localChanged ? SyncOutcome.downloaded : SyncOutcome.upToDate;
    }

    return SyncResult(
      snapshot: merged,
      outcome: outcome,
      remoteExisted: remoteExisted,
      pushed: pushed,
      changed: remoteChanged || localChanged,
    );
  }

  /// Writes [snapshot] as pretty-printed JSON to [path].
  Future<void> exportToFile(String path, SyncSnapshot snapshot) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) {
      throw const SyncException('Enter a file path to export');
    }
    try {
      final file = File(trimmed);
      await file.parent.create(recursive: true);
      await file.writeAsString(
          const JsonEncoder.withIndent('  ').convert(snapshot.toJson()));
    } on FileSystemException catch (e) {
      throw SyncException('Could not write sync file "$trimmed": ${e.message}');
    }
  }

  /// Reads a snapshot JSON file from [path]. Accepts snapshots exported by
  /// [exportToFile] as well as `browser_data.json`-shaped files.
  Future<SyncSnapshot> importFromFile(String path) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) {
      throw const SyncException('Enter a file path to import');
    }
    final file = File(trimmed);
    if (!await file.exists()) {
      throw SyncException('Sync file not found: $trimmed');
    }
    String text;
    try {
      text = await file.readAsString();
    } on FileSystemException catch (e) {
      throw SyncException('Could not read sync file "$trimmed": ${e.message}');
    }
    if (text.trim().isEmpty) {
      throw SyncException('Sync file is empty: $trimmed');
    }
    final dynamic decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (e) {
      throw SyncException('Invalid JSON in sync file "$trimmed": ${e.message}');
    }
    try {
      final snapshot = SyncSnapshot.fromPayload(decoded, requireVersion: false);
      return snapshot.copyWith(version: kSyncPayloadVersion);
    } on FormatException catch (e) {
      throw SyncException(e.message);
    }
  }

  Uri _resolveEndpoint(Uri? endpoint) {
    final uri = endpoint ?? this.endpoint;
    if (uri == null) {
      throw const SyncException('No sync endpoint configured');
    }
    if (!uri.hasScheme || (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw SyncException(
          'Sync endpoint must be an http:// or https:// URL (got "$uri")');
    }
    if (uri.host.isEmpty) {
      throw const SyncException('Sync endpoint is missing a host');
    }
    return uri;
  }

  String? _authToken(String? explicit) {
    final value = (explicit ?? token)?.trim();
    if (value == null || value.isEmpty) return null;
    return value;
  }

  Future<SyncSnapshot?> _fetchRemote(Uri uri, String? explicitToken) async {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..idleTimeout = timeout;
    try {
      final request = await client.getUrl(uri).timeout(timeout);
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final auth = _authToken(explicitToken);
      if (auth != null) {
        request.headers
            .set(HttpHeaders.authorizationHeader, 'Bearer $auth');
      }
      final response = await request.close().timeout(timeout);
      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);

      final status = response.statusCode;
      if (status == HttpStatus.notFound || status == HttpStatus.noContent) {
        return null;
      }
      if (status < 200 || status >= 300) {
        throw SyncException(_httpErrorMessage(status));
      }
      if (body.trim().isEmpty) return null;

      final dynamic decoded;
      try {
        decoded = jsonDecode(body);
      } on FormatException catch (e) {
        throw SyncException(
            'Sync server returned invalid JSON (HTTP $status): ${e.message}');
      }
      if (decoded == null) return null;
      try {
        return SyncSnapshot.fromPayload(decoded, requireVersion: true);
      } on FormatException catch (e) {
        throw SyncException(e.message);
      }
    } on SyncException {
      rethrow;
    } on TimeoutException {
      throw SyncException(
          'Sync request timed out after ${timeout.inSeconds}s');
    } on SocketException catch (e) {
      throw SyncException('Could not reach sync server: ${e.message}');
    } on HandshakeException catch (e) {
      throw SyncException('TLS handshake failed: ${e.message}');
    } on HttpException catch (e) {
      throw SyncException('Sync request failed: ${e.message}');
    } on IOException catch (e) {
      throw SyncException('Sync network error: $e');
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _putRemote(
      Uri uri, SyncSnapshot snapshot, String? explicitToken) async {
    final client = HttpClient()
      ..connectionTimeout = timeout
      ..idleTimeout = timeout;
    try {
      final request = await client.putUrl(uri).timeout(timeout);
      request.headers.contentType =
          ContentType('application', 'json', charset: 'utf-8');
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final auth = _authToken(explicitToken);
      if (auth != null) {
        request.headers
            .set(HttpHeaders.authorizationHeader, 'Bearer $auth');
      }
      request.add(utf8.encode(jsonEncode(snapshot.toJson())));
      final response = await request.close().timeout(timeout);
      final status = response.statusCode;
      // Drain the body so the connection can close cleanly.
      await response.drain<void>().timeout(timeout);
      if (status < 200 || status >= 300) {
        throw SyncException(_httpErrorMessage(status));
      }
    } on SyncException {
      rethrow;
    } on TimeoutException {
      throw SyncException(
          'Sync upload timed out after ${timeout.inSeconds}s');
    } on SocketException catch (e) {
      throw SyncException('Could not reach sync server: ${e.message}');
    } on HandshakeException catch (e) {
      throw SyncException('TLS handshake failed: ${e.message}');
    } on HttpException catch (e) {
      throw SyncException('Sync upload failed: ${e.message}');
    } on IOException catch (e) {
      throw SyncException('Sync network error: $e');
    } finally {
      client.close(force: true);
    }
  }

  String _httpErrorMessage(int status) {
    switch (status) {
      case HttpStatus.unauthorized:
        return 'Sync server rejected the token (HTTP 401)';
      case HttpStatus.forbidden:
        return 'Sync server refused access (HTTP 403)';
      case HttpStatus.notFound:
        return 'Sync endpoint not found (HTTP 404)';
      case HttpStatus.methodNotAllowed:
        return 'Sync endpoint does not allow this method (HTTP 405)';
      case HttpStatus.requestEntityTooLarge:
        return 'Sync payload is too large for the server (HTTP 413)';
      default:
        if (status >= 500) {
          return 'Sync server error (HTTP $status). Try again later.';
        }
        return 'Sync server returned HTTP $status';
    }
  }
}

/// Merges two snapshots. List data is unioned/deduped; settings are taken from
/// whichever snapshot has the newer [SyncSnapshot.updatedAt] timestamp.
SyncSnapshot mergeSnapshots(SyncSnapshot local, SyncSnapshot remote) {
  final newer = remote.updatedAt.isAfter(local.updatedAt) ? remote : local;
  return SyncSnapshot(
    version: kSyncPayloadVersion,
    updatedAt: DateTime.now().toUtc(),
    bookmarks: mergeBookmarks(local.bookmarks, remote.bookmarks),
    history: mergeHistory(local.history, remote.history),
    savedPasswords:
        mergePasswords(local.savedPasswords, remote.savedPasswords),
    searchEngine: newer.searchEngine,
    zoom: newer.zoom,
    extensions: mergeExtensions(local.extensions, remote.extensions),
  );
}

/// Compares the data portions of two snapshots (ignoring version/updatedAt).
bool sameSnapshotData(SyncSnapshot a, SyncSnapshot b) {
  return jsonEncode(a.toLocalData()) == jsonEncode(b.toLocalData());
}

/// Merges bookmark lists by URL; newer entry wins, result is newest first.
List<Map<String, String>> mergeBookmarks(
  List<Map<String, String>> first,
  List<Map<String, String>> second,
) {
  final merged = _mergeEntries(
    first.map((e) => Map<String, dynamic>.from(e)).toList(),
    second.map((e) => Map<String, dynamic>.from(e)).toList(),
    (m) => _nonEmpty(m['url']),
  );
  return merged.map(_stringMap).toList();
}

/// Merges history by URL keeping the most recent entry per URL, newest first,
/// capped at 200 entries.
List<Map<String, dynamic>> mergeHistory(
  List<Map<String, dynamic>> first,
  List<Map<String, dynamic>> second,
) {
  const cap = 200;
  return _mergeEntries(
    first,
    second,
    (m) => _nonEmpty(m['url']),
    cap: cap,
  );
}

/// Merges saved passwords by `host + username`; latest wins, capped at 100.
List<Map<String, String>> mergePasswords(
  List<Map<String, String>> first,
  List<Map<String, String>> second,
) {
  const cap = 100;
  final merged = _mergeEntries(
    first.map((e) => Map<String, dynamic>.from(e)).toList(),
    second.map((e) => Map<String, dynamic>.from(e)).toList(),
    (m) {
      final host = _nonEmpty(m['host'])?.toLowerCase();
      if (host == null) return null;
      final user = (m['username'] ?? '').toString();
      return '$host\u0000$user';
    },
    cap: cap,
  );
  return merged.map(_stringMap).toList();
}

/// Merges extensions by `id`; latest wins, result is newest first.
List<Map<String, dynamic>> mergeExtensions(
  List<Map<String, dynamic>> first,
  List<Map<String, dynamic>> second,
) {
  return _mergeEntries(
    first,
    second,
    (m) {
      final id = _nonEmpty(m['id']);
      return id == null ? null : id;
    },
  );
}

// ---------------------------------------------------------------------------
// Merge helpers
// ---------------------------------------------------------------------------

class _MergedEntry {
  Map<String, dynamic> value;
  DateTime? time;
  final int seq;

  _MergedEntry(this.value, this.time, this.seq);
}

List<Map<String, dynamic>> _mergeEntries(
  List<Map<String, dynamic>> first,
  List<Map<String, dynamic>> second,
  String? Function(Map<String, dynamic>) keyOf, {
  int? cap,
  bool sortByTime = true,
}) {
  final byKey = <String, _MergedEntry>{};
  var seq = 0;

  void addAll(List<Map<String, dynamic>> items, int sourceIndex) {
    for (final raw in items) {
      final item = Map<String, dynamic>.from(raw);
      final key = keyOf(item);
      if (key == null) continue;
      final time = _entryTime(item);
      final previous = byKey[key];
      if (previous == null) {
        byKey[key] = _MergedEntry(item, time, seq++);
        continue;
      }
      if (_incomingWins(previous.time, time, previous: sourceIndex == 0)) {
        // Keep the original insertion slot so untimestamped lists stay stable.
        byKey[key] = _MergedEntry(item, time ?? previous.time, previous.seq);
      }
    }
  }

  addAll(first, 0);
  addAll(second, 1);

  var entries = byKey.values.toList();
  if (sortByTime) {
    entries.sort((a, b) {
      final at = a.time;
      final bt = b.time;
      if (at != null && bt != null) {
        final cmp = bt.compareTo(at);
        if (cmp != 0) return cmp;
      } else if (at != null) {
        return -1;
      } else if (bt != null) {
        return 1;
      }
      return a.seq.compareTo(b.seq);
    });
  } else {
    entries.sort((a, b) => a.seq.compareTo(b.seq));
  }

  if (cap != null && entries.length > cap) {
    entries = entries.sublist(0, cap);
  }
  return entries.map((e) => e.value).toList();
}

/// Returns true when [incoming] should replace [existing].
///
/// With timestamps, the newer one wins (ties go to the incoming entry).
/// Without timestamps, the incoming (second) list wins, matching "latest wins"
/// for snapshots merged first=existing/local, second=new/remote.
bool _incomingWins(DateTime? existing, DateTime? incoming,
    {required bool previous}) {
  if (existing == null && incoming == null) return !previous;
  if (existing == null) return true;
  if (incoming == null) return false;
  if (incoming.isAfter(existing)) return true;
  if (existing.isAfter(incoming)) return false;
  return !previous;
}

DateTime? _entryTime(Map<String, dynamic> entry) {
  for (final key in const [
    'updatedAt',
    'time',
    'savedAt',
    'addedAt',
    'createdAt',
    'installedAt',
  ]) {
    final parsed = _parseTime(entry[key]);
    if (parsed != null) return parsed;
  }
  return null;
}

DateTime? _parseTime(dynamic value) {
  if (value == null) return null;
  if (value is DateTime) return value.toUtc();
  if (value is num) {
    return DateTime.fromMillisecondsSinceEpoch(value.toInt(), isUtc: true);
  }
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    final parsed = DateTime.tryParse(trimmed);
    if (parsed != null) return parsed.toUtc();
    final millis = int.tryParse(trimmed);
    if (millis != null) {
      return DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true);
    }
  }
  return null;
}

String? _nonEmpty(dynamic value) {
  final text = value?.toString().trim();
  if (text == null || text.isEmpty) return null;
  return text;
}

// ---------------------------------------------------------------------------
// Snapshot parsing helpers
// ---------------------------------------------------------------------------

List<dynamic> _listField(Map<String, dynamic> json, String key,
    {String? alias}) {
  var value = json[key];
  if (value == null && alias != null) value = json[alias];
  if (value == null) return const [];
  if (value is! List) {
    throw FormatException('Invalid sync payload: "$key" must be a list');
  }
  for (final item in value) {
    if (item is! Map) {
      throw FormatException(
          'Invalid sync payload: "$key" entries must be objects');
    }
  }
  return value;
}

Map<String, String> _stringMap(dynamic value) {
  final map = _dynamicMap(value);
  return map.map((key, v) => MapEntry(key, v == null ? '' : '$v'));
}

Map<String, dynamic> _dynamicMap(dynamic value) {
  if (value is Map<String, dynamic>) return Map<String, dynamic>.from(value);
  if (value is Map) {
    return value.map((key, v) => MapEntry('$key', v));
  }
  return <String, dynamic>{};
}

List<Map<String, String>> _copyStringMaps(
    List<Map<String, String>> source) {
  return source
      .map((e) => Map<String, String>.from(e))
      .toList(growable: true);
}

List<Map<String, dynamic>> _copyDynamicMaps(
    List<Map<String, dynamic>> source) {
  return source
      .map((e) => _dynamicMap(e))
      .toList(growable: true);
}
