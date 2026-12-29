// Network configuration helpers for the live page loader:
//  - proxy environment parsing (`HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`,
//    `NO_PROXY` plus lower-case variants)
//  - `NO_PROXY` host/port matching (comma-separated hosts, `.domain`, `*`,
//    optional ports)
//  - conversion to Dart `HttpClient.findProxy` strings and proxy credentials

import 'dart:io';

import 'socks5.dart';

/// Associated proxy credentials parsed from proxy URL user-info.
class ProxyCredentials {
  final String username;
  final String password;

  const ProxyCredentials(this.username, this.password);

  @override
  String toString() => '$username:${password.isEmpty ? '' : '***'}';
}

/// A parsed proxy endpoint (`host:port`, optionally with credentials).
class ProxyEndpoint {
  final String host;
  final int port;
  final String? username;
  final String? password;
  final String scheme;

  const ProxyEndpoint({
    required this.host,
    required this.port,
    this.username,
    this.password,
    this.scheme = 'http',
  });

  bool get hasCredentials => username != null;

  ProxyCredentials? get credentials =>
      username == null ? null : ProxyCredentials(username!, password ?? '');

  /// Host formatted for Dart's `PROXY host:port` syntax (IPv6 bracketed).
  String get authority {
    if (host.contains(':') && !host.startsWith('[')) {
      return '[$host]:$port';
    }
    return '$host:$port';
  }

  /// Value returned from an `HttpClient.findProxy` callback.
  String get proxyDirective => 'PROXY $authority';

  String get key =>
      '$scheme://${username ?? ''}:${password ?? ''}@$host:$port';

  @override
  String toString() => 'ProxyEndpoint($key)';
}

String _decodeUriComponent(String value) {
  try {
    return Uri.decodeComponent(value);
  } catch (_) {
    return value;
  }
}

/// Whether [raw] is a `socks5://` / `socks5h://` (or generic `socks://`)
/// proxy value. Dart's `HttpClient` cannot tunnel through SOCKS directly.
bool isSocksProxyValue(String? raw) {
  if (raw == null || raw.trim().isEmpty) return false;
  final trimmed = raw.trim();
  if (!trimmed.contains('://')) return false;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return false;
  final scheme = uri.scheme.toLowerCase();
  return scheme == 'socks5' ||
      scheme == 'socks5h' ||
      scheme == 'socks' ||
      scheme == 'socks4' ||
      scheme == 'socks4a';
}

/// Parses a proxy environment value such as `http://user:pass@host:8080`,
/// `host:8080`, `host`, or `[::1]:8080`.
///
/// Returns `null` for empty or malformed values and for unsupported proxy
/// schemes (for example `socks5://`). This function never throws.
ProxyEndpoint? parseProxyEndpoint(
  String? raw, {
  int defaultPort = 80,
}) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.contains(RegExp(r'\s'))) return null;
  try {
    Uri? uri;
    if (trimmed.contains('://')) {
      uri = Uri.tryParse(trimmed);
    } else {
      // Bare `host:port` / `user:pass@host:port` values.
      uri = Uri.tryParse('http://$trimmed');
    }
    if (uri == null) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    final host = uri.host.toLowerCase();
    if (host.isEmpty) return null;
    int port;
    if (uri.hasPort) {
      port = uri.port;
    } else {
      port = scheme == 'https' ? 443 : defaultPort;
    }
    if (port <= 0 || port > 65535) return null;
    String? username;
    String? password;
    if (uri.userInfo.isNotEmpty) {
      final info = uri.userInfo;
      final colon = info.indexOf(':');
      if (colon >= 0) {
        username = _decodeUriComponent(info.substring(0, colon));
        password = _decodeUriComponent(info.substring(colon + 1));
      } else {
        username = _decodeUriComponent(info);
        password = '';
      }
      if (username.isEmpty) username = null;
    }
    return ProxyEndpoint(
      host: host,
      port: port,
      username: username,
      password: password,
      scheme: scheme,
    );
  } catch (_) {
    return null;
  }
}

