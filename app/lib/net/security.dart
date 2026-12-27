// Pure browser security policy helpers used by the live page loader:
//  - Content-Security-Policy parsing and source matching
//  - mixed-content detection (http subresources on https pages)
//  - Strict-Transport-Security parsing and in-memory host store
//  - CORS response validation for fetch/XHR

/// A parsed Content-Security-Policy (possibly several comma-separated
/// policies, or a combination of a header policy and `<meta>` policies).
///
/// All policies must allow a resource for it to be allowed. A resource kind
/// with no matching directive and no `default-src` is allowed.
class CspPolicy {
  static const Set<String> _supportedDirectives = {
    'default-src',
    'script-src',
    'style-src',
    'img-src',
    'connect-src',
  };

  final List<Map<String, List<String>>> _policies;
  final Uri? documentUri;

  const CspPolicy._(this._policies, {this.documentUri});

  /// Parses a `Content-Security-Policy` header value. Returns `null` when the
  /// header is missing/empty or contains no supported directives.
  static CspPolicy? parseHeader(String? header, {Uri? documentUri}) {
    if (header == null || header.trim().isEmpty) return null;
    final policies = <Map<String, List<String>>>[];
    for (final rawPolicy in header.split(',')) {
      final parsed = _parseSinglePolicy(rawPolicy);
      if (parsed.isNotEmpty) policies.add(parsed);
    }
    if (policies.isEmpty) return null;
    return CspPolicy._(List.unmodifiable(policies), documentUri: documentUri);
  }

  /// Extracts and parses all `<meta http-equiv="Content-Security-Policy">`
  /// tags from [html]. Returns `null` if none are present/valid.
  static CspPolicy? fromHtmlMeta(String html, {Uri? documentUri}) {
    final policies = <CspPolicy>[];
    final metaRe = RegExp(r'<meta\b([^>]*)>', caseSensitive: false);
    for (final match in metaRe.allMatches(html)) {
      final attrs = _parseHtmlAttrs(match.group(1)!);
      final equiv = (attrs['http-equiv'] ?? '').trim().toLowerCase();
      if (equiv != 'content-security-policy') continue;
      final content = (attrs['content'] ?? '').trim();
      if (content.isEmpty) continue;
      final parsed = parseHeader(content, documentUri: documentUri);
      if (parsed != null) policies.add(parsed);
    }
    if (policies.isEmpty) return null;
    return combine(policies, documentUri: documentUri);
  }

  /// Combines several parsed policies into one enforcing all of them.
  static CspPolicy? combine(
    Iterable<CspPolicy?> policies, {
    Uri? documentUri,
  }) {
    final parts = <Map<String, List<String>>>[];
    Uri? doc;
    for (final policy in policies) {
      if (policy == null) continue;
      parts.addAll(policy._policies);
      doc ??= policy.documentUri;
    }
    if (parts.isEmpty) return null;
    return CspPolicy._(
      List.unmodifiable(parts),
      documentUri: documentUri ?? doc,
    );
  }

  /// Whether [url] is allowed as a [kind] resource. [kind] is one of
  /// script/module, style/stylesheet, image/img, connect/xhr/fetch; other
  /// kinds fall back to `default-src`.
  bool allows(String url, String kind, {Uri? documentUri}) {
    if (_policies.isEmpty) return true;
    final effectiveDoc = documentUri ?? this.documentUri;
    Uri? uri = Uri.tryParse(url.trim());
    if (uri == null) return false;
    if (!uri.hasScheme && effectiveDoc != null) {
      try {
        uri = effectiveDoc.resolveUri(uri);
      } catch (_) {
        return false;
      }
    }
    final directive = _directiveForKind(kind);
    for (final policy in _policies) {
      final List<String>? sources;
      if (directive == 'default-src') {
        sources = policy['default-src'];
      } else {
        sources = policy[directive] ?? policy['default-src'];
      }
      if (sources == null) continue; // No governing directive => allowed.
      if (!_matchesAnySource(sources, uri, effectiveDoc)) return false;
    }
    return true;
  }

  static Map<String, List<String>> _parseSinglePolicy(String raw) {
    final directives = <String, List<String>>{};
    for (final rawDirective in raw.split(';')) {
      final trimmed = rawDirective.trim();
      if (trimmed.isEmpty) continue;
      final tokens = trimmed.split(RegExp(r'\s+'));
      final name = tokens.first.toLowerCase();
      if (!_supportedDirectives.contains(name)) continue;
      if (directives.containsKey(name)) continue; // First directive wins.
      directives[name] = List<String>.unmodifiable(tokens.skip(1));
    }
    return directives;
  }

