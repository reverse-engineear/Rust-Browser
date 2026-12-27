// Site isolation policy and renderer process model for the browser shell.
//
// This module is a pure policy/model layer: it does not spawn OS processes or
// wire into the Rust engine. A future multi-process host can use it to decide
// which renderer process should host a document, whether a frame is
// same-site/cross-site, whether a document is cross-origin isolated, and how
// COOP/postMessage/frame-embedding/permission decisions should be made.
//
// Key pieces:
//  - [SiteKey] / [siteKeyFor]: schemeful site key using an eTLD+1
//    approximation, with punycode normalization for IDN hosts and explicit
//    handling for localhost, IPv4/IPv6 literals, ports and opaque origins.
//  - [CrossOriginIsolationContext]: COOP/COEP parser reusing net/security.dart
//    with capability gates (SharedArrayBuffer, high-resolution timers,
//    measureUserAgentSpecificMemory) plus postMessage/opener helpers.
//  - [SiteInstanceManager]: process-per-site / process-per-tab assignment with
//    cross-site iframe isolation, opaque-origin isolation, process reuse
//    policies, idle eviction, process table limits, events and JSON snapshots.
//  - [SiteIsolationDecision]: structured allow/deny results for frame embedding,
//    postMessage, COOP opener isolation and site permission checks.

import 'dart:convert';

import '../net/security.dart'
    show
        CoepPolicy,
        CoopPolicy,
        PermissionsPolicy,
        coepPolicyFromHeaders,
        coopPolicyFromHeaders,
        frameAncestorsAllows,
        parseCoepHeader,
        parseCoopHeader;

export '../net/security.dart' show CoepPolicy, CoopPolicy;

// ---------------------------------------------------------------------------
// Site keys
// ---------------------------------------------------------------------------

/// A schemeful site key (`scheme://registrable-domain`) or an opaque origin.
///
/// Ports and paths are not part of a site key (they are part of an origin).
/// Two URLs on `https://a.example.com:8443` and `https://b.example.com` share
/// the site key `https://example.com` but are still cross-origin.
class SiteKey {
  /// Lowercased URL scheme for non-opaque keys (for example `https`), or an
  /// empty string for the anonymous opaque key.
  final String scheme;

  /// Canonical ASCII/punycode host (without port) for non-opaque keys.
  final String host;

  /// Registrable domain (eTLD+1 approximation) or the host itself for
  /// localhost/IP literals. Empty for opaque keys.
  final String site;

  /// Whether this key represents an opaque origin (`about:`, `data:`, etc.).
  final bool opaque;

  /// Optional deterministic identity for an opaque key. When `null`, opaque
  /// keys are never considered same-site with each other.
  final String? opaqueId;

  const SiteKey._({
    required this.scheme,
    required this.host,
    required this.site,
    required this.opaque,
    this.opaqueId,
  });

  /// Creates an opaque site key. Callers that want a stable identity for a
  /// sandboxed/srcdoc document should pass a unique [id].
  factory SiteKey.opaque({String? id}) {
    return SiteKey._(
      scheme: '',
      host: '',
      site: '',
      opaque: true,
      opaqueId: id,
    );
  }

  /// An opaque key used for empty/malformed URLs.
  factory SiteKey.opaqueInvalid() => SiteKey.opaque(id: '__invalid__');

  /// Derives the site key for [url].
  ///
  /// Opaque schemes (`about:`, `data:`, `javascript:`, `file:`, ...) produce
  /// an opaque key. [opaqueNonce] can be supplied by a process host to give a
  /// per-document identity to an opaque origin.
  factory SiteKey.derive(String url, {String? opaqueNonce}) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return SiteKey.opaqueInvalid();
    final parsed = _parseUrl(trimmed);
    if (parsed == null) return SiteKey.opaqueInvalid();
    return _deriveFromUri(parsed, opaqueNonce: opaqueNonce);
  }

  static SiteKey _deriveFromUri(Uri uri, {String? opaqueNonce}) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'blob') {
      // blob:https://example.com/<uuid> has the origin of the inner URL.
      final raw = uri.toString();
      final colon = raw.indexOf(':');
      final inner = colon >= 0 ? raw.substring(colon + 1) : '';
      final innerUri = inner.isEmpty ? null : _parseUrl(inner);
      if (innerUri != null &&
          innerUri.hasScheme &&
          innerUri.host.isNotEmpty &&
          !_isOpaqueScheme(innerUri.scheme)) {
        return _deriveFromUri(innerUri, opaqueNonce: opaqueNonce);
      }
      return SiteKey.opaque(id: opaqueNonce);
    }
    if (_isOpaqueScheme(scheme) || !uri.hasScheme || uri.host.isEmpty) {
      return SiteKey.opaque(id: opaqueNonce);
    }
    final host = _canonicalHost(uri.host);
    if (host.isEmpty) return SiteKey.opaque(id: opaqueNonce);
    final site = _registrableDomain(host);
    return SiteKey._(
      scheme: scheme,
      host: host,
      site: site,
      opaque: false,
    );
  }

  /// Canonical serialized key, for example `https://example.com` or
  /// `opaque:<id>` / `opaque`.
  String get serialized => opaque
      ? (opaqueId == null ? 'opaque' : 'opaque:$opaqueId')
      : '$scheme://$site';

  /// Alias for [serialized].
  String get key => serialized;

  bool get isOpaque => opaque;
  bool get isRegular => !opaque;

  /// Whether this key and [other] are schemeful same-site.
  ///
  /// Opaque origins are never same-site with regular sites. Two opaque keys
  /// are same-site only when both carry the same non-null opaque id.
  bool isSameSite(SiteKey other) {
    if (identical(this, other)) {
      return !opaque || opaqueId != null;
    }
    if (opaque || other.opaque) {
      if (!opaque || !other.opaque) return false;
      if (opaqueId == null || other.opaqueId == null) return false;
      return opaqueId == other.opaqueId;
    }
    return scheme == other.scheme && site == other.site;
  }

  /// Whether this key and [other] are cross-origin. Opaque origins are always
  /// cross-origin with respect to anything else (including each other unless
  /// they are the same non-null opaque key with the same identity).
  bool isCrossOrigin(SiteKey other) {
    if (opaque || other.opaque) return !isSameSite(other);
    return scheme != other.scheme || host != other.host;
  }

  Map<String, dynamic> toJson() => {
        'key': serialized,
        'scheme': scheme,
        'host': host,
        'site': site,
        'opaque': opaque,
        if (opaqueId != null) 'opaqueId': opaqueId,
      };

  @override
  bool operator ==(Object other) {
    if (other is! SiteKey) return false;
    if (opaque != other.opaque) return false;
    if (opaque) return opaqueId == other.opaqueId;
    return scheme == other.scheme && site == other.site && host == other.host;
  }

  @override
  int get hashCode => Object.hash(opaque, opaqueId, scheme, host, site);

  @override
  String toString() => serialized;
}

/// Derives the [SiteKey] for [url]. See [SiteKey.derive].
SiteKey siteKeyFor(String url, {String? opaqueNonce}) =>
    SiteKey.derive(url, opaqueNonce: opaqueNonce);

/// Whether [urlA] and [urlB] are schemeful same-site.
bool isSameSite(String urlA, String urlB) =>
    siteKeyFor(urlA).isSameSite(siteKeyFor(urlB));

/// Whether [urlA] and [urlB] are cross-origin (scheme, host and effective port
/// all must match for same-origin). Opaque origins are always cross-origin.
bool isCrossOrigin(String urlA, String urlB) => !isSameOrigin(urlA, urlB);

/// Whether [urlA] and [urlB] share an origin (scheme, canonical host, port).
bool isSameOrigin(String urlA, String urlB) {
  final a = _originTuple(urlA);
  final b = _originTuple(urlB);
  if (a == null || b == null) return false;
  return a == b;
}

/// Canonical serialized origin (`scheme://host[:non-default-port]`) for [url],
/// or `null` for opaque/invalid URLs.
String? canonicalOriginForUrl(String url) {
  final uri = _parseUrl(url.trim());
  if (uri == null) return null;
  return _originFromUri(uri);
}

