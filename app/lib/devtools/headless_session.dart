// Standalone headless BrowserEngine session for the MCP bridge / CLI.
//
// Owns a BrowserEngine + PageLoader document pipeline with simple multi-tab
// state, DOM interactions and network logging. No Flutter dependency.

import 'dart:async';
import 'dart:convert';

import '../engine/engine.dart';
import '../net/page_loader.dart';
import 'mcp_tools.dart';

class _HeadlessPage {
  final String url;
  final String title;
  final String html;
  final String css;
  final String baseUrl;
  final int statusCode;
  final Map<String, String> modules;
  final String method;
  final String? postBody;
  final String? postContentType;

  const _HeadlessPage({
    required this.url,
    required this.title,
    required this.html,
    required this.css,
    required this.baseUrl,
    required this.statusCode,
    this.modules = const <String, String>{},
    this.method = 'GET',
    this.postBody,
    this.postContentType,
  });
}

class _HeadlessTab {
  final List<_HeadlessPage> history;
  int index = 0;

  _HeadlessTab({required this.history});

  _HeadlessPage get page => history[index];
}

const _HeadlessPage _blankHeadlessPage = _HeadlessPage(
  url: 'about:blank',
  title: 'New Tab',
  html: '<html><body></body></html>',
  css: '',
  baseUrl: '',
  statusCode: 0,
);

class HeadlessBrowserSession extends McpBrowserSession {
  final BrowserEngine _engine;
  final bool _ownsEngine;
  double viewportWidth;
  double viewportHeight;
  final Duration navigationTimeout;
  final Map<String, String> headers;
  final int _maxNetworkEntries;

  /// Optional host screenshot hook. When null, `browser_screenshot` returns an
  /// honest error because the headless engine has no rendering surface.
  Future<Map<String, dynamic>> Function({required String format})?
      screenshotCallback;

  final List<_HeadlessTab> _tabs = <_HeadlessTab>[];
  int _activeTab = 0;
  final List<Map<String, dynamic>> _networkLog = <Map<String, dynamic>>[];
  final Map<String, String> _newDocumentScripts = <String, String>{};
  int _newDocumentScriptCounter = 0;
  EngineScene? _scene;
  double _scrollX = 0;
  double _scrollY = 0;
  bool _closed = false;

  @override
  bool get supportsRequestInterception => true;

  @override
  bool get supportsNewDocumentScripts => true;

  HeadlessBrowserSession({
    BrowserEngine? engine,
    this.viewportWidth = 1024,
    this.viewportHeight = 768,
    this.navigationTimeout = const Duration(seconds: 25),
    this.headers = const <String, String>{},
    this.screenshotCallback,
    int maxNetworkEntries = 120,
  })  : _engine = engine ?? BrowserEngine.open(),
        _ownsEngine = engine == null,
        _maxNetworkEntries = maxNetworkEntries < 1 ? 1 : maxNetworkEntries {
    _tabs.add(_HeadlessTab(history: <_HeadlessPage>[_blankHeadlessPage]));
    _engine.setViewport(viewportWidth, viewportHeight);
    _renderCurrentPage();
  }

  @override
  String get adapterName => 'headless-engine';

  _HeadlessTab get _tab => _tabs[_activeTab];
  _HeadlessPage get _page => _tab.page;

  String get _currentBaseUrl {
    final p = _page;
    return p.baseUrl.isNotEmpty ? p.baseUrl : p.url;
  }

  String? _resolveUrl(String base, String raw) {
    final s = raw.trim();
    if (s.isEmpty ||
        s.startsWith('#') ||
        s.toLowerCase().startsWith('javascript:')) {
      return null;
    }
    try {
      final baseUri = Uri.tryParse(base);
      if (baseUri == null) return null;
      final resolved = baseUri.resolve(s);
      if (resolved.scheme != 'http' && resolved.scheme != 'https') {
        return null;
      }
      return resolved.toString();
    } catch (_) {
      return null;
    }
  }

  void _renderCurrentPage({bool applyNewDocumentScripts = true}) {
    final page = _page;
    _engine.setViewport(viewportWidth, viewportHeight);
    _engine.clearStylesheets();
    _engine.clearModules();
    for (final mod in page.modules.entries) {
      _engine.addModule(mod.key, mod.value);
    }
    _engine.setUrl(page.url);
    // Keep externally fetched CSS in a DOM <style> element for the headless
    // session so both layout and JS CSSOM/getComputedStyle see the same rules
    // (the normal shell uses engine.addStylesheet for layout-only CSS).
    var html = page.html;
    if (page.css.isNotEmpty) {
      final safeCss = page.css.replaceAll(
          RegExp('</style', caseSensitive: false), '<\\/style');
      final styleTag = '<style data-rb-headless-css>$safeCss</style>';
      final headRe = RegExp('<head\\b[^>]*>', caseSensitive: false);
      final m = headRe.firstMatch(html);
      if (m != null) {
        html = html.substring(0, m.end) + styleTag + html.substring(m.end);
      } else {
        html = '$styleTag$html';
      }
    }
    try {
      _scene = _engine.loadHtml(html);
    } catch (e) {
      throw McpToolException('Failed to render page ${page.url}: $e');
    }
    final ua = userAgentOverride;
    if (ua != null && ua.isNotEmpty) {
      try {
        _engine.jsEval(
            '(function(){try{Object.defineProperty(navigator,"userAgent",'
            '{value:${jsonEncode(ua)},configurable:true});}catch(_){}})()');
      } catch (_) {}
    }
    if (applyNewDocumentScripts && !scriptExecutionDisabled) {
      for (final source in _newDocumentScripts.values) {
        try {
          _engine.jsEval(source);
        } catch (_) {}
      }
    }
  }

  Map<String, String> _requestHeaders({Map<String, String>? extra}) {
    final ua = userAgentOverride;
    return <String, String>{
      ...headers,
      if (ua != null && ua.isNotEmpty) 'User-Agent': ua,
      if (extra != null) ...extra,
    };
  }

