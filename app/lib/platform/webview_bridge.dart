import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'engine_mode.dart';

/// MethodChannel used by the future native WebView plugins.
///
/// Channel protocol (`rust_browser/webview`, protocol version [kWebViewProtocolVersion]):
///
/// Every Dart -> native call sends a map containing `protocolVersion`, `kind`
/// (a [PlatformWebViewKind.id]) and `viewId`.
///
/// | method | request args | response |
/// |---|---|---|
/// | `isAvailable` | `{protocolVersion, kind}` | `bool` or `{available: bool, reason?: String}` |
/// | `create` | `{protocolVersion, kind, viewId, headers, cookies, javascriptEnabled}` | `true`/`{available: bool, reason?}`; native should create the WebView with the given id |
/// | `loadUrl` | `{protocolVersion, kind, viewId, url, headers, cookies}` | any/void |
/// | `evaluateJavascript` | `{protocolVersion, kind, viewId, script}` | result converted to String (or null) |
/// | `goBack` / `goForward` | `{protocolVersion, kind, viewId}` | `bool` |
/// | `reload` | `{protocolVersion, kind, viewId}` | any/void |
/// | `dispose` | `{protocolVersion, kind, viewId}` | any/void |
/// | `postMessage` | `{protocolVersion, kind, viewId, channel, payload}` where `payload` is a JSON-encoded string | any/void |
/// | `injectCookies` | `{protocolVersion, kind, viewId, cookies}` list of cookie maps | any/void |
/// | `setHeaders` | `{protocolVersion, kind, viewId, headers}` | any/void |
/// | `setBounds` | `{protocolVersion, kind, viewId, x, y, width, height, visible?}` | `bool` (optional; missing/NOT_IMPLEMENTED -> `false`) |
/// | `setVisible` | `{protocolVersion, kind, viewId, visible}` | `bool` (optional; missing/NOT_IMPLEMENTED -> `false`) |
/// | `setTextureMode` | `{protocolVersion, kind, viewId, enabled}` | `bool` or `{enabled, textureEmbedding, textureMode, textureId?, reason?}` (optional; missing/NOT_IMPLEMENTED -> `false`) |
/// | `sendPointer` | `{protocolVersion, kind, viewId, type, x, y, button, deltaX, deltaY, modifiers}` | `bool` (optional; missing/NOT_IMPLEMENTED -> `false`) |
/// | `sendKey` | `{protocolVersion, kind, viewId, key, type, modifiers}` | `bool` (optional; missing/NOT_IMPLEMENTED -> `false`) |
///
/// `isAvailable` may return `{available: bool, reason?: String,
/// textureEmbedding?: bool}`; `textureEmbedding` advertises whether the
/// native plugin can render the WebView through a Flutter texture (Linux
/// offscreen WebKitGTK snapshots). `create` also accepts an optional
/// `textureMode` bool and may return `textureMode` / `textureId` fields.
/// `sendPointer` coordinates are relative to the WebView bounds' top-left;
/// `modifiers` is a bitmask (1 shift, 2 control, 4 alt, 8 meta).
///
/// Native -> Dart events are delivered as method calls on the same channel:
/// `onPageStarted({viewId, url})`, `onPageFinished({viewId, url})`,
/// `onTitleChanged({viewId, title})`, `onUrlChanged({viewId, url})`,
/// `onError({viewId, code, description, url?, isMainFrame?})`,
/// `onMessage({viewId, channel, payload, origin?})`.
///
/// Cookies use `{name, value, domain, path, secure, httpOnly, sameSite,
/// expiresAt?}` maps. `expiresAt` is seconds since epoch.
///
/// MissingPluginException / PlatformException codes `UNSUPPORTED`,
/// `NOT_IMPLEMENTED`, `MISSING_PLUGIN`, `UNAVAILABLE` are translated into
/// [WebViewUnsupportedException]; other platform errors become
/// [WebViewChannelException].
const String kWebViewChannelName = 'rust_browser/webview';
const int kWebViewProtocolVersion = 1;

/// Native kind id implemented by the iOS WKWebView plugin.
///
/// [PlatformWebViewKind] currently only models `macos_wkwebview` for Apple
/// platforms. This constant lets callers probe and talk to the iOS plugin via
/// [MethodChannelWebViewHost.iosWKWebView] / [MethodChannelWebViewHost.probeKindIdAvailability]
/// until an iOS enum value is added to `engine_mode.dart`.
const String kIOSWebViewKindId = 'ios_wkwebview';

class WebViewUnsupportedException implements Exception {
  const WebViewUnsupportedException({
    required this.kind,
    required this.operation,
    required this.message,
    this.code,
  });

  final PlatformWebViewKind kind;
  final String operation;
  final String message;
  final String? code;

  @override
  String toString() {
    return 'WebViewUnsupportedException(${kind.id} $operation'
        '${code == null ? '' : ' [$code]'}): $message';
  }
}

/// Capability probe result returned by `isAvailable`.
class WebViewKindCapabilities {
  const WebViewKindCapabilities({
    required this.available,
    this.reason,
    this.textureEmbedding = false,
  });

  final bool available;
  final String? reason;

  /// True when the native plugin can display the WebView as a Flutter
  /// texture (for example Linux offscreen WebKitGTK snapshots registered via
  /// `FlTextureRegistrar`). Older plugins omit this field -> false.
  final bool textureEmbedding;

  /// Alias for [textureEmbedding] used by some native responses.
  bool get embeddedTexture => textureEmbedding;
}

class WebViewChannelException implements Exception {
  const WebViewChannelException({
    required this.operation,
    required this.code,
    required this.message,
    this.details,
  });

  final String operation;
  final String code;
  final String message;
  final Object? details;

  @override
  String toString() {
    return 'WebViewChannelException($operation [$code]): $message'
        '${details == null ? '' : ' details=$details'}';
  }
}

class WebViewCookie {
  const WebViewCookie({
    required this.name,
    required this.value,
    required this.domain,
    this.path = '/',
    this.secure = false,
    this.httpOnly = false,
    this.sameSite = 'Lax',
    this.expiresAt,
  });

  final String name;
  final String value;
  final String domain;
  final String path;
  final bool secure;
  final bool httpOnly;
  final String sameSite;
  final DateTime? expiresAt;

  Map<String, Object?> toJson() => {
        'name': name,
        'value': value,
        'domain': domain,
        'path': path,
        'secure': secure,
        'httpOnly': httpOnly,
        'sameSite': sameSite,
        if (expiresAt != null)
          'expiresAt': expiresAt!.toUtc().millisecondsSinceEpoch ~/ 1000,
      };

