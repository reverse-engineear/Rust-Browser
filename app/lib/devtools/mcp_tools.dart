// Browser MCP tool definitions, argument validation, permission policy,
// audit log, snapshot/scene helpers, and the injectable session adapter.
//
// Pure Dart: no Flutter imports, no third-party packages.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import '../engine/engine.dart';
import 'mcp_protocol.dart';

// ---------------------------------------------------------------------------
// Errors, policy, limits
// ---------------------------------------------------------------------------

/// A tool-level failure that is reported as an MCP `isError: true` result.
class McpToolException implements Exception {
  final String message;

  const McpToolException(this.message);

  @override
  String toString() => message;
}

enum McpToolPermission { read, eval, navigation, interaction }

/// Opt-in capability policy for the bridge.
///
/// Defaults are deliberately read-only: navigation, JavaScript evaluation and
/// page interaction must be enabled explicitly (CLI flags or the in-app sheet).
class McpPermissionPolicy {
  final bool allowRead;
  final bool allowEval;
  final bool allowNavigation;
  final bool allowInteraction;

  const McpPermissionPolicy({
    this.allowRead = true,
    this.allowEval = false,
    this.allowNavigation = false,
    this.allowInteraction = false,
  });

  const McpPermissionPolicy.readOnly()
      : allowRead = true,
        allowEval = false,
        allowNavigation = false,
        allowInteraction = false;

  const McpPermissionPolicy.allowAll()
      : allowRead = true,
        allowEval = true,
        allowNavigation = true,
        allowInteraction = true;

  McpPermissionPolicy copyWith({
    bool? allowRead,
    bool? allowEval,
    bool? allowNavigation,
    bool? allowInteraction,
  }) =>
      McpPermissionPolicy(
        allowRead: allowRead ?? this.allowRead,
        allowEval: allowEval ?? this.allowEval,
        allowNavigation: allowNavigation ?? this.allowNavigation,
        allowInteraction: allowInteraction ?? this.allowInteraction,
      );

  bool allows(McpToolPermission permission) {
    switch (permission) {
      case McpToolPermission.read:
        return allowRead;
      case McpToolPermission.eval:
        return allowEval;
      case McpToolPermission.navigation:
        return allowNavigation;
      case McpToolPermission.interaction:
        return allowInteraction;
    }
  }

  String? denialMessage(McpToolPermission permission) {
    if (allows(permission)) return null;
    final String flag;
    switch (permission) {
      case McpToolPermission.read:
        flag = 'read access';
        break;
      case McpToolPermission.eval:
        flag = 'JavaScript evaluation (--allow-eval / "Allow JS eval")';
        break;
      case McpToolPermission.navigation:
        flag = 'navigation (--allow-navigation / "Allow navigation")';
        break;
      case McpToolPermission.interaction:
        flag =
            'page interaction (--allow-interaction / "Allow input & scroll")';
        break;
    }
    return 'Permission denied: $flag is disabled.';
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'read': allowRead,
        'eval': allowEval,
        'navigation': allowNavigation,
        'interaction': allowInteraction,
      };
}

/// Hard size/time bounds enforced by the tool registry and CLI.
class McpLimits {
  final int maxRequestBytes;
  final int maxScriptChars;
  final int maxTextChars;
  final int maxUrlChars;
  final int maxSnapshotChars;
  final int maxResultChars;
  final int maxSceneBoxes;
  final int maxLogEntries;
  final int maxAuditEntries;
  final int auditArgChars;
  final int maxScreenshotBase64Chars;
  final Duration toolTimeout;

  const McpLimits({
    this.maxRequestBytes = 1024 * 1024,
    this.maxScriptChars = 65536,
    this.maxTextChars = 65536,
    this.maxUrlChars = 8192,
    this.maxSnapshotChars = 32000,
    this.maxResultChars = 32768,
    this.maxSceneBoxes = 200,
    this.maxLogEntries = 200,
    this.maxAuditEntries = 400,
    this.auditArgChars = 240,
    this.maxScreenshotBase64Chars = 8 * 1024 * 1024,
    this.toolTimeout = const Duration(seconds: 30),
  });
}

// ---------------------------------------------------------------------------
// Audit log
// ---------------------------------------------------------------------------

class McpAuditEntry {
  final int seq;
  final DateTime timestamp;
  final String tool;
  final Map<String, dynamic> arguments;
  final bool ok;
  final int durationMs;
  final String? error;
  final String? source;

  const McpAuditEntry({
    required this.seq,
    required this.timestamp,
    required this.tool,
    required this.arguments,
    required this.ok,
    required this.durationMs,
    this.error,
    this.source,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'seq': seq,
        'time': timestamp.toIso8601String(),
        'tool': tool,
        'arguments': arguments,
        'ok': ok,
        'durationMs': durationMs,
        if (error != null) 'error': error,
        if (source != null) 'source': source,
      };

  String get timeLabel {
    final iso = timestamp.toIso8601String();
    return iso.length >= 19 ? iso.substring(11, 19) : iso;
  }

  String summary() {
    final buf = StringBuffer()
      ..write(timeLabel)
      ..write(' ')
      ..write(tool)
      ..write(ok ? ' ok' : ' ERROR')
      ..write(' ${durationMs}ms');
    if (source != null && source!.isNotEmpty) {
      buf.write(' [$source]');
    }
    if (error != null && error!.isNotEmpty) {
      buf.write(' — $error');
    }
    return buf.toString();
  }
}

/// Bounded in-memory audit log of tool invocations.
class McpAuditLog {
  final int maxEntries;
  final List<McpAuditEntry> _entries = <McpAuditEntry>[];
  int _seq = 0;

  McpAuditLog({this.maxEntries = 400}) {
    if (maxEntries <= 0) {
      throw ArgumentError.value(maxEntries, 'maxEntries', 'must be > 0');
    }
  }

  int get length => _entries.length;

  McpAuditEntry add({
    required String tool,
    required Map<String, dynamic> arguments,
    required bool ok,
    required int durationMs,
    String? error,
    String? source,
    int argChars = 240,
  }) {
    final entry = McpAuditEntry(
      seq: ++_seq,
      timestamp: DateTime.now(),
      tool: tool,
      arguments: _summarizeArguments(arguments, argChars),
      ok: ok,
      durationMs: durationMs,
      error: error == null || error.isEmpty
          ? null
          : clipText(error, 400, addEllipsis: false),
      source: source,
    );
    _entries.add(entry);
    if (_entries.length > maxEntries) {
      _entries.removeRange(0, _entries.length - maxEntries);
    }
    return entry;
  }

  /// Chronological (oldest → newest) entries, limited to the last [limit].
  List<McpAuditEntry> snapshot({int? limit}) {
    if (limit == null || limit >= _entries.length) {
      return List<McpAuditEntry>.unmodifiable(_entries);
    }
    if (limit <= 0) return const <McpAuditEntry>[];
    return List<McpAuditEntry>.unmodifiable(
        _entries.sublist(_entries.length - limit));
  }

  void clear() => _entries.clear();
}

Map<String, dynamic> _summarizeArguments(
    Map<String, dynamic> arguments, int maxChars) {
  final out = <String, dynamic>{};
  arguments.forEach((key, value) {
    if (value is String) {
      out[key] = clipText(value, 60);
    } else if (value is num || value is bool || value == null) {
      out[key] = value;
    } else if (value is List) {
      out[key] = '[${value.length} items]';
    } else if (value is Map) {
      out[key] = '{${value.length} keys}';
    } else {
      out[key] = clipText('$value', 60);
    }
  });
  final encoded = jsonEncode(out);
  if (encoded.length <= maxChars) return out;
  return <String, dynamic>{'summary': clipText(encoded, maxChars)};
}

// ---------------------------------------------------------------------------
// Session adapter
// ---------------------------------------------------------------------------

/// Hook installed by the CDP `Fetch` domain. The session calls it before a
/// navigation or `fetch()`/XHR request and honours the returned decision:
/// `{action: "continue", url?, method?, headers?, postData?}`,
/// `{action: "fail", errorReason?}`, or
/// `{action: "fulfill", statusCode, headers?, body?}`.
typedef CdpRequestPausedHandler = Future<Map<String, dynamic>> Function(
    Map<String, dynamic> request);

/// Adapter surface consumed by MCP tools.
///
/// Implementations exist for the standalone headless engine session and for
/// the in-app Flutter shell ([CallbackMcpSession]).
abstract class McpBrowserSession {
  String get adapterName => 'custom';

  /// Last user-agent override applied through `Emulation.setUserAgentOverride`.
  String? userAgentOverride;

  /// Emulated media features stored through `Emulation.setEmulatedMedia`.
  List<Map<String, String>> emulatedMediaFeatures =
      const <Map<String, String>>[];

  /// Whether script execution is disabled through
  /// `Emulation.setScriptExecutionDisabled`.
  bool scriptExecutionDisabled = false;

  /// Fetch interception handler installed by the CDP server. Headless sessions
  /// invoke it before navigations and page `fetch()`/XHR requests.
  CdpRequestPausedHandler? requestPausedHandler;

  /// Whether this session actually pauses requests for CDP `Fetch`.
  bool get supportsRequestInterception => false;

  Future<Map<String, dynamic>> navigate(String url);
  Future<Map<String, dynamic>> back();
  Future<Map<String, dynamic>> forward();
  Future<Map<String, dynamic>> reload();
  Future<Map<String, dynamic>> evaluate(String script);
  Future<Map<String, dynamic>> snapshot({
    required int maxChars,
    required int maxBoxes,
  });
  Future<Map<String, dynamic>> click({String? selector, double? x, double? y});
  Future<Map<String, dynamic>> typeText({
    String? selector,
    required String text,
    bool submit = false,
  });
  Future<Map<String, dynamic>> setValue({
    required String selector,
    required String value,
  });
  Future<Map<String, dynamic>> scroll({
    required double dx,
    required double dy,
  });
  Future<Map<String, dynamic>> screenshot({required String format});
  Future<Map<String, dynamic>> consoleLogs({required int limit});
  Future<Map<String, dynamic>> networkLog({required int limit});
  Future<Map<String, dynamic>> tabsList();
  Future<Map<String, dynamic>> selectTab(int index);
  Future<Map<String, dynamic>> waitFor({
    String? selector,
    String? text,
    String? expression,
    required int timeoutMs,
  });
  Future<Map<String, dynamic>> getScene({required int maxBoxes});
  Future<void> close() async {}

  /// Creates a new tab (used by the CDP `/json/new` and `Target.createTarget`
  /// endpoints). Sessions that cannot create tabs throw an honest error.
  Future<Map<String, dynamic>> newTab({String? url}) =>
      throw const McpToolException('newTab is not available in this session.');