/// Whether two origins/URLs represent the same origin. Opaque origins
/// (including `null`) never match each other unless the same non-null string
/// is passed and both are non-opaque; they always fail this check.
bool isSameOriginValue(String a, String b) {
  final left = _normalizeOriginForComparison(a);
  final right = _normalizeOriginForComparison(b);
  if (left == null || right == null) return false;
  return left == right;
}

const Set<String> _opaqueSchemes = {
  'about',
  'data',
  'javascript',
  'file',
  'filesystem',
  'blob',
  'mailto',
  'chrome',
  'view-source',
};

bool _isOpaqueScheme(String scheme) =>
    _opaqueSchemes.contains(scheme.toLowerCase());

Uri? _parseUrl(String raw) {
  if (raw.isEmpty) return null;
  try {
    return Uri.parse(raw);
  } catch (_) {
    return null;
  }
}

String? _originFromUri(Uri uri) {
  final scheme = uri.scheme.toLowerCase();
  if (scheme.isEmpty || uri.host.isEmpty || _isOpaqueScheme(scheme)) {
    return null;
  }
  final host = _canonicalHost(uri.host);
  if (host.isEmpty) return null;
  final port = _effectivePort(uri);
  final defaultPort = _defaultPort(scheme);
  final portPart = defaultPort == null || port != defaultPort ? ':$port' : '';
  return '$scheme://$host$portPart';
}

String? _originTuple(String raw) {
  final uri = _parseUrl(raw.trim());
  if (uri == null) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme.isEmpty || uri.host.isEmpty || _isOpaqueScheme(scheme)) {
    return null;
  }
  final host = _canonicalHost(uri.host);
  if (host.isEmpty) return null;
  return '$scheme://$host:${_effectivePort(uri)}';
}

int? _defaultPort(String scheme) {
  switch (scheme.toLowerCase()) {
    case 'http':
    case 'ws':
      return 80;
    case 'https':
    case 'wss':
      return 443;
    case 'ftp':
      return 21;
    default:
      return null;
  }
}

int _effectivePort(Uri uri) {
  if (uri.hasPort) return uri.port;
  return _defaultPort(uri.scheme) ?? 0;
}

/// Lowercase, punycode-convert and canonicalize a URL host. IPv6 literals are
/// returned in brackets; IPv4 and localhost are returned unchanged.
String _canonicalHost(String rawHost) {
  var host = rawHost.trim();
  if (host.isEmpty) return '';
  if (host.startsWith('[') && host.endsWith(']')) {
    return '[${host.substring(1, host.length - 1).toLowerCase()}]';
  }
  // Dart's Uri.host percent-encodes non-ASCII labels (for example
  // `b%C3%9Ccher.example`). Decode, normalize Unicode dots and lowercase.
  try {
    host = Uri.decodeComponent(host);
  } catch (_) {
    // Keep the raw host if decoding fails.
  }
  host = host
      .replaceAll('\u3002', '.')
      .replaceAll('\uFF0E', '.')
      .replaceAll('\uFF61', '.')
      .toLowerCase();
  while (host.endsWith('.')) {
    host = host.substring(0, host.length - 1);
  }
  host = host.toLowerCase();
  if (host.isEmpty) return '';
  if (host.contains(':')) {
    // IPv6 literal (Uri.host strips brackets).
    return '[$host]';
  }
  final labels = host.split('.');
  final asciiLabels = <String>[];
  for (var i = 0; i < labels.length; i++) {
    final label = labels[i];
    if (label.isEmpty) {
      continue;
    }
    if (_isAscii(label)) {
      asciiLabels.add(label.toLowerCase());
    } else {
      asciiLabels.add('xn--${_punycodeEncode(label)}');
    }
  }
  return asciiLabels.join('.');
}

bool _isAscii(String value) {
  for (final unit in value.codeUnits) {
    if (unit > 0x7f) return false;
  }
  return true;
}

bool _isIpv4(String host) {
  final parts = host.split('.');
  if (parts.length != 4) return false;
  for (final part in parts) {
    if (part.isEmpty) return false;
    final value = int.tryParse(part);
    if (value == null || value < 0 || value > 255) return false;
  }
  return true;
}

bool _isIpLiteral(String host) {
  if (host.startsWith('[') && host.endsWith(']')) return true;
  if (host.contains(':')) return true;
  return _isIpv4(host);
}

/// A small multi-label public-suffix approximation. This is intentionally not
/// the full Public Suffix List; it covers common ccTLD second-level suffixes
/// and a few high-value private suffixes. Unknown TLDs fall back to the last
/// two labels.
const Set<String> _multiLabelPublicSuffixes = {
  // United Kingdom
  'co.uk', 'org.uk', 'ac.uk', 'gov.uk', 'me.uk', 'ltd.uk', 'plc.uk',
  'net.uk', 'sch.uk',
  // Australia / New Zealand
  'com.au', 'net.au', 'org.au', 'edu.au', 'gov.au', 'asn.au', 'id.au',
  'co.nz', 'net.nz', 'org.nz', 'govt.nz', 'ac.nz',
  // Japan / Korea / Taiwan / Hong Kong / Singapore
  'co.jp', 'ne.jp', 'or.jp', 'ac.jp', 'go.jp', 'ed.jp', 'gr.jp', 'lg.jp',
  'co.kr', 'or.kr', 'ne.kr', 'go.kr', 're.kr', 'ac.kr',
  'com.tw', 'net.tw', 'org.tw', 'edu.tw', 'gov.tw', 'idv.tw',
  'com.hk', 'net.hk', 'org.hk', 'edu.hk', 'gov.hk', 'idv.hk',
  'com.sg', 'net.sg', 'org.sg', 'edu.sg', 'gov.sg',
  // Americas
  'com.br', 'net.br', 'org.br', 'gov.br', 'edu.br',
  'com.mx', 'org.mx', 'gob.mx', 'edu.mx',
  'com.ar', 'com.co', 'com.pe', 'com.ve', 'com.uy',
  // China / India / South-East Asia / Middle East / Africa / Europe
  'com.cn', 'net.cn', 'org.cn', 'gov.cn', 'edu.cn', 'ac.cn',
  'co.in', 'net.in', 'org.in', 'gov.in', 'ac.in', 'res.in',
  'co.id', 'co.th', 'com.my', 'com.ph', 'com.vn', 'com.pk',
  'com.sa', 'co.ae', 'co.il', 'org.il', 'ac.il', 'gov.il',
  'com.tr', 'com.ua', 'com.pl', 'com.ru',
  'co.za', 'org.za', 'gov.za', 'ac.za', 'net.za',
  'com.eg', 'com.ng', 'co.ke', 'com.gh', 'com.ma', 'com.tn',
  // Common private suffixes (site isolation benefits from separating tenants)
  'github.io', 'appspot.com', 'blogspot.com', 'pages.dev',
  'herokuapp.com', 'netlify.app', 'vercel.app', 'cloudfront.net',
};

String _registrableDomain(String host) {
  if (_isIpLiteral(host) || host == 'localhost') return host;
  final labels = host.split('.').where((l) => l.isNotEmpty).toList();
  if (labels.length <= 1) return host;
  if (labels.length >= 3) {
    final lastTwo = '${labels[labels.length - 2]}.${labels[labels.length - 1]}';
    if (_multiLabelPublicSuffixes.contains(lastTwo)) {
      return labels.sublist(labels.length - 3).join('.');
    }
  }
  if (labels.length == 2 &&
      _multiLabelPublicSuffixes.contains(labels.join('.'))) {
    return labels.join('.');
  }
  return labels.sublist(labels.length - 2).join('.');
}

// Punycode (RFC 3492) encoder used for IDN host labels.
const int _punyBase = 36;
const int _punyTMin = 1;
const int _punyTMax = 26;
const int _punySkew = 38;
const int _punyDamp = 700;
const int _punyInitialBias = 72;
const int _punyInitialN = 128;

int _adaptBias(int delta, int numPoints, bool firstTime) {
  var d = firstTime ? delta ~/ _punyDamp : delta ~/ 2;
  d += d ~/ numPoints;
  var k = 0;
  while (d > ((_punyBase - _punyTMin) * _punyTMax) ~/ 2) {
    d ~/= _punyBase;
    k += _punyBase;
  }
  return k + (((_punyBase - _punyTMin + 1) * d) ~/ (d + _punySkew));
}