  static String _directiveForKind(String kind) {
    switch (kind.trim().toLowerCase()) {
      case 'script':
      case 'module':
      case 'script-src':
        return 'script-src';
      case 'style':
      case 'stylesheet':
      case 'css':
      case 'style-src':
        return 'style-src';
      case 'image':
      case 'img':
      case 'img-src':
        return 'img-src';
      case 'connect':
      case 'xhr':
      case 'fetch':
      case 'connect-src':
        return 'connect-src';
      default:
        return 'default-src';
    }
  }

  static bool _matchesAnySource(
    List<String> sources,
    Uri uri,
    Uri? documentUri,
  ) {
    for (final raw in sources) {
      final source = raw.trim();
      if (source.isEmpty) continue;
      if (_matchesSource(source, uri, documentUri)) return true;
    }
    return false;
  }

  static bool _matchesSource(String rawSource, Uri uri, Uri? documentUri) {
    final source = rawSource.trim();
    final lower = source.toLowerCase();

    if (lower == "'none'") return false;
    if (lower == "'self'") {
      if (documentUri == null) return false;
      return _sameOrigin(uri, documentUri);
    }
    if (lower == '*') {
      final scheme = uri.scheme.toLowerCase();
      return scheme == 'http' ||
          scheme == 'https' ||
          scheme == 'ws' ||
          scheme == 'wss';
    }

    // Scheme source, e.g. `https:` or `data:`.
    if (lower.endsWith(':') &&
        !lower.contains('://') &&
        !lower.contains('*')) {
      return uri.scheme.toLowerCase() == lower.substring(0, lower.length - 1);
    }

    // Quoted keywords such as 'unsafe-inline', hashes and nonces do not
    // match external resource URLs.
    if (source.startsWith("'") && source.endsWith("'")) return false;

    // Host source with optional scheme and port: `example.com`,
    // `*.example.com:8443`, `https://example.com:443`.
    var token = source;
    String? requiredScheme;
    final schemeIdx = token.indexOf('://');
    if (schemeIdx >= 0) {
      requiredScheme = token.substring(0, schemeIdx).toLowerCase();
      token = token.substring(schemeIdx + 3);
    }
    final slashIdx = token.indexOf('/');
    if (slashIdx >= 0) token = token.substring(0, slashIdx);
    if (token.isEmpty) return false;

    String hostPart = token;
    String? portPart;
    if (token.startsWith('[')) {
      // IPv6 literal, optionally followed by :port.
      final close = token.indexOf(']');
      if (close < 0) return false;
      hostPart = token.substring(0, close + 1);
      if (close + 1 < token.length && token[close + 1] == ':') {
        portPart = token.substring(close + 2);
      }
    } else {
      final colonIdx = token.lastIndexOf(':');
      if (colonIdx >= 0) {
        hostPart = token.substring(0, colonIdx);
        portPart = token.substring(colonIdx + 1);
      }
    }
    hostPart = hostPart.toLowerCase();

    if (requiredScheme != null &&
        requiredScheme != uri.scheme.toLowerCase()) {
      return false;
    }

    final host = uri.host.toLowerCase();
    if (hostPart.startsWith('*.')) {
      final suffix = hostPart.substring(1); // Includes leading dot.
      if (!host.endsWith(suffix) || host.length <= suffix.length) return false;
    } else if (hostPart != '*') {
      final uriHost = uri.host.toLowerCase();
      if (uriHost != hostPart) return false;
    }

    if (portPart != null && portPart.isNotEmpty) {
      if (portPart == '*') return true;
      final requiredPort = int.tryParse(portPart);
      if (requiredPort == null) return false;
      final uriPort = _effectivePort(uri);
      if (uriPort != requiredPort) return false;
    } else {
      // Omitted port matches the default port for the URL's scheme.
      final defaultPort = _defaultPort(uri.scheme);
      if (defaultPort != null && _effectivePort(uri) != defaultPort) {
        return false;
      }
    }
    return true;
  }

  static bool _sameOrigin(Uri a, Uri b) {
    if (a.scheme.isEmpty || b.scheme.isEmpty) return false;
    if (a.scheme.toLowerCase() != b.scheme.toLowerCase()) return false;
    if (a.host.toLowerCase() != b.host.toLowerCase()) return false;
    return _effectivePort(a) == _effectivePort(b);
  }

  static int? _defaultPort(String scheme) {
    switch (scheme.toLowerCase()) {
      case 'http':
      case 'ws':
        return 80;
      case 'https':
      case 'wss':
        return 443;
      default:
        return null;
    }
  }

  static int _effectivePort(Uri uri) {
    if (uri.hasPort) return uri.port;
    return _defaultPort(uri.scheme) ?? uri.port;
  }