/// One `NO_PROXY` rule. Supports `*`, exact hosts, domain suffixes
/// (`.example.com` or `example.com`), optional ports, IPv6 literals, and
/// IPv4/IPv6 CIDR blocks (`10.0.0.0/8`, `fd00::/8`).
class NoProxyRule {
  /// Lower-case host pattern, without leading/trailing dots for plain rules.
  /// For CIDR rules this is the normalized network address.
  final String hostPattern;
  final int? port;
  final bool matchAll;
  final bool wildcardSubdomainsOnly;
  final bool domainSuffix;

  /// Whether [hostPattern] is a CIDR network matched with [cidrPrefix] bits.
  final bool isCidr;

  /// Prefix length in bits when [isCidr] is true.
  final int cidrPrefix;

  const NoProxyRule({
    required this.hostPattern,
    this.port,
    this.matchAll = false,
    this.wildcardSubdomainsOnly = false,
    this.domainSuffix = false,
    this.isCidr = false,
    this.cidrPrefix = 0,
  });

  bool matchesHost(String host) {
    if (matchAll) return true;
    final normalized = _normalizeHostForMatch(host);
    if (normalized.isEmpty) return false;
    if (isCidr) {
      return _cidrContains(hostPattern, cidrPrefix, normalized);
    }
    if (wildcardSubdomainsOnly) {
      return normalized.length > hostPattern.length &&
          normalized.endsWith('.$hostPattern');
    }
    if (domainSuffix) {
      return normalized == hostPattern || normalized.endsWith('.$hostPattern');
    }
    return normalized == hostPattern || normalized.endsWith('.$hostPattern');
  }

  bool matches(Uri uri, {int? effectivePort}) {
    final host = uri.host;
    if (host.isEmpty) return false;
    if (!matchesHost(host)) return false;
    if (port == null) return true;
    final actualPort = effectivePort ?? proxyEffectivePort(uri);
    return actualPort == port;
  }

  @override
  String toString() =>
      'NoProxyRule(${matchAll ? '*' : isCidr ? '$hostPattern/$cidrPrefix' : hostPattern}${port == null ? '' : ':$port'})';
}

bool _cidrContains(String network, int prefix, String host) {
  final netAddr = InternetAddress.tryParse(network);
  final hostWithoutScope = host.contains('%') ? host.split('%').first : host;
  final hostAddr = InternetAddress.tryParse(hostWithoutScope);
  if (netAddr == null || hostAddr == null) return false;
  if (netAddr.type != hostAddr.type) return false;
  final net = netAddr.rawAddress;
  final addr = hostAddr.rawAddress;
  if (net.length != addr.length) return false;
  final maxBits = net.length * 8;
  if (prefix < 0 || prefix > maxBits) return false;
  final fullBytes = prefix ~/ 8;
  final remBits = prefix % 8;
  for (var i = 0; i < fullBytes; i++) {
    if (net[i] != addr[i]) return false;
  }
  if (remBits > 0) {
    final mask = (0xFF << (8 - remBits)) & 0xFF;
    if ((net[fullBytes] & mask) != (addr[fullBytes] & mask)) return false;
  }
  return true;
}

NoProxyRule? _parseCidrEntry(String raw) {
  final slash = raw.lastIndexOf('/');
  if (slash <= 0 || slash == raw.length - 1) return null;
  var addrPart = raw.substring(0, slash).trim();
  final prefixPart = raw.substring(slash + 1).trim();
  if (addrPart.startsWith('[') && addrPart.endsWith(']')) {
    addrPart = addrPart.substring(1, addrPart.length - 1);
  }
  final prefix = int.tryParse(prefixPart);
  if (prefix == null || prefix < 0) return null;
  final addr = InternetAddress.tryParse(addrPart);
  if (addr == null) return null;
  final maxBits = addr.rawAddress.length * 8;
  if (prefix > maxBits) return null;
  return NoProxyRule(
    hostPattern: addr.address.toLowerCase(),
    isCidr: true,
    cidrPrefix: prefix,
  );
}

String _normalizeHostForMatch(String host) {
  var value = host.trim().toLowerCase();
  if (value.startsWith('[') && value.endsWith(']')) {
    value = value.substring(1, value.length - 1);
  }
  if (value.endsWith('.')) value = value.substring(0, value.length - 1);
  return value;
}

int proxyEffectivePort(Uri uri) {
  if (uri.hasPort) return uri.port;
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'https' || scheme == 'wss') return 443;
  return 80;
}