String _punyEncodeDigit(int digit) {
  if (digit < 26) return String.fromCharCode(0x61 + digit);
  return String.fromCharCode(0x30 + digit - 26);
}

String _punycodeEncode(String input) {
  final codePoints = input.runes.toList(growable: false);
  final output = StringBuffer();
  var n = _punyInitialN;
  var delta = 0;
  var bias = _punyInitialBias;
  for (final cp in codePoints) {
    if (cp < 0x80) output.writeCharCode(cp);
  }
  final basicCount = output.length;
  var handled = basicCount;
  if (basicCount > 0) output.write('-');
  while (handled < codePoints.length) {
    var m = 0x7fffffff;
    for (final cp in codePoints) {
      if (cp >= n && cp < m) m = cp;
    }
    delta += (m - n) * (handled + 1);
    n = m;
    for (final cp in codePoints) {
      if (cp < n) delta++;
      if (cp == n) {
        var q = delta;
        var k = _punyBase;
        while (true) {
          final t = k <= bias
              ? _punyTMin
              : (k >= bias + _punyTMax ? _punyTMax : k - bias);
          if (q < t) break;
          final digit = t + ((q - t) % (_punyBase - t));
          output.write(_punyEncodeDigit(digit));
          q = (q - t) ~/ (_punyBase - t);
          k += _punyBase;
        }
        output.write(_punyEncodeDigit(q));
        bias = _adaptBias(delta, handled + 1, handled == basicCount);
        delta = 0;
        handled++;
      }
    }
    delta++;
    n++;
  }
  return output.toString();
}

// ---------------------------------------------------------------------------
// Cross-origin isolation (COOP / COEP)
// ---------------------------------------------------------------------------

/// Capabilities gated on a cross-origin isolated context.
enum IsolationCapability {
  sharedArrayBuffer,
  highResolutionTimers,
  performanceMeasureUserAgentSpecificMemory,
}

/// Cross-origin isolation state for a document derived from COOP/COEP.
class CrossOriginIsolationContext {
  final CoopPolicy coop;
  final CoepPolicy coep;
  final bool crossOriginIsolated;
  final String? origin;

  const CrossOriginIsolationContext({
    required this.coop,
    required this.coep,
    required this.crossOriginIsolated,
    this.origin,
  });

  /// Computes isolation from response headers, reusing the parsers in
  /// `net/security.dart`. Currently accepts `COEP: require-corp` as well as
  /// `COEP: credentialless` (matching the existing loader behavior).
  factory CrossOriginIsolationContext.fromHeaders(
    Map<String, String> headers, {
    String? origin,
  }) {
    final coop = coopPolicyFromHeaders(headers);
    final coep = coepPolicyFromHeaders(headers);
    return CrossOriginIsolationContext.fromPolicies(
      coop: coop,
      coep: coep,
      origin: origin,
    );
  }

  factory CrossOriginIsolationContext.fromPolicies({
    required CoopPolicy coop,
    required CoepPolicy coep,
    String? origin,
  }) {
    final isolated = coop == CoopPolicy.sameOrigin &&
        (coep == CoepPolicy.requireCorp ||
            coep == CoepPolicy.credentialless);
    return CrossOriginIsolationContext(
      coop: coop,
      coep: coep,
      crossOriginIsolated: isolated,
      origin: origin,
    );
  }

  /// Convenience constructor for callers that already parsed header tokens.
  factory CrossOriginIsolationContext.fromHeaderValues({
    String? coopHeader,
    String? coepHeader,
    String? origin,
  }) {
    return CrossOriginIsolationContext.fromPolicies(
      coop: parseCoopHeader(coopHeader),
      coep: parseCoepHeader(coepHeader),
      origin: origin,
    );
  }

  /// Explicit boolean constructor for hosts that evaluate headers elsewhere.
  factory CrossOriginIsolationContext.fromBooleans({
    required bool coopSameOrigin,
    required bool coepRequireCorp,
    bool credentialless = false,
    String? origin,
  }) {
    return CrossOriginIsolationContext.fromPolicies(
      coop: coopSameOrigin ? CoopPolicy.sameOrigin : CoopPolicy.unsafeNone,
      coep: coepRequireCorp
          ? CoepPolicy.requireCorp
          : (credentialless ? CoepPolicy.credentialless : CoepPolicy.unsafeNone),
      origin: origin,
    );
  }

  /// Whether a nested frame response is cross-origin isolated given the
  /// isolation state of its parent document. COOP is ignored for frames;
  /// only COEP on the frame plus an isolated parent contributes.
  static bool frameCrossOriginIsolated(
    Map<String, String> headers, {
    required bool ancestorCrossOriginIsolated,
  }) {
    if (!ancestorCrossOriginIsolated) return false;
    final coep = coepPolicyFromHeaders(headers);
    return coep == CoepPolicy.requireCorp || coep == CoepPolicy.credentialless;
  }

  bool get allowsSharedArrayBuffer => crossOriginIsolated;

  bool get allowsHighResolutionTimers => crossOriginIsolated;

  bool get allowsPerformanceMeasureUserAgentSpecificMemory =>
      crossOriginIsolated;

  /// Whether the document must enforce CORP on cross-origin subresources.
  bool get requiresCorpForSubresources => coep == CoepPolicy.requireCorp;

  /// Whether a [capability] is available in this context.
  bool allows(IsolationCapability capability) => crossOriginIsolated;

  /// Capabilities currently available to script in this document.
  Set<IsolationCapability> get capabilities => crossOriginIsolated
      ? IsolationCapability.values.toSet()
      : const <IsolationCapability>{};

  /// Human-readable reason a capability is denied, or `null` if allowed.
  String? capabilityDenyReason(IsolationCapability capability) {
    if (allows(capability)) return null;
    return '${capability.name} requires cross-origin isolation '
        '(COOP: same-origin + COEP: require-corp)';
  }

  bool isSameOriginAs(String otherOrigin) =>
      origin != null && isSameOriginValue(origin!, otherOrigin);

  Map<String, dynamic> toJson() => {
        'coop': coop.value,
        'coep': coep.value,
        'crossOriginIsolated': crossOriginIsolated,
        if (origin != null) 'origin': origin,
        'capabilities': capabilities.map((c) => c.name).toList()..sort(),
      };

  @override
  String toString() =>
      'CrossOriginIsolationContext(coop: $coop, coep: $coep, isolated: '
      '$crossOriginIsolated)';
}

// ---------------------------------------------------------------------------
// postMessage and COOP opener helpers
// ---------------------------------------------------------------------------

String? _normalizeOriginSpec(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  if (lower == '*' || lower == '/' || lower == 'null') return lower;
  final uri = _parseUrl(trimmed);
  if (uri == null) return null;
  return _originFromUri(uri) ?? (lower == 'null' ? 'null' : null);
}

/// Returns a block reason when a `postMessage` call from [senderOrigin] with
/// [targetOriginSpec] would not reach a window whose actual origin is
/// [receiverOrigin], or `null` when allowed.
///
/// `*` allows any receiver (the caller accepts the risk), `/` is shorthand for
/// same-origin as [senderOrigin], and an exact serialized origin must match
/// the receiver origin (scheme, host and effective port).
String? postMessageBlockReason({
  required String senderOrigin,
  required String targetOriginSpec,
  required String receiverOrigin,
}) {
  final receiver = _normalizeOriginSpec(receiverOrigin);
  if (receiver == null) return 'invalid receiver origin';
  final spec = targetOriginSpec.trim();
  if (spec.isEmpty) return 'empty targetOrigin';
  if (spec == '*') return null;
  if (spec == '/') {
    final sender = _normalizeOriginSpec(senderOrigin);
    if (sender == null || sender == '*' || sender == '/') {
      return 'invalid sender origin for same-origin target';
    }
    if (sender != receiver) return 'targetOrigin "/" does not match receiver';
    return null;
  }
  final normalizedSpec = _normalizeOriginSpec(spec);
  if (normalizedSpec == null ||
      normalizedSpec == '*' ||
      normalizedSpec == '/') {
    return 'invalid targetOrigin';
  }
  if (normalizedSpec == 'null') {
    return receiver == 'null' ? null : 'targetOrigin "null" does not match';
  }
  if (normalizedSpec != receiver) {
    return 'targetOrigin does not match receiver origin';
  }
  return null;
}