  factory WebViewCookie.fromJson(Map<String, dynamic> json) {
    final expiresRaw = json['expiresAt'];
    DateTime? expiresAt;
    if (expiresRaw is num) {
      expiresAt = DateTime.fromMillisecondsSinceEpoch(
        expiresRaw.toInt() * 1000,
        isUtc: true,
      );
    } else if (expiresRaw != null) {
      expiresAt = DateTime.tryParse(expiresRaw.toString())?.toUtc();
    }
    return WebViewCookie(
      name: json['name']?.toString() ?? '',
      value: json['value']?.toString() ?? '',
      domain: json['domain']?.toString() ?? '',
      path: json['path']?.toString() ?? '/',
      secure: json['secure'] == true,
      httpOnly: json['httpOnly'] == true,
      sameSite: json['sameSite']?.toString() ?? 'Lax',
      expiresAt: expiresAt,
    );
  }
}

class WebViewError {
  const WebViewError({
    required this.code,
    required this.description,
    this.url,
    this.isMainFrame = true,
  });

  final int code;
  final String description;
  final String? url;
  final bool isMainFrame;

  @override
  String toString() =>
      'WebViewError($code${url == null ? '' : ' $url'}: $description)';
}

class WebViewMessage {
  const WebViewMessage({
    required this.channel,
    this.payload,
    this.origin,
  });

  final String channel;
  final Object? payload;
  final String? origin;

  Object? get data => payload;
}

/// Contract implemented by native WebView hosts (real or fake).
abstract class WebViewHost {
  PlatformWebViewKind get kind;

  void Function(String url)? onPageStarted;
  void Function(String url)? onPageFinished;
  void Function(String title)? onTitleChanged;
  void Function(String url)? onUrlChanged;
  void Function(WebViewError error)? onError;
  void Function(WebViewMessage message)? onMessage;

  /// Prepares the native view. Returns false when unsupported/unavailable.
  Future<bool> initialize() async => true;

  bool get isAvailable => true;

  Future<void> loadUrl(
    String url, {
    Map<String, String>? headers,
    List<WebViewCookie>? cookies,
  });

  Future<String?> evaluateJavascript(String script);

  Future<bool> goBack();

  Future<bool> goForward();

  Future<void> reload();

  Future<void> dispose();

  /// Dart -> page message bridge for [channel].
  Future<void> postMessage(String channel, Object? payload);

  Future<void> injectCookies(List<WebViewCookie> cookies);

  Future<void> setHeaders(Map<String, String> headers);

  /// True when the native plugin can display the WebView as a Flutter
  /// texture. Platforms without texture embedding report false.
  bool get textureEmbeddingSupported => false;

  /// True when the WebView is currently rendered into Flutter texture
  /// [textureId] rather than a native child widget/window.
  bool get usesTexture => false;

  /// Honest fallback capability flag: true only when the WebView is actually
  /// embedded through a Flutter texture (same as [usesTexture]).
  bool get embeddedTexture => usesTexture;

  /// Flutter texture id when the host is using texture embedding, else null.
  int? get textureId => null;

  /// Reason reported by native code when texture mode was requested but the
  /// plugin fell back to its overlay/window path.
  String? get textureFallbackReason => null;

  /// Optional embedded-view geometry update (logical pixels relative to the
  /// Flutter view). Native platforms without embedded WebView support return
  /// false; callers should treat this as best-effort.
  Future<bool> setBounds({
    required double x,
    required double y,
    required double width,
    required double height,
    bool? visible,
  }) async =>
      false;

  /// Optional embedded-view visibility toggle. Returns false when unsupported.
  Future<bool> setVisible(bool visible) async => false;

  /// Optional Flutter-texture embedding toggle. When enabled and supported,
  /// [usesTexture] becomes true and [textureId] identifies the `Texture`
  /// widget to display. Missing/unimplemented native support returns false
  /// without disabling the host.
  Future<bool> setTextureMode(bool enabled) async => false;

  /// Optional pointer event forwarding for texture-rendered WebViews where
  /// Flutter owns the hit-testing surface. [type] is one of `down`, `up`,
  /// `move`, `wheel`; [x]/[y] are relative to the WebView bounds' top-left.
  /// [button] follows X11/GDK numbering (1 left, 2 middle, 3 right);
  /// [modifiers] is a bitmask (1 shift, 2 control, 4 alt, 8 meta).
  Future<bool> sendPointer({
    required String type,
    required double x,
    required double y,
    int button = 1,
    double deltaX = 0,
    double deltaY = 0,
    int modifiers = 0,
  }) async =>
      false;

  /// Optional keyboard event forwarding for texture-rendered WebViews.
  /// [key] is a single character or a key name such as `Enter`, `Backspace`,
  /// `Tab`, `Escape`, `ArrowLeft`, `Delete`; [type] is `down` or `up`.
  Future<bool> sendKey({
    required String key,
    String type = 'down',
    int modifiers = 0,
  }) async =>
      false;
}

