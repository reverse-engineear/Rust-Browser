# iOS Runner WebViewPlugin (WKWebView)

This directory contains the iOS native WebView plugin source and a minimal
Flutter iOS Runner scaffold for the `rust_browser/webview` MethodChannel
protocol version 1. The plugin is implemented with `WKWebView` in
`Runner/WebViewPlugin.swift` and is registered from `Runner/AppDelegate.swift`.

## Files

- `Runner/WebViewPlugin.swift` — `WKWebView`-backed implementation covering
  `isAvailable`, `create`, `loadUrl`, `evaluateJavascript`, `goBack`,
  `goForward`, `reload`, `dispose`, `postMessage`, `injectCookies`,
  `setHeaders`, `setBounds`, `setVisible` and the events `onPageStarted`,
  `onPageFinished`, `onTitleChanged`, `onUrlChanged`, `onError`, `onMessage`.
  The supported protocol kind is `ios_wkwebview` (an empty kind is accepted as
  the default); other kinds return `{available: false, reason: ...}` or
  `UNSUPPORTED`.
- `Runner/AppDelegate.swift` — `FlutterAppDelegate` +
  `FlutterImplicitEngineDelegate`; registers the generated plugin registrant
  and calls `WebViewPlugin.register(with:hostView:)` with the implicit
  engine's binary messenger.
- `Runner/SceneDelegate.swift` — standard `FlutterSceneDelegate`.
- `Runner/Info.plist` — standard Flutter iOS bundle metadata, scene manifest
  and an App Transport Security exception limited to web content
  (`NSAllowsArbitraryLoadsInWebContent`) so the browser WebView can load
  `http://` as well as `https://` URLs while ATS remains enforced elsewhere.
- `Runner.xcodeproj/project.pbxproj` — minimal Flutter iOS Runner project
  (Swift Package Manager Flutter framework integration matching current
  Flutter templates) with `WebViewPlugin.swift` in Compile Sources and
  `WebKit.framework` linked.
- `Runner/GeneratedPluginRegistrant.{h,m}` — minimal seed; the Flutter tool
  regenerates this file during an iOS build.
- `Flutter/`, `Runner/Base.lproj/`, `Runner/Assets.xcassets/`,
  `RunnerTests/`, workspace/scheme files — minimal standard Flutter runner
  scaffolding.

## Registration

Runner-local registration is already wired in `AppDelegate`:

```swift
func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
  GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
  webViewPlugin = WebViewPlugin.register(
    with: engineBridge.applicationRegistrar.messenger(),
    hostView: nil
  )
}
```

`WebViewPlugin.register(with:hostView:)` keeps the channel alive for the
lifetime of the returned instance (stored in `webViewPlugin`). When
`hostView` is `nil`, the plugin resolves the key window's
`rootViewController.view` (the `FlutterViewController` view) lazily when
`create` is called.

For use as a standalone Flutter iOS plugin picked up by a generated
registrant, the standard `WebViewPlugin.register(with: registrar)` entry point
is also implemented; it uses `registrar.viewController?.view` as the host
view.

## Hosting / embedding

- `create` adds the `WKWebView` as a subview of the resolved host view
  (`hostView` or the key-window/FlutterViewController view), initially at the
  host view bounds (or the screen bounds if the host has no size yet).
- `setBounds` positions it with `{x, y, width, height, visible?}` in logical
  pixels relative to the Flutter view's top-left corner (UIKit's coordinate
  system already uses top-left origin). `setVisible` toggles `isHidden`.
- This is a UIKit subview overlay, not a Flutter `PlatformView` texture:
  Flutter cannot clip, transform, or draw on top of the WKWebView, and Dart
  must call `setBounds` again when the host view layout changes (for example
  on rotation). Before the first `setBounds` the view covers the host bounds.
- `create` returns `{available: false, reason: ...}` if no UIKit host view can
  be resolved (for example a headless engine without a window).

## Security and behavior notes