/// Whether `targetWindow.postMessage(message, targetOrigin)` is allowed.
bool postMessageAllowed({
  required String senderOrigin,
  required String targetOriginSpec,
  required String receiverOrigin,
}) =>
    postMessageBlockReason(
      senderOrigin: senderOrigin,
      targetOriginSpec: targetOriginSpec,
      receiverOrigin: receiverOrigin,
    ) ==
    null;

/// Receiver-side check: returns a block reason unless the message event's
/// [eventOrigin] matches the expected [expectedSenderOrigin] exactly.
/// Wildcards are rejected; an opaque sender must be explicitly expected as
/// `null`. If [eventSourceOrigin] is supplied it must also match.
String? postMessageSenderBlockReason({
  required String eventOrigin,
  required String expectedSenderOrigin,
  String? eventSourceOrigin,
}) {
  final expected = _normalizeOriginSpec(expectedSenderOrigin);
  if (expected == null || expected == '*' || expected == '/') {
    return 'expectedSenderOrigin must be an explicit origin';
  }
  final actual = _normalizeOriginSpec(eventOrigin);
  if (actual == null) return 'invalid event origin';
  if (actual != expected) return 'event origin does not match expected sender';
  if (eventSourceOrigin != null) {
    final source = _normalizeOriginSpec(eventSourceOrigin);
    if (source == null || source != actual) {
      return 'event source origin does not match event origin';
    }
  }
  return null;
}

bool postMessageSenderAllowed({
  required String eventOrigin,
  required String expectedSenderOrigin,
  String? eventSourceOrigin,
}) =>
    postMessageSenderBlockReason(
      eventOrigin: eventOrigin,
      expectedSenderOrigin: expectedSenderOrigin,
      eventSourceOrigin: eventSourceOrigin,
    ) ==
    null;

/// Result of evaluating COOP for a document/opener pair.
class OpenerPolicyDecision {
  /// Whether the new document keeps a non-null `window.opener` reference.
  final bool openerRetained;

  /// Whether the document is isolated into its own browsing context group
  /// from cross-origin openers/popups.
  final bool browsingContextGroupIsolated;

  /// Whether the two documents share an opener at all.
  final bool sameOrigin;

  final CoopPolicy documentPolicy;
  final CoopPolicy openerPolicy;
  final String reason;

  const OpenerPolicyDecision({
    required this.openerRetained,
    required this.browsingContextGroupIsolated,
    required this.sameOrigin,
    required this.documentPolicy,
    required this.openerPolicy,
    required this.reason,
  });

  Map<String, dynamic> toJson() => {
        'openerRetained': openerRetained,
        'browsingContextGroupIsolated': browsingContextGroupIsolated,
        'sameOrigin': sameOrigin,
        'documentPolicy': documentPolicy.value,
        'openerPolicy': openerPolicy.value,
        'reason': reason,
      };
}

/// Evaluates whether a document with [documentPolicy] keeps its opener when
/// opened by a document with [openerPolicy].
///
/// * `unsafe-none` on both sides shares the opener, even cross-origin.
/// * `same-origin` isolates the opener from cross-origin documents (opener is
///   severed/null).
/// * `same-origin-allow-popups` severs cross-origin non-popup openers but
///   preserves the opener relationship for popups opened with `window.open`.
OpenerPolicyDecision evaluateOpenerPolicy({
  required CoopPolicy documentPolicy,
  required CoopPolicy openerPolicy,
  required bool sameOrigin,
  bool isPopup = false,
}) {
  final isolated =
      documentPolicy != CoopPolicy.unsafeNone || openerPolicy != CoopPolicy.unsafeNone;
  if (sameOrigin) {
    return OpenerPolicyDecision(
      openerRetained: true,
      browsingContextGroupIsolated: isolated,
      sameOrigin: true,
      documentPolicy: documentPolicy,
      openerPolicy: openerPolicy,
      reason: 'same-origin opener is retained',
    );
  }
  // Cross-origin relationship: any side requesting same-origin severs it.
  if (documentPolicy == CoopPolicy.sameOrigin ||
      openerPolicy == CoopPolicy.sameOrigin) {
    return OpenerPolicyDecision(
      openerRetained: false,
      browsingContextGroupIsolated: true,
      sameOrigin: false,
      documentPolicy: documentPolicy,
      openerPolicy: openerPolicy,
      reason: 'COOP same-origin severs cross-origin opener',
    );
  }
  if (documentPolicy == CoopPolicy.sameOriginAllowPopups ||
      openerPolicy == CoopPolicy.sameOriginAllowPopups) {
    if (isPopup && documentPolicy == CoopPolicy.sameOriginAllowPopups) {
      return OpenerPolicyDecision(
        openerRetained: true,
        browsingContextGroupIsolated: true,
        sameOrigin: false,
        documentPolicy: documentPolicy,
        openerPolicy: openerPolicy,
        reason: 'COOP same-origin-allow-popups preserves popup opener',
      );
    }
    return OpenerPolicyDecision(
      openerRetained: false,
      browsingContextGroupIsolated: true,
      sameOrigin: false,
      documentPolicy: documentPolicy,
      openerPolicy: openerPolicy,
      reason: 'COOP same-origin-allow-popups severs cross-origin opener',
    );
  }
  return OpenerPolicyDecision(
    openerRetained: true,
    browsingContextGroupIsolated: false,
    sameOrigin: false,
    documentPolicy: documentPolicy,
    openerPolicy: openerPolicy,
    reason: 'COOP unsafe-none shares opener across origins',
  );
}

// ---------------------------------------------------------------------------
// Site isolation decisions
// ---------------------------------------------------------------------------

enum SiteIsolationDecisionCode {
  allowed,
  invalidUrl,
  frameAncestorsBlocked,
  crossOriginIsolationRequired,
  postMessageTargetMismatch,
  postMessageSenderMismatch,
  openerSevered,
  permissionNotGranted,
  permissionsPolicyBlocked,
  processLimitExceeded,
  unsupportedRequest,
}

/// Structured allow/deny result for a site isolation/policy decision.
class SiteIsolationDecision {
  final bool allowed;
  final SiteIsolationDecisionCode code;
  final String reason;
  final SiteKey? siteKey;
  final int? processId;
  final bool crossSite;
  final bool crossOriginIsolated;
  final bool requiresSeparateProcess;
  final bool openerRetained;

  const SiteIsolationDecision({
    required this.allowed,
    required this.code,
    required this.reason,
    this.siteKey,
    this.processId,
    this.crossSite = false,
    this.crossOriginIsolated = false,
    this.requiresSeparateProcess = false,
    this.openerRetained = true,
  });

  factory SiteIsolationDecision.allow({
    String reason = 'allowed',
    SiteIsolationDecisionCode code = SiteIsolationDecisionCode.allowed,
    SiteKey? siteKey,
    int? processId,
    bool crossSite = false,
    bool crossOriginIsolated = false,
    bool requiresSeparateProcess = false,
    bool openerRetained = true,
  }) {
    return SiteIsolationDecision(
      allowed: true,
      code: code,
      reason: reason,
      siteKey: siteKey,
      processId: processId,
      crossSite: crossSite,
      crossOriginIsolated: crossOriginIsolated,
      requiresSeparateProcess: requiresSeparateProcess,
      openerRetained: openerRetained,
    );
  }

  factory SiteIsolationDecision.deny({
    required SiteIsolationDecisionCode code,
    required String reason,
    SiteKey? siteKey,
    int? processId,
    bool crossSite = false,
    bool crossOriginIsolated = false,
    bool requiresSeparateProcess = false,
    bool openerRetained = false,
  }) {
    return SiteIsolationDecision(
      allowed: false,
      code: code,
      reason: reason,
      siteKey: siteKey,
      processId: processId,
      crossSite: crossSite,
      crossOriginIsolated: crossOriginIsolated,
      requiresSeparateProcess: requiresSeparateProcess,
      openerRetained: openerRetained,
    );
  }

