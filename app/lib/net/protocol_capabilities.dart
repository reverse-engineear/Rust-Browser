// HTTP protocol capability reporting, Alt-Svc parsing/cache, and fallback
// helpers.
//
// Dart's `HttpClient` exposes HTTP/1.1 request handling only, so this build
// includes a pure-Dart HTTP/2 client (`http2_client.dart` + `hpack.dart`)
// supporting TLS ALPN `h2` and opt-in cleartext h2c prior knowledge. HTTP/3
// (QUIC) is still not implemented. This file therefore:
//   - reports capability flags honestly (HTTP/2 true via custom client,
//     HTTP/3 false),
//   - parses `Alt-Svc` response headers (`h2`, `h3`, `ma`, `persist`,
//     `clear`) and persists them per origin under the cache directory,
//   - provides status-line/ALPN protocol detection helpers used by the SOCKS
//     HTTP/1.1 tunnel transport.
//
// Requests negotiate HTTP/2 where supported and fall back to HTTP/1.1
// otherwise. `Upgrade: h2c` is not implemented; cleartext h2c requires prior
// knowledge (explicitly enabled per host by PageLoader).

import 'dart:convert';
import 'dart:io';

import 'tls_state.dart' show defaultNetStateDirectory;

/// One parsed `Alt-Svc` alternative for an origin.
class AltSvcEntry {
  final String protocol;
  final String host;
  final int port;
  final int maxAgeSeconds;
  final bool persist;
  final DateTime expiresAt;
  final String raw;

  const AltSvcEntry({
    required this.protocol,
    required this.host,
    required this.port,
    required this.maxAgeSeconds,
    required this.persist,
    required this.expiresAt,
    required this.raw,
  });

  String get authority {
    if (host.contains(':') && !host.startsWith('[')) {
      return '[$host]:$port';
    }
    return '$host:$port';
  }

  bool isExpired([DateTime? now]) {
    final current = now ?? DateTime.now();
    return !expiresAt.isAfter(current);
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'protocol': protocol,
        'host': host,
        'port': port,
        'maxAge': maxAgeSeconds,
        'persist': persist,
        'expiresAt': expiresAt.millisecondsSinceEpoch,
        'raw': raw,
      };

  static AltSvcEntry? fromJson(dynamic rawValue) {
    if (rawValue is! Map) return null;
    final protocol = rawValue['protocol'];
    final host = rawValue['host'];
    final portRaw = rawValue['port'];
    final maxAgeRaw = rawValue['maxAge'];
    final expiresRaw = rawValue['expiresAt'];
    if (protocol is! String ||
        protocol.isEmpty ||
        host is! String ||
        host.isEmpty ||
        portRaw is! num ||
        expiresRaw is! num) {
      return null;
    }
    final port = portRaw.toInt();
    if (port <= 0 || port > 65535) return null;
    return AltSvcEntry(
      protocol: protocol.toLowerCase(),
      host: host.toLowerCase(),
      port: port,
      maxAgeSeconds: maxAgeRaw is num ? maxAgeRaw.toInt() : 86400,
      persist: rawValue['persist'] == true,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(expiresRaw.toInt()),
      raw: rawValue['raw'] is String ? rawValue['raw'] as String : '',
    );
  }

  @override
  String toString() =>
      'AltSvcEntry($protocol=$authority, ma=$maxAgeSeconds, persist=$persist)';
}

int _defaultPortForScheme(String scheme) {
  final lower = scheme.toLowerCase();
  if (lower == 'https' || lower == 'wss') return 443;
  return 80;
}

String _originHostForUri(Uri uri) {
  var host = uri.host.trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
  }
  return host;
}

/// Normalizes an origin/URL into `scheme://host:port`.
String normalizeAltSvcOrigin(String originOrUrl) {
  final trimmed = originOrUrl.trim();
  if (trimmed.isEmpty) return '';
  Uri? uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) {
    uri = Uri.tryParse('https://$trimmed');
  }
  if (uri == null || uri.host.isEmpty) return trimmed.toLowerCase();
  final scheme = uri.scheme.toLowerCase().isEmpty
      ? 'https'
      : uri.scheme.toLowerCase();
  final host = _originHostForUri(uri);
  final port =
      uri.hasPort ? uri.port : _defaultPortForScheme(scheme);
  final hostPart = host.contains(':') ? '[$host]' : host;
  return '$scheme://$hostPart:$port';
}

String _originKeyForUri(Uri origin) {
  final scheme = origin.scheme.toLowerCase().isEmpty
      ? 'https'
      : origin.scheme.toLowerCase();
  final host = _originHostForUri(origin);
  final port =
      origin.hasPort ? origin.port : _defaultPortForScheme(scheme);
  final hostPart = host.contains(':') ? '[$host]' : host;
  return '$scheme://$hostPart:$port';
}

