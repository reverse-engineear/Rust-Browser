// Local Safe Browsing / phishing protection.
//
// The checker is intentionally offline and deterministic:
//  - configurable host/URL blocklists (static overrides plus the
//    BROWSER_BLOCKLIST environment variable, comma separated hosts or URL
//    globs such as `*.bad.test` / `*://phish.example/*`)
//  - conservative phishing heuristics (punycode/IDN homographs, mixed-script
//    hosts, credential-looking hosts with excessive hyphens, `@` authority
//    tricks and excessively long URLs)

import 'dart:io';

/// Result of a Safe Browsing URL check.
class SafeBrowsingVerdict {
  final bool allowed;
  final String reason;
  final String category;

  const SafeBrowsingVerdict({
    required this.allowed,
    required this.reason,
    required this.category,
  });

  const SafeBrowsingVerdict.allowed()
      : allowed = true,
        reason = '',
        category = 'safe';

  const SafeBrowsingVerdict.blocked(this.reason, this.category)
      : allowed = false;

  @override
  String toString() =>
      allowed ? 'SafeBrowsingVerdict.allowed' : 'blocked($category: $reason)';
}

const List<String> defaultSafeBrowsingBlocklist = [
  // Well-known Safe Browsing test domains; real deployment should configure
  // a downloaded list through BROWSER_BLOCKLIST or the static overrides.
  'malware.test',
  'phishing.test',
  'testsafebrowsing.appspot.com',
];

const List<String> _credentialTokens = [
  'login',
  'log-in',
  'signin',
  'sign-in',
  'sign_in',
  'verify',
  'verification',
  'secure',
  'security',
  'account',
  'update',
  'password',
  'passwd',
  'wallet',
  'banking',
  'paypal',
  'apple',
  'icloud',
  'microsoft',
  'office365',
  'outlook',
  'google',
  'gmail',
  'amazon',
  'facebook',
  'instagram',
  'netflix',
  'support',
  'recover',
  'unlock',
  'billing',
  'invoice',
];

const Set<String> _brandTokens = {
  'paypal',
  'apple',
  'icloud',
  'microsoft',
  'office365',
  'outlook',
  'google',
  'gmail',
  'amazon',
  'facebook',
  'instagram',
  'netflix',
  'bank',
  'banking',
};

String _normalizeHostForBlocklist(String host) {
  var value = host.trim().toLowerCase();
  if (value.startsWith('[') && value.endsWith(']')) {
    value = value.substring(1, value.length - 1);
  }
  if (value.endsWith('.')) value = value.substring(0, value.length - 1);
  return value;
}

class _HostPort {
  final String host;
  final int? port;
  const _HostPort(this.host, this.port);
}

_HostPort _splitHostPort(String raw) {
  var value = raw.trim().toLowerCase();
  if (value.startsWith('[')) {
    final close = value.indexOf(']');
    if (close > 0) {
      final host = value.substring(1, close);
      final rest = value.substring(close + 1);
      final port = rest.startsWith(':') ? int.tryParse(rest.substring(1)) : null;
      return _HostPort(host, port);
    }
  }
  final colon = value.lastIndexOf(':');
  if (colon > 0 && ':'.allMatches(value).length == 1) {
    final maybePort = int.tryParse(value.substring(colon + 1));
    if (maybePort != null) {
      value = value.substring(0, colon);
      return _HostPort(_normalizeHostForBlocklist(value), maybePort);
    }
  }
  return _HostPort(_normalizeHostForBlocklist(value), null);
}

bool _hostMatchesEntry(String host, int? port, String entry) {
  var pattern = entry.trim().toLowerCase();
  if (pattern.isEmpty) return false;
  if (pattern == '*') return true;
  final parsed = _splitHostPort(pattern);
  if (parsed.port != null && port != null && parsed.port != port) return false;
  if (parsed.port != null && port == null) return false;
  pattern = parsed.host;
  if (pattern.isEmpty) return false;
  final hostNoTrail = _normalizeHostForBlocklist(host);
  if (pattern.startsWith('*.')) {
    final suffix = pattern.substring(1); // ".example.com"
    return hostNoTrail.endsWith(suffix) &&
        hostNoTrail.length > suffix.length;
  }
  return hostNoTrail == pattern || hostNoTrail.endsWith('.$pattern');
}

