// Universal live page loader for the Flutter shell:
//  - HTTP(S) fetch with redirect tracking, status/charset handling, <title>
//  - <base href> aware resolution for stylesheets, scripts, images and links
//  - <link rel="stylesheet"> + recursive CSS @import fetching and url()
//    absolutization; blocked URLs are skipped via Rust extension rules
//  - classic <script src> inlining in document order (block rules respected)
//  - lazy-image normalization (data-src/data-srcset/srcset → src)
//  - authenticated binary resource fetch (cookies, UA, Referer, block rules)
//  - the HTML + collected CSS are handed to the Rust engine for layout

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../engine/engine.dart';
import '../storage/web_storage_persistence.dart';
import '../security/download_scanner.dart';
import '../security/html_sanitizer.dart';
import '../security/safe_browsing.dart';
import 'http2_client.dart';
import 'http3/http3_client.dart'
    show Http3Header, Http3Request, QuicHandshakeProvider;
import 'http3/http3_route_manager.dart'
    show
        Http3RouteClient,
        Http3RouteClientFactory,
        Http3RouteDecision,
        Http3RouteManager,
        defaultHttp3RouteClientFactory;
import 'content_encoding.dart';
import 'dns.dart';
import 'doh.dart';
import 'integrity.dart';
import 'net_config.dart';
import 'protocol_capabilities.dart';
import 'security.dart';
import 'socks5.dart';
import 'socks5_http.dart';
import 'subresource_scheduler.dart';
import 'tls_state.dart';

int _envIntAny(List<String> names, int fallback) {
  for (final name in names) {
    try {
      final raw = Platform.environment[name];
      if (raw == null || raw.trim().isEmpty) continue;
      final parsed = int.tryParse(raw.trim());
      if (parsed != null && parsed >= 1) return parsed;
    } catch (_) {}
  }
  return fallback;
}

bool _envBool(String name, bool fallback) {
  try {
    final raw = Platform.environment[name];
    if (raw == null || raw.trim().isEmpty) return fallback;
    final lower = raw.trim().toLowerCase();
    if (lower == '0' || lower == 'false' || lower == 'no' || lower == 'off') {
      return false;
    }
    if (lower == '1' || lower == 'true' || lower == 'yes' || lower == 'on') {
      return true;
    }
    return fallback;
  } catch (_) {
    return fallback;
  }
}

/// Immutable snapshot of PageLoader network instrumentation counters.
class NetworkMetrics {
  /// Actual HTTP request attempts sent over a transport (includes retries and
  /// redirect hops).
  final int requests;

  /// Requests currently being exchanged with a server.
  final int inFlight;

  /// Peak simultaneous in-flight network requests.
  final int peakConcurrency;

  /// Fresh memory/disk cache hits plus 304 revalidations served from cache.
  final int cacheHits;

  /// Cache lookups that required a network round-trip.
  final int cacheMisses;

  /// Conditional requests answered with HTTP 304 Not Modified.
  final int revalidations;

  /// Decoded response body bytes received from the network.
  final int bytes;

  /// Total wall time spent inside HTTP request attempts (ms).
  final int totalMs;

  /// Longest single request attempt (ms).
  final int maxRequestMs;

  /// Number of top-level [PageLoader.fetch] calls completed and total ms.
  final int pageLoads;
  final int pageLoadMs;
  final int lastPageLoadMs;

  /// HTTP/2 connection and stream counters.
  final int http2Connections;
  final int http2Reused;
  final int http2Streams;
  final int http2Fallbacks;
  final int http1Requests;

  /// Concurrent identical GETs coalesced into one network request.
  final int dedupedRequests;

  /// Cancelled and failed subresource/request attempts.
  final int cancelled;
  final int failures;

  /// Peak concurrency observed by subresource schedulers.
  final int schedulerPeakConcurrency;

  const NetworkMetrics({
    required this.requests,
    required this.inFlight,
    required this.peakConcurrency,
    required this.cacheHits,
    required this.cacheMisses,
    required this.revalidations,
    required this.bytes,
    required this.totalMs,
    required this.maxRequestMs,
    required this.pageLoads,
    required this.pageLoadMs,
    required this.lastPageLoadMs,
    required this.http2Connections,
    required this.http2Reused,
    required this.http2Streams,
    required this.http2Fallbacks,
    required this.http1Requests,
    required this.dedupedRequests,
    required this.cancelled,
    required this.failures,
    required this.schedulerPeakConcurrency,
  });

  double get cacheHitRate {
    final lookups = cacheHits + cacheMisses;
    if (lookups <= 0) return 0;
    return cacheHits / lookups;
  }

  /// Aliases used by perf tools/tests.
  int get bytesReceived => bytes;
  int get ms => totalMs;
  int get concurrencyPeak => peakConcurrency;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'requests': requests,
        'inFlight': inFlight,
        'peakConcurrency': peakConcurrency,
        'cacheHits': cacheHits,
        'cacheMisses': cacheMisses,
        'revalidations': revalidations,
        'bytes': bytes,
        'totalMs': totalMs,
        'maxRequestMs': maxRequestMs,
        'pageLoads': pageLoads,
        'pageLoadMs': pageLoadMs,
        'lastPageLoadMs': lastPageLoadMs,
        'http2Connections': http2Connections,
        'http2Reused': http2Reused,
        'http2Streams': http2Streams,
        'http2Fallbacks': http2Fallbacks,
        'http1Requests': http1Requests,
        'dedupedRequests': dedupedRequests,
        'cancelled': cancelled,
        'failures': failures,
        'schedulerPeakConcurrency': schedulerPeakConcurrency,
        'cacheHitRate': cacheHitRate,
      };

  @override
  String toString() => 'NetworkMetrics(requests: $requests, '
      'peakConcurrency: $peakConcurrency, cacheHits: $cacheHits, '
      'bytes: $bytes, totalMs: $totalMs, pageLoads: $pageLoads, '
      'lastPageLoadMs: $lastPageLoadMs)';
}

class LoadedPage {
  final String finalUrl;
  final String html;
  final String css;
  final String title;

  /// Resolved `<base href>` (or finalUrl) used for relative links/resources.
  final String baseUrl;
  final int statusCode;

  /// Fetched ES module graph: resolved module URL -> source code.
  final Map<String, String> modules;

  const LoadedPage({
    required this.finalUrl,
    required this.html,
    required this.css,
    required this.title,
    this.baseUrl = '',
    this.statusCode = 200,
    this.modules = const {},
  });
}

const String kBrowserUserAgent =
    'Mozilla/5.0 (Linux; Android 16; KB2003) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36 RustBrowser/0.1';

/// Serialized `multipart/form-data` request body plus its boundary.
class MultipartPayload {
  final Uint8List bytes;
  final String contentType;
  final String boundary;

  const MultipartPayload({
    required this.bytes,
    required this.contentType,
    required this.boundary,
  });
}

/// Internal [HttpException] marker for locally-detected permanent failures
/// (redirect policy violations, response size caps) that must not be retried.
class _NonRetryableHttpException extends HttpException {
  const _NonRetryableHttpException(super.message, {super.uri});
}

/// Redirect validation and method-transition rules shared by the page loader
/// and tests.
class RedirectPolicy {
  static const int defaultMaxRedirects = 10;

  static bool isRedirectStatus(int status) =>
      status == 301 ||
      status == 302 ||
      status == 303 ||
      status == 307 ||
      status == 308;

  /// Whether a redirect from [from] to [to] downgrades HTTPS to plain HTTP.
  static bool isDowngrade(Uri from, Uri to) {
    return from.scheme.toLowerCase() == 'https' &&
        to.scheme.toLowerCase() == 'http';
  }

  static bool _isSupportedScheme(String scheme) {
    final lower = scheme.toLowerCase();
    return lower == 'http' || lower == 'https';
  }

  /// Resolves a `Location` header against [current], validating the redirect
  /// count, target scheme and HTTPS -> HTTP downgrade policy.
  ///
  /// [redirectCount] is the 1-based number of the redirect being followed
  /// (including this hop). Throws [HttpException] when the redirect must be
  /// refused.
  static Uri resolveLocation(
    Uri current,
    String location, {
    required int redirectCount,
    int maxRedirects = defaultMaxRedirects,
  }) {
    if (redirectCount > maxRedirects) {
      throw _NonRetryableHttpException(
        'Too many redirects (> $maxRedirects) for $current',
        uri: current,
      );
    }
    final trimmed = location.trim();
    if (trimmed.isEmpty) {
      throw _NonRetryableHttpException('Empty redirect Location for $current',
          uri: current);
    }
    Uri next;
    try {
      next = current.resolve(trimmed);
    } catch (_) {
      throw _NonRetryableHttpException(
          'Invalid redirect Location "$trimmed" for $current',
          uri: current);
    }
    final scheme = next.scheme.toLowerCase();
    if (!_isSupportedScheme(scheme)) {
      throw _NonRetryableHttpException(
        'Unsupported redirect scheme "$scheme" for $current',
        uri: current,
      );
    }
    if (next.host.isEmpty) {
      throw _NonRetryableHttpException(
          'Redirect Location "$trimmed" has no host',
          uri: current);
    }
    if (isDowngrade(current, next)) {
      throw _NonRetryableHttpException(
        'Blocked insecure redirect from https to http: $current -> $next',
        uri: current,
      );
    }
    return next;
  }

  /// Request method after following a redirect with [status].
  ///
  /// 301/302/303 convert the method to GET (except HEAD, which stays HEAD).
  /// 307/308 preserve the original method and body.
  static String methodAfterRedirect(int status, String method) {
    final upper = method.toUpperCase();
    if (status == 307 || status == 308) return upper;
    if (upper == 'HEAD') return 'HEAD';
    return 'GET';
  }

  /// Whether [status] redirects must preserve the request method and body.
  static bool preservesBody(int status) => status == 307 || status == 308;
}

class _FetchMeta {
  final int statusCode;
  final String? charset;
  final Map<String, String> headers;

  const _FetchMeta({
    required this.statusCode,
    required this.charset,
    required this.headers,
  });

  String? header(String name) => headers[name.toLowerCase()];
}

/// Parsed `<script type="importmap">` document: top-level imports, scopes and
/// WICG-style `integrity` metadata (resolved URL -> SRI string).
class _ParsedImportMap {
  final Map<String, String> imports;
  final Map<String, Map<String, String>> scopes;
  final Map<String, String> integrity;

  const _ParsedImportMap({
    this.imports = const {},
    this.scopes = const {},
    this.integrity = const {},
  });

  bool get isEmpty => imports.isEmpty && scopes.isEmpty && integrity.isEmpty;

  String? integrityFor(String url) => lookupIntegrityForUrl(integrity, url);

  Map<String, dynamic> toJson() => {
        'imports': imports,
        'scopes': {
          for (final entry in scopes.entries)
            entry.key: {'imports': entry.value},
        },
        if (integrity.isNotEmpty) 'integrity': integrity,
      };

  static String? _match(Map<String, String> map, String spec) {
    if (spec.isEmpty || map.isEmpty) return null;
    if (map.containsKey(spec)) return map[spec];
    String? prefix;
    for (final key in map.keys) {
      if (key.endsWith('/') && spec.startsWith(key)) {
        if (prefix == null || key.length > prefix.length) prefix = key;
      }
    }
    if (prefix == null) return null;
    return '${map[prefix]!}${spec.substring(prefix.length)}';
  }