  /// Closes the tab at [index]. Sessions without tab management throw.
  Future<Map<String, dynamic>> closeTab(int index) =>
      throw const McpToolException('closeTab is not available in this session.');

  /// Current tab navigation history. The default implementation exposes the
  /// active tab as a single-entry history; richer sessions override it.
  Future<Map<String, dynamic>> navigationHistory() async {
    final listed = await tabsList();
    final tabs = listed['tabs'];
    String url = 'about:blank';
    String title = '';
    if (tabs is List) {
      for (final item in tabs) {
        if (item is Map && item['active'] == true) {
          url = '${item['url'] ?? url}';
          title = '${item['title'] ?? title}';
          break;
        }
      }
    }
    return <String, dynamic>{
      'currentIndex': 0,
      'entries': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 0,
          'url': url,
          'title': title,
          'transitionType': 'typed',
        },
      ],
    };
  }

  /// Applies a viewport size override (best-effort; may be a no-op in the
  /// fixed-size in-app Flutter shell).
  Future<void> setViewport({
    required double width,
    required double height,
  }) async {}

  // -------------------------------------------------------------------------
  // Optional CDP adapter extensions
  // -------------------------------------------------------------------------

  /// Installs (or removes) the Fetch request-pause handler. Sessions without
  /// request interception throw an honest error when a handler is installed.
  Future<void> installRequestPausedHandler(CdpRequestPausedHandler? handler) async {
    if (handler != null && !supportsRequestInterception) {
      throw const McpToolException(
          'Fetch interception is not available in this session.');
    }
    requestPausedHandler = handler;
  }

  /// Drives one turn of the session's timer/microtask/network pump. Returns
  /// the number of timer callbacks that ran. Used by `Runtime.evaluate` when
  /// `awaitPromise` is requested.
  Future<int> pumpEventLoop() async => 0;

  /// Applies `Emulation.setUserAgentOverride`.
  Future<void> setUserAgent({
    required String userAgent,
    String? acceptLanguage,
    String? platform,
  }) async {
    userAgentOverride = userAgent;
  }

  /// Applies `Emulation.setEmulatedMedia`. The default stores the feature list
  /// only; richer sessions may override to update layout/media queries.
  Future<void> setEmulatedMedia({
    List<Map<String, String>> features = const <Map<String, String>>[],
  }) async {
    emulatedMediaFeatures = List<Map<String, String>>.unmodifiable(
      features.map((f) => Map<String, String>.unmodifiable(f)),
    );
  }

  /// Applies `Emulation.setScriptExecutionDisabled`.
  Future<void> setScriptExecutionDisabled(bool disabled) async {
    scriptExecutionDisabled = disabled;
  }

  /// Returns normalized CDP-style cookies from the session cookie jar.
  Future<Map<String, dynamic>> getCookies({String? url}) async =>
      throw const McpToolException(
          'Cookie access is not available in this session.');

  /// Adds or replaces one cookie. [cookie] uses CDP Cookie fields
  /// (`name`, `value`, `url`, `domain`, `path`, `secure`, `httpOnly`,
  /// `sameSite`, `expires`, `partitioned`).
  Future<void> setCookie(Map<String, dynamic> cookie) async =>
      throw const McpToolException(
          'Cookie access is not available in this session.');

  /// Deletes matching cookies (by name and optional url/domain/path).
  Future<void> deleteCookies({
    String? name,
    String? url,
    String? domain,
    String? path,
  }) async =>
      throw const McpToolException(
          'Cookie mutation is not available in this session.');

  /// Removes every cookie from the session jar.
  Future<void> clearCookies() async =>
      throw const McpToolException(
          'Cookie mutation is not available in this session.');

  /// Returns computed CSS properties for the first element matching [selector].
  /// Result: `{found: bool, properties: {name: value}}`.
  Future<Map<String, dynamic>> computedStyle({
    required String selector,
    String? pseudo,
  }) async {
    final result = await evaluate(cdpComputedStyleScript(selector, pseudo));
    final err = result['error'];
    if (err != null && '$err'.trim().isNotEmpty) {
      throw McpToolException('$err');
    }
    return cdpParseComputedStyleResult('${result['result'] ?? ''}');
  }

  /// Returns `{found: bool, outerHTML: String}` for [selector].
  Future<Map<String, dynamic>> getOuterHTML({required String selector}) async {
    final result = await evaluate(cdpOuterHtmlScript(selector));
    final err = result['error'];
    if (err != null && '$err'.trim().isNotEmpty) {
      throw McpToolException('$err');
    }
    return cdpParseOuterHtmlResult('${result['result'] ?? ''}');
  }

  /// Sets attribute [name] to [value] on the first element matching [selector].
  Future<Map<String, dynamic>> setAttribute({
    required String selector,
    required String name,
    required String value,
  }) async {
    final result =
        await evaluate(cdpSetAttributeScript(selector, name, value));
    final err = result['error'];
    if (err != null && '$err'.trim().isNotEmpty) {
      throw McpToolException('$err');
    }
    cdpParseMutationResult('${result['result'] ?? ''}', 'setAttribute');
    return <String, dynamic>{'ok': true};
  }

  /// Removes attribute [name] from the first element matching [selector].
  Future<Map<String, dynamic>> removeAttribute({
    required String selector,
    required String name,
  }) async {
    final result = await evaluate(cdpRemoveAttributeScript(selector, name));
    final err = result['error'];
    if (err != null && '$err'.trim().isNotEmpty) {
      throw McpToolException('$err');
    }
    cdpParseMutationResult('${result['result'] ?? ''}', 'removeAttribute');
    return <String, dynamic>{'ok': true};
  }

  /// Whether this session executes scripts registered through
  /// `Page.addScriptToEvaluateOnNewDocument` on its own.
  bool get supportsNewDocumentScripts => false;

  /// Registers a script to evaluate after each navigation. Returns an adapter
  /// identifier used by [removeScriptOnNewDocument].
  Future<String> addScriptOnNewDocument(String source) async =>
      throw const McpToolException(
          'addScriptOnNewDocument is not available in this session.');

  /// Removes a script previously returned by [addScriptOnNewDocument].
  Future<void> removeScriptOnNewDocument(String identifier) async =>
      throw const McpToolException(
          'removeScriptOnNewDocument is not available in this session.');

  /// Returns the page's CSS stylesheet text for `CSS.getMatchedStylesForNode`.
  Future<String> documentStylesheetText() async => '';

  /// Lists page resources (`{url, type, mimeType}`) for `Page.getResourceTree`.
  Future<List<Map<String, dynamic>>> listResources() async =>
      const <Map<String, dynamic>>[];

  /// Returns `{content: String, base64Encoded: bool}` for a page resource URL.
  Future<Map<String, dynamic>> resourceContent(String url) async =>
      throw const McpToolException(
          'Page.getResourceContent is not available in this session.');
}

String cdpComputedStyleScript(String selector, String? pseudo) {
  const properties = <String>[
    'display',
    'position',
    'top',
    'right',
    'bottom',
    'left',
    'float',
    'clear',
    'visibility',
    'opacity',
    'z-index',
    'color',
    'background',
    'background-color',
    'background-image',
    'font',
    'font-family',
    'font-size',
    'font-weight',
    'font-style',
    'line-height',
    'letter-spacing',
    'text-align',
    'text-decoration',
    'text-transform',
    'white-space',
    'width',
    'height',
    'min-width',
    'min-height',
    'max-width',
    'max-height',
    'margin',
    'margin-top',
    'margin-right',
    'margin-bottom',
    'margin-left',
    'padding',
    'padding-top',
    'padding-right',
    'padding-bottom',
    'padding-left',
    'border',
    'border-top',
    'border-right',
    'border-bottom',
    'border-left',
    'border-width',
    'border-style',
    'border-color',
    'border-radius',
    'box-sizing',
    'overflow',
    'overflow-x',
    'overflow-y',
    'flex',
    'flex-direction',
    'flex-wrap',
    'justify-content',
    'align-items',
    'gap',
    'grid-template-columns',
    'grid-template-rows',
    'transform',
    'vertical-align',
    'cursor',
    'pointer-events',
    'direction',
  ];
  final sel = jsonEncode(selector);
  final ps = pseudo == null ? 'undefined' : jsonEncode(pseudo);
  final names = jsonEncode(properties);
  return '(function(){try{'
      'var el=document.querySelector($sel);'
      'if(!el)return "__CDP_NOT_FOUND__";'
      'var cs=getComputedStyle(el,$ps);'
      'var names=$names;var out={};'
      'for(var i=0;i<names.length;i++){'
      'var n=names[i];var v=(cs.getPropertyValue?cs.getPropertyValue(n):cs[n]);'
      'if(v!==undefined&&v!==null&&String(v)!=="")out[n]=String(v);'
      '}'
      'try{var len=Number(cs.length)||0;for(var j=0;j<len;j++){'
      'var k=cs[j];if(!k||out[k]!==undefined)continue;'
      'var vv=cs.getPropertyValue?cs.getPropertyValue(k):cs[k];'
      'if(vv!==undefined&&vv!==null&&String(vv)!=="")out[String(k)]=String(vv);'
      '}}catch(_){}'
      'return JSON.stringify({found:true,properties:out});'
      '}catch(e){return "Error:"+e;}})()';
}

Map<String, dynamic> cdpParseComputedStyleResult(String raw) {
  final trimmed = raw.trim();
  if (trimmed == '__CDP_NOT_FOUND__') {
    return <String, dynamic>{
      'found': false,
      'properties': <String, String>{},
    };
  }
  if (trimmed.startsWith('Error:')) {
    throw McpToolException(trimmed);
  }
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is Map) {
      final propsRaw = decoded['properties'];
      final props = <String, String>{};
      if (propsRaw is Map) {
        propsRaw.forEach((key, value) {
          props['$key'] = '$value';
        });
      }
      return <String, dynamic>{
        'found': decoded['found'] == true,
        'properties': props,
      };
    }
  } catch (e) {
    if (e is McpToolException) rethrow;
  }
  throw const McpToolException('computedStyle failed: invalid engine result');
}

String cdpOuterHtmlScript(String selector) =>
    '(function(){try{var el=document.querySelector(${jsonEncode(selector)});'
    'if(!el)return "__CDP_NOT_FOUND__";return el.outerHTML;}'
    'catch(e){return "Error:"+e;}})()';

Map<String, dynamic> cdpParseOuterHtmlResult(String raw) {
  final trimmed = raw.trim();
  if (trimmed == '__CDP_NOT_FOUND__') {
    return <String, dynamic>{'found': false, 'outerHTML': ''};
  }
  if (trimmed.startsWith('Error:')) {
    throw McpToolException(trimmed);
  }
  return <String, dynamic>{'found': true, 'outerHTML': raw};
}