  static Map<String, String> _parseHtmlAttrs(String tag) {
    final attrs = <String, String>{};
    final re = RegExp(
      r'''([A-Za-z0-9_:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))''',
    );
    for (final match in re.allMatches(tag)) {
      final value = match.group(2) ?? match.group(3) ?? match.group(4) ?? '';
      attrs[match.group(1)!.toLowerCase()] = _decodeBasicEntities(value);
    }
    return attrs;
  }

  static String _decodeBasicEntities(String input) {
    return input
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&amp;', '&');
  }
}

/// Returns a description of why [resourceUrl] is blocked as mixed content,
/// or `null` when it is allowed. HTTP subresources on HTTPS pages are blocked.
String? mixedContentBlockReason(String pageUrl, String resourceUrl) {
  final page = Uri.tryParse(pageUrl.trim());
  final resource = Uri.tryParse(resourceUrl.trim());
  if (page == null || resource == null) return null;
  if (page.scheme.toLowerCase() != 'https') return null;
  if (resource.scheme.toLowerCase() == 'http') {
    return 'mixed content: http:// subresource on https:// page';
  }
  return null;
}

/// Whether [resourceUrl] must be blocked as mixed content on [pageUrl].
bool isMixedContentBlocked(String pageUrl, String resourceUrl) {
  return mixedContentBlockReason(pageUrl, resourceUrl) != null;
}

/// Parsed `Strict-Transport-Security` policy.
class HstsPolicy {
  final int maxAgeSeconds;
  final bool includeSubDomains;

  const HstsPolicy({
    required this.maxAgeSeconds,
    this.includeSubDomains = false,
  });

  static HstsPolicy? parse(String? header) => parseHstsHeader(header);
}

/// Parses a `Strict-Transport-Security` header, returning `null` when the
/// header is missing, malformed, or has a non-positive max-age.
HstsPolicy? parseHstsHeader(String? header) {
  if (header == null || header.trim().isEmpty) return null;
  int? maxAge;
  var includeSubDomains = false;
  for (final rawPart in header.split(';')) {
    final part = rawPart.trim();
    if (part.isEmpty) continue;
    final eq = part.indexOf('=');
    if (eq < 0) {
      if (part.toLowerCase() == 'includesubdomains') {
        includeSubDomains = true;
      }
      continue;
    }
    final name = part.substring(0, eq).trim().toLowerCase();
    var value = part.substring(eq + 1).trim();
    if (value.length >= 2 &&
        value.startsWith('"') &&
        value.endsWith('"')) {
      value = value.substring(1, value.length - 1);
    }
    if (name == 'max-age') {
      maxAge = int.tryParse(value);
    }
  }
  if (maxAge == null || maxAge <= 0) return null;
  return HstsPolicy(
    maxAgeSeconds: maxAge,
    includeSubDomains: includeSubDomains,
  );
}

class HstsEntry {
  final String host;
  final DateTime expiresAt;
  final bool includeSubDomains;

  const HstsEntry({
    required this.host,
    required this.expiresAt,
    required this.includeSubDomains,
  });
}

/// In-memory HSTS host store with expiry and `includeSubDomains` matching.
class HstsStore {
  final Map<String, HstsEntry> _entries = {};

  int get length => _entries.length;

  static String _normalizeHost(String host) {
    var value = host.trim().toLowerCase();
    if (value.startsWith('[') && value.endsWith(']')) {
      value = value.substring(1, value.length - 1);
    }
    if (value.endsWith('.')) value = value.substring(0, value.length - 1);
    return value;
  }

  void record(String host, HstsPolicy policy, {DateTime? now}) {
    final key = _normalizeHost(host);
    if (key.isEmpty || policy.maxAgeSeconds <= 0) {
      _entries.remove(key);
      return;
    }
    final base = now ?? DateTime.now();
    _entries[key] = HstsEntry(
      host: key,
      expiresAt: base.add(Duration(seconds: policy.maxAgeSeconds)),
      includeSubDomains: policy.includeSubDomains,
    );
  }

  void recordFromHeader(String host, String? header, {DateTime? now}) {
    if (header == null) return;
    final policy = parseHstsHeader(header);
    if (policy != null) {
      record(host, policy, now: now);
      return;
    }
    final maxAgeZero = RegExp(
      r'''\bmax-age\s*=\s*"?0"?\b''',
      caseSensitive: false,
    ).hasMatch(header);
    if (maxAgeZero) remove(host);
  }

  void remove(String host) {
    _entries.remove(_normalizeHost(host));
  }

  bool isKnownHost(String host, {DateTime? now}) {
    var normalized = _normalizeHost(host);
    if (normalized.isEmpty) return false;
    final current = now ?? DateTime.now();
    final labels = normalized.split('.');
    for (var i = 0; i < labels.length; i++) {
      final candidate = labels.sublist(i).join('.');
      final entry = _entries[candidate];
      if (entry == null) continue;
      if (!entry.expiresAt.isAfter(current)) {
        _entries.remove(candidate);
        continue;
      }
      if (i == 0 || entry.includeSubDomains) return true;
    }
    return false;
  }