List<String> _splitAltSvcParts(String header) {
  final parts = <String>[];
  final current = StringBuffer();
  var inQuotes = false;
  for (var i = 0; i < header.length; i++) {
    final ch = header[i];
    if (ch == '"') {
      inQuotes = !inQuotes;
      current.write(ch);
    } else if (ch == ',' && !inQuotes) {
      parts.add(current.toString());
      current.clear();
    } else {
      current.write(ch);
    }
  }
  parts.add(current.toString());
  return parts;
}

/// Parses an `Alt-Svc` header value relative to [origin].
///
/// `clear` tokens are ignored here (use [AltSvcCache.record] to apply clear);
/// malformed alternatives and expired-by-policy (`ma=0` yields an entry that
/// immediately fails [AltSvcEntry.isExpired]) entries are handled by callers.
List<AltSvcEntry> parseAltSvcHeader(
  String? header, {
  required Object origin,
  DateTime? now,
}) {
  if (header == null || header.trim().isEmpty) return const [];
  final originUri = origin is Uri ? origin : Uri.parse(origin.toString());
  final current = now ?? DateTime.now();
  final originHost = _originHostForUri(originUri);
  final originScheme = originUri.scheme.toLowerCase().isEmpty
      ? 'https'
      : originUri.scheme.toLowerCase();
  final originPort =
      originUri.hasPort ? originUri.port : _defaultPortForScheme(originScheme);
  final entries = <AltSvcEntry>[];
  final re = RegExp(r'^([A-Za-z0-9._-]+)\s*=\s*"([^"]*)"\s*(.*)$');
  for (final rawPart in _splitAltSvcParts(header)) {
    final part = rawPart.trim();
    if (part.isEmpty) continue;
    if (part.toLowerCase() == 'clear') continue;
    final match = re.firstMatch(part);
    if (match == null) continue;
    final protocol = match.group(1)!.toLowerCase();
    final authorityRaw = match.group(2)!.trim();
    final paramsRaw = match.group(3) ?? '';
    String host = originHost;
    int? parsedPort;
    if (authorityRaw.startsWith('[')) {
      final close = authorityRaw.indexOf(']');
      if (close < 0) continue;
      host = authorityRaw.substring(1, close).toLowerCase();
      final rest = authorityRaw.substring(close + 1).trim();
      if (rest.startsWith(':')) {
        parsedPort = int.tryParse(rest.substring(1));
      } else if (rest.isNotEmpty) {
        continue;
      }
    } else if (authorityRaw.startsWith(':')) {
      parsedPort = int.tryParse(authorityRaw.substring(1));
    } else {
      final colonCount = ':'.allMatches(authorityRaw).length;
      if (colonCount == 1) {
        final idx = authorityRaw.indexOf(':');
        host = authorityRaw.substring(0, idx).trim().toLowerCase();
        parsedPort = int.tryParse(authorityRaw.substring(idx + 1).trim());
      } else if (colonCount == 0) {
        host = authorityRaw.toLowerCase();
      } else {
        // Bare IPv6 without brackets in Alt-Svc is invalid; skip.
        continue;
      }
    }
    if (host.isEmpty) host = originHost;
    final port = parsedPort ?? originPort;
    if (host.isEmpty || port <= 0 || port > 65535) continue;

    var maxAge = 86400;
    var persist = false;
    for (final rawParam in paramsRaw.split(';')) {
      final param = rawParam.trim();
      if (param.isEmpty) continue;
      final eq = param.indexOf('=');
      final key = (eq >= 0 ? param.substring(0, eq) : param)
          .trim()
          .toLowerCase();
      var value = eq >= 0 ? param.substring(eq + 1).trim() : '';
      if (value.length >= 2 &&
          value.startsWith('"') &&
          value.endsWith('"')) {
        value = value.substring(1, value.length - 1);
      }
      if (key == 'ma') {
        final parsed = int.tryParse(value);
        if (parsed != null && parsed >= 0) maxAge = parsed;
      } else if (key == 'persist') {
        if (eq < 0) {
          persist = true;
        } else {
          persist = value == '1' || value.toLowerCase() == 'true';
        }
      }
    }
    entries.add(AltSvcEntry(
      protocol: protocol,
      host: host,
      port: port,
      maxAgeSeconds: maxAge,
      persist: persist,
      expiresAt: current.add(Duration(seconds: maxAge)),
      raw: part,
    ));
  }
  return entries;
}