String cdpSetAttributeScript(String selector, String name, String value) =>
    '(function(){try{var el=document.querySelector(${jsonEncode(selector)});'
    'if(!el)return "__CDP_NOT_FOUND__";'
    'el.setAttribute(${jsonEncode(name)},${jsonEncode(value)});'
    'return "__CDP_OK__";}catch(e){return "Error:"+e;}})()';

String cdpRemoveAttributeScript(String selector, String name) =>
    '(function(){try{var el=document.querySelector(${jsonEncode(selector)});'
    'if(!el)return "__CDP_NOT_FOUND__";'
    'el.removeAttribute(${jsonEncode(name)});'
    'return "__CDP_OK__";}catch(e){return "Error:"+e;}})()';

void cdpParseMutationResult(String raw, String operation) {
  final trimmed = raw.trim();
  if (trimmed == '__CDP_OK__') return;
  if (trimmed == '__CDP_NOT_FOUND__') {
    throw McpToolException('$operation failed: no element matches selector');
  }
  if (trimmed.startsWith('Error:')) {
    throw McpToolException(trimmed);
  }
  throw McpToolException('$operation failed: unexpected engine result');
}

/// Callback-backed session used by the Flutter shell.
///
/// Every hook is optional; calling an unimplemented tool returns an honest
/// error instead of failing the whole server.
class CallbackMcpSession extends McpBrowserSession {
  final String adapterNameValue;
  final Future<Map<String, dynamic>> Function(String url)? onNavigate;
  final Future<Map<String, dynamic>> Function()? onBack;
  final Future<Map<String, dynamic>> Function()? onForward;
  final Future<Map<String, dynamic>> Function()? onReload;
  final Future<Map<String, dynamic>> Function(String script)? onEvaluate;
  final Future<Map<String, dynamic>> Function({
    required int maxChars,
    required int maxBoxes,
  })? onSnapshot;
  final Future<Map<String, dynamic>> Function({
    String? selector,
    double? x,
    double? y,
  })? onClick;
  final Future<Map<String, dynamic>> Function({
    String? selector,
    required String text,
    bool submit,
  })? onType;
  final Future<Map<String, dynamic>> Function({
    required String selector,
    required String value,
  })? onSetValue;
  final Future<Map<String, dynamic>> Function({
    required double dx,
    required double dy,
  })? onScroll;
  final Future<Map<String, dynamic>> Function({required String format})?
      onScreenshot;
  final Future<Map<String, dynamic>> Function({required int limit})?
      onConsoleLogs;
  final Future<Map<String, dynamic>> Function({required int limit})?
      onNetworkLog;
  final Future<Map<String, dynamic>> Function()? onTabsList;
  final Future<Map<String, dynamic>> Function({required int index})?
      onSelectTab;
  final Future<Map<String, dynamic>> Function({String? url})? onNewTab;
  final Future<Map<String, dynamic>> Function({required int index})?
      onCloseTab;
  final Future<Map<String, dynamic>> Function()? onNavigationHistory;
  final Future<void> Function({required double width, required double height})?
      onSetViewport;
  final Future<Map<String, dynamic>> Function({required int maxBoxes})?
      onGetScene;
  final Future<Map<String, dynamic>> Function({
    String? selector,
    String? text,
    String? expression,
    required int timeoutMs,
  })? onWaitFor;
  final Future<void> Function()? onClose;
  final Future<Map<String, dynamic>> Function({
    required String selector,
    String? pseudo,
  })? onComputedStyle;
  final Future<Map<String, dynamic>> Function({required String selector})?
      onGetOuterHTML;
  final Future<Map<String, dynamic>> Function({
    required String selector,
    required String name,
    required String value,
  })? onSetAttribute;
  final Future<Map<String, dynamic>> Function({
    required String selector,
    required String name,
  })? onRemoveAttribute;
  final Future<Map<String, dynamic>> Function({String? url})? onGetCookies;
  final Future<void> Function(Map<String, dynamic> cookie)? onSetCookie;
  final Future<void> Function({
    String? name,
    String? url,
    String? domain,
    String? path,
  })? onDeleteCookies;
  final Future<void> Function()? onClearCookies;
  final Future<void> Function(
    String userAgent, {
    String? acceptLanguage,
    String? platform,
  })? onSetUserAgent;
  final Future<void> Function(List<Map<String, String>> features)?
      onSetEmulatedMedia;
  final Future<void> Function(bool disabled)? onSetScriptExecutionDisabled;
  final Future<String> Function(String source)? onAddScriptOnNewDocument;
  final Future<void> Function(String identifier)? onRemoveScriptOnNewDocument;
  final Future<String> Function()? onStylesheetText;
  final Future<List<Map<String, dynamic>>> Function()? onListResources;
  final Future<Map<String, dynamic>> Function(String url)?
      onGetResourceContent;
  final Future<void> Function(CdpRequestPausedHandler? handler)?
      onRequestPaused;
  final Future<int> Function()? onPumpEventLoop;

  CallbackMcpSession({
    this.adapterNameValue = 'callback',
    this.onNavigate,
    this.onBack,
    this.onForward,
    this.onReload,
    this.onEvaluate,
    this.onSnapshot,
    this.onClick,
    this.onType,
    this.onSetValue,
    this.onScroll,
    this.onScreenshot,
    this.onConsoleLogs,
    this.onNetworkLog,
    this.onTabsList,
    this.onSelectTab,
    this.onNewTab,
    this.onCloseTab,
    this.onNavigationHistory,
    this.onSetViewport,
    this.onGetScene,
    this.onWaitFor,
    this.onClose,
    this.onComputedStyle,
    this.onGetOuterHTML,
    this.onSetAttribute,
    this.onRemoveAttribute,
    this.onGetCookies,
    this.onSetCookie,
    this.onDeleteCookies,
    this.onClearCookies,
    this.onSetUserAgent,
    this.onSetEmulatedMedia,
    this.onSetScriptExecutionDisabled,
    this.onAddScriptOnNewDocument,
    this.onRemoveScriptOnNewDocument,
    this.onStylesheetText,
    this.onListResources,
    this.onGetResourceContent,
    this.onRequestPaused,
    this.onPumpEventLoop,
  });

  @override
  String get adapterName => adapterNameValue;

  Never _unavailable(String method) =>
      throw McpToolException('$method is not available in this session.');

  @override
  Future<Map<String, dynamic>> navigate(String url) =>
      onNavigate?.call(url) ?? _unavailable('browser_navigate');

  @override
  Future<Map<String, dynamic>> back() =>
      onBack?.call() ?? _unavailable('browser_back');

  @override
  Future<Map<String, dynamic>> forward() =>
      onForward?.call() ?? _unavailable('browser_forward');

  @override
  Future<Map<String, dynamic>> reload() =>
      onReload?.call() ?? _unavailable('browser_reload');

  @override
  Future<Map<String, dynamic>> evaluate(String script) =>
      onEvaluate?.call(script) ?? _unavailable('browser_eval_js');

  @override
  Future<Map<String, dynamic>> snapshot({
    required int maxChars,
    required int maxBoxes,
  }) =>
      onSnapshot?.call(maxChars: maxChars, maxBoxes: maxBoxes) ??
      _unavailable('browser_snapshot');

  @override
  Future<Map<String, dynamic>> click({
    String? selector,
    double? x,
    double? y,
  }) =>
      onClick?.call(selector: selector, x: x, y: y) ?? _unavailable('browser_click');

  @override
  Future<Map<String, dynamic>> typeText({
    String? selector,
    required String text,
    bool submit = false,
  }) =>
      onType?.call(selector: selector, text: text, submit: submit) ??
      _unavailable('browser_type');

  @override
  Future<Map<String, dynamic>> setValue({
    required String selector,
    required String value,
  }) =>
      onSetValue?.call(selector: selector, value: value) ??
      _unavailable('browser_set_value');

  @override
  Future<Map<String, dynamic>> scroll({
    required double dx,
    required double dy,
  }) =>
      onScroll?.call(dx: dx, dy: dy) ?? _unavailable('browser_scroll');

  @override
  Future<Map<String, dynamic>> screenshot({required String format}) =>
      onScreenshot?.call(format: format) ?? _unavailable('browser_screenshot');

  @override
  Future<Map<String, dynamic>> consoleLogs({required int limit}) =>
      onConsoleLogs?.call(limit: limit) ?? _unavailable('browser_console_logs');

  @override
  Future<Map<String, dynamic>> networkLog({required int limit}) =>
      onNetworkLog?.call(limit: limit) ?? _unavailable('browser_network_log');

  @override
  Future<Map<String, dynamic>> tabsList() =>
      onTabsList?.call() ?? _unavailable('browser_tabs_list');

  @override
  Future<Map<String, dynamic>> selectTab(int index) =>
      onSelectTab?.call(index: index) ?? _unavailable('browser_tabs_select');

  @override
  Future<Map<String, dynamic>> newTab({String? url}) {
    final custom = onNewTab;
    if (custom == null) {
      throw const McpToolException(
          'newTab is not available in this session.');
    }
    return custom(url: url);
  }

  @override
  Future<Map<String, dynamic>> closeTab(int index) {
    final custom = onCloseTab;
    if (custom == null) {
      throw const McpToolException(
          'closeTab is not available in this session.');
    }
    return custom(index: index);
  }

  @override
  Future<Map<String, dynamic>> navigationHistory() {
    final custom = onNavigationHistory;
    if (custom != null) return custom();
    return super.navigationHistory();
  }

  @override
  Future<void> setViewport({
    required double width,
    required double height,
  }) async {
    final custom = onSetViewport;
    if (custom != null) {
      await custom(width: width, height: height);
    }
  }

  @override
  Future<Map<String, dynamic>> getScene({required int maxBoxes}) =>
      onGetScene?.call(maxBoxes: maxBoxes) ?? _unavailable('browser_get_scene');

  @override
  Future<Map<String, dynamic>> waitFor({
    String? selector,
    String? text,
    String? expression,
    required int timeoutMs,
  }) {
    final custom = onWaitFor;
    if (custom != null) {
      return custom(
        selector: selector,
        text: text,
        expression: expression,
        timeoutMs: timeoutMs,
      );
    }
    return _defaultWaitFor(
      selector: selector,
      text: text,
      expression: expression,
      timeoutMs: timeoutMs,
    );
  }