  bool shouldUpgrade(String url, {DateTime? now}) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.scheme.toLowerCase() != 'http') return false;
    if (uri.host.isEmpty) return false;
    return isKnownHost(uri.host, now: now);
  }

  String upgradeUrl(String url, {DateTime? now}) {
    if (!shouldUpgrade(url, now: now)) return url;
    final uri = Uri.parse(url.trim());
    return uri.replace(scheme: 'https').toString();
  }

  void clear() => _entries.clear();
}

/// Returns the serialized origin (`scheme://host[:port]`) for [url], or
/// `null` if the URL has no authority/origin.
String? originOfUrl(String? url) {
  if (url == null || url.trim().isEmpty) return null;
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
  return uri.origin.toLowerCase();
}

String _normalizeOrigin(String origin) {
  final trimmed = origin.trim();
  if (trimmed.isEmpty) return '';
  if (trimmed == 'null') return 'null';
  final uri = Uri.tryParse(trimmed);
  if (uri != null && uri.hasScheme && uri.host.isNotEmpty) {
    return uri.origin.toLowerCase();
  }
  return trimmed.toLowerCase().replaceAll(RegExp(r'/+$'), '');
}

String? _corsHeader(Map<String, String> headers, String name) {
  final lower = name.toLowerCase();
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == lower) return entry.value;
  }
  return null;
}

/// Returns `null` when the response in [headers] is allowed for a fetch/XHR
/// made from a document at [pageOrigin] to a resource at [requestOrigin];
/// otherwise returns a human-readable block reason.
///
/// Same-origin responses are always allowed. Cross-origin responses require
/// `Access-Control-Allow-Origin: *` or the document origin. Credentialed
/// requests require an exact origin (not `*`) and
/// `Access-Control-Allow-Credentials: true`.
String? corsBlockReason(
  Map<String, String> headers,
  String requestOrigin,
  String pageOrigin, {
  bool credentials = false,
}) {
  final target = _normalizeOrigin(requestOrigin);
  final page = _normalizeOrigin(pageOrigin);
  if (target.isEmpty || page.isEmpty) return null;
  if (target == page) return null; // Same-origin.

  final acao = _corsHeader(headers, 'access-control-allow-origin')?.trim();
  if (acao == null || acao.isEmpty) {
    return 'missing Access-Control-Allow-Origin';
  }
  if (credentials) {
    if (acao == '*') {
      return 'wildcard Access-Control-Allow-Origin is not allowed with credentials';
    }
    final acac = _corsHeader(
      headers,
      'access-control-allow-credentials',
    )?.trim().toLowerCase();
    if (acac != 'true') {
      return 'Access-Control-Allow-Credentials must be true for credentialed requests';
    }
    if (_normalizeOrigin(acao) != page) {
      return 'Access-Control-Allow-Origin does not match request origin';
    }
    return null;
  }
  if (acao == '*') return null;
  if (_normalizeOrigin(acao) == page) return null;
  return 'Access-Control-Allow-Origin does not match request origin';
}

/// Whether a cross-origin fetch/XHR response is allowed by CORS.
bool corsAllows(
  Map<String, String> headers,
  String requestOrigin,
  String pageOrigin, {
  bool credentials = false,
}) {
  return corsBlockReason(
        headers,
        requestOrigin,
        pageOrigin,
        credentials: credentials,
      ) ==
      null;
}

// ---------------------------------------------------------------------------
// Cross-Origin-Opener-Policy (COOP)
// ---------------------------------------------------------------------------

/// Parsed `Cross-Origin-Opener-Policy` value.
enum CoopPolicy {
  unsafeNone('unsafe-none'),
  sameOriginAllowPopups('same-origin-allow-popups'),
  sameOrigin('same-origin');

  final String value;
  const CoopPolicy(this.value);

  @override
  String toString() => value;
}

CoopPolicy parseCoopHeader(String? header) {
  final token = (header ?? '').split(',').first.trim().toLowerCase();
  switch (token) {
    case 'same-origin':
      return CoopPolicy.sameOrigin;
    case 'same-origin-allow-popups':
      return CoopPolicy.sameOriginAllowPopups;
    case 'unsafe-none':
    default:
      return CoopPolicy.unsafeNone;
  }
}

CoopPolicy parseCrossOriginOpenerPolicy(String? header) =>
    parseCoopHeader(header);

String? _securityHeader(Map<String, String> headers, String name) {
  final lower = name.toLowerCase();
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == lower) return entry.value;
  }
  return null;
}

CoopPolicy coopPolicyFromHeaders(Map<String, String> headers) =>
    parseCoopHeader(_securityHeader(headers, 'cross-origin-opener-policy'));