  Map<String, dynamic> toJson() => {
        'allowed': allowed,
        'code': code.name,
        'reason': reason,
        if (siteKey != null) 'siteKey': siteKey!.serialized,
        if (processId != null) 'processId': processId,
        'crossSite': crossSite,
        'crossOriginIsolated': crossOriginIsolated,
        'requiresSeparateProcess': requiresSeparateProcess,
        'openerRetained': openerRetained,
      };
}

/// Evaluates whether [frameUrl] may be embedded in [ancestorUrl] given the
/// frame's response headers, and reports whether site isolation requires a
/// separate renderer process.
SiteIsolationDecision decideFrameEmbedding({
  required String frameUrl,
  required String ancestorUrl,
  Map<String, String> frameResponseHeaders = const {},
  bool ancestorCrossOriginIsolated = false,
  bool requireCrossOriginIsolation = false,
}) {
  final frameKey = siteKeyFor(frameUrl);
  final ancestorKey = siteKeyFor(ancestorUrl);
  final crossSite = !frameKey.isSameSite(ancestorKey);
  final requiresSeparate = crossSite || frameKey.isOpaque;
  final isolated = CrossOriginIsolationContext.frameCrossOriginIsolated(
    frameResponseHeaders,
    ancestorCrossOriginIsolated: ancestorCrossOriginIsolated,
  );
  if (_parseUrl(frameUrl.trim()) == null ||
      _parseUrl(ancestorUrl.trim()) == null) {
    return SiteIsolationDecision.deny(
      code: SiteIsolationDecisionCode.invalidUrl,
      reason: 'invalid frame or ancestor URL',
      siteKey: frameKey,
      crossSite: crossSite,
      requiresSeparateProcess: requiresSeparate,
    );
  }
  final allowedByPolicy = frameAncestorsAllows(
    frameResponseHeaders,
    ancestorUrl,
    frameUrl,
  );
  if (!allowedByPolicy) {
    return SiteIsolationDecision.deny(
      code: SiteIsolationDecisionCode.frameAncestorsBlocked,
      reason: 'frame embedding blocked by X-Frame-Options/frame-ancestors',
      siteKey: frameKey,
      crossSite: crossSite,
      requiresSeparateProcess: requiresSeparate,
    );
  }
  if (requireCrossOriginIsolation && !isolated) {
    return SiteIsolationDecision.deny(
      code: SiteIsolationDecisionCode.crossOriginIsolationRequired,
      reason: 'context is not cross-origin isolated',
      siteKey: frameKey,
      crossSite: crossSite,
      requiresSeparateProcess: requiresSeparate,
    );
  }
  return SiteIsolationDecision.allow(
    reason: crossSite
        ? 'cross-site frame allowed; requires a separate renderer process'
        : 'same-site frame allowed; may share a renderer process',
    siteKey: frameKey,
    crossSite: crossSite,
    crossOriginIsolated: isolated,
    requiresSeparateProcess: requiresSeparate,
  );
}

/// Evaluates a `postMessage` target check and returns a structured decision.
SiteIsolationDecision decidePostMessage({
  required String senderOrigin,
  required String targetOriginSpec,
  required String receiverOrigin,
  String? expectedSenderOrigin,
  String? eventOrigin,
}) {
  final block = postMessageBlockReason(
    senderOrigin: senderOrigin,
    targetOriginSpec: targetOriginSpec,
    receiverOrigin: receiverOrigin,
  );
  if (block != null) {
    return SiteIsolationDecision.deny(
      code: SiteIsolationDecisionCode.postMessageTargetMismatch,
      reason: block,
    );
  }
  if (expectedSenderOrigin != null && eventOrigin != null) {
    final senderBlock = postMessageSenderBlockReason(
      eventOrigin: eventOrigin,
      expectedSenderOrigin: expectedSenderOrigin,
    );
    if (senderBlock != null) {
      return SiteIsolationDecision.deny(
        code: SiteIsolationDecisionCode.postMessageSenderMismatch,
        reason: senderBlock,
      );
    }
  }
  return SiteIsolationDecision.allow(
    reason: 'postMessage target origin accepted',
  );
}

/// Evaluates COOP opener isolation for [documentUrl] opened by [openerUrl].
SiteIsolationDecision decideOpenerRelation({
  required String documentUrl,
  required String openerUrl,
  Map<String, String> documentResponseHeaders = const {},
  Map<String, String> openerResponseHeaders = const {},
  bool isPopup = false,
}) {
  final documentKey = siteKeyFor(documentUrl);
  final openerKey = siteKeyFor(openerUrl);
  final sameOrigin = isSameOrigin(documentUrl, openerUrl);
  final decision = evaluateOpenerPolicy(
    documentPolicy: coopPolicyFromHeaders(documentResponseHeaders),
    openerPolicy: coopPolicyFromHeaders(openerResponseHeaders),
    sameOrigin: sameOrigin,
    isPopup: isPopup,
  );
  return SiteIsolationDecision(
    allowed: true,
    code: decision.openerRetained
        ? SiteIsolationDecisionCode.allowed
        : SiteIsolationDecisionCode.openerSevered,
    reason: decision.reason,
    siteKey: documentKey,
    crossSite: !documentKey.isSameSite(openerKey),
    openerRetained: decision.openerRetained,
    requiresSeparateProcess: !documentKey.isSameSite(openerKey) || documentKey.isOpaque,
  );
}

const Map<String, List<String>> _permissionPolicyFeatures = {
  'camera': ['camera'],
  'microphone': ['microphone'],
  'geolocation': ['geolocation'],
  'notifications': ['notifications'],
  'clipboard': ['clipboard-read', 'clipboard-write'],
  'clipboard-read': ['clipboard-read'],
  'clipboard-write': ['clipboard-write'],
  'autoplay': ['autoplay'],
  'media': ['autoplay'],
  'popups': ['popup'],
  'popup': ['popup'],
};

/// Evaluates a site permission request against an in-memory granted list and
/// an optional `Permissions-Policy` header. This helper is independent of the
/// UI permission store (no imports of `ui/permissions.dart`).
SiteIsolationDecision decideSitePermission({
  required String origin,
  required String permission,
  required Iterable<String> grantedPermissions,
  String? permissionsPolicyHeader,
  String? selfOrigin,
}) {
  final normalizedPermission = permission.trim().toLowerCase();
  final normalizedOrigin = _normalizeOriginSpec(origin);
  if (normalizedOrigin == null ||
      normalizedOrigin == '*' ||
      normalizedOrigin == '/' ||
      normalizedPermission.isEmpty) {
    return SiteIsolationDecision.deny(
      code: SiteIsolationDecisionCode.invalidUrl,
      reason: 'invalid origin or permission name',
    );
  }
  final granted = grantedPermissions
      .map((p) => p.trim().toLowerCase())
      .where((p) => p.isNotEmpty)
      .toSet();
  final aliasGranted = granted.contains(normalizedPermission) ||
      (normalizedPermission == 'clipboard' &&
          (granted.contains('clipboard-read') ||
              granted.contains('clipboard-write'))) ||
      (normalizedPermission == 'media' && granted.contains('autoplay'));
  if (!aliasGranted) {
    return SiteIsolationDecision.deny(
      code: SiteIsolationDecisionCode.permissionNotGranted,
      reason: 'permission "$normalizedPermission" was not granted',
      siteKey: siteKeyFor(origin),
    );
  }
  if (permissionsPolicyHeader != null &&
      permissionsPolicyHeader.trim().isNotEmpty) {
    final policy = PermissionsPolicy.parse(permissionsPolicyHeader);
    final features = _permissionPolicyFeatures[normalizedPermission];
    if (features != null) {
      for (final feature in features) {
        if (!policy.allows(feature, origin, selfOrigin: selfOrigin)) {
          return SiteIsolationDecision.deny(
            code: SiteIsolationDecisionCode.permissionsPolicyBlocked,
            reason: 'Permissions-Policy denies "$feature" for $origin',
            siteKey: siteKeyFor(origin),
          );
        }
      }
    }
  }
  return SiteIsolationDecision.allow(
    reason: 'permission "$normalizedPermission" granted',
    siteKey: siteKeyFor(origin),
  );
}

// ---------------------------------------------------------------------------
// Process model
// ---------------------------------------------------------------------------