  Future<Map<String, dynamic>> _pauseRequest({
    required String url,
    required String method,
    required String resourceType,
    Map<String, String>? headers,
    String? postData,
  }) async {
    final handler = requestPausedHandler;
    if (handler == null) return <String, dynamic>{'action': 'continue'};
    try {
      final decision = await handler(<String, dynamic>{
        'url': url,
        'method': method,
        'resourceType': resourceType,
        'headers': <String, dynamic>{...?headers},
        if (postData != null && postData.isNotEmpty) 'postData': postData,
      });
      if (decision['action'] is String) {
        return Map<String, dynamic>.from(decision);
      }
    } catch (_) {
      // Interception failures should not wedge navigation/fetch.
    }
    return <String, dynamic>{'action': 'continue'};
  }

  String _titleFromHtml(String html) {
    final match = RegExp(r'<title[^>]*>([\s\S]*?)</title\s*>',
            caseSensitive: false)
        .firstMatch(html);
    if (match == null) return '';
    return decodeHtmlEntities(match.group(1) ?? '').trim();
  }

  Map<String, String> _decisionHeaders(Object? raw) {
    final out = <String, String>{};
    if (raw is Map) {
      raw.forEach((key, value) => out['$key'] = '$value');
    } else if (raw is List) {
      for (final item in raw) {
        if (item is Map && item['name'] != null) {
          out['${item['name']}'] = '${item['value'] ?? ''}';
        }
      }
    }
    return out;
  }

  Map<String, dynamic> _pageResult(_HeadlessPage page, String action) {
    return <String, dynamic>{
      'ok': true,
      'action': action,
      'url': page.url,
      'title': page.title,
      'statusCode': page.statusCode,
      'boxCount': _scene?.boxes.length ?? 0,
      'scrollX': _scrollX,
      'scrollY': _scrollY,
    };
  }

  void _logNetwork({
    required String url,
    required String method,
    required int status,
    required int ms,
    required int size,
    required String type,
    String? error,
  }) {
    _networkLog.insert(0, <String, dynamic>{
      'url': url,
      'method': method,
      'status': status,
      'ms': ms,
      'size': size,
      'type': type,
      'time': DateTime.now().toIso8601String(),
      if (error != null) 'error': error,
    });
    if (_networkLog.length > _maxNetworkEntries) {
      _networkLog.removeRange(_maxNetworkEntries, _networkLog.length);
    }
  }

  Future<_HeadlessPage> _loadUrl(
    String url, {
    String method = 'GET',
    String? body,
    String? contentType,
  }) async {
    final sw = Stopwatch()..start();
    var requestUrl = url;
    var requestMethod = method;
    var requestBody = body;
    var requestHeaders = _requestHeaders();
    final paused = await _pauseRequest(
      url: requestUrl,
      method: requestMethod,
      resourceType: 'Document',
      headers: requestHeaders,
      postData: requestBody,
    );
    final action = '${paused['action'] ?? 'continue'}';
    if (action == 'fail') {
      final reason = '${paused['errorReason'] ?? 'Failed'}';
      final message = 'Request failed: $reason';
      _logNetwork(
          url: url,
          method: method,
          status: 0,
          ms: sw.elapsedMilliseconds,
          size: 0,
          type: 'document',
          error: message);
      throw McpToolException('$message: $url');
    }
    if (action == 'fulfill') {
      final status = (paused['statusCode'] as num?)?.toInt() ?? 200;
      final html = '${paused['body'] ?? ''}';
      final title = _titleFromHtml(html);
      _logNetwork(
        url: requestUrl,
        method: requestMethod,
        status: status,
        ms: sw.elapsedMilliseconds,
        size: html.length,
        type: 'document',
      );
      return _HeadlessPage(
        url: requestUrl,
        title: title,
        html: html,
        css: '',
        baseUrl: requestUrl,
        statusCode: status,
        method: requestMethod,
        postBody: requestBody,
        postContentType: contentType,
      );
    }
    if (action == 'continue') {
      final overrideUrl = '${paused['url'] ?? ''}'.trim();
      if (overrideUrl.isNotEmpty) requestUrl = overrideUrl;
      final overrideMethod = '${paused['method'] ?? ''}'.trim();
      if (overrideMethod.isNotEmpty) requestMethod = overrideMethod.toUpperCase();
      final overrideBody = paused['postData'];
      if (overrideBody is String) requestBody = overrideBody;
      final overrideHeaders = _decisionHeaders(paused['headers']);
      if (overrideHeaders.isNotEmpty) {
        requestHeaders = <String, String>{
          ...requestHeaders,
          ...overrideHeaders,
        };
      }
    }
    try {
      final loaded = await PageLoader.fetch(
        _engine,
        requestUrl,
        method: requestMethod,
        body: requestBody,
        contentType: contentType,
        headers: requestHeaders,
      ).timeout(navigationTimeout);
      _logNetwork(
        url: loaded.finalUrl,
        method: requestMethod,
        status: loaded.statusCode,
        ms: sw.elapsedMilliseconds,
        size: loaded.html.length + loaded.css.length,
        type: 'document',
      );
      return _HeadlessPage(
        url: loaded.finalUrl,
        title: loaded.title,
        html: loaded.html,
        css: loaded.css,
        baseUrl: loaded.baseUrl.isNotEmpty ? loaded.baseUrl : loaded.finalUrl,
        statusCode: loaded.statusCode,
        modules: loaded.modules,
        method: requestMethod,
        postBody: requestBody,
        postContentType: contentType,
      );
    } on TimeoutException {
      final message =
          'Navigation timed out after ${navigationTimeout.inMilliseconds} ms';
      _logNetwork(
          url: url,
          method: method,
          status: 0,
          ms: sw.elapsedMilliseconds,
          size: 0,
          type: 'document',
          error: message);
      throw McpToolException('$message: $url');
    } catch (e) {
      _logNetwork(
          url: url,
          method: method,
          status: 0,
          ms: sw.elapsedMilliseconds,
          size: 0,
          type: 'document',
          error: '$e');
      throw McpToolException('Navigation failed for $url: $e');
    }
  }