NoProxyRule? _parseNoProxyEntry(String raw) {
  var entry = raw.trim();
  if (entry.isEmpty) return null;
  if (entry.contains('://')) {
    final uri = Uri.tryParse(entry);
    if (uri == null || uri.host.isEmpty) return null;
    final port = uri.hasPort ? uri.port : null;
    final host = uri.host.toLowerCase();
    if (host == '*') {
      return NoProxyRule(hostPattern: '*', port: port, matchAll: true);
    }
    return NoProxyRule(hostPattern: host, port: port, domainSuffix: true);
  }
  if (entry.contains('/')) {
    return _parseCidrEntry(entry);
  }
  int? port;
  var hostPart = entry;
  if (entry.startsWith('[')) {
    // IPv6 literal, optionally followed by :port.
    final close = entry.indexOf(']');
    if (close < 0) return null;
    hostPart = entry.substring(0, close + 1);
    final rest = entry.substring(close + 1);
    if (rest.startsWith(':')) {
      port = int.tryParse(rest.substring(1));
      if (port == null) return null;
    } else if (rest.isNotEmpty) {
      return null;
    }
  } else {
    final colonCount = ':'.allMatches(entry).length;
    if (colonCount == 1) {
      final idx = entry.indexOf(':');
      final maybePort = int.tryParse(entry.substring(idx + 1));
      if (maybePort != null) {
        hostPart = entry.substring(0, idx);
        port = maybePort;
      }
    }
  }
  if (port != null && (port <= 0 || port > 65535)) return null;
  var host = _normalizeHostForMatch(hostPart);
  if (host.isEmpty) return null;
  if (host == '*') {
    return NoProxyRule(hostPattern: '*', port: port, matchAll: true);
  }
  var wildcardOnly = false;
  if (host.startsWith('*.')) {
    wildcardOnly = true;
    host = host.substring(2);
  }
  var suffix = false;
  if (host.startsWith('.')) {
    suffix = true;
    host = host.substring(1);
  }
  if (host.isEmpty) return null;
  return NoProxyRule(
    hostPattern: host,
    port: port,
    wildcardSubdomainsOnly: wildcardOnly,
    domainSuffix: suffix,
  );
}

/// Parses a `NO_PROXY` / `no_proxy` value into matching rules.
/// Invalid entries are ignored.
List<NoProxyRule> parseNoProxyRules(String? raw) {
  if (raw == null || raw.trim().isEmpty) return const [];
  final rules = <NoProxyRule>[];
  for (final entry in raw.split(RegExp(r'[,\s]+'))) {
    final rule = _parseNoProxyEntry(entry);
    if (rule != null) rules.add(rule);
  }
  return rules;
}

/// Whether [uri] should bypass any configured proxy according to [noProxy].
bool shouldBypassProxy(String? noProxy, Uri uri) {
  if (uri.host.isEmpty) return false;
  final rules = parseNoProxyRules(noProxy);
  for (final rule in rules) {
    if (rule.matches(uri)) return true;
  }
  return false;
}

/// Proxy configuration resolved from environment variables or explicit
/// overrides. Immutable; safe to share between clients.
///
/// Dart's [HttpClient] supports HTTP/HTTPS proxies but not SOCKS tunnels.
/// `socks5://` / `socks5h://` values are still reported by the legacy
/// [socksProxyConfigured]/[unsupportedSocks] helpers; [findProxy] falls back
/// to `DIRECT` for them, while PageLoader routes them through
/// [socksEndpointFor] and the real SOCKS5 transport.
class ProxyConfig {
  final String? httpProxy;
  final String? httpsProxy;
  final String? allProxy;
  final String? noProxy;

  const ProxyConfig({
    this.httpProxy,
    this.httpsProxy,
    this.allProxy,
    this.noProxy = '',
  });

  static const ProxyConfig direct = ProxyConfig();