String _globToRegExpSource(String glob) {
  final out = StringBuffer('^');
  for (var i = 0; i < glob.length; i++) {
    final ch = glob[i];
    if (ch == '*') {
      out.write('.*');
    } else if (ch == '?') {
      out.write('.');
    } else {
      out.write(RegExp.escape(ch));
    }
  }
  out.write(r'$');
  return out.toString();
}

bool _matchesUrlEntry(String entry, Uri uri, String rawUrl) {
  var pattern = entry.trim();
  if (pattern.isEmpty) return false;
  final lowerPattern = pattern.toLowerCase();
  final lowerUrl = rawUrl.toLowerCase();
  final host = _normalizeHostForBlocklist(uri.host);
  final hostPort = uri.hasPort ? '$host:${uri.port}' : host;
  final hostPath = '$hostPort${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}';

  if (lowerPattern.contains('://')) {
    if (pattern.contains('*') || pattern.contains('?')) {
      final re = RegExp(
        _globToRegExpSource(lowerPattern),
        caseSensitive: false,
      );
      if (re.hasMatch(lowerUrl) || re.hasMatch(hostPath)) return true;
      // Also try matching against host + path without leading slash quirks.
      return re.hasMatch('$host${uri.path}');
    }
    final parsed = Uri.tryParse(pattern);
    if (parsed == null || parsed.host.isEmpty) return false;
    if (parsed.scheme.toLowerCase() != uri.scheme.toLowerCase()) return false;
    final parsedHost = _normalizeHostForBlocklist(parsed.host);
    final parsedPort = parsed.hasPort ? parsed.port : null;
    if (!_hostMatchesEntry(host, uri.hasPort ? uri.port : null,
        parsedPort == null ? parsedHost : '$parsedHost:$parsedPort')) {
      return false;
    }
    final path = parsed.path;
    if (path.isEmpty || path == '/') return true;
    return lowerUrl.startsWith(lowerPattern) ||
        ('${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}')
            .toLowerCase()
            .startsWith(path.toLowerCase());
  }

  if (pattern.contains('*') || pattern.contains('?')) {
    final re = RegExp(
      _globToRegExpSource(lowerPattern),
      caseSensitive: false,
    );
    if (re.hasMatch(lowerUrl) ||
        re.hasMatch(host) ||
        re.hasMatch(hostPort) ||
        re.hasMatch(hostPath)) {
      return true;
    }
    // Host-only glob like `*.bad.test` should ignore path.
    if (!lowerPattern.contains('/')) {
      return re.hasMatch(host);
    }
    return false;
  }

  final slash = pattern.indexOf('/');
  if (slash > 0) {
    final hostPart = pattern.substring(0, slash);
    final pathPart = pattern.substring(slash).toLowerCase();
    if (!_hostMatchesEntry(host, uri.hasPort ? uri.port : null, hostPart)) {
      return false;
    }
    final fullPath =
        '${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}'.toLowerCase();
    return fullPath.startsWith(pathPart) || lowerUrl.startsWith(lowerPattern);
  }

  return _hostMatchesEntry(host, uri.hasPort ? uri.port : null, pattern);
}

bool _isIpLiteral(String host) {
  if (host.contains(':')) return true;
  final parts = host.split('.');
  if (parts.length != 4) return false;
  for (final p in parts) {
    final n = int.tryParse(p);
    if (n == null || n < 0 || n > 255) return false;
  }
  return true;
}

