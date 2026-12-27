// Loads dynamic `<script>` and `<link rel="stylesheet">` resources queued by
// page JavaScript in the Rust engine.
//
// The Rust side queues requests (`engine_js_drain_dynamic_assets`) and keeps
// each entry pending until the shell resolves it with the fetched body or an
// error (`engine_js_resolve_dynamic_asset`). This loader drains that queue,
// resolves URLs, fetches through the PageLoader network pipeline (or an
// injected callback for tests), validates block rules/integrity and resolves
// each request back into the JS realm.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../engine/engine.dart';
import 'integrity.dart';
import 'page_loader.dart';
import 'subresource_scheduler.dart';

const int kDynamicAssetMaxBytes = 4 * 1024 * 1024;
const int kDynamicAssetMaxErrorLength = 512;
const int kDynamicAssetDefaultConcurrency = 4;
const int kDynamicAssetDefaultPerHostConcurrency = 6;
const int kDynamicAssetMaxModuleDependencies = 128;
const int kDynamicAssetMaxPumpRounds = 64;

/// One queued dynamic asset request from the engine.
class DynamicAssetRequest {
  final int id;

  /// `script` or `stylesheet`.
  final String kind;
  final String url;
  final bool module;
  final bool async;
  final bool defer;
  final String? integrity;

  /// CSP nonce associated with the dynamically created script element, when
  /// known. The Rust drain does not currently emit it, but callers/future
  /// engine versions (and tests) may provide it in request JSON.
  final String? nonce;

  /// Whether the script that initiated this dynamic load is trusted under CSP
  /// `'strict-dynamic'`. `null` means the engine did not specify; drained
  /// engine assets default to trusted because the engine only executes
  /// CSP-vetted page scripts.
  final bool? initiatorTrusted;

  const DynamicAssetRequest({
    required this.id,
    required this.kind,
    required this.url,
    this.module = false,
    this.async = false,
    this.defer = false,
    this.integrity,
    this.nonce,
    this.initiatorTrusted,
  });

  bool get isStylesheet => kind == 'stylesheet';
  bool get isScript => !isStylesheet;

  @override
  String toString() =>
      'DynamicAssetRequest(id: $id, kind: $kind, url: $url, module: $module)';
}

/// Result of fetching a dynamic asset.
///
/// [url] is the final URL (after redirects) and [bytes] is the main body.
/// For module scripts [moduleGraph] may contain the full graph
/// (`absolute module URL -> source`); any entries other than the main module
/// are registered with `engine.addModule` before resolving.
class DynamicAssetFetchResult {
  final String url;
  final Uint8List bytes;
  final Map<String, String>? moduleGraph;

  /// True when the fetcher already verified the request's SRI metadata (e.g.
  /// PageLoader's module/worker helpers do this against the raw wire bytes).
  final bool integrityChecked;

  DynamicAssetFetchResult({
    this.url = '',
    Uint8List? bytes,
    String? source,
    this.moduleGraph,
    this.integrityChecked = false,
  }) : bytes = bytes ?? Uint8List.fromList(utf8.encode(source ?? ''));

  String get text => utf8.decode(bytes, allowMalformed: true);

  @override
  String toString() =>
      'DynamicAssetFetchResult(url: $url, bytes: ${bytes.length}, '
      'modules: ${moduleGraph?.length ?? 0})';
}

/// Injectable fetch callback.
///
/// [resolvedUrl] is absolute; [pageUrl] is the current document base URL.
typedef DynamicAssetFetcher = Future<DynamicAssetFetchResult?> Function(
  DynamicAssetRequest request,
  String resolvedUrl,
  String pageUrl,
);

class DynamicAssetLoaderStats {
  final int fetched;
  final int resolved;
  final int failed;
  final int pending;
  final int active;

  const DynamicAssetLoaderStats({
    required this.fetched,
    required this.resolved,
    required this.failed,
    required this.pending,
    required this.active,
  });

  @override
  String toString() => 'DynamicAssetLoaderStats(fetched: $fetched, '
      'resolved: $resolved, failed: $failed, pending: $pending, '
      'active: $active)';
}

