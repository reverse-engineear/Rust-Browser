// Alt-Svc (RFC 7838) HTTP/3 alternative parsing, in-memory cache with expiry,
// and protocol routing helper.
//
// Example:
//   Alt-Svc: h3=":443"; ma=2592000, h3="alt.example.com:8443"; ma=3600
//   Alt-Svc: clear
//
// Only the final RFC 9114 `h3` protocol is routed to HTTP/3; draft versions
// (`h3-29`, etc.) and h2 alternatives are parsed (so callers can inspect them)
// but are not stored as usable HTTP/3 routes. Expiry uses `ma` (default 86400
// seconds) and all times are injectable for deterministic tests.

import 'dart:convert';

/// One parsed Alt-Svc alternative.
class AltSvcH3Alternative {
  final String protocol;
  final String host;
  final int port;
  final int maxAgeSeconds;
  final bool persist;
  final DateTime expiresAt;
  final String raw;

  const AltSvcH3Alternative({
    required this.protocol,
    required this.host,
    required this.port,
    required this.maxAgeSeconds,
    required this.persist,
    required this.expiresAt,
    required this.raw,
  });

  bool get isFinalH3 => protocol == 'h3';

  /// `host:port` form with IPv6 brackets when needed.
  String get authority {
    final h = host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
    return '$h:$port';
  }

  bool isExpired([DateTime? now]) {
    final current = now ?? DateTime.now();
    return !expiresAt.isAfter(current);
  }

  Uri toUri({String scheme = 'https', String path = '/'}) {
    return Uri(
      scheme: scheme,
      host: host,
      port: port,
      path: path,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'protocol': protocol,
        'host': host,
        'port': port,
        'maxAge': maxAgeSeconds,
        'persist': persist,
        'expiresAt': expiresAt.toUtc().millisecondsSinceEpoch,
        'raw': raw,
      };

  static AltSvcH3Alternative? fromJson(dynamic value) {
    if (value is! Map) return null;
    final protocol = value['protocol'];
    final host = value['host'];
    final port = value['port'];
    final maxAge = value['maxAge'];
    final persist = value['persist'];
    final expiresAt = value['expiresAt'];
    final raw = value['raw'];
    if (protocol is! String ||
        host is! String ||
        port is! int ||
        maxAge is! int ||
        expiresAt is! int) {
      return null;
    }
    if (port <= 0 || port > 65535 || maxAge < 0) return null;
    return AltSvcH3Alternative(
      protocol: protocol,
      host: host,
      port: port,
      maxAgeSeconds: maxAge,
      persist: persist == true,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(expiresAt, isUtc: true),
      raw: raw is String ? raw : '',
    );
  }

  @override
  String toString() =>
      'AltSvcH3Alternative($protocol="$authority", ma=$maxAgeSeconds, expires=$expiresAt)';
}

/// Parsed Alt-Svc header field.
class AltSvcH3Header {
  final bool clear;
  final List<AltSvcH3Alternative> alternatives;

  const AltSvcH3Header({
    required this.clear,
    required this.alternatives,
  });

  List<AltSvcH3Alternative> get h3Alternatives =>
      alternatives.where((a) => a.isFinalH3).toList(growable: false);
}

/// Parser for Alt-Svc header values.
class AltSvcH3Parser {
  const AltSvcH3Parser._();

  static const int defaultMaxAgeSeconds = 86400;

  /// Parses an Alt-Svc header value relative to [origin].
  static AltSvcH3Header parse(
    String headerValue, {
    required Uri origin,
    DateTime? now,
  }) {
    final current = now ?? DateTime.now();
    final trimmed = headerValue.trim();
    if (trimmed.isEmpty) {
      return const AltSvcH3Header(clear: false, alternatives: []);
    }
    if (trimmed.toLowerCase() == 'clear') {
      return const AltSvcH3Header(clear: true, alternatives: []);
    }
    final alternatives = <AltSvcH3Alternative>[];
    for (final rawEntry in _splitTopLevel(trimmed, ',')) {
      final entry = rawEntry.trim();
      if (entry.isEmpty) continue;
      final parsed = _parseAlternative(entry, origin, current);
      if (parsed != null) alternatives.add(parsed);
    }
    return AltSvcH3Header(clear: false, alternatives: alternatives);
  }