/// [WebViewHost] backed by the `rust_browser/webview` MethodChannel.
class MethodChannelWebViewHost extends WebViewHost {
  MethodChannelWebViewHost({
    required this.kind,
    String? kindId,
    this.viewId = 'default',
    this.textureMode = false,
    MethodChannel? channel,
    Map<String, String>? initialHeaders,
    List<WebViewCookie>? initialCookies,
  })  : _kindId = _normalizeKindId(kindId, kind),
        _channel = channel ?? const MethodChannel(kWebViewChannelName),
        _headers = Map<String, String>.of(initialHeaders ?? const {}),
        _cookies = List<WebViewCookie>.of(initialCookies ?? const []) {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  /// Convenience constructor for the iOS WKWebView plugin, which uses the
  /// `rust_browser/webview` protocol with kind [kIOSWebViewKindId].
  ///
  /// [kind] is exposed as [PlatformWebViewKind.macosWKWebView] only because
  /// [PlatformWebViewKind] has no iOS value yet; the wire payload uses
  /// [kIOSWebViewKindId].
  factory MethodChannelWebViewHost.iosWKWebView({
    String viewId = 'default',
    MethodChannel? channel,
    Map<String, String>? initialHeaders,
    List<WebViewCookie>? initialCookies,
  }) {
    return MethodChannelWebViewHost(
      kind: PlatformWebViewKind.macosWKWebView,
      kindId: kIOSWebViewKindId,
      viewId: viewId,
      channel: channel,
      initialHeaders: initialHeaders,
      initialCookies: initialCookies,
    );
  }

  static String _normalizeKindId(String? kindId, PlatformWebViewKind kind) {
    final trimmed = kindId?.trim().toLowerCase() ?? '';
    return trimmed.isEmpty ? kind.id : trimmed;
  }

  @override
  final PlatformWebViewKind kind;
  final String _kindId;

  /// Kind id sent over the MethodChannel (defaults to [kind.id], or
  /// [kIOSWebViewKindId] for [MethodChannelWebViewHost.iosWKWebView]).
  String get protocolKindId => _kindId;

  /// When true, the `create` request asks the native plugin to start in
  /// Flutter texture mode (`textureMode: true`). Platforms that cannot embed
  /// as a texture ignore the hint; inspect [usesTexture] / [textureId] after
  /// [initialize].
  final bool textureMode;

  final String viewId;
  final MethodChannel _channel;
  Map<String, String> _headers;
  List<WebViewCookie> _cookies;

  bool _initialized = false;
  bool _available = false;
  bool _disposed = false;
  bool _textureEmbeddingSupported = false;
  bool _textureMode = false;
  int? _textureId;
  String? _textureFallbackReason;
  String? _unsupportedReason;

  @override
  bool get isAvailable => _available;
  String? get unsupportedReason => _unsupportedReason;
  @override
  bool get textureEmbeddingSupported => _textureEmbeddingSupported;
  @override
  bool get usesTexture => _textureMode && _textureId != null;
  @override
  int? get textureId => _textureId;
  @override
  String? get textureFallbackReason => _textureFallbackReason;
  Map<String, String> get headers => Map.unmodifiable(_headers);
  List<WebViewCookie> get cookies => List.unmodifiable(_cookies);

  Map<String, Object?> _args([Map<String, Object?> extra = const {}]) => {
        'protocolVersion': kWebViewProtocolVersion,
        'kind': _kindId,
        'viewId': viewId,
        ...extra,
      };

  Future<T?> _invoke<T>(
    String method, [
    Map<String, Object?> extra = const {},
  ]) async {
    try {
      return await _channel.invokeMethod<T>(method, _args(extra));
    } on MissingPluginException catch (e) {
      _available = false;
      _unsupportedReason =
          'No native WebView plugin registered for $kWebViewChannelName '
          '(${kind.id}) during $method: MissingPluginException '
          '(${e.message ?? 'no implementation found'})';
      throw WebViewUnsupportedException(
        kind: kind,
        operation: method,
        message: _unsupportedReason!,
        code: 'MISSING_PLUGIN',
      );
    } on PlatformException catch (e) {
      const unsupportedCodes = {
        'UNSUPPORTED',
        'NOT_IMPLEMENTED',
        'MISSING_PLUGIN',
        'UNAVAILABLE',
      };
      if (unsupportedCodes.contains(e.code)) {
        _available = false;
        _unsupportedReason =
            'Native WebView ${kind.id} is unsupported during $method: '
            '${e.message ?? e.code}';
        throw WebViewUnsupportedException(
          kind: kind,
          operation: method,
          message: _unsupportedReason!,
          code: e.code,
        );
      }
      throw WebViewChannelException(
        operation: method,
        code: e.code,
        message: e.message ?? e.code,
        details: e.details,
      );
    }
  }

  /// Optional methods (for example embedded-view `setBounds`/`setVisible`)
  /// must not mark a working host unavailable when a platform does not
  /// implement them: MissingPluginException and the standard unsupported
  /// error codes resolve to false, while real platform errors still surface
  /// as [WebViewChannelException].
  Future<bool> _invokeOptionalBool(
    String method, [
    Map<String, Object?> extra = const {},
  ]) async {
    try {
      final result = await _channel.invokeMethod<dynamic>(method, _args(extra));
      if (result is bool) return result;
      return true;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      const unsupportedCodes = {
        'UNSUPPORTED',
        'NOT_IMPLEMENTED',
        'MISSING_PLUGIN',
        'UNAVAILABLE',
      };
      if (unsupportedCodes.contains(e.code)) {
        return false;
      }
      throw WebViewChannelException(
        operation: method,
        code: e.code,
        message: e.message ?? e.code,
        details: e.details,
      );
    }
  }

  Future<bool> _readyForOptional(String operation) async {
    if (_disposed) {
      throw StateError('MethodChannelWebViewHost(${kind.id}) is disposed');
    }
    if (!_initialized) {
      await initialize();
    }
    return _available;
  }

  @override
  Future<bool> setBounds({
    required double x,
    required double y,
    required double width,
    required double height,
    bool? visible,
  }) async {
    if (!x.isFinite || !y.isFinite || !width.isFinite || !height.isFinite) {
      throw ArgumentError('setBounds coordinates must be finite');
    }
    if (width < 0 || height < 0) {
      throw ArgumentError('setBounds width and height must be non-negative');
    }
    if (!await _readyForOptional('setBounds')) return false;
    return _invokeOptionalBool('setBounds', {
      'x': x,
      'y': y,
      'width': width,
      'height': height,
      if (visible != null) 'visible': visible,
    });
  }

  @override
  Future<bool> setVisible(bool visible) async {
    if (!await _readyForOptional('setVisible')) return false;
    return _invokeOptionalBool('setVisible', {'visible': visible});
  }

  @override
  Future<bool> setTextureMode(bool enabled) async {
    if (!await _readyForOptional('setTextureMode')) return false;
    try {
      final result = await _channel.invokeMethod<dynamic>(
        'setTextureMode',
        _args({'enabled': enabled}),
      );
      if (result is bool) {
        if (result) {
          _textureMode = enabled;
          if (!enabled) {
            _textureId = null;
            _textureFallbackReason = null;
          }
        }
        return result;
      }
      if (result is Map) {
        final map = Map<String, dynamic>.from(result);
        final reportedEmbedding =
            map['textureEmbedding'] ?? map['embeddedTexture'];
        if (!enabled) {
          if (map['textureMode'] == true) {
            _textureMode = true;
            return false;
          }
          _textureMode = false;
          _textureId = null;
          _textureFallbackReason = null;
          if (reportedEmbedding is bool) {
            _textureEmbeddingSupported =
                reportedEmbedding || _textureEmbeddingSupported;
          }
          return true;
        }
        final rawTextureId = map['textureId'];
        final on = map['enabled'] != false && map['textureMode'] != false;
        if (on && rawTextureId is num) {
          _textureId = rawTextureId.toInt();
          _textureMode = true;
          _textureEmbeddingSupported = true;
          _textureFallbackReason = null;
          return true;
        }
        _textureMode = false;
        _textureId = null;
        if (reportedEmbedding is bool) {
          _textureEmbeddingSupported = reportedEmbedding;
        }
        _textureFallbackReason = map['reason']?.toString() ??
            'Native texture mode is unavailable';
        return false;
      }
      return false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      const unsupportedCodes = {
        'UNSUPPORTED',
        'NOT_IMPLEMENTED',
        'MISSING_PLUGIN',
        'UNAVAILABLE',
      };
      if (unsupportedCodes.contains(e.code)) return false;
      throw WebViewChannelException(
        operation: 'setTextureMode',
        code: e.code,
        message: e.message ?? e.code,
        details: e.details,
      );
    }
  }

  @override
  Future<bool> sendPointer({
    required String type,
    required double x,
    required double y,
    int button = 1,
    double deltaX = 0,
    double deltaY = 0,
    int modifiers = 0,
  }) async {
    const allowedTypes = {'down', 'up', 'move', 'wheel'};
    if (!allowedTypes.contains(type)) {
      throw ArgumentError.value(
        type,
        'type',
        'must be one of down, up, move, wheel',
      );
    }
    if (!x.isFinite || !y.isFinite) {
      throw ArgumentError('sendPointer coordinates must be finite');
    }
    if (!deltaX.isFinite || !deltaY.isFinite) {
      throw ArgumentError('sendPointer deltas must be finite');
    }
    if (button <= 0) {
      throw ArgumentError.value(button, 'button', 'must be positive');
    }
    if (!await _readyForOptional('sendPointer')) return false;
    return _invokeOptionalBool('sendPointer', {
      'type': type,
      'x': x,
      'y': y,
      'button': button,
      'deltaX': deltaX,
      'deltaY': deltaY,
      'modifiers': modifiers,
    });
  }

  @override
  Future<bool> sendKey({
    required String key,
    String type = 'down',
    int modifiers = 0,
  }) async {
    if (key.isEmpty) {
      throw ArgumentError.value(key, 'key', 'must not be empty');
    }
    if (type != 'down' && type != 'up') {
      throw ArgumentError.value(type, 'type', 'must be down or up');
    }
    if (!await _readyForOptional('sendKey')) return false;
    return _invokeOptionalBool('sendKey', {
      'key': key,
      'type': type,
      'modifiers': modifiers,
    });
  }

  @override
  Future<bool> initialize() async {
    if (_disposed) return false;
    if (_initialized) return _available;
    _initialized = true;
    try {
      final result = await _invoke<dynamic>('create', {
        'headers': Map<String, String>.from(_headers),
        'cookies': _cookies.map((cookie) => cookie.toJson()).toList(),
        'javascriptEnabled': true,
        if (textureMode) 'textureMode': true,
      });
      if (result is bool) {
        _available = result;
        if (!result) {
          _unsupportedReason =
              'Native WebView ${kind.id} reported unavailable during create';
        }
      } else if (result is Map) {
        final map = Map<String, dynamic>.from(result);
        if (map['available'] == false) {
          _available = false;
          _unsupportedReason = map['reason']?.toString() ??
              'Native WebView ${kind.id} reported unavailable during create';
        } else {
          _available = true;
          final rawTextureId = map['textureId'];
          if (rawTextureId is num) {
            _textureId = rawTextureId.toInt();
          }
          _textureMode = map['textureMode'] == true ||
              map['embeddedTexture'] == true ||
              _textureId != null;
          _textureEmbeddingSupported =
              map['textureEmbedding'] == true ||
                  map['embeddedTexture'] == true ||
                  _textureMode;
          final reason = map['reason']?.toString();
          if (reason != null && reason.isNotEmpty) {
            _textureFallbackReason = reason;
          }
        }
      } else {
        _available = true;
      }
    } on WebViewUnsupportedException {
      _available = false;
    } on WebViewChannelException catch (e) {
      _available = false;
      _unsupportedReason = 'Native WebView ${kind.id} create failed: ${e.message}';
    }
    return _available;
  }

  Future<void> _ensureReady(String operation) async {
    if (_disposed) {
      throw StateError('MethodChannelWebViewHost(${kind.id}) is disposed');
    }
    if (!_initialized) {
      final ok = await initialize();
      if (!ok) {
        throw WebViewUnsupportedException(
          kind: kind,
          operation: operation,
          message: _unsupportedReason ??
              'Native WebView ${kind.id} is unavailable on this device',
          code: 'MISSING_PLUGIN',
        );
      }
      return;
    }
    if (!_available) {
      throw WebViewUnsupportedException(
        kind: kind,
        operation: operation,
        message: _unsupportedReason ??
            'Native WebView ${kind.id} is unavailable on this device',
        code: 'MISSING_PLUGIN',
      );
    }
  }

  @override
  Future<void> loadUrl(
    String url, {
    Map<String, String>? headers,
    List<WebViewCookie>? cookies,
  }) async {
    await _ensureReady('loadUrl');
    final mergedHeaders = headers == null
        ? Map<String, String>.from(_headers)
        : <String, String>{..._headers, ...headers};
    final mergedCookies = cookies == null
        ? List<WebViewCookie>.from(_cookies)
        : <WebViewCookie>[..._cookies, ...cookies];
    await _invoke<dynamic>('loadUrl', {
      'url': url,
      'headers': mergedHeaders,
      'cookies': mergedCookies.map((cookie) => cookie.toJson()).toList(),
    });
  }

  @override
  Future<String?> evaluateJavascript(String script) async {
    await _ensureReady('evaluateJavascript');
    final result =
        await _invoke<dynamic>('evaluateJavascript', {'script': script});
    return result?.toString();
  }

  @override
  Future<bool> goBack() async {
    await _ensureReady('goBack');
    final result = await _invoke<dynamic>('goBack');
    return result == true || result == 1;
  }

  @override
  Future<bool> goForward() async {
    await _ensureReady('goForward');
    final result = await _invoke<dynamic>('goForward');
    return result == true || result == 1;
  }

  @override
  Future<void> reload() async {
    await _ensureReady('reload');
    await _invoke<dynamic>('reload');
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    final shouldNotify = _initialized && _available;
    _disposed = true;
    if (shouldNotify) {
      try {
        await _invoke<dynamic>('dispose');
      } on WebViewUnsupportedException {
        // Best effort during teardown.
      } on WebViewChannelException {
        // Best effort during teardown.
      }
    }
    _available = false;
    _channel.setMethodCallHandler(null);
  }

  @override
  Future<void> postMessage(String channel, Object? payload) async {
    await _ensureReady('postMessage');
    await _invoke<dynamic>('postMessage', {
      'channel': channel,
      'payload': jsonEncode(payload),
    });
  }

  @override
  Future<void> injectCookies(List<WebViewCookie> cookies) async {
    await _ensureReady('injectCookies');
    _cookies.addAll(cookies);
    await _invoke<dynamic>('injectCookies', {
      'cookies': cookies.map((cookie) => cookie.toJson()).toList(),
    });
  }

  @override
  Future<void> setHeaders(Map<String, String> headers) async {
    await _ensureReady('setHeaders');
    _headers = Map<String, String>.of(headers);
    await _invoke<dynamic>('setHeaders', {
      'headers': Map<String, String>.from(_headers),
    });
  }

  Object? _decodePayload(Object? raw) {
    if (raw is String) {
      try {
        return jsonDecode(raw);
      } catch (_) {
        return raw;
      }
    }
    return raw;
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    final args = call.arguments is Map
        ? Map<String, dynamic>.from(call.arguments as Map)
        : const <String, dynamic>{};
    final targetView = args['viewId']?.toString();
    if (targetView != null && targetView != viewId) return null;

    switch (call.method) {
      case 'onPageStarted':
        final url = args['url']?.toString();
        if (url != null) onPageStarted?.call(url);
        break;
      case 'onPageFinished':
        final url = args['url']?.toString();
        if (url != null) onPageFinished?.call(url);
        break;
      case 'onTitleChanged':
        final title = args['title']?.toString();
        if (title != null) onTitleChanged?.call(title);
        break;
      case 'onUrlChanged':
        final url = args['url']?.toString();
        if (url != null) onUrlChanged?.call(url);
        break;
      case 'onError':
        onError?.call(WebViewError(
          code: (args['code'] as num?)?.toInt() ?? -1,
          description: args['description']?.toString() ?? 'Unknown WebView error',
          url: args['url']?.toString(),
          isMainFrame: args['isMainFrame'] != false,
        ));
        break;
      case 'onMessage':
        onMessage?.call(WebViewMessage(
          channel: args['channel']?.toString() ?? 'default',
          payload: _decodePayload(args['payload']),
          origin: args['origin']?.toString(),
        ));
        break;
      default:
        // Ignore unknown native events for forward compatibility.
        break;
    }
    return null;
  }

  /// Probes native plugin availability for [kind] via the `isAvailable`
  /// method. Missing plugins and platform errors resolve to false.
  static Future<bool> probeKindAvailability(
    PlatformWebViewKind kind, {
    MethodChannel? channel,
    int protocolVersion = kWebViewProtocolVersion,
  }) {
    return probeKindIdAvailability(
      kind.id,
      channel: channel,
      protocolVersion: protocolVersion,
    );
  }

  /// Probes native plugin availability and capabilities (including
  /// `textureEmbedding`) for a raw protocol kind id via `isAvailable`.
  /// Missing plugins, unsupported kinds and platform errors resolve to
  /// unavailable/false capabilities.
  static Future<WebViewKindCapabilities> probeKindCapabilities(
    String kindId, {
    MethodChannel? channel,
    int protocolVersion = kWebViewProtocolVersion,
  }) async {
    final normalized = kindId.trim().toLowerCase();
    if (normalized.isEmpty) {
      return const WebViewKindCapabilities(
        available: false,
        reason: 'Empty WebView kind',
      );
    }
    final ch = channel ?? const MethodChannel(kWebViewChannelName);
    try {
      final result = await ch.invokeMethod<dynamic>('isAvailable', {
        'protocolVersion': protocolVersion,
        'kind': normalized,
      });
      if (result is bool) {
        return WebViewKindCapabilities(available: result);
      }
      if (result is Map) {
        return WebViewKindCapabilities(
          available: result['available'] == true,
          reason: result['reason']?.toString(),
          textureEmbedding: result['textureEmbedding'] == true ||
              result['embeddedTexture'] == true,
        );
      }
      return WebViewKindCapabilities(available: result == true);
    } on MissingPluginException {
      return const WebViewKindCapabilities(available: false);
    } on PlatformException {
      return const WebViewKindCapabilities(available: false);
    } catch (_) {
      return const WebViewKindCapabilities(available: false);
    }
  }

  /// Probes native plugin capabilities for [kind] via `isAvailable`.
  static Future<WebViewKindCapabilities> probeCapabilities(
    PlatformWebViewKind kind, {
    MethodChannel? channel,
    int protocolVersion = kWebViewProtocolVersion,
  }) {
    return probeKindCapabilities(
      kind.id,
      channel: channel,
      protocolVersion: protocolVersion,
    );
  }

  /// Probes native plugin availability for a raw protocol kind id via the
  /// `isAvailable` method. This supports platforms/kinds not yet represented
  /// by [PlatformWebViewKind] (for example [kIOSWebViewKindId]). Missing
  /// plugins, unsupported kinds and platform errors resolve to false.
  static Future<bool> probeKindIdAvailability(
    String kindId, {
    MethodChannel? channel,
    int protocolVersion = kWebViewProtocolVersion,
  }) async {
    final capabilities = await probeKindCapabilities(
      kindId,
      channel: channel,
      protocolVersion: protocolVersion,
    );
    return capabilities.available;
  }

  /// Probes the iOS WKWebView plugin (`ios_wkwebview`) through `isAvailable`.
  static Future<bool> probeIOSWKWebViewAvailability({
    MethodChannel? channel,
    int protocolVersion = kWebViewProtocolVersion,
  }) {
    return probeKindIdAvailability(
      kIOSWebViewKindId,
      channel: channel,
      protocolVersion: protocolVersion,
    );
  }

  /// Detects native WebView capabilities through the MethodChannel. Falls
  /// back to "no native WebView" when no plugin is registered.
  static Future<PlatformWebViewCapabilities> detectCapabilities({
    HostPlatform? platform,
    Map<String, String>? environment,
    MethodChannel? channel,
  }) {
    return PlatformWebViewCapabilities.detect(
      platform: platform,
      environment: environment,
      probe: (kind) => probeKindAvailability(kind, channel: channel),
    );
  }
}

/// A single OS command that can open a URL in the system browser.
class BrowserCommand {
  const BrowserCommand(this.executable, this.arguments);