/// Resolves a page-provided asset URL against [baseUrl]. Only http/https URLs
/// with a host are accepted; returns null for empty/invalid URLs.
String? resolveDynamicAssetUrl(String baseUrl, String rawUrl) {
  var raw = rawUrl.trim();
  if (raw.isEmpty) return null;
  Uri? uri = Uri.tryParse(raw);
  if (uri == null) return null;
  if (!uri.hasScheme) {
    final base = baseUrl.trim();
    if (base.isEmpty) return null;
    final parsedBase = Uri.tryParse(base);
    if (parsedBase == null) return null;
    try {
      uri = parsedBase.resolveUri(uri);
    } catch (_) {
      return null;
    }
  }
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  if (uri.host.isEmpty) return null;
  return uri.replace(scheme: scheme).toString();
}

/// Bounds an error string dispatched to the engine.
String boundDynamicAssetError(
  String message, {
  int maxLength = kDynamicAssetMaxErrorLength,
}) {
  final cleaned = message.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
  final fallback = cleaned.isEmpty ? 'Unknown error' : cleaned;
  if (maxLength <= 0) return '';
  if (fallback.length <= maxLength) return fallback;
  return '${fallback.substring(0, maxLength - 1)}…';
}

String _normalizeForCompare(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return '';
  final withoutFragment = trimmed.split('#').first;
  try {
    final uri = Uri.parse(withoutFragment);
    if (uri.hasScheme) {
      return uri.replace(fragment: '').toString();
    }
  } catch (_) {}
  return withoutFragment;
}

class DynamicAssetLoader {
  final dynamic _engine;
  final BrowserEngine? _browserEngine;
  final DynamicAssetFetcher? _customFetch;
  final Duration pollInterval;
  final int maxConcurrency;
  final int perHostConcurrency;
  final int maxAssetBytes;
  final Map<String, String> headers;
  final void Function(String message)? onLog;

  /// Called after an asset body is delivered to the engine (the resolved
  /// script/stylesheet has run in the page realm and may have mutated state).
  final void Function()? onAssetResolved;
  final int maxPumpRounds;

  String _pageUrl;
  Timer? _timer;
  bool _disposed = false;
  int _epoch = 0;
  Completer<void> _cancelSignal = Completer<void>();
  Future<void>? _pumpFuture;

  final List<DynamicAssetRequest> _queue = <DynamicAssetRequest>[];
  final Set<int> _seenIds = <int>{};
  final Map<Future<void>, int> _activeTaskEpochs = <Future<void>, int>{};
  final Map<Future<void>, String> _activeTaskHosts = <Future<void>, String>{};
  final Map<String, int> _activeHostCounts = <String, int>{};
  SubresourceCancelToken _cancelToken = SubresourceCancelToken();

  int _fetched = 0;
  int _resolved = 0;
  int _failed = 0;
  bool _missingDrainLogged = false;
  bool _missingResolveLogged = false;

  DynamicAssetLoader({
    required dynamic engine,
    String? pageUrl,
    DynamicAssetFetcher? fetch,
    BrowserEngine? pageLoaderEngine,
    this.pollInterval = const Duration(milliseconds: 100),
    this.maxConcurrency = kDynamicAssetDefaultConcurrency,
    this.perHostConcurrency = kDynamicAssetDefaultPerHostConcurrency,
    this.maxAssetBytes = kDynamicAssetMaxBytes,
    Map<String, String> headers = const {},
    this.onLog,
    this.onAssetResolved,
    this.maxPumpRounds = kDynamicAssetMaxPumpRounds,
  })  : assert(maxConcurrency > 0),
        assert(perHostConcurrency > 0),
        assert(maxAssetBytes > 0),
        assert(maxPumpRounds > 0),
        _engine = engine,
        _browserEngine =
            pageLoaderEngine ?? (engine is BrowserEngine ? engine : null),
        _customFetch = fetch,
        _pageUrl = pageUrl?.trim() ?? '',
        headers = Map<String, String>.unmodifiable(headers);

  String get pageUrl => _pageUrl;
  int get fetched => _fetched;
  int get resolved => _resolved;
  int get failed => _failed;
  int get fetchedCount => _fetched;
  int get resolvedCount => _resolved;
  int get failedCount => _failed;
  int get pendingCount => _queue.length;
  int get activeCount => _activeTaskEpochs.length;
  bool get isDisposed => _disposed;
  bool get isTimerActive => _timer != null;