SafeBrowsingVerdict? _phishingHeuristic(Uri uri, String rawUrl) {
  if (uri.userInfo.isNotEmpty) {
    return const SafeBrowsingVerdict.blocked(
      'phishing heuristic: "@" userinfo/authority trick in URL',
      'phishing',
    );
  }
  final host = _normalizeHostForBlocklist(uri.host);
  if (host.isEmpty) return null;
  final labels = host.split('.').where((l) => l.isNotEmpty).toList();
  for (final label in labels) {
    if (label.startsWith('xn--')) {
      return SafeBrowsingVerdict.blocked(
        'phishing heuristic: suspicious punycode/IDN homograph host "$host"',
        'phishing',
      );
    }
  }

  var hasLatin = false;
  var hasCyrillicOrGreek = false;
  for (final rune in host.runes) {
    if (rune >= 0x41 && rune <= 0x7a) {
      hasLatin = true;
    } else if ((rune >= 0x0400 && rune <= 0x04ff) ||
        (rune >= 0x0370 && rune <= 0x03ff)) {
      hasCyrillicOrGreek = true;
    }
  }
  if (hasLatin && hasCyrillicOrGreek) {
    return SafeBrowsingVerdict.blocked(
      'phishing heuristic: mixed-script IDN host "$host"',
      'phishing',
    );
  }

  final hyphenCount = '-'.allMatches(host).length;
  final credentialTokensInHost = _credentialTokens
      .where((token) => host.contains(token))
      .toList(growable: false);
  final credentialLookingHost = credentialTokensInHost.isNotEmpty;
  final hasBrand = _brandTokens.any(host.contains);

  if (credentialLookingHost &&
      hyphenCount >= 2 &&
      (hasBrand || credentialTokensInHost.length >= 2 || hyphenCount >= 3)) {
    return SafeBrowsingVerdict.blocked(
      'phishing heuristic: credential-looking host "$host" with excessive hyphens',
      'phishing',
    );
  }
  if (credentialLookingHost && hyphenCount >= 1 && hasBrand) {
    return SafeBrowsingVerdict.blocked(
      'phishing heuristic: brand/credential host "$host" with hyphens',
      'phishing',
    );
  }
  if (credentialLookingHost && host.length > 48) {
    return SafeBrowsingVerdict.blocked(
      'phishing heuristic: overly long credential-looking host "$host"',
      'phishing',
    );
  }
  if (host.length > 80) {
    return SafeBrowsingVerdict.blocked(
      'phishing heuristic: excessively long hostname',
      'phishing',
    );
  }
  if (rawUrl.length > 256) {
    return const SafeBrowsingVerdict.blocked(
      'phishing heuristic: excessively long URL',
      'phishing',
    );
  }
  // IP-literal hosts with credential paths are a common phishing pattern, but
  // keep loopback/local development URLs allowed.
  if (_isIpLiteral(host)) {
    final loopback = host == '127.0.0.1' ||
        host.startsWith('127.') ||
        host == '::1' ||
        host == '0:0:0:0:0:0:0:1';
    final path = uri.path.toLowerCase();
    final sensitivePath = const [
      '/login',
      '/signin',
      '/verify',
      '/account',
      '/password',
      '/paypal',
    ].any(path.contains);
    if (!loopback &&
        sensitivePath &&
        (rawUrl.length > 120 ||
            credentialTokensInHost.isNotEmpty ||
            path.split('/').where((s) => s.isNotEmpty).length >= 2)) {
      return SafeBrowsingVerdict.blocked(
        'phishing heuristic: credential path on plain IP host',
        'phishing',
      );
    }
  }
  return null;
}