// ---------------------------------------------------------------------------
// Cross-Origin-Embedder-Policy (COEP)
// ---------------------------------------------------------------------------

/// Parsed `Cross-Origin-Embedder-Policy` value.
enum CoepPolicy {
  unsafeNone('unsafe-none'),
  credentialless('credentialless'),
  requireCorp('require-corp');

  final String value;
  const CoepPolicy(this.value);

  @override
  String toString() => value;
}

CoepPolicy parseCoepHeader(String? header) {
  final token = (header ?? '').split(',').first.trim().toLowerCase();
  switch (token) {
    case 'require-corp':
      return CoepPolicy.requireCorp;
    case 'credentialless':
      return CoepPolicy.credentialless;
    case 'unsafe-none':
    default:
      return CoepPolicy.unsafeNone;
  }
}

CoepPolicy parseCrossOriginEmbedderPolicy(String? header) =>
    parseCoepHeader(header);

CoepPolicy coepPolicyFromHeaders(Map<String, String> headers) =>
    parseCoepHeader(_securityHeader(headers, 'cross-origin-embedder-policy'));

/// Whether the document response [headers] enable cross-origin isolation.
///
/// Cross-origin isolation requires `COOP: same-origin` together with
/// `COEP: require-corp` (or the newer `COEP: credentialless`).
bool isCrossOriginIsolated(Map<String, String> headers) {
  final coop = coopPolicyFromHeaders(headers);
  if (coop != CoopPolicy.sameOrigin) return false;
  final coep = coepPolicyFromHeaders(headers);
  return coep == CoepPolicy.requireCorp || coep == CoepPolicy.credentialless;
}

// ---------------------------------------------------------------------------
// Cross-Origin-Resource-Policy (CORP)
// ---------------------------------------------------------------------------

/// Parsed `Cross-Origin-Resource-Policy` value.
enum CorpPolicy {
  crossOrigin('cross-origin'),
  sameSite('same-site'),
  sameOrigin('same-origin');

  final String value;
  const CorpPolicy(this.value);

  @override
  String toString() => value;
}

CorpPolicy? parseCorpHeader(String? header) {
  final token = (header ?? '').split(',').first.trim().toLowerCase();
  switch (token) {
    case 'cross-origin':
      return CorpPolicy.crossOrigin;
    case 'same-site':
      return CorpPolicy.sameSite;
    case 'same-origin':
      return CorpPolicy.sameOrigin;
    default:
      return null;
  }
}

CorpPolicy? parseCrossOriginResourcePolicy(String? header) =>
    parseCorpHeader(header);

CorpPolicy? corpPolicyFromHeaders(Map<String, String> headers) =>
    parseCorpHeader(_securityHeader(headers, 'cross-origin-resource-policy'));

String _siteKeyForOriginString(String originOrUrl) {
  final normalized = _normalizeOrigin(originOrUrl);
  final uri = Uri.tryParse(normalized);
  if (uri == null || uri.scheme.isEmpty || uri.host.isEmpty) return normalized;
  final scheme = uri.scheme.toLowerCase();
  var host = uri.host.toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
  }
  if (host.endsWith('.')) host = host.substring(0, host.length - 1);
  if (host == 'localhost' || _looksLikeIpLiteral(host)) {
    return '$scheme://$host';
  }
  final labels = host.split('.').where((l) => l.isNotEmpty).toList();
  if (labels.length <= 2) return '$scheme://$host';
  return '$scheme://${labels[labels.length - 2]}.${labels[labels.length - 1]}';
}

bool _looksLikeIpLiteral(String host) {
  if (host.contains(':')) return true;
  final parts = host.split('.');
  if (parts.length != 4) return false;
  for (final p in parts) {
    final n = int.tryParse(p);
    if (n == null || n < 0 || n > 255) return false;
  }
  return true;
}

/// Evaluates the `Cross-Origin-Resource-Policy` response header in [headers]
/// for a resource at [resourceOrigin] requested by [requestOrigin].
///
/// A missing or unrecognized CORP header imposes no restriction here (it is
/// still subject to COEP enforcement by the page loader). `cross-origin`
/// allows all request origins, `same-origin` requires matching origins and
/// `same-site` requires schemeful same-site origins.
bool corpAllows(
  Map<String, String> headers,
  String requestOrigin,
  String resourceOrigin,
) {
  final policy = corpPolicyFromHeaders(headers);
  if (policy == null) return true;
  if (policy == CorpPolicy.crossOrigin) return true;
  final requester = _normalizeOrigin(requestOrigin);
  final resource = _normalizeOrigin(resourceOrigin);
  if (requester.isEmpty || resource.isEmpty) return false;
  if (policy == CorpPolicy.sameOrigin) return requester == resource;
  return _siteKeyForOriginString(requester) ==
      _siteKeyForOriginString(resource);
}