/// Process assignment strategy.
enum ProcessModel {
  /// One process per site key shared across tabs (strict site isolation still
  /// gives cross-site iframes a separate process).
  processPerSite,

  /// Processes are scoped to a tab, so two tabs on the same site get separate
  /// renderer processes while same-site frames within a tab may share.
  processPerTab,
}

/// Controls what happens to processes that have no active documents.
enum ProcessReusePolicy {
  /// Keep idle processes warm and reuse them for same-site documents.
  reuseIdle,

  /// Reuse an idle process only while it has been idle for at most
  /// `idleTimeout`; otherwise evict it and create a fresh process.
  reuseWithinIdleTimeout,

  /// Kill a process as soon as its last document closes.
  evictOnClose,
}

enum SiteIsolationEventType {
  processCreated,
  processReused,
  processKilled,
  processEvicted,
  documentAssigned,
  documentClosed,
  limitReached,
  opaqueOriginIsolated,
}

/// Lifecycle/audit event emitted by [SiteInstanceManager].
class SiteIsolationEvent {
  final SiteIsolationEventType type;
  final int? processId;
  final SiteKey? siteKey;
  final String? documentId;
  final String? url;
  final String? message;
  final DateTime timestamp;

  const SiteIsolationEvent({
    required this.type,
    required this.timestamp,
    this.processId,
    this.siteKey,
    this.documentId,
    this.url,
    this.message,
  });

  Map<String, dynamic> toJson() => {
        'type': type.name,
        'timestamp': timestamp.toUtc().toIso8601String(),
        if (processId != null) 'processId': processId,
        if (siteKey != null) 'siteKey': siteKey!.serialized,
        if (documentId != null) 'documentId': documentId,
        if (url != null) 'url': url,
        if (message != null) 'message': message,
      };

  @override
  String toString() =>
      'SiteIsolationEvent(${type.name}${processId != null ? ' pid=$processId' : ''}'
      '${documentId != null ? ' doc=$documentId' : ''})';
}

/// Thrown when [SiteInstanceManager.maxProcesses] is reached and no idle
/// process can be evicted (and active eviction is not enabled).
class ProcessLimitExceededException implements Exception {
  final int maxProcesses;
  final SiteKey? requestedSite;

  const ProcessLimitExceededException(this.maxProcesses, {this.requestedSite});

  @override
  String toString() =>
      'ProcessLimitExceededException: maxProcesses=$maxProcesses '
      '${requestedSite != null ? 'site=${requestedSite!.serialized}' : ''}';
}

/// A renderer process tracked by [SiteInstanceManager].
class RendererProcess {
  final int id;
  final SiteKey siteKey;
  final ProcessModel model;

  /// Owning tab id in [ProcessModel.processPerTab] mode, otherwise `null`.
  final String? tabId;
  final DateTime createdAt;
  DateTime lastActiveAt;
  DateTime? idleSince;
  int navigationCount = 0;
  bool _alive = true;
  final Set<String> _documentIds = {};
  final Set<String> _tabIds = {};
  final Set<String> _isolatedDocumentIds = {};

  RendererProcess({
    required this.id,
    required this.siteKey,
    required this.model,
    required this.tabId,
    required this.createdAt,
    required this.lastActiveAt,
  });

  int get processId => id;
  bool get isAlive => _alive;
  bool get isIdle => _alive && _documentIds.isEmpty;
  bool get isActive => _alive && _documentIds.isNotEmpty;

  Set<String> get documentIds => Set.unmodifiable(_documentIds);
  Set<String> get tabIds => Set.unmodifiable(_tabIds);
  int get documentCount => _documentIds.length;
  int get crossOriginIsolatedDocumentCount => _isolatedDocumentIds.length;
  bool get anyCrossOriginIsolated => _isolatedDocumentIds.isNotEmpty;

  Map<String, dynamic> toJson() => {
        'processId': id,
        'siteKey': siteKey.serialized,
        'opaqueSite': siteKey.isOpaque,
        'model': model.name,
        if (tabId != null) 'tabId': tabId,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'lastActiveAt': lastActiveAt.toUtc().toIso8601String(),
        if (idleSince != null)
          'idleSince': idleSince!.toUtc().toIso8601String(),
        'isAlive': isAlive,
        'isIdle': isIdle,
        'navigationCount': navigationCount,
        'documentIds': _documentIds.toList()..sort(),
        'tabIds': _tabIds.toList()..sort(),
        'crossOriginIsolatedDocumentCount': _isolatedDocumentIds.length,
      };
}

/// Assignment of a document to a renderer process.
class ProcessAssignment {
  final String documentId;
  final String url;
  final SiteKey siteKey;
  final int processId;
  final String? tabId;
  final String? parentDocumentId;
  final bool isCrossSiteFrame;
  final bool crossOriginIsolated;
  final DateTime assignedAt;

  const ProcessAssignment({
    required this.documentId,
    required this.url,
    required this.siteKey,
    required this.processId,
    required this.assignedAt,
    this.tabId,
    this.parentDocumentId,
    this.isCrossSiteFrame = false,
    this.crossOriginIsolated = false,
  });

  Map<String, dynamic> toJson() => {
        'documentId': documentId,
        'url': url,
        'siteKey': siteKey.serialized,
        'opaqueOrigin': siteKey.isOpaque,
        'processId': processId,
        if (tabId != null) 'tabId': tabId,
        if (parentDocumentId != null) 'parentDocumentId': parentDocumentId,
        'isCrossSiteFrame': isCrossSiteFrame,
        'crossOriginIsolated': crossOriginIsolated,
        'assignedAt': assignedAt.toUtc().toIso8601String(),
      };
}

/// Assigns documents to isolated renderer processes and enforces site isolation.
class SiteInstanceManager {
  final ProcessModel model;
  final int maxProcesses;
  final ProcessReusePolicy reusePolicy;
  final Duration? idleTimeout;
  final bool allowActiveEviction;
  final DateTime Function() _clock;

  final Map<int, RendererProcess> _processes = {};
  final Map<String, ProcessAssignment> _documents = {};
  final Map<String, int> _urlToProcess = {};
  final List<SiteIsolationEvent> _events = [];
  final List<void Function(SiteIsolationEvent)> _listeners = [];

  int _nextProcessId = 1;
  int _nextOpaqueId = 1;