/// Evaluates [url] against blocklists and phishing heuristics.
///
/// [blockedHosts] entries match the host or any subdomain (wildcard prefixes
/// such as `*.example.test` are supported). [urlBlocklist] entries may be
/// hosts, host/path prefixes or URL globs. When [environment] is null the
/// process environment is read (only `BROWSER_BLOCKLIST` is consulted).
SafeBrowsingVerdict evaluateSafeBrowsingUrl(
  String url, {
  Iterable<String> blockedHosts = const [],
  Iterable<String> urlBlocklist = const [],
  Map<String, String>? environment,
  bool enableHeuristics = true,
  bool includeDefaults = true,
}) {
  final raw = url.trim();
  final uri = Uri.tryParse(raw);
  if (uri == null || uri.host.isEmpty) {
    return const SafeBrowsingVerdict.allowed();
  }
  final host = _normalizeHostForBlocklist(uri.host);
  final port = uri.hasPort ? uri.port : null;

  final explicitHosts = <String>[
    if (includeDefaults) ...defaultSafeBrowsingBlocklist,
    ...blockedHosts,
  ];
  for (final entry in explicitHosts) {
    if (_hostMatchesEntry(host, port, entry)) {
      return SafeBrowsingVerdict.blocked(
        'host is on the blocklist: $host',
        'blocklist',
      );
    }
  }

  final patterns = <String>[...urlBlocklist];
  final env = environment ?? Platform.environment;
  final envList = env['BROWSER_BLOCKLIST'];
  if (envList != null) {
    for (final part in envList.split(RegExp(r'[,\n\r]+'))) {
      if (part.trim().isNotEmpty) patterns.add(part.trim());
    }
  }
  for (final entry in patterns) {
    if (_matchesUrlEntry(entry, uri, raw)) {
      return SafeBrowsingVerdict.blocked(
        'URL matched blocklist pattern "$entry"',
        'blocklist',
      );
    }
  }

  if (enableHeuristics) {
    final heuristic = _phishingHeuristic(uri, raw);
    if (heuristic != null) return heuristic;
  }
  return const SafeBrowsingVerdict.allowed();
}

/// Convenience alias used by callers/tests.
SafeBrowsingVerdict checkSafeBrowsingUrl(
  String url, {
  Iterable<String> blockedHosts = const [],
  Iterable<String> urlBlocklist = const [],
  Map<String, String>? environment,
  bool enableHeuristics = true,
  bool includeDefaults = true,
}) =>
    evaluateSafeBrowsingUrl(
      url,
      blockedHosts: blockedHosts,
      urlBlocklist: urlBlocklist,
      environment: environment,
      enableHeuristics: enableHeuristics,
      includeDefaults: includeDefaults,
    );

/// Stateful wrapper around [evaluateSafeBrowsingUrl].
class SafeBrowsingChecker {
  final Set<String> blockedHosts;
  final List<String> urlPatterns;
  final bool enableHeuristics;
  final bool includeDefaults;
  final Map<String, String>? environment;

  const SafeBrowsingChecker({
    this.blockedHosts = const {},
    this.urlPatterns = const [],
    this.enableHeuristics = true,
    this.includeDefaults = true,
    this.environment,
  });

  SafeBrowsingVerdict check(String url) => evaluateSafeBrowsingUrl(
        url,
        blockedHosts: blockedHosts,
        urlBlocklist: urlPatterns,
        environment: environment,
        enableHeuristics: enableHeuristics,
        includeDefaults: includeDefaults,
      );

  static SafeBrowsingVerdict checkUrl(
    String url, {
    Iterable<String> blockedHosts = const [],
    Iterable<String> urlBlocklist = const [],
    Map<String, String>? environment,
    bool enableHeuristics = true,
    bool includeDefaults = true,
  }) =>
      evaluateSafeBrowsingUrl(
        url,
        blockedHosts: blockedHosts,
        urlBlocklist: urlBlocklist,
        environment: environment,
        enableHeuristics: enableHeuristics,
        includeDefaults: includeDefaults,
      );
}

/// Static facade for Safe Browsing checks.
class SafeBrowsing {
  static SafeBrowsingVerdict check(
    String url, {
    Iterable<String> blockedHosts = const [],
    Iterable<String> urlBlocklist = const [],
    Map<String, String>? environment,
    bool enableHeuristics = true,
  }) =>
      evaluateSafeBrowsingUrl(
        url,
        blockedHosts: blockedHosts,
        urlBlocklist: urlBlocklist,
        environment: environment,
        enableHeuristics: enableHeuristics,
      );
}