  Future<Map<String, dynamic>> _defaultWaitFor({
    String? selector,
    String? text,
    String? expression,
    required int timeoutMs,
  }) async {
    final sw = Stopwatch()..start();
    final deadline = DateTime.now().add(Duration(milliseconds: timeoutMs));
    Future<bool> matches() async {
      if (selector != null && selector.isNotEmpty) {
        final out = await evaluate(
            '!!document.querySelector(${jsonEncode(selector)})');
        if (out['error'] != null) return false;
        if ('${out['result']}'.trim() != 'true') return false;
      }
      if (expression != null && expression.isNotEmpty) {
        final out = await evaluate('!!($expression)');
        if (out['error'] != null) return false;
        if ('${out['result']}'.trim() != 'true') return false;
      }
      if (text != null && text.isNotEmpty) {
        final snap = await snapshot(maxChars: 200000, maxBoxes: 400);
        final haystack = '${snap['text'] ?? ''}'.toLowerCase();
        if (!haystack.contains(text.toLowerCase())) return false;
      }
      return true;
    }

    while (true) {
      if (await matches()) {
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
  bool get supportsRequestInterception => onRequestPaused != null;

  @override
  Future<void> installRequestPausedHandler(CdpRequestPausedHandler? handler) async {
    if (handler != null && onRequestPaused == null) {
      throw const McpToolException(
          'Fetch interception is not available in this session.');
    }
    requestPausedHandler = handler;
    if (onRequestPaused != null) await onRequestPaused!(handler);
  }

  @override
  Future<int> pumpEventLoop() async {
    final custom = onPumpEventLoop;
    if (custom == null) return 0;
    return custom();
  }

  @override
  Future<void> setUserAgent({
    required String userAgent,
    String? acceptLanguage,
    String? platform,
  }) async {
    final custom = onSetUserAgent;
    if (custom != null) {
      await custom(userAgent,
          acceptLanguage: acceptLanguage, platform: platform);
    }
    await super.setUserAgent(
      userAgent: userAgent,
      acceptLanguage: acceptLanguage,
      platform: platform,
    );
  }

  @override
  Future<void> setEmulatedMedia({
    List<Map<String, String>> features = const <Map<String, String>>[],
  }) async {
    final custom = onSetEmulatedMedia;
    if (custom != null) await custom(features);
    await super.setEmulatedMedia(features: features);
  }

  @override
  Future<void> setScriptExecutionDisabled(bool disabled) async {
    final custom = onSetScriptExecutionDisabled;
    if (custom != null) await custom(disabled);
    await super.setScriptExecutionDisabled(disabled);
  }

  @override
  Future<Map<String, dynamic>> getCookies({String? url}) {
    final custom = onGetCookies;
    if (custom == null) return super.getCookies(url: url);
    return custom(url: url);
  }

  @override
  Future<void> setCookie(Map<String, dynamic> cookie) {
    final custom = onSetCookie;
    if (custom == null) return super.setCookie(cookie);
    return custom(cookie);
  }

  @override
  Future<void> deleteCookies({
    String? name,
    String? url,
    String? domain,
    String? path,
  }) {
    final custom = onDeleteCookies;
    if (custom == null) {
      return super.deleteCookies(
          name: name, url: url, domain: domain, path: path);
    }
    return custom(name: name, url: url, domain: domain, path: path);
  }

  @override
  Future<void> clearCookies() {
    final custom = onClearCookies;
    if (custom == null) return super.clearCookies();
    return custom();
  }

  @override
  Future<Map<String, dynamic>> computedStyle({
    required String selector,
    String? pseudo,
  }) {
    final custom = onComputedStyle;
    if (custom == null) {
      return super.computedStyle(selector: selector, pseudo: pseudo);
    }
    return custom(selector: selector, pseudo: pseudo);
  }

  @override
  Future<Map<String, dynamic>> getOuterHTML({required String selector}) {
    final custom = onGetOuterHTML;
    if (custom == null) return super.getOuterHTML(selector: selector);
    return custom(selector: selector);
  }

  @override
  Future<Map<String, dynamic>> setAttribute({
    required String selector,
    required String name,
    required String value,
  }) {
    final custom = onSetAttribute;
    if (custom == null) {
      return super.setAttribute(selector: selector, name: name, value: value);
    }
    return custom(selector: selector, name: name, value: value);
  }

  @override
  Future<Map<String, dynamic>> removeAttribute({
    required String selector,
    required String name,
  }) {
    final custom = onRemoveAttribute;
    if (custom == null) {
      return super.removeAttribute(selector: selector, name: name);
    }
    return custom(selector: selector, name: name);
  }

  @override
  bool get supportsNewDocumentScripts => onAddScriptOnNewDocument != null;

  @override
  Future<String> addScriptOnNewDocument(String source) {
    final custom = onAddScriptOnNewDocument;
    if (custom == null) return super.addScriptOnNewDocument(source);
    return custom(source);
  }

  @override
  Future<void> removeScriptOnNewDocument(String identifier) {
    final custom = onRemoveScriptOnNewDocument;
    if (custom == null) return super.removeScriptOnNewDocument(identifier);
    return custom(identifier);
  }

  @override
  Future<String> documentStylesheetText() {
    final custom = onStylesheetText;
    if (custom == null) return super.documentStylesheetText();
    return custom();
  }

  @override
  Future<List<Map<String, dynamic>>> listResources() {
    final custom = onListResources;
    if (custom == null) return super.listResources();
    return custom();
  }

  @override
  Future<Map<String, dynamic>> resourceContent(String url) {
    final custom = onGetResourceContent;
    if (custom == null) return super.resourceContent(url);
    return custom(url);
  }

  @override
  Future<void> close() async {
    await onClose?.call();
  }
}

// ---------------------------------------------------------------------------
// Snapshot / DOM-ish helpers
// ---------------------------------------------------------------------------

String clipText(String input, int maxChars, {bool addEllipsis = true}) {
  if (maxChars <= 0) return '';
  if (input.length <= maxChars) return input;
  if (!addEllipsis) return input.substring(0, maxChars);
  if (maxChars == 1) return '…';
  return '${input.substring(0, maxChars - 1)}…';
}

double _round2(double v) => (v * 100).round() / 100;

List<String> decodeJsLogs(String raw) {
  String clean(String value) {
    const prefix = '[boa] ';
    return value.startsWith(prefix) ? value.substring(prefix.length) : value;
  }

  final trimmed = raw.trim();
  if (trimmed.isEmpty) return const <String>[];
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is List) {
      return decoded.map((e) => clean('$e')).toList(growable: false);
    }
    if (decoded is String) return <String>[clean(decoded)];
  } catch (_) {
    // Fall through to a raw single line.
  }
  return <String>[clean(raw)];
}

/// Evaluates [script] in the engine and collects result, console logs, and the
/// last JS error (if any). Bounds are applied by the MCP tool layer.
Map<String, dynamic> evaluateOnEngine(BrowserEngine engine, String script) {
  final result = engine.jsEval(script);
  final logs = decodeJsLogs(engine.jsLogs());
  final lastError = engine.jsLastError().trim();
  String? error;
  if (lastError.isNotEmpty) {
    error = lastError;
  } else if (result.startsWith('Error:')) {
    error = result;
  }
  return <String, dynamic>{
    'result': result,
    'logs': logs,
    'error': error,
  };
}

/// Clicks the first element matching [selector] in the engine DOM.
Map<String, dynamic> clickSelectorWithEngine(
    BrowserEngine engine, String selector) {
  final sel = jsonEncode(selector);
  final script = '(function(){try{'
      'var el=document.querySelector($sel);'
      'if(!el)return "__mcp_not_found__";'
      'el.click();'
      'return "__mcp_clicked__";'
      '}catch(e){return "__mcp_error__:"+e;}})()';
  final out = engine.jsEval(script);
  if (out.contains('__mcp_clicked__')) {
    return <String, dynamic>{'clicked': true, 'selector': selector};
  }
  if (out.contains('__mcp_not_found__')) {
    return <String, dynamic>{
      'clicked': false,
      'error': 'No element matches selector: $selector',
    };
  }
  return <String, dynamic>{
    'clicked': false,
    'error': out.startsWith('Error:') ? out : 'Click failed: $out',
  };
}

/// Sets a form control's value and fires `input`/`change` (and optionally
/// submits its form) in the engine DOM.
Map<String, dynamic> typeIntoEngine(
  BrowserEngine engine, {
  String? selector,
  required String text,
  bool submit = false,
}) {
  final sel = selector == null ? 'null' : jsonEncode(selector);
  final value = jsonEncode(text);
  final script = '(function(){try{'
      'var sel=$sel;'
      'var el=sel?document.querySelector(sel):document.activeElement;'
      'if(!el)return "__mcp_not_found__";'
      'var tag=(el.tagName||"").toLowerCase();'
      'if(tag!=="input"&&tag!=="textarea"&&tag!=="select"&&!el.isContentEditable)'
      'return "__mcp_not_editable__";'
      'try{if(typeof el.focus==="function")el.focus();}catch(_){}'
      'el.value=$value;'
      'try{el.dispatchEvent(new Event("input",{bubbles:true}));}catch(_){}'
      'try{el.dispatchEvent(new Event("change",{bubbles:true}));}catch(_){}'
      'if(${submit ? 'true' : 'false'}&&el.form){'
      'try{if(typeof el.form.requestSubmit==="function")el.form.requestSubmit();'
      'else if(typeof el.form.submit==="function")el.form.submit();}catch(_){}'
      '}'
      'return "__mcp_typed__";'
      '}catch(e){return "__mcp_error__:"+e;}})()';
  final out = engine.jsEval(script);
  if (out.contains('__mcp_typed__')) {
    return <String, dynamic>{
      'ok': true,
      if (selector != null) 'selector': selector,
      'length': text.length,
      if (submit) 'submitted': true,
    };
  }
  if (out.contains('__mcp_not_found__')) {
    return <String, dynamic>{
      'ok': false,
      'error': selector == null
          ? 'No focused element to type into'
          : 'No element matches selector: $selector',
    };
  }
  if (out.contains('__mcp_not_editable__')) {
    return <String, dynamic>{
      'ok': false,
      'error': 'Element is not a form control or editable element',
    };
  }
  return <String, dynamic>{
    'ok': false,
    'error': out.startsWith('Error:') ? out : 'Input failed: $out',
  };
}

bool _isInteractiveKind(SceneBox b) {
  if (b.kind == 'input' ||
      b.kind == 'button' ||
      b.kind == 'select' ||
      b.kind == 'textarea') {
    return true;
  }
  return b.href != null && !b.disabled;
}

SceneBox? findSceneBoxAtPoint(EngineScene? scene, double x, double y) {
  if (scene == null) return null;
  SceneBox? best;
  var bestPriority = -1;
  for (final b in scene.boxes) {
    if (b.domId == 0 || b.disabled) continue;
    if (b.w <= 0 || b.h <= 0) continue;
    if (x < b.x || y < b.y || x > b.x + b.w || y > b.y + b.h) continue;
    final priority = _isInteractiveKind(b) ? 2 : 1;
    if (priority >= bestPriority) {
      best = b;
      bestPriority = priority;
    }
  }
  return best;
}

Map<String, dynamic> summarizeSceneBox(SceneBox b) {
  final out = <String, dynamic>{
    'id': b.id,
    if (b.domId != 0) 'domId': b.domId,
    'kind': b.kind,
    'x': _round2(b.x),
    'y': _round2(b.y),
    'w': _round2(b.w),
    'h': _round2(b.h),
  };
  final text = b.text;
  if (text != null && text.trim().isNotEmpty) {
    out['text'] = clipText(text.trim(), 240);
  }
  if (b.href != null && b.href!.isNotEmpty) out['href'] = b.href;
  if (b.src != null && b.src!.isNotEmpty) out['src'] = clipText(b.src!, 300);
  if (b.alt != null && b.alt!.isNotEmpty) out['alt'] = clipText(b.alt!, 120);
  if (b.kind == 'input' ||
      b.kind == 'select' ||
      b.kind == 'textarea' ||
      b.kind == 'button') {
    out['type'] = b.inputType;
    if (b.value.isNotEmpty) out['value'] = clipText(b.value, 200);
    if (b.placeholder.isNotEmpty) {
      out['placeholder'] = clipText(b.placeholder, 120);
    }
    if (b.checked) out['checked'] = true;
    if (b.disabled) out['disabled'] = true;
  }
  if (b.fixed) out['fixed'] = true;
  return out;
}

Map<String, dynamic> sceneToJson(EngineScene scene, {int maxBoxes = 200}) {
  final limit = math.max(1, maxBoxes);
  final total = scene.boxes.length;
  final boxes = scene.boxes
      .take(limit)
      .map(summarizeSceneBox)
      .toList(growable: false);
  return <String, dynamic>{
    'width': _round2(scene.width),
    'height': _round2(scene.height),
    'background': scene.background,
    'boxCount': total,
    'boxes': boxes,
    'truncated': total > boxes.length,
  };
}

String decodeHtmlEntities(String input) {
  var out = input
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'");
  out = out.replaceAllMapped(RegExp(r'&#(x?)([0-9a-fA-F]+);'), (m) {
    final hex = m.group(1) == 'x';
    final code = int.tryParse(m.group(2)!, radix: hex ? 16 : 10);
    if (code == null || code <= 0 || code > 0x10FFFF) return m.group(0)!;
    return String.fromCharCode(code);
  });
  return out;
}

String extractHtmlText(String html) {
  var s = html
      .replaceAll(RegExp(r'<!--[\s\S]*?-->'), ' ')
      .replaceAll(
          RegExp(r'<script\b[^>]*>[\s\S]*?</script\s*>', caseSensitive: false),
          ' ')
      .replaceAll(
          RegExp(r'<style\b[^>]*>[\s\S]*?</style\s*>', caseSensitive: false),
          ' ')
      .replaceAll(
          RegExp(r'<noscript\b[^>]*>[\s\S]*?</noscript\s*>',
              caseSensitive: false),
          ' ')
      .replaceAll(RegExp(r'<[^>]+>'), ' ');
  s = decodeHtmlEntities(s);
  return s.replaceAll(RegExp(r'\s+'), ' ').trim();
}

Map<String, String> _parseAttributes(String source) {
  final attrs = <String, String>{};
  final re = RegExp(
      r'''([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*(?:=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?''');
  for (final m in re.allMatches(source)) {
    final name = m.group(1)!.toLowerCase();
    final value = m.group(2) ?? m.group(3) ?? m.group(4) ?? '';
    attrs[name] = decodeHtmlEntities(value);
  }
  return attrs;
}

List<Map<String, dynamic>> parseHtmlLinks(String html) {
  final links = <Map<String, dynamic>>[];
  final re = RegExp(
      r'''<a\b([^>]*)>([\s\S]*?)</a\s*>''',
      caseSensitive: false);
  for (final m in re.allMatches(html)) {
    final attrs = _parseAttributes(m.group(1) ?? '');
    final href = (attrs['href'] ?? '').trim();
    if (href.isEmpty) continue;
    final text = decodeHtmlEntities(
            (m.group(2) ?? '').replaceAll(RegExp(r'<[^>]+>'), ' '))
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    links.add(<String, dynamic>{
      'text': clipText(text, 200),
      'href': href,
    });
    if (links.length >= 100) break;
  }
  return links;
}

List<Map<String, dynamic>> parseHtmlForms(String html) {
  final forms = <Map<String, dynamic>>[];
  final re = RegExp(
      r'''<form\b([^>]*)>([\s\S]*?)</form\s*>''',
      caseSensitive: false);
  final controlRe =
      RegExp(r'''<(?:input|select|textarea)\b''', caseSensitive: false);
  final nameRe = RegExp(r'''<(?:input|select|textarea)\b[^>]*\bname\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))''', caseSensitive: false);
  for (final m in re.allMatches(html)) {
    final attrs = _parseAttributes(m.group(1) ?? '');
    final inner = m.group(2) ?? '';
    final names = <String>[];
    for (final n in nameRe.allMatches(inner)) {
      final name = n.group(1) ?? n.group(2) ?? n.group(3) ?? '';
      if (name.isNotEmpty && !names.contains(name)) names.add(name);
      if (names.length >= 30) break;
    }
    forms.add(<String, dynamic>{
      'action': attrs['action'] ?? '',
      'method': (attrs['method'] ?? 'get').toLowerCase(),
      'id': attrs['id'] ?? '',
      'controlCount': controlRe.allMatches(inner).length,
      if (names.isNotEmpty) 'fieldNames': names,
    });
    if (forms.length >= 50) break;
  }
  return forms;
}

List<Map<String, dynamic>> parseHtmlInputs(String html) {
  final inputs = <Map<String, dynamic>>[];
  final re = RegExp(
      r'''<(input|textarea|select)\b([^>]*)>''',
      caseSensitive: false);
  for (final m in re.allMatches(html)) {
    final tag = (m.group(1) ?? 'input').toLowerCase();
    final attrs = _parseAttributes(m.group(2) ?? '');
    final type = tag == 'input' ? (attrs['type'] ?? 'text') : tag;
    inputs.add(<String, dynamic>{
      'tag': tag,
      'type': type.toLowerCase(),
      if ((attrs['name'] ?? '').isNotEmpty) 'name': attrs['name'],
      if ((attrs['id'] ?? '').isNotEmpty) 'id': attrs['id'],
      if ((attrs['placeholder'] ?? '').isNotEmpty)
        'placeholder': clipText(attrs['placeholder']!, 120),
      if ((attrs['value'] ?? '').isNotEmpty)
        'value': clipText(attrs['value']!, 200),
      if (attrs.containsKey('checked')) 'checked': true,
      if (attrs.containsKey('disabled')) 'disabled': true,
    });
    if (inputs.length >= 100) break;
  }
  return inputs;
}

/// Builds a bounded, DOM-ish snapshot of the current page.
Map<String, dynamic> buildBrowserSnapshot({
  required String title,
  required String url,
  required String html,
  EngineScene? scene,
  int maxChars = 12000,
  int maxBoxes = 200,
  double scrollX = 0,
  double scrollY = 0,
}) {
  final charLimit = math.max(256, maxChars);
  final boxLimit = math.max(1, maxBoxes);
  final boxes = scene?.boxes ?? const <SceneBox>[];

  final textParts = <String>[];
  for (final b in boxes) {
    if (b.kind != 'text') continue;
    final t = (b.text ?? '').trim();
    if (t.isNotEmpty) textParts.add(t);
  }
  var text = textParts.join('\n').trim();
  if (text.isEmpty) text = extractHtmlText(html);

  final links = <Map<String, dynamic>>[];
  for (final b in boxes) {
    final href = b.href;
    if (href == null || href.trim().isEmpty) continue;
    links.add(<String, dynamic>{
      'text': clipText((b.text ?? '').trim(), 200),
      'href': href,
      'boxId': b.id,
    });
    if (links.length >= 100) break;
  }
  if (links.isEmpty) links.addAll(parseHtmlLinks(html).take(100));

  final inputs = <Map<String, dynamic>>[];
  for (final b in boxes) {
    if (b.kind != 'input' && b.kind != 'select' && b.kind != 'textarea') {
      continue;
    }
    inputs.add(<String, dynamic>{
      'domId': b.domId,
      'kind': b.kind,
      'type': b.inputType,
      'value': clipText(b.value, 200),
      if (b.placeholder.isNotEmpty)
        'placeholder': clipText(b.placeholder, 120),
      'checked': b.checked,
      'disabled': b.disabled,
      'rect': <double>[
        _round2(b.x),
        _round2(b.y),
        _round2(b.w),
        _round2(b.h),
      ],
      if (b.options.isNotEmpty)
        'options': b.options
            .take(20)
            .map((o) => <String, dynamic>{
                  'value': o.value,
                  'label': clipText(o.label, 80),
                })
            .toList(growable: false),
    });
    if (inputs.length >= 100) break;
  }
  if (inputs.isEmpty) inputs.addAll(parseHtmlInputs(html).take(100));

  final forms = parseHtmlForms(html).take(50).toList(growable: true);
  final boxSummaries = boxes
      .take(boxLimit)
      .map(summarizeSceneBox)
      .toList(growable: true);

  final snapshot = <String, dynamic>{
    'title': title,
    'url': url,
    if (scene != null)
      'viewport': <String, dynamic>{
        'width': _round2(scene.width),
        'height': _round2(scene.height),
      },
    'scroll': <String, dynamic>{
      'x': _round2(scrollX),
      'y': _round2(scrollY),
    },
    'text': text,
    'links': links,
    'forms': forms,
    'inputs': inputs,
    'boxes': boxSummaries,
    'counts': <String, dynamic>{
      'boxes': boxes.length,
      'links': links.length,
      'forms': forms.length,
      'inputs': inputs.length,
    },
    'truncated': false,
  };
  return fitSnapshotToChars(snapshot, charLimit);
}

/// Trims a snapshot so its JSON encoding fits within [maxChars].
Map<String, dynamic> fitSnapshotToChars(
    Map<String, dynamic> snapshot, int maxChars) {
  if (jsonEncode(snapshot).length <= maxChars) return snapshot;
  snapshot['truncated'] = true;
  var guard = 0;
  while (jsonEncode(snapshot).length > maxChars && guard++ < 500) {
    final over = jsonEncode(snapshot).length - maxChars;
    final text = '${snapshot['text'] ?? ''}';
    if (text.isNotEmpty) {
      final nextLen = math.max(0, text.length - over - 1);
      snapshot['text'] =
          nextLen <= 0 ? '' : '${text.substring(0, nextLen)}…';
      continue;
    }
    final boxes = snapshot['boxes'];
    if (boxes is List && boxes.isNotEmpty) {
      boxes.removeLast();
      continue;
    }
    final links = snapshot['links'];
    if (links is List && links.isNotEmpty) {
      links.removeLast();
      continue;
    }
    final forms = snapshot['forms'];
    if (forms is List && forms.isNotEmpty) {
      forms.removeLast();
      continue;
    }
    final inputs = snapshot['inputs'];
    if (inputs is List && inputs.isNotEmpty) {
      inputs.removeLast();
      continue;
    }
    final title = '${snapshot['title'] ?? ''}';
    if (title.isNotEmpty) {
      final nextLen = math.max(0, title.length - over - 1);
      snapshot['title'] =
          nextLen <= 0 ? '' : '${title.substring(0, nextLen)}…';
      continue;
    }
    final url = '${snapshot['url'] ?? ''}';
    if (url.isNotEmpty) {
      final nextLen = math.max(0, url.length - over - 1);
      snapshot['url'] = nextLen <= 0 ? '' : '${url.substring(0, nextLen)}…';
      continue;
    }
    break;
  }
  return snapshot;
}

// ---------------------------------------------------------------------------
// JSON Schema validation (subset used by tool input schemas)
// ---------------------------------------------------------------------------

class McpSchemaValidator {
  static List<String> validate(
    Map<String, dynamic> schema,
    Object? value, {
    String path = 'arguments',
  }) {
    final errors = <String>[];
    _validate(schema, value, path, errors);
    return errors;
  }