  final String executable;
  final List<String> arguments;

  String get display => [executable, ...arguments].join(' ');

  Map<String, dynamic> toJson() => {
        'executable': executable,
        'arguments': arguments,
      };
}

class SystemBrowserAttempt {
  const SystemBrowserAttempt({
    required this.command,
    this.exitCode,
    this.stdout = '',
    this.stderr = '',
    this.error,
  });

  final BrowserCommand command;
  final int? exitCode;
  final String stdout;
  final String stderr;
  final String? error;

  bool get succeeded => error == null && exitCode == 0;

  Map<String, dynamic> toJson() => {
        'command': command.display,
        if (exitCode != null) 'exitCode': exitCode,
        if (stdout.isNotEmpty) 'stdout': stdout,
        if (stderr.isNotEmpty) 'stderr': stderr,
        if (error != null) 'error': error,
      };
}

class SystemBrowserResult {
  const SystemBrowserResult({
    required this.url,
    required this.launched,
    required this.supportedPlatform,
    required this.attempts,
    this.command,
    this.error,
  });

  final String url;
  final bool launched;
  final bool supportedPlatform;
  final BrowserCommand? command;
  final List<SystemBrowserAttempt> attempts;
  final String? error;

  Map<String, dynamic> toJson() => {
        'url': url,
        'launched': launched,
        'supportedPlatform': supportedPlatform,
        if (command != null) 'command': command!.display,
        if (error != null) 'error': error,
        'attempts': attempts.map((a) => a.toJson()).toList(),
      };