// ---------------------------------------------------------------------------
// X-Frame-Options / CSP frame-ancestors
// ---------------------------------------------------------------------------

Iterable<String> _cspPoliciesFromHeaders(Map<String, String> headers) sync* {
  final lower = 'content-security-policy';
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() != lower) continue;
    for (final policy in entry.value.split(',')) {
      final trimmed = policy.trim();
      if (trimmed.isNotEmpty) yield trimmed;
    }
  }
}

List<String>? _frameAncestorsSources(String policy) {
  for (final rawDirective in policy.split(';')) {
    final trimmed = rawDirective.trim();
    if (trimmed.isEmpty) continue;
    final tokens = trimmed.split(RegExp(r'\s+'));
    if (tokens.first.toLowerCase() == 'frame-ancestors') {
      return tokens.skip(1).toList(growable: false);
    }
  }
  return null;
}

bool _frameAncestorListAllows(
  List<String> sources,
  Uri ancestorUri,
  Uri pageUri,
) {
  if (sources.isEmpty) return false;
  for (final raw in sources) {
    final source = raw.trim();
    if (source.isEmpty) continue;
    if (source.toLowerCase() == "'none'") continue;
    if (source == '*') return true;
    if (CspPolicy._matchesSource(source, ancestorUri, pageUri)) return true;
  }
  return false;
}

/// Evaluates `X-Frame-Options` and CSP `frame-ancestors` headers in [headers]
/// for embedding the document at [pageUrl] inside [ancestorUrl].
///
/// A document without either policy header is allowed. `DENY` always blocks,
/// `SAMEORIGIN` requires the ancestor origin to match [pageUrl]'s origin and
/// `ALLOW-FROM <origin>` allows that origin. Every CSP `frame-ancestors`
/// policy must allow the ancestor.
bool frameAncestorsAllows(
  Map<String, String> headers,
  String ancestorUrl,
  String pageUrl,
) {
  final pageUri = Uri.tryParse(pageUrl.trim());
  final ancestorUri = Uri.tryParse(ancestorUrl.trim());
  if (pageUri == null || pageUri.host.isEmpty) return false;
  if (ancestorUri == null || ancestorUri.host.isEmpty) return false;
  if (!ancestorUri.hasScheme) return false;

  final xfo = _securityHeader(headers, 'x-frame-options')?.trim();
  if (xfo != null && xfo.isNotEmpty) {
    final first = xfo.split(',').first.trim();
    final lower = first.toLowerCase();
    if (lower == 'deny') return false;
    if (lower == 'sameorigin') {
      if (_normalizeOrigin(ancestorUrl) != _normalizeOrigin(pageUrl)) {
        return false;
      }
    } else if (lower.startsWith('allow-from')) {
      final allowed = first.substring('allow-from'.length).trim();
      if (allowed.isEmpty) return false;
      if (_normalizeOrigin(allowed) != _normalizeOrigin(ancestorUrl)) {
        return false;
      }
    } else if (lower == 'allowall' || lower == 'invalid') {
      return false;
    }
  }

  for (final policy in _cspPoliciesFromHeaders(headers)) {
    final sources = _frameAncestorsSources(policy);
    if (sources == null) continue;
    if (!_frameAncestorListAllows(sources, ancestorUri, pageUri)) {
      return false;
    }
  }
  return true;
}

/// Named-argument alias for [frameAncestorsAllows].
bool frameAncestorsAllowEmbedding({
  required Map<String, String> headers,
  required String ancestorUrl,
  required String pageUrl,
}) =>
    frameAncestorsAllows(headers, ancestorUrl, pageUrl);

// ---------------------------------------------------------------------------
// Referrer-Policy
// ---------------------------------------------------------------------------

enum ReferrerPolicy {
  noReferrer('no-referrer'),
  noReferrerWhenDowngrade('no-referrer-when-downgrade'),
  origin('origin'),
  originWhenCrossOrigin('origin-when-cross-origin'),
  sameOrigin('same-origin'),
  strictOrigin('strict-origin'),
  strictOriginWhenCrossOrigin('strict-origin-when-cross-origin'),
  unsafeUrl('unsafe-url');

  final String value;
  const ReferrerPolicy(this.value);

  @override
  String toString() => value;
}