  static void _validate(
    Map<String, dynamic> schema,
    Object? value,
    String path,
    List<String> errors,
  ) {
    final anyOf = schema['anyOf'];
    if (anyOf is List) {
      final matched = anyOf.any((sub) {
        if (sub is! Map) return false;
        final subErrors = <String>[];
        _validate(Map<String, dynamic>.from(sub), value, path, subErrors);
        return subErrors.isEmpty;
      });
      if (!matched) {
        errors.add('$path must match at least one allowed form');
        return;
      }
    }
    final oneOf = schema['oneOf'];
    if (oneOf is List) {
      var matches = 0;
      for (final sub in oneOf) {
        if (sub is! Map) continue;
        final subErrors = <String>[];
        _validate(Map<String, dynamic>.from(sub), value, path, subErrors);
        if (subErrors.isEmpty) matches++;
      }
      if (matches != 1) {
        errors.add('$path must match exactly one allowed form');
        return;
      }
    }

    final type = schema['type'];
    if (type is String && !_matchesType(type, value)) {
      errors.add('$path must be $type');
      return;
    }
    if (type is List &&
        !type.any((t) => t is String && _matchesType(t, value))) {
      errors.add('$path must be one of ${type.join(', ')}');
      return;
    }

    final allowed = schema['enum'];
    if (allowed is List &&
        !allowed.any((candidate) => candidate == value)) {
      errors.add('$path must be one of ${allowed.join(', ')}');
    }

    if (value is String) {
      final minLength = schema['minLength'];
      if (minLength is int && value.length < minLength) {
        errors.add('$path must be at least $minLength characters');
      }
      final maxLength = schema['maxLength'];
      if (maxLength is int && value.length > maxLength) {
        errors.add('$path must be at most $maxLength characters');
      }
      final pattern = schema['pattern'];
      if (pattern is String) {
        try {
          if (!RegExp(pattern).hasMatch(value)) {
            errors.add('$path does not match required pattern');
          }
        } catch (_) {}
      }
    }

    if (value is num) {
      final minimum = schema['minimum'];
      if (minimum is num && value < minimum) {
        errors.add('$path must be >= $minimum');
      }
      final maximum = schema['maximum'];
      if (maximum is num && value > maximum) {
        errors.add('$path must be <= $maximum');
      }
      final exclusiveMinimum = schema['exclusiveMinimum'];
      if (exclusiveMinimum is num && value <= exclusiveMinimum) {
        errors.add('$path must be > $exclusiveMinimum');
      }
    }

    if (value is Map) {
      final props = schema['properties'];
      final propSchemas = <String, Map<String, dynamic>>{};
      if (props is Map) {
        props.forEach((key, propSchema) {
          if (propSchema is Map) {
            propSchemas['$key'] =
                Map<String, dynamic>.from(propSchema);
          }
        });
      }
      final required = schema['required'];
      if (required is List) {
        for (final req in required) {
          if (req is String && !value.containsKey(req)) {
            errors.add('$path.$req is required');
          }
        }
      }
      if (schema['additionalProperties'] == false) {
        for (final key in value.keys) {
          final name = '$key';
          if (!propSchemas.containsKey(name)) {
            errors.add('$path.$name is not allowed');
          }
        }
      }
      propSchemas.forEach((key, propSchema) {
        if (value.containsKey(key)) {
          _validate(propSchema, value[key], '$path.$key', errors);
        }
      });
    }

    if (value is List) {
      final minItems = schema['minItems'];
      if (minItems is int && value.length < minItems) {
        errors.add('$path must have at least $minItems items');
      }
      final maxItems = schema['maxItems'];
      if (maxItems is int && value.length > maxItems) {
        errors.add('$path must have at most $maxItems items');
      }
      final items = schema['items'];
      if (items is Map) {
        final itemSchema = Map<String, dynamic>.from(items);
        for (var i = 0; i < value.length; i++) {
          _validate(itemSchema, value[i], '$path[$i]', errors);
        }
      }
    }
  }