  @override
  String toString() {
    return 'SystemBrowserResult(url: $url, launched: $launched, '
        'command: ${command?.display}, error: $error)';
  }
}

/// Injectable process runner so command selection can be tested without
/// launching a browser. Matches [Process.run]'s return type.
typedef BrowserProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

/// Launches a URL in the operating system's default browser when no native
/// WebView is available.
///
/// Linux tries `xdg-open`, then `gio open`, then `sensible-browser`.
/// Windows uses `cmd /c start "" <url>`, macOS uses `open <url>`. Android,
/// iOS and unknown platforms return an unsupported result.
class SystemBrowserFallback {
  SystemBrowserFallback({
    HostPlatform? platform,
    Map<String, String>? environment,
    BrowserProcessRunner? processRunner,
    this.timeout = const Duration(seconds: 10),
  })  : platform = platform ?? HostPlatform.current(),
        environment = environment ?? const {},
        _runner = processRunner ?? _defaultRunner;

  final HostPlatform platform;
  final Map<String, String> environment;
  final Duration timeout;
  final BrowserProcessRunner _runner;
  final List<String> _logs = [];

  List<String> get logs => List.unmodifiable(_logs);

  static Future<ProcessResult> _defaultRunner(
    String executable,
    List<String> arguments,
  ) {
    return Process.run(executable, arguments);
  }