/// Parses a `Referrer-Policy` header value. Returns `null` when the header is
/// absent or contains no recognized policy token. Per the Fetch standard the
/// last recognized token wins for comma-separated lists.
ReferrerPolicy? parseReferrerPolicy(String? header) {
  if (header == null || header.trim().isEmpty) return null;
  ReferrerPolicy? result;
  for (final rawPart in header.split(',')) {
    final token = rawPart.trim().toLowerCase();
    switch (token) {
      case 'no-referrer':
        result = ReferrerPolicy.noReferrer;
        break;
      case 'no-referrer-when-downgrade':
        result = ReferrerPolicy.noReferrerWhenDowngrade;
        break;
      case 'origin':
        result = ReferrerPolicy.origin;
        break;
      case 'origin-when-cross-origin':
        result = ReferrerPolicy.originWhenCrossOrigin;
        break;
      case 'same-origin':
        result = ReferrerPolicy.sameOrigin;
        break;
      case 'strict-origin':
        result = ReferrerPolicy.strictOrigin;
        break;
      case 'strict-origin-when-cross-origin':
        result = ReferrerPolicy.strictOriginWhenCrossOrigin;
        break;
      case 'unsafe-url':
        result = ReferrerPolicy.unsafeUrl;
        break;
    }
  }
  return result;
}

ReferrerPolicy? parseReferrerPolicyHeader(String? header) =>
    parseReferrerPolicy(header);

ReferrerPolicy? referrerPolicyFromHeaders(Map<String, String> headers) =>
    parseReferrerPolicy(_securityHeader(headers, 'referrer-policy'));

String _stripUrlForReferrer(Uri uri) {
  var clean = uri.removeFragment();
  if (clean.userInfo.isNotEmpty) {
    clean = Uri(
      scheme: clean.scheme,
      host: clean.host,
      port: clean.hasPort ? clean.port : null,
      path: clean.path,
      query: clean.hasQuery ? clean.query : null,
    );
  }
  return clean.toString();
}

String _referrerOriginValue(Uri uri) {
  final origin = originOfUrl(uri.toString());
  if (origin == null || origin.isEmpty) return '';
  return origin.endsWith('/') ? origin : '$origin/';
}

/// Computes the `Referer` header value for a request from [pageUrl] to
/// [targetUrl] under [policy].
///
/// [policy] may be a [ReferrerPolicy], a header string, or `null`. When the
/// policy is absent/unrecognized the full page URL (without fragment or
/// credentials) is returned, preserving the loader's legacy default behavior.
/// Returns `null` when no referrer should be sent.
String? referrerHeaderFor(
  Object? policy,
  String pageUrl,
  String targetUrl,
) {
  final pageUri = Uri.tryParse(pageUrl.trim());
  final targetUri = Uri.tryParse(targetUrl.trim());
  if (pageUri == null ||
      pageUri.scheme.isEmpty ||
      pageUri.host.isEmpty ||
      targetUri == null) {
    return null;
  }
  ReferrerPolicy? parsed;
  if (policy is ReferrerPolicy) {
    parsed = policy;
  } else if (policy is String) {
    parsed = parseReferrerPolicy(policy);
  }
  final full = _stripUrlForReferrer(pageUri);
  if (parsed == null) return full;
  final origin = _referrerOriginValue(pageUri);
  final pageScheme = pageUri.scheme.toLowerCase();
  final targetScheme = targetUri.scheme.toLowerCase();
  final sameOrigin =
      _normalizeOrigin(pageUrl) == _normalizeOrigin(targetUrl);
  final downgrade =
      pageScheme == 'https' && (targetScheme == 'http' || targetScheme == 'ws');
  switch (parsed) {
    case ReferrerPolicy.noReferrer:
      return null;
    case ReferrerPolicy.noReferrerWhenDowngrade:
      return downgrade ? null : full;
    case ReferrerPolicy.origin:
      return origin.isEmpty ? null : origin;
    case ReferrerPolicy.originWhenCrossOrigin:
      return sameOrigin ? full : (origin.isEmpty ? null : origin);
    case ReferrerPolicy.sameOrigin:
      return sameOrigin ? full : null;
    case ReferrerPolicy.strictOrigin:
      if (downgrade) return null;
      return origin.isEmpty ? null : origin;
    case ReferrerPolicy.strictOriginWhenCrossOrigin:
      if (downgrade) return null;
      if (sameOrigin) return full;
      return origin.isEmpty ? null : origin;
    case ReferrerPolicy.unsafeUrl:
      return full;
  }
}

// ---------------------------------------------------------------------------
// Permissions-Policy
// ---------------------------------------------------------------------------

class PermissionsPolicyFeature {
  final String name;
  final List<String> allowlist;
  final bool allowAll;

  const PermissionsPolicyFeature({
    required this.name,
    required this.allowlist,
    required this.allowAll,
  });

  bool get denied => !allowAll && allowlist.isEmpty;