  static List<String> _splitTopLevel(String input, String separator) {
    final out = <String>[];
    final buf = StringBuffer();
    var inQuotes = false;
    var escaped = false;
    for (var i = 0; i < input.length; i++) {
      final ch = input[i];
      if (inQuotes) {
        buf.write(ch);
        if (escaped) {
          escaped = false;
        } else if (ch == r'\') {
          escaped = true;
        } else if (ch == '"') {
          inQuotes = false;
        }
        continue;
      }
      if (ch == '"') {
        inQuotes = true;
        buf.write(ch);
      } else if (ch == separator) {
        out.add(buf.toString());
        buf.clear();
      } else {
        buf.write(ch);
      }
    }
    out.add(buf.toString());
    return out;
  }

  static AltSvcH3Alternative? _parseAlternative(
    String entry,
    Uri origin,
    DateTime now,
  ) {
    // Split protocol=value and parameters on top-level semicolons.
    final parts = _splitTopLevel(entry, ';');
    final first = parts.first.trim();
    final eq = first.indexOf('=');
    if (eq <= 0) return null;
    final protocol = first.substring(0, eq).trim().toLowerCase();
    if (!RegExp(r'^[a-z0-9][a-z0-9#._+-]*$').hasMatch(protocol)) {
      return null;
    }
    var value = first.substring(eq + 1).trim();
    if (value.length < 2 || !value.startsWith('"') || !value.endsWith('"')) {
      return null;
    }
    value = _unescapeQuoted(value.substring(1, value.length - 1));
    final parsedAuthority = _parseAltAuthority(value, origin);
    if (parsedAuthority == null) return null;
    final (host, port) = parsedAuthority;

    var maxAge = defaultMaxAgeSeconds;
    var persist = false;
    for (var i = 1; i < parts.length; i++) {
      final param = parts[i].trim();
      if (param.isEmpty) continue;
      final pEq = param.indexOf('=');
      final key = (pEq < 0 ? param : param.substring(0, pEq)).trim().toLowerCase();
      final rawVal = pEq < 0 ? '' : param.substring(pEq + 1).trim();
      if (key == 'ma') {
        var v = rawVal;
        if (v.length >= 2 && v.startsWith('"') && v.endsWith('"')) {
          v = v.substring(1, v.length - 1);
        }
        if (!RegExp(r'^\d+$').hasMatch(v)) return null;
        final parsed = int.tryParse(v);
        if (parsed == null || parsed > 0x7fffffff) return null;
        maxAge = parsed;
      } else if (key == 'persist') {
        var v = rawVal;
        if (v.length >= 2 && v.startsWith('"') && v.endsWith('"')) {
          v = v.substring(1, v.length - 1);
        }
        persist = v == '1';
      }
    }
    return AltSvcH3Alternative(
      protocol: protocol,
      host: host,
      port: port,
      maxAgeSeconds: maxAge,
      persist: persist,
      expiresAt: now.add(Duration(seconds: maxAge)),
      raw: entry,
    );
  }