  /// Returns an error message when [url] is not an http/https URL with a host,
  /// or null when it is valid.
  static String? validateUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return 'URL is empty';
    if (RegExp(r'[\x00-\x1F\x7F\s]').hasMatch(trimmed)) {
      return 'URL contains whitespace or control characters';
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return 'URL could not be parsed';
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return 'Only http/https URLs are supported '
          '(got "${scheme.isEmpty ? 'no scheme' : scheme}")';
    }
    if (uri.host.isEmpty) return 'URL is missing a host';
    return null;
  }

  static bool isValidUrl(String url) => validateUrl(url) == null;

  /// Commands that would be attempted, in order, for [platform].
  static List<BrowserCommand> commandsFor(HostPlatform platform, String url) {
    switch (platform) {
      case HostPlatform.linux:
        return [
          BrowserCommand('xdg-open', [url]),
          BrowserCommand('gio', ['open', url]),
          BrowserCommand('sensible-browser', [url]),
        ];
      case HostPlatform.windows:
        return [
          BrowserCommand('cmd', ['/c', 'start', '', url]),
        ];
      case HostPlatform.macOS:
        return [
          BrowserCommand('open', [url]),
        ];
      case HostPlatform.android:
      case HostPlatform.iOS:
      case HostPlatform.other:
        return const [];
    }
  }

  bool get isPlatformSupported => commandsFor(platform, 'https://example.invalid').isNotEmpty;

  /// Compact human-readable description of the commands for this platform.
  String get commandSummary {
    final commands = commandsFor(platform, '<url>');
    if (commands.isEmpty) return 'Not supported on ${platform.label}';
    return commands.map((c) => c.display).join(' → ');
  }

  Future<SystemBrowserResult> openUrl(String url) async {
    final trimmed = url.trim();
    final validationError = validateUrl(trimmed);
    if (validationError != null) {
      _logs.add('rejected $trimmed: $validationError');
      return SystemBrowserResult(
        url: trimmed,
        launched: false,
        supportedPlatform: isPlatformSupported,
        attempts: const [],
        error: 'Invalid URL: $validationError',
      );
    }

    final commands = commandsFor(platform, trimmed);
    if (commands.isEmpty) {
      _logs.add('unsupported platform ${platform.id}');
      return SystemBrowserResult(
        url: trimmed,
        launched: false,
        supportedPlatform: false,
        attempts: const [],
        error: 'System browser fallback is not supported on ${platform.label}',
      );
    }

    final attempts = <SystemBrowserAttempt>[];
    String? lastError;
    for (final command in commands) {
      try {
        final result = await _runner(command.executable, command.arguments)
            .timeout(timeout);
        final stdout = result.stdout?.toString() ?? '';
        final stderr = result.stderr?.toString() ?? '';
        if (result.exitCode == 0) {
          attempts.add(SystemBrowserAttempt(
            command: command,
            exitCode: result.exitCode,
            stdout: stdout,
            stderr: stderr,
          ));
          _logs.add('launched $trimmed via ${command.display}');
          return SystemBrowserResult(
            url: trimmed,
            launched: true,
            supportedPlatform: true,
            command: command,
            attempts: List.unmodifiable(attempts),
          );
        }
        final error =
            '${command.executable} exited with code ${result.exitCode}'
            '${stderr.trim().isEmpty ? '' : ': ${stderr.trim()}'}';
        attempts.add(SystemBrowserAttempt(
          command: command,
          exitCode: result.exitCode,
          stdout: stdout,
          stderr: stderr,
          error: error,
        ));
        lastError = error;
      } on TimeoutException {
        final error =
            '${command.executable} timed out after ${timeout.inMilliseconds} ms';
        attempts.add(SystemBrowserAttempt(command: command, error: error));
        lastError = error;
      } on ProcessException catch (e) {
        final error =
            '${command.executable} failed to start: ${e.message} '
            '(errorCode ${e.errorCode})';
        attempts.add(SystemBrowserAttempt(command: command, error: error));
        lastError = error;
      } catch (e) {
        final error = '${command.executable} failed: $e';
        attempts.add(SystemBrowserAttempt(command: command, error: error));
        lastError = error;
      }
      _logs.add(lastError);
    }

    return SystemBrowserResult(
      url: trimmed,
      launched: false,
      supportedPlatform: true,
      attempts: List.unmodifiable(attempts),
      error: 'All system browser launchers failed: ${lastError ?? 'unknown error'}',
    );
  }
}

/// Factory for native WebView hosts. Overridable for tests.
typedef WebViewHostFactory = WebViewHost Function(PlatformWebViewKind kind);

/// Session record for one navigation handled by [HybridEngineHost].
class HybridSession {
  const HybridSession({
    required this.url,
    required this.requestedMode,
    required this.activeMode,
    required this.decision,
    required this.startedAt,
    this.kind,
    this.systemBrowserResult,
    this.error,
  });

  final String url;
  final EngineMode requestedMode;
  final EngineMode activeMode;
  final EngineModeDecision decision;
  final PlatformWebViewKind? kind;
  final SystemBrowserResult? systemBrowserResult;
  final DateTime startedAt;
  final String? error;

  bool get isRustEngine => activeMode == EngineMode.rustEngine;
  bool get isPlatformWebView => activeMode == EngineMode.platformWebView;
  bool get isSystemBrowser => activeMode == EngineMode.systemBrowser;

  bool get success {
    if (error != null) return false;
    switch (activeMode) {
      case EngineMode.rustEngine:
        return true;
      case EngineMode.platformWebView:
        return true;
      case EngineMode.systemBrowser:
        return systemBrowserResult?.launched ?? false;
    }
  }

  @override
  String toString() {
    return 'HybridSession($url -> ${activeMode.id}'
        '${kind == null ? '' : '/${kind!.id}'}'
        '${error == null ? '' : ', error: $error'})';
  }
}

/// Coordinates the Rust engine decision, native WebView hosts and the system
/// browser fallback.
///
/// `openUrl` returns a [HybridSession]. When the session's active mode is
/// `rustEngine`, the caller (home_page) should load the URL in the Rust
/// engine. For `platformWebView` the host is live and callbacks are wired. For
/// `systemBrowser` the URL was handed to the OS browser.
class HybridEngineHost {
  HybridEngineHost({
    required this.policy,
    required PlatformWebViewCapabilities capabilities,
    WebViewHostFactory? webViewHostFactory,
    SystemBrowserFallback? systemBrowser,
    this.onLog,
  })  : _capabilities = capabilities,
        _webViewHostFactory =
            webViewHostFactory ?? ((kind) => MethodChannelWebViewHost(kind: kind)),
        _systemBrowser = systemBrowser ??
            SystemBrowserFallback(platform: capabilities.platform);