  String? _resolveMapped(String mapped, Uri baseUri) {
    if (mapped.startsWith('http://') || mapped.startsWith('https://')) {
      return mapped;
    }
    if (mapped.startsWith('//')) return '${baseUri.scheme}:$mapped';
    if (mapped.startsWith('/') ||
        mapped.startsWith('./') ||
        mapped.startsWith('../')) {
      try {
        return baseUri.resolve(mapped).toString();
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  String? resolve(String specRaw, Uri baseUri) {
    final spec = specRaw.trim();
    if (spec.isEmpty) return null;
    final baseString = baseUri.toString();
    final matching = scopes.keys
        .where((scope) => scope.isNotEmpty && baseString.startsWith(scope))
        .toList(growable: false)
      ..sort((a, b) => b.length.compareTo(a.length));
    for (final scope in matching) {
      final mapped = _match(scopes[scope]!, spec);
      if (mapped != null) return _resolveMapped(mapped, baseUri);
    }
    final mapped = _match(imports, spec);
    if (mapped != null) return _resolveMapped(mapped, baseUri);
    // Unmapped relative/absolute specifiers still resolve against the referrer.
    return _resolveMapped(spec, baseUri);
  }
}

class _ModuleImportRef {
  final String specifier;
  final String? integrity;

  const _ModuleImportRef(this.specifier, {this.integrity});
}

String? _extractIntegrityAttributeValue(String attributes) {
  final m = RegExp(
    r'''\bintegrity\s*:\s*(?:"([^"]*)"|'([^']*)'|`([^`]*)`)''',
  ).firstMatch(attributes);
  final value = m?.group(1) ?? m?.group(2) ?? m?.group(3) ?? '';
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

String? _integrityAfterModuleSpecifier(
  String source,
  int end, {
  required bool dynamicImport,
}) {
  final len = source.length;
  var i = end;
  while (i < len) {
    final c = source.codeUnitAt(i);
    if (c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d) {
      i++;
      continue;
    }
    break;
  }
  if (i >= len) return null;
  if (dynamicImport) {
    if (source.codeUnitAt(i) != 0x2c) return null; // ','
    i++;
    final buffer = StringBuffer();
    var parenDepth = 0;
    var braceDepth = 0;
    while (i < len && buffer.length < 1024) {
      final ch = source[i];
      if (ch == '(') {
        parenDepth++;
      } else if (ch == ')') {
        if (parenDepth == 0 && braceDepth == 0) break;
        if (parenDepth > 0) parenDepth--;
      } else if (ch == '{') {
        braceDepth++;
      } else if (ch == '}' && braceDepth > 0) {
        braceDepth--;
      }
      buffer.write(ch);
      i++;
    }
    return _extractIntegrityAttributeValue(buffer.toString());
  }
  final rest = source.substring(i, math.min(len, i + 512));
  final keyword = RegExp(r'^(?:with|assert)\b').firstMatch(rest);
  if (keyword == null) return null;
  i += keyword.group(0)!.length;
  while (i < len) {
    final c = source.codeUnitAt(i);
    if (c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d) {
      i++;
      continue;
    }
    break;
  }
  if (i >= len || source.codeUnitAt(i) != 0x7b) return null; // '{'
  final start = i;
  var depth = 0;
  while (i < len && i - start < 1024) {
    final ch = source[i];
    if (ch == '{') {
      depth++;
    } else if (ch == '}') {
      depth--;
      if (depth == 0) {
        i++;
        break;
      }
    }
    i++;
  }
  return _extractIntegrityAttributeValue(source.substring(start, i));
}

List<_ModuleImportRef> _parseModuleReferences(String source) {
  final refs = <String, _ModuleImportRef>{};
  void add(String rawSpec, String? integrity) {
    final spec = rawSpec.trim();
    if (spec.isEmpty) return;
    final existing = refs[spec];
    if (existing == null) {
      refs[spec] = _ModuleImportRef(spec, integrity: integrity);
    } else if ((existing.integrity ?? '').isEmpty && integrity != null) {
      refs[spec] = _ModuleImportRef(spec, integrity: integrity);
    }
  }

  final staticPatterns = <RegExp>[
    RegExp(r'''\bimport\s+[^;'"]*?\bfrom\s*["']([^"']+)["']'''),
    RegExp(r'''\bexport\s+[^;'"]*?\bfrom\s*["']([^"']+)["']'''),
    RegExp(r'''\bimport\s*["']([^"']+)["']'''),
    RegExp(r'''\bexport\s*\*\s*from\s*["']([^"']+)["']'''),
  ];
  for (final re in staticPatterns) {
    for (final m in re.allMatches(source)) {
      final spec = m.group(1) ?? '';
      final integrity =
          _integrityAfterModuleSpecifier(source, m.end, dynamicImport: false);
      add(spec, integrity);
    }
  }
  final dynamicRe = RegExp(r'''\bimport\s*\(\s*["']([^"']+)["']''');
  for (final m in dynamicRe.allMatches(source)) {
    final spec = m.group(1) ?? '';
    final integrity =
        _integrityAfterModuleSpecifier(source, m.end, dynamicImport: true);
    add(spec, integrity);
  }
  return refs.values.toList(growable: false);
}

class _HttpCacheEntry {
  final Uint8List bytes;
  _FetchMeta meta;
  DateTime expiresAt;
  String? etag;
  String? lastModified;

  _HttpCacheEntry({
    required this.bytes,
    required this.meta,
    required this.expiresAt,
    this.etag,
    this.lastModified,
  });
}

Map<String, String> _parseAttrs(String tag) {
  final attrs = <String, String>{};
  final n = tag.length;
  var i = 0;
  while (i < n) {
    while (i < n && _isHtmlSpace(tag.codeUnitAt(i))) {
      i++;
    }
    if (i >= n) break;
    final first = tag.codeUnitAt(i);
    if (first == 0x3E || first == 0x2F) {
      // '>' or stray '/'
      i++;
      continue;
    }
    final nameStart = i;
    while (i < n) {
      final c = tag.codeUnitAt(i);
      if (_isHtmlSpace(c) || c == 0x3D || c == 0x3E || c == 0x2F) break;
      i++;
    }
    if (i == nameStart) {
      i++;
      continue;
    }
    final name = tag.substring(nameStart, i).toLowerCase();
    while (i < n && _isHtmlSpace(tag.codeUnitAt(i))) {
      i++;
    }
    var value = '';
    if (i < n && tag.codeUnitAt(i) == 0x3D) {
      i++;
      while (i < n && _isHtmlSpace(tag.codeUnitAt(i))) {
        i++;
      }
      if (i < n && (tag.codeUnitAt(i) == 0x22 || tag.codeUnitAt(i) == 0x27)) {
        final quote = tag.codeUnitAt(i);
        i++;
        final valueStart = i;
        while (i < n && tag.codeUnitAt(i) != quote) {
          i++;
        }
        value = tag.substring(valueStart, i);
        if (i < n) i++;
      } else {
        final valueStart = i;
        while (i < n) {
          final c = tag.codeUnitAt(i);
          if (_isHtmlSpace(c) || c == 0x3E) break;
          i++;
        }
        value = tag.substring(valueStart, i);
      }
      value = _decodeEntities(value);
    }
    // HTML keeps the first occurrence of duplicate attributes.
    attrs.putIfAbsent(name, () => value);
  }
  return attrs;
}

bool _isHtmlSpace(int c) =>
    c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0C;

bool _isAsciiAlpha(int c) =>
    (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);

bool _isTagNameChar(int c) =>
    _isAsciiAlpha(c) ||
    (c >= 0x30 && c <= 0x39) ||
    c == 0x2D ||
    c == 0x3A ||
    c == 0x5F;

bool _asciiStartsWithIgnoreCase(String source, int start, String lowerNeedle) {
  if (start + lowerNeedle.length > source.length) return false;
  for (var i = 0; i < lowerNeedle.length; i++) {
    var c = source.codeUnitAt(start + i);
    if (c >= 0x41 && c <= 0x5A) c += 0x20;
    if (c != lowerNeedle.codeUnitAt(i)) return false;
  }
  return true;
}

int _findHtmlTagEnd(String html, int from) {
  var i = from;
  int? quote;
  while (i < html.length) {
    final c = html.codeUnitAt(i);
    if (quote != null) {
      if (c == quote) quote = null;
    } else if (c == 0x22 || c == 0x27) {
      quote = c;
    } else if (c == 0x3E) {
      return i;
    }
    i++;
  }
  return -1;
}

class _HtmlTagScan {
  final String name;
  final int start;
  final int nameEnd;
  final int end;
  final String attrsSource;

  const _HtmlTagScan({
    required this.name,
    required this.start,
    required this.nameEnd,
    required this.end,
    required this.attrsSource,
  });
}

_HtmlTagScan? _scanStartTagAt(String html, int lt) {
  if (lt + 1 >= html.length || html.codeUnitAt(lt) != 0x3C) return null;
  final first = html.codeUnitAt(lt + 1);
  if (!_isAsciiAlpha(first)) return null;
  var j = lt + 1;
  while (j < html.length && _isTagNameChar(html.codeUnitAt(j))) {
    j++;
  }
  final name = html.substring(lt + 1, j).toLowerCase();
  final gt = _findHtmlTagEnd(html, j);
  if (gt < 0) return null;
  return _HtmlTagScan(
    name: name,
    start: lt,
    nameEnd: j,
    end: gt,
    attrsSource: html.substring(j, gt),
  );
}

({String name, int end})? _scanEndTagAt(String html, int lt) {
  if (lt + 2 >= html.length ||
      html.codeUnitAt(lt) != 0x3C ||
      html.codeUnitAt(lt + 1) != 0x2F) {
    return null;
  }
  if (!_isAsciiAlpha(html.codeUnitAt(lt + 2))) return null;
  var j = lt + 2;
  while (j < html.length && _isTagNameChar(html.codeUnitAt(j))) {
    j++;
  }
  final name = html.substring(lt + 2, j).toLowerCase();
  final gt = html.indexOf('>', j);
  return (name: name, end: gt < 0 ? html.length : gt + 1);
}

({int start, int end}) _findRawTextClose(
  String html,
  int from,
  String tagLower,
) {
  var pos = from;
  while (true) {
    final idx = html.indexOf('</', pos);
    if (idx < 0) return (start: html.length, end: html.length);
    final nameStart = idx + 2;
    if (_asciiStartsWithIgnoreCase(html, nameStart, tagLower)) {
      final after = nameStart + tagLower.length;
      if (after >= html.length) {
        return (start: idx, end: html.length);
      }
      final c = html.codeUnitAt(after);
      if (_isHtmlSpace(c) || c == 0x3E || c == 0x2F) {
        final gt = html.indexOf('>', after);
        return (start: idx, end: gt < 0 ? html.length : gt + 1);
      }
    }
    pos = idx + 2;
  }
}

const Set<String> _rawTextElementTags = <String>{
  'textarea',
  'title',
  'xmp',
  'iframe',
  'noembed',
  'noframes',
  'noscript',
  'style',
};

int _skipRawTextElement(String html, int from, String tagLower) =>
    _findRawTextClose(html, from, tagLower).end;

int _skipTemplateElement(String html, int from) {
  var depth = 1;
  var i = from;
  final n = html.length;
  while (i < n) {
    final lt = html.indexOf('<', i);
    if (lt < 0) return n;
    if (lt + 3 < n && html.startsWith('<!--', lt)) {
      final end = html.indexOf('-->', lt + 4);
      i = end < 0 ? n : end + 3;
      continue;
    }
    if (lt + 1 < n && html.codeUnitAt(lt + 1) == 0x2F) {
      final endTag = _scanEndTagAt(html, lt);
      if (endTag != null) {
        if (endTag.name == 'template') {
          depth--;
          if (depth == 0) return endTag.end;
        }
        i = endTag.end;
        continue;
      }
      i = lt + 2;
      continue;
    }
    final tag = _scanStartTagAt(html, lt);
    if (tag == null) {
      i = lt + 1;
      continue;
    }
    if (tag.name == 'template') {
      depth++;
      i = tag.end + 1;
      continue;
    }
    if (tag.name == 'script' || _rawTextElementTags.contains(tag.name)) {
      i = _findRawTextClose(html, tag.end + 1, tag.name).end;
      continue;
    }
    i = tag.end + 1;
  }
  return n;
}

class _ScriptTagInfo {
  final int start;
  final int end;
  final int contentStart;
  final int contentEnd;
  final String content;
  final Map<String, String> attrs;

  const _ScriptTagInfo({
    required this.start,
    required this.end,
    required this.contentStart,
    required this.contentEnd,
    required this.content,
    required this.attrs,
  });
}

/// Lightweight HTML scanner yielding top-level `<script>` elements in
/// document order. Skips comments, raw-text elements and inert `<template>`
/// contents so scripts inside them are never fetched or rewritten.
List<_ScriptTagInfo> _scanScriptTags(String html) {
  final result = <_ScriptTagInfo>[];
  final n = html.length;
  var i = 0;
  while (i < n) {
    final lt = html.indexOf('<', i);
    if (lt < 0) break;
    if (lt + 3 < n && html.startsWith('<!--', lt)) {
      final end = html.indexOf('-->', lt + 4);
      i = end < 0 ? n : end + 3;
      continue;
    }
    if (lt + 1 < n) {
      final c = html.codeUnitAt(lt + 1);
      if (c == 0x21 || c == 0x3F) {
        final gt = html.indexOf('>', lt + 2);
        i = gt < 0 ? n : gt + 1;
        continue;
      }
      if (c == 0x2F) {
        final endTag = _scanEndTagAt(html, lt);
        i = endTag?.end ?? (lt + 2);
        continue;
      }
    }
    final tag = _scanStartTagAt(html, lt);
    if (tag == null) {
      i = lt + 1;
      continue;
    }
    if (tag.name == 'script') {
      final contentStart = tag.end + 1;
      final close = _findRawTextClose(html, contentStart, 'script');
      result.add(_ScriptTagInfo(
        start: lt,
        end: close.end,
        contentStart: contentStart,
        contentEnd: close.start,
        content: html.substring(contentStart, close.start),
        attrs: _parseAttrs(tag.attrsSource),
      ));
      i = close.end;
      continue;
    }
    if (tag.name == 'template') {
      i = _skipTemplateElement(html, tag.end + 1);
      continue;
    }
    if (_rawTextElementTags.contains(tag.name)) {
      i = _skipRawTextElement(html, tag.end + 1, tag.name);
      continue;
    }
    i = tag.end + 1;
  }
  return result;
}

_HtmlTagScan? _findFirstElementTagFrom(
  String html,
  String target,
  int from,
) {
  final n = html.length;
  var i = from;
  while (i < n) {
    final lt = html.indexOf('<', i);
    if (lt < 0) return null;
    if (lt + 3 < n && html.startsWith('<!--', lt)) {
      final end = html.indexOf('-->', lt + 4);
      i = end < 0 ? n : end + 3;
      continue;
    }
    if (lt + 1 < n && html.codeUnitAt(lt + 1) == 0x2F) {
      final endTag = _scanEndTagAt(html, lt);
      i = endTag?.end ?? (lt + 2);
      continue;
    }
    final tag = _scanStartTagAt(html, lt);
    if (tag == null) {
      i = lt + 1;
      continue;
    }
    if (tag.name == target) return tag;
    if (tag.name == 'template') {
      i = _skipTemplateElement(html, tag.end + 1);
      continue;
    }
    if (tag.name == 'script' || _rawTextElementTags.contains(tag.name)) {
      i = _findRawTextClose(html, tag.end + 1, tag.name).end;
      continue;
    }
    i = tag.end + 1;
  }
  return null;
}

String _findBaseHref(String html) {
  var from = 0;
  while (true) {
    final tag = _findFirstElementTagFrom(html, 'base', from);
    if (tag == null) return '';
    final attrs = _parseAttrs(tag.attrsSource);
    final href = attrs['href']?.trim() ?? '';
    if (href.isNotEmpty) return href;
    from = tag.end + 1;
  }
}

String _extractTitleText(String html) {
  final tag = _findFirstElementTagFrom(html, 'title', 0);
  if (tag == null) return '';
  final close = _findRawTextClose(html, tag.end + 1, 'title');
  final raw = html.substring(tag.end + 1, close.start);
  return _decodeEntities(raw.replaceAll(RegExp(r'\s+'), ' ').trim());
}

String _decodeEntities(String input) {
  return input
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&nbsp;', ' ');
}

String _decodeUtf16(Uint8List bytes, {required bool littleEndian}) {
  var start = 0;
  if (bytes.length >= 2) {
    final b0 = bytes[0], b1 = bytes[1];
    if (littleEndian && b0 == 0xFF && b1 == 0xFE) start = 2;
    if (!littleEndian && b0 == 0xFE && b1 == 0xFF) start = 2;
  }
  final units = <int>[];
  for (var i = start; i + 1 < bytes.length; i += 2) {
    final unit = littleEndian
        ? bytes[i] | (bytes[i + 1] << 8)
        : (bytes[i] << 8) | bytes[i + 1];
    units.add(unit);
  }
  return String.fromCharCodes(units);
}

String _sniffHtmlCharset(Uint8List bytes) {
  final n = bytes.length < 4096 ? bytes.length : 4096;
  final head = latin1.decode(bytes.sublist(0, n), allowInvalid: true);
  final direct = RegExp(r'''<meta[^>]+charset\s*=\s*["']?([A-Za-z0-9_\-]+)''',
          caseSensitive: false)
      .firstMatch(head);
  if (direct != null) return direct.group(1)!.toLowerCase();
  final httpEquiv = RegExp(
          r'''<meta[^>]+content\s*=\s*["'][^"']*charset\s*=\s*([A-Za-z0-9_\-]+)''',
          caseSensitive: false)
      .firstMatch(head);
  return httpEquiv?.group(1)?.toLowerCase() ?? '';
}

String _decodeTextBytes(Uint8List bytes, String? declaredCharset) {
  if (bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF) {
    return utf8.decode(bytes.sublist(3), allowMalformed: true);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
    return _decodeUtf16(bytes, littleEndian: true);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
    return _decodeUtf16(bytes, littleEndian: false);
  }
  final normalized = (declaredCharset ?? '').trim().toLowerCase();
  if (normalized == 'utf-16' ||
      normalized == 'utf-16le' ||
      normalized == 'utf-16be') {
    return _decodeUtf16(bytes, littleEndian: !normalized.endsWith('be'));
  }
  if (normalized.startsWith('iso-8859') ||
      normalized.startsWith('latin') ||
      normalized == 'windows-1252' ||
      normalized == 'cp1252') {
    return latin1.decode(bytes, allowInvalid: true);
  }
  if (normalized.isEmpty || normalized == 'utf-8' || normalized == 'utf8') {
    return utf8.decode(bytes, allowMalformed: true);
  }
  return utf8.decode(bytes, allowMalformed: true);
}

String _normalizeLazyImages(String html) {
  final imgRe = RegExp(r'<img\b([^>]*)>', caseSensitive: false);
  return html.replaceAllMapped(imgRe, (m) {
    final rawAttrs = m.group(1)!;
    final attrs = _parseAttrs(rawAttrs);
    final currentSrc = (attrs['src'] ?? '').trim();
    var chosen = '';
    if (currentSrc.isEmpty ||
        currentSrc.startsWith('data:image/gif') ||
        currentSrc.startsWith('about:blank')) {
      for (final key in const [
        'data-src',
        'data-original',
        'data-lazy-src',
        'data-url',
      ]) {
        final candidate = (attrs[key] ?? '').trim();
        if (candidate.isNotEmpty) {
          chosen = candidate;
          break;
        }
      }
      if (chosen.isEmpty) {
        final srcset = (attrs['srcset'] ?? attrs['data-srcset'] ?? '').trim();
        if (srcset.isNotEmpty) {
          chosen = srcset.split(',').first.trim().split(RegExp(r'\s+')).first;
        }
      }
    }
    if (chosen.isEmpty) return m.group(0)!;
    final escaped = chosen.replaceAll('"', '&quot;');
    if (attrs.containsKey('src')) {
      return m.group(0)!.replaceFirst(
          RegExp(r'''src\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)''',
              caseSensitive: false),
          'src="$escaped"');
    }
    return '<img$rawAttrs src="$escaped">';
  });
}

String _absolutizeCssUrls(String css, Uri cssUri) {
  final urlRe = RegExp(r'''url\(\s*(?:"([^"]*)"|'([^']*)'|([^)'"\s]+))\s*\)''',
      caseSensitive: false);
  return css.replaceAllMapped(urlRe, (m) {
    final raw = (m.group(1) ?? m.group(2) ?? m.group(3) ?? '').trim();
    if (raw.isEmpty ||
        raw.startsWith('data:') ||
        raw.startsWith('#') ||
        raw.startsWith('blob:') ||
        raw.contains('://') ||
        raw.startsWith('//')) {
      return m.group(0)!;
    }
    try {
      final resolved = cssUri.resolve(raw).toString();
      return 'url("$resolved")';
    } catch (_) {
      return m.group(0)!;
    }
  });
}

/// One parsed CSP policy's script-src (or default-src fallback) rules.
class _CspScriptRule {
  final CspPolicy? sourcePolicy;
  final bool governsScript;
  final bool strictDynamic;
  final bool unsafeInline;
  final Set<String> nonces;
  final List<String> hashes;

  const _CspScriptRule({
    required this.sourcePolicy,
    required this.governsScript,
    required this.strictDynamic,
    required this.unsafeInline,
    required this.nonces,
    required this.hashes,
  });

  factory _CspScriptRule.parse(String rawPolicy, Uri documentUri) {
    final sourcePolicy =
        CspPolicy.parseHeader(rawPolicy, documentUri: documentUri);
    final directives = <String, List<String>>{};
    for (final rawDirective in rawPolicy.split(';')) {
      final trimmed = rawDirective.trim();
      if (trimmed.isEmpty) continue;
      final tokens = trimmed.split(RegExp(r'\s+'));
      final name = tokens.first.toLowerCase();
      if (name != 'script-src' && name != 'default-src') continue;
      if (directives.containsKey(name)) continue;
      directives[name] = List<String>.unmodifiable(tokens.skip(1));
    }
    final tokens = directives['script-src'] ?? directives['default-src'];
    if (tokens == null) {
      return _CspScriptRule(
        sourcePolicy: sourcePolicy,
        governsScript: false,
        strictDynamic: false,
        unsafeInline: false,
        nonces: const <String>{},
        hashes: const <String>[],
      );
    }
    final nonces = <String>{};
    final hashes = <String>[];
    var strictDynamic = false;
    var unsafeInline = false;
    for (final rawToken in tokens) {
      final token = rawToken.trim();
      if (token.isEmpty) continue;
      final lower = token.toLowerCase();
      if (lower == "'strict-dynamic'") {
        strictDynamic = true;
        continue;
      }
      if (lower == "'unsafe-inline'") {
        unsafeInline = true;
        continue;
      }
      if (lower.startsWith("'nonce-") &&
          token.endsWith("'") &&
          token.length > 8) {
        // Nonce values are case-sensitive; only the keyword prefix is folded.
        final nonce = token.substring(7, token.length - 1);
        if (nonce.isNotEmpty) nonces.add(nonce);
        continue;
      }
      final hashMatch = RegExp(
        r'''^'(sha256|sha384|sha512)-([^']+)'$''',
        caseSensitive: false,
      ).firstMatch(token);
      if (hashMatch != null) {
        hashes
            .add('${hashMatch.group(1)!.toLowerCase()}-${hashMatch.group(2)!}');
      }
    }
    return _CspScriptRule(
      sourcePolicy: sourcePolicy,
      governsScript: true,
      strictDynamic: strictDynamic,
      unsafeInline: unsafeInline,
      nonces: Set<String>.unmodifiable(nonces),
      hashes: List<String>.unmodifiable(hashes),
    );
  }

  bool matchesNonce(String? nonce) {
    final value = nonce?.trim() ?? '';
    return value.isNotEmpty && nonces.contains(value);
  }

  bool matchesIntegrity(String? integrity) {
    if (hashes.isEmpty) return false;
    final raw = integrity?.trim() ?? '';
    if (raw.isEmpty) return false;
    final provided = parseSri(raw).map((hash) => hash.token).toSet();
    if (provided.isEmpty) return false;
    for (final hash in hashes) {
      final parsed = parseSri(hash);
      for (final candidate in parsed) {
        if (provided.contains(candidate.token)) return true;
      }
    }
    return false;
  }

  bool matchesContentHash(List<int> bytes) {
    for (final hash in hashes) {
      if (verifySri(bytes, hash).ok) return true;
    }
    return false;
  }
}

/// PageLoader CSP context: delegates non-script resources to [CspPolicy] and
/// augments script checks with CSP3 nonce / hash / `'strict-dynamic'`
/// semantics. All policies (header and meta combined) are enforced.
class _PageCsp {
  final CspPolicy? policy;
  final List<_CspScriptRule> rules;
  final Uri? documentUri;

  const _PageCsp._(this.policy, this.rules, this.documentUri);

  static List<String> _splitPolicies(String raw) {
    final out = <String>[];
    for (final part in raw.split(',')) {
      final trimmed = part.trim();
      if (trimmed.isNotEmpty) out.add(trimmed);
    }
    return out;
  }

  static List<String> _extractMetaCspContents(String html) {
    final out = <String>[];
    final metaRe = RegExp(r'<meta\b([^>]*)>', caseSensitive: false);
    for (final match in metaRe.allMatches(html)) {
      final attrs = _parseAttrs(match.group(1)!);
      final equiv = (attrs['http-equiv'] ?? '').trim().toLowerCase();
      if (equiv != 'content-security-policy') continue;
      final content = (attrs['content'] ?? '').trim();
      if (content.isNotEmpty) out.add(content);
    }
    return out;
  }

  static _PageCsp? parse({
    String? header,
    required String html,
    required Uri documentUri,
  }) {
    final rawPolicies = <String>[];
    if (header != null && header.trim().isNotEmpty) {
      rawPolicies.addAll(_splitPolicies(header));
    }
    for (final metaContent in _extractMetaCspContents(html)) {
      rawPolicies.addAll(_splitPolicies(metaContent));
    }
    final parts = <CspPolicy>[];
    final rules = <_CspScriptRule>[];
    for (final raw in rawPolicies) {
      final parsed = CspPolicy.parseHeader(raw, documentUri: documentUri);
      if (parsed == null) continue;
      parts.add(parsed);
      rules.add(_CspScriptRule.parse(raw, documentUri));
    }
    final combined = CspPolicy.combine(parts, documentUri: documentUri);
    if (combined == null) return null;
    return _PageCsp._(
      combined,
      List<_CspScriptRule>.unmodifiable(rules),
      documentUri,
    );
  }

  bool _allowsScript(
    String url,
    String kind, {
    Uri? documentUri,
    String? nonce,
    String? integrity,
    List<int>? contentBytes,
    bool initiatorTrusted = false,
    bool parserInserted = true,
  }) {
    for (final rule in rules) {
      if (!rule.governsScript) continue;
      var allowed = rule.matchesNonce(nonce) ||
          rule.matchesIntegrity(integrity) ||
          (contentBytes != null && rule.matchesContentHash(contentBytes));
      if (!allowed) {
        if (rule.strictDynamic) {
          // CSP3: allowlist/self/unsafe-inline are ignored for script loads.
          // Trusted, non-parser-inserted dynamic script/module requests inherit
          // trust from the executing script that created them.
          if (!parserInserted && initiatorTrusted) allowed = true;
        } else {
          allowed = rule.sourcePolicy?.allows(
                url,
                kind,
                documentUri: documentUri,
              ) ??
              true;
        }
      }
      if (!allowed) return false;
    }
    return true;
  }

  bool allowsInlineScript(String content, {String? nonce}) {
    final bytes = utf8.encode(content);
    for (final rule in rules) {
      if (!rule.governsScript) continue;
      var allowed = rule.matchesNonce(nonce) || rule.matchesContentHash(bytes);
      if (!allowed && !rule.strictDynamic && rule.unsafeInline) {
        allowed = true;
      }
      if (!allowed) return false;
    }
    return true;
  }

  bool allows(
    String url,
    String kind, {
    Uri? documentUri,
    String? nonce,
    String? integrity,
    List<int>? contentBytes,
    bool initiatorTrusted = false,
    bool parserInserted = true,
  }) {
    final lower = kind.trim().toLowerCase();
    if (lower == 'script' || lower == 'module' || lower == 'script-src') {
      return _allowsScript(
        url,
        kind,
        documentUri: documentUri,
        nonce: nonce,
        integrity: integrity,
        contentBytes: contentBytes,
        initiatorTrusted: initiatorTrusted,
        parserInserted: parserInserted,
      );
    }
    if (lower == 'worker' ||
        lower == 'sharedworker' ||
        lower == 'serviceworker' ||
        lower == 'worker-src') {
      final combined = policy;
      if (combined != null &&
          !combined.hasDirective('worker-src') &&
          !combined.hasDirective('child-src')) {
        return _allowsScript(
          url,
          'script',
          documentUri: documentUri,
          nonce: nonce,
          integrity: integrity,
          contentBytes: contentBytes,
          initiatorTrusted: initiatorTrusted,
          parserInserted: parserInserted,
        );
      }
    }
    return policy?.allows(
          url,
          kind,
          documentUri: documentUri,
          nonce: nonce,
          integrity: integrity,
          contentBytes: contentBytes,
        ) ??
        true;
  }

  bool allowsBaseUri(String url, {Uri? documentUri}) =>
      policy?.allowsBaseUri(url, documentUri: documentUri) ?? true;

  bool allowsFormAction(String url, {Uri? documentUri}) =>
      policy?.allowsFormAction(url, documentUri: documentUri) ?? true;

  bool allowsFrameAncestors(String ancestorUrl, {String? pageUrl}) =>
      policy?.allowsFrameAncestors(ancestorUrl, pageUrl: pageUrl) ?? true;
}

class _ClassicScriptFetch {
  final Uint8List bytes;
  final String? charset;

  const _ClassicScriptFetch({required this.bytes, this.charset});
}

class _InlineScriptPlan {
  final _ScriptTagInfo script;
  final String? mode;
  final bool isModule;
  final bool isAsync;
  final bool isDefer;
  final bool hasNonEmptyType;
  final String typeLower;
  final bool nomodule;
  final bool hasSrcAttr;
  final String? nonce;
  final String? tagIntegrity;
  final Uri? scriptUri;
  final Uri? fetchUri;
  final String? scriptUrl;
  final String? classicKey;
  final String? inlineModuleUrl;
  final Future<_ModuleRootResult>? moduleRootFuture;
  final List<Future<_ModuleRootResult>> inlineDepsFutures;

  const _InlineScriptPlan({
    required this.script,
    required this.mode,
    required this.isModule,
    required this.isAsync,
    required this.isDefer,
    required this.hasNonEmptyType,
    required this.typeLower,
    required this.nomodule,
    required this.hasSrcAttr,
    required this.nonce,
    required this.tagIntegrity,
    required this.scriptUri,
    required this.fetchUri,
    required this.scriptUrl,
    required this.classicKey,
    required this.inlineModuleUrl,
    required this.moduleRootFuture,
    required this.inlineDepsFutures,
  });
}

class _ModuleRootSpec {
  final Uri uri;
  final String? integrityOverride;
  final String? nonce;
  final bool parserInserted;
  final bool initiatorTrusted;
  final int depth;

  const _ModuleRootSpec({
    required this.uri,
    this.integrityOverride,
    this.nonce,
    this.parserInserted = false,
    this.initiatorTrusted = false,
    this.depth = 0,
  });
}

class _ModuleEdge {
  final Uri uri;
  final String? integrity;

  const _ModuleEdge(this.uri, {this.integrity});
}

class _ResolvedModule {
  final String key;
  final String code;
  final List<_ModuleEdge> refs;

  const _ResolvedModule({
    required this.key,
    required this.code,
    required this.refs,
  });
}

class _ModuleBytesOutcome {
  final Uint8List? bytes;
  final String? charset;
  final String? error;

  const _ModuleBytesOutcome({this.bytes, this.charset, this.error});
}

class _ModuleRootResult {
  final String rootKey;
  final bool fetched;
  final List<MapEntry<String, String>> entries;

  const _ModuleRootResult({
    required this.rootKey,
    required this.fetched,
    required this.entries,
  });
}

/// Concurrent, per-load ES module graph fetcher.
///
/// Module bytes are cached by resolved URL within one loader instance so
/// multiple entry modules referencing a shared dependency perform a single
/// network request, while sibling imports are discovered and fetched
/// concurrently through the shared [SubresourceScheduler]. Results are
/// returned in deterministic document/import-source order.
class _ModuleGraphLoader {
  final HttpClient client;
  final BrowserEngine? engine;
  final Map<String, String> headers;
  final _ParsedImportMap importMap;
  final _PageCsp? csp;
  final Uri documentUri;
  final String pageUrl;
  final SubresourceScheduler? scheduler;
  final SubresourceCancelToken? cancelToken;

  final Map<String, Future<_ModuleBytesOutcome>> _bytesCache =
      <String, Future<_ModuleBytesOutcome>>{};
  final Map<String, String> failures = <String, String>{};

  _ModuleGraphLoader({
    required this.client,
    required this.engine,
    required this.headers,
    required this.importMap,
    required this.csp,
    required this.documentUri,
    required this.pageUrl,
    this.scheduler,
    this.cancelToken,
  });

  Future<_ModuleBytesOutcome> _fetchBytes(Uri uri) {
    final key = PageLoader._normalizeModuleFetchUri(uri).toString();
    final existing = _bytesCache[key];
    if (existing != null) return existing;
    final future = () async {
      try {
        final (_, bytes, resp) = await PageLoader._request(
          client,
          engine,
          uri,
          PageLoader._withReferrerPolicy(headers, pageUrl, key),
          useCache: true,
          swKind: 'module',
          pageUrl: pageUrl,
          scheduler: scheduler,
          cancelToken: cancelToken,
        );
        if (bytes.length > 2 * 1024 * 1024) {
          return const _ModuleBytesOutcome(error: 'module exceeds size limit');
        }
        return _ModuleBytesOutcome(bytes: bytes, charset: resp.charset);
      } on SubresourceCancelledException {
        rethrow;
      } catch (error) {
        return _ModuleBytesOutcome(error: error.toString());
      }
    }();
    _bytesCache[key] = future;
    return future;
  }

  Future<_ModuleRootResult> fetchRoot(_ModuleRootSpec spec) async {
    final accepted = <String, _ResolvedModule>{};
    final visited = <String>{};
    await _visit(spec, spec.depth, visited, accepted);
    final rootKey = PageLoader._normalizeModuleFetchUri(spec.uri).toString();
    final entries = <MapEntry<String, String>>[];
    final emitted = <String>{};
    void emit(String key) {
      if (emitted.contains(key)) return;
      final node = accepted[key];
      if (node == null) return;
      emitted.add(key);
      entries.add(MapEntry<String, String>(node.key, node.code));
      for (final edge in node.refs) {
        final childKey =
            PageLoader._normalizeModuleFetchUri(edge.uri).toString();
        emit(childKey);
      }
    }

    emit(rootKey);
    return _ModuleRootResult(
      rootKey: rootKey,
      fetched: accepted.containsKey(rootKey),
      entries: entries,
    );
  }

  Future<List<_ModuleRootResult>> fetchRoots(List<_ModuleRootSpec> specs) async {
    if (specs.isEmpty) return const <_ModuleRootResult>[];
    return Future.wait<_ModuleRootResult>(
      specs.map(fetchRoot),
    );
  }

  Future<void> _visit(
    _ModuleRootSpec spec,
    int depth,
    Set<String> visited,
    Map<String, _ResolvedModule> accepted,
  ) async {
    if (depth > 8) return;
    PageLoader._throwIfCancelled(cancelToken);
    final effectiveUri = PageLoader._normalizeModuleFetchUri(spec.uri);
    final key = effectiveUri.toString();
    if (!visited.add(key)) return;
    if (engine != null && engine!.shouldBlock(key, 'script')) {
      failures[key] = 'blocked by extension rule';
      return;
    }
    if (PageLoader._isSubresourceBlocked(
      csp,
      key,
      'module',
      documentUri,
      pageUrl,
      nonce: spec.nonce,
      integrity: spec.integrityOverride,
      initiatorTrusted: spec.initiatorTrusted,
      parserInserted: spec.parserInserted,
    )) {
      failures[key] = 'blocked by CSP';
      return;
    }
    final fetched = await _fetchBytes(effectiveUri);
    PageLoader._throwIfCancelled(cancelToken);
    if (fetched.error != null) {
      failures[key] = fetched.error!;
      return;
    }
    final bytes = fetched.bytes!;
    if (bytes.length > 2 * 1024 * 1024) {
      failures[key] = 'module exceeds size limit';
      return;
    }
    final explicitIntegrity = spec.integrityOverride?.trim() ?? '';
    final integrity = explicitIntegrity.isNotEmpty
        ? explicitIntegrity
        : importMap.integrityFor(key);
    if (integrity != null && integrity.trim().isNotEmpty) {
      final verification = verifySri(bytes, integrity);
      if (!verification.ok) {
        PageLoader._dbg(
            'integrity blocked module $key: ${verification.error}');
        failures[key] = 'integrity mismatch: ${verification.error}';
        return;
      }
    }
    final code = _decodeTextBytes(bytes, fetched.charset);
    final baseNoFrag = Uri.parse(key.split('#').first);
    final refs = <_ModuleEdge>[];
    for (final ref in _parseModuleReferences(code)) {
      final resolved =
          PageLoader._resolveModuleSpecifier(ref.specifier, baseNoFrag, importMap);
      if (resolved == null) continue;
      Uri dep;
      try {
        dep = Uri.parse(resolved);
      } catch (_) {
        continue;
      }
      if (dep.scheme != 'http' && dep.scheme != 'https') continue;
      refs.add(_ModuleEdge(dep, integrity: ref.integrity));
    }
    accepted[key] = _ResolvedModule(key: key, code: code, refs: refs);
    if (depth >= 8) return;
    final childFutures = <Future<void>>[];
    for (final edge in refs) {
      final childSpec = _ModuleRootSpec(
        uri: edge.uri,
        integrityOverride: edge.integrity,
        nonce: null,
        // Imports fetched by a trusted module inherit trust under
        // 'strict-dynamic', but remain subject to host checks otherwise.
        initiatorTrusted: true,
        parserInserted: false,
        depth: depth + 1,
      );
      childFutures.add(_visit(childSpec, depth + 1, visited, accepted)
          .catchError((Object error, StackTrace stackTrace) {
        if (error is SubresourceCancelledException) throw error;
        failures[edge.uri.toString()] = error.toString();
      }));
    }
    if (childFutures.isNotEmpty) {
      await Future.wait<void>(childFutures);
    }
  }
}

class PageLoader {
  static final Map<String, _HttpCacheEntry> _httpCache = {};
  static int _httpCacheBytes = 0;
  static const int _httpCacheMaxBytes = 48 * 1024 * 1024;
  static const int _httpCacheMaxEntry = 8 * 1024 * 1024;
  static const int _diskCacheMaxBytes = 64 * 1024 * 1024;
  static _PageCsp? _activeCsp;
  static _ParsedImportMap _activeImportMap = const _ParsedImportMap();
  static String? _activePageUrl;
  static String? _activePagePartitionKey;
  static PersistentHstsStore _hstsStore = PersistentHstsStore(
    directoryProvider: () => _httpCacheDirPath(),
  );
  static final TlsStateStore _tlsStateStore =
      TlsStateStore(directoryProvider: () => _httpCacheDirPath());
  static final AltSvcCache _altSvcCache =
      AltSvcCache(directoryProvider: () => _httpCacheDirPath());
  static final Http3RouteManager _http3RouteManager = Http3RouteManager(
    directoryProvider: () => _httpCacheDirPath(),
  );
  static CoopPolicy _activeCoop = CoopPolicy.unsafeNone;
  static CoepPolicy _activeCoep = CoepPolicy.unsafeNone;
  static CorpPolicy? _activeCorp;
  static ReferrerPolicy? _activeReferrerPolicy;
  static PermissionsPolicy _activePermissionsPolicy =
      const PermissionsPolicy(<String, PermissionsPolicyFeature>{});
  static Map<String, String> _activeDocumentHeaders = const {};
  static final Expando<Future<void>> _webStorageRestore =
      Expando<Future<void>>('pageLoaderWebStorageRestore');
  static int _swInterceptDepth = 0;

  /// Local Safe Browsing host/URL blocklist overrides. Entries are matched
  /// case-insensitively; hosts also match subdomains and URL globs support `*`
  /// and `?`. The `BROWSER_BLOCKLIST` environment variable is also consulted.
  static Set<String> blockedHosts = <String>{};
  static List<String> urlBlocklist = <String>[];
  static bool enableSafeBrowsing = true;
  static bool enablePhishingHeuristics = true;

  /// When true, [fetchResource] scans downloaded bytes with [scanDownloadBytes]
  /// and refuses high-risk files. [onDownloadScan] can override/observe scans.
  static bool scanDownloads = false;
  static DownloadScanReport? Function(String filename, List<int> bytes)?
      onDownloadScan;
  static DownloadScanReport? lastDownloadScan;

  static final Map<String, HttpClient> _clientPool = {};
  static const int _maxPooledClients = 8;

  /// Maximum simultaneous subresource network requests for one page load.
  /// Configurable with `BROWSER_NET_MAX_CONCURRENCY` (or the legacy
  /// `BROWSER_NET_CONCURRENCY`) and mutable for tests/tools.
  static int subresourceMaxConcurrency = _envIntAny(
    const ['BROWSER_NET_MAX_CONCURRENCY', 'BROWSER_NET_CONCURRENCY'],
    8,
  );

  /// Maximum simultaneous network requests per host name for one page load.
  /// Configurable with `BROWSER_NET_PER_HOST_CONCURRENCY` (or
  /// `BROWSER_NET_HOST_CONCURRENCY`).
  static int subresourcePerHostConcurrency = _envIntAny(
    const ['BROWSER_NET_PER_HOST_CONCURRENCY', 'BROWSER_NET_HOST_CONCURRENCY'],
    6,
  );

  /// When true, [fetch] prefetches HTML `<img src/srcset>`, `<source srcset>`
  /// and CSS `url(...)` background/font resources concurrently through the
  /// same cookie/CSP/SW/cache/block-rule pipeline. Disable with
  /// `BROWSER_PREFETCH_SUBRESOURCES=0` or by setting this to false.
  static bool prefetchSubresources = _envBool(
    'BROWSER_PREFETCH_SUBRESOURCES',
    true,
  );

  static final Set<SubresourceCancelToken> _activeLoadTokens =
      <SubresourceCancelToken>{};

  static final Map<String, Http2Connection> _http2ConnectionPool =
      <String, Http2Connection>{};
  static final Map<String, Future<Http2Connection?>> _http2Connecting =
      <String, Future<Http2Connection?>>{};
  static final Set<String> _http2FallbackOrigins = <String>{};
  static const int _maxPooledHttp2Connections = 8;
  static int _http2PoolGeneration = 0;

  static final Map<String, Future<(Uri, Uint8List, _FetchMeta)>>
      _inflightGetRequests =
      <String, Future<(Uri, Uint8List, _FetchMeta)>>{};

  // Instrumentation counters (see [networkMetrics]).
  static int _metricsRequests = 0;
  static int _metricsInFlight = 0;
  static int _metricsPeakConcurrency = 0;
  static int _metricsCacheHits = 0;
  static int _metricsCacheMisses = 0;
  static int _metricsRevalidations = 0;
  static int _metricsBytes = 0;
  static int _metricsTotalMs = 0;
  static int _metricsMaxRequestMs = 0;
  static int _metricsPageLoads = 0;
  static int _metricsPageLoadMs = 0;
  static int _metricsLastPageLoadMs = 0;
  static int _metricsHttp2Connections = 0;
  static int _metricsHttp2Reused = 0;
  static int _metricsHttp2Streams = 0;
  static int _metricsHttp2Fallbacks = 0;
  static int _metricsHttp1Requests = 0;
  static int _metricsDedupedRequests = 0;
  static int _metricsCancelled = 0;
  static int _metricsFailures = 0;
  static int _metricsSchedulerPeak = 0;

  /// Current network instrumentation snapshot.
  static NetworkMetrics get networkMetrics => NetworkMetrics(
        requests: _metricsRequests,
        inFlight: _metricsInFlight,
        peakConcurrency: _metricsPeakConcurrency,
        cacheHits: _metricsCacheHits,
        cacheMisses: _metricsCacheMisses,
        revalidations: _metricsRevalidations,
        bytes: _metricsBytes,
        totalMs: _metricsTotalMs,
        maxRequestMs: _metricsMaxRequestMs,
        pageLoads: _metricsPageLoads,
        pageLoadMs: _metricsPageLoadMs,
        lastPageLoadMs: _metricsLastPageLoadMs,
        http2Connections: _metricsHttp2Connections,
        http2Reused: _metricsHttp2Reused,
        http2Streams: _metricsHttp2Streams,
        http2Fallbacks: _metricsHttp2Fallbacks,
        http1Requests: _metricsHttp1Requests,
        dedupedRequests: _metricsDedupedRequests,
        cancelled: _metricsCancelled,
        failures: _metricsFailures,
        schedulerPeakConcurrency: _metricsSchedulerPeak,
      );

  /// Alias returning the same snapshot as [networkMetrics].
  static NetworkMetrics networkMetricsSnapshot() => networkMetrics;

  /// Short alias for [networkMetrics].
  static NetworkMetrics get metrics => networkMetrics;

  /// Resets all network instrumentation counters.
  static void resetNetworkMetrics() {
    _metricsRequests = 0;
    _metricsInFlight = 0;
    _metricsPeakConcurrency = 0;
    _metricsCacheHits = 0;
    _metricsCacheMisses = 0;
    _metricsRevalidations = 0;
    _metricsBytes = 0;
    _metricsTotalMs = 0;
    _metricsMaxRequestMs = 0;
    _metricsPageLoads = 0;
    _metricsPageLoadMs = 0;
    _metricsLastPageLoadMs = 0;
    _metricsHttp2Connections = 0;
    _metricsHttp2Reused = 0;
    _metricsHttp2Streams = 0;
    _metricsHttp2Fallbacks = 0;
    _metricsHttp1Requests = 0;
    _metricsDedupedRequests = 0;
    _metricsCancelled = 0;
    _metricsFailures = 0;
    _metricsSchedulerPeak = 0;
  }

  /// Cancels all currently active [PageLoader.fetch] page loads (navigation /
  /// dispose hook). Active loads throw [SubresourceCancelledException].
  static void cancelActiveLoads([String? reason]) {
    final tokens = _activeLoadTokens.toList(growable: false);
    for (final token in tokens) {
      token.cancel(reason);
    }
  }

  /// Alias for [cancelActiveLoads].
  static void cancelActiveFetches([String? reason]) => cancelActiveLoads(reason);

  /// Number of top-level page fetches currently running.
  static int get activeLoadCount => _activeLoadTokens.length;

  static SubresourceScheduler _newSubresourceScheduler(
    SubresourceCancelToken? token,
  ) {
    final scheduler = SubresourceScheduler(
      maxConcurrency: subresourceMaxConcurrency,
      perHostConcurrency: subresourcePerHostConcurrency,
      cancelToken: token,
    );
    if (scheduler.peakConcurrency > _metricsSchedulerPeak) {
      _metricsSchedulerPeak = scheduler.peakConcurrency;
    }
    return scheduler;
  }

  static void _noteSchedulerStats(SubresourceScheduler? scheduler) {
    if (scheduler == null) return;
    final peak = scheduler.peakConcurrency;
    if (peak > _metricsSchedulerPeak) _metricsSchedulerPeak = peak;
  }

  static void _throwIfCancelled(SubresourceCancelToken? token) {
    if (token != null && token.isCancelled) {
      _metricsCancelled++;
      throw const SubresourceCancelledException();
    }
  }

  static void _metricsBeginNetwork() {
    _metricsRequests++;
    _metricsInFlight++;
    if (_metricsInFlight > _metricsPeakConcurrency) {
      _metricsPeakConcurrency = _metricsInFlight;
    }
  }

  static void _metricsEndNetwork(Stopwatch stopwatch, int bytes) {
    _metricsInFlight--;
    if (_metricsInFlight < 0) _metricsInFlight = 0;
    final elapsed = stopwatch.elapsedMilliseconds;
    _metricsTotalMs += elapsed;
    if (elapsed > _metricsMaxRequestMs) _metricsMaxRequestMs = elapsed;
    if (bytes > 0) _metricsBytes += bytes;
  }

  static Future<T> _trackNetworkCall<T>(
    Future<T> Function() call, {
    int Function(T result)? bytesOf,
  }) async {
    final sw = Stopwatch()..start();
    _metricsBeginNetwork();
    var bytes = 0;
    try {
      final result = await call();
      if (bytesOf != null) bytes = bytesOf(result);
      return result;
    } on SubresourceCancelledException {
      _metricsCancelled++;
      rethrow;
    } catch (_) {
      _metricsFailures++;
      rethrow;
    } finally {
      _metricsEndNetwork(sw, bytes);
    }
  }

  /// Enables the pure-Dart HTTP/2 transport for direct requests: HTTPS uses
  /// TLS ALPN (`h2` with `http/1.1` fallback) and cleartext HTTP uses h2c
  /// prior knowledge only for hosts listed in [http2PriorKnowledgeHosts]
  /// (or origins with a matching cached Alt-Svc `h2` entry). Proxied/SOCKS
  /// requests continue to use their existing transports.
  static bool enableHttp2 = true;

  /// Cleartext origins (`host`, `host:port`, `*.domain`, or `*`) that should
  /// be contacted with h2c prior knowledge when [enableHttp2] is true.
  static final Set<String> http2PriorKnowledgeHosts = <String>{};

  /// Opt-in experimental HTTP/3 (QUIC) routing. When true and
  /// [http3HandshakeProvider] is supplied, direct HTTPS requests for origins
  /// with a live cached `Alt-Svc: h3=...` alternative are sent with
  /// [Http3Client] (real UDP/QUIC) before falling back to HTTP/2/HTTP/1.1 on
  /// failure. Proxied/SOCKS requests and non-HTTPS URLs never use HTTP/3.
  static bool http3Enabled = false;

  /// Handshake provider used for HTTP/3 connections (for example
  /// `Tls13QuicHandshakeProvider` with injected certificate/signature
  /// verifiers). When null, HTTP/3 routing is disabled and requests use the
  /// existing HTTP/2/HTTP/1.1 transports.
  static QuicHandshakeProvider? http3HandshakeProvider;

  /// Optional HTTP/3 route client factory override (tests/custom transports).
  /// Defaults to [defaultHttp3RouteClientFactory] over real UDP QUIC.
  static Http3RouteClientFactory? http3ClientFactory;

  /// Keep-alive pool for successfully established HTTP/3 route clients
  /// (reused across requests to the same connect/origin route). Bounded LRU;
  /// closed via [closeHttpClients] or [clearHttp3ConnectionPool].
  static final Map<String, Http3RouteClient> _http3ClientPool =
      <String, Http3RouteClient>{};
  static const int _maxPooledHttp3Clients = 4;

  /// Alt-Svc h3 cache + failure-backoff route manager used by PageLoader.
  static Http3RouteManager get http3RouteManager => _http3RouteManager;

  /// Proxy configuration override used by tests or callers; when null the
  /// process environment (`HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`/`NO_PROXY`)
  /// is used.
  static ProxyConfig? proxyOverride;

  /// Optional secure DNS (DoH/DoT) configuration override. When null the
  /// environment (`DOH_URL`/`DOT_HOST`, see [SecureDnsConfig]) is consulted by
  /// [resolveDns]/[configuredDnsResolver]. Existing HTTP/HTTP2/HTTP3 request
  /// routing is unchanged unless callers use the resolver hooks.
  static SecureDnsConfig? secureDnsOverride;

  /// Optional custom resolver override used by [resolveDns]. When set it takes
  /// precedence over [secureDnsOverride] and the system resolver.
  static DnsResolver? dnsResolver;

  /// Resolver selected from [dnsResolver], then [secureDnsOverride] (or the
  /// environment secure DNS config), or null for the system default.
  static DnsResolver? get configuredDnsResolver {
    final override = dnsResolver;
    if (override != null) return override;
    final config = secureDnsOverride ?? SecureDnsConfig.fromEnvironment();
    return createSecureDnsResolver(config);
  }

  /// Resolves [host] using the configured resolver hook, falling back to the
  /// system resolver. Pure hook; callers must opt in (HTTP client resolution
  /// still uses Dart's platform resolver by default).
  static Future<List<InternetAddress>> resolveDns(String host) async {
    final override = dnsResolver;
    if (override != null) return override.lookup(host);
    final config = secureDnsOverride ?? SecureDnsConfig.fromEnvironment();
    final resolver = createSecureDnsResolver(config);
    if (resolver == null) return const SystemDnsResolver().lookup(host);
    try {
      return await resolver.lookup(host);
    } finally {
      resolver.close();
    }
  }

  /// Hosts explicitly allowed to present untrusted/self-signed TLS
  /// certificates. Hosts are matched case-insensitively (optional `:port` or
  /// `*.domain` entries are supported). Untrusted certificates are rejected by
  /// default.
  static final Set<String> tlsAllowBadCertHosts = <String>{};

  /// When false, any untrusted TLS certificate is accepted (debug/test escape
  /// hatch). Defaults to strict verification.
  static bool tlsStrict = true;

  /// When true, an HTTPS request whose observed leaf certificate fingerprint
  /// differs from the previously persisted fingerprint for that host is
  /// rejected after the handshake. Defaults to false (observe/warn only, so
  /// normal certificate rotation does not break browsing); the change is
  /// still persisted in [tlsStateStore] and detectable via
  /// [TlsStateStore.checkCertificateChange].
  static bool tlsBlockOnCertChange = false;

  /// Per-request timeout covering connection/headers/body reading.
  static Duration requestTimeout = const Duration(seconds: 30);

  /// Maximum number of redirects followed for a single request.
  static int maxRedirects = RedirectPolicy.defaultMaxRedirects;

  /// Maximum retry attempts for idempotent (GET/HEAD) requests that fail with
  /// a transient network error/timeout or HTTP 502/503/504. POST and other
  /// non-idempotent methods are never retried.
  static int maxRetries = 1;

  /// Maximum response body size accepted for page documents (bytes).
  static int maxDocumentBytes = 25 * 1024 * 1024;

  /// Upload limits for `multipart/form-data` submissions.
  static int maxUploadFiles = 64;
  static int maxUploadFileBytes = 25 * 1024 * 1024;
  static int maxUploadTotalBytes = 64 * 1024 * 1024;
  static int _multipartSequence = 0;

  static String _newMultipartBoundary() {
    _multipartSequence++;
    final random = math.Random.secure();
    final suffix = List.generate(
      8,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return '----RustBrowserBoundary'
        '${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}'
        '$suffix$_multipartSequence';
  }

  static String _multipartQuote(String value) =>
      value.replaceAll('\r', '').replaceAll('\n', '').replaceAll('"', '%22');

  /// Builds a binary `multipart/form-data` body from text [fields] and
  /// file-path [files]. Each field entry is `{name, value}`; each file entry
  /// is `{name, path, filename?, contentType?}`. File bytes are read from disk
  /// so arbitrary binary content crosses the wire untouched.
  static Future<MultipartPayload> buildMultipartBody({
    List<Map<String, String>> fields = const [],
    List<Map<String, String>> files = const [],
  }) async {
    if (files.length > maxUploadFiles) {
      throw HttpException(
        'Too many uploaded files (${files.length} > $maxUploadFiles)',
      );
    }
    final boundary = _newMultipartBoundary();
    final builder = BytesBuilder(copy: false);
    void writeText(String text) => builder.add(utf8.encode(text));

    for (final field in fields) {
      final name = (field['name'] ?? '').trim();
      if (name.isEmpty) continue;
      final value = field['value'] ?? '';
      writeText('--$boundary\r\n');
      writeText(
        'Content-Disposition: form-data; '
        'name="${_multipartQuote(name)}"\r\n\r\n',
      );
      writeText(value);
      writeText('\r\n');
    }

    var totalFileBytes = 0;
    for (final file in files) {
      final name = (file['name'] ?? '').trim();
      if (name.isEmpty) continue;
      final rawPath = (file['path'] ?? '').trim();
      var filename = (file['filename'] ?? '').trim();
      if (filename.isEmpty && rawPath.isNotEmpty) {
        filename = rawPath
            .split(RegExp(r'[\\/]'))
            .lastWhere((part) => part.isNotEmpty, orElse: () => '');
      }
      if (filename.isEmpty) filename = 'upload.bin';
      final partType = (file['contentType'] ?? '').trim().isNotEmpty
          ? file['contentType']!.trim()
          : 'application/octet-stream';

      Uint8List? fileBytes;
      String? missingError;
      if (rawPath.isEmpty) {
        missingError = 'Error: no file selected';
      } else {
        try {
          final f = File(rawPath);
          if (!await f.exists()) {
            missingError = 'Error: file not found: $rawPath';
          } else {
            final length = await f.length();
            if (length > maxUploadFileBytes) {
              throw HttpException(
                'Upload file "$filename" exceeds $maxUploadFileBytes bytes',
              );
            }
            if (totalFileBytes + length > maxUploadTotalBytes) {
              throw HttpException(
                'Upload exceeds total limit of $maxUploadTotalBytes bytes',
              );
            }
            final bytes = await f.readAsBytes();
            if (bytes.length > maxUploadFileBytes ||
                totalFileBytes + bytes.length > maxUploadTotalBytes) {
              throw HttpException(
                'Upload file "$filename" exceeds the configured size limit',
              );
            }
            totalFileBytes += bytes.length;
            fileBytes = bytes;
          }
        } catch (e) {
          if (e is HttpException) rethrow;
          missingError = 'Error: cannot read file $rawPath: $e';
        }
      }

      if (fileBytes == null) {
        // Missing/unreadable local files are reported as a text part instead
        // of failing the whole submission or leaking uninitialized bytes.
        writeText('--$boundary\r\n');
        writeText(
          'Content-Disposition: form-data; '
          'name="${_multipartQuote(name)}"\r\n\r\n',
        );
        writeText(missingError ?? 'Error: file unavailable');
        writeText('\r\n');
        continue;
      }

      writeText('--$boundary\r\n');
      writeText(
        'Content-Disposition: form-data; '
        'name="${_multipartQuote(name)}"; '
        'filename="${_multipartQuote(filename)}"\r\n',
      );
      writeText('Content-Type: $partType\r\n\r\n');
      builder.add(fileBytes);
      writeText('\r\n');
    }
    writeText('--$boundary--\r\n');
    return MultipartPayload(
      bytes: builder.takeBytes(),
      contentType: 'multipart/form-data; boundary=$boundary',
      boundary: boundary,
    );
  }

  /// Overrides the persistent HTTP cache directory (used by tests).
  static String? httpCacheDirOverride;
  static int _tmpFileSeq = 0;

  static String _httpCacheDirPath() {
    final override = httpCacheDirOverride;
    if (override != null && override.isNotEmpty) return override;
    final envDir = Platform.environment['BROWSER_CACHE_DIR'];
    if (envDir != null && envDir.isNotEmpty) return envDir;
    return '${Directory.current.path}/.rust_browser_cache';
  }

  static String _httpCacheKeyHash(String url) {
    // FNV-1a 64-bit as 16 lowercase hex chars.
    final mask = BigInt.parse('ffffffffffffffff', radix: 16);
    final prime = BigInt.parse('100000001b3', radix: 16);
    var hash = BigInt.parse('cbf29ce484222325', radix: 16);
    for (final b in utf8.encode(url)) {
      hash = (hash ^ BigInt.from(b)) & mask;
      hash = (hash * prime) & mask;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  static void clearHttpCache({bool disk = true}) {
    _httpCache.clear();
    _httpCacheBytes = 0;
    if (!disk) return;
    try {
      final dir = Directory(_httpCacheDirPath());
      if (!dir.existsSync()) return;
      const preserved = <String>{
        'tls_state.json',
        'alt_svc.json',
        'alt_svc_h3.json',
      };
      for (final entity in dir.listSync()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isEmpty
            ? entity.path
            : entity.uri.pathSegments.last;
        if (preserved.contains(name)) continue;
        if (name.endsWith('.json') ||
            name.endsWith('.bin') ||
            name.endsWith('.tmp')) {
          try {
            entity.deleteSync();
          } catch (_) {}
        }
      }
    } catch (_) {
      // Best-effort cleanup; ignore filesystem errors.
    }
  }

  static String _http2OriginKey(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    final host = _normalizeTlsHost(uri.host);
    final port = uri.hasPort ? uri.port : (scheme == 'https' ? 443 : 80);
    return '$scheme://$host:$port';
  }

  static void _evictHttp2Connection(String key, {Http2Connection? onlyIf}) {
    final existing = _http2ConnectionPool[key];
    if (existing == null) return;
    if (onlyIf != null && !identical(existing, onlyIf)) return;
    _http2ConnectionPool.remove(key);
    try {
      unawaited(existing.close().catchError((_) {}));
    } catch (_) {}
  }

  static Future<Http2Connection?> _acquireHttp2Connection(
    Uri uri,
    Duration timeout,
  ) async {
    final key = _http2OriginKey(uri);
    if (_http2FallbackOrigins.contains(key)) return null;
    final existing = _http2ConnectionPool[key];
    if (existing != null) {
      if (existing.isConnected && !existing.goAwayReceived) {
        _metricsHttp2Reused++;
        return existing;
      }
      _http2ConnectionPool.remove(key);
      try {
        unawaited(existing.close().catchError((_) {}));
      } catch (_) {}
    }
    final inflight = _http2Connecting[key];
    if (inflight != null) {
      final conn = await inflight;
      if (conn != null && conn.isConnected && !conn.goAwayReceived) {
        _metricsHttp2Reused++;
        return conn;
      }
      return null;
    }
    final generation = _http2PoolGeneration;
    late final Future<Http2Connection?> future;
    future = () async {
      try {
        final conn = await Http2Client.connect(
          uri,
          timeout: timeout,
          onBadCertificate: (certificate, host, port) =>
              _badCertificateCallback(certificate, host, port),
        );
        if (generation != _http2PoolGeneration) {
          try {
            await conn.close();
          } catch (_) {}
          return null;
        }
        _http2ConnectionPool.remove(key);
        _http2ConnectionPool[key] = conn;
        while (_http2ConnectionPool.length > _maxPooledHttp2Connections) {
          final oldestKey = _http2ConnectionPool.keys.first;
          final removed = _http2ConnectionPool.remove(oldestKey);
          if (removed != null) {
            try {
              unawaited(removed.close().catchError((_) {}));
            } catch (_) {}
          }
        }
        _metricsHttp2Connections++;
        return conn;
      } on Http2FallbackException {
        if (generation == _http2PoolGeneration) {
          _http2FallbackOrigins.add(key);
        }
        _metricsHttp2Fallbacks++;
        return null;
      } finally {
        if (identical(_http2Connecting[key], future)) {
          _http2Connecting.remove(key);
        }
      }
    }();
    _http2Connecting[key] = future;
    return future;
  }

  /// Closes and clears all pooled keep-alive [HttpClient], HTTP/2 and HTTP/3
  /// route client instances.
  static void closeHttpClients() {
    _http2PoolGeneration++;
    final h2Connections = _http2ConnectionPool.values.toList(growable: false);
    _http2ConnectionPool.clear();
    _http2Connecting.clear();
    _http2FallbackOrigins.clear();
    for (final conn in h2Connections) {
      try {
        unawaited(conn.close().catchError((_) {}));
      } catch (_) {}
    }
    final clients = _clientPool.values.toList(growable: false);
    _clientPool.clear();
    for (final client in clients) {
      try {
        client.close(force: true);
      } catch (_) {
        // Best-effort cleanup.
      }
    }
    clearHttp3ConnectionPool();
  }

  /// Closes and clears pooled HTTP/3 keep-alive route clients.
  static void clearHttp3ConnectionPool() {
    final clients = _http3ClientPool.values.toList(growable: false);
    _http3ClientPool.clear();
    for (final client in clients) {
      unawaited(client.close().catchError((_) {}));
    }
  }

  static HttpClient _createHttpClient(String userAgent) {
    final proxyConfig = proxyOverride ?? ProxyConfig.fromEnvironment();
    final key = '$userAgent\n${proxyConfig.cacheKey}';
    final existing = _clientPool[key];
    if (existing != null) return existing;
    if (_clientPool.length >= _maxPooledClients) {
      final oldestKey = _clientPool.keys.first;
      final oldest = _clientPool.remove(oldestKey);
      try {
        oldest?.close(force: true);
      } catch (_) {}
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 15)
      ..userAgent = userAgent
      ..autoUncompress = false
      ..findProxy = proxyConfig.findProxy
      ..badCertificateCallback = _badCertificateCallback;
    if (proxyConfig.hasProxy) {
      client.authenticateProxy =
          (String host, int port, String scheme, String? realm) async {
        final creds = proxyConfig.credentialsForProxy(host, port);
        if (creds == null) return false;
        client.addProxyCredentials(
          host,
          port,
          realm ?? '',
          HttpClientBasicCredentials(creds.username, creds.password),
        );
        return true;
      };
    }
    _clientPool[key] = client;
    return client;
  }

  static String _normalizeTlsHost(String host) {
    var value = host.trim().toLowerCase();
    if (value.startsWith('[') && value.endsWith(']')) {
      value = value.substring(1, value.length - 1);
    }
    if (value.endsWith('.')) value = value.substring(0, value.length - 1);
    return value;
  }

  static bool _tlsHostEntryMatches(String rawEntry, String host, int? port) {
    var entry = rawEntry.trim().toLowerCase();
    if (entry.isEmpty) return false;
    if (entry == '*') return true;
    if (entry.contains('://')) {
      final uri = Uri.tryParse(entry);
      if (uri != null && uri.host.isNotEmpty) {
        entry = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
      }
    }
    int? entryPort;
    if (entry.startsWith('[')) {
      final close = entry.indexOf(']');
      if (close < 0) return false;
      final rest = entry.substring(close + 1);
      if (rest.startsWith(':')) {
        entryPort = int.tryParse(rest.substring(1));
      } else if (rest.isNotEmpty) {
        return false;
      }
      entry = entry.substring(0, close + 1);
    } else {
      final colon = entry.lastIndexOf(':');
      if (colon > 0 && ':'.allMatches(entry).length == 1) {
        final parsedPort = int.tryParse(entry.substring(colon + 1));
        if (parsedPort != null) {
          entryPort = parsedPort;
          entry = entry.substring(0, colon);
        }
      }
    }
    entry = _normalizeTlsHost(entry);
    if (entry.isEmpty) return false;
    if (entryPort != null && port != null && entryPort != port) return false;
    if (entry.startsWith('*.')) {
      final suffix = entry.substring(1); // Includes leading dot.
      return host.endsWith(suffix) && host.length > suffix.length;
    }
    return host == entry;
  }

  static bool _isTlsHostAllowed(String host, {int? port}) {
    if (!tlsStrict) return true;
    final normalized = _normalizeTlsHost(host);
    if (normalized.isEmpty) return false;
    for (final entry in tlsAllowBadCertHosts) {
      if (_tlsHostEntryMatches(entry, normalized, port)) return true;
    }
    final env = Platform.environment['BROWSER_ALLOW_BAD_CERT_HOSTS'];
    if (env != null && env.trim().isNotEmpty) {
      for (final entry in env.split(RegExp(r'[,\s]+'))) {
        if (_tlsHostEntryMatches(entry, normalized, port)) return true;
      }
    }
    return false;
  }

  /// Whether an untrusted certificate for [host] is explicitly allowed.
  static bool isTlsHostAllowed(String host, {int? port}) =>
      _isTlsHostAllowed(host, port: port);

  static bool _http2HostEntryMatches(String rawEntry, Uri uri) {
    var entry = rawEntry.trim().toLowerCase();
    if (entry.isEmpty) return false;
    if (entry == '*') return true;
    if (entry.contains('://')) {
      final parsed = Uri.tryParse(entry);
      if (parsed == null || parsed.host.isEmpty) return false;
      entry = parsed.hasPort ? '${parsed.host}:${parsed.port}' : parsed.host;
    }
    int? entryPort;
    if (entry.startsWith('[')) {
      final close = entry.indexOf(']');
      if (close < 0) return false;
      final rest = entry.substring(close + 1);
      if (rest.startsWith(':')) {
        entryPort = int.tryParse(rest.substring(1));
        if (entryPort == null) return false;
      } else if (rest.isNotEmpty) {
        return false;
      }
      entry = entry.substring(0, close + 1);
    } else {
      final colon = entry.lastIndexOf(':');
      if (colon > 0 && ':'.allMatches(entry).length == 1) {
        final parsedPort = int.tryParse(entry.substring(colon + 1));
        if (parsedPort != null) {
          entryPort = parsedPort;
          entry = entry.substring(0, colon);
        }
      }
    }
    entry = _normalizeTlsHost(entry);
    if (entry.isEmpty) return false;
    final host = _normalizeTlsHost(uri.host);
    if (host.isEmpty) return false;
    if (entryPort != null && proxyEffectivePort(uri) != entryPort) {
      return false;
    }
    if (entry.startsWith('*.')) {
      final suffix = entry.substring(1);
      return host.endsWith(suffix) && host.length > suffix.length;
    }
    return host == entry;
  }

  static bool _shouldUseH2c(Uri uri) {
    if (uri.scheme.toLowerCase() != 'http') return false;
    for (final entry in http2PriorKnowledgeHosts) {
      if (_http2HostEntryMatches(entry, uri)) return true;
    }
    // A cached Alt-Svc h2 alternative for the exact same cleartext authority
    // can also select h2c prior knowledge.
    final port = proxyEffectivePort(uri);
    final host = _normalizeTlsHost(uri.host);
    for (final entry in _altSvcCache.entriesFor(uri.toString())) {
      final protocol = entry.protocol.toLowerCase();
      if ((protocol == 'h2' || protocol.startsWith('h2-')) &&
          _normalizeTlsHost(entry.host) == host &&
          entry.port == port) {
        return true;
      }
    }
    return false;
  }

  static bool _shouldUseHttp2(Uri uri, ProxyConfig proxyConfig) {
    if (!enableHttp2) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return false;
    if (!proxyConfig.isDirectFor(uri)) return false;
    if (scheme == 'http') return _shouldUseH2c(uri);
    return true;
  }

  /// Computes the HTTP/3 Alt-Svc routing decision for [uri] using the current
  /// proxy configuration, opt-in flag and handshake provider availability.
  static Http3RouteDecision http3RouteDecisionFor(Uri uri) {
    final proxyConfig = proxyOverride ?? ProxyConfig.fromEnvironment();
    return _http3RouteManager.decide(
      uri,
      enabled: http3Enabled,
      direct: proxyConfig.isDirectFor(uri),
      hasHandshakeProvider: http3HandshakeProvider != null,
    );
  }

  static bool _badCertificateCallback(
    X509Certificate cert,
    String host,
    int port,
  ) {
    final allowed = _isTlsHostAllowed(host, port: port);
    TlsCertStatus status;
    try {
      status = _tlsStateStore.recordTlsConnectionSync(
        host,
        cert,
        port: port,
        allowBadCert: allowed,
      );
    } catch (_) {
      status = TlsCertStatus.newCert;
    }
    if (tlsBlockOnCertChange && status == TlsCertStatus.changed) {
      _dbg('TLS: certificate fingerprint changed unexpectedly for $host:$port');
      _tlsStateStore.recordTlsErrorSync(
        host,
        'certificate fingerprint changed unexpectedly',
        port: port,
      );
      return false;
    }
    if (allowed) {
      _dbg('TLS: allowing untrusted certificate for $host:$port');
      return true;
    }
    _dbg('TLS: rejecting untrusted certificate for $host:$port');
    _tlsStateStore.recordTlsErrorSync(
      host,
      'untrusted certificate rejected',
      port: port,
    );
    return false;
  }

  static void _clearActiveDocumentSecurity() {
    _activeCoop = CoopPolicy.unsafeNone;
    _activeCoep = CoepPolicy.unsafeNone;
    _activeCorp = null;
    _activeReferrerPolicy = null;
    _activePermissionsPolicy =
        const PermissionsPolicy(<String, PermissionsPolicyFeature>{});
    _activeDocumentHeaders = const {};
  }

  /// Clears the active document security context, Safe Browsing overrides and
  /// the HSTS store (including its persisted JSON file).
  static void clearSecurityState() {
    _activeCsp = null;
    _activeImportMap = const _ParsedImportMap();
    _activePageUrl = null;
    _activePagePartitionKey = null;
    _clearActiveDocumentSecurity();
    blockedHosts.clear();
    urlBlocklist.clear();
    lastDownloadScan = null;
    scanDownloads = false;
    onDownloadScan = null;
    enableSafeBrowsing = true;
    enablePhishingHeuristics = true;
    _hstsStore.clear();
  }

  static String? _headerValueCI(Map<String, String> headers, String name) {
    final lower = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == lower) return entry.value;
    }
    return null;
  }

  static void _activateDocumentSecurityHeaders(Map<String, String> headers) {
    final copied = Map<String, String>.unmodifiable({...headers});
    _activeDocumentHeaders = copied;
    _activeCoop = coopPolicyFromHeaders(copied);
    _activeCoep = coepPolicyFromHeaders(copied);
    _activeCorp = corpPolicyFromHeaders(copied);
    _activeReferrerPolicy = referrerPolicyFromHeaders(copied);
    _activePermissionsPolicy = PermissionsPolicy.parse(
      _headerValueCI(copied, 'permissions-policy'),
    );
  }

  static bool get activeCrossOriginIsolated =>
      isCrossOriginIsolated(_activeDocumentHeaders);
  static CoopPolicy get activeCoopPolicy => _activeCoop;
  static CoepPolicy get activeCoepPolicy => _activeCoep;
  static CorpPolicy? get activeCorpPolicy => _activeCorp;
  static ReferrerPolicy? get activeReferrerPolicy => _activeReferrerPolicy;
  static PermissionsPolicy get activePermissionsPolicy =>
      _activePermissionsPolicy;
  static Map<String, String> get activeDocumentHeaders =>
      _activeDocumentHeaders;

  static bool activeFrameAncestorsAllows(String ancestorUrl) {
    final page = _activePageUrl;
    if (page == null || page.isEmpty) return true;
    return frameAncestorsAllows(_activeDocumentHeaders, ancestorUrl, page);
  }

  static bool activePermissionsPolicyAllows(String feature, String origin) =>
      _activePermissionsPolicy.allows(
        feature,
        origin,
        selfOrigin: _activePageUrl,
      );

  /// Active parsed CSP policy, if the current document has one.
  static CspPolicy? get activeCspPolicy => _activeCsp?.policy;

  /// Whether the active CSP `form-action` allows submitting to [url].
  static bool activeFormActionAllows(String url) {
    final csp = _activeCsp;
    if (csp == null) return true;
    return csp.allowsFormAction(
      url,
      documentUri: _activePageUrl == null ? null : Uri.tryParse(_activePageUrl!),
    );
  }

  /// Whether the active CSP `base-uri` allows [url].
  static bool activeBaseUriAllows(String url) {
    final csp = _activeCsp;
    if (csp == null) return true;
    return csp.allowsBaseUri(
      url,
      documentUri: _activePageUrl == null ? null : Uri.tryParse(_activePageUrl!),
    );
  }

  static Map<String, String> _withReferrerPolicy(
    Map<String, String> headers,
    String? pageUrl,
    String targetUrl,
  ) {
    final policy = _activeReferrerPolicy;
    if (policy == null || pageUrl == null || pageUrl.isEmpty) return headers;
    final computed = referrerHeaderFor(policy, pageUrl, targetUrl);
    final out = <String, String>{...headers};
    out.removeWhere((k, _) => k.toLowerCase() == 'referer');
    if (computed != null && computed.isNotEmpty) {
      out['Referer'] = computed;
    }
    return out;
  }

  static void _enforceSafeBrowsing(String url) {
    if (!enableSafeBrowsing) return;
    final verdict = evaluateSafeBrowsingUrl(
      url,
      blockedHosts: blockedHosts,
      urlBlocklist: urlBlocklist,
      enableHeuristics: enablePhishingHeuristics,
    );
    if (!verdict.allowed) {
      _dbg('Safe Browsing blocked $url: ${verdict.reason}');
      throw _NonRetryableHttpException(
        'Blocked by Safe Browsing: ${verdict.reason}',
        uri: Uri.tryParse(url),
      );
    }
  }

  static String? _responsePolicyBlockReason(
    Uri resourceUri,
    Map<String, String> responseHeaders, {
    required String? pageUrl,
    bool isTopLevel = false,
  }) {
    if (isTopLevel) return null;
    if (pageUrl == null || pageUrl.isEmpty) return null;
    final pageOrigin = originOfUrl(pageUrl);
    final resourceOrigin = originOfUrl(resourceUri.toString());
    if (pageOrigin == null ||
        pageOrigin.isEmpty ||
        resourceOrigin == null ||
        resourceOrigin.isEmpty) {
      return null;
    }
    if (pageOrigin == resourceOrigin) return null;
    final corpPolicy = corpPolicyFromHeaders(responseHeaders);
    if (corpPolicy != null &&
        !corpAllows(responseHeaders, pageOrigin, resourceOrigin)) {
      return 'CORP (Cross-Origin-Resource-Policy: ${corpPolicy.value}) blocked cross-origin resource';
    }
    if (_activeCoep == CoepPolicy.requireCorp) {
      final corpAllowsResource = corpPolicy == CorpPolicy.crossOrigin ||
          (corpPolicy != null &&
              corpAllows(responseHeaders, pageOrigin, resourceOrigin));
      if (!corpAllowsResource &&
          !corsAllows(responseHeaders, resourceOrigin, pageOrigin)) {
        return 'COEP (Cross-Origin-Embedder-Policy: require-corp) blocked cross-origin resource without CORP cross-origin or CORS';
      }
    }
    return null;
  }

  /// Sanitizes untrusted/error/extension-generated HTML.
  static String sanitizeUntrustedHtml(String html, {bool allowForms = false}) =>
      sanitizeHtml(html, allowForms: allowForms);

  static String _downloadFilenameForUri(Uri uri) {
    for (var i = uri.pathSegments.length - 1; i >= 0; i--) {
      final segment = uri.pathSegments[i].trim();
      if (segment.isNotEmpty && segment != '/') return segment;
    }
    return 'download.bin';
  }

  /// Sets the active top-level page context used for cookie SameSite/CHIPS
  /// partitioning. Passing null (or an empty URL) clears the page context.
  static void setActivePageContext(String? url, {String? partitionKey}) {
    if (url == null || url.trim().isEmpty) {
      _activePageUrl = null;
      _activePagePartitionKey = null;
      return;
    }
    final normalized = url.trim();
    _activePageUrl = normalized;
    final explicit = partitionKey?.trim();
    if (explicit != null && explicit.isNotEmpty) {
      _activePagePartitionKey = explicit;
    } else {
      final parsed = Uri.tryParse(normalized);
      _activePagePartitionKey = parsed == null ? null : _siteKeyForUri(parsed);
    }
  }

  static String? get activePageUrlForTest => _activePageUrl;
  static String? get activePagePartitionKeyForTest => _activePagePartitionKey;

  static String? _siteKeyForUri(Uri uri) {
    final host = _normalizeCookieHost(uri.host);
    if (host.isEmpty) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme.isEmpty) return null;
    return '$scheme://${_registrableDomain(host)}';
  }

  static String _normalizeCookieHost(String host) {
    var value = host.trim().toLowerCase();
    if (value.startsWith('[') && value.endsWith(']')) {
      value = value.substring(1, value.length - 1);
    }
    if (value.endsWith('.')) value = value.substring(0, value.length - 1);
    return value;
  }

  static bool _isIpOrLocalhost(String host) {
    if (host == 'localhost') return true;
    return InternetAddress.tryParse(host) != null;
  }

  static String _registrableDomain(String host) {
    if (_isIpOrLocalhost(host)) return host;
    final labels = host.split('.').where((l) => l.isNotEmpty).toList();
    if (labels.length <= 2) return host;
    return '${labels[labels.length - 2]}.${labels[labels.length - 1]}';
  }

  /// Approximate schemeful same-site comparison between the active page URL
  /// and [requestUri] using an eTLD+1 last-two-labels heuristic (exact host
  /// for localhost/IP literals).
  static bool _isSameSiteForCookies(Uri pageUri, Uri requestUri) {
    final pageScheme = pageUri.scheme.toLowerCase();
    final reqScheme = requestUri.scheme.toLowerCase();
    if (pageScheme != reqScheme) return false;
    final pageHost = _normalizeCookieHost(pageUri.host);
    final reqHost = _normalizeCookieHost(requestUri.host);
    if (pageHost.isEmpty || reqHost.isEmpty) return true;
    if (_isIpOrLocalhost(pageHost) || _isIpOrLocalhost(reqHost)) {
      return pageHost == reqHost;
    }
    return _registrableDomain(pageHost) == _registrableDomain(reqHost);
  }

  static String _cookieHeaderForRequest(
    BrowserEngine? engine,
    Uri uri, {
    required bool topLevel,
    String? pageUrlOverride,
  }) {
    if (engine == null) return '';
    var site = 'same-site';
    final pageUrl = (pageUrlOverride != null && pageUrlOverride.isNotEmpty)
        ? pageUrlOverride
        : _activePageUrl;
    if (pageUrl != null && pageUrl.isNotEmpty) {
      final pageUri = Uri.tryParse(pageUrl);
      if (pageUri != null && !_isSameSiteForCookies(pageUri, uri)) {
        site = 'cross-site';
      }
    }
    final partitionKey = _activePagePartitionKey;
    if (partitionKey != null && partitionKey.isNotEmpty) {
      return engine.cookieHeaderPartitioned(
        uri.toString(),
        site: site,
        topLevel: topLevel,
        partitionKey: partitionKey,
      );
    }
    return engine.cookieHeaderCtx(
      uri.toString(),
      site: site,
      topLevel: topLevel,
    );
  }

  static Duration _retryBackoff(int attempt) {
    // attempt is 1-based: 150ms, 400ms, then exponential growth capped.
    if (attempt <= 1) return const Duration(milliseconds: 150);
    if (attempt == 2) return const Duration(milliseconds: 400);
    final ms = 400 * (1 << (attempt - 2));
    return Duration(milliseconds: ms > 2000 ? 2000 : ms);
  }

  static bool _isRetryableStatus(int status) =>
      status == 502 || status == 503 || status == 504;

  /// Persistent HSTS store used by this loader.
  static PersistentHstsStore get hstsStore => _hstsStore;

  /// Replaces the HSTS store (injectable directory/file for tests and tools).
  static void setHstsStore(PersistentHstsStore store) {
    _hstsStore = store;
  }

  /// Reloads the HSTS store from its configured JSON file.
  static void reloadHstsStore() => _hstsStore.reload();

  /// Records an HSTS policy for [host] (used by HTTPS responses and tests).
  static void recordHstsHeader(String host, String? header) {
    _hstsStore.recordFromHeader(host, header);
  }

  static bool isHstsHostKnown(String host) => _hstsStore.isKnownHost(host);

  static String hstsUpgradeUrl(String url) => _hstsStore.upgradeUrl(url);

  /// Shared disk-persisted TLS certificate observation store.
  static TlsStateStore get tlsStateStore => _tlsStateStore;

  /// Persisted TLS metadata for [host], if any.
  static TlsCertRecord? tlsStateFor(String host) =>
      _tlsStateStore.recordFor(host);

  /// Clears in-memory and persisted TLS certificate metadata.
  static Future<void> clearTlsState() => _tlsStateStore.clearTlsState();

  /// Cached `Alt-Svc` alternatives advertised for [origin] (origin URL or
  /// scheme://host[:port]).
  static List<AltSvcEntry> altSvcFor(Object origin) =>
      _altSvcCache.entriesFor(origin.toString());

  /// Preferred cached `Alt-Svc` alternative for [origin].
  static AltSvcEntry? preferredAltSvcFor(Object origin) =>
      _altSvcCache.preferredFor(origin.toString());

  /// Clears cached `Alt-Svc` metadata (memory and disk), including h3 routes
  /// and failure backoff marks used by PageLoader HTTP/3 routing.
  static Future<void> clearAltSvcCache() {
    _http3RouteManager.clearSync();
    return _altSvcCache.clearAltSvcCache();
  }

  static bool _isSubresourceBlocked(
    _PageCsp? csp,
    String url,
    String kind,
    Uri documentUri,
    String pageUrl, {
    String? nonce,
    String? integrity,
    bool initiatorTrusted = false,
    bool parserInserted = true,
  }) {
    if (csp != null &&
        !csp.allows(
          url,
          kind,
          documentUri: documentUri,
          nonce: nonce,
          integrity: integrity,
          initiatorTrusted: initiatorTrusted,
          parserInserted: parserInserted,
        )) {
      _dbg('CSP blocked $kind $url');
      return true;
    }
    if (isMixedContentBlocked(pageUrl, url)) {
      _dbg('mixed-content blocked $kind $url');
      return true;
    }
    return false;
  }

  static void _dbg(String message) {
    if (Platform.environment['BROWSER_DEBUG'] == '1') {
      stderr.writeln('[PageLoader] $message');
    }
  }

  static String? _webStorageDirOverride() {
    final own = WebStoragePersistence.cacheDirOverride;
    if (own != null && own.isNotEmpty) return own;
    final loaderOverride = httpCacheDirOverride;
    if (loaderOverride != null && loaderOverride.isNotEmpty) {
      return loaderOverride;
    }
    return null;
  }

  /// Restores the persisted IndexedDB/Cache snapshot into [engine] once.
  ///
  /// Subsequent calls for the same engine reuse the in-flight/completed
  /// future so a page fetch never races the realm hydration. Errors are
  /// swallowed so persistence problems cannot break navigation.
  static Future<void> restoreWebStorage(
    BrowserEngine engine, {
    String? dir,
    bool force = false,
  }) {
    if (!engine.isOpen || !engine.supportsWebStorage) {
      return Future<void>.value();
    }
    if (!force) {
      final existing = _webStorageRestore[engine];
      if (existing != null) return existing;
    }
    final future = () async {
      try {
        await WebStoragePersistence.restore(
          engine,
          dir: dir ?? _webStorageDirOverride(),
        );
      } catch (_) {}
    }();
    if (!force) _webStorageRestore[engine] = future;
    return future;
  }

  /// Writes the current engine snapshot immediately, canceling pending saves.
  static Future<void> flushWebStorage(BrowserEngine engine) async {
    if (!engine.isOpen) {
      WebStoragePersistence.cancelPending(engine);
      return;
    }
    try {
      await WebStoragePersistence.flush(
        engine,
        dir: _webStorageDirOverride(),
      );
    } catch (_) {}
  }

  /// Explicitly persists [engine]'s current IndexedDB/Cache snapshot.
  static Future<void> saveWebStorage(BrowserEngine engine) async {
    if (!engine.isOpen) return;
    try {
      await WebStoragePersistence.save(
        engine,
        dir: _webStorageDirOverride(),
      );
    } catch (_) {}
  }

  static Future<void> _scheduleWebStorageSave(BrowserEngine engine) async {
    if (!engine.isOpen) return;
    try {
      await WebStoragePersistence.scheduleSave(
        engine,
        dir: _webStorageDirOverride(),
      );
    } catch (_) {}
  }

  static bool _isServiceWorkerScriptUrl(String url) {
    try {
      final path = Uri.parse(url).path.toLowerCase();
      return path == '/sw.js' ||
          path.endsWith('/sw.js') ||
          path == '/service-worker.js' ||
          path.endsWith('/service-worker.js');
    } catch (_) {
      return false;
    }
  }

  static String _swModeForKind(String kind, String url, String? pageUrl) {
    final lower = kind.toLowerCase();
    if (lower == 'image' ||
        lower == 'font' ||
        lower == 'media' ||
        lower == 'video' ||
        lower == 'audio') {
      return 'no-cors';
    }
    final pageOrigin = originOfUrl(pageUrl);
    final requestOrigin = originOfUrl(url);
    if (pageOrigin != null &&
        pageOrigin.isNotEmpty &&
        requestOrigin != null &&
        requestOrigin == pageOrigin) {
      return 'same-origin';
    }
    return 'cors';
  }

  static SwInterceptResult? _interceptWithServiceWorker(
    BrowserEngine engine,
    String url, {
    String method = 'GET',
    String mode = 'navigate',
  }) {
    if (!engine.supportsServiceWorker) return null;
    if (_isServiceWorkerScriptUrl(url)) return null;
    if (_swInterceptDepth > 0) return null;
    _swInterceptDepth++;
    try {
      return engine.swIntercept(url, method: method, mode: mode);
    } catch (_) {
      return null;
    } finally {
      _swInterceptDepth--;
    }
  }

  static _FetchMeta _swResponseMeta(SwInterceptResult result) {
    final headers = Map<String, String>.from(result.headers);
    final charset = _charsetFromContentTypeHeader(headers['content-type']);
    return _FetchMeta(
      statusCode: result.status,
      charset: charset,
      headers: headers,
    );
  }

  static Uri _swResponseUri(Uri requested, SwInterceptResult result) {
    final raw = result.url.trim();
    if (raw.isEmpty) return requested;
    try {
      final parsed = Uri.parse(raw);
      if ((parsed.scheme == 'http' || parsed.scheme == 'https') &&
          parsed.host.isNotEmpty) {
        return parsed;
      }
    } catch (_) {}
    return requested;
  }

  static LoadedPage _syntheticDocumentPage(
    BrowserEngine engine,
    Uri requestedUri,
    SwInterceptResult result,
  ) {
    final finalUri = _swResponseUri(requestedUri, result);
    final headers = Map<String, String>.from(result.headers);
    final status = result.status;
    final bytes = result.bodyBytes;
    final charset = _charsetFromContentTypeHeader(headers['content-type']) ??
        _sniffHtmlCharset(bytes);
    var html = _decodeTextBytes(bytes, charset);
    if (status >= 400 && html.trim().isEmpty) {
      throw HttpException('HTTP $status for $requestedUri', uri: requestedUri);
    }
    if (status >= 400) {
      html = sanitizeHtml(html);
    }
    setActivePageContext(finalUri.toString());
    _activateDocumentSecurityHeaders(headers);
    var baseUri = finalUri;
    final baseHref = _findBaseHref(html);
    if (baseHref.isNotEmpty) {
      try {
        baseUri = finalUri.resolve(baseHref);
      } catch (_) {}
    }
    html = _normalizeLazyImages(html);
    final csp = _PageCsp.parse(
      header: headers['content-security-policy'],
      html: html,
      documentUri: finalUri,
    );
    final importMap = _parseImportMapData(html, baseUri);
    _activeImportMap = importMap;
    _wireImportMap(engine, importMap);
    final title = _extractTitleText(html);
    _activeCsp = csp;
    setActivePageContext(finalUri.toString());
    _dbg('service worker synthetic document status=$status -> $finalUri');
    return LoadedPage(
      finalUrl: finalUri.toString(),
      html: html,
      css: '',
      title: title.isEmpty ? finalUri.host : title,
      baseUrl: baseUri.toString(),
      statusCode: status,
      modules: const {},
    );
  }

  static String _resolveImportMapAddress(String value, Uri baseUri) {
    final trimmed = value.trim();
    if (trimmed.startsWith('/') ||
        trimmed.startsWith('./') ||
        trimmed.startsWith('../') ||
        trimmed.startsWith('//')) {
      try {
        return baseUri.resolve(trimmed).toString();
      } catch (_) {
        return trimmed;
      }
    }
    return trimmed;
  }

  static Map<String, String> _parseImportMapImports(
    dynamic raw,
    Uri baseUri,
  ) {
    final out = <String, String>{};
    if (raw is! Map) return out;
    raw.forEach((k, v) {
      if (k is! String || v is! String) return;
      final key = k.trim();
      final value = v.trim();
      if (key.isEmpty || value.isEmpty) return;
      out[key] = _resolveImportMapAddress(value, baseUri);
    });
    return out;
  }

  static _ParsedImportMap _parseImportMapData(String html, Uri baseUri) {
    // Multiple `<script type="importmap">` elements are merged in document
    // order (first definition wins for duplicate keys). Invalid maps are
    // ignored without discarding valid maps.
    final imports = <String, String>{};
    final scopes = <String, Map<String, String>>{};
    final integrity = <String, String>{};
    for (final script in _scanScriptTags(html)) {
      final rawType = script.attrs['type']?.trim().toLowerCase() ?? '';
      if (rawType != 'importmap') continue;
      try {
        final decoded = jsonDecode(script.content);
        if (decoded is! Map) continue;
        final parsedImports =
            _parseImportMapImports(decoded['imports'], baseUri);
        for (final entry in parsedImports.entries) {
          imports.putIfAbsent(entry.key, () => entry.value);
        }
        final rawScopes = decoded['scopes'];
        if (rawScopes is Map) {
          rawScopes.forEach((scopeKey, scopeValue) {
            if (scopeKey is! String || scopeValue is! Map) return;
            final key = _resolveImportMapAddress(scopeKey, baseUri);
            if (key.isEmpty) return;
            final scopeImports =
                _parseImportMapImports(scopeValue['imports'], baseUri);
            if (scopeImports.isEmpty) return;
            final target = scopes.putIfAbsent(key, () => <String, String>{});
            for (final entry in scopeImports.entries) {
              target.putIfAbsent(entry.key, () => entry.value);
            }
          });
        }
        final parsedIntegrity =
            normalizeIntegrityMetadata(decoded['integrity'], baseUri: baseUri);
        for (final entry in parsedIntegrity.entries) {
          integrity.putIfAbsent(entry.key, () => entry.value);
        }
      } catch (_) {
        // Skip malformed import map and continue with the remaining maps.
      }
    }
    if (imports.isEmpty && scopes.isEmpty && integrity.isEmpty) {
      return const _ParsedImportMap();
    }
    return _ParsedImportMap(
      imports: Map<String, String>.unmodifiable(imports),
      scopes: Map<String, Map<String, String>>.unmodifiable({
        for (final entry in scopes.entries)
          entry.key: Map<String, String>.unmodifiable(entry.value),
      }),
      integrity: Map<String, String>.unmodifiable(integrity),
    );
  }

  static Map<String, String> _parseImportMap(String html, Uri baseUri) =>
      _parseImportMapData(html, baseUri).imports;

  static Uri _coerceBaseUri(Object baseUri) =>
      baseUri is Uri ? baseUri : Uri.parse(baseUri.toString());

  /// Public helper exposing parsed import-map `imports` (addresses resolved
  /// against [baseUri]).
  static Map<String, String> parseImportMap(String html, Object baseUri) =>
      _parseImportMap(html, _coerceBaseUri(baseUri));

  /// Public helper exposing the full JSON-ready import map document
  /// (`{imports: {...}, scopes: {...}, integrity?: {...}}`) with URLs resolved
  /// against [baseUri].
  static Map<String, dynamic> parseImportMapDocument(
    String html,
    Object baseUri,
  ) =>
      _parseImportMapData(html, _coerceBaseUri(baseUri)).toJson();

  /// Public helper exposing the parsed import-map `integrity` object as
  /// resolved module URL -> SRI metadata string.
  static Map<String, String> parseImportMapIntegrity(
    String html,
    Object baseUri,
  ) =>
      _parseImportMapData(html, _coerceBaseUri(baseUri)).integrity;

  /// The import map most recently parsed from a fetched/loaded document.
  static Map<String, dynamic> get activeImportMapDocumentForTest =>
      _activeImportMap.toJson();

  static void _wireImportMap(BrowserEngine engine, _ParsedImportMap importMap) {
    try {
      if (importMap.isEmpty) {
        engine.clearImportMap();
      } else {
        engine.setImportMap(jsonEncode(importMap.toJson()));
      }
    } catch (_) {}
  }

  static String? _resolveModuleSpecifier(
      String specRaw, Uri baseUri, _ParsedImportMap importMap) {
    return importMap.resolve(specRaw, baseUri);
  }

  static Uri _normalizeModuleFetchUri(Uri uri) {
    final frag = uri.fragment;
    if (frag.isNotEmpty && !frag.startsWith('rb-inline-module-')) {
      return uri.removeFragment();
    }
    return uri;
  }

  static Future<void> _fetchModuleGraph(
    HttpClient client,
    BrowserEngine? engine,
    Uri moduleUri,
    Map<String, String> headers,
    Map<String, String> modules,
    Set<String> seen,
    _ParsedImportMap importMap,
    int depth, {
    _PageCsp? csp,
    required Uri documentUri,
    required String pageUrl,
    String? integrityOverride,
    String? nonce,
    bool initiatorTrusted = false,
    bool parserInserted = false,
    Map<String, String>? failures,
    SubresourceScheduler? scheduler,
    SubresourceCancelToken? cancelToken,
  }) async {
    if (depth > 8) return;
    final effectiveUri = _normalizeModuleFetchUri(moduleUri);
    final key = effectiveUri.toString();
    if (seen.contains(key)) return;
    seen.add(key);
    final loader = _ModuleGraphLoader(
      client: client,
      engine: engine,
      headers: headers,
      importMap: importMap,
      csp: csp,
      documentUri: documentUri,
      pageUrl: pageUrl,
      scheduler: scheduler,
      cancelToken: cancelToken,
    );
    final result = await loader.fetchRoot(_ModuleRootSpec(
      uri: effectiveUri,
      integrityOverride: integrityOverride,
      nonce: nonce,
      initiatorTrusted: initiatorTrusted,
      parserInserted: parserInserted,
      depth: depth,
    ));
    for (final entry in result.entries) {
      if (seen.add(entry.key) || !modules.containsKey(entry.key)) {
        modules.putIfAbsent(entry.key, () => entry.value);
      }
    }
    for (final entry in loader.failures.entries) {
      seen.add(entry.key);
      failures?[entry.key] = entry.value;
    }
  }

  /// Fetches a module-worker script graph (main module + static/dynamic string
  /// imports) through the same network pipeline used for page modules.
  ///
  /// The most recently fetched document's import map (including `integrity`
  /// metadata) and CSP/document context are applied. When [engine] is supplied
  /// cookies, extension block rules and Service Worker interception are honored;
  /// without an engine the proxy/SOCKS, HTTP cache, CSP and integrity checks
  /// still run.
  static Future<Map<String, String>> fetchModuleGraphForWorker(
    String url, {
    BrowserEngine? engine,
    String? pageUrl,
    Map<String, String> headers = const {},
    Map<String, String>? integrity,
    String? nonce,
    bool initiatorTrusted = false,
    SubresourceScheduler? scheduler,
    SubresourceCancelToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    final effectivePageUrl = (pageUrl != null && pageUrl.isNotEmpty)
        ? pageUrl
        : (_activePageUrl ?? url);
    Uri moduleUri;
    try {
      moduleUri = Uri.parse(url);
    } catch (_) {
      return const {};
    }
    if (!moduleUri.hasScheme && effectivePageUrl.isNotEmpty) {
      try {
        moduleUri = Uri.parse(effectivePageUrl).resolveUri(moduleUri);
      } catch (_) {
        return const {};
      }
    }
    if (moduleUri.scheme != 'http' && moduleUri.scheme != 'https') {
      return const {};
    }
    final importMap = integrity == null
        ? _activeImportMap
        : _ParsedImportMap(
            imports: _activeImportMap.imports,
            scopes: _activeImportMap.scopes,
            integrity: Map<String, String>.unmodifiable({
              ..._activeImportMap.integrity,
              ...integrity,
            }),
          );
    final userAgent =
        headers['User-Agent'] ?? headers['user-agent'] ?? kBrowserUserAgent;
    final client = _createHttpClient(userAgent);
    final modules = <String, String>{};
    final seen = <String>{};
    final docUri = Uri.tryParse(effectivePageUrl) ?? moduleUri;
    final effectiveScheduler = scheduler ?? _newSubresourceScheduler(cancelToken);
    try {
      await _fetchModuleGraph(
        client,
        engine,
        moduleUri,
        headers,
        modules,
        seen,
        importMap,
        0,
        csp: _activeCsp,
        documentUri: docUri,
        pageUrl: effectivePageUrl,
        nonce: nonce,
        initiatorTrusted: initiatorTrusted,
        parserInserted: false,
        scheduler: effectiveScheduler,
        cancelToken: cancelToken,
      );
    } on SubresourceCancelledException {
      rethrow;
    } catch (_) {
      // Best-effort: callers receive whatever part of the graph was fetched.
    } finally {
      _noteSchedulerStats(effectiveScheduler);
    }
    return modules;
  }

  /// Fetches a dynamically loaded asset (classic script or ES module) through
  /// the page's normal network pipeline (cookies, UA, Referer, extension block
  /// rules, CSP/mixed-content policy, HTTP cache, proxy/SOCKS and Service
  /// Worker interception).
  ///
  /// Returns a record with the resolved `url`, decoded `source` and `error`
  /// (`null` on success). Failures never throw. For `module: true` the full
  /// static/dynamic import graph is fetched using the active import map; when
  /// [engine] is supplied every fetched module (including the entry module) is
  /// registered via `engine.addModule` so a subsequent
  /// `window.__rb_importModule(url)` can resolve its dependencies.
  static Future<({String url, String source, String? error})> fetchDynamicAsset(
    Uri url, {
    bool module = false,
    String? integrity = null,
    Uri? documentUri,
    BrowserEngine? engine,
    String? nonce,
    bool initiatorTrusted = false,
    SubresourceScheduler? scheduler,
    SubresourceCancelToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    final effectiveScheduler = scheduler ?? _newSubresourceScheduler(cancelToken);
    final originalUrl = url.toString();
    Uri resolved;
    try {
      if (url.hasScheme) {
        resolved = url;
      } else {
        final base = documentUri ??
            ((_activePageUrl != null && _activePageUrl!.isNotEmpty)
                ? Uri.tryParse(_activePageUrl!)
                : null);
        if (base == null) {
          return (
            url: originalUrl,
            source: '',
            error: 'relative URL without a document base',
          );
        }
        resolved = base.resolveUri(url);
      }
    } catch (e) {
      return (url: originalUrl, source: '', error: 'invalid URL: $e');
    }
    final scheme = resolved.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return (
        url: resolved.toString(),
        source: '',
        error: 'unsupported URL scheme: $scheme',
      );
    }
    final fetchUri = resolved.removeFragment();
    final resourceUrl = fetchUri.toString();
    final effectivePageUrl = documentUri?.toString() ??
        ((_activePageUrl != null && _activePageUrl!.isNotEmpty)
            ? _activePageUrl!
            : resourceUrl);
    final docUri = Uri.tryParse(effectivePageUrl) ?? fetchUri;
    try {
      if (engine != null &&
          (engine.shouldBlock(resourceUrl, 'script') ||
              (module && engine.shouldBlock(resourceUrl, 'module')))) {
        return (
          url: resolved.toString(),
          source: '',
          error: 'blocked by extension rule',
        );
      }
      final csp = _activeCsp;
      if (csp != null &&
          !csp.allows(
            resourceUrl,
            module ? 'module' : 'script',
            documentUri: docUri,
            nonce: nonce,
            integrity: integrity,
            initiatorTrusted: initiatorTrusted,
            parserInserted: false,
          )) {
        return (
          url: resolved.toString(),
          source: '',
          error: 'blocked by CSP',
        );
      }
      if (isMixedContentBlocked(effectivePageUrl, resourceUrl)) {
        return (
          url: resolved.toString(),
          source: '',
          error: 'blocked by mixed content',
        );
      }
      if (engine != null) {
        await restoreWebStorage(engine);
        await _scheduleWebStorageSave(engine);
      }
      final merged = <String, String>{};
      if (!merged.keys.any((k) => k.toLowerCase() == 'user-agent')) {
        merged['User-Agent'] = kBrowserUserAgent;
      }
      if (!merged.keys.any((k) => k.toLowerCase() == 'referer') &&
          effectivePageUrl.isNotEmpty) {
        merged['Referer'] = effectivePageUrl.split('#').first;
      }
      final effectiveHeaders =
          _withReferrerPolicy(merged, effectivePageUrl, resourceUrl);
      final userAgent = effectiveHeaders['User-Agent'] ??
          effectiveHeaders['user-agent'] ??
          kBrowserUserAgent;
      final client = _createHttpClient(userAgent);
      if (module) {
        final modules = <String, String>{};
        final seen = <String>{};
        final failures = <String, String>{};
        await _fetchModuleGraph(
          client,
          engine,
          fetchUri,
          effectiveHeaders,
          modules,
          seen,
          _activeImportMap,
          0,
          csp: csp,
          documentUri: docUri,
          pageUrl: effectivePageUrl,
          integrityOverride: (integrity != null && integrity.trim().isNotEmpty)
              ? integrity
              : null,
          nonce: nonce,
          initiatorTrusted: initiatorTrusted,
          parserInserted: false,
          failures: failures,
          scheduler: effectiveScheduler,
          cancelToken: cancelToken,
        );
        final mainKey = fetchUri.toString();
        final source = modules[mainKey];
        if (source == null) {
          final reason = failures[mainKey];
          return (
            url: resolved.toString(),
            source: '',
            error: reason != null
                ? 'failed to fetch module graph: $reason'
                : 'failed to fetch module graph for $mainKey',
          );
        }
        if (engine != null) {
          for (final entry in modules.entries) {
            try {
              engine.addModule(entry.key, entry.value);
            } catch (_) {}
          }
        }
        return (url: mainKey, source: source, error: null);
      }
      const maxBytes = 4 * 1024 * 1024;
      final (_, bytes, resp) = await _request(
        client,
        engine,
        fetchUri,
        effectiveHeaders,
        useCache: true,
        maxBytes: maxBytes,
        swKind: 'script',
        pageUrl: effectivePageUrl,
        scheduler: effectiveScheduler,
        cancelToken: cancelToken,
      );
      if (bytes.length > maxBytes) {
        return (
          url: resolved.toString(),
          source: '',
          error: 'script exceeds $maxBytes bytes',
        );
      }
      if (integrity != null && integrity.trim().isNotEmpty) {
        final verification = verifySri(bytes, integrity);
        if (!verification.ok) {
          return (
            url: resolved.toString(),
            source: '',
            error: 'integrity mismatch: ${verification.error}',
          );
        }
      }
      final source = _decodeTextBytes(bytes, resp.charset);
      if (engine != null) await _scheduleWebStorageSave(engine);
      _noteSchedulerStats(effectiveScheduler);
      return (url: resolved.toString(), source: source, error: null);
    } on SubresourceCancelledException {
      _metricsCancelled++;
      rethrow;
    } catch (e) {
      _noteSchedulerStats(effectiveScheduler);
      return (url: resolved.toString(), source: '', error: e.toString());
    }
  }

  /// Fetches a classic Worker script through the page network pipeline
  /// (cookies, extension rules, CSP, Service Worker interception, HTTP cache
  /// and optional SRI verification).
  static Future<String?> fetchWorkerScript(
    String url, {
    BrowserEngine? engine,
    String? pageUrl,
    Map<String, String> headers = const {},
    String? integrity,
    int maxBytes = 4 * 1024 * 1024,
    String? nonce,
    bool initiatorTrusted = false,
    SubresourceScheduler? scheduler,
    SubresourceCancelToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    Uri uri;
    try {
      uri = Uri.parse(url);
    } catch (_) {
      return null;
    }
    if (!uri.hasScheme) {
      final base = pageUrl ?? _activePageUrl;
      if (base != null && base.isNotEmpty) {
        try {
          uri = Uri.parse(base).resolveUri(uri);
        } catch (_) {
          return null;
        }
      }
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    final resourceUrl = uri.toString();
    final effectivePageUrl = pageUrl ?? _activePageUrl ?? resourceUrl;
    if (engine != null && engine.shouldBlock(resourceUrl, 'worker')) {
      _dbg('worker blocked by extension rule $resourceUrl');
      return null;
    }
    final docUri = Uri.tryParse(effectivePageUrl) ?? uri;
    if (_isSubresourceBlocked(
      _activeCsp,
      resourceUrl,
      'worker',
      docUri,
      effectivePageUrl,
      nonce: nonce,
      integrity: integrity,
      initiatorTrusted: initiatorTrusted,
      parserInserted: false,
    )) {
      return null;
    }
    final merged = _withReferrerPolicy(
      <String, String>{...headers},
      effectivePageUrl,
      resourceUrl,
    );
    final userAgent =
        merged['User-Agent'] ?? merged['user-agent'] ?? kBrowserUserAgent;
    final client = _createHttpClient(userAgent);
    final effectiveScheduler = scheduler ?? _newSubresourceScheduler(cancelToken);
    try {
      final (_, bytes, resp) = await _request(
        client,
        engine,
        uri,
        merged,
        useCache: true,
        maxBytes: maxBytes,
        swKind: 'worker',
        pageUrl: effectivePageUrl,
        scheduler: effectiveScheduler,
        cancelToken: cancelToken,
      );
      if (bytes.length > maxBytes) return null;
      if (integrity != null && integrity.trim().isNotEmpty) {
        final verification = verifySri(bytes, integrity);
        if (!verification.ok) {
          _dbg('integrity blocked worker script $resourceUrl: '
              '${verification.error}');
          return null;
        }
      }
      return _decodeTextBytes(bytes, resp.charset);
    } on SubresourceCancelledException {
      _metricsCancelled++;
      rethrow;
    } catch (_) {
      return null;
    } finally {
      _noteSchedulerStats(effectiveScheduler);
    }
  }

  static String _moduleBootstrapScript(String url) {
    final safe = url
        .replaceAll(r'\', r'\\')
        .replaceAll('`', r'\`')
        .replaceAll(r'${', r'\${');
    return '<script>window.__rb_importModule && window.__rb_importModule(`' +
        safe +
        '`);</script>';
  }

  static Future<LoadedPage> fetch(
    BrowserEngine engine,
    String url, {
    Map<String, String> headers = const {},
    String method = 'GET',
    String? body,
    String? contentType,
    List<Map<String, String>>? multipartFields,
    List<Map<String, String>>? multipartFiles,
    SubresourceCancelToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    final effectiveToken = cancelToken ?? SubresourceCancelToken();
    _activeLoadTokens.add(effectiveToken);
    final scheduler = _newSubresourceScheduler(effectiveToken);
    final fetchStopwatch = Stopwatch()..start();
    final userAgent =
        headers['User-Agent'] ?? headers['user-agent'] ?? kBrowserUserAgent;
    final client = _createHttpClient(userAgent);
    try {
      var startUri = Uri.parse(url);
      // Safe Browsing blocks main navigations before any network request.
      _enforceSafeBrowsing(startUri.toString());
      var effectiveMethod = method;
      var effectiveBody = body;
      var effectiveContentType = contentType;
      Uint8List? bodyBytes;
      if (multipartFields != null || multipartFiles != null) {
        final payload = await buildMultipartBody(
          fields: multipartFields ?? const [],
          files: multipartFiles ?? const [],
        );
        bodyBytes = payload.bytes;
        effectiveBody = null;
        effectiveContentType = payload.contentType;
        if (effectiveMethod.toUpperCase() == 'GET') {
          effectiveMethod = 'POST';
        }
      }
      _dbg('fetch $effectiveMethod $url');
      if (startUri.scheme.toLowerCase() == 'http' &&
          _hstsStore.shouldUpgrade(startUri.toString())) {
        final upgraded = _hstsStore.upgradeUrl(startUri.toString());
        _dbg('HSTS upgrade $startUri -> $upgraded');
        startUri = Uri.parse(upgraded);
        _enforceSafeBrowsing(startUri.toString());
      }
      await restoreWebStorage(engine);
      _throwIfCancelled(effectiveToken);
      // Service Worker navigation interception runs before network/cache.
      // Follow synthetic redirects a bounded number of times.
      SwInterceptResult? swDocument;
      var swTargetUri = startUri;
      for (var hop = 0; hop <= maxRedirects; hop++) {
        _throwIfCancelled(effectiveToken);
        final result = _interceptWithServiceWorker(
          engine,
          swTargetUri.toString(),
          method: effectiveMethod,
          mode: 'navigate',
        );
        if (result == null) break;
        await _scheduleWebStorageSave(engine);
        if (!result.intercepted) break;
        final location = result.headers['location'];
        if (RedirectPolicy.isRedirectStatus(result.status) &&
            location != null &&
            location.trim().isNotEmpty &&
            hop < maxRedirects) {
          try {
            final next = RedirectPolicy.resolveLocation(
              swTargetUri,
              location,
              redirectCount: hop + 1,
              maxRedirects: maxRedirects,
            );
            _enforceSafeBrowsing(next.toString());
            swTargetUri = next;
            continue;
          } catch (_) {
            // Invalid redirect target: surface the synthetic response as-is.
          }
        }
        swDocument = result;
        break;
      }
      if (swDocument != null) {
        final page = _syntheticDocumentPage(engine, swTargetUri, swDocument);
        await _scheduleWebStorageSave(engine);
        return page;
      }
      startUri = swTargetUri;
      final (finalUri, bytes, resp) = await _request(
        client,
        engine,
        startUri,
        headers,
        method: effectiveMethod,
        body: effectiveBody,
        contentType: effectiveContentType,
        bodyBytes: bodyBytes,
        allowHttpError: true,
        maxBytes: maxDocumentBytes,
        isTopLevel: true,
        tryServiceWorker: false,
        cancelToken: effectiveToken,
      );
      final charset = resp.charset?.toLowerCase() ?? _sniffHtmlCharset(bytes);
      var html = _decodeTextBytes(bytes, charset);
      _dbg(
          'html fetched: ${bytes.length} bytes status=${resp.statusCode} -> ${finalUri.toString()}');
      if (resp.statusCode >= 400 && html.trim().isEmpty) {
        throw HttpException('HTTP ${resp.statusCode} for $url', uri: startUri);
      }
      if (resp.statusCode >= 400) {
        // Error/exception documents are untrusted; strip scripts/handlers
        // before handing them to layout or script inlining.
        html = sanitizeHtml(html);
      }
      // The main document response establishes the active page cookie and
      // security policy context for all subresources fetched while building
      // the page.
      setActivePageContext(finalUri.toString());
      _activateDocumentSecurityHeaders(resp.headers);
      final referrerPolicy = _activeReferrerPolicy;
      final csp = _PageCsp.parse(
        header: resp.header('content-security-policy'),
        html: html,
        documentUri: finalUri,
      );
      // Expose the document CSP to fetchResource()/prefetch calls immediately.
      _activeCsp = csp;
      // Resolve <base href="..."> for all relative resources and links,
      // unless the document CSP `base-uri` blocks the resolved URL.
      var baseUri = finalUri;
      final baseHref = _findBaseHref(html);
      if (baseHref.isNotEmpty) {
        try {
          final candidate = finalUri.resolve(baseHref);
          if (csp == null ||
              csp.allowsBaseUri(candidate.toString(), documentUri: finalUri)) {
            baseUri = candidate;
          } else {
            _dbg('CSP base-uri blocked $baseHref');
          }
        } catch (_) {}
      }
      html = _normalizeLazyImages(html);
      // Stylesheet links and prefetchable resources are scanned from the
      // document markup before scripts are inlined/replaced.
      final documentHtml = html;

      final refererHeaders = <String, String>{
        ...headers,
        'Referer': finalUri.toString(),
      };
      final importMap = _parseImportMapData(html, baseUri);
      _activeImportMap = importMap;
      _wireImportMap(engine, importMap);

      final cssUrls = _collectStylesheetLinks(
        documentHtml,
        baseUri,
        engine,
        csp,
        finalUri,
      );
      final seenCss = <String>{
        for (final target in cssUrls) target.uri.toString(),
      };
      final prefetchSeen = <String>{};
      final cssPrefetchFutures = <Future<void>>[];
      final initialPrefetchFutures = <Future<void>>[];
      void schedulePrefetch(
        String resourceUrl,
        String kind,
        List<Future<void>> targetList,
      ) {
        if (!prefetchSubresources || effectiveToken.isCancelled) return;
        final key = '$kind|$resourceUrl';
        if (!prefetchSeen.add(key)) return;
        targetList.add(_prefetchResourceInternal(
          engine,
          resourceUrl,
          kind: kind,
          referer: finalUri.toString(),
          headers: headers,
          scheduler: scheduler,
          cancelToken: effectiveToken,
          cspOverride: csp,
          pageUrl: finalUri.toString(),
          referrerPolicyOverride: referrerPolicy,
        ));
      }

      Future<String?> fetchCssSheet(
        ({Uri uri, String? integrity}) target,
      ) async {
        try {
          final text = await _fetchCssRecursive(
            client,
            engine,
            target.uri,
            refererHeaders,
            seenCss,
            0,
            csp: csp,
            documentUri: finalUri,
            pageUrl: finalUri.toString(),
            integrity: target.integrity,
            scheduler: scheduler,
            cancelToken: effectiveToken,
          );
          if (prefetchSubresources && text.isNotEmpty) {
            for (final resourceUrl
                in _extractCssResourceUrls(text, finalUri)) {
              schedulePrefetch(
                resourceUrl,
                _cssResourceKind(resourceUrl),
                cssPrefetchFutures,
              );
            }
          }
          return text;
        } on SubresourceCancelledException {
          rethrow;
        } catch (_) {
          // Ignore a broken stylesheet and keep rendering the page.
          return null;
        }
      }

      // Launch scripts, stylesheets and image/background prefetch through one
      // shared bounded scheduler so global/per-host limits apply across all
      // subresource types while ordering stays deterministic.
      final scriptFuture = _inlineExternalScripts(
        client,
        baseUri,
        html,
        engine,
        refererHeaders,
        importMap,
        csp: csp,
        documentUri: finalUri,
        pageUrl: finalUri.toString(),
        scheduler: scheduler,
        cancelToken: effectiveToken,
      );
      final cssFutures = <Future<String?>>[];
      for (final target in cssUrls) {
        cssFutures.add(fetchCssSheet(target));
      }
      if (prefetchSubresources) {
        for (final resource
            in _collectHtmlPrefetchResources(documentHtml, baseUri)) {
          schedulePrefetch(
            resource.url,
            resource.kind,
            initialPrefetchFutures,
          );
        }
      }
      final scriptResultHolder = <(String, Map<String, String>)?>[null];
      final cssWait = Future.wait<String?>(cssFutures);
      await Future.wait<Object?>([
        scriptFuture.then<Object?>((value) {
          scriptResultHolder[0] = value;
          return null;
        }),
        cssWait,
        Future.wait<void>(initialPrefetchFutures),
      ]);
      final scriptResult = scriptResultHolder[0]!;
      html = scriptResult.$1;
      final modules = scriptResult.$2;
      _dbg('scripts inlined: ${html.length} chars modules=${modules.length}');

      final title = _extractTitleText(html);
      final cssTexts = await cssWait;
      // CSS url(...) background/font fetches started as each sheet completed;
      // wait for them before returning so callers see warmed cache/metrics.
      await Future.wait<void>(cssPrefetchFutures);
      _throwIfCancelled(effectiveToken);
      final cssParts = cssTexts.whereType<String>().toList();
      _dbg(
          'css fetched: ${cssParts.length}/${cssUrls.length} sheets, ${cssParts.fold<int>(0, (a, b) => a + b.length)} chars');
      _activeCsp = csp;
      setActivePageContext(finalUri.toString());
      await _scheduleWebStorageSave(engine);
      return LoadedPage(
        finalUrl: finalUri.toString(),
        html: html,
        css: cssParts.join('\n'),
        title: title.isEmpty ? finalUri.host : title,
        baseUrl: baseUri.toString(),
        statusCode: resp.statusCode,
        modules: modules,
      );
    } catch (_) {
      _activeCsp = null;
      _activeImportMap = const _ParsedImportMap();
      _activePageUrl = null;
      _activePagePartitionKey = null;
      _clearActiveDocumentSecurity();
      rethrow;
    } finally {
      _activeLoadTokens.remove(effectiveToken);
      _noteSchedulerStats(scheduler);
      final ms = fetchStopwatch.elapsedMilliseconds;
      _metricsPageLoads++;
      _metricsPageLoadMs += ms;
      _metricsLastPageLoadMs = ms;
    }
  }

  /// Fetches one stylesheet and recursively inlines `@import` rules, with
  /// relative `url(...)` values resolved against each stylesheet's URL.
  static Future<String> _fetchCssRecursive(
    HttpClient client,
    BrowserEngine engine,
    Uri cssUri,
    Map<String, String> headers,
    Set<String> seen,
    int depth, {
    _PageCsp? csp,
    Uri? documentUri,
    String? pageUrl,
    String? integrity,
    SubresourceScheduler? scheduler,
    SubresourceCancelToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    if (depth > 4) return '';
    final cssKey = cssUri.toString();
    final docUri = documentUri ?? cssUri;
    final docPageUrl = pageUrl ?? docUri.toString();
    if (engine.shouldBlock(cssKey, 'stylesheet')) return '';
    if (_isSubresourceBlocked(csp, cssKey, 'style', docUri, docPageUrl)) {
      return '';
    }
    final (finalCssUri, bytes, resp) = await _request(
      client,
      engine,
      cssUri,
      _withReferrerPolicy(headers, docPageUrl, cssKey),
      useCache: true,
      swKind: 'stylesheet',
      pageUrl: docPageUrl,
      scheduler: scheduler,
      cancelToken: cancelToken,
    );
    _throwIfCancelled(cancelToken);
    if (integrity != null && integrity.trim().isNotEmpty) {
      final verification = verifySri(bytes, integrity);
      if (!verification.ok) {
        _dbg('integrity blocked stylesheet $cssKey: ${verification.error}');
        return '';
      }
    }
    final charset = resp.charset;
    var css = _decodeTextBytes(bytes, charset);
    css = _absolutizeCssUrls(css, finalCssUri);
    if (!css.toLowerCase().contains('@import') || depth >= 4) return css;
    final importRe = RegExp(
        r'''@import\s+(?:url\(\s*)?(?:"([^"]+)"|'([^']+)'|([^)\s;]+))\s*\)?[^;]*;''',
        caseSensitive: false);
    final matches = importRe.allMatches(css).toList(growable: false);
    if (matches.isEmpty) return css;
    final segments = <String>[];
    final imports = <Future<String>?>[];
    var last = 0;
    for (final m in matches) {
      segments.add(css.substring(last, m.start));
      last = m.end;
      Future<String>? importFuture;
      final raw = (m.group(1) ?? m.group(2) ?? m.group(3) ?? '').trim();
      if (raw.isNotEmpty) {
        Uri? importUri;
        try {
          importUri = finalCssUri.resolve(raw);
        } catch (_) {
          importUri = null;
        }
        if (importUri != null &&
            (importUri.scheme == 'http' || importUri.scheme == 'https') &&
            !_isSubresourceBlocked(
              csp,
              importUri.toString(),
              'style',
              docUri,
              docPageUrl,
            ) &&
            seen.add(importUri.toString())) {
          final target = importUri;
          importFuture = () async {
            try {
              return await _fetchCssRecursive(
                client,
                engine,
                target,
                headers,
                seen,
                depth + 1,
                csp: csp,
                documentUri: docUri,
                pageUrl: docPageUrl,
                scheduler: scheduler,
                cancelToken: cancelToken,
              );
            } on SubresourceCancelledException {
              rethrow;
            } catch (_) {
              // Ignore broken imports.
              return '';
            }
          }();
        }
      }
      imports.add(importFuture);
    }
    segments.add(css.substring(last));
    final pending = <Future<String>>[];
    for (final future in imports) {
      if (future != null) pending.add(future);
    }
    final resolvedImports =
        pending.isEmpty ? const <String>[] : await Future.wait(pending);
    _throwIfCancelled(cancelToken);
    final out = StringBuffer();
    var importIndex = 0;
    for (var i = 0; i < matches.length; i++) {
      out.write(segments[i]);
      if (imports[i] != null) {
        out.writeln(resolvedImports[importIndex++]);
      }
    }
    out.write(segments.last);
    return out.toString();
  }

  static List<String> _extractCssResourceUrls(String css, Uri baseUri) {
    final result = <String>[];
    final seen = <String>{};
    final urlRe = RegExp(
      r'''url\(\s*(?:"([^"]*)"|'([^']*)'|([^)'"\s]+))\s*\)''',
      caseSensitive: false,
    );
    for (final m in urlRe.allMatches(css)) {
      final raw = (m.group(1) ?? m.group(2) ?? m.group(3) ?? '').trim();
      if (raw.isEmpty) continue;
      final lower = raw.toLowerCase();
      if (lower.startsWith('data:') ||
          lower.startsWith('blob:') ||
          lower.startsWith('about:') ||
          lower.startsWith('javascript:') ||
          lower.startsWith('#')) {
        continue;
      }
      String resolved;
      try {
        resolved = baseUri.resolve(raw).toString();
      } catch (_) {
        continue;
      }
      final uri = Uri.tryParse(resolved);
      if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
        continue;
      }
      if (seen.add(resolved)) result.add(resolved);
    }
    return result;
  }

  static String _cssResourceKind(String url) {
    String path = '';
    try {
      path = Uri.parse(url).path.toLowerCase();
    } catch (_) {}
    if (path.endsWith('.woff') ||
        path.endsWith('.woff2') ||
        path.endsWith('.ttf') ||
        path.endsWith('.otf') ||
        path.endsWith('.eot')) {
      return 'font';
    }
    return 'image';
  }

  static String _escapeInlineScriptSource(String source) {
    var escaped = source.replaceAllMapped(
      RegExp(r'</script', caseSensitive: false),
      (m) => '<\\/${m.group(0)!.substring(2)}',
    );
    // A literal `<!--` followed by `<script` enters the HTML tokenizer's
    // double-escaped script state where the real closing `</script>` would be
    // ignored. Defang that sequence when inlining fetched source.
    if (escaped.contains('<!--') &&
        RegExp(r'<script', caseSensitive: false).hasMatch(escaped)) {
      escaped = escaped.replaceAll('<!--', r'<\!--');
    }
    return escaped;
  }

  static const Set<String> _classicJsMimeTypes = <String>{
    'text/javascript',
    'application/javascript',
    'application/ecmascript',
    'text/ecmascript',
    'text/jscript',
    'text/livescript',
    'text/x-javascript',
    'text/x-ecmascript',
    'application/x-javascript',
    'application/x-ecmascript',
  };

  static bool _isClassicJsMime(String essence) {
    if (essence.isEmpty) return true;
    if (_classicJsMimeTypes.contains(essence)) return true;
    return RegExp(r'^text/javascript1(\.[0-9]+)?$').hasMatch(essence);
  }

  static bool _isJsLanguage(String language) {
    final lower = language.trim().toLowerCase();
    if (lower.isEmpty) return true;
    return lower == 'javascript' ||
        lower == 'ecmascript' ||
        lower == 'livescript' ||
        lower == 'jscript' ||
        lower == 'mocha' ||
        lower.startsWith('javascript') ||
        lower.startsWith('ecmascript');
  }

  static bool _engineAcceptsClassicType(String typeLower) =>
      typeLower == 'text/javascript' ||
      typeLower == 'application/javascript' ||
      typeLower == 'text/ecmascript';

  /// Fetches `<script src="...">` resources (respecting engine script-block
  /// rules, CSP and SRI) and rewrites them so the Rust JS runtime executes
  /// them in browser-compatible order:
  ///
  ///  * classic inline scripts execute at their parse position;
  ///  * classic external scripts without `defer`/`async` are fetched and
  ///    inlined at their parse position (parser-blocking order);
  ///  * `defer` classic scripts and all module scripts (including inline
  ///    modules) are emitted after the document in document order;
  ///  * `async` classic/module scripts are emitted after parser-blocking and
  ///    deferred scripts (deterministic approximation of async execution);
  ///  * `nomodule`, unsupported `type`/`language`, non-JS scripts, blocked or
  ///    failed scripts never execute; empty `src` is ignored;
  ///  * fetched source is escaped so `</script` cannot terminate the element
  ///    early.
  static Future<(String, Map<String, String>)> _inlineExternalScripts(
    HttpClient client,
    Uri baseUri,
    String html,
    BrowserEngine engine,
    Map<String, String> headers,
    _ParsedImportMap importMap, {
    _PageCsp? csp,
    required Uri documentUri,
    required String pageUrl,
    SubresourceScheduler? scheduler,
    SubresourceCancelToken? cancelToken,
  }) async {
    final matches = _scanScriptTags(html);
    final modules = <String, String>{};
    if (matches.isEmpty) return (html, modules);
    _throwIfCancelled(cancelToken);
    final loader = _ModuleGraphLoader(
      client: client,
      engine: engine,
      headers: headers,
      importMap: importMap,
      csp: csp,
      documentUri: documentUri,
      pageUrl: pageUrl,
      scheduler: scheduler,
      cancelToken: cancelToken,
    );
    final classicFutures = <String, Future<_ClassicScriptFetch?>>{};
    final moduleRootFutures = <Future<_ModuleRootResult>>[];
    final plans = <_InlineScriptPlan>[];
    var inlineModuleSeq = 0;

    for (final script in matches) {
      final attrs = script.attrs;
      final typeRaw = attrs['type'];
      final typeTrim = (typeRaw ?? '').trim();
      final typeLower = typeTrim.toLowerCase();
      final isModule = typeLower == 'module';
      final hasNonEmptyType = typeRaw != null && typeTrim.isNotEmpty;
      String? mode;
      if (isModule) {
        mode = 'module';
      } else if (!hasNonEmptyType) {
        final language = attrs['language'];
        if (language == null || _isJsLanguage(language)) {
          mode = 'classic';
        }
      } else {
        final essence = typeLower.split(';').first.trim();
        if (_isClassicJsMime(essence)) mode = 'classic';
      }
      final isAsync = attrs.containsKey('async');
      final isDefer = attrs.containsKey('defer');
      final nomodule = attrs.containsKey('nomodule');
      final hasSrcAttr = attrs.containsKey('src');
      final nonce = attrs['nonce']?.trim();
      final tagIntegrity = attrs['integrity']?.trim();
      Uri? scriptUri;
      Uri? fetchUri;
      String? scriptUrl;
      String? classicKey;
      String? inlineModuleUrl;
      Future<_ModuleRootResult>? moduleRootFuture;
      final inlineDepsFutures = <Future<_ModuleRootResult>>[];

      if (mode != null && !nomodule) {
        if (!hasSrcAttr) {
          if (isModule &&
              script.content.trim().isNotEmpty &&
              (csp == null ||
                  csp.allowsInlineScript(script.content, nonce: nonce))) {
            final baseNoFrag = baseUri.toString().split('#').first;
            inlineModuleUrl =
                '$baseNoFrag#rb-inline-module-${inlineModuleSeq++}';
            for (final ref in _parseModuleReferences(script.content)) {
              final resolved =
                  _resolveModuleSpecifier(ref.specifier, baseUri, importMap);
              if (resolved == null) continue;
              Uri dep;
              try {
                dep = Uri.parse(resolved);
              } catch (_) {
                continue;
              }
              if (dep.scheme != 'http' && dep.scheme != 'https') continue;
              final future = loader.fetchRoot(_ModuleRootSpec(
                uri: dep,
                integrityOverride: ref.integrity,
                initiatorTrusted: true,
                parserInserted: false,
                depth: 0,
              ));
              inlineDepsFutures.add(future);
              moduleRootFutures.add(future);
            }
          }
        } else {
          final srcRaw = (attrs['src'] ?? '').trim();
          if (srcRaw.isNotEmpty) {
            try {
              scriptUri = baseUri.resolve(srcRaw);
            } catch (_) {
              scriptUri = null;
            }
            final schemeLower = scriptUri?.scheme.toLowerCase() ?? '';
            if (scriptUri != null &&
                (schemeLower == 'http' || schemeLower == 'https')) {
              fetchUri = scriptUri.removeFragment();
              scriptUrl = fetchUri.toString();
              if (!engine.shouldBlock(scriptUrl, 'script') &&
                  !_isSubresourceBlocked(
                    csp,
                    scriptUrl,
                    isModule ? 'module' : 'script',
                    documentUri,
                    pageUrl,
                    nonce: nonce,
                    integrity: tagIntegrity,
                    parserInserted: true,
                  )) {
                if (isModule) {
                  moduleRootFuture = loader.fetchRoot(_ModuleRootSpec(
                    uri: scriptUri,
                    integrityOverride:
                        (tagIntegrity != null && tagIntegrity.isNotEmpty)
                            ? tagIntegrity
                            : null,
                    nonce: nonce,
                    parserInserted: true,
                    depth: 0,
                  ));
                  moduleRootFutures.add(moduleRootFuture);
                } else {
                  classicKey = scriptUrl;
                  classicFutures.putIfAbsent(scriptUrl, () {
                    final target = fetchUri!;
                    final key = scriptUrl!;
                    final requestHeaders =
                        _withReferrerPolicy(headers, pageUrl, key);
                    return () async {
                      try {
                        final (_, bytes, resp) = await _request(
                          client,
                          engine,
                          target,
                          requestHeaders,
                          useCache: true,
                          swKind: 'script',
                          pageUrl: pageUrl,
                          scheduler: scheduler,
                          cancelToken: cancelToken,
                        );
                        if (bytes.length <= 600 * 1024) {
                          return _ClassicScriptFetch(
                            bytes: bytes,
                            charset: resp.charset,
                          );
                        }
                        return null;
                      } on SubresourceCancelledException {
                        rethrow;
                      } catch (_) {
                        return null;
                      }
                    }();
                  });
                }
              }
            }
          }
        }
      }
      plans.add(_InlineScriptPlan(
        script: script,
        mode: mode,
        isModule: isModule,
        isAsync: isAsync,
        isDefer: isDefer,
        hasNonEmptyType: hasNonEmptyType,
        typeLower: typeLower,
        nomodule: nomodule,
        hasSrcAttr: hasSrcAttr,
        nonce: nonce,
        tagIntegrity: tagIntegrity,
        scriptUri: scriptUri,
        fetchUri: fetchUri,
        scriptUrl: scriptUrl,
        classicKey: classicKey,
        inlineModuleUrl: inlineModuleUrl,
        moduleRootFuture: moduleRootFuture,
        inlineDepsFutures: inlineDepsFutures,
      ));
    }

    final classicKeys = classicFutures.keys.toList(growable: false);
    final classicValues = await Future.wait(classicFutures.values);
    final classicResults = <String, _ClassicScriptFetch?>{
      for (var i = 0; i < classicKeys.length; i++)
        classicKeys[i]: classicValues[i],
    };
    final moduleValues = await Future.wait(moduleRootFutures);
    final moduleResultByFuture = <Future<_ModuleRootResult>, _ModuleRootResult>{
      for (var i = 0; i < moduleRootFutures.length; i++)
        moduleRootFutures[i]: moduleValues[i],
    };
    _throwIfCancelled(cancelToken);

    final out = StringBuffer();
    final deferredTail = StringBuffer();
    final asyncTail = StringBuffer();
    var last = 0;
    for (final plan in plans) {
      final script = plan.script;
      out.write(html.substring(last, script.start));
      last = script.end;
      final attrs = script.attrs;
      final isModule = plan.isModule;
      final placeholder =
          isModule ? '<script type="module"></script>' : '<script></script>';
      if (plan.mode == null) {
        if (!plan.hasNonEmptyType && attrs.containsKey('language')) {
          out.write(placeholder);
        } else {
          out.write(html.substring(script.start, script.end));
        }
        continue;
      }
      if (plan.nomodule) {
        out.write(isModule
            ? '<script type="module" nomodule></script>'
            : '<script nomodule></script>');
        continue;
      }
      if (!plan.hasSrcAttr) {
        if (isModule) {
          if (script.content.trim().isEmpty || plan.inlineModuleUrl == null) {
            out.write(placeholder);
            continue;
          }
          final modUrl = plan.inlineModuleUrl!;
          modules[modUrl] = script.content;
          for (final future in plan.inlineDepsFutures) {
            final result = moduleResultByFuture[future];
            if (result == null) continue;
            for (final entry in result.entries) {
              modules.putIfAbsent(entry.key, () => entry.value);
            }
          }
          deferredTail.writeln(_moduleBootstrapScript(modUrl));
          out.write(placeholder);
          continue;
        }
        if (csp != null &&
            !csp.allowsInlineScript(script.content, nonce: plan.nonce)) {
          out.write(placeholder);
          continue;
        }
        if (!plan.hasNonEmptyType || _engineAcceptsClassicType(plan.typeLower)) {
          out.write(html.substring(script.start, script.end));
        } else {
          out.write('<script>${script.content}</script>');
        }
        continue;
      }
      if (plan.scriptUrl == null) {
        out.write(placeholder);
        continue;
      }
      if (isModule) {
        final future = plan.moduleRootFuture;
        if (future == null) {
          out.write(placeholder);
          continue;
        }
        final url = _normalizeModuleFetchUri(plan.scriptUri!).toString();
        final result = moduleResultByFuture[future];
        if (result != null) {
          for (final entry in result.entries) {
            modules.putIfAbsent(entry.key, () => entry.value);
          }
        }
        if (modules.containsKey(url)) {
          final bootstrap = _moduleBootstrapScript(url);
          if (plan.isAsync) {
            asyncTail.writeln(bootstrap);
          } else {
            deferredTail.writeln(bootstrap);
          }
        }
        out.write(placeholder);
        continue;
      }
      if (plan.classicKey == null) {
        out.write(placeholder);
        continue;
      }
      final key = plan.scriptUrl!;
      final fetched = classicResults[plan.classicKey];
      if (fetched != null &&
          plan.tagIntegrity != null &&
          plan.tagIntegrity!.isNotEmpty) {
        final verification = verifySri(fetched.bytes, plan.tagIntegrity!);
        if (!verification.ok) {
          _dbg('integrity blocked script $key: ${verification.error}');
          out.write(placeholder);
          continue;
        }
      }
      final String? code = fetched == null
          ? null
          : _decodeTextBytes(fetched.bytes, fetched.charset);
      if (code == null || code.isEmpty) {
        out.write(placeholder);
        continue;
      }
      final escaped = _escapeInlineScriptSource(code);
      final tag = '<script>$escaped</script>';
      if (plan.isAsync) {
        asyncTail.writeln(tag);
        out.write(placeholder);
      } else if (plan.isDefer) {
        deferredTail.writeln(tag);
        out.write(placeholder);
      } else {
        out.write(tag);
      }
    }
    out.write(html.substring(last));
    if (deferredTail.isNotEmpty) out.write(deferredTail);
    if (asyncTail.isNotEmpty) out.write(asyncTail);
    return (out.toString(), modules);
  }

  /// Loads a binary subresource (image, font, etc.) through the same
  /// cookie/UA/Referer/extension-rule pipeline as page documents.
  static Future<Uint8List?> fetchResource(
    BrowserEngine engine,
    String url, {
    String kind = 'image',
    String? referer,
    Map<String, String> headers = const {},
    int maxBytes = 12 * 1024 * 1024,
    SubresourceScheduler? scheduler,
    SubresourceCancelToken? cancelToken,
  }) async {
    return _fetchResourceInternal(
      engine,
      url,
      kind: kind,
      referer: referer,
      headers: headers,
      maxBytes: maxBytes,
      scheduler: scheduler,
      cancelToken: cancelToken,
    );
  }

  static Future<Uint8List?> _fetchResourceInternal(
    BrowserEngine engine,
    String url, {
    String kind = 'image',
    String? referer,
    Map<String, String> headers = const {},
    int maxBytes = 12 * 1024 * 1024,
    SubresourceScheduler? scheduler,
    SubresourceCancelToken? cancelToken,
    _PageCsp? cspOverride,
    String? pageUrlOverride,
    ReferrerPolicy? referrerPolicyOverride,
  }) async {
    _throwIfCancelled(cancelToken);
    Uri uri;
    try {
      uri = Uri.parse(url);
    } catch (_) {
      return null;
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    final resourceUrl = uri.toString();
    final pageUrl = pageUrlOverride ?? _activePageUrl ?? referer;
    if (pageUrl != null &&
        pageUrl.isNotEmpty &&
        isMixedContentBlocked(pageUrl, resourceUrl)) {
      _dbg('mixed-content blocked $kind $resourceUrl');
      return null;
    }
    final csp = cspOverride ?? _activeCsp;
    if (csp != null &&
        !csp.allows(
          resourceUrl,
          kind,
          documentUri: Uri.tryParse(pageUrl ?? ''),
        )) {
      _dbg('CSP blocked $kind $resourceUrl');
      return null;
    }
    if (engine.shouldBlock(url, kind)) return null;
    final merged = <String, String>{...headers};
    if (referer != null && referer.isNotEmpty) {
      merged.removeWhere((k, _) => k.toLowerCase() == 'referer');
      merged['Referer'] = referer;
    }
    final referrerPolicy = referrerPolicyOverride ?? _activeReferrerPolicy;
    if (referrerPolicy != null) {
      final source =
          (referer != null && referer.isNotEmpty) ? referer : pageUrl;
      if (source != null && source.isNotEmpty) {
        final computed = referrerHeaderFor(
          referrerPolicy,
          source,
          resourceUrl,
        );
        merged.removeWhere((k, _) => k.toLowerCase() == 'referer');
        if (computed != null && computed.isNotEmpty) {
          merged['Referer'] = computed;
        }
      }
    }
    final userAgent =
        merged['User-Agent'] ?? merged['user-agent'] ?? kBrowserUserAgent;
    final client = _createHttpClient(userAgent);
    try {
      final (_, bytes, resp) = await _request(
        client,
        engine,
        uri,
        merged,
        allowHttpError: true,
        useCache: true,
        maxBytes: maxBytes,
        swKind: kind,
        pageUrl: pageUrl,
        scheduler: scheduler,
        cancelToken: cancelToken,
      );
      _throwIfCancelled(cancelToken);
      if (resp.statusCode < 200 || resp.statusCode >= 300) return null;
      if (bytes.length > maxBytes) return null;
      if (scanDownloads || onDownloadScan != null) {
        final filename = _downloadFilenameForUri(uri);
        final report = onDownloadScan?.call(filename, bytes) ??
            scanDownloadBytes(filename, bytes);
        lastDownloadScan = report;
        if (report.isHighRisk) {
          _dbg('download scan blocked $resourceUrl: ${report.summary}');
          return null;
        }
      }
      return bytes;
    } on SubresourceCancelledException {
      _metricsCancelled++;
      rethrow;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _prefetchResourceInternal(
    BrowserEngine engine,
    String url, {
    required String kind,
    required String referer,
    required Map<String, String> headers,
    required SubresourceScheduler scheduler,
    required SubresourceCancelToken cancelToken,
    _PageCsp? cspOverride,
    required String pageUrl,
    ReferrerPolicy? referrerPolicyOverride,
  }) async {
    try {
      await _fetchResourceInternal(
        engine,
        url,
        kind: kind,
        referer: referer,
        headers: headers,
        scheduler: scheduler,
        cancelToken: cancelToken,
        cspOverride: cspOverride,
        pageUrlOverride: pageUrl,
        referrerPolicyOverride: referrerPolicyOverride,
      );
    } catch (_) {
      // Prefetch is best-effort and must never fail the page or surface
      // unhandled cancellation errors.
    }
  }

  static List<({String url, String kind})> _parseSrcsetCandidates(
    String srcset,
  ) {
    final out = <({String url, String kind})>[];
    if (srcset.toLowerCase().contains('data:')) {
      // Data URLs contain commas that make naive srcset tokenization
      // ambiguous; they require no network prefetch.
      return out;
    }
    for (final rawCandidate in srcset.split(',')) {
      final trimmed = rawCandidate.trim();
      if (trimmed.isEmpty) continue;
      final url = trimmed.split(RegExp(r'\s+')).first.trim();
      if (url.isEmpty) continue;
      final lower = url.toLowerCase();
      if (lower.startsWith('data:') ||
          lower.startsWith('blob:') ||
          lower.startsWith('about:') ||
          lower.startsWith('javascript:') ||
          lower.startsWith('#')) {
        continue;
      }
      out.add((url: url, kind: 'image'));
    }
    return out;
  }

  static List<({String url, String kind})> _collectHtmlPrefetchResources(
    String html,
    Uri baseUri,
  ) {
    final rawCandidates = <({String url, String kind})>[];
    final imgRe = RegExp(r'<img\b([^>]*)>', caseSensitive: false);
    for (final m in imgRe.allMatches(html)) {
      final attrs = _parseAttrs(m.group(1)!);
      for (final key in const [
        'src',
        'data-src',
        'data-original',
        'data-lazy-src',
        'data-url',
      ]) {
        final value = (attrs[key] ?? '').trim();
        if (value.isNotEmpty) rawCandidates.add((url: value, kind: 'image'));
      }
      for (final key in const ['srcset', 'data-srcset']) {
        final value = (attrs[key] ?? '').trim();
        if (value.isNotEmpty) rawCandidates.addAll(_parseSrcsetCandidates(value));
      }
    }
    final mediaTagRe = RegExp(r'<(video|audio)\b([^>]*)>', caseSensitive: false);
    for (final m in mediaTagRe.allMatches(html)) {
      final attrs = _parseAttrs(m.group(2)!);
      final src = (attrs['src'] ?? '').trim();
      if (src.isNotEmpty) rawCandidates.add((url: src, kind: 'media'));
      final poster = (attrs['poster'] ?? '').trim();
      if (poster.isNotEmpty) rawCandidates.add((url: poster, kind: 'image'));
    }
    final iframeRe = RegExp(r'<iframe\b([^>]*)>', caseSensitive: false);
    for (final m in iframeRe.allMatches(html)) {
      final attrs = _parseAttrs(m.group(1)!);
      final src = (attrs['src'] ?? '').trim();
      if (src.isNotEmpty) rawCandidates.add((url: src, kind: 'frame'));
    }
    final objectRe = RegExp(r'<object\b([^>]*)>', caseSensitive: false);
    for (final m in objectRe.allMatches(html)) {
      final attrs = _parseAttrs(m.group(1)!);
      final data = (attrs['data'] ?? '').trim();
      if (data.isNotEmpty) rawCandidates.add((url: data, kind: 'object'));
    }
    final embedRe = RegExp(r'<embed\b([^>]*)>', caseSensitive: false);
    for (final m in embedRe.allMatches(html)) {
      final attrs = _parseAttrs(m.group(1)!);
      final src = (attrs['src'] ?? '').trim();
      if (src.isNotEmpty) rawCandidates.add((url: src, kind: 'object'));
    }
    final sourceRe = RegExp(r'<source\b([^>]*)>', caseSensitive: false);
    for (final m in sourceRe.allMatches(html)) {
      final attrs = _parseAttrs(m.group(1)!);
      final type = (attrs['type'] ?? '').trim().toLowerCase();
      final isMediaType =
          type.startsWith('audio/') || type.startsWith('video/');
      if (type.isNotEmpty && !type.startsWith('image/') && !isMediaType) {
        continue;
      }
      final srcset = (attrs['srcset'] ?? '').trim();
      if (srcset.isNotEmpty) {
        rawCandidates.addAll(_parseSrcsetCandidates(srcset));
      }
      final src = (attrs['src'] ?? '').trim();
      if (src.isNotEmpty) {
        rawCandidates.add((url: src, kind: isMediaType ? 'media' : 'image'));
      }
    }
    final preloadRe = RegExp(r'<link\b([^>]*)>', caseSensitive: false);
    for (final m in preloadRe.allMatches(html)) {
      final attrs = _parseAttrs(m.group(1)!);
      final rel = (attrs['rel'] ?? '').toLowerCase();
      final relTokens = rel.split(RegExp(r'\s+'));
      final href = (attrs['href'] ?? '').trim();
      if (href.isEmpty) continue;
      if (relTokens.contains('manifest')) {
        rawCandidates.add((url: href, kind: 'manifest'));
        continue;
      }
      final asAttr = (attrs['as'] ?? '').trim().toLowerCase();
      if (!relTokens.contains('preload')) continue;
      String? kind;
      switch (asAttr) {
        case 'image':
          kind = 'image';
          break;
        case 'font':
          kind = 'font';
          break;
        case 'audio':
        case 'video':
        case 'media':
          kind = 'media';
          break;
        case 'frame':
          kind = 'frame';
          break;
        case 'manifest':
          kind = 'manifest';
          break;
        case 'object':
          kind = 'object';
          break;
      }
      if (kind == null) continue;
      rawCandidates.add((url: href, kind: kind));
    }
    final styleRe =
        RegExp(r'<style\b[^>]*>(.*?)</style>', caseSensitive: false, dotAll: true);
    for (final m in styleRe.allMatches(html)) {
      final css = m.group(1) ?? '';
      for (final url in _extractCssResourceUrls(css, baseUri)) {
        rawCandidates.add((url: url, kind: _cssResourceKind(url)));
      }
    }
    final out = <({String url, String kind})>[];
    final seen = <String>{};
    for (final candidate in rawCandidates) {
      String resolved;
      try {
        resolved = baseUri.resolve(candidate.url).toString();
      } catch (_) {
        continue;
      }
      final uri = Uri.tryParse(resolved);
      if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
        continue;
      }
      final key = '${candidate.kind}|$resolved';
      if (!seen.add(key)) continue;
      out.add((url: resolved, kind: candidate.kind));
    }
    return out;
  }

  static List<({Uri uri, String? integrity})> _collectStylesheetLinks(
    String html,
    Uri baseUri,
    BrowserEngine engine,
    _PageCsp? csp,
    Uri documentUri,
  ) {
    final cssUrls = <({Uri uri, String? integrity})>[];
    final seenCss = <String>{};
    final linkRe = RegExp(r'<link\b([^>]*)>', caseSensitive: false);
    for (final m in linkRe.allMatches(html)) {
      final attrs = _parseAttrs(m.group(1)!);
      final rel = (attrs['rel'] ?? '').toLowerCase();
      final href = attrs['href'];
      if (href == null || href.isEmpty) continue;
      if (!rel.split(RegExp(r'\s+')).contains('stylesheet')) continue;
      final media = (attrs['media'] ?? '').toLowerCase();
      if (media.contains('print') && !media.contains('screen')) continue;
      Uri cssUri;
      try {
        cssUri = baseUri.resolve(href);
      } catch (_) {
        continue;
      }
      if (cssUri.scheme != 'http' && cssUri.scheme != 'https') continue;
      if (engine.shouldBlock(cssUri.toString(), 'stylesheet')) continue;
      if (_isSubresourceBlocked(
        csp,
        cssUri.toString(),
        'style',
        documentUri,
        documentUri.toString(),
      )) {
        continue;
      }
      if (!seenCss.add(cssUri.toString())) continue;
      final integrity = attrs['integrity']?.trim();
      cssUrls.add((
        uri: cssUri,
        integrity:
            (integrity != null && integrity.isNotEmpty) ? integrity : null,
      ));
    }
    return cssUrls;
  }

  /// Performs an HTTP request for page scripts (`fetch`/XHR) and returns the
  /// response even for non-2xx statuses. Cookies from the engine jar are sent
  /// and `Set-Cookie` response headers are stored back into the jar.
  static Future<({int status, String body, String url})> send(
    BrowserEngine engine,
    String url, {
    String method = 'GET',
    String? body,
    Map<String, String> headers = const {},
    String? pageUrl,
    bool credentials = false,
    List<Map<String, String>>? multipartFields,
    List<Map<String, String>>? multipartFiles,
  }) async {
    var effectiveMethod = method;
    var effectiveBody = body;
    var effectiveHeaders = headers;
    Uint8List? bodyBytes;
    if (multipartFields != null || multipartFiles != null) {
      final payload = await buildMultipartBody(
        fields: multipartFields ?? const [],
        files: multipartFiles ?? const [],
      );
      bodyBytes = payload.bytes;
      effectiveBody = null;
      if (effectiveMethod.toUpperCase() == 'GET') effectiveMethod = 'POST';
      final merged = <String, String>{...headers}
        ..removeWhere((k, _) => k.toLowerCase() == 'content-type');
      merged['Content-Type'] = payload.contentType;
      effectiveHeaders = merged;
    }
    final effectivePageUrl = pageUrl ?? _activePageUrl;
    var uri = Uri.parse(url);
    if (!uri.hasScheme &&
        effectivePageUrl != null &&
        effectivePageUrl.isNotEmpty) {
      try {
        uri = Uri.parse(effectivePageUrl).resolveUri(uri);
      } catch (_) {}
    }
    final requestUrl = uri.toString();
    if (effectivePageUrl != null &&
        effectivePageUrl.isNotEmpty &&
        isMixedContentBlocked(effectivePageUrl, requestUrl)) {
      _dbg('mixed-content blocked connect $requestUrl');
      return (status: 403, body: 'blocked by mixed content', url: requestUrl);
    }
    final csp = _activeCsp;
    if (csp != null &&
        !csp.allows(
          requestUrl,
          'connect',
          documentUri: Uri.tryParse(effectivePageUrl ?? ''),
        )) {
      _dbg('CSP blocked connect $requestUrl');
      return (status: 403, body: 'blocked by CSP', url: requestUrl);
    }
    if (_activeReferrerPolicy != null &&
        effectivePageUrl != null &&
        effectivePageUrl.isNotEmpty) {
      effectiveHeaders = _withReferrerPolicy(
        effectiveHeaders,
        effectivePageUrl,
        requestUrl,
      );
    }
    await restoreWebStorage(engine);
    final swMode = _swModeForKind('fetch', requestUrl, effectivePageUrl);
    final swResult = _interceptWithServiceWorker(
      engine,
      requestUrl,
      method: effectiveMethod,
      mode: swMode,
    );
    if (swResult != null) {
      await _scheduleWebStorageSave(engine);
      if (swResult.intercepted) {
        final headers = Map<String, String>.from(swResult.headers);
        final syntheticUri = _swResponseUri(uri, swResult);
        final responsePolicyReason = _responsePolicyBlockReason(
          syntheticUri,
          headers,
          pageUrl: effectivePageUrl,
        );
        if (responsePolicyReason != null) {
          _dbg('policy blocked connect $requestUrl: $responsePolicyReason');
          return (
            status: 403,
            body: 'blocked by $responsePolicyReason',
            url: syntheticUri.toString(),
          );
        }
        final charset = _charsetFromContentTypeHeader(headers['content-type']);
        final bodyText = _decodeTextBytes(swResult.bodyBytes, charset);
        _dbg('service worker intercepted fetch $requestUrl '
            'status=${swResult.status}');
        return (
          status: swResult.status,
          body: bodyText,
          url: syntheticUri.toString(),
        );
      }
    }
    final userAgent = effectiveHeaders['User-Agent'] ??
        effectiveHeaders['user-agent'] ??
        kBrowserUserAgent;
    final client = _createHttpClient(userAgent);
    final (finalUri, bytes, resp) = await _sendRaw(
      client,
      engine,
      uri,
      effectiveHeaders,
      method: effectiveMethod,
      body: effectiveBody,
      bodyBytes: bodyBytes,
      accept: '*/*',
      pageUrl: effectivePageUrl,
    );
    final responsePolicyReason = _responsePolicyBlockReason(
      finalUri,
      resp.headers,
      pageUrl: effectivePageUrl,
    );
    if (responsePolicyReason != null) {
      _dbg('policy blocked connect $requestUrl: $responsePolicyReason');
      return (
        status: 403,
        body: 'blocked by $responsePolicyReason',
        url: finalUri.toString(),
      );
    }
    final pageOrigin = originOfUrl(effectivePageUrl);
    final responseOrigin = originOfUrl(finalUri.toString());
    if (pageOrigin != null && pageOrigin.isNotEmpty && responseOrigin != null) {
      final corsReason = corsBlockReason(
        resp.headers,
        responseOrigin,
        pageOrigin,
        credentials: credentials,
      );
      if (corsReason != null) {
        _dbg('CORS blocked $requestUrl: $corsReason');
        return (
          status: 403,
          body: 'blocked by CORS',
          url: finalUri.toString(),
        );
      }
    }
    await _scheduleWebStorageSave(engine);
    return (
      status: resp.statusCode,
      body: _decodeTextBytes(bytes, resp.charset),
      url: finalUri.toString(),
    );
  }

  /// Convenience wrapper for script `fetch()`-style multipart POSTs.
  static Future<({int status, String body, String url})> sendMultipart(
    BrowserEngine engine,
    String url, {
    List<Map<String, String>> fields = const [],
    List<Map<String, String>> files = const [],
    Map<String, String> headers = const {},
    String? pageUrl,
    bool credentials = false,
  }) {
    return send(
      engine,
      url,
      method: 'POST',
      headers: headers,
      pageUrl: pageUrl,
      credentials: credentials,
      multipartFields: fields,
      multipartFiles: files,
    );
  }

  static Future<(Uri, Uint8List, _FetchMeta)> _request(
    HttpClient client,
    BrowserEngine? engine,
    Uri uri,
    Map<String, String> headers, {
    String method = 'GET',
    String? body,
    String? contentType,
    Uint8List? bodyBytes,
    bool allowHttpError = false,
    bool useCache = false,
    int? maxBytes,
    bool isTopLevel = false,
    bool tryServiceWorker = true,
    String swKind = 'fetch',
    String? pageUrl,
    SubresourceScheduler? scheduler,
    SubresourceCancelToken? cancelToken,
  }) async {
    _throwIfCancelled(cancelToken);
    if (tryServiceWorker && !isTopLevel && engine != null) {
      await restoreWebStorage(engine);
      _throwIfCancelled(cancelToken);
      final swUrl = uri.toString();
      final swResult = _interceptWithServiceWorker(
        engine,
        swUrl,
        method: method,
        mode: _swModeForKind(swKind, swUrl, pageUrl ?? _activePageUrl),
      );
      if (swResult != null) {
        await _scheduleWebStorageSave(engine);
        if (swResult.intercepted) {
          final syntheticBytes = swResult.bodyBytes;
          final effectiveLimit = maxBytes ?? maxDocumentBytes;
          if (syntheticBytes.length > effectiveLimit) {
            throw _NonRetryableHttpException(
              'Response body exceeds $effectiveLimit bytes for $uri',
              uri: uri,
            );
          }
          final meta = _swResponseMeta(swResult);
          if (!allowHttpError &&
              (meta.statusCode < 200 || meta.statusCode >= 400)) {
            throw HttpException('HTTP ${meta.statusCode} for $uri', uri: uri);
          }
          final finalUri = _swResponseUri(uri, swResult);
          _dbg('service worker intercepted $swKind $swUrl '
              'status=${meta.statusCode}');
          return (finalUri, syntheticBytes, meta);
        }
      }
    }
    final isGet = method.toUpperCase() == 'GET';
    if (!(useCache && isGet && !isTopLevel)) {
      return _requestCacheNetwork(
        client,
        engine,
        uri,
        headers,
        method: method,
        body: body,
        contentType: contentType,
        bodyBytes: bodyBytes,
        allowHttpError: allowHttpError,
        useCache: useCache,
        maxBytes: maxBytes,
        isTopLevel: isTopLevel,
        swKind: swKind,
        pageUrl: pageUrl,
        scheduler: scheduler,
        cancelToken: cancelToken,
      );
    }
    final cacheKey = uri.toString();
    final memory = _httpCache[cacheKey];
    if (memory != null && memory.expiresAt.isAfter(DateTime.now())) {
      _metricsCacheHits++;
      return (uri, memory.bytes, memory.meta);
    }
    final tokenKey = cancelToken == null ? 0 : identityHashCode(cancelToken);
    final dedupeKey =
        '$cacheKey|${maxBytes ?? -1}|$swKind|${pageUrl ?? ''}|$tokenKey';
    final inflight = _inflightGetRequests[dedupeKey];
    if (inflight != null) {
      _metricsDedupedRequests++;
      return inflight;
    }
    late final Future<(Uri, Uint8List, _FetchMeta)> future;
    future = _requestCacheNetwork(
      client,
      engine,
      uri,
      headers,
      method: method,
      body: body,
      contentType: contentType,
      bodyBytes: bodyBytes,
      allowHttpError: allowHttpError,
      useCache: useCache,
      maxBytes: maxBytes,
      isTopLevel: isTopLevel,
      swKind: swKind,
      pageUrl: pageUrl,
      scheduler: scheduler,
      cancelToken: cancelToken,
    );
    _inflightGetRequests[dedupeKey] = future;
    try {
      return await future;
    } finally {
      if (identical(_inflightGetRequests[dedupeKey], future)) {
        _inflightGetRequests.remove(dedupeKey);
      }
    }
  }

  static Future<(Uri, Uint8List, _FetchMeta)> _requestCacheNetwork(
    HttpClient client,
    BrowserEngine? engine,
    Uri uri,
    Map<String, String> headers, {
    required String method,
    String? body,
    String? contentType,
    Uint8List? bodyBytes,
    required bool allowHttpError,
    required bool useCache,
    int? maxBytes,
    required bool isTopLevel,
    required String swKind,
    String? pageUrl,
    SubresourceScheduler? scheduler,
    SubresourceCancelToken? cancelToken,
  }) async {
    final isGet = method.toUpperCase() == 'GET';
    final cacheKey = uri.toString();
    var requestHeaders = headers;
    _HttpCacheEntry? cached;
    if (useCache && isGet) {
      cached = _httpCache[cacheKey];
      if (cached == null) {
        cached = await _loadHttpCacheFromDisk(cacheKey);
        if (cached != null) {
          _storeMemoryCache(cacheKey, cached);
        }
      }
      _throwIfCancelled(cancelToken);
      if (cached != null && cached.expiresAt.isAfter(DateTime.now())) {
        _metricsCacheHits++;
        return (uri, cached.bytes, cached.meta);
      }
      _metricsCacheMisses++;
      if (cached != null) {
        final cond = <String, String>{...headers};
        if (cached.etag != null) cond['If-None-Match'] = cached.etag!;
        if (cached.lastModified != null) {
          cond['If-Modified-Since'] = cached.lastModified!;
        }
        requestHeaders = cond;
      }
    }
    _throwIfCancelled(cancelToken);
    final (finalUri, bytes, resp) = await _withNetworkSlot(
      scheduler,
      uri.host,
      cancelToken,
      () => _sendRaw(
        client,
        engine,
        uri,
        requestHeaders,
        method: method,
        body: body,
        bodyBytes: bodyBytes,
        contentType: contentType,
        accept: 'text/html,application/xhtml+xml,text/css,*/*;q=0.8',
        maxBytes: maxBytes,
        isTopLevel: isTopLevel,
        pageUrl: pageUrl,
        cancelToken: cancelToken,
      ),
    );
    _throwIfCancelled(cancelToken);
    if (!isTopLevel) {
      final policyReason = _responsePolicyBlockReason(
        finalUri,
        resp.headers,
        pageUrl: pageUrl ?? _activePageUrl,
      );
      if (policyReason != null) {
        _dbg('policy blocked $finalUri: $policyReason');
        throw _NonRetryableHttpException(
          'Blocked by $policyReason',
          uri: finalUri,
        );
      }
    }
    if (resp.statusCode == 304 && cached != null) {
      _metricsRevalidations++;
      _metricsCacheHits++;
      final refreshed = _cacheExpiry(resp.headers) ??
          DateTime.now().add(const Duration(seconds: 60));
      cached.expiresAt = refreshed;
      cached.etag = resp.header('etag') ?? cached.etag;
      cached.lastModified = resp.header('last-modified') ?? cached.lastModified;
      cached.meta = _FetchMeta(
        statusCode: 200,
        charset: resp.charset ?? cached.meta.charset,
        headers: {...cached.meta.headers, ...resp.headers},
      );
      await _persistHttpCacheEntry(cacheKey, cached);
      return (finalUri, cached.bytes, cached.meta);
    }
    if (!allowHttpError && (resp.statusCode < 200 || resp.statusCode >= 400)) {
      throw HttpException('HTTP ${resp.statusCode} for $uri', uri: uri);
    }
    if (useCache && isGet && resp.statusCode >= 200 && resp.statusCode < 300) {
      await _storeHttpCache(cacheKey, bytes, resp);
    }
    return (finalUri, bytes, resp);
  }

  static DateTime? _cacheExpiry(Map<String, String> headers) {
    final cc = (headers['cache-control'] ?? '').toLowerCase();
    if (cc.contains('no-store')) return null;
    final ma = RegExp(r'max-age=(\d+)').firstMatch(cc);
    if (ma != null) {
      final secs = int.tryParse(ma.group(1)!) ?? 0;
      return DateTime.now().add(Duration(seconds: secs));
    }
    final expires = headers['expires'];
    if (expires != null) {
      try {
        return HttpDate.parse(expires);
      } catch (_) {}
    }
    if (cc.contains('no-cache')) {
      return DateTime.now().subtract(const Duration(seconds: 1));
    }
    if (headers.containsKey('etag') || headers.containsKey('last-modified')) {
      return DateTime.now().add(const Duration(seconds: 30));
    }
    return null;
  }

  static void _storeMemoryCache(String key, _HttpCacheEntry entry) {
    final old = _httpCache.remove(key);
    if (old != null) _httpCacheBytes -= old.bytes.length;
    while ((_httpCacheBytes + entry.bytes.length > _httpCacheMaxBytes) &&
        _httpCache.isNotEmpty) {
      final firstKey = _httpCache.keys.first;
      final removed = _httpCache.remove(firstKey);
      if (removed != null) _httpCacheBytes -= removed.bytes.length;
    }
    _httpCache[key] = entry;
    _httpCacheBytes += entry.bytes.length;
  }

  static Future<void> _storeHttpCache(
      String key, Uint8List bytes, _FetchMeta resp) async {
    final cc = (resp.header('cache-control') ?? '').toLowerCase();
    if (cc.contains('no-store')) return;
    final expiry = _cacheExpiry(resp.headers);
    if (expiry == null) return;
    if (bytes.length > _httpCacheMaxEntry) return;
    final entry = _HttpCacheEntry(
      bytes: bytes,
      meta: resp,
      expiresAt: expiry,
      etag: resp.header('etag'),
      lastModified: resp.header('last-modified'),
    );
    _storeMemoryCache(key, entry);
    await _persistHttpCacheEntry(key, entry);
  }

  static Future<void> _persistHttpCacheEntry(
      String key, _HttpCacheEntry entry) async {
    final cc = (entry.meta.header('cache-control') ?? '').toLowerCase();
    if (cc.contains('no-store')) return;
    if (entry.bytes.length > _httpCacheMaxEntry) return;
    try {
      final dir = Directory(_httpCacheDirPath());
      await dir.create(recursive: true);
      final hash = _httpCacheKeyHash(key);
      final bodyName = '$hash.bin';
      final metaFile = File('${dir.path}/$hash.json');
      final bodyFile = File('${dir.path}/$bodyName');
      final seq = _tmpFileSeq++;
      final tmpBody = File('${dir.path}/$hash.$seq.bin.tmp');
      final tmpMeta = File('${dir.path}/$hash.$seq.json.tmp');
      await tmpBody.writeAsBytes(entry.bytes, flush: false);
      await tmpBody.rename(bodyFile.path);
      final metaJson = jsonEncode(<String, dynamic>{
        'url': key,
        'status': entry.meta.statusCode,
        'charset': entry.meta.charset,
        'headers': entry.meta.headers,
        'expiresAt': entry.expiresAt.millisecondsSinceEpoch,
        'etag': entry.etag,
        'lastModified': entry.lastModified,
        'bodyFilename': bodyName,
        'size': entry.bytes.length,
      });
      await tmpMeta.writeAsString(metaJson, flush: false);
      await tmpMeta.rename(metaFile.path);
      await _pruneDiskCache(dir, keepHash: hash);
    } catch (_) {
      // Disk cache is best-effort; failures must not break page loading.
    }
  }

  static Future<void> _deleteDiskCacheEntry(Directory dir, String hash) async {
    for (final name in ['$hash.json', '$hash.bin']) {
      try {
        final file = File('${dir.path}/$name');
        if (await file.exists()) await file.delete();
      } catch (_) {
        // Best-effort cleanup of corrupt cache artifacts.
      }
    }
  }

  static Future<_HttpCacheEntry?> _loadHttpCacheFromDisk(String key) async {
    Directory? dir;
    String? hash;
    try {
      dir = Directory(_httpCacheDirPath());
      if (!await dir.exists()) return null;
      hash = _httpCacheKeyHash(key);
      final metaFile = File('${dir.path}/$hash.json');
      if (!await metaFile.exists()) return null;
      dynamic decoded;
      try {
        final rawMeta = await metaFile.readAsString();
        decoded = jsonDecode(rawMeta);
      } catch (_) {
        await _deleteDiskCacheEntry(dir, hash);
        return null;
      }
      if (decoded is! Map) {
        await _deleteDiskCacheEntry(dir, hash);
        return null;
      }
      final bodyFilename = decoded['bodyFilename'];
      if (bodyFilename is! String ||
          bodyFilename.isEmpty ||
          bodyFilename.contains('/') ||
          bodyFilename.contains('\\') ||
          bodyFilename.contains('..')) {
        await _deleteDiskCacheEntry(dir, hash);
        return null;
      }
      final expiresRaw = decoded['expiresAt'];
      if (expiresRaw is! num) {
        await _deleteDiskCacheEntry(dir, hash);
        return null;
      }
      final sizeRaw = decoded['size'];
      if (sizeRaw is! num || sizeRaw < 0) {
        await _deleteDiskCacheEntry(dir, hash);
        return null;
      }
      final headersRaw = decoded['headers'];
      final headers = <String, String>{};
      if (headersRaw is Map) {
        headersRaw.forEach((k, v) {
          headers[k.toString().toLowerCase()] = v.toString();
        });
      }
      final charset = decoded['charset'];
      final statusRaw = decoded['status'];
      final bodyFile = File('${dir.path}/$bodyFilename');
      if (!await bodyFile.exists()) {
        await _deleteDiskCacheEntry(dir, hash);
        return null;
      }
      final bytes = await bodyFile.readAsBytes();
      if (bytes.length > _httpCacheMaxEntry ||
          bytes.length != sizeRaw.toInt()) {
        await _deleteDiskCacheEntry(dir, hash);
        return null;
      }
      final meta = _FetchMeta(
        statusCode: statusRaw is num ? statusRaw.toInt() : 200,
        charset: charset is String ? charset : headers['charset'],
        headers: headers,
      );
      final etag = decoded['etag'];
      final lastModified = decoded['lastModified'];
      return _HttpCacheEntry(
        bytes: bytes,
        meta: meta,
        expiresAt: DateTime.fromMillisecondsSinceEpoch(expiresRaw.toInt()),
        etag: etag is String ? etag : headers['etag'],
        lastModified:
            lastModified is String ? lastModified : headers['last-modified'],
      );
    } catch (_) {
      if (dir != null && hash != null) {
        await _deleteDiskCacheEntry(dir, hash);
      }
      return null;
    }
  }

  static Future<void> _pruneDiskCache(Directory dir, {String? keepHash}) async {
    try {
      final entities = await dir.list().toList();
      final groups = <String, List<File>>{};
      var totalBytes = 0;
      for (final entity in entities) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (name == 'tls_state.json' ||
            name == 'alt_svc.json' ||
            name == 'alt_svc_h3.json') {
          continue;
        }
        if (name.endsWith('.tmp')) {
          try {
            await entity.delete();
          } catch (_) {}
          continue;
        }
        if (!name.endsWith('.json') && !name.endsWith('.bin')) continue;
        final base = name.split('.').first;
        groups.putIfAbsent(base, () => []).add(entity);
        try {
          totalBytes += await entity.length();
        } catch (_) {}
      }
      if (totalBytes <= _diskCacheMaxBytes) return;
      final ordered = groups.entries.toList();
      final mtimes = <String, DateTime>{};
      for (final e in ordered) {
        var newest = DateTime.fromMillisecondsSinceEpoch(0);
        for (final f in e.value) {
          try {
            final m = await f.lastModified();
            if (m.isAfter(newest)) newest = m;
          } catch (_) {}
        }
        mtimes[e.key] = newest;
      }
      ordered.sort((a, b) => mtimes[a.key]!.compareTo(mtimes[b.key]!));
      for (final entry in ordered) {
        if (totalBytes <= _diskCacheMaxBytes) break;
        if (keepHash != null && entry.key == keepHash) continue;
        for (final f in entry.value) {
          try {
            final len = await f.length();
            await f.delete();
            totalBytes -= len;
          } catch (_) {}
        }
      }
    } catch (_) {
      // Best-effort pruning only.
    }
  }

  static Uint8List _maybeDecompressBody(
    Uint8List bytes,
    String? contentEncoding,
    Uri uri,
  ) {
    try {
      return decodeContentEncodingBytes(bytes, contentEncoding);
    } on ContentDecodingException catch (error) {
      throw _NonRetryableHttpException(
        'Invalid ${error.encoding} response body for $uri: ${error.cause}',
        uri: uri,
      );
    }
  }

  static Future<T> _withNetworkSlot<T>(
    SubresourceScheduler? scheduler,
    String host,
    SubresourceCancelToken? cancelToken,
    Future<T> Function() action,
  ) {
    _throwIfCancelled(cancelToken);
    if (scheduler == null) return action();
    return scheduler.run<T>(() {
      _throwIfCancelled(cancelToken);
      return action();
    }, host: host, token: cancelToken);
  }

  static Future<Uint8List> _readResponseBody(
    HttpClientResponse resp,
    Uri uri,
    int maxBytes,
    Duration timeout, {
    SubresourceCancelToken? cancelToken,
  }) {
    final completer = Completer<Uint8List>();
    final builder = BytesBuilder(copy: false);
    StreamSubscription<List<int>>? subscription;
    Timer? timer;

    void finishError(Object error, [StackTrace? stackTrace]) {
      if (completer.isCompleted) return;
      timer?.cancel();
      timer = null;
      final sub = subscription;
      if (sub != null) {
        sub.cancel().catchError((_) {});
      }
      completer.completeError(error, stackTrace);
    }

    void finishValue(Uint8List value) {
      if (completer.isCompleted) return;
      timer?.cancel();
      timer = null;
      completer.complete(value);
    }

    if (cancelToken != null) {
      if (cancelToken.isCancelled) {
        finishError(const SubresourceCancelledException());
        return completer.future;
      }
      unawaited(cancelToken.whenCancelled.then((_) {
        finishError(const SubresourceCancelledException());
      }));
    }

    timer = Timer(timeout, () {
      finishError(TimeoutException(
        'HTTP response timed out after ${timeout.inMilliseconds}ms for $uri',
        timeout,
      ));
    });
    try {
      subscription = resp.listen(
        (chunk) {
          if (completer.isCompleted) return;
          if (builder.length + chunk.length > maxBytes) {
            finishError(_NonRetryableHttpException(
              'Response body exceeds $maxBytes bytes for $uri',
              uri: uri,
            ));
            return;
          }
          builder.add(chunk);
        },
        onError: (Object error, StackTrace stackTrace) {
          finishError(error, stackTrace);
        },
        onDone: () {
          finishValue(builder.takeBytes());
        },
        cancelOnError: true,
      );
    } catch (error, stackTrace) {
      finishError(error, stackTrace);
    }
    return completer.future;
  }

  static Future<(Uri, Uint8List, _FetchMeta)> _sendRaw(
    HttpClient client,
    BrowserEngine? engine,
    Uri uri,
    Map<String, String> headers, {
    String method = 'GET',
    String? body,
    Uint8List? bodyBytes,
    String? contentType,
    String? accept,
    int? maxBytes,
    bool isTopLevel = false,
    String? pageUrl,
    SubresourceCancelToken? cancelToken,
  }) async {
    final upperMethod = method.toUpperCase();
    final idempotent = upperMethod == 'GET' || upperMethod == 'HEAD';
    final retries = idempotent && maxRetries > 0 ? maxRetries : 0;
    var attempt = 0;
    while (true) {
      _throwIfCancelled(cancelToken);
      try {
        final result = await _sendRawOnce(
          client,
          engine,
          uri,
          headers,
          method: method,
          body: body,
          bodyBytes: bodyBytes,
          contentType: contentType,
          accept: accept,
          maxBytes: maxBytes,
          isTopLevel: isTopLevel,
          pageUrl: pageUrl,
          cancelToken: cancelToken,
        );
        _throwIfCancelled(cancelToken);
        if (attempt < retries && _isRetryableStatus(result.$3.statusCode)) {
          attempt++;
          final delay = _retryBackoff(attempt);
          _dbg(
              'retry $attempt/$retries after HTTP ${result.$3.statusCode} for $uri (${delay.inMilliseconds}ms)');
          await Future<void>.delayed(delay);
          continue;
        }
        return result;
      } on SubresourceCancelledException {
        _metricsCancelled++;
        rethrow;
      } on SocketException catch (error) {
        _throwIfCancelled(cancelToken);
        _recordTlsFailure(uri, error);
        if (attempt >= retries) rethrow;
        attempt++;
        final delay = _retryBackoff(attempt);
        _dbg(
            'retry $attempt/$retries after SocketException for $uri: $error (${delay.inMilliseconds}ms)');
        await Future<void>.delayed(delay);
      } on TimeoutException catch (error) {
        _throwIfCancelled(cancelToken);
        _recordTlsFailure(uri, error);
        if (attempt >= retries) rethrow;
        attempt++;
        final delay = _retryBackoff(attempt);
        _dbg(
            'retry $attempt/$retries after TimeoutException for $uri (${delay.inMilliseconds}ms)');
        await Future<void>.delayed(delay);
      } on TlsException catch (error) {
        _throwIfCancelled(cancelToken);
        _recordTlsFailure(uri, error);
        rethrow;
      } on HttpException catch (error) {
        _throwIfCancelled(cancelToken);
        _recordTlsFailure(uri, error);
        if (error is _NonRetryableHttpException ||
            (error is TunnelHttpException && !error.retryable) ||
            (error is Http2Exception && !error.retryable) ||
            attempt >= retries) {
          rethrow;
        }
        attempt++;
        final delay = _retryBackoff(attempt);
        _dbg(
            'retry $attempt/$retries after HttpException for $uri: $error (${delay.inMilliseconds}ms)');
        await Future<void>.delayed(delay);
      } catch (_) {
        _throwIfCancelled(cancelToken);
        rethrow;
      }
    }
  }

  static void _recordTlsFailure(Uri uri, Object error) {
    if (uri.scheme.toLowerCase() != 'https') return;
    try {
      _tlsStateStore.recordTlsErrorSync(
        uri.host,
        error.toString(),
        port: proxyEffectivePort(uri),
      );
    } catch (_) {
      // Best-effort metadata; never mask the original network error.
    }
  }

  static String? _charsetFromContentTypeHeader(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      return ContentType.parse(raw).charset;
    } catch (_) {
      final match = RegExp(r'charset\s*=\s*"?([^";\s]+)', caseSensitive: false)
          .firstMatch(raw);
      return match?.group(1);
    }
  }

  static Future<(Uri, Uint8List, _FetchMeta)> _sendRawOnce(
    HttpClient client,
    BrowserEngine? engine,
    Uri uri,
    Map<String, String> headers, {
    String method = 'GET',
    String? body,
    Uint8List? bodyBytes,
    String? contentType,
    String? accept,
    int? maxBytes,
    bool isTopLevel = false,
    String? pageUrl,
    SubresourceCancelToken? cancelToken,
  }) async {
    final effectiveMaxBytes = maxBytes ?? maxDocumentBytes;
    final timeout = requestTimeout;
    var currentUri = uri;
    var currentMethod = method.toUpperCase();
    var currentBody = body;
    Uint8List? currentBodyBytes = bodyBytes;
    var currentContentType = contentType;
    var redirectCount = 0;
    var dropBodyHeaders = false;

    while (true) {
      _throwIfCancelled(cancelToken);
      if (isTopLevel) _enforceSafeBrowsing(currentUri.toString());
      final proxyConfig = proxyOverride ?? ProxyConfig.fromEnvironment();
      final socksEndpoint = proxyConfig.socksEndpointFor(currentUri);
      final stopwatch = Stopwatch()..start();
      int status;
      Map<String, String> respHeaders;
      Uint8List bytes;
      String? charset;
      X509Certificate? cert;

      final http3Decision = _http3RouteManager.decide(
        currentUri,
        enabled: http3Enabled,
        direct: socksEndpoint == null && proxyConfig.isDirectFor(currentUri),
        hasHandshakeProvider: http3HandshakeProvider != null,
      );
      ({
        int status,
        Map<String, String> headers,
        Uint8List body,
        String? charset
      })? http3Outcome;
      if (http3Decision.useHttp3 && http3HandshakeProvider != null) {
        final h3Remaining = timeout - stopwatch.elapsed;
        if (h3Remaining <= Duration.zero) {
          throw TimeoutException(
            'HTTP request timed out after ${timeout.inMilliseconds}ms for '
            '$currentUri',
            timeout,
          );
        }
        try {
          _throwIfCancelled(cancelToken);
          http3Outcome = await _trackNetworkCall(
            () => _sendViaHttp3(
              client,
              engine,
              currentUri,
              http3Decision,
              headers,
              method: currentMethod,
              body: currentBody,
              bodyBytes: currentBodyBytes,
              contentType: currentContentType,
              accept: accept,
              maxBytes: effectiveMaxBytes,
              timeout: h3Remaining,
              isTopLevel: isTopLevel,
              pageUrl: pageUrl,
              dropBodyHeaders: dropBodyHeaders,
            ),
          );
          _throwIfCancelled(cancelToken);
          final h3Body = http3Outcome?.body;
          if (h3Body != null) _metricsBytes += h3Body.length;
        } on _NonRetryableHttpException {
          rethrow;
        } on SubresourceCancelledException {
          rethrow;
        } catch (error) {
          _http3RouteManager.markFailure(currentUri, reason: error.toString());
          _dbg('HTTP/3 failed for $currentUri ($error); falling back');
        }
      }
      final handledByHttp3 = http3Outcome != null;

      Http2Connection? h2Connection;
      if (!handledByHttp3 &&
          socksEndpoint == null &&
          _shouldUseHttp2(currentUri, proxyConfig)) {
        final connectRemaining = timeout - stopwatch.elapsed;
        if (connectRemaining <= Duration.zero) {
          throw TimeoutException(
            'HTTP request timed out after ${timeout.inMilliseconds}ms for '
            '$currentUri',
            timeout,
          );
        }
        h2Connection = await _acquireHttp2Connection(
          currentUri,
          connectRemaining,
        );
        _throwIfCancelled(cancelToken);
      }

      if (socksEndpoint != null) {
        _throwIfCancelled(cancelToken);
        final tunnelResp = await _trackNetworkCall(
          () => _sendThroughSocks(
            client,
            engine,
            socksEndpoint,
            currentUri,
            currentMethod,
            currentBody,
            currentBodyBytes,
            currentContentType,
            headers,
            accept: accept,
            maxBytes: effectiveMaxBytes,
            timeout: timeout,
            isTopLevel: isTopLevel,
            pageUrl: pageUrl,
            redirectCount: redirectCount,
            dropBodyHeaders: dropBodyHeaders,
          ),
          bytesOf: (result) => result.body.length,
        );
        _throwIfCancelled(cancelToken);
        status = tunnelResp.statusCode;
        respHeaders = tunnelResp.headers;
        bytes = tunnelResp.body;
        charset = _charsetFromContentTypeHeader(respHeaders['content-type']);
        try {
          cert = tunnelResp.certificate;
        } catch (_) {
          cert = null;
        }
        final setCookies = tunnelResp.headerValues['set-cookie'];
        if (setCookies != null && engine != null) {
          for (final v in setCookies) {
            engine.addCookie(currentUri.toString(), v);
          }
        }
      } else if (http3Outcome != null) {
        status = http3Outcome.status;
        respHeaders = http3Outcome.headers;
        bytes = http3Outcome.body;
        charset = http3Outcome.charset;
      } else if (h2Connection != null) {
        final connection = h2Connection;
        final h2Headers = <String, String>{};
        headers.forEach((k, v) {
          final lower = k.toLowerCase();
          if (lower == 'user-agent') return;
          if (lower == 'host') return;
          if (dropBodyHeaders &&
              (lower == 'content-type' ||
                  lower == 'content-length' ||
                  lower == 'transfer-encoding' ||
                  lower == 'expect')) {
            return;
          }
          // HTTP/2 forbids connection-specific headers.
          if (lower == 'connection' ||
              lower == 'keep-alive' ||
              lower == 'proxy-connection' ||
              lower == 'transfer-encoding' ||
              lower == 'upgrade' ||
              lower == 'te' ||
              lower == 'expect') {
            return;
          }
          h2Headers[k] = v;
        });
        h2Headers.removeWhere((k, _) => k.toLowerCase() == 'cookie');
        final cookie = _cookieHeaderForRequest(
          engine,
          currentUri,
          topLevel: isTopLevel,
          pageUrlOverride: pageUrl,
        );
        if (cookie.isNotEmpty) {
          h2Headers['Cookie'] = cookie;
        }
        if (!h2Headers.keys
            .any((k) => k.toLowerCase() == 'accept-language')) {
          h2Headers['Accept-Language'] = 'en-US,en;q=0.9';
        }
        if (!h2Headers.keys.any((k) => k.toLowerCase() == 'user-agent')) {
          h2Headers['User-Agent'] = client.userAgent ?? kBrowserUserAgent;
        }
        if (!h2Headers.keys
            .any((k) => k.toLowerCase() == 'accept-encoding')) {
          h2Headers['Accept-Encoding'] = 'gzip';
        }
        final hasBody = currentBody != null ||
            currentBodyBytes != null ||
            currentMethod == 'POST';
        Uint8List? data;
        if (hasBody) {
          if (currentContentType != null) {
            h2Headers
                .removeWhere((k, _) => k.toLowerCase() == 'content-type');
            h2Headers['Content-Type'] = currentContentType;
          } else if (!h2Headers.keys
              .any((k) => k.toLowerCase() == 'content-type')) {
            h2Headers['Content-Type'] = 'application/x-www-form-urlencoded';
          }
          data = currentBodyBytes ??
              Uint8List.fromList(utf8.encode(currentBody ?? ''));
        } else if (accept != null &&
            !h2Headers.keys.any((k) => k.toLowerCase() == 'accept')) {
          h2Headers['Accept'] = accept;
        }
        final remaining = timeout - stopwatch.elapsed;
        if (remaining <= Duration.zero) {
          throw TimeoutException(
            'HTTP request timed out after ${timeout.inMilliseconds}ms for '
            '$currentUri',
            timeout,
          );
        }
        final Http2Response h2Resp;
        _metricsHttp2Streams++;
        try {
          h2Resp = await _trackNetworkCall(
            () => connection.request(
              currentUri,
              method: currentMethod,
              headers: h2Headers,
              bodyBytes: hasBody ? data : null,
              timeout: remaining,
              maxBodyBytes: effectiveMaxBytes,
              cancelSignal: cancelToken?.whenCancelled,
            ),
          );
        } on Http2Exception catch (error) {
          if (connection.isClosed ||
              connection.goAwayReceived ||
              error is Http2GoAwayException ||
              error.retryable) {
            _evictHttp2Connection(
              _http2OriginKey(currentUri),
              onlyIf: connection,
            );
          }
          rethrow;
        } on SubresourceCancelledException {
          rethrow;
        } catch (_) {
          if (connection.isClosed || connection.goAwayReceived) {
            _evictHttp2Connection(
              _http2OriginKey(currentUri),
              onlyIf: connection,
            );
          }
          rethrow;
        }
        status = h2Resp.statusCode;
        cert = h2Resp.certificate ?? connection.certificate;
        respHeaders = <String, String>{};
        h2Resp.headerValues.forEach((name, values) {
          final lower = name.toLowerCase();
          respHeaders[lower] = values.join(', ');
          if (lower == 'set-cookie' && engine != null) {
            for (final v in values) {
              engine.addCookie(currentUri.toString(), v);
            }
          }
        });
        bytes = _maybeDecompressBody(
          h2Resp.body,
          respHeaders['content-encoding'],
          currentUri,
        );
        _metricsBytes += bytes.length;
        charset = _charsetFromContentTypeHeader(respHeaders['content-type']);
      } else {
        final requestSw = Stopwatch()..start();
        _metricsHttp1Requests++;
        _metricsBeginNetwork();
        var requestBytes = 0;
        try {
        HttpClientRequest req;
        try {
          _throwIfCancelled(cancelToken);
          req =
              await client.openUrl(currentMethod, currentUri).timeout(timeout);
        } on TimeoutException {
          throw TimeoutException(
            'HTTP request timed out after ${timeout.inMilliseconds}ms for $currentUri',
            timeout,
          );
        }
        _throwIfCancelled(cancelToken);
        req.followRedirects = false;
        headers.forEach((k, v) {
          final lower = k.toLowerCase();
          if (lower == 'user-agent') return;
          if (redirectCount > 0 && lower == 'host') return;
          if (dropBodyHeaders &&
              (lower == 'content-type' ||
                  lower == 'content-length' ||
                  lower == 'transfer-encoding' ||
                  lower == 'expect')) {
            return;
          }
          req.headers.set(k, v, preserveHeaderCase: true);
        });
        final cookie = _cookieHeaderForRequest(
          engine,
          currentUri,
          topLevel: isTopLevel,
          pageUrlOverride: pageUrl,
        );
        if (cookie.isNotEmpty) {
          req.headers.set(HttpHeaders.cookieHeader, cookie);
        }
        if (!headers.keys.any((k) => k.toLowerCase() == 'accept-language')) {
          req.headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.9');
        }
        if (!headers.keys.any((k) => k.toLowerCase() == 'accept-encoding')) {
          // Dart HttpClient may have injected a default `gzip` header;
          // overwrite it before the body is written (headers become immutable
          // after `req.add`) so HTTP/1.1 advertises deflate as well and we
          // always decode bodies ourselves (autoUncompress is off).
          req.headers.set(
            HttpHeaders.acceptEncodingHeader,
            kDefaultAcceptEncoding,
          );
        }
        final hasBody = currentBody != null ||
            currentBodyBytes != null ||
            currentMethod == 'POST';
        if (hasBody) {
          if (currentContentType != null) {
            req.headers.set(HttpHeaders.contentTypeHeader, currentContentType);
          } else if (req.headers.value(HttpHeaders.contentTypeHeader) == null) {
            req.headers.set(HttpHeaders.contentTypeHeader,
                'application/x-www-form-urlencoded');
          }
          final data = currentBodyBytes ??
              Uint8List.fromList(utf8.encode(currentBody ?? ''));
          req.contentLength = data.length;
          req.add(data);
        } else if (accept != null) {
          req.headers.set(HttpHeaders.acceptHeader, accept);
        }

        HttpClientResponse resp;
        try {
          final closeFuture = req.close().timeout(timeout);
          if (cancelToken == null) {
            resp = await closeFuture;
          } else {
            resp = await Future.any<HttpClientResponse>([
              closeFuture,
              cancelToken.whenCancelled.then((_) =>
                  throw const SubresourceCancelledException()),
            ]);
          }
        } on SubresourceCancelledException {
          try {
            req.abort();
          } catch (_) {}
          rethrow;
        } on TimeoutException {
          try {
            req.abort();
          } catch (_) {}
          throw TimeoutException(
            'HTTP request timed out after ${timeout.inMilliseconds}ms for $currentUri',
            timeout,
          );
        }
        _throwIfCancelled(cancelToken);
        final remaining = timeout - stopwatch.elapsed;
        if (remaining <= Duration.zero) {
          try {
            req.abort();
          } catch (_) {}
          throw TimeoutException(
            'HTTP request timed out after ${timeout.inMilliseconds}ms for $currentUri',
            timeout,
          );
        }
        bytes = await _readResponseBody(
          resp,
          currentUri,
          effectiveMaxBytes,
          remaining,
          cancelToken: cancelToken,
        );
        requestBytes = bytes.length;
        status = resp.statusCode;
        charset = resp.headers.contentType?.charset;
        try {
          cert = resp.certificate;
        } catch (_) {
          cert = null;
        }
        respHeaders = <String, String>{};
        resp.headers.forEach((name, values) {
          final lower = name.toLowerCase();
          respHeaders[lower] = values.join(', ');
          if (lower == 'set-cookie' && engine != null) {
            for (final v in values) {
              engine.addCookie(currentUri.toString(), v);
            }
          }
        });
        if (currentMethod != 'HEAD' &&
            status != HttpStatus.noContent &&
            status != HttpStatus.notModified) {
          bytes = _maybeDecompressBody(
            bytes,
            respHeaders['content-encoding'],
            currentUri,
          );
        }
        } catch (_) {
          _metricsFailures++;
          rethrow;
        } finally {
          _metricsEndNetwork(requestSw, requestBytes);
        }
      }

      if (currentUri.scheme.toLowerCase() == 'https' && cert != null) {
        TlsCertStatus tlsStatus;
        try {
          tlsStatus = _tlsStateStore.recordTlsConnectionSync(
            currentUri.host,
            cert,
            port: proxyEffectivePort(currentUri),
            allowBadCert: _isTlsHostAllowed(
              currentUri.host,
              port: proxyEffectivePort(currentUri),
            ),
          );
        } catch (_) {
          tlsStatus = TlsCertStatus.newCert;
        }
        if (tlsStatus == TlsCertStatus.changed) {
          _dbg('TLS: certificate fingerprint changed for ${currentUri.host}');
        }
        if (tlsStatus == TlsCertStatus.changed && tlsBlockOnCertChange) {
          throw _NonRetryableHttpException(
            'TLS certificate fingerprint changed unexpectedly for '
            '${currentUri.host}',
            uri: currentUri,
          );
        }
      }
      if (currentUri.scheme.toLowerCase() == 'https') {
        _hstsStore.recordFromHeader(
          currentUri.host,
          respHeaders['strict-transport-security'],
        );
      }
      final altSvcHeader = respHeaders['alt-svc'];
      if (altSvcHeader != null && altSvcHeader.trim().isNotEmpty) {
        _altSvcCache.record(currentUri, altSvcHeader);
        _http3RouteManager.applyAltSvcHeader(currentUri, altSvcHeader);
      }

      final location = respHeaders['location'];
      if (RedirectPolicy.isRedirectStatus(status) &&
          location != null &&
          location.trim().isNotEmpty) {
        redirectCount++;
        var nextUri = RedirectPolicy.resolveLocation(
          currentUri,
          location,
          redirectCount: redirectCount,
          maxRedirects: maxRedirects,
        );
        final preserveBody = RedirectPolicy.preservesBody(status);
        final nextMethod = RedirectPolicy.methodAfterRedirect(
          status,
          currentMethod,
        );
        if (!preserveBody) {
          currentBody = null;
          currentBodyBytes = null;
          currentContentType = null;
          dropBodyHeaders = true;
        }
        currentMethod = nextMethod;
        if (nextUri.scheme.toLowerCase() == 'http' &&
            _hstsStore.shouldUpgrade(nextUri.toString())) {
          final upgraded = _hstsStore.upgradeUrl(nextUri.toString());
          if (upgraded != nextUri.toString()) {
            _dbg('HSTS upgrade redirect $nextUri -> $upgraded');
            nextUri = Uri.parse(upgraded);
          }
        }
        currentUri = nextUri;
        _dbg('redirect $status -> $currentUri (hop $redirectCount)');
        continue;
      }

      final meta = _FetchMeta(
        statusCode: status,
        charset: charset,
        headers: respHeaders,
      );
      return (currentUri, bytes, meta);
    }
  }

  static Future<
      ({
        int status,
        Map<String, String> headers,
        Uint8List body,
        String? charset,
      })> _sendViaHttp3(
    HttpClient client,
    BrowserEngine? engine,
    Uri currentUri,
    Http3RouteDecision decision,
    Map<String, String> headers, {
    required String method,
    String? body,
    Uint8List? bodyBytes,
    String? contentType,
    String? accept,
    required int maxBytes,
    required Duration timeout,
    required bool isTopLevel,
    String? pageUrl,
    required bool dropBodyHeaders,
  }) async {
    final provider = http3HandshakeProvider;
    if (provider == null) {
      throw const HttpException('HTTP/3 handshake provider is not configured');
    }
    final connectUri = decision.connectUri;
    if (connectUri == null) {
      throw const HttpException('HTTP/3 routing decision has no connect URI');
    }
    final routeHeaders = <Http3Header>[];
    headers.forEach((k, v) {
      final lower = k.toLowerCase();
      if (lower == 'user-agent' || lower == 'host' || lower == 'cookie') return;
      if (dropBodyHeaders &&
          (lower == 'content-type' ||
              lower == 'content-length' ||
              lower == 'transfer-encoding' ||
              lower == 'expect')) {
        return;
      }
      if (lower == 'connection' ||
          lower == 'keep-alive' ||
          lower == 'proxy-connection' ||
          lower == 'transfer-encoding' ||
          lower == 'upgrade' ||
          lower == 'te' ||
          lower == 'expect') {
        return;
      }
      routeHeaders.add(Http3Header(lower, v));
    });
    final cookie = _cookieHeaderForRequest(
      engine,
      currentUri,
      topLevel: isTopLevel,
      pageUrlOverride: pageUrl,
    );
    if (cookie.isNotEmpty) routeHeaders.add(Http3Header('cookie', cookie));
    bool hasHeader(String name) => routeHeaders.any((h) => h.name == name);
    if (!hasHeader('accept-language')) {
      routeHeaders.add(const Http3Header('accept-language', 'en-US,en;q=0.9'));
    }
    if (!hasHeader('user-agent')) {
      routeHeaders.add(
        Http3Header('user-agent', client.userAgent ?? kBrowserUserAgent),
      );
    }
    if (!hasHeader('accept-encoding')) {
      routeHeaders.add(const Http3Header('accept-encoding', 'gzip'));
    }
    final upperMethod = method.toUpperCase();
    final hasBody = body != null || bodyBytes != null || upperMethod == 'POST';
    Uint8List? data;
    if (hasBody) {
      if (contentType != null) {
        routeHeaders.removeWhere((h) => h.name == 'content-type');
        routeHeaders.add(Http3Header('content-type', contentType));
      } else if (!hasHeader('content-type')) {
        routeHeaders.add(
          const Http3Header(
            'content-type',
            'application/x-www-form-urlencoded',
          ),
        );
      }
      data = bodyBytes ?? Uint8List.fromList(utf8.encode(body ?? ''));
    } else if (accept != null && !hasHeader('accept')) {
      routeHeaders.add(Http3Header('accept', accept));
    }
    final factory = http3ClientFactory ?? defaultHttp3RouteClientFactory;
    final poolKey =
        '${connectUri.toString()}|${currentUri.host}|${currentUri.port}|'
        '$maxBytes|${identityHashCode(factory)}|${identityHashCode(provider)}';
    Http3RouteClient? routeClient;
    bool reusePooled = false;
    try {
      final pooled = _http3ClientPool.remove(poolKey);
      if (pooled != null) {
        if (!pooled.isClosed) {
          routeClient = pooled;
          reusePooled = true;
        } else {
          try {
            await pooled.close();
          } catch (_) {}
        }
      }
      if (routeClient == null) {
        routeClient = await factory(
          connectUri,
          currentUri,
          handshakeProvider: provider,
          timeout: timeout,
          maxBodyBytes: maxBytes,
        ).timeout(timeout);
      }
      final response = await routeClient
          .send(Http3Request(
            method: upperMethod,
            uri: currentUri,
            headers: routeHeaders,
            body: hasBody ? data : null,
          ))
          .timeout(timeout);
      if (response.body.length > maxBytes) {
        // Connection is still healthy; keep it pooled for later requests.
        _putHttp3PooledClient(poolKey, routeClient);
        routeClient = null;
        throw _NonRetryableHttpException(
          'Response body exceeds $maxBytes bytes for $currentUri',
          uri: currentUri,
        );
      }
      final respHeaders = <String, String>{};
      final grouped = <String, List<String>>{};
      for (final h in response.headers) {
        final lower = h.name.toLowerCase();
        grouped.putIfAbsent(lower, () => <String>[]).add(h.value);
      }
      grouped.forEach((name, values) {
        respHeaders[name] = values.join(', ');
        if (name == 'set-cookie' && engine != null) {
          for (final v in values) {
            engine.addCookie(currentUri.toString(), v);
          }
        }
      });
      final charset =
          _charsetFromContentTypeHeader(respHeaders['content-type']);
      final decodedBody = _maybeDecompressBody(
        response.body,
        respHeaders['content-encoding'],
        currentUri,
      );
      _http3RouteManager.markSuccess(currentUri);
      // Keep the established connection alive for subsequent requests.
      _putHttp3PooledClient(poolKey, routeClient);
      routeClient = null;
      return (
        status: response.statusCode,
        headers: respHeaders,
        body: decodedBody,
        charset: charset,
      );
    } catch (error) {
      if (routeClient != null) {
        if (reusePooled) {
          // Evict stale pooled connection.
          try {
            await routeClient.close();
          } catch (_) {}
        } else {
          // Do not pool a client whose request failed.
          try {
            await routeClient.close();
          } catch (_) {}
        }
        routeClient = null;
      }
      rethrow;
    } finally {
      if (routeClient != null) {
        try {
          await routeClient.close();
        } catch (_) {}
      }
    }
  }

  static void _putHttp3PooledClient(String key, Http3RouteClient client) {
    if (client.isClosed) {
      unawaited(client.close().catchError((_) {}));
      return;
    }
    _http3ClientPool.remove(key);
    _http3ClientPool[key] = client;
    while (_http3ClientPool.length > _maxPooledHttp3Clients) {
      final oldestKey = _http3ClientPool.keys.first;
      final oldest = _http3ClientPool.remove(oldestKey);
      if (oldest != null) {
        unawaited(oldest.close().catchError((_) {}));
      }
    }
  }

  static Future<Socks5HttpResponse> _sendThroughSocks(
    HttpClient client,
    BrowserEngine? engine,
    Socks5Endpoint endpoint,
    Uri uri,
    String method,
    String? body,
    Uint8List? bodyBytes,
    String? contentType,
    Map<String, String> headers, {
    String? accept,
    required int maxBytes,
    required Duration timeout,
    required bool isTopLevel,
    String? pageUrl,
    required int redirectCount,
    required bool dropBodyHeaders,
  }) {
    final upperMethod = method.toUpperCase();
    final effectiveHeaders = <String, String>{};
    headers.forEach((k, v) {
      final lower = k.toLowerCase();
      if (lower == 'user-agent') return;
      if (redirectCount > 0 && lower == 'host') return;
      if (dropBodyHeaders &&
          (lower == 'content-type' ||
              lower == 'content-length' ||
              lower == 'transfer-encoding' ||
              lower == 'expect')) {
        return;
      }
      effectiveHeaders[k] = v;
    });
    effectiveHeaders.removeWhere((k, _) => k.toLowerCase() == 'cookie');
    final cookie = _cookieHeaderForRequest(
      engine,
      uri,
      topLevel: isTopLevel,
      pageUrlOverride: pageUrl,
    );
    if (cookie.isNotEmpty) {
      effectiveHeaders['Cookie'] = cookie;
    }
    if (!effectiveHeaders.keys
        .any((k) => k.toLowerCase() == 'accept-language')) {
      effectiveHeaders['Accept-Language'] = 'en-US,en;q=0.9';
    }
    if (!effectiveHeaders.keys.any((k) => k.toLowerCase() == 'user-agent')) {
      effectiveHeaders['User-Agent'] = client.userAgent ?? kBrowserUserAgent;
    }
    final hasBody = body != null || bodyBytes != null || upperMethod == 'POST';
    Uint8List? data;
    if (hasBody) {
      if (contentType != null) {
        effectiveHeaders
            .removeWhere((k, _) => k.toLowerCase() == 'content-type');
        effectiveHeaders['Content-Type'] = contentType;
      } else if (!effectiveHeaders.keys
          .any((k) => k.toLowerCase() == 'content-type')) {
        effectiveHeaders['Content-Type'] = 'application/x-www-form-urlencoded';
      }
      data = bodyBytes ?? Uint8List.fromList(utf8.encode(body ?? ''));
    }
    return const Socks5HttpClient().send(
      proxy: endpoint,
      uri: uri,
      method: upperMethod,
      headers: effectiveHeaders,
      bodyBytes: hasBody ? data : null,
      accept: hasBody ? null : accept,
      maxBytes: maxBytes,
      timeout: timeout,
      onBadCertificate: (certificate, host, port) =>
          _badCertificateCallback(certificate, host, port),
    );
  }
}