  bool allows(String origin, {String? selfOrigin}) {
    if (allowAll) return true;
    if (allowlist.isEmpty) return false;
    final target = _normalizeOrigin(origin);
    if (target.isEmpty) return false;
    for (final rawToken in allowlist) {
      final token = rawToken.trim();
      final lower = token.toLowerCase();
      if (lower == '*') return true;
      if (lower == 'self' || lower == "'self'" || lower == '"self"') {
        if (selfOrigin != null &&
            selfOrigin.trim().isNotEmpty &&
            _normalizeOrigin(selfOrigin) == target) {
          return true;
        }
        continue;
      }
      if (lower == 'src') continue;
      if (_normalizeOrigin(token) == target) return true;
    }
    return false;
  }
}

class PermissionsPolicy {
  final Map<String, PermissionsPolicyFeature> features;

  const PermissionsPolicy(this.features);

  bool get isEmpty => features.isEmpty;
  int get length => features.length;
  Iterable<String> get keys => features.keys;
  Iterable<PermissionsPolicyFeature> get values => features.values;
  bool containsKey(String feature) =>
      features.containsKey(feature.trim().toLowerCase());
  PermissionsPolicyFeature? operator [](String feature) =>
      features[feature.trim().toLowerCase()];

  static PermissionsPolicy parse(String? header) {
    final features = parsePermissionsPolicyMap(header);
    final map = <String, PermissionsPolicyFeature>{};
    map.addAll(features);
    return PermissionsPolicy(Map.unmodifiable(map));
  }

  /// Whether [feature] is allowed for [origin]. Unknown/unlisted features are
  /// unrestricted and therefore allowed.
  bool allows(String feature, String origin, {String? selfOrigin}) {
    final key = feature.trim().toLowerCase();
    final entry = features[key];
    if (entry == null) return true;
    return entry.allows(origin, selfOrigin: selfOrigin);
  }
}

List<String> _splitPermissionsItems(String input) {
  final items = <String>[];
  final current = StringBuffer();
  var depth = 0;
  String? quote;
  for (var i = 0; i < input.length; i++) {
    final ch = input[i];
    if (quote != null) {
      current.write(ch);
      if (ch == quote) quote = null;
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
      current.write(ch);
      continue;
    }
    if (ch == '(') depth++;
    if (ch == ')' && depth > 0) depth--;
    if (ch == ',' && depth == 0) {
      items.add(current.toString());
      current.clear();
    } else {
      current.write(ch);
    }
  }
  items.add(current.toString());
  return items;
}

List<String> _parsePermissionsAllowlist(String rawValue) {
  var value = rawValue.trim();
  if (value.isEmpty) return const [];
  if (value == '*') return const ['*'];
  if (value.startsWith('(')) {
    final close = value.lastIndexOf(')');
    value = close > 0 ? value.substring(1, close) : value.substring(1);
  }
  final tokens = <String>[];
  final re = RegExp(r'''"[^"]*"|'[^']*'|[^\s]+''');
  for (final match in re.allMatches(value)) {
    var token = match.group(0)!.trim();
    if (token.isEmpty) continue;
    if (token.length >= 2 &&
        ((token.startsWith('"') && token.endsWith('"')) ||
            (token.startsWith("'") && token.endsWith("'")))) {
      token = token.substring(1, token.length - 1).trim();
    }
    if (token.isEmpty) continue;
    final lower = token.toLowerCase();
    if (lower == 'self') token = 'self';
    if (lower == '*') token = '*';
    tokens.add(token);
  }
  return tokens;
}

/// Parses a `Permissions-Policy` header into a map of feature name to feature
/// allowlist/deny directive.
Map<String, PermissionsPolicyFeature> parsePermissionsPolicyMap(
  String? header,
) {
  final result = <String, PermissionsPolicyFeature>{};
  if (header == null || header.trim().isEmpty) return result;
  for (final item in _splitPermissionsItems(header)) {
    final trimmed = item.trim();
    if (trimmed.isEmpty) continue;
    final eq = trimmed.indexOf('=');
    if (eq <= 0) continue;
    final name = trimmed.substring(0, eq).trim().toLowerCase();
    if (name.isEmpty) continue;
    final rawValue = trimmed.substring(eq + 1).trim();
    final allowAll = rawValue == '*' ||
        rawValue == '(*)' ||
        _parsePermissionsAllowlist(rawValue).contains('*');
    final allowlist = allowAll
        ? const <String>['*']
        : List<String>.unmodifiable(_parsePermissionsAllowlist(rawValue));
    result[name] = PermissionsPolicyFeature(
      name: name,
      allowlist: allowlist,
      allowAll: allowAll,
    );
  }
  return result;
}

PermissionsPolicy parsePermissionsPolicy(String? header) =>
    PermissionsPolicy.parse(header);

/// Convenience check against a raw `Permissions-Policy` header.
bool permissionsPolicyAllows(
  String? header,
  String feature,
  String origin, {
  String? selfOrigin,
}) =>
    PermissionsPolicy.parse(header).allows(
          feature,
          origin,
          selfOrigin: selfOrigin,
        );