  static String _unescapeQuoted(String input) {
    final buf = StringBuffer();
    var escaped = false;
    for (var i = 0; i < input.length; i++) {
      final ch = input[i];
      if (escaped) {
        buf.write(ch);
        escaped = false;
      } else if (ch == r'\') {
        escaped = true;
      } else {
        buf.write(ch);
      }
    }
    if (escaped) buf.write(r'\');
    return buf.toString();
  }

  static (String, int)? _parseAltAuthority(String raw, Uri origin) {
    final value = raw.trim();
    if (value.isEmpty) return null;
    if (value.contains('/') ||
        value.contains('@') ||
        value.contains('?') ||
        value.contains('#') ||
        value.contains(RegExp(r'\s'))) {
      return null;
    }
    final originDefaultPort = origin.hasPort
        ? origin.port
        : (origin.scheme == 'https' ? 443 : 80);
    String host;
    int port;
    var isIpv6 = false;
    if (value.startsWith(':')) {
      // Empty host means the origin's host (e.g. h3=":8443").
      host = origin.host;
      final portStr = value.substring(1);
      if (portStr.isEmpty) {
        port = originDefaultPort;
      } else {
        final p = _parsePort(portStr);
        if (p == null) return null;
        port = p;
      }
    } else if (value.startsWith('[')) {
      final close = value.indexOf(']');
      if (close <= 1) return null;
      host = value.substring(1, close);
      final rest = value.substring(close + 1);
      if (rest.isEmpty) {
        port = originDefaultPort;
      } else if (rest.startsWith(':')) {
        final p = _parsePort(rest.substring(1));
        if (p == null) return null;
        port = p;
      } else {
        return null;
      }
      if (!_validIpv6(host)) return null;
      isIpv6 = true;
    } else {
      final colonCount = ':'.allMatches(value).length;
      if (colonCount > 1) return null; // unbracketed IPv6 invalid
      if (colonCount == 1) {
        final idx = value.indexOf(':');
        host = value.substring(0, idx);
        final portStr = value.substring(idx + 1);
        if (portStr.isEmpty) {
          port = originDefaultPort;
        } else {
          final p = _parsePort(portStr);
          if (p == null) return null;
          port = p;
        }
      } else {
        host = value;
        port = originDefaultPort;
      }
    }
    host = host.trim().toLowerCase();
    if (host.isEmpty) return null;
    if (!isIpv6 && !_validHost(host)) return null;
    return (host, port);
  }

  static int? _parsePort(String value) {
    if (!RegExp(r'^\d{1,5}$').hasMatch(value)) return null;
    final port = int.tryParse(value);
    if (port == null || port < 1 || port > 65535) return null;
    return port;
  }

  static bool _validHost(String host) {
    if (host.length > 253) return false;
    for (final rune in host.runes) {
      if (rune <= 0x20 || rune >= 0x7f) return false;
      final ch = String.fromCharCode(rune);
      if (!RegExp(r'[a-z0-9._-]').hasMatch(ch)) return false;
    }
    return true;
  }

  static bool _validIpv6(String host) {
    if (host.isEmpty || host.length > 45) return false;
    for (final rune in host.runes) {
      final ch = String.fromCharCode(rune);
      if (!RegExp(r'[0-9a-fA-F:.]').hasMatch(ch)) return false;
    }
    return host.contains(':');
  }
}

/// In-memory Alt-Svc cache keyed by normalized origin.
class AltSvcH3Cache {
  final DateTime Function() _clock;
  final Map<String, List<AltSvcH3Alternative>> _entries =
      <String, List<AltSvcH3Alternative>>{};