  /// Reads `http_proxy`/`HTTP_PROXY`, `https_proxy`/`HTTPS_PROXY`,
  /// `all_proxy`/`ALL_PROXY`, and `no_proxy`/`NO_PROXY` from [environment]
  /// (defaults to `Platform.environment`). Lower-case names take precedence.
  factory ProxyConfig.fromEnvironment({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    String? read(String lower, String upper) {
      final lowerValue = env[lower];
      if (lowerValue != null && lowerValue.trim().isNotEmpty) {
        return lowerValue;
      }
      final upperValue = env[upper];
      if (upperValue != null && upperValue.trim().isNotEmpty) {
        return upperValue;
      }
      return null;
    }

    return ProxyConfig(
      httpProxy: read('http_proxy', 'HTTP_PROXY'),
      httpsProxy: read('https_proxy', 'HTTPS_PROXY'),
      allProxy: read('all_proxy', 'ALL_PROXY'),
      noProxy: read('no_proxy', 'NO_PROXY') ?? '',
    );
  }

  bool get hasProxy =>
      (httpProxy?.trim().isNotEmpty == true) ||
      (httpsProxy?.trim().isNotEmpty == true) ||
      (allProxy?.trim().isNotEmpty == true);

  /// Whether any configured proxy value uses an unsupported SOCKS scheme
  /// (`socks5://`, `socks5h://`, ...).
  bool get socksProxyConfigured => unsupportedSocks.isNotEmpty;

  /// Raw configured proxy values that use an unsupported SOCKS scheme.
  List<String> get unsupportedSocks {
    final out = <String>[];
    for (final raw in [httpProxy, httpsProxy, allProxy]) {
      if (isSocksProxyValue(raw)) out.add(raw!.trim());
    }
    return out;
  }

  List<NoProxyRule> get noProxyRules => parseNoProxyRules(noProxy);

  bool shouldBypass(Uri uri) {
    if (!hasProxy) return true;
    for (final rule in noProxyRules) {
      if (rule.matches(uri)) return true;
    }
    return false;
  }

  /// Picks the raw proxy value for [uri], or `null` when direct.
  String? rawProxyFor(Uri uri) {
    if (uri.host.isEmpty) return null;
    if (shouldBypass(uri)) return null;
    final scheme = uri.scheme.toLowerCase();
    String? raw;
    if (scheme == 'http') {
      raw = httpProxy ?? allProxy;
    } else if (scheme == 'https') {
      raw = httpsProxy ?? allProxy;
    } else {
      raw = allProxy;
    }
    if (raw == null || raw.trim().isEmpty) return null;
    return raw;
  }

  ProxyEndpoint? endpointFor(Uri uri) =>
      parseProxyEndpoint(rawProxyFor(uri));

  /// Whether [uri] is fetched directly (no HTTP proxy and no SOCKS5 proxy
  /// applies after `NO_PROXY` matching). Direct requests are eligible for
  /// HTTP/2 (TLS ALPN `h2` or opted-in h2c prior knowledge).
  bool isDirectFor(Uri uri) =>
      endpointFor(uri) == null && socksEndpointFor(uri) == null;

  /// Picks the SOCKS5 endpoint for [uri] when its selected proxy value is a
  /// `socks5://`, `socks5h://` or `socks://` URL. Returns `null` when the
  /// request is direct, bypassed via `NO_PROXY`, or uses an HTTP proxy.
  Socks5Endpoint? socksEndpointFor(Uri uri) =>
      parseSocks5Endpoint(rawProxyFor(uri));

  /// Whether any configured proxy selects SOCKS5 at all (including bypassed
  /// or scheme-specific entries).
  bool get hasSocksProxy =>
      parseSocks5Endpoint(httpProxy) != null ||
      parseSocks5Endpoint(httpsProxy) != null ||
      parseSocks5Endpoint(allProxy) != null;

  /// `HttpClient.findProxy` compatible resolver.
  String findProxy(Uri uri) {
    final endpoint = endpointFor(uri);
    return endpoint?.proxyDirective ?? 'DIRECT';
  }

  /// Finds configured credentials matching the proxy host/port.
  ProxyCredentials? credentialsForProxy(String host, int port) {
    final normalizedHost = _normalizeHostForMatch(host);
    for (final raw in [httpProxy, httpsProxy, allProxy]) {
      final endpoint = parseProxyEndpoint(raw);
      if (endpoint == null || !endpoint.hasCredentials) continue;
      if (_normalizeHostForMatch(endpoint.host) == normalizedHost &&
          endpoint.port == port) {
        return endpoint.credentials;
      }
    }
    return null;
  }

  /// Stable key used for connection pooling; includes proxy and credentials.
  String get cacheKey {
    String rawKey(String? raw) {
      final socks = parseSocks5Endpoint(raw);
      if (socks != null) return socks.key;
      final endpoint = parseProxyEndpoint(raw);
      if (endpoint == null) return raw?.trim() ?? '';
      return endpoint.key;
    }

    return 'http=${rawKey(httpProxy)}|https=${rawKey(httpsProxy)}|'
        'all=${rawKey(allProxy)}|no=${noProxy ?? ''}';
  }

  @override
  String toString() =>
      'ProxyConfig(http=${httpProxy ?? ''}, https=${httpsProxy ?? ''}, '
      'all=${allProxy ?? ''}, no=${noProxy ?? ''})';
}

/// Optional secure DNS (DoH/DoT) configuration hook.
///
/// Read from environment variables by [fromEnvironment]:
///  - `DOH_URL` / `doh_url`: RFC 8484 DoH endpoint URL (https; loopback http
///    is accepted for local testing).
///  - `DOH_PREFER_GET` / `doh_prefer_get`: use GET instead of POST when true.
///  - `DOT_HOST` / `dot_host` and `DOT_PORT` / `dot_port`: DNS-over-TLS target
///    (default port 853) used when no DoH URL is configured.
///  - `SECURE_DNS_TIMEOUT_MS` / `secure_dns_timeout_ms`: per-query timeout.
///
/// No secure DNS is enabled unless explicitly configured; existing networking
/// behavior is unchanged when this returns [disabled].
class SecureDnsConfig {
  final Uri? dohEndpoint;
  final bool dohPreferGet;
  final String? dotHost;
  final int dotPort;
  final Duration timeout;
  final bool allowInsecure;