  static bool _matchesType(String type, Object? value) {
    switch (type) {
      case 'object':
        return value is Map;
      case 'array':
        return value is List;
      case 'string':
        return value is String;
      case 'number':
        return value is num;
      case 'integer':
        return value is num &&
            value.isFinite &&
            value == value.roundToDouble();
      case 'boolean':
        return value is bool;
      case 'null':
        return value == null;
      default:
        return true;
    }
  }
}

// ---------------------------------------------------------------------------
// Tool responses
// ---------------------------------------------------------------------------

class McpToolResponse {
  final List<Map<String, dynamic>> content;
  final Map<String, dynamic>? structuredContent;
  final bool isError;

  const McpToolResponse({
    required this.content,
    this.structuredContent,
    this.isError = false,
  });

  factory McpToolResponse.json(Map<String, dynamic> data) {
    return McpToolResponse(
      content: <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'text',
          'text': jsonEncode(data),
        },
      ],
      structuredContent: data,
    );
  }

  factory McpToolResponse.image({
    required String mimeType,
    required String data,
    Map<String, dynamic>? structuredContent,
  }) {
    return McpToolResponse(
      content: <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'image',
          'data': data,
          'mimeType': mimeType,
        },
      ],
      structuredContent: structuredContent,
    );
  }

  factory McpToolResponse.error(String message) => McpToolResponse(
        content: <Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'text',
            'text': 'Error: $message',
          },
        ],
        isError: true,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'content': content,
        if (structuredContent != null)
          'structuredContent': structuredContent,
        'isError': isError,
      };

  String get textContent {
    for (final item in content) {
      if (item['type'] == 'text' && item['text'] is String) {
        return item['text'] as String;
      }
    }
    return '';
  }
}

// ---------------------------------------------------------------------------
// Tool registry
// ---------------------------------------------------------------------------

class McpToolContext {
  final McpBrowserSession session;
  final McpPermissionPolicy policy;
  final McpLimits limits;
  final McpAuditLog audit;
  final String toolName;

  const McpToolContext({
    required this.session,
    required this.policy,
    required this.limits,
    required this.audit,
    required this.toolName,
  });
}

typedef _McpToolHandler = Future<McpToolResponse> Function(
  McpToolContext ctx,
  Map<String, dynamic> args,
);

class _McpTool {
  final String name;
  final String title;
  final String description;
  final Map<String, dynamic> inputSchema;
  final Map<String, dynamic> annotations;
  final McpToolPermission permission;
  final _McpToolHandler handler;
  final String? Function(Map<String, dynamic> args)? extraValidate;

  const _McpTool({
    required this.name,
    required this.title,
    required this.description,
    required this.inputSchema,
    required this.annotations,
    required this.permission,
    required this.handler,
    this.extraValidate,
  });
}

int? _intArg(Map<String, dynamic> args, String key) {
  final v = args[key];
  if (v is int) return v;
  if (v is num) return v.round();
  return null;
}

double _doubleArg(Map<String, dynamic> args, String key, double fallback) {
  final v = args[key];
  if (v is num) return v.toDouble();
  return fallback;
}

Map<String, dynamic> _objSchema({
  required Map<String, dynamic> properties,
  List<String>? required,
  String? description,
  List<Map<String, dynamic>>? anyOf,
}) {
  return <String, dynamic>{
    'type': 'object',
    'properties': properties,
    if (required != null && required.isNotEmpty) 'required': required,
    'additionalProperties': false,
    if (description != null) 'description': description,
    if (anyOf != null) 'anyOf': anyOf,
  };
}

Map<String, dynamic> _readOnlyAnnotations() => const <String, dynamic>{
      'readOnlyHint': true,
      'destructiveHint': false,
      'idempotentHint': true,
      'openWorldHint': false,
    };

Map<String, dynamic> _mutatingAnnotations({
  bool destructive = false,
  bool openWorld = false,
  bool idempotent = false,
}) =>
    <String, dynamic>{
      'readOnlyHint': false,
      'destructiveHint': destructive,
      'idempotentHint': idempotent,
      'openWorldHint': openWorld,
    };

/// Registry of browser tools with schemas, policy enforcement, and auditing.
class McpToolRegistry {
  final McpBrowserSession session;
  McpPermissionPolicy policy;
  final McpLimits limits;
  final McpAuditLog audit;
  final void Function(McpAuditEntry entry)? onAudit;
  final Map<String, _McpTool> _tools = <String, _McpTool>{};

  McpToolRegistry({
    required this.session,
    this.policy = const McpPermissionPolicy(),
    this.limits = const McpLimits(),
    McpAuditLog? audit,
    this.onAudit,
  }) : audit = audit ?? McpAuditLog(maxEntries: limits.maxAuditEntries) {
    _registerTools();
  }

  void updatePolicy(McpPermissionPolicy next) {
    policy = next;
  }

  List<String> get toolNames =>
      List<String>.unmodifiable(_tools.keys);

  List<Map<String, dynamic>> listToolsJson() => _tools.values
      .map((t) => <String, dynamic>{
            'name': t.name,
            'title': t.title,
            'description': t.description,
            'inputSchema': t.inputSchema,
            'annotations': t.annotations,
          })
      .toList(growable: false);

  Map<String, dynamic>? schemaFor(String name) => _tools[name]?.inputSchema;