- URL policy: only `http://` and `https://` URLs with a host are accepted by
  `loadUrl`; whitespace/control characters are rejected. `about:blank` is
  allowed by the navigation policy; all other schemes (`file:`, `data:`,
  `javascript:`, custom schemes) are cancelled in
  `decidePolicyForNavigationAction` and reported through `onError` (code
  `-10`). The plugin never calls `loadFileURL` and never configures file URL
  access.
- Popups: `javaScriptCanOpenWindowsAutomatically` is false and
  `WKUIDelegate.createWebViewWith` blocks popups, reporting `onError` code
  `-11`.
- Preferences: JavaScript is controlled by `javascriptEnabled` from `create`
  via `defaultWebpagePreferences.allowsContentJavaScript` (default true);
  `isFraudulentWebsiteWarningEnabled` is enabled;
  `javaScriptCanOpenWindowsAutomatically` is disabled;
  `allowsBackForwardNavigationGestures` and `allowsLinkPreview` are disabled;
  on iOS 16.4+ `isInspectable` is forced false so release apps do not expose
  Web Inspector.
- Custom headers: `headers` / `setHeaders` are stored per `viewId` and applied
  to the `URLRequest` of top-level `loadUrl` navigations (header names/values
  with CR/LF or invalid token characters are dropped). In-page navigations and
  redirects use WebKit's native request handling and do not re-apply the
  stored top-level headers.
- Cookies: `create`/`loadUrl`/`injectCookies` add cookies through
  `WKHTTPCookieStore.setCookie(_:completionHandler:)` (including `HttpOnly`,
  `Secure`, `SameSite` and expiry when `HTTPCookie` accepts the properties).
  `loadUrl` waits for cookie additions before loading the request.
- Page bridge: a `WKUserScript` injected at document start defines
  `window.__rustBrowserSendMessage(channel, payload)` posting
  `"<channel>\n<json>"` to the registered `WKScriptMessageHandler` named
  `rustBrowser`. Native -> page `postMessage` evaluates the same
  `CustomEvent('rust-browser-message')` + `window.postMessage` shim used by
  Linux/macOS (payload JSON-parsed with string fallback).
- JavaScript evaluation uses `evaluateJavaScript`; results are returned as
  strings (`String`, `NSNumber.stringValue`, or JSON for objects/arrays) or
  nil for `null`/`undefined`; evaluation errors return `WEBVIEW_ERROR`.
- Navigation failures report `onError` with the `NSError` code/description/
  failing URL (cancelled navigations are ignored); a terminated web content
  process reports `onError` code `-12`.
- `dispose` stops loading, clears delegates, removes the script message
  handler and user scripts, and removes the view from its superview.

## Verification / limitations

- No iOS host build, Xcode project validation, or Swift compilation was
  possible in the Linux development environment used for this change; the
  plugin, project and plists are checked by static inspection and by
  `scripts/check_webview_plugins.sh` only. Build and run it in Xcode on iOS
  before relying on it.
- `PlatformWebViewKind` in `app/lib/platform/engine_mode.dart` does not yet
  have an `ios_wkwebview` enum value; the Dart bridge exposes
  `kIOSWebViewKindId`, `MethodChannelWebViewHost.iosWKWebView(...)` and
  `MethodChannelWebViewHost.probeIOSWKWebViewAvailability(...)` so the iOS
  plugin can already be probed/used by wire kind. Adding the enum value to
  `engine_mode.dart` is still required for automatic `HostPlatform.iOS`
  capability selection.
- `setHeaders` does not modify subresource requests or redirects; WebKit does
  not expose a public request-header hook for those without a custom URL
  scheme handler.
- App Transport Security is relaxed only for web content
  (`NSAllowsArbitraryLoadsInWebContent`); cleartext `http://` pages load in
  the WKWebView, while other app networking stays subject to ATS.
- Safe Browsing on iOS is limited to WebKit's `isFraudulentWebsiteWarningEnabled`;
  there is no Google Safe Browsing API integration.
- `onPageStarted`/`onPageFinished` are main-frame navigation delegate
  callbacks; SPA history API changes are reported through KVO on `url`/`title`.