  const SecureDnsConfig({
    this.dohEndpoint,
    this.dohPreferGet = false,
    this.dotHost,
    this.dotPort = 853,
    this.timeout = const Duration(seconds: 5),
    this.allowInsecure = false,
  });

  static const SecureDnsConfig disabled = SecureDnsConfig();

  bool get isConfigured => dohEndpoint != null || dotHost != null;

  factory SecureDnsConfig.fromEnvironment({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    String? read(String lower, String upper) {
      final lowerValue = env[lower];
      if (lowerValue != null && lowerValue.trim().isNotEmpty) {
        return lowerValue.trim();
      }
      final upperValue = env[upper];
      if (upperValue != null && upperValue.trim().isNotEmpty) {
        return upperValue.trim();
      }
      return null;
    }

    Uri? parseDoh(String? raw) {
      if (raw == null) return null;
      final uri = Uri.tryParse(raw);
      if (uri == null) return null;
      final scheme = uri.scheme.toLowerCase();
      if ((scheme != 'https' && scheme != 'http') || uri.host.isEmpty) {
        return null;
      }
      return uri;
    }

    final dohUrl = read('doh_url', 'DOH_URL');
    final dotHost = read('dot_host', 'DOT_HOST');
    final dotPortRaw = read('dot_port', 'DOT_PORT');
    final parsedPort = dotPortRaw == null ? null : int.tryParse(dotPortRaw);
    final dotPort = parsedPort != null && parsedPort > 0 && parsedPort <= 65535
        ? parsedPort
        : 853;
    final timeoutRaw = read('secure_dns_timeout_ms', 'SECURE_DNS_TIMEOUT_MS');
    final timeoutMs = timeoutRaw == null ? null : int.tryParse(timeoutRaw);
    final timeout = timeoutMs != null && timeoutMs > 0
        ? Duration(milliseconds: timeoutMs)
        : const Duration(seconds: 5);
    final preferGetRaw = read('doh_prefer_get', 'DOH_PREFER_GET');
    final preferGet = preferGetRaw == '1' ||
        preferGetRaw?.toLowerCase() == 'true' ||
        preferGetRaw?.toLowerCase() == 'yes';
    final endpoint = parseDoh(dohUrl);
    return SecureDnsConfig(
      dohEndpoint: endpoint,
      dohPreferGet: preferGet,
      dotHost: endpoint == null ? dotHost : null,
      dotPort: dotPort,
      timeout: timeout,
    );
  }

  @override
  String toString() =>
      'SecureDnsConfig(doh=${dohEndpoint ?? ''}, dot=${dotHost ?? ''}:$dotPort, '
      'preferGet=$dohPreferGet, timeout=${timeout.inMilliseconds}ms)';
}