  Future<McpToolResponse> callTool(
    String name,
    Map<String, dynamic> arguments, {
    String? source,
  }) async {
    final sw = Stopwatch()..start();
    final args = Map<String, dynamic>.from(arguments);
    final tool = _tools[name];
    if (tool == null) {
      const message = 'Unknown tool';
      _record(name, args, false, sw, '$message: $name', source);
      throw McpException(
          JsonRpcErrorCode.invalidParams, '$message: $name');
    }
    final errors = McpSchemaValidator.validate(tool.inputSchema, args);
    if (errors.isNotEmpty) {
      final message =
          'Invalid arguments for $name: ${errors.join('; ')}';
      _record(name, args, false, sw, message, source);
      throw McpException(
        JsonRpcErrorCode.invalidParams,
        message,
        data: <String, dynamic>{'errors': errors},
      );
    }
    final extra = tool.extraValidate?.call(args);
    if (extra != null) {
      final message = 'Invalid arguments for $name: $extra';
      _record(name, args, false, sw, message, source);
      throw McpException(
        JsonRpcErrorCode.invalidParams,
        message,
        data: <String, dynamic>{
          'errors': <String>[extra],
        },
      );
    }
    final denial = policy.denialMessage(tool.permission);
    if (denial != null) {
      _record(name, args, false, sw, denial, source);
      return McpToolResponse.error(denial);
    }
    try {
      final ctx = McpToolContext(
        session: session,
        policy: policy,
        limits: limits,
        audit: audit,
        toolName: name,
      );
      final response =
          await tool.handler(ctx, args).timeout(limits.toolTimeout);
      final bounded = _boundResponse(response);
      _record(
        name,
        args,
        !bounded.isError,
        sw,
        bounded.isError ? bounded.textContent : null,
        source,
      );
      return bounded;
    } on TimeoutException {
      final message = 'Tool $name timed out after '
          '${limits.toolTimeout.inMilliseconds} ms';
      _record(name, args, false, sw, message, source);
      return McpToolResponse.error(message);
    } catch (e) {
      final message = e is McpToolException ? e.message : '$e';
      _record(name, args, false, sw, message, source);
      return McpToolResponse.error(message);
    }
  }