  final EngineModePolicy policy;
  final PlatformWebViewCapabilities _capabilities;
  final WebViewHostFactory _webViewHostFactory;
  final SystemBrowserFallback _systemBrowser;
  void Function(String message)? onLog;

  void Function(String url)? onPageStarted;
  void Function(String url)? onPageFinished;
  void Function(String title)? onTitleChanged;
  void Function(String url)? onUrlChanged;
  void Function(WebViewError error)? onError;
  void Function(WebViewMessage message)? onMessage;

  /// Called when the policy's requested mode had to be downgraded (for
  /// example Platform WebView -> System browser because no native plugin is
  /// available).
  void Function(EngineModeDecision requested, EngineModeDecision effective)?
      onFallbackDecision;

  final List<String> _logs = [];
  WebViewHost? _webViewHost;
  PlatformWebViewKind? _activeKind;
  HybridSession? _session;
  bool _disposed = false;

  List<String> get logs => List.unmodifiable(_logs);
  PlatformWebViewCapabilities get capabilities => _capabilities;
  WebViewHost? get webViewHost => _webViewHost;
  PlatformWebViewKind? get activeKind => _activeKind;
  HybridSession? get activeSession => _session;
  String? get currentUrl => _session?.url;
  EngineMode? get activeMode => _session?.activeMode;
  bool get hasActiveNativeWebView =>
      _webViewHost != null && _session?.activeMode == EngineMode.platformWebView;

  void _log(String message) {
    final line = '[HybridEngineHost] $message';
    _logs.add(line);
    onLog?.call(line);
  }

  void _attachCallbacks(WebViewHost host) {
    host.onPageStarted = (url) => onPageStarted?.call(url);
    host.onPageFinished = (url) => onPageFinished?.call(url);
    host.onTitleChanged = (title) => onTitleChanged?.call(title);
    host.onUrlChanged = (url) => onUrlChanged?.call(url);
    host.onError = (error) => onError?.call(error);
    host.onMessage = (message) => onMessage?.call(message);
  }

  /// Resolves the effective mode for [url] without launching anything. This
  /// includes downgrading Platform WebView to System browser when no native
  /// WebView is available.
  EngineModeDecision plan(
    String url, {
    int? statusCode,
    String? title,
    String? jsError,
    int? htmlLength,
    bool forceFailure = false,
  }) {
    final decision = policy.decide(
      url,
      statusCode: statusCode,
      title: title,
      jsError: jsError,
      htmlLength: htmlLength,
      forceFailure: forceFailure,
    );
    if (decision.mode != EngineMode.platformWebView) {
      return decision;
    }
    final available = _capabilities.availableKind(requested: decision.kind);
    if (available == null) {
      return decision.copyWith(
        mode: EngineMode.systemBrowser,
        clearKind: true,
        reason: '${decision.reason}; native WebView unavailable on '
            '${_capabilities.platform.label} — using system browser',
        fallback: true,
      );
    }
    return decision.copyWith(kind: available);
  }

  Future<WebViewHost?> _ensureWebViewHost(PlatformWebViewKind kind) async {
    final existing = _webViewHost;
    if (existing != null &&
        existing.kind == kind &&
        existing.isAvailable &&
        _activeKind == kind) {
      return existing;
    }
    if (existing != null) {
      try {
        await existing.dispose();
      } catch (_) {
        // Best effort replacing a stale host.
      }
      _webViewHost = null;
      _activeKind = null;
    }
    WebViewHost host;
    try {
      host = _webViewHostFactory(kind);
    } catch (e) {
      _log('failed to construct native WebView ${kind.id}: $e');
      return null;
    }
    _attachCallbacks(host);
    try {
      final ok = await host.initialize();
      if (!ok) {
        _log('native WebView ${kind.id} reported unavailable during initialize');
        try {
          await host.dispose();
        } catch (_) {}
        return null;
      }
    } catch (e) {
      _log('native WebView ${kind.id} initialize failed: $e');
      try {
        await host.dispose();
      } catch (_) {}
      return null;
    }
    _webViewHost = host;
    _activeKind = kind;
    return host;
  }

  Future<SystemBrowserResult> _launchSystemBrowser(String url) async {
    try {
      final result = await _systemBrowser.openUrl(url);
      if (result.launched) {
        _log('systemBrowser launched $url via ${result.command?.display}');
      } else {
        _log('systemBrowser failed for $url: ${result.error ?? 'unknown error'}');
      }
      return result;
    } catch (e) {
      _log('systemBrowser threw for $url: $e');
      return SystemBrowserResult(
        url: url,
        launched: false,
        supportedPlatform: false,
        attempts: const [],
        error: 'System browser fallback failed: $e',
      );
    }
  }

  HybridSession _systemBrowserSession({
    required String url,
    required EngineModeDecision decision,
    required EngineMode requestedMode,
    required SystemBrowserResult result,
  }) {
    final session = HybridSession(
      url: url,
      requestedMode: requestedMode,
      activeMode: EngineMode.systemBrowser,
      decision: decision,
      startedAt: DateTime.now(),
      systemBrowserResult: result,
      error: result.launched ? null : result.error,
    );
    _session = session;
    return session;
  }