/// In-memory + disk-backed `Alt-Svc` cache grouped by normalized origin.
class AltSvcCache {
  String? directoryOverride;
  final String Function()? directoryProvider;
  final Map<String, List<AltSvcEntry>> _byOrigin =
      <String, List<AltSvcEntry>>{};
  String? _loadedPath;

  AltSvcCache({
    String? cacheDir,
    String? directoryOverride,
    this.directoryProvider,
  }) : directoryOverride = cacheDir ?? directoryOverride;

  String get directoryPath {
    final override = directoryOverride;
    if (override != null && override.isNotEmpty) return override;
    final provider = directoryProvider;
    if (provider != null) {
      final value = provider();
      if (value.isNotEmpty) return value;
    }
    return defaultNetStateDirectory();
  }

  String get filePath => '${directoryPath}/alt_svc.json';

  void _ensureLoaded() {
    final path = filePath;
    if (_loadedPath == path) return;
    _byOrigin.clear();
    _loadedPath = path;
    final file = File(path);
    try {
      if (!file.existsSync()) return;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return;
      final origins = decoded['origins'];
      if (origins is! Map) return;
      origins.forEach((key, value) {
        if (value is! List) return;
        final entries = <AltSvcEntry>[];
        for (final item in value) {
          final entry = AltSvcEntry.fromJson(item);
          if (entry != null) entries.add(entry);
        }
        if (entries.isNotEmpty) {
          _byOrigin[key.toString()] = entries;
        }
      });
    } catch (_) {
      _byOrigin.clear();
      try {
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
    }
  }

  void _persist() {
    final path = filePath;
    try {
      final dir = Directory(directoryPath);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final encoded = jsonEncode(<String, dynamic>{
        'version': 1,
        'origins': <String, dynamic>{
          for (final entry in _byOrigin.entries)
            entry.key: entry.value.map((e) => e.toJson()).toList(),
        },
      });
      final tmp = File('$path.${DateTime.now().microsecondsSinceEpoch}.tmp');
      tmp.writeAsStringSync(encoded, flush: true);
      tmp.renameSync(path);
    } catch (_) {
      // Best-effort persistence.
    }
  }

  /// Applies an `Alt-Svc` header received for [origin]. A `clear` token removes
  /// existing alternatives for the origin before applying any new ones.
  void record(Object origin, String? header) {
    _ensureLoaded();
    final originUri = origin is Uri ? origin : Uri.parse(origin.toString());
    final key = _originKeyForUri(originUri);
    if (header == null) return;
    final trimmed = header.trim();
    final tokens = _splitAltSvcParts(trimmed)
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    if (tokens.isEmpty) return;
    final hasClear = tokens.any((p) => p.toLowerCase() == 'clear');
    if (hasClear) {
      _byOrigin.remove(key);
    }
    final parsed = parseAltSvcHeader(trimmed, origin: originUri);
    if (parsed.isNotEmpty) {
      _byOrigin[key] = parsed;
    } else if (hasClear) {
      _byOrigin.remove(key);
    } else {
      return;
    }
    _persist();
  }

  /// Convenience string-origin variant of [record].
  void recordHeader(String originOrUrl, String? header) {
    final uri = Uri.tryParse(originOrUrl.trim());
    if (uri == null || uri.host.isEmpty) return;
    record(uri, header);
  }

  /// Returns non-expired alternatives for [originOrUrl], newest response
  /// alternatives first in header order.
  List<AltSvcEntry> entriesFor(String originOrUrl, {DateTime? now}) {
    _ensureLoaded();
    final key = normalizeAltSvcOrigin(originOrUrl);
    final entries = _byOrigin[key];
    if (entries == null) return const [];
    final current = now ?? DateTime.now();
    return entries
        .where((e) => !e.isExpired(current))
        .toList(growable: false);
  }

  /// Returns the preferred alternative, preferring `h3` over `h2` over other
  /// protocols while preserving header order within the same rank.
  AltSvcEntry? preferredFor(String originOrUrl, {DateTime? now}) {
    final entries = entriesFor(originOrUrl, now: now);
    if (entries.isEmpty) return null;
    int rank(String protocol) {
      final p = protocol.toLowerCase();
      if (p == 'h3' || p.startsWith('h3-')) return 3;
      if (p == 'h2' || p.startsWith('h2-')) return 2;
      return 1;
    }

    var best = entries.first;
    var bestRank = rank(best.protocol);
    for (final entry in entries.skip(1)) {
      final r = rank(entry.protocol);
      if (r > bestRank) {
        best = entry;
        bestRank = r;
      }
    }
    return best;
  }

  String? preferredProtocolFor(String originOrUrl, {DateTime? now}) =>
      preferredFor(originOrUrl, now: now)?.protocol;

  /// Removes cached alternatives for one origin.
  void clearOrigin(String originOrUrl) {
    _ensureLoaded();
    final key = normalizeAltSvcOrigin(originOrUrl);
    if (_byOrigin.remove(key) != null) _persist();
  }

  /// Clears all cached alternatives (memory and persisted file).
  Future<void> clearAltSvcCache() {
    clearSync();
    return Future<void>.value();
  }

  void clearSync() {
    _byOrigin.clear();
    _loadedPath = filePath;
    final file = File(filePath);
    try {
      if (file.existsSync()) file.deleteSync();
    } catch (_) {}
    try {
      final dir = Directory(directoryPath);
      if (dir.existsSync()) {
        for (final entity in dir.listSync()) {
          if (entity is File &&
              entity.path.endsWith('.tmp') &&
              entity.uri.pathSegments.last.startsWith('alt_svc.json.')) {
            try {
              entity.deleteSync();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }

  Map<String, List<AltSvcEntry>> snapshot({DateTime? now}) {
    _ensureLoaded();
    final current = now ?? DateTime.now();
    final out = <String, List<AltSvcEntry>>{};
    _byOrigin.forEach((origin, entries) {
      final live =
          entries.where((e) => !e.isExpired(current)).toList(growable: false);
      if (live.isNotEmpty) out[origin] = live;
    });
    return out;
  }
}

/// Honest capability report for HTTP protocol versions available in this
/// build/runtime. The pure-Dart HTTP/2 client supports TLS ALPN `h2` with
/// HTTP/1.1 fallback and opt-in cleartext h2c prior knowledge; HTTP/3/QUIC
/// and h2c `Upgrade:` are not implemented.
class ProtocolCapabilities {
  const ProtocolCapabilities._();

  /// Whether this build can send HTTP/2 requests (pure-Dart client).
  static const bool http2Supported = true;

  /// Whether this transport can send HTTP/3 requests (QUIC not implemented).
  static const bool http3Supported = false;

  /// Whether an h2c `Upgrade: h2c` handshake can be completed.
  static const bool h2cUpgradeSupported = false;

  /// Whether cleartext h2c prior-knowledge connections are supported (when
  /// explicitly enabled for an origin).
  static const bool h2cPriorKnowledgeSupported = true;

  /// Whether TLS ALPN negotiation is exposed by `SecureSocket`.
  static const bool alpnNegotiationAvailable = true;

  /// ALPN protocols advertised for HTTPS requests.
  static const List<String> alpnProtocols = <String>['h2', 'http/1.1'];

  /// Effective request protocol: HTTP/2 when negotiated/opted-in, otherwise
  /// HTTP/1.1.
  static const String effectiveRequestProtocol = 'h2/http/1.1';

  static const String limitation =
      'HTTP/2 is implemented by a pure-Dart client (TLS ALPN h2 and opt-in '
      'h2c prior knowledge) with HTTP/1.1 fallback; HTTP/3/QUIC and h2c '
      'Upgrade are not implemented and Alt-Svc h3 entries are cached but '
      'not used for framing.';

  /// Extracts the protocol version (`1.1`, `1.0`, ...) from an HTTP status
  /// line, or `null` when malformed.
  static String? parseHttpVersionFromStatusLine(String? statusLine) {
    if (statusLine == null) return null;
    final match =
        RegExp(r'^HTTP/(\d+(?:\.\d+)?)\s+\d{3}\b').firstMatch(statusLine.trim());
    return match?.group(1);
  }

  /// Detects the effective HTTP version from known response metadata.
  /// Dart's `HttpClientResponse` does not expose protocolVersion, so direct
  /// requests report `http/1.1`; tunnel responses pass their parsed status
  /// line / ALPN value.
  static String detectHttpVersion({
    String? statusLine,
    String? alpnProtocol,
  }) {
    if (alpnProtocol != null && alpnProtocol.isNotEmpty) {
      return alpnProtocol.toLowerCase();
    }
    final fromLine = parseHttpVersionFromStatusLine(statusLine);
    if (fromLine != null) return 'http/$fromLine';
    return 'http/1.1';
  }

  /// Returns a machine-readable capability description.
  static Map<String, Object?> describe() => <String, Object?>{
        'http2Supported': http2Supported,
        'http3Supported': http3Supported,
        'h2cUpgradeSupported': h2cUpgradeSupported,
        'h2cPriorKnowledgeSupported': h2cPriorKnowledgeSupported,
        'alpnNegotiationAvailable': alpnNegotiationAvailable,
        'alpnProtocols': List<String>.unmodifiable(alpnProtocols),
        'effectiveRequestProtocol': effectiveRequestProtocol,
        'limitation': limitation,
      };
}