  Future<Map<String, dynamic>> _navigateInternal(
    String url, {
    String method = 'GET',
    String? body,
    String? contentType,
    bool pushHistory = true,
  }) async {
    if (_closed) throw const McpToolException('Session is closed');
    final trimmed = url.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      throw const McpToolException(
          'URL must be an absolute http:// or https:// URL');
    }
    if (_engine.shouldBlock(trimmed, 'document')) {
      throw McpToolException('Blocked by extension rule: $trimmed');
    }
    final page = await _loadUrl(trimmed,
        method: method, body: body, contentType: contentType);
    final tab = _tab;
    if (pushHistory) {
      if (tab.history.length > tab.index + 1) {
        tab.history.removeRange(tab.index + 1, tab.history.length);
      }
      tab.history.add(page);
      tab.index = tab.history.length - 1;
    } else {
      if (tab.history.isEmpty) {
        tab.history.add(page);
        tab.index = 0;
      } else {
        tab.history[tab.index] = page;
      }
    }
    _scrollX = 0;
    _scrollY = 0;
    _renderCurrentPage();
    await _pumpEngineRequests();
    _scene = _engine.sceneJson();
    return _pageResult(page, 'navigated');
  }

  @override
  Future<Map<String, dynamic>> navigate(String url) =>
      _navigateInternal(url);

  @override
  Future<Map<String, dynamic>> back() async {
    final tab = _tab;
    if (tab.index <= 0) {
      throw const McpToolException('No earlier history entry');
    }
    tab.index--;
    _scrollX = 0;
    _scrollY = 0;
    _renderCurrentPage();
    await _pumpEngineRequests();
    _scene = _engine.sceneJson();
    return _pageResult(tab.page, 'back');
  }

  @override
  Future<Map<String, dynamic>> forward() async {
    final tab = _tab;
    if (tab.index >= tab.history.length - 1) {
      throw const McpToolException('No forward history entry');
    }
    tab.index++;
    _scrollX = 0;
    _scrollY = 0;
    _renderCurrentPage();
    await _pumpEngineRequests();
    _scene = _engine.sceneJson();
    return _pageResult(tab.page, 'forward');
  }

  @override
  Future<Map<String, dynamic>> reload() async {
    if (_closed) throw const McpToolException('Session is closed');
    final page = _page;
    if (page.url == 'about:blank' || page.url.isEmpty) {
      _renderCurrentPage();
      _scene = _engine.sceneJson();
      return _pageResult(page, 'reload');
    }
    if (_engine.shouldBlock(page.url, 'document')) {
      throw McpToolException('Blocked by extension rule: ${page.url}');
    }
    final fresh = await _loadUrl(
      page.url,
      method: page.method,
      body: page.postBody,
      contentType: page.postContentType,
    );
    final tab = _tab;
    tab.history[tab.index] = fresh;
    _scrollX = 0;
    _scrollY = 0;
    _renderCurrentPage();
    await _pumpEngineRequests();
    _scene = _engine.sceneJson();
    return _pageResult(fresh, 'reload');
  }

  Future<void> _pumpEngineRequests() async {
    for (var round = 0; round < 8; round++) {
      final raw = _engine.jsDrainRequests();
      if (raw.trim().isEmpty) break;
      List<dynamic> requests;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! List) break;
        requests = decoded;
      } catch (_) {
        break;
      }
      if (requests.isEmpty) break;
      final base = _currentBaseUrl;
      var handled = 0;
      for (final item in requests) {
        if (item is! Map) continue;
        final id = (item['id'] as num?)?.toInt() ?? 0;
        final rawUrl = '${item['url'] ?? ''}'.trim();
        final method = '${item['method'] ?? 'GET'}'.toUpperCase();
        final body = '${item['body'] ?? ''}';
        final resolved = _resolveUrl(base, rawUrl);
        if (resolved == null || _engine.shouldBlock(resolved, 'xhr')) {
          _engine.jsResolveRequest(id, 0, '',
              error: 'Blocked by extension rule or invalid URL');
          _logNetwork(
            url: rawUrl,
            method: method,
            status: 0,
            ms: 0,
            size: 0,
            type: 'fetch',
            error: 'blocked',
          );
          continue;
        }
        final sw = Stopwatch()..start();
        try {
          final reqHeaders = <String, String>{};
          final h = item['headers'];
          if (h is Map) {
            h.forEach((k, v) => reqHeaders['$k'] = '$v');
          }
          var effectiveUrl = resolved;
          var effectiveMethod = method;
          var effectiveBody = method == 'GET' ? '' : body;
          var effectiveHeaders =
              _requestHeaders(extra: reqHeaders);
          final paused = await _pauseRequest(
            url: effectiveUrl,
            method: effectiveMethod,
            resourceType: 'Fetch',
            headers: effectiveHeaders,
            postData: effectiveMethod == 'GET' ? null : effectiveBody,
          );
          final action = '${paused['action'] ?? 'continue'}';
          if (action == 'fail') {
            final reason = '${paused['errorReason'] ?? 'Failed'}';
            _engine.jsResolveRequest(id, 0, '', error: 'Request failed: $reason');
            _logNetwork(
              url: effectiveUrl,
              method: effectiveMethod,
              status: 0,
              ms: sw.elapsedMilliseconds,
              size: 0,
              type: 'fetch',
              error: reason,
            );
            continue;
          }
          if (action == 'fulfill') {
            final status = (paused['statusCode'] as num?)?.toInt() ?? 200;
            final responseBody = '${paused['body'] ?? ''}';
            _engine.jsResolveRequest(id, status, responseBody);
            _logNetwork(
              url: effectiveUrl,
              method: effectiveMethod,
              status: status,
              ms: sw.elapsedMilliseconds,
              size: responseBody.length,
              type: 'fetch',
            );
            handled++;
            continue;
          }
          if (action == 'continue') {
            final overrideUrl = '${paused['url'] ?? ''}'.trim();
            if (overrideUrl.isNotEmpty) effectiveUrl = overrideUrl;
            final overrideMethod = '${paused['method'] ?? ''}'.trim();
            if (overrideMethod.isNotEmpty) {
              effectiveMethod = overrideMethod.toUpperCase();
            }
            final overrideBody = paused['postData'];
            if (overrideBody is String) effectiveBody = overrideBody;
            final overrideHeaders = _decisionHeaders(paused['headers']);
            if (overrideHeaders.isNotEmpty) {
              effectiveHeaders = <String, String>{
                ...effectiveHeaders,
                ...overrideHeaders,
              };
            }
          }
          final res = await PageLoader.send(
            _engine,
            effectiveUrl,
            method: effectiveMethod,
            body: effectiveMethod == 'GET' ? null : effectiveBody,
            headers: effectiveHeaders,
          );
          _engine.jsResolveRequest(id, res.status, res.body);
          _logNetwork(
            url: res.url,
            method: effectiveMethod,
            status: res.status,
            ms: sw.elapsedMilliseconds,
            size: res.body.length,
            type: 'fetch',
          );
          handled++;
        } catch (e) {
          _engine.jsResolveRequest(id, 0, '', error: '$e');
          _logNetwork(
            url: resolved,
            method: method,
            status: 0,
            ms: sw.elapsedMilliseconds,
            size: 0,
            type: 'fetch',
            error: '$e',
          );
        }
      }
      if (handled == 0) break;
      _scene = _engine.sceneJson();
    }
    _scene = _engine.sceneJson();
  }

  Future<String?> _drainQueuedNavigation() async {
    if (_closed) return null;
    final base = _currentBaseUrl;
    final subsRaw = _engine.jsDrainSubmissions();
    if (subsRaw.trim().isNotEmpty) {
      List<dynamic> subs;
      try {
        final decoded = jsonDecode(subsRaw);
        subs = decoded is List ? decoded : const <dynamic>[];
      } catch (_) {
        subs = const <dynamic>[];
      }
      for (final item in subs.reversed) {
        if (item is! Map) continue;
        final rawUrl = '${item['url'] ?? ''}'.trim();
        final resolved = _resolveUrl(base, rawUrl);
        if (resolved == null) continue;
        final method = '${item['method'] ?? 'GET'}'.toUpperCase();
        if (method == 'POST') {
          await _navigateInternal(
            resolved,
            method: 'POST',
            body: '${item['body'] ?? ''}',
            contentType: item['enctype'] as String?,
          );
        } else {
          await _navigateInternal(resolved);
        }
        return _page.url;
      }
    }
    final navRaw = _engine.jsDrainNavigations();
    if (navRaw.trim().isEmpty) return null;
    List<dynamic> navs;
    try {
      final decoded = jsonDecode(navRaw);
      navs = decoded is List ? decoded : const <dynamic>[];
    } catch (_) {
      navs = const <dynamic>[];
    }
    String? target;
    for (final item in navs) {
      final resolved = _resolveUrl(base, '$item');
      if (resolved != null) target = resolved;
    }
    if (target != null && target != _page.url) {
      await _navigateInternal(target);
      return _page.url;
    }
    return null;
  }

  @override
  Future<Map<String, dynamic>> evaluate(String script) async {
    if (_closed) throw const McpToolException('Session is closed');
    if (scriptExecutionDisabled) {
      return <String, dynamic>{
        'result': '',
        'logs': <String>[],
        'error': 'Script execution is disabled',
      };
    }
    final data = evaluateOnEngine(_engine, script);
    _scene = _engine.sceneJson();
    await _pumpEngineRequests();
    final navigatedTo = await _drainQueuedNavigation();
    if (navigatedTo != null) {
      data['navigatedTo'] = navigatedTo;
      data['url'] = _page.url;
      data['title'] = _page.title;
    }
    return data;
  }

  @override
  Future<int> pumpEventLoop() async {
    if (_closed) return 0;
    var ran = 0;
    final wait = _engine.jsNextTimerMs();
    if (wait >= 0 && wait > 0) {
      final ms = wait < 10 ? wait.ceil() : 10;
      await Future<void>.delayed(Duration(milliseconds: ms < 1 ? 1 : ms));
    }
    final timers = _engine.jsRunTimers();
    if (timers > 0) ran += timers;
    await _pumpEngineRequests();
    await _drainQueuedNavigation();
    _scene = _engine.sceneJson();
    return ran;
  }

  @override
  Future<Map<String, dynamic>> click({
    String? selector,
    double? x,
    double? y,
  }) async {
    if (_closed) throw const McpToolException('Session is closed');
    if (selector != null) {
      final res = clickSelectorWithEngine(_engine, selector);
      if (res['clicked'] != true) {
        throw McpToolException(
            '${res['error'] ?? 'Click failed for selector: $selector'}');
      }
      _scene = _engine.sceneJson();
      await _pumpEngineRequests();
      final navigatedTo = await _drainQueuedNavigation();
      return <String, dynamic>{
        'clicked': true,
        'selector': selector,
        if (navigatedTo != null) 'navigatedTo': navigatedTo,
        'url': _page.url,
        'title': _page.title,
      };
    }
    if (x == null || y == null) {
      throw const McpToolException('Click requires selector or both x and y');
    }
    final scene = _scene ?? _engine.sceneJson();
    final docX = x + _scrollX;
    final docY = y + _scrollY;
    final box = findSceneBoxAtPoint(scene, docX, docY);
    if (box == null) {
      throw McpToolException(
          'No interactive scene box at ${x.toStringAsFixed(1)},${y.toStringAsFixed(1)}');
    }
    _engine.jsClick(box.domId);
    _scene = _engine.sceneJson();
    await _pumpEngineRequests();
    final navigatedTo = await _drainQueuedNavigation();
    return <String, dynamic>{
      'clicked': true,
      'domId': box.domId,
      'kind': box.kind,
      'point': <String, dynamic>{'x': x, 'y': y},
      if (navigatedTo != null) 'navigatedTo': navigatedTo,
      'url': _page.url,
      'title': _page.title,
    };
  }

  @override
  Future<Map<String, dynamic>> typeText({
    String? selector,
    required String text,
    bool submit = false,
  }) async {
    if (_closed) throw const McpToolException('Session is closed');
    final res = typeIntoEngine(_engine,
        selector: selector, text: text, submit: submit);
    if (res['ok'] != true) {
      throw McpToolException('${res['error'] ?? 'Typing failed'}');
    }
    _scene = _engine.sceneJson();
    await _pumpEngineRequests();
    final navigatedTo = await _drainQueuedNavigation();
    return <String, dynamic>{
      ...res,
      if (navigatedTo != null) 'navigatedTo': navigatedTo,
      'url': _page.url,
      'title': _page.title,
    };
  }

  @override
  Future<Map<String, dynamic>> setValue({
    required String selector,
    required String value,
  }) =>
      typeText(selector: selector, text: value, submit: false);

  @override
  Future<Map<String, dynamic>> scroll({
    required double dx,
    required double dy,
  }) async {
    if (_closed) throw const McpToolException('Session is closed');
    final out = _engine.jsEval(
        '(function(){try{window.scrollBy($dx,$dy);'
        'return String(window.scrollX||0)+","+String(window.scrollY||0);}'
        'catch(e){return "Error:"+e;}})()');
    var parsed = false;
    if (out.startsWith('Error:')) {
      // Fall back to tracked offsets when window scrolling is unsupported.
    } else {
      final parts = out.split(',');
      if (parts.length == 2) {
        final sx = double.tryParse(parts[0].trim());
        final sy = double.tryParse(parts[1].trim());
        if (sx != null && sy != null) {
          _scrollX = sx;
          _scrollY = sy;
          parsed = true;
        }
      }
    }
    if (!parsed) {
      _scrollX = (_scrollX + dx) < 0 ? 0 : _scrollX + dx;
      _scrollY = (_scrollY + dy) < 0 ? 0 : _scrollY + dy;
    }
    _scene = _engine.sceneJson();
    return <String, dynamic>{
      'ok': true,
      'dx': dx,
      'dy': dy,
      'scrollX': _scrollX,
      'scrollY': _scrollY,
    };
  }

  @override
  Future<Map<String, dynamic>> snapshot({
    required int maxChars,
    required int maxBoxes,
  }) async {
    if (_closed) throw const McpToolException('Session is closed');
    final scene = _scene ?? _engine.sceneJson();
    return buildBrowserSnapshot(
      title: _page.title,
      url: _page.url,
      html: _page.html,
      scene: scene,
      maxChars: maxChars,
      maxBoxes: maxBoxes,
      scrollX: _scrollX,
      scrollY: _scrollY,
    );
  }

  @override
  Future<Map<String, dynamic>> getScene({required int maxBoxes}) async {
    if (_closed) throw const McpToolException('Session is closed');
    final scene = _scene ?? _engine.sceneJson();
    return sceneToJson(scene, maxBoxes: maxBoxes);
  }

  @override
  Future<Map<String, dynamic>> screenshot({required String format}) async {
    if (_closed) throw const McpToolException('Session is closed');
    final callback = screenshotCallback;
    if (callback == null) {
      throw const McpToolException(
          'Screenshot unavailable: the standalone headless session has no '
          'rendering surface. Use the in-app MCP bridge (DevTools → MCP '
          'bridge) or inject a screenshotCallback.');
    }
    return callback(format: format);
  }

  @override
  Future<Map<String, dynamic>> consoleLogs({required int limit}) async {
    final all = decodeJsLogs(_engine.jsLogs());
    final slice =
        all.length > limit ? all.sublist(all.length - limit) : all;
    final lastError = _engine.jsLastError().trim();
    return <String, dynamic>{
      'logs': slice,
      'count': all.length,
      if (lastError.isNotEmpty) 'lastError': lastError,
    };
  }

  @override
  Future<Map<String, dynamic>> networkLog({required int limit}) async {
    final slice = _networkLog.length > limit
        ? _networkLog.sublist(0, limit)
        : List<Map<String, dynamic>>.from(_networkLog);
    return <String, dynamic>{
      'entries': slice,
      'count': _networkLog.length,
    };
  }

  @override
  Future<Map<String, dynamic>> tabsList() async {
    return <String, dynamic>{
      'tabs': <Map<String, dynamic>>[
        for (var i = 0; i < _tabs.length; i++)
          <String, dynamic>{
            'index': i,
            'title': _tabs[i].page.title,
            'url': _tabs[i].page.url,
            'active': i == _activeTab,
          },
      ],
      'activeIndex': _activeTab,
    };
  }

  @override
  Future<Map<String, dynamic>> selectTab(int index) async {
    if (index < 0 || index >= _tabs.length) {
      throw McpToolException(
          'Tab index $index out of range (0..${_tabs.length - 1})');
    }
    _activeTab = index;
    _scrollX = 0;
    _scrollY = 0;
    _renderCurrentPage();
    await _pumpEngineRequests();
    _scene = _engine.sceneJson();
    final listed = await tabsList();
    return <String, dynamic>{
      ...listed,
      'selected': index,
      'url': _page.url,
      'title': _page.title,
    };
  }

  @override
  Future<Map<String, dynamic>> newTab({String? url}) async {
    if (_closed) throw const McpToolException('Session is closed');
    _HeadlessPage page = _blankHeadlessPage;
    final trimmed = url?.trim() ?? '';
    if (trimmed.isNotEmpty && trimmed != 'about:blank') {
      final uri = Uri.tryParse(trimmed);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        throw const McpToolException(
            'URL must be an absolute http:// or https:// URL');
      }
      if (_engine.shouldBlock(trimmed, 'document')) {
        throw McpToolException('Blocked by extension rule: $trimmed');
      }
      page = await _loadUrl(trimmed);
    }
    _tabs.add(_HeadlessTab(history: <_HeadlessPage>[page]));
    _activeTab = _tabs.length - 1;
    _scrollX = 0;
    _scrollY = 0;
    _renderCurrentPage();
    await _pumpEngineRequests();
    _scene = _engine.sceneJson();
    final listed = await tabsList();
    return <String, dynamic>{
      ...listed,
      'selected': _activeTab,
      'url': _page.url,
      'title': _page.title,
    };
  }

  @override
  Future<Map<String, dynamic>> closeTab(int index) async {
    if (_closed) throw const McpToolException('Session is closed');
    if (index < 0 || index >= _tabs.length) {
      throw McpToolException(
          'Tab index $index out of range (0..${_tabs.length - 1})');
    }
    if (_tabs.length == 1) {
      _tabs[0] = _HeadlessTab(history: <_HeadlessPage>[_blankHeadlessPage]);
      _activeTab = 0;
    } else {
      _tabs.removeAt(index);
      if (_activeTab == index) {
        _activeTab = index < _tabs.length ? index : _tabs.length - 1;
      } else if (_activeTab > index) {
        _activeTab--;
      }
    }
    _scrollX = 0;
    _scrollY = 0;
    _renderCurrentPage();
    await _pumpEngineRequests();
    _scene = _engine.sceneJson();
    final listed = await tabsList();
    return <String, dynamic>{
      ...listed,
      'closed': index,
      'url': _page.url,
      'title': _page.title,
    };
  }

  @override
  Future<Map<String, dynamic>> navigationHistory() async {
    if (_closed) throw const McpToolException('Session is closed');
    final tab = _tab;
    return <String, dynamic>{
      'currentIndex': tab.index,
      'entries': <Map<String, dynamic>>[
        for (var i = 0; i < tab.history.length; i++)
          <String, dynamic>{
            'id': i,
            'url': tab.history[i].url,
            'title': tab.history[i].title,
            'transitionType': i == 0 ? 'typed' : 'link',
            'userTypedURL': tab.history[i].url,
          },
      ],
    };
  }

  @override
  Future<void> setViewport({
    required double width,
    required double height,
  }) async {
    if (_closed) throw const McpToolException('Session is closed');
    if (!width.isFinite ||
        !height.isFinite ||
        width <= 0 ||
        height <= 0 ||
        width > 16384 ||
        height > 16384) {
      throw const McpToolException(
          'Viewport width and height must be between 1 and 16384');
    }
    viewportWidth = width;
    viewportHeight = height;
    _renderCurrentPage(applyNewDocumentScripts: false);
    await _pumpEngineRequests();
    _scene = _engine.sceneJson();
  }

  @override
  Future<Map<String, dynamic>> waitFor({
    String? selector,
    String? text,
    String? expression,
    required int timeoutMs,
  }) async {
    if (_closed) throw const McpToolException('Session is closed');
    if ((selector == null || selector.isEmpty) &&
        (text == null || text.isEmpty) &&
        (expression == null || expression.isEmpty)) {
      throw const McpToolException(
          'wait_for requires selector, text, or expression');
    }
    final sw = Stopwatch()..start();
    final deadline = DateTime.now().add(Duration(milliseconds: timeoutMs));
    bool textMatches(String needle) {
      final lower = needle.toLowerCase();
      final scene = _scene ?? _engine.sceneJson();
      final buf = StringBuffer();
      for (final b in scene.boxes) {
        if (b.kind == 'text' && (b.text ?? '').isNotEmpty) {
          buf.writeln(b.text);
          if (buf.length > 200000) break;
        }
      }
      buf.write(extractHtmlText(_page.html));
      return buf.toString().toLowerCase().contains(lower);
    }

    while (true) {
      var matched = true;
      if (selector != null && selector.isNotEmpty) {
        final out = _engine
            .jsEval('!!document.querySelector(${jsonEncode(selector)})')
            .trim();
        if (out != 'true') matched = false;
      }
      if (matched && expression != null && expression.isNotEmpty) {
        final out = _engine.jsEval('!!($expression)').trim();
        if (out.startsWith('Error:')) {
          throw McpToolException('wait_for expression error: $out');
        }
        if (out != 'true') matched = false;
      }
      if (matched && text != null && text.isNotEmpty) {
        _scene = _engine.sceneJson();
        if (!textMatches(text)) matched = false;
      }
      if (matched) {
        return <String, dynamic>{
          'matched': true,
          'elapsedMs': sw.elapsedMilliseconds,
        };
      }
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        final conditions = <String>[
          if (selector != null && selector.isNotEmpty) 'selector=$selector',
          if (text != null && text.isNotEmpty) 'text=$text',
          if (expression != null && expression.isNotEmpty)
            'expression=$expression',
        ].join(', ');
        throw McpToolException(
            'browser_wait_for timed out after $timeoutMs ms ($conditions)');
      }
      final delay = remaining < const Duration(milliseconds: 100)
          ? remaining
          : const Duration(milliseconds: 100);
      await Future<void>.delayed(delay);
    }
  }

  @override
  Future<Map<String, dynamic>> computedStyle({
    required String selector,
    String? pseudo,
  }) async {
    if (_closed) throw const McpToolException('Session is closed');
    if (scriptExecutionDisabled) {
      throw const McpToolException('Script execution is disabled');
    }
    final raw = _engine.jsEval(cdpComputedStyleScript(selector, pseudo));
    return cdpParseComputedStyleResult(raw);
  }

  @override
  Future<Map<String, dynamic>> getOuterHTML({required String selector}) async {
    if (_closed) throw const McpToolException('Session is closed');
    if (scriptExecutionDisabled) {
      throw const McpToolException('Script execution is disabled');
    }
    final raw = _engine.jsEval(cdpOuterHtmlScript(selector));
    return cdpParseOuterHtmlResult(raw);
  }

  @override
  Future<Map<String, dynamic>> setAttribute({
    required String selector,
    required String name,
    required String value,
  }) async {
    if (_closed) throw const McpToolException('Session is closed');
    if (scriptExecutionDisabled) {
      throw const McpToolException('Script execution is disabled');
    }
    final raw = _engine.jsEval(cdpSetAttributeScript(selector, name, value));
    cdpParseMutationResult(raw, 'setAttribute');
    _scene = _engine.sceneJson();
    return <String, dynamic>{'ok': true};
  }

  @override
  Future<Map<String, dynamic>> removeAttribute({
    required String selector,
    required String name,
  }) async {
    if (_closed) throw const McpToolException('Session is closed');
    if (scriptExecutionDisabled) {
      throw const McpToolException('Script execution is disabled');
    }
    final raw = _engine.jsEval(cdpRemoveAttributeScript(selector, name));
    cdpParseMutationResult(raw, 'removeAttribute');
    _scene = _engine.sceneJson();
    return <String, dynamic>{'ok': true};
  }

  List<Map<String, dynamic>> _cookieDetails() {
    final raw = _engine.cookieDetailsJson().trim();
    if (raw.isEmpty) return const <Map<String, dynamic>>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return <Map<String, dynamic>>[
          for (final item in decoded)
            if (item is Map) Map<String, dynamic>.from(item),
        ];
      }
    } catch (_) {}
    return const <Map<String, dynamic>>[];
  }

  bool _cookieMatchesUri(Map<String, dynamic> cookie, Uri uri) {
    final host = uri.host.toLowerCase();
    var domain = '${cookie['domain'] ?? ''}'.toLowerCase();
    if (domain.startsWith('.')) domain = domain.substring(1);
    if (domain.isEmpty) return false;
    final hostOnly = cookie['hostOnly'] == true;
    final hostMatches = hostOnly ? host == domain : host == domain || host.endsWith('.$domain');
    if (!hostMatches) return false;
    if (cookie['secure'] == true && uri.scheme.toLowerCase() != 'https') {
      return false;
    }
    return true;
  }

  Map<String, dynamic> _cdpCookie(Map<String, dynamic> cookie) {
    final expiresRaw = cookie['expires'];
    final expires = expiresRaw is num ? expiresRaw.toDouble() : null;
    final partitioned = cookie['partitioned'] == true;
    final partitionKey = cookie['partitionKey'];
    final name = '${cookie['name'] ?? ''}';
    final value = '${cookie['value'] ?? ''}';
    final secure = cookie['secure'] == true;
    int sourcePort = -1;
    final current = Uri.tryParse(_page.url);
    if (current != null && current.hasPort) sourcePort = current.port;
    return <String, dynamic>{
      'name': name,
      'value': value,
      'domain': '${cookie['domain'] ?? ''}',
      'path': '${cookie['path'] ?? '/'}',
      if (expires != null) 'expires': expires,
      'size': name.length + value.length,
      'httpOnly': cookie['httpOnly'] == true,
      'secure': secure,
      'session': expires == null,
      'sameSite': '${cookie['sameSite'] ?? 'Lax'}',
      'priority': 'Medium',
      'sameParty': false,
      'sourceScheme': secure ? 'Secure' : 'NonSecure',
      'sourcePort': sourcePort,
      'partitioned': partitioned,
      if (partitionKey is String && partitionKey.isNotEmpty)
        'partitionKey': <String, dynamic>{
          'topLevelSite': partitionKey,
          'hasCrossSiteAncestor': false,
        },
    };
  }

  @override
  Future<Map<String, dynamic>> getCookies({String? url}) async {
    if (_closed) throw const McpToolException('Session is closed');
    final uri = url == null || url.isEmpty ? null : Uri.tryParse(url);
    final out = <Map<String, dynamic>>[];
    for (final cookie in _cookieDetails()) {
      if (uri != null && !_cookieMatchesUri(cookie, uri)) continue;
      out.add(_cdpCookie(cookie));
    }
    return <String, dynamic>{'cookies': out};
  }

  String _sameSiteAttribute(Object? raw) {
    switch ('${raw ?? 'Lax'}'.trim().toLowerCase()) {
      case 'strict':
        return 'Strict';
      case 'none':
        return 'None';
      case 'no_restriction':
        return 'None';
      case 'lax':
      default:
        return 'Lax';
    }
  }

  @override
  Future<void> setCookie(Map<String, dynamic> cookie) async {
    if (_closed) throw const McpToolException('Session is closed');
    final nameRaw = cookie['name'];
    if (nameRaw is! String || nameRaw.trim().isEmpty) {
      throw const McpToolException('Cookie name must be a non-empty string');
    }
    final valueRaw = cookie['value'];
    if (valueRaw != null && valueRaw is! String) {
      throw const McpToolException('Cookie value must be a string');
    }
    final name = nameRaw.trim();
    final value = valueRaw is String ? valueRaw : '';
    final domainRaw = cookie['domain'];
    final domain = domainRaw is String ? domainRaw.trim() : null;
    final urlRaw = cookie['url'];
    final cookieUrl = urlRaw is String ? urlRaw.trim() : null;
    final pathRaw = cookie['path'];
    final path = pathRaw is String && pathRaw.trim().isNotEmpty
        ? pathRaw.trim()
        : null;
    String? targetUrl;
    if (cookieUrl != null && cookieUrl.isNotEmpty) {
      final parsed = Uri.tryParse(cookieUrl);
      if (parsed == null ||
          (parsed.scheme != 'http' && parsed.scheme != 'https') ||
          parsed.host.isEmpty) {
        throw const McpToolException('Cookie url must be an http(s) URL');
      }
      targetUrl = cookieUrl;
    } else if (domain != null && domain.isNotEmpty) {
      final host = domain.startsWith('.') ? domain.substring(1) : domain;
      final scheme = cookie['secure'] == true ? 'https' : 'http';
      targetUrl = '$scheme://$host${path ?? '/'}';
    }
    if (targetUrl == null) {
      throw const McpToolException('Cookie requires url or domain');
    }
    final buffer = StringBuffer('$name=$value');
    if (domain != null && domain.isNotEmpty) buffer.write('; Domain=$domain');
    if (path != null) buffer.write('; Path=$path');
    if (cookie['secure'] == true) buffer.write('; Secure');
    if (cookie['httpOnly'] == true) buffer.write('; HttpOnly');
    if (cookie['sameSite'] != null) {
      buffer.write('; SameSite=${_sameSiteAttribute(cookie['sameSite'])}');
    }
    if (cookie['partitioned'] == true) buffer.write('; Partitioned');
    final expiresRaw = cookie['expires'];
    if (expiresRaw is num) {
      final now = DateTime.now().millisecondsSinceEpoch / 1000.0;
      final delta = (expiresRaw.toDouble() - now).floor();
      buffer.write('; Max-Age=${delta > 0 ? delta : 0}');
    }
    _engine.addCookie(targetUrl, buffer.toString());
    _scene = _engine.sceneJson();
  }

  @override
  Future<void> deleteCookies({
    String? name,
    String? url,
    String? domain,
    String? path,
  }) async {
    if (_closed) throw const McpToolException('Session is closed');
    final uri = url == null || url.isEmpty ? null : Uri.tryParse(url);
    final matches = <Map<String, dynamic>>[];
    for (final cookie in _cookieDetails()) {
      if (name != null && name.isNotEmpty && '${cookie['name']}' != name) {
        continue;
      }
      if (domain != null && domain.isNotEmpty) {
        final rawDomain = '${cookie['domain'] ?? ''}';
        final normalized = rawDomain.startsWith('.')
            ? rawDomain.substring(1)
            : rawDomain;
        final wanted = domain.startsWith('.') ? domain.substring(1) : domain;
        if (normalized.toLowerCase() != wanted.toLowerCase()) continue;
      }
      if (path != null && path.isNotEmpty && '${cookie['path'] ?? '/'}' != path) {
        continue;
      }
      if (uri != null && !_cookieMatchesUri(cookie, uri)) continue;
      matches.add(cookie);
    }
    if (name != null &&
        name.isNotEmpty &&
        matches.isEmpty &&
        uri == null &&
        (domain == null || domain.isEmpty) &&
        (path == null || path.isEmpty)) {
      _engine.removeCookie(name);
      _scene = _engine.sceneJson();
      return;
    }
    for (final cookie in matches) {
      final cookieName = '${cookie['name'] ?? ''}';
      if (cookieName.isEmpty) continue;
      final cookieDomain = '${cookie['domain'] ?? ''}';
      if (cookieDomain.isEmpty) continue;
      final host = cookieDomain.startsWith('.')
          ? cookieDomain.substring(1)
          : cookieDomain;
      final cookiePath = '${cookie['path'] ?? '/'}';
      final scheme = cookie['secure'] == true ? 'https' : 'http';
      final expireUrl = '$scheme://$host$cookiePath';
      final header = StringBuffer('$cookieName=; Path=$cookiePath; Max-Age=0');
      if (cookie['hostOnly'] != true) {
        header.write('; Domain=$cookieDomain');
      }
      _engine.addCookie(expireUrl, header.toString());
    }
    _scene = _engine.sceneJson();
  }

  @override
  Future<void> clearCookies() async {
    if (_closed) throw const McpToolException('Session is closed');
    _engine.clearCookies();
    _scene = _engine.sceneJson();
  }

  @override
  Future<String> addScriptOnNewDocument(String source) async {
    if (_closed) throw const McpToolException('Session is closed');
    final id = 'newdoc-${++_newDocumentScriptCounter}';
    _newDocumentScripts[id] = source;
    return id;
  }

  @override
  Future<void> removeScriptOnNewDocument(String identifier) async {
    _newDocumentScripts.remove(identifier);
  }

  @override
  Future<String> documentStylesheetText() async {
    if (_closed) throw const McpToolException('Session is closed');
    final buffer = StringBuffer(_page.css);
    final styleRe = RegExp(r'<style\b[^>]*>([\s\S]*?)</style\s*>',
        caseSensitive: false);
    for (final match in styleRe.allMatches(_page.html)) {
      final body = match.group(1) ?? '';
      if (body.trim().isEmpty) continue;
      if (buffer.isNotEmpty) buffer.writeln();
      buffer.write(body);
    }
    return buffer.toString();
  }

  @override
  Future<List<Map<String, dynamic>>> listResources() async {
    if (_closed) throw const McpToolException('Session is closed');
    final page = _page;
    return <Map<String, dynamic>>[
      <String, dynamic>{
        'url': page.url,
        'type': 'Document',
        'mimeType': 'text/html',
        'contentSize': page.html.length,
      },
      for (final entry in page.modules.entries)
        <String, dynamic>{
          'url': entry.key,
          'type': 'Script',
          'mimeType': 'application/javascript',
          'contentSize': entry.value.length,
        },
    ];
  }

  @override
  Future<Map<String, dynamic>> resourceContent(String url) async {
    if (_closed) throw const McpToolException('Session is closed');
    final page = _page;
    if (url.isEmpty || url == page.url) {
      return <String, dynamic>{
        'content': page.html,
        'base64Encoded': false,
      };
    }
    final module = page.modules[url];
    if (module != null) {
      return <String, dynamic>{
        'content': module,
        'base64Encoded': false,
      };
    }
    throw McpToolException('No resource found for URL: $url');
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (_ownsEngine) _engine.dispose();
  }
}