  /// Selects and starts the appropriate host for [url].
  Future<HybridSession> openUrl(
    String url, {
    int? statusCode,
    String? title,
    String? jsError,
    int? htmlLength,
    bool forceFailure = false,
    Map<String, String>? headers,
    List<WebViewCookie>? cookies,
  }) async {
    if (_disposed) {
      throw StateError('HybridEngineHost has been disposed');
    }
    final requestedDecision = policy.decide(
      url,
      statusCode: statusCode,
      title: title,
      jsError: jsError,
      htmlLength: htmlLength,
      forceFailure: forceFailure,
    );
    final planned = plan(
      url,
      statusCode: statusCode,
      title: title,
      jsError: jsError,
      htmlLength: htmlLength,
      forceFailure: forceFailure,
    );

    if (planned.mode == EngineMode.rustEngine) {
      _log('$url -> rustEngine (${planned.reason})');
      final session = HybridSession(
        url: url,
        requestedMode: requestedDecision.mode,
        activeMode: EngineMode.rustEngine,
        decision: planned,
        startedAt: DateTime.now(),
      );
      _session = session;
      return session;
    }

    if (planned.mode == EngineMode.systemBrowser) {
      if (planned.mode != requestedDecision.mode) {
        _log('$url -> downgraded ${requestedDecision.mode.id} to systemBrowser '
            '(${planned.reason})');
        onFallbackDecision?.call(requestedDecision, planned);
      } else {
        _log('$url -> systemBrowser (${planned.reason})');
      }
      final result = await _launchSystemBrowser(url);
      return _systemBrowserSession(
        url: url,
        decision: planned,
        requestedMode: requestedDecision.mode,
        result: result,
      );
    }

    // Platform WebView path.
    final kind = planned.kind ??
        _capabilities.availableKind(requested: requestedDecision.kind);
    if (kind == null) {
      final downgraded = planned.copyWith(
        mode: EngineMode.systemBrowser,
        clearKind: true,
        reason: '${planned.reason}; native WebView unavailable — '
            'using system browser',
        fallback: true,
      );
      _log('$url -> downgraded to systemBrowser (${downgraded.reason})');
      onFallbackDecision?.call(requestedDecision, downgraded);
      final result = await _launchSystemBrowser(url);
      return _systemBrowserSession(
        url: url,
        decision: downgraded,
        requestedMode: requestedDecision.mode,
        result: result,
      );
    }

    final host = await _ensureWebViewHost(kind);
    if (host == null) {
      final downgraded = planned.copyWith(
        mode: EngineMode.systemBrowser,
        clearKind: true,
        reason: '${planned.reason}; native WebView ${kind.id} failed to '
            'initialize — using system browser',
        fallback: true,
      );
      _log('$url -> downgraded to systemBrowser (${downgraded.reason})');
      onFallbackDecision?.call(requestedDecision, downgraded);
      final result = await _launchSystemBrowser(url);
      return _systemBrowserSession(
        url: url,
        decision: downgraded,
        requestedMode: requestedDecision.mode,
        result: result,
      );
    }

    try {
      await host.loadUrl(url, headers: headers, cookies: cookies);
      final effective = planned.copyWith(kind: kind);
      _log('$url -> platformWebView/${kind.id} '
          '(fallback=${effective.fallback}, reason=${effective.reason})');
      final session = HybridSession(
        url: url,
        requestedMode: requestedDecision.mode,
        activeMode: EngineMode.platformWebView,
        kind: kind,
        decision: effective,
        startedAt: DateTime.now(),
      );
      _session = session;
      return session;
    } on WebViewUnsupportedException catch (e) {
      _log('native WebView ${kind.id} unsupported loading $url: $e');
      final downgraded = planned.copyWith(
        mode: EngineMode.systemBrowser,
        clearKind: true,
        reason: '${planned.reason}; native WebView ${kind.id} unsupported — '
            'using system browser',
        fallback: true,
      );
      onFallbackDecision?.call(requestedDecision, downgraded);
      final result = await _launchSystemBrowser(url);
      return _systemBrowserSession(
        url: url,
        decision: downgraded,
        requestedMode: requestedDecision.mode,
        result: result,
      );
    } on WebViewChannelException catch (e) {
      _log('native WebView ${kind.id} channel error loading $url: $e');
      policy.recordFailure(url, reason: 'WebView channel error: ${e.message}');
      final downgraded = planned.copyWith(
        mode: EngineMode.systemBrowser,
        clearKind: true,
        reason: '${planned.reason}; native WebView ${kind.id} error '
            '(${e.message}) — using system browser',
        fallback: true,
      );
      onFallbackDecision?.call(requestedDecision, downgraded);
      final result = await _launchSystemBrowser(url);
      return _systemBrowserSession(
        url: url,
        decision: downgraded,
        requestedMode: requestedDecision.mode,
        result: result,
      );
    }
  }

  WebViewHost _requireWebViewHost(String operation) {
    final host = _webViewHost;
    if (host == null || _session?.activeMode != EngineMode.platformWebView) {
      throw StateError(
        'No active native WebView for $operation '
        '(active mode: ${_session?.activeMode.id ?? 'none'})',
      );
    }
    return host;
  }

  Future<String?> evaluateJavascript(String script) {
    return _requireWebViewHost('evaluateJavascript').evaluateJavascript(script);
  }

  Future<bool> goBack() => _requireWebViewHost('goBack').goBack();

  Future<bool> goForward() => _requireWebViewHost('goForward').goForward();

  Future<void> reload() => _requireWebViewHost('reload').reload();

  Future<void> postMessage(String channel, Object? payload) {
    return _requireWebViewHost('postMessage').postMessage(channel, payload);
  }

  Future<void> injectCookies(List<WebViewCookie> cookies) {
    return _requireWebViewHost('injectCookies').injectCookies(cookies);
  }

  Future<void> setHeaders(Map<String, String> headers) {
    return _requireWebViewHost('setHeaders').setHeaders(headers);
  }

  /// Forwards an embedded WebView bounds update to the active host.
  Future<bool> setWebViewBounds({
    required double x,
    required double y,
    required double width,
    required double height,
    bool? visible,
  }) {
    return _requireWebViewHost('setBounds').setBounds(
      x: x,
      y: y,
      width: width,
      height: height,
      visible: visible,
    );
  }

  /// Forwards an embedded WebView visibility toggle to the active host.
  Future<bool> setWebViewVisible(bool visible) {
    return _requireWebViewHost('setVisible').setVisible(visible);
  }

  /// Forwards a Flutter-texture embedding toggle to the active host.
  Future<bool> setWebViewTextureMode(bool enabled) {
    return _requireWebViewHost('setTextureMode').setTextureMode(enabled);
  }

  /// Forwards a pointer event to the active texture-rendered WebView.
  Future<bool> sendWebViewPointer({
    required String type,
    required double x,
    required double y,
    int button = 1,
    double deltaX = 0,
    double deltaY = 0,
    int modifiers = 0,
  }) {
    return _requireWebViewHost('sendPointer').sendPointer(
      type: type,
      x: x,
      y: y,
      button: button,
      deltaX: deltaX,
      deltaY: deltaY,
      modifiers: modifiers,
    );
  }

  /// Forwards a keyboard event to the active texture-rendered WebView.
  Future<bool> sendWebViewKey({
    required String key,
    String type = 'down',
    int modifiers = 0,
  }) {
    return _requireWebViewHost('sendKey').sendKey(
      key: key,
      type: type,
      modifiers: modifiers,
    );
  }

  /// Convenience action for pages opened via the system browser: reopen the
  /// current URL.
  Future<HybridSession?> reopenCurrent() async {
    final url = _session?.url;
    if (url == null) return null;
    return openUrl(url);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final host = _webViewHost;
    _webViewHost = null;
    _activeKind = null;
    _session = null;
    if (host != null) {
      try {
        await host.dispose();
      } catch (_) {
        // Best effort teardown.
      }
    }
  }

  /// Creates a [HybridEngineHost] whose capabilities are probed through the
  /// `rust_browser/webview` MethodChannel. No plugin -> system browser only.
  static Future<HybridEngineHost> createWithRuntimeCapabilities({
    required EngineModePolicy policy,
    HostPlatform? platform,
    Map<String, String>? environment,
    MethodChannel? channel,
    WebViewHostFactory? webViewHostFactory,
    SystemBrowserFallback? systemBrowser,
    void Function(String message)? onLog,
  }) async {
    final capabilities = await MethodChannelWebViewHost.detectCapabilities(
      platform: platform,
      environment: environment,
      channel: channel,
    );
    policy.capabilities = capabilities;
    return HybridEngineHost(
      policy: policy,
      capabilities: capabilities,
      webViewHostFactory: webViewHostFactory,
      systemBrowser: systemBrowser,
      onLog: onLog,
    );
  }
}