  DynamicAssetLoaderStats get stats => DynamicAssetLoaderStats(
        fetched: _fetched,
        resolved: _resolved,
        failed: _failed,
        pending: _queue.length,
        active: _activeTaskEpochs.length,
      );

  /// Starts the periodic poll timer (disabled for pure manual `pump()` tests).
  void start({String? pageUrl, bool timer = true}) {
    if (_disposed) return;
    if (pageUrl != null) _pageUrl = pageUrl.trim();
    if (timer) {
      _timer?.cancel();
      _timer = Timer.periodic(pollInterval, (_) {
        unawaited(pump());
      });
    }
  }

  void stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  /// Updates the page URL used for relative resolution and PageLoader context.
  void updatePageUrl(String url, {bool reset = false}) {
    final next = url.trim();
    if (next == _pageUrl && !reset) return;
    _pageUrl = next;
    if (reset) cancel();
  }

  void _log(String message) {
    onLog?.call(message);
    try {
      if (Platform.environment['BROWSER_DEBUG'] == '1') {
        stderr.writeln('[dynamic-asset] $message');
      }
    } catch (_) {}
  }

  bool _isCurrent(int epoch) => !_disposed && epoch == _epoch;

  String _currentPageUrl() {
    if (_pageUrl.trim().isNotEmpty) return _pageUrl.trim();
    try {
      final dynamic engine = _engine;
      final dynamic value = engine.currentUrl;
      if (value is String && value.trim().isNotEmpty) return value.trim();
    } catch (_) {}
    return '';
  }