  AltSvcH3Cache({DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  DateTime get now => _clock();

  static String originKey(Uri origin) {
    final scheme = origin.scheme.toLowerCase();
    final host = origin.host.toLowerCase();
    final port = origin.hasPort ? origin.port : (scheme == 'https' ? 443 : 80);
    final h = host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
    return '$scheme://$h:$port';
  }

  /// Applies an Alt-Svc header value received for [origin].
  ///
  /// `clear` removes all cached alternatives for the origin. Otherwise the
  /// origin's previous h3 alternatives are replaced by the non-expired `h3`
  /// entries in this header (draft `h3-*`/`h2` entries are parsed but not
  /// stored as HTTP/3 routes).
  void applyHeader(Uri origin, String headerValue, {DateTime? now}) {
    final current = now ?? _clock();
    final key = originKey(origin);
    final parsed = AltSvcH3Parser.parse(headerValue, origin: origin, now: current);
    if (parsed.clear) {
      _entries.remove(key);
      return;
    }
    final usable = parsed.alternatives
        .where((a) => a.isFinalH3 && !a.isExpired(current))
        .toList(growable: false);
    if (usable.isEmpty) {
      _entries.remove(key);
    } else {
      _entries[key] = List<AltSvcH3Alternative>.from(usable);
    }
  }

  /// Convenience wrapper using the cache clock.
  void applyHeaderAt(Uri origin, String headerValue, DateTime now) =>
      applyHeader(origin, headerValue, now: now);

  /// Returns the preferred non-expired h3 alternative for [origin], or null.
  AltSvcH3Alternative? lookup(Uri origin, {DateTime? now}) {
    final current = now ?? _clock();
    final key = originKey(origin);
    final list = _entries[key];
    if (list == null) return null;
    list.removeWhere((a) => a.isExpired(current));
    if (list.isEmpty) {
      _entries.remove(key);
      return null;
    }
    // Prefer the alternative with the longest remaining lifetime; ties keep
    // header order.
    var best = list.first;
    for (final alt in list.skip(1)) {
      if (alt.expiresAt.isAfter(best.expiresAt)) best = alt;
    }
    return best;
  }

  List<AltSvcH3Alternative> lookupAll(Uri origin, {DateTime? now}) {
    final current = now ?? _clock();
    final key = originKey(origin);
    final list = _entries[key];
    if (list == null) return const <AltSvcH3Alternative>[];
    list.removeWhere((a) => a.isExpired(current));
    if (list.isEmpty) {
      _entries.remove(key);
      return const <AltSvcH3Alternative>[];
    }
    return List<AltSvcH3Alternative>.unmodifiable(list);
  }

  /// Removes all expired alternatives across origins.
  void purgeExpired({DateTime? now}) {
    final current = now ?? _clock();
    _entries.removeWhere((_, list) {
      list.removeWhere((a) => a.isExpired(current));
      return list.isEmpty;
    });
  }

  void clear() => _entries.clear();

  int get length => _entries.length;

  bool get isEmpty => _entries.isEmpty;

  List<String> get origins => _entries.keys.toList(growable: false);

  /// In-memory persistence helpers (JSON-compatible snapshot/restore).
  Map<String, dynamic> toJson() => <String, dynamic>{
        'entries': <String, dynamic>{
          for (final e in _entries.entries)
            e.key: e.value.map((a) => a.toJson()).toList(growable: false),
        },
      };

  void restoreFromJson(Map<String, dynamic> json) {
    _entries.clear();
    final entries = json['entries'];
    if (entries is! Map) return;
    for (final e in entries.entries) {
      final key = e.key;
      final value = e.value;
      if (key is! String || value is! List) continue;
      final parsed = <AltSvcH3Alternative>[];
      for (final item in value) {
        final alt = AltSvcH3Alternative.fromJson(item);
        if (alt != null && alt.isFinalH3) parsed.add(alt);
      }
      if (parsed.isNotEmpty) _entries[key] = parsed;
    }
  }

  String serialize() => jsonEncode(toJson());

  void restore(String jsonString) {
    final decoded = jsonDecode(jsonString);
    if (decoded is Map<String, dynamic>) restoreFromJson(decoded);
  }
}

/// Transport protocols considered by [chooseProtocol].
enum HttpProtocol {
  h3,
  h2,
  http11,
}

/// Routing decision produced by [chooseProtocol].
class ProtocolChoice {
  final HttpProtocol protocol;
  final String host;
  final int port;
  final Uri origin;
  final AltSvcH3Alternative? alternative;
  final bool viaAltSvc;

  const ProtocolChoice({
    required this.protocol,
    required this.host,
    required this.port,
    required this.origin,
    this.alternative,
    this.viaAltSvc = false,
  });

  String get authority {
    final h = host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
    final defaultPort = protocol == HttpProtocol.http11 && origin.scheme == 'http'
        ? 80
        : 443;
    return port == defaultPort ? h : '$h:$port';
  }

  /// The request URI routed to [host]:[port], preserving path/query.
  Uri get targetUri => Uri(
        scheme: protocol == HttpProtocol.http11 && origin.scheme == 'http'
            ? 'http'
            : 'https',
        host: host,
        port: port,
        path: origin.path.isEmpty ? '/' : origin.path,
        query: origin.hasQuery ? origin.query : null,
      );

  @override
  String toString() =>
      'ProtocolChoice(${protocol.name}, $host:$port${viaAltSvc ? ', alt-svc' : ''})';
}

/// Chooses the protocol/authority for [uri] using cached Alt-Svc h3 entries.
///
/// - non-https URIs never use HTTP/3 (no h3c): plain http routes to http11.
/// - https with a live cached h3 alternative routes to that authority as h3.
/// - https without an h3 alternative falls back to h2 (the custom pure-Dart
///   HTTP/2 client) as the next-best secure protocol.
ProtocolChoice chooseProtocol(Uri uri, AltSvcH3Cache? altSvc, {DateTime? now}) {
  if (uri.scheme == 'http') {
    return ProtocolChoice(
      protocol: HttpProtocol.http11,
      host: uri.host,
      port: uri.hasPort ? uri.port : 80,
      origin: uri,
    );
  }
  if (uri.scheme != 'https') {
    throw ArgumentError.value(uri, 'uri', 'Unsupported URI scheme for HTTP routing');
  }
  final alt = altSvc?.lookup(uri, now: now);
  if (alt != null) {
    return ProtocolChoice(
      protocol: HttpProtocol.h3,
      host: alt.host,
      port: alt.port,
      origin: uri,
      alternative: alt,
      viaAltSvc: true,
    );
  }
  return ProtocolChoice(
    protocol: HttpProtocol.h2,
    host: uri.host,
    port: uri.hasPort ? uri.port : 443,
    origin: uri,
  );
}