  SiteInstanceManager({
    this.model = ProcessModel.processPerSite,
    this.maxProcesses = 32,
    this.reusePolicy = ProcessReusePolicy.reuseIdle,
    this.idleTimeout,
    this.allowActiveEviction = false,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    if (maxProcesses < 1) {
      throw ArgumentError.value(maxProcesses, 'maxProcesses', 'must be >= 1');
    }
    if (reusePolicy == ProcessReusePolicy.reuseWithinIdleTimeout &&
        idleTimeout == null) {
      throw ArgumentError(
        'idleTimeout is required for ProcessReusePolicy.reuseWithinIdleTimeout',
      );
    }
  }

  int get processCount => _processes.length;
  int get liveProcessCount =>
      _processes.values.where((p) => p.isAlive).length;
  int get idleProcessCount => _processes.values.where((p) => p.isIdle).length;
  int get activeProcessCount => _processes.values.where((p) => p.isActive).length;
  int get documentCount => _documents.length;

  /// Number of distinct site keys represented by live renderer processes.
  int get siteCount => _processes.values
      .where((p) => p.isAlive)
      .map((p) => p.siteKey)
      .toSet()
      .length;

  Iterable<RendererProcess> get processes =>
      _processes.values.where((p) => p.isAlive);

  Set<SiteKey> get sites =>
      processes.map((p) => p.siteKey).toSet();

  List<SiteIsolationEvent> get events => List.unmodifiable(_events);

  Map<String, int> get urlToProcess => Map.unmodifiable(_urlToProcess);

  RendererProcess? processById(int processId) => _processes[processId];

  ProcessAssignment? documentById(String documentId) =>
      _documents[documentId];

  /// Existing process that should serve [url], if one already exists.
  int? processIdForUrl(String url, {String? tabId}) {
    final trimmed = url.trim();
    final exact = _urlToProcess[trimmed];
    if (exact != null) {
      final p = _processes[exact];
      if (p != null && p.isAlive) return p.id;
    }
    final noFragment = _stripFragment(trimmed);
    final frag = _urlToProcess[noFragment];
    if (frag != null) {
      final p = _processes[frag];
      if (p != null && p.isAlive) return p.id;
    }
    final key = siteKeyFor(trimmed);
    for (final p in _processes.values) {
      if (!p.isAlive) continue;
      if (!key.isSameSite(p.siteKey)) continue;
      if (key.isOpaque) {
        if (key.serialized != p.siteKey.serialized) continue;
      }
      if (model == ProcessModel.processPerTab) {
        if (p.tabId != (tabId ?? 'default-tab')) continue;
      }
      return p.id;
    }
    return null;
  }

  /// Assigns [url] to a renderer process, creating or reusing one according
  /// to [model], [reusePolicy] and the parent document (for iframes).
  ///
  /// If [documentId] is omitted a deterministic id is generated. Reusing an
  /// existing [documentId] replaces its previous assignment (navigation).
  ProcessAssignment assign({
    required String url,
    String? documentId,
    String? tabId,
    String? parentDocumentId,
    String? opaqueNonce,
    SiteKey? siteKey,
    Map<String, String>? responseHeaders,
    bool crossOriginIsolated = false,
  }) {
    final now = _clock();
    final trimmedUrl = url.trim();
    final docId =
        documentId ?? 'doc-${trimmedUrl.hashCode.toUnsigned(32)}-${_documents.length + 1}';

    ProcessAssignment? parent;
    if (parentDocumentId != null) {
      parent = _documents[parentDocumentId];
      if (parent == null) {
        throw ArgumentError.value(
          parentDocumentId,
          'parentDocumentId',
          'unknown parent document',
        );
      }
    }

    // Replace an existing assignment for the same document id (navigation).
    if (_documents.containsKey(docId)) {
      _detachDocument(docId, now: now, emit: true);
    }

    SiteKey key;
    if (siteKey != null) {
      key = siteKey;
    } else {
      final derived = siteKeyFor(trimmedUrl, opaqueNonce: opaqueNonce);
      if (derived.isOpaque && opaqueNonce == null) {
        // Isolate each opaque origin (about:blank, data:, srcdoc, ...) in its
        // own site key unless the caller supplied a stable nonce.
        key = SiteKey.opaque(id: 'opaque-${_nextOpaqueId++}');
        _emit(SiteIsolationEvent(
          type: SiteIsolationEventType.opaqueOriginIsolated,
          timestamp: now,
          siteKey: key,
          documentId: docId,
          url: trimmedUrl,
          message: 'opaque origin assigned unique isolation id',
        ));
      } else {
        key = derived;
      }
    }

    final isCrossSiteFrame =
        parent != null && !key.isSameSite(parent.siteKey);
    final effectiveIsolation = _computeCrossOriginIsolated(
      headers: responseHeaders,
      explicit: crossOriginIsolated,
      parent: parent,
    );

    final targetTab = model == ProcessModel.processPerTab
        ? (tabId ?? 'default-tab')
        : null;

    // 1. Same-site frame reuses its parent's process.
    // 2. Otherwise look for a reusable process matching site (and tab).
    RendererProcess? selected;
    String? reuseReason;
    if (parent != null) {
      final parentProcess = _processes[parent.processId];
      if (parentProcess != null &&
          parentProcess.isAlive &&
          key.isSameSite(parentProcess.siteKey) &&
          (key.isOpaque
              ? key.serialized == parentProcess.siteKey.serialized
              : true)) {
        selected = parentProcess;
        reuseReason = 'sameSiteFrame';
      }
    }
    if (selected == null) {
      selected = _findReusableProcess(key, targetTab, now);
      if (selected != null) reuseReason = 'sameSite';
    }

    if (selected != null) {
      _emit(SiteIsolationEvent(
        type: SiteIsolationEventType.processReused,
        timestamp: now,
        processId: selected.id,
        siteKey: key,
        documentId: docId,
        url: trimmedUrl,
        message: reuseReason,
      ));
    } else {
      selected = _createProcess(key, targetTab, now);
    }
    final process = selected;
    process.lastActiveAt = now;
    process.idleSince = null;
    process._documentIds.add(docId);
    process._tabIds.add(tabId ?? targetTab ?? 'default-tab');
    process.navigationCount++;
    if (effectiveIsolation) process._isolatedDocumentIds.add(docId);

      final assignment = ProcessAssignment(
        documentId: docId,
        url: trimmedUrl,
        siteKey: key,
        processId: process.id,
        tabId: tabId,
        parentDocumentId: parentDocumentId,
        isCrossSiteFrame: isCrossSiteFrame,
        crossOriginIsolated: effectiveIsolation,
        assignedAt: now,
      );
      _documents[docId] = assignment;
      _recordUrlMapping(trimmedUrl, process.id);
      _emit(SiteIsolationEvent(
        type: SiteIsolationEventType.documentAssigned,
        timestamp: now,
        processId: process.id,
        siteKey: key,
        documentId: docId,
        url: trimmedUrl,
        message: isCrossSiteFrame ? 'crossSiteFrame' : 'document',
      ));
      return assignment;
  }

  /// Convenience alias for [assign].
  ProcessAssignment navigate({
    required String url,
    String? documentId,
    String? tabId,
    String? parentDocumentId,
    String? opaqueNonce,
    SiteKey? siteKey,
    Map<String, String>? responseHeaders,
    bool crossOriginIsolated = false,
  }) =>
      assign(
        url: url,
        documentId: documentId,
        tabId: tabId,
        parentDocumentId: parentDocumentId,
        opaqueNonce: opaqueNonce,
        siteKey: siteKey,
        responseHeaders: responseHeaders,
        crossOriginIsolated: crossOriginIsolated,
      );

  /// Closes a document, releasing it from its process. Returns `true` if the
  /// document existed.
  bool closeDocument(String documentId, {DateTime? now}) {
    return _detachDocument(documentId, now: now ?? _clock(), emit: true);
  }

  /// Kills a process. Idle processes are always killable; active processes
  /// require [force] (which detaches their documents).
  bool killProcess(int processId, {bool force = false, DateTime? now}) {
    final process = _processes[processId];
    if (process == null) return false;
    if (!process.isIdle && !force) return false;
    _killProcess(process, now: now ?? _clock(), forced: force);
    return true;
  }

  /// Alias for [killProcess].
  bool evictProcess(int processId, {bool force = false, DateTime? now}) =>
      killProcess(processId, force: force, now: now);

  /// Evicts idle processes. When [includeFresh] is false only processes whose
  /// idle duration meets [idleTimeout] (or [minIdle]) are evicted.
  int evictIdle({
    DateTime? now,
    bool includeFresh = false,
    Duration? minIdle,
  }) {
    final current = now ?? _clock();
    final toKill = <RendererProcess>[];
    for (final process in _processes.values) {
      if (!process.isIdle) continue;
      final idleSince = process.idleSince ?? process.lastActiveAt;
      final idleFor = current.difference(idleSince);
      final threshold = minIdle ?? idleTimeout;
      if (includeFresh || threshold == null || idleFor >= threshold) {
        toKill.add(process);
      }
    }
    for (final process in toKill) {
      _killProcess(process, now: current, forced: false);
    }
    return toKill.length;
  }

  /// Evicts all idle processes regardless of timeout.
  int evictAllIdle({DateTime? now}) => evictIdle(now: now, includeFresh: true);

  void addListener(void Function(SiteIsolationEvent event) listener) {
    _listeners.add(listener);
  }

  void removeListener(void Function(SiteIsolationEvent event) listener) {
    _listeners.remove(listener);
  }

  Map<String, dynamic> snapshot() {
    final processList = _processes.values.map((p) => p.toJson()).toList()
      ..sort((a, b) => (a['processId'] as int).compareTo(b['processId'] as int));
    final assignmentList = _documents.values.map((d) => d.toJson()).toList()
      ..sort((a, b) =>
          (a['documentId'] as String).compareTo(b['documentId'] as String));
    final urls = Map<String, int>.from(_urlToProcess);
    final sortedUrls = <String, int>{};
    for (final key in urls.keys.toList()..sort()) {
      sortedUrls[key] = urls[key]!;
    }
    return {
      'model': model.name,
      'reusePolicy': reusePolicy.name,
      'maxProcesses': maxProcesses,
      'idleTimeoutMs': idleTimeout?.inMilliseconds,
      'allowActiveEviction': allowActiveEviction,
      'processCount': processCount,
      'activeProcessCount': activeProcessCount,
      'idleProcessCount': idleProcessCount,
      'documentCount': documentCount,
      'siteCount': siteCount,
      'sites': (sites.map((s) => s.serialized).toList()..sort()),
      'processes': processList,
      'assignments': assignmentList,
      'urlToProcess': sortedUrls,
      'events': _events.map((e) => e.toJson()).toList(),
    };
  }

  String snapshotJson() => jsonEncode(snapshot());

  RendererProcess? _findReusableProcess(
    SiteKey key,
    String? targetTab,
    DateTime now,
  ) {
    RendererProcess? candidate;
    for (final process in List<RendererProcess>.of(_processes.values)) {
      if (!process.isAlive) continue;
      if (!key.isSameSite(process.siteKey)) continue;
      if (key.isOpaque && key.serialized != process.siteKey.serialized) {
        continue;
      }
      if (model == ProcessModel.processPerTab && process.tabId != targetTab) {
        continue;
      }
      if (process.isIdle) {
        switch (reusePolicy) {
          case ProcessReusePolicy.reuseIdle:
            break;
          case ProcessReusePolicy.reuseWithinIdleTimeout:
            final idleSince = process.idleSince ?? process.lastActiveAt;
            final timeout = idleTimeout!;
            if (now.difference(idleSince) > timeout) {
              _killProcess(process, now: now, forced: false);
              _emit(SiteIsolationEvent(
                type: SiteIsolationEventType.processEvicted,
                timestamp: now,
                processId: process.id,
                siteKey: process.siteKey,
                message: 'idleTimeoutExpired',
              ));
              continue;
            }
            break;
          case ProcessReusePolicy.evictOnClose:
            _killProcess(process, now: now, forced: false);
            continue;
        }
      }
      if (candidate == null || process.lastActiveAt.isAfter(candidate.lastActiveAt)) {
        candidate = process;
      }
    }
    return candidate;
  }

  RendererProcess _createProcess(SiteKey key, String? tabId, DateTime now) {
    if (_processes.length >= maxProcesses) {
      final evicted = _evictLruIdle(now);
      if (!evicted) {
        _emit(SiteIsolationEvent(
          type: SiteIsolationEventType.limitReached,
          timestamp: now,
          siteKey: key,
          message: 'maxProcesses=$maxProcesses',
        ));
        if (!allowActiveEviction) {
          throw ProcessLimitExceededException(maxProcesses, requestedSite: key);
        }
        final victim = _processes.values.toList()
          ..sort((a, b) => a.lastActiveAt.compareTo(b.lastActiveAt));
        if (victim.isNotEmpty) {
          _killProcess(victim.first, now: now, forced: true);
        }
      }
    }
    final process = RendererProcess(
      id: _nextProcessId++,
      siteKey: key,
      model: model,
      tabId: model == ProcessModel.processPerTab ? tabId : null,
      createdAt: now,
      lastActiveAt: now,
    );
    _processes[process.id] = process;
    _emit(SiteIsolationEvent(
      type: SiteIsolationEventType.processCreated,
      timestamp: now,
      processId: process.id,
      siteKey: key,
      message: model == ProcessModel.processPerTab ? 'processPerTab' : 'processPerSite',
    ));
    return process;
  }

  bool _evictLruIdle(DateTime now) {
    final idle = _processes.values
        .where((p) => p.isIdle)
        .toList()
      ..sort((a, b) {
        final ai = a.idleSince ?? a.lastActiveAt;
        final bi = b.idleSince ?? b.lastActiveAt;
        return ai.compareTo(bi);
      });
    if (idle.isEmpty) return false;
    final victim = idle.first;
    _killProcess(victim, now: now, forced: false, evictionReason: 'limitEviction');
    return true;
  }

  void _killProcess(
    RendererProcess process, {
    required DateTime now,
    required bool forced,
    String? evictionReason,
  }) {
    process._alive = false;
    final docIds = process._documentIds.toList();
    for (final docId in docIds) {
      final assignment = _documents.remove(docId);
      if (assignment != null) {
        _removeUrlMapping(assignment.url, process.id);
        _emit(SiteIsolationEvent(
          type: SiteIsolationEventType.documentClosed,
          timestamp: now,
          processId: process.id,
          siteKey: assignment.siteKey,
          documentId: docId,
          url: assignment.url,
          message: forced ? 'processForceKilled' : 'processEvicted',
        ));
      }
    }
    process._documentIds.clear();
    process._isolatedDocumentIds.clear();
    _processes.remove(process.id);
    if (!process.isAlive) {
      // Clean up any stale url mappings still pointing at the dead process.
      final stale = _urlToProcess.entries
          .where((e) => e.value == process.id)
          .map((e) => e.key)
          .toList();
      for (final key in stale) {
        _urlToProcess.remove(key);
      }
    }
    _emit(SiteIsolationEvent(
      type: forced || evictionReason == null
          ? SiteIsolationEventType.processKilled
          : SiteIsolationEventType.processEvicted,
      timestamp: now,
      processId: process.id,
      siteKey: process.siteKey,
      message: evictionReason ?? (forced ? 'forceKilled' : 'killed'),
    ));
  }

  bool _detachDocument(
    String documentId, {
    required DateTime now,
    required bool emit,
  }) {
    final assignment = _documents.remove(documentId);
    if (assignment == null) return false;
    final process = _processes[assignment.processId];
    _removeUrlMapping(assignment.url, assignment.processId);
    if (process != null && process.isAlive) {
      process._documentIds.remove(documentId);
      process._isolatedDocumentIds.remove(documentId);
      process.lastActiveAt = now;
      if (process._documentIds.isEmpty) {
        process.idleSince = now;
        if (reusePolicy == ProcessReusePolicy.evictOnClose) {
          _killProcess(process, now: now, forced: false, evictionReason: 'evictOnClose');
        }
      }
    }
    if (emit) {
      _emit(SiteIsolationEvent(
        type: SiteIsolationEventType.documentClosed,
        timestamp: now,
        processId: assignment.processId,
        siteKey: assignment.siteKey,
        documentId: documentId,
        url: assignment.url,
      ));
    }
    return true;
  }

  void _recordUrlMapping(String url, int pid) {
    _urlToProcess[url] = pid;
    final noFragment = _stripFragment(url);
    if (noFragment != url) _urlToProcess[noFragment] = pid;
  }

  void _removeUrlMapping(String url, int pid) {
    for (final key in [url, _stripFragment(url)]) {
      if (_urlToProcess[key] != pid) continue;
      // Keep the mapping if another active document with the same URL still
      // lives in another process; otherwise remove it.
      int? replacement;
      for (final assignment in _documents.values) {
        if (assignment.url == url ||
            _stripFragment(assignment.url) == _stripFragment(url)) {
          replacement ??= assignment.processId;
        }
      }
      if (replacement == null) {
        _urlToProcess.remove(key);
      } else {
        _urlToProcess[key] = replacement;
      }
    }
  }

  bool _computeCrossOriginIsolated({
    required Map<String, String>? headers,
    required bool explicit,
    required ProcessAssignment? parent,
  }) {
    if (headers != null) {
      if (parent == null) {
        return CrossOriginIsolationContext.fromHeaders(headers)
            .crossOriginIsolated;
      }
      return CrossOriginIsolationContext.frameCrossOriginIsolated(
        headers,
        ancestorCrossOriginIsolated: parent.crossOriginIsolated,
      );
    }
    if (parent == null) return explicit;
    return parent.crossOriginIsolated && explicit;
  }

  void _emit(SiteIsolationEvent event) {
    _events.add(event);
    for (final listener in List.of(_listeners)) {
      listener(event);
    }
  }
}

String _stripFragment(String url) {
  final hash = url.indexOf('#');
  return hash < 0 ? url : url.substring(0, hash);
}

String? _normalizeOriginForComparison(String raw) {
  final normalized = _normalizeOriginSpec(raw);
  if (normalized == null || normalized == 'null' || normalized == '*') {
    return null;
  }
  return normalized;
}