  List<dynamic> _decodeList(dynamic raw) {
    if (raw == null) return const [];
    if (raw is List) return raw;
    if (raw is Iterable) return raw.toList(growable: false);
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return const [];
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is List) return decoded;
      } catch (_) {}
    }
    return const [];
  }

  int? _asInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  bool _asBool(dynamic value) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) {
      final lower = value.trim().toLowerCase();
      return lower == 'true' || lower == '1' || lower == 'yes';
    }
    return false;
  }

  DynamicAssetRequest? _parseRequest(Map<dynamic, dynamic> item) {
    final id = _asInt(item['id']);
    if (id == null) return null;
    final rawKind = '${item['kind'] ?? 'script'}'.trim().toLowerCase();
    final kind =
        (rawKind == 'stylesheet' || rawKind == 'style' || rawKind == 'css')
            ? 'stylesheet'
            : 'script';
    final url = '${item['url'] ?? ''}'.trim();
    final rawIntegrity = item['integrity'];
    final integrity = rawIntegrity == null ? null : '$rawIntegrity'.trim();
    final rawNonce = item['nonce'];
    final nonce = rawNonce == null ? null : '$rawNonce'.trim();
    bool? initiatorTrusted;
    if (item.containsKey('initiatorTrusted')) {
      initiatorTrusted = _asBool(item['initiatorTrusted']);
    } else if (item.containsKey('trusted')) {
      initiatorTrusted = _asBool(item['trusted']);
    }
    return DynamicAssetRequest(
      id: id,
      kind: kind,
      url: url,
      module: _asBool(item['module']),
      async: _asBool(item['async']),
      defer: _asBool(item['defer']),
      integrity: (integrity == null || integrity.isEmpty) ? null : integrity,
      nonce: (nonce == null || nonce.isEmpty) ? null : nonce,
      initiatorTrusted: initiatorTrusted,
    );
  }

  void _drain() {
    dynamic raw;
    try {
      final dynamic engine = _engine;
      raw = engine.jsDrainDynamicAssets();
    } catch (e) {
      if (!_missingDrainLogged) {
        _missingDrainLogged = true;
        _log('jsDrainDynamicAssets unavailable: $e');
      }
      return;
    }
    for (final item in _decodeList(raw)) {
      if (item is! Map) continue;
      final request = _parseRequest(item);
      if (request == null) continue;
      if (_seenIds.contains(request.id)) continue;
      _seenIds.add(request.id);
      _queue.add(request);
    }
  }

  /// Drains pending dynamic assets and processes them with bounded
  /// concurrency. Reentrant calls share the same in-flight pump future.
  Future<void> pump() {
    if (_disposed) return Future<void>.value();
    final existing = _pumpFuture;
    if (existing != null) return existing;
    final future = _runPump();
    _pumpFuture = future;
    unawaited(future.then((_) {
      if (identical(_pumpFuture, future)) _pumpFuture = null;
    }, onError: (_) {
      if (identical(_pumpFuture, future)) _pumpFuture = null;
    }));
    return future;
  }

  Future<void> _runPump() async {
    final epoch = _epoch;
    final signal = _cancelSignal;
    var rounds = 0;
    try {
      while (_isCurrent(epoch)) {
        _drain();
        _schedule(epoch);
        final tasks = _activeTasksFor(epoch);
        if (tasks.isEmpty) break;
        if (rounds++ >= maxPumpRounds) break;
        await Future.any<void>([...tasks, signal.future]);
      }
    } catch (e) {
      _log('Unexpected dynamic asset pump error: $e');
    }
  }

  List<Future<void>> _activeTasksFor(int epoch) {
    final out = <Future<void>>[];
    for (final entry in _activeTaskEpochs.entries) {
      if (entry.value == epoch) out.add(entry.key);
    }
    return out;
  }

  String _hostForRequest(DynamicAssetRequest request) {
    final resolved = resolveDynamicAssetUrl(_currentPageUrl(), request.url);
    if (resolved == null) return '';
    try {
      return Uri.parse(resolved).host.toLowerCase();
    } catch (_) {
      return '';
    }
  }

  void _schedule(int epoch) {
    while (_isCurrent(epoch) &&
        _queue.isNotEmpty &&
        _activeTasksFor(epoch).length < maxConcurrency) {
      int selected = -1;
      String selectedHost = '';
      for (var i = 0; i < _queue.length; i++) {
        final host = _hostForRequest(_queue[i]);
        if ((_activeHostCounts[host] ?? 0) < perHostConcurrency) {
          selected = i;
          selectedHost = host;
          break;
        }
      }
      if (selected < 0) break;
      final request = _queue.removeAt(selected);
      final completer = Completer<void>();
      final task = completer.future;
      _activeTaskEpochs[task] = epoch;
      _activeTaskHosts[task] = selectedHost;
      _activeHostCounts[selectedHost] =
          (_activeHostCounts[selectedHost] ?? 0) + 1;
      () async {
        try {
          await _processRequest(request, epoch);
        } catch (e) {
          if (_isCurrent(epoch)) {
            _fail(request, 'Unexpected error: $e', epoch);
          }
        } finally {
          _activeTaskEpochs.remove(task);
          final host = _activeTaskHosts.remove(task);
          if (host != null) {
            final remaining = (_activeHostCounts[host] ?? 0) - 1;
            if (remaining <= 0) {
              _activeHostCounts.remove(host);
            } else {
              _activeHostCounts[host] = remaining;
            }
          }
          if (!completer.isCompleted) completer.complete();
        }
      }();
    }
  }

  bool _shouldBlock(String url, String kind) {
    try {
      final dynamic engine = _engine;
      final dynamic result = engine.shouldBlock(url, kind);
      if (result is bool) return result;
      if (result is num) return result != 0;
      return result == true;
    } catch (_) {
      return false;
    }
  }

  bool _addModule(String url, String source) {
    try {
      final dynamic engine = _engine;
      final dynamic result = engine.addModule(url, source);
      return result != false;
    } catch (_) {
      return false;
    }
  }

  bool _deliver(
    int id, {
    required bool ok,
    String? finalUrl,
    String? source,
    String? error,
  }) {
    if (_disposed) return false;
    try {
      final dynamic engine = _engine;
      engine.jsResolveDynamicAsset(
        id: id,
        ok: ok,
        finalUrl: finalUrl,
        source: source,
        error: error,
      );
      return true;
    } catch (e) {
      if (!_missingResolveLogged) {
        _missingResolveLogged = true;
        _log('jsResolveDynamicAsset unavailable: $e');
      }
      return false;
    }
  }

  void _succeed(
    DynamicAssetRequest request, {
    required String finalUrl,
    required String source,
    required int epoch,
  }) {
    if (!_isCurrent(epoch)) return;
    final delivered = _deliver(
      request.id,
      ok: true,
      finalUrl: finalUrl,
      source: source,
    );
    if (delivered) {
      _resolved++;
      try {
        onAssetResolved?.call();
      } catch (e) {
        _log('onAssetResolved callback failed: $e');
      }
    } else {
      _failed++;
    }
  }

  void _fail(DynamicAssetRequest request, String message, int epoch) {
    if (!_isCurrent(epoch)) return;
    final bounded = boundDynamicAssetError(message);
    _failed++;
    _deliver(request.id, ok: false, error: bounded);
    _log('Failed ${request.kind} ${request.url}: $bounded');
  }

  String? _findMainModuleKey(Map<String, String> graph, String resolvedUrl) {
    if (graph.containsKey(resolvedUrl)) return resolvedUrl;
    final normalized = _normalizeForCompare(resolvedUrl);
    for (final key in graph.keys) {
      if (_normalizeForCompare(key) == normalized) return key;
    }
    return graph.isEmpty ? null : graph.keys.first;
  }

  Future<DynamicAssetFetchResult?> _fetchAsset(
    DynamicAssetRequest request,
    String resolvedUrl,
    String pageUrl,
    SubresourceCancelToken cancelToken,
  ) {
    final custom = _customFetch;
    if (custom != null) {
      return custom(request, resolvedUrl, pageUrl);
    }
    return _defaultFetch(request, resolvedUrl, pageUrl, cancelToken);
  }

  /// Default network path backed by PageLoader helpers.
  ///
  /// A future `PageLoader.fetchDynamicAsset` helper can be passed through the
  /// [DynamicAssetFetcher] constructor callback without changing this class.
  Future<DynamicAssetFetchResult?> _defaultFetch(
    DynamicAssetRequest request,
    String resolvedUrl,
    String pageUrl,
    SubresourceCancelToken cancelToken,
  ) async {
    final engine = _browserEngine;
    if (engine == null) {
      _log('No BrowserEngine available for default dynamic asset fetch');
      return null;
    }
    final effectivePageUrl = pageUrl.isNotEmpty ? pageUrl : resolvedUrl;
    // Requests drained from the engine were initiated by page scripts that
    // the loader already vetted (including CSP nonces/trust). Explicit request
    // metadata (`initiatorTrusted: false`) can still mark a load untrusted.
    final initiatorTrusted = request.initiatorTrusted ?? true;
    if (request.isStylesheet) {
      final bytes = await PageLoader.fetchResource(
        engine,
        resolvedUrl,
        kind: 'stylesheet',
        referer: effectivePageUrl,
        headers: headers,
        maxBytes: maxAssetBytes,
        cancelToken: cancelToken,
      );
      if (bytes == null) return null;
      return DynamicAssetFetchResult(url: resolvedUrl, bytes: bytes);
    }
    if (request.module) {
      final integrity = request.integrity?.trim() ?? '';
      final hasIntegrity = integrity.isNotEmpty;
      final graph = await PageLoader.fetchModuleGraphForWorker(
        resolvedUrl,
        engine: engine,
        pageUrl: effectivePageUrl,
        headers: headers,
        integrity: hasIntegrity ? {resolvedUrl: integrity} : null,
        nonce: request.nonce,
        initiatorTrusted: initiatorTrusted,
        cancelToken: cancelToken,
      );
      if (graph.isEmpty) return null;
      final mainKey = _findMainModuleKey(graph, resolvedUrl);
      if (mainKey == null) return null;
      final mainSource = graph[mainKey] ?? '';
      return DynamicAssetFetchResult(
        url: mainKey,
        source: mainSource,
        moduleGraph: graph,
        integrityChecked: hasIntegrity,
      );
    }
    final source = await PageLoader.fetchWorkerScript(
      resolvedUrl,
      engine: engine,
      pageUrl: effectivePageUrl,
      headers: headers,
      integrity: request.integrity,
      maxBytes: maxAssetBytes,
      nonce: request.nonce,
      initiatorTrusted: initiatorTrusted,
      cancelToken: cancelToken,
    );
    if (source == null) return null;
    final hasIntegrity = (request.integrity?.trim() ?? '').isNotEmpty;
    return DynamicAssetFetchResult(
      url: resolvedUrl,
      source: source,
      integrityChecked: hasIntegrity,
    );
  }

  Future<void> _processRequest(DynamicAssetRequest request, int epoch) async {
    if (!_isCurrent(epoch)) return;
    final cancelToken = _cancelToken;
    final pageUrl = _currentPageUrl();
    final resolvedUrl = resolveDynamicAssetUrl(pageUrl, request.url);
    if (resolvedUrl == null) {
      _fail(
        request,
        request.url.isEmpty
            ? 'Empty dynamic asset URL'
            : 'Invalid or unsupported URL: ${request.url}',
        epoch,
      );
      return;
    }
    final blockKind = request.isStylesheet ? 'stylesheet' : 'script';
    if (_shouldBlock(resolvedUrl, blockKind)) {
      _fail(request, 'Blocked by extension rule', epoch);
      return;
    }

    DynamicAssetFetchResult? result;
    try {
      result = await _fetchAsset(request, resolvedUrl, pageUrl, cancelToken);
    } catch (e) {
      if (_isCurrent(epoch)) {
        _fail(request, 'Fetch failed: $e', epoch);
      }
      return;
    }
    if (!_isCurrent(epoch)) return;
    if (result == null) {
      _fail(request, 'Failed to load resource', epoch);
      return;
    }

    var finalUrl = resolvedUrl;
    final resultUrl = result.url.trim();
    if (resultUrl.isNotEmpty) {
      final resolvedResult = resolveDynamicAssetUrl(pageUrl, resultUrl);
      if (resolvedResult != null) finalUrl = resolvedResult;
    }

    if (result.bytes.length > maxAssetBytes) {
      _fail(
        request,
        'Asset exceeds maximum size ($maxAssetBytes bytes)',
        epoch,
      );
      return;
    }

    if (!result.integrityChecked) {
      final integrity = request.integrity?.trim() ?? '';
      if (integrity.isNotEmpty) {
        final verification = verifySri(result.bytes, integrity);
        if (!verification.ok) {
          _fail(
              request, 'Integrity check failed: ${verification.error}', epoch);
          return;
        }
      }
    }
    if (!_isCurrent(epoch)) return;

    _fetched++;
    final source = utf8.decode(result.bytes, allowMalformed: true);
    if (request.isStylesheet) {
      _succeed(request, finalUrl: finalUrl, source: source, epoch: epoch);
      return;
    }

    if (request.module) {
      final graph = result.moduleGraph;
      if (graph != null && graph.isNotEmpty) {
        final mainNorm = _normalizeForCompare(finalUrl);
        var registered = 0;
        for (final entry in graph.entries) {
          if (_normalizeForCompare(entry.key) == mainNorm) continue;
          if (registered >= kDynamicAssetMaxModuleDependencies) {
            _log('Module graph truncated at '
                '$kDynamicAssetMaxModuleDependencies dependencies');
            break;
          }
          final depBytes = utf8.encode(entry.value);
          if (depBytes.length > maxAssetBytes) {
            _log('Skipping oversized module dependency ${entry.key}');
            continue;
          }
          if (!_addModule(entry.key, entry.value)) {
            _log('Engine rejected addModule for ${entry.key}');
          }
          registered++;
        }
      }
    }
    _succeed(request, finalUrl: finalUrl, source: source, epoch: epoch);
  }

  /// Cancels pending work and ignores in-flight fetch completions. The loader
  /// can be reused after updating the page URL, or disposed.
  void cancel() {
    if (_disposed) return;
    _epoch++;
    final signal = _cancelSignal;
    _cancelSignal = Completer<void>();
    if (!signal.isCompleted) signal.complete();
    final token = _cancelToken;
    _cancelToken = SubresourceCancelToken();
    token.cancel('navigation');
    _timer?.cancel();
    _timer = null;
    _queue.clear();
    _seenIds.clear();
    final cancelledEpoch = _epoch;
    _activeTaskEpochs
        .removeWhere((_, taskEpoch) => taskEpoch != cancelledEpoch);
    _activeTaskHosts.clear();
    _activeHostCounts.clear();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _epoch++;
    final signal = _cancelSignal;
    _cancelSignal = Completer<void>();
    if (!signal.isCompleted) signal.complete();
    final token = _cancelToken;
    _cancelToken = SubresourceCancelToken();
    token.cancel('dispose');
    _timer?.cancel();
    _timer = null;
    _queue.clear();
    _seenIds.clear();
    _activeTaskEpochs.clear();
    _activeTaskHosts.clear();
    _activeHostCounts.clear();
    _pumpFuture = null;
  }
}