  McpToolResponse _boundResponse(McpToolResponse response) {
    final max = limits.maxResultChars;
    var content = response.content;
    var structured = response.structuredContent;
    final isImage = content.length == 1 && content.first['type'] == 'image';
    if (isImage) {
      return response;
    }
    if (content.length == 1 && content.first['type'] == 'text') {
      final text = '${content.first['text'] ?? ''}';
      if (text.length > max) {
        content = <Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'text',
            'text': clipText(text, max),
          },
        ];
      }
    }
    if (structured != null) {
      if (jsonEncode(structured).length > max) {
        structured = <String, dynamic>{'truncated': true};
      }
    }
    return McpToolResponse(
      content: content,
      structuredContent: structured,
      isError: response.isError,
    );
  }

  void _record(
    String tool,
    Map<String, dynamic> args,
    bool ok,
    Stopwatch sw,
    String? error,
    String? source,
  ) {
    final entry = audit.add(
      tool: tool,
      arguments: args,
      ok: ok,
      durationMs: sw.elapsedMilliseconds,
      error: error,
      source: source,
      argChars: limits.auditArgChars,
    );
    onAudit?.call(entry);
  }

  void _tool({
    required String name,
    required String title,
    required String description,
    required Map<String, dynamic> inputSchema,
    required Map<String, dynamic> annotations,
    required McpToolPermission permission,
    required _McpToolHandler handler,
    String? Function(Map<String, dynamic> args)? extraValidate,
  }) {
    _tools[name] = _McpTool(
      name: name,
      title: title,
      description: description,
      inputSchema: inputSchema,
      annotations: annotations,
      permission: permission,
      handler: handler,
      extraValidate: extraValidate,
    );
  }

  void _registerTools() {
    final l = limits;

    _tool(
      name: 'browser_navigate',
      title: 'Navigate',
      description:
          'Load an absolute http(s) URL in the active tab. Requires navigation permission.',
      permission: McpToolPermission.navigation,
      annotations: _mutatingAnnotations(openWorld: true),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'url': <String, dynamic>{
            'type': 'string',
            'minLength': 1,
            'maxLength': l.maxUrlChars,
            'pattern': r'^https?://',
            'description': 'Absolute http:// or https:// URL to load.',
          },
        },
        required: <String>['url'],
      ),
      handler: (ctx, args) async {
        final url = args['url'] as String;
        final uri = Uri.tryParse(url);
        if (uri == null ||
            (uri.scheme != 'http' && uri.scheme != 'https') ||
            uri.host.isEmpty) {
          throw const McpToolException(
              'URL must be an absolute http:// or https:// URL');
        }
        return McpToolResponse.json(await ctx.session.navigate(url));
      },
    );

    _tool(
      name: 'browser_back',
      title: 'Back',
      description:
          'Go back one entry in the active tab history. Requires navigation permission.',
      permission: McpToolPermission.navigation,
      annotations: _mutatingAnnotations(openWorld: true),
      inputSchema: _objSchema(properties: <String, dynamic>{}),
      handler: (ctx, args) async =>
          McpToolResponse.json(await ctx.session.back()),
    );

    _tool(
      name: 'browser_forward',
      title: 'Forward',
      description:
          'Go forward one entry in the active tab history. Requires navigation permission.',
      permission: McpToolPermission.navigation,
      annotations: _mutatingAnnotations(openWorld: true),
      inputSchema: _objSchema(properties: <String, dynamic>{}),
      handler: (ctx, args) async =>
          McpToolResponse.json(await ctx.session.forward()),
    );

    _tool(
      name: 'browser_reload',
      title: 'Reload',
      description:
          'Reload the active tab. Requires navigation permission.',
      permission: McpToolPermission.navigation,
      annotations: _mutatingAnnotations(openWorld: true),
      inputSchema: _objSchema(properties: <String, dynamic>{}),
      handler: (ctx, args) async =>
          McpToolResponse.json(await ctx.session.reload()),
    );

    _tool(
      name: 'browser_eval_js',
      title: 'Evaluate JavaScript',
      description:
          'Evaluate a JavaScript expression in the active page realm and return result, console logs, and error. Requires eval permission; output is size-bounded.',
      permission: McpToolPermission.eval,
      annotations: _mutatingAnnotations(destructive: true),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'script': <String, dynamic>{
            'type': 'string',
            'minLength': 1,
            'maxLength': l.maxScriptChars,
            'description': 'JavaScript source to evaluate in the page realm.',
          },
        },
        required: <String>['script'],
      ),
      handler: (ctx, args) async {
        final raw =
            await ctx.session.evaluate(args['script'] as String);
        final max = ctx.limits.maxResultChars;
        var truncated = false;
        String bound(String input) {
          if (input.length <= max) return input;
          truncated = true;
          return clipText(input, max);
        }

        final rawLogs = raw['logs'];
        final allLogs = rawLogs is List
            ? rawLogs.map((e) => '$e').toList()
            : <String>[];
        final logLimit = ctx.limits.maxLogEntries;
        final selectedLogs = allLogs.length > logLimit
            ? allLogs.sublist(allLogs.length - logLimit)
            : allLogs;
        final logs = selectedLogs.map(bound).toList();
        if (allLogs.length > logs.length) truncated = true;
        final data = <String, dynamic>{
          'result': bound('${raw['result'] ?? ''}'),
          'logs': logs,
          'error': raw['error'] == null ? null : bound('${raw['error']}'),
          if (truncated) 'truncated': true,
        };
        return McpToolResponse.json(data);
      },
    );

    _tool(
      name: 'browser_snapshot',
      title: 'Snapshot',
      description:
          'Summarize the active page: title, URL, text, links, forms, inputs, and scene boxes. Output is capped by maxChars.',
      permission: McpToolPermission.read,
      annotations: _readOnlyAnnotations(),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'maxChars': <String, dynamic>{
            'type': 'integer',
            'minimum': 256,
            'maximum': l.maxSnapshotChars,
            'description': 'Maximum JSON characters to return (default 12000).',
          },
          'maxBoxes': <String, dynamic>{
            'type': 'integer',
            'minimum': 1,
            'maximum': l.maxSceneBoxes,
            'description': 'Maximum scene boxes to include (default 120).',
          },
        },
      ),
      handler: (ctx, args) async {
        final maxChars = math.min(
          _intArg(args, 'maxChars') ?? 12000,
          ctx.limits.maxSnapshotChars,
        );
        final maxBoxes = math.min(
          _intArg(args, 'maxBoxes') ?? 120,
          ctx.limits.maxSceneBoxes,
        );
        return McpToolResponse.json(await ctx.session.snapshot(
          maxChars: maxChars,
          maxBoxes: maxBoxes,
        ));
      },
    );

    _tool(
      name: 'browser_get_scene',
      title: 'Get Scene',
      description:
          'Return the current layout scene as JSON (viewport, background, scene boxes).',
      permission: McpToolPermission.read,
      annotations: _readOnlyAnnotations(),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'maxBoxes': <String, dynamic>{
            'type': 'integer',
            'minimum': 1,
            'maximum': l.maxSceneBoxes,
            'description': 'Maximum scene boxes to include (default 100).',
          },
        },
      ),
      handler: (ctx, args) async {
        final maxBoxes = math.min(
          _intArg(args, 'maxBoxes') ?? 100,
          ctx.limits.maxSceneBoxes,
        );
        return McpToolResponse.json(
            await ctx.session.getScene(maxBoxes: maxBoxes));
      },
    );

    _tool(
      name: 'browser_click',
      title: 'Click',
      description:
          'Click a DOM element by CSS selector or click scene coordinates (x, y). Requires interaction permission.',
      permission: McpToolPermission.interaction,
      annotations: _mutatingAnnotations(destructive: true),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'selector': <String, dynamic>{
            'type': 'string',
            'minLength': 1,
            'maxLength': 512,
            'description': 'CSS selector for the element to click.',
          },
          'x': <String, dynamic>{
            'type': 'number',
            'minimum': 0,
            'maximum': 1000000,
            'description': 'Viewport x coordinate (requires y).',
          },
          'y': <String, dynamic>{
            'type': 'number',
            'minimum': 0,
            'maximum': 1000000,
            'description': 'Viewport y coordinate (requires x).',
          },
        },
        anyOf: <Map<String, dynamic>>[
          <String, dynamic>{
            'required': <String>['selector'],
          },
          <String, dynamic>{
            'required': <String>['x', 'y'],
          },
        ],
      ),
      extraValidate: (args) {
        final hasSelector = args['selector'] != null;
        final hasX = args['x'] != null;
        final hasY = args['y'] != null;
        if (hasSelector && (hasX || hasY)) {
          return 'provide either selector or x/y, not both';
        }
        if (!hasSelector && !(hasX && hasY)) {
          return 'provide selector or both x and y';
        }
        return null;
      },
      handler: (ctx, args) async {
        final selector = args['selector'] as String?;
        if (selector != null) {
          final raw = await ctx.session.click(selector: selector);
          if (raw['clicked'] == false || raw['error'] != null) {
            throw McpToolException(
                '${raw['error'] ?? 'Click failed for selector: $selector'}');
          }
          return McpToolResponse.json(raw);
        }
        final raw = await ctx.session.click(
          x: (args['x'] as num).toDouble(),
          y: (args['y'] as num).toDouble(),
        );
        if (raw['clicked'] == false || raw['error'] != null) {
          throw McpToolException(
              '${raw['error'] ?? 'Click failed at ${args['x']},${args['y']}'}');
        }
        return McpToolResponse.json(raw);
      },
    );

    _tool(
      name: 'browser_type',
      title: 'Type Text',
      description:
          'Set the value of a form control (selector or focused element), fire input/change events, and optionally submit its form. Requires interaction permission.',
      permission: McpToolPermission.interaction,
      annotations: _mutatingAnnotations(),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'selector': <String, dynamic>{
            'type': 'string',
            'minLength': 1,
            'maxLength': 512,
            'description':
                'CSS selector of the input/textarea/select. Omit to use the focused element.',
          },
          'text': <String, dynamic>{
            'type': 'string',
            'maxLength': l.maxTextChars,
            'description': 'Value to set.',
          },
          'submit': <String, dynamic>{
            'type': 'boolean',
            'description': 'Submit the owning form after setting the value.',
          },
        },
        required: <String>['text'],
      ),
      handler: (ctx, args) async {
        final raw = await ctx.session.typeText(
          selector: args['selector'] as String?,
          text: args['text'] as String,
          submit: args['submit'] == true,
        );
        if (raw['ok'] == false || raw['error'] != null) {
          throw McpToolException(
              '${raw['error'] ?? 'Typing failed'}');
        }
        return McpToolResponse.json(raw);
      },
    );

    _tool(
      name: 'browser_set_value',
      title: 'Set Value',
      description:
          'Set a form control value by CSS selector and fire input/change events. Requires interaction permission.',
      permission: McpToolPermission.interaction,
      annotations: _mutatingAnnotations(),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'selector': <String, dynamic>{
            'type': 'string',
            'minLength': 1,
            'maxLength': 512,
            'description': 'CSS selector of the form control.',
          },
          'value': <String, dynamic>{
            'type': 'string',
            'maxLength': l.maxTextChars,
            'description': 'New value.',
          },
        },
        required: <String>['selector', 'value'],
      ),
      handler: (ctx, args) async {
        final raw = await ctx.session.setValue(
          selector: args['selector'] as String,
          value: args['value'] as String,
        );
        if (raw['ok'] == false || raw['error'] != null) {
          throw McpToolException('${raw['error'] ?? 'set_value failed'}');
        }
        return McpToolResponse.json(raw);
      },
    );

    _tool(
      name: 'browser_scroll',
      title: 'Scroll',
      description:
          'Scroll the active page by (dx, dy) pixels. Requires interaction permission.',
      permission: McpToolPermission.interaction,
      annotations: _mutatingAnnotations(),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'dx': <String, dynamic>{
            'type': 'number',
            'minimum': -100000,
            'maximum': 100000,
            'description': 'Horizontal delta in pixels (default 0).',
          },
          'dy': <String, dynamic>{
            'type': 'number',
            'minimum': -100000,
            'maximum': 100000,
            'description': 'Vertical delta in pixels (default 0).',
          },
        },
      ),
      handler: (ctx, args) async {
        final dx = _doubleArg(args, 'dx', 0);
        final dy = _doubleArg(args, 'dy', 0);
        return McpToolResponse.json(
            await ctx.session.scroll(dx: dx, dy: dy));
      },
    );

    _tool(
      name: 'browser_screenshot',
      title: 'Screenshot',
      description:
          'Capture a PNG screenshot when the host provides a rendering surface (in-app bridge). The standalone headless session returns an honest error when unavailable.',
      permission: McpToolPermission.read,
      annotations: _readOnlyAnnotations(),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'format': <String, dynamic>{
            'type': 'string',
            'enum': <String>['png'],
            'description': 'Image format (only png is supported).',
          },
        },
      ),
      handler: (ctx, args) async {
        final format = (args['format'] as String?) ?? 'png';
        if (format != 'png') {
          throw McpToolException('Unsupported screenshot format: $format');
        }
        final raw = await ctx.session.screenshot(format: format);
        if (raw['error'] != null) {
          throw McpToolException('${raw['error']}');
        }
        final b64 = raw['base64'];
        final mime = '${raw['mimeType'] ?? 'image/png'}';
        if (b64 is! String || b64.isEmpty) {
          throw const McpToolException(
              'Screenshot unavailable: session returned no image data');
        }
        if (b64.length > ctx.limits.maxScreenshotBase64Chars) {
          throw McpToolException(
              'Screenshot exceeds size limit (${ctx.limits.maxScreenshotBase64Chars} base64 chars)');
        }
        return McpToolResponse.image(
          mimeType: mime,
          data: b64,
          structuredContent: <String, dynamic>{
            'mimeType': mime,
            if (raw['width'] != null) 'width': raw['width'],
            if (raw['height'] != null) 'height': raw['height'],
            'base64Length': b64.length,
          },
        );
      },
    );

    _tool(
      name: 'browser_console_logs',
      title: 'Console Logs',
      description: 'Return recent console output captured from the page realm.',
      permission: McpToolPermission.read,
      annotations: _readOnlyAnnotations(),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'limit': <String, dynamic>{
            'type': 'integer',
            'minimum': 1,
            'maximum': l.maxLogEntries,
            'description': 'Maximum entries to return (default 100).',
          },
        },
      ),
      handler: (ctx, args) async {
        final limit = math.min(
          _intArg(args, 'limit') ?? 100,
          ctx.limits.maxLogEntries,
        );
        return McpToolResponse.json(
            await ctx.session.consoleLogs(limit: limit));
      },
    );

    _tool(
      name: 'browser_network_log',
      title: 'Network Log',
      description:
          'Return recent document/fetch network requests when the session exposes them.',
      permission: McpToolPermission.read,
      annotations: _readOnlyAnnotations(),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'limit': <String, dynamic>{
            'type': 'integer',
            'minimum': 1,
            'maximum': l.maxLogEntries,
            'description': 'Maximum entries to return (default 100).',
          },
        },
      ),
      handler: (ctx, args) async {
        final limit = math.min(
          _intArg(args, 'limit') ?? 100,
          ctx.limits.maxLogEntries,
        );
        return McpToolResponse.json(
            await ctx.session.networkLog(limit: limit));
      },
    );

    _tool(
      name: 'browser_tabs_list',
      title: 'List Tabs',
      description: 'List open tabs with index, title, URL, and active flag.',
      permission: McpToolPermission.read,
      annotations: _readOnlyAnnotations(),
      inputSchema: _objSchema(properties: <String, dynamic>{}),
      handler: (ctx, args) async =>
          McpToolResponse.json(await ctx.session.tabsList()),
    );

    _tool(
      name: 'browser_tabs_select',
      title: 'Select Tab',
      description: 'Select an open tab by index. Requires navigation permission.',
      permission: McpToolPermission.navigation,
      annotations: _mutatingAnnotations(),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'index': <String, dynamic>{
            'type': 'integer',
            'minimum': 0,
            'description': 'Zero-based tab index.',
          },
        },
        required: <String>['index'],
      ),
      handler: (ctx, args) async => McpToolResponse.json(
          await ctx.session.selectTab(_intArg(args, 'index')!)),
    );

    _tool(
      name: 'browser_wait_for',
      title: 'Wait For',
      description:
          'Wait until the provided selector exists, text appears, and/or expression is truthy (all provided conditions must hold). Returns on match or reports a timeout error. expression requires eval permission.',
      permission: McpToolPermission.read,
      annotations: _readOnlyAnnotations(),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'selector': <String, dynamic>{
            'type': 'string',
            'minLength': 1,
            'maxLength': 512,
            'description': 'CSS selector that must exist.',
          },
          'text': <String, dynamic>{
            'type': 'string',
            'minLength': 1,
            'maxLength': 4096,
            'description': 'Text that must appear in the page text (case-insensitive).',
          },
          'expression': <String, dynamic>{
            'type': 'string',
            'minLength': 1,
            'maxLength': l.maxScriptChars,
            'description':
                'JavaScript boolean expression that must evaluate to true (requires eval permission).',
          },
          'timeoutMs': <String, dynamic>{
            'type': 'integer',
            'minimum': 0,
            'maximum': 60000,
            'description': 'Timeout in milliseconds (default 5000).',
          },
        },
      ),
      extraValidate: (args) {
        final hasSelector = args['selector'] != null;
        final hasText = args['text'] != null;
        final hasExpression = args['expression'] != null;
        if (!hasSelector && !hasText && !hasExpression) {
          return 'provide at least one of selector, text, or expression';
        }
        return null;
      },
      handler: (ctx, args) async {
        final expression = args['expression'] as String?;
        if (expression != null && expression.isNotEmpty) {
          final denial =
              ctx.policy.denialMessage(McpToolPermission.eval);
          if (denial != null) {
            throw McpToolException(denial);
          }
        }
        final timeoutMs = math.min(
          _intArg(args, 'timeoutMs') ?? 5000,
          60000,
        );
        return McpToolResponse.json(await ctx.session.waitFor(
          selector: args['selector'] as String?,
          text: args['text'] as String?,
          expression: expression,
          timeoutMs: timeoutMs,
        ));
      },
    );

    _tool(
      name: 'browser_audit_log',
      title: 'Audit Log',
      description:
          'Return recent MCP tool invocations with ok/error status, duration, and source.',
      permission: McpToolPermission.read,
      annotations: _readOnlyAnnotations(),
      inputSchema: _objSchema(
        properties: <String, dynamic>{
          'limit': <String, dynamic>{
            'type': 'integer',
            'minimum': 1,
            'maximum': l.maxAuditEntries,
            'description': 'Maximum entries to return (default 50).',
          },
        },
      ),
      handler: (ctx, args) async {
        final limit = math.min(
          _intArg(args, 'limit') ?? 50,
          ctx.limits.maxAuditEntries,
        );
        final entries = ctx.audit
            .snapshot(limit: limit)
            .map((e) => e.toJson())
            .toList(growable: false);
        return McpToolResponse.json(<String, dynamic>{
          'entries': entries,
          'returned': entries.length,
          'total': ctx.audit.length,
        });
      },
    );
  }
}
