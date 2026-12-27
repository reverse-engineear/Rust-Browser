# Native WebView Plugins

Status: **native plugin implementations exist for Android, Windows, Linux,
macOS and iOS; only static checks and Dart tests have been run in this
environment (no Android/Gradle, Windows/MSVC, Linux release or Apple/Xcode
builds).** Android uses the Android System WebView (Chromium) and is wired
into `MainActivity`. Windows has a full WebView2 implementation gated on the
optional WebView2 SDK headers plus a runtime-detection fallback. Linux uses
dynamically loaded WebKitGTK (no dev headers required) and embeds the
WebKitGTK widget in a `GtkOverlay`/`GtkFixed` native layer above the Flutter
`FlView` by default, and supports an optional Flutter-texture path (offscreen
`GtkOffscreenWindow` snapshots registered as an `FlPixelBufferTexture` with
pointer/key forwarding) when the runner supplies the engine's
`FlTextureRegistrar` and the runtime exports the WebKitGTK snapshot API;
otherwise it falls back to the overlay/top-level GTK window with
`textureEmbedding: false`. macOS and iOS have `WKWebView` Swift plugins with
checked-in minimal Flutter Runner/Xcode project scaffolding under `app/macos/`
and `app/ios/` (neither was built or opened in Xcode here).

The Dart bridge (`app/lib/platform/webview_bridge.dart`) keeps the existing
protocol version 1 contract and adds optional `setBounds`/`setVisible`,
`setTextureMode`, `sendPointer` and `sendKey` methods with backward-compatible
default implementations on `WebViewHost`. No external pub packages were added.

## Channel protocol

Channel: `rust_browser/webview` (protocol version `1`).

Every Dart -> native call sends a map with `protocolVersion`, `kind` (a
`PlatformWebViewKind.id` such as `android_webview`, `windows_webview2`,
`linux_webkitgtk`, `macos_wkwebview`, or the iOS wire kind `ios_wkwebview`)
and `viewId` (string, default `"default"`).

| method | request args (besides protocolVersion/kind/viewId) | response |
| --- | --- | --- |
| `isAvailable` | — | `bool` or `{available: bool, reason?: String, textureEmbedding?: bool}` |
| `create` | `headers`, `cookies`, `javascriptEnabled`, optional `visible`, optional `textureMode` | `true` or `{available: bool, reason?: String, textureEmbedding?: bool, textureMode?: bool, textureId?: int}` |
| `loadUrl` | `url`, `headers`, `cookies` | void |
| `evaluateJavascript` | `script` | JSON result converted to String (or null) |
| `goBack` / `goForward` | — | `bool` |
| `reload` | — | void |
| `dispose` | — | void |
| `postMessage` | `channel`, `payload` (JSON-encoded string) | void |
| `injectCookies` | `cookies` | void |
| `setHeaders` | `headers` | void |
| `setBounds` (optional) | `x`, `y`, `width`, `height`, optional `visible` | `bool`; missing method / `NOT_IMPLEMENTED` / `UNSUPPORTED` -> `false` without disabling the host |
| `setVisible` (optional) | `visible` | `bool`; missing method / `NOT_IMPLEMENTED` / `UNSUPPORTED` -> `false` without disabling the host |
| `setTextureMode` (optional Linux) | `enabled` | `bool` or `{enabled, textureEmbedding, textureMode, textureId?, reason?}`; missing method / `NOT_IMPLEMENTED` / `UNSUPPORTED` -> `false` without disabling the host |
| `sendPointer` (optional Linux texture) | `type` (`down`/`up`/`move`/`wheel`), `x`, `y`, `button`, `deltaX`, `deltaY`, `modifiers` | `bool`; missing method / `NOT_IMPLEMENTED` / `UNSUPPORTED` -> `false` without disabling the host |
| `sendKey` (optional Linux texture) | `key`, `type` (`down`/`up`), `modifiers` | `bool`; missing method / `NOT_IMPLEMENTED` / `UNSUPPORTED` -> `false` without disabling the host |

`setBounds` coordinates are logical pixels relative to the Flutter view's
top-left corner. Linux, macOS and iOS implement both optional methods for
embedded views; Android and Windows currently leave them unimplemented (the
Dart bridge treats that as a harmless `false` so existing hosts keep working).
The Dart `HybridEngineHost` exposes forwarding helpers `setWebViewBounds` /
`setWebViewVisible` plus `setWebViewTextureMode` / `sendWebViewPointer` /
`sendWebViewKey`.

`isAvailable` may include `textureEmbedding: true/false`; Dart exposes the
capability probe via `MethodChannelWebViewHost.probeCapabilities(...)` /
`probeKindCapabilities(...)` returning `WebViewKindCapabilities` (and keeps
`probeKindIdAvailability`). `MethodChannelWebViewHost` can request texture mode
at creation (`textureMode: true`) or switch later with `setTextureMode`; after
success `usesTexture` is true and `textureId` identifies the Flutter `Texture`
widget to render. When native fallback occurs, `usesTexture`/`embeddedTexture`
are false and `textureFallbackReason` carries the native reason. Native
`isAvailable`/`create`/`setTextureMode` maps include both `textureEmbedding`
and an `embeddedTexture` alias. `sendPointer` coordinates
are relative to the WebView bounds' top-left, `button` follows X11/GDK
numbering (1 left, 2 middle, 3 right), and `modifiers` is a bitmask (1 shift,
2 control, 4 alt, 8 meta). `sendKey` accepts a single character or names such
as `Enter`, `Backspace`, `Tab`, `Escape`, `ArrowLeft`, `Delete`.

For iOS, `PlatformWebViewKind` in `app/lib/platform/engine_mode.dart` does not
yet define an `ios_wkwebview` value (out of scope for the Apple plugin change).
The Dart bridge therefore exposes `kIOSWebViewKindId` (`"ios_wkwebview"`),
`MethodChannelWebViewHost.iosWKWebView(...)` (a `MethodChannelWebViewHost`
whose wire `kind` is `ios_wkwebview`), and
`MethodChannelWebViewHost.probeKindIdAvailability` /
`probeIOSWKWebViewAvailability` for probing raw protocol kinds.
`PlatformWebViewCapabilities.detect` for `HostPlatform.iOS` still reports no
supported kinds until the enum is extended.

Cookies are maps `{name, value, domain, path, secure, httpOnly, sameSite,
expiresAt?}`; `expiresAt` is seconds since the Unix epoch.

Native -> Dart events are method calls on the same channel:

| event | args |
| --- | --- |
| `onPageStarted` | `{viewId, url}` |
| `onPageFinished` | `{viewId, url}` |
| `onTitleChanged` | `{viewId, title}` |
| `onUrlChanged` | `{viewId, url}` |
| `onError` | `{viewId, code, description, url?, isMainFrame?}` |
| `onMessage` | `{viewId, channel, payload, origin?}` |

`PlatformException` codes `UNSUPPORTED`, `NOT_IMPLEMENTED`, `MISSING_PLUGIN`
and `UNAVAILABLE` are translated by the Dart bridge into
`WebViewUnsupportedException`; unknown kinds and missing runtimes report
`{available: false, reason: ...}` from `isAvailable`/`create`, so
`HybridEngineHost` falls back to the system browser.

### Page bridge

All platforms inject/define a consistent page-side helper after navigation:

- Page -> native: `window.__rustBrowserSendMessage(channel, payload)` sends a
  JSON-encoded `payload` to Dart as `onMessage`. Android implements this with a
  minimal `@JavascriptInterface` object exposing only
  `postMessage(channel, json)`; Windows uses WebView2's `chrome.webview`
  message channel; Linux uses a WebKitGTK script message handler (registered
  as a document-start user script when WebKitGTK exports the user-script
  symbols, with commit/finish JavaScript injection as fallback); macOS uses a
  `WKUserScript` at document start plus a `WKScriptMessageHandler`.
- Native -> page (`postMessage`): the WebView dispatches
  `window` `CustomEvent('rust-browser-message', {detail: {channel, payload}})`
  and `window.postMessage({source: 'rust-browser', channel, payload}, '*')`.
  `payload` is JSON-parsed from the Dart JSON string before dispatch (with a
  string fallback if it is not valid JSON).

## Per-platform implementation status

| kind | implementation | status |
| --- | --- | --- |
| `android_webview` | System WebView via `MethodChannel` + `PlatformViewFactory` | Implemented in `app/android/app/src/main/kotlin/com/example/rust_browser/` |
| `android_geckoview` | Not bundled (would require `org.mozilla.geckoview` Maven dependency) | Reports unavailable with reason; falls back to system browser |
| `windows_webview2` | WebView2 COM API when `<WebView2.h>` is available; runtime detection otherwise | Implemented in `app/windows/runner/webview2_plugin.*`; fallback build reports unavailable |
| `linux_webkitgtk` | Dynamic `dlopen("libwebkit2gtk-4.1.so.0" / "4.0.so.0")` + `libsoup` | Implemented in `app/linux/runner/webview_gtk_plugin.*`; optional offscreen snapshot `FlPixelBufferTexture` embedding plus `GtkOverlay` overlay / separate GTK window fallback |
| `linux_cef` | Not bundled | Reports unavailable |
| `macos_wkwebview` | `WKWebView` Swift source + `WKHTTPCookieStore`/`WKScriptMessageHandler` | Implemented in `app/macos/Runner/WebViewPlugin.swift`; minimal `Runner.xcodeproj`/Info.plist/MainFlutterWindow/AppDelegate/entitlements checked in, no macOS host build here |
| `ios_wkwebview` | `WKWebView` Swift source + `WKHTTPCookieStore`/`WKScriptMessageHandler` | Implemented in `app/ios/Runner/WebViewPlugin.swift`; minimal `Runner.xcodeproj`/Info.plist/AppDelegate/SceneDelegate/README checked in, no iOS host build here |

### Android

- `WebViewPlugin.kt` registers the MethodChannel handler and a
  `PlatformViewFactory` for view type `rust_browser/webview` with
  `flutterEngine.platformViewsController.registry.registerViewFactory(...)`.
  The factory wraps a managed `WebView` in a `PlatformView` implementing class
  for future Dart `AndroidView` embedding.
- Because the current Dart contract uses only the MethodChannel (no Dart
  `AndroidView` widget), `WebViewController.kt` attaches MethodChannel-created
  WebViews to the Activity content root (`android.R.id.content`, match-parent)
  so they are visible. If a future Dart `AndroidView` adopts the same `viewId`,
  the existing WebView is detached from the root and embedded by Flutter.
- `MainActivity.kt` calls `WebViewPlugin.register(flutterEngine, this)` in
  `configureFlutterEngine` and disposes the controller in
  `cleanUpFlutterEngine`.
- `dispose` removes the JS interface, detaches, stops loading and destroys the
  WebView. Multiple views are keyed by string `viewId`.
- Optional GeckoView path: add `org.mozilla.geckoview:geckoview` (Maven) and a
  `GeckoView`-backed controller/factory for `android_geckoview`; no dependency
  is added here, and the kind intentionally reports unavailable.

### Windows

- `WebView2Plugin` is created in `FlutterWindow::OnCreate` after
  `RegisterPlugins`, using the Flutter engine messenger and the Flutter view's
  native window as parent; it is resized on `WM_SIZE` and disposed in
  `OnDestroy`. `runner/CMakeLists.txt` includes `webview2_plugin.cpp`.
- If `<WebView2.h>` is on the include path at compile time
  (`__has_include(<WebView2.h>)`), the plugin creates a child host window,
  initializes `ICoreWebView2Environment`/`ICoreWebView2Controller` via
  `WebView2Loader.dll` loaded dynamically, and handles navigation, scripts,
  events, cookies (`ICoreWebView2CookieManager`) and headers
  (`CreateWebResourceRequest`). No WebView2 `.lib` link dependency is required.
- Without `<WebView2.h>` the code still compiles with only the MSVC/Win32 SDK.
  `isAvailable` checks the WebView2 Runtime in the registry and via
  `WebView2Loader.dll`'s `GetAvailableCoreWebView2BrowserVersionString`, then
  returns `{available: false, reason: "...found, but ... <WebView2.h> ..."}`;
  `create` returns the same unavailable map. This is an honest fallback, not a
  silent success.
- Build requirements for the full path: install the WebView2 Runtime
  (Evergreen) on the target, place `WebView2Loader.dll` next to
  `rust_browser.exe` (or on `PATH`), and add the WebView2 SDK native include
  directory to the runner target (e.g. from the `Microsoft.Web.WebView2`
  NuGet package's `build/native/include`). `WebView2.h` is not checked in.

### Linux

- `webview_gtk_plugin.cc` is compiled into the existing runner target and
  linked with `${CMAKE_DL_LIBS}` only. It loads
  `libwebkit2gtk-4.1.so.0` (falling back to `4.0.so.0`) with `dlopen` and
  resolves WebKitGTK/JSC symbols with `dlsym`; WebKit development headers and
  `pkg-config` entries are not required at build time. Matching `libsoup`
  (`libsoup-3.0.so.0` for WebKitGTK 4.1, `libsoup-2.4.so.2` for 4.0) is opened
  for cookie and request-header helpers; every optional symbol is guarded.
- `my_application.cc` wraps the `FlView` in a `GtkOverlay`, creates the plugin
  with the engine binary messenger, passes the engine's
  `fl_engine_get_texture_registrar()` result to
  `webview_gtk_plugin_set_texture_registrar(plugin, registrar)` and calls
  `webview_gtk_plugin_set_overlay(plugin, overlay)`.
- **Optional texture embedding** (`textureEmbedding` capability): the plugin
  implements a custom `FlPixelBufferTexture` (`OffscreenTexture`) registered
  with `fl_texture_registrar_register_texture`. When a view is created with
  `textureMode: true` or switched with `setTextureMode`, the WebKitGTK widget
  is moved into a `GtkOffscreenWindow`, resized from `setBounds` (default
  800x600 before the first bounds call), and a GTK main-loop timer (~33 ms,
  skipped while a previous snapshot is in flight or the view is hidden) calls
  the `dlopen`-resolved `webkit_web_view_get_snapshot` /
  `webkit_web_view_get_snapshot_finish`. Snapshots are painted into a cairo
  ARGB32 image surface, converted from premultiplied BGRA to straight RGBA
  (render-thread safe via mutex/shared frame handoff in `copy_pixels`) and
  marked available with `fl_texture_registrar_mark_texture_frame_available`.
  The `create` / `setTextureMode` response includes `textureMode: true` and
  the `textureId` for Flutter's `Texture` widget; `setBounds` drives the
  snapshot size and `setVisible` hides the offscreen window and pauses
  snapshots. `setTextureMode(false)` unregisters the texture and moves the
  widget back to the overlay/window path; `dispose` stops the timer,
  unregisters the texture and destroys the offscreen window. If three
  consecutive snapshot callbacks fail, the plugin falls back to the overlay
  path.
- **Texture input forwarding**: because Flutter owns the visual and
  hit-testing surface in texture mode, Dart must forward pointer events with
  `sendPointer` (`down`/`up`/`move`/`wheel`) and keyboard events with
  `sendKey`. The plugin synthesizes `GdkEventButton`/`GdkEventMotion`/
  `GdkEventScroll`/`GdkEventKey` instances with the offscreen widget's
  `GdkWindow` and dispatches them via `gtk_widget_event` (sending actual GTK
  events only when `textureMode` is true; in overlay mode it returns `false`
  so native input is not doubled). Coordinates are relative to the WebView
  bounds' top-left, `button` is GDK numbering (1/2/3), and `modifiers` maps
  bits 1/2/4/8 to Shift/Ctrl/Alt/Meta.
- **Capability and fallback**: `isAvailable` reports
  `{available, reason, textureEmbedding}` where `textureEmbedding` is true
  only with a runner-supplied `FlTextureRegistrar` and exported
  `webkit_web_view_get_snapshot(_finish)` symbols. Without those (or if
  texture registration fails), `create` with `textureMode: true` returns
  `{available: true, textureEmbedding: false, textureMode: false, reason}` and
  hosts the view in the overlay/window path; Dart exposes the reason via
  `textureFallbackReason`.
- **Embedded overlay (default)**: the plugin adds a fill-sized `GtkFixed`
  layer on top of the Flutter view; each created WebKitGTK widget is placed
  in that layer and positioned/resized by the optional `setBounds` /
  `setVisible` methods. Before the first `setBounds` call, an embedded view
  fills the layer (`size-allocate` handler). If
  `webview_gtk_plugin_set_overlay` is not called (or is called after a view
  was created), each view falls back to its own top-level GTK window
  (transient for the Flutter window, hidden on close until `dispose`).
- This default overlay mode is **native GTK child-window stacking, not a
  Flutter platform view** (texture mode is the Flutter-composited opt-in): the
  Flutter Linux embedder exposes `FlView`, `FlPluginRegistrar` and
  `FlTextureRegistrar` but no `fl_platform_view` API. In overlay mode Flutter
  cannot draw over, clip, transform or opacity-blend the WebKitGTK widget;
  pointer input over the WebView rectangle goes to the WebView; GTK logical
  coordinates are assumed to match Flutter logical pixels.
- `webview_gtk_plugin_dispose` stops snapshot timers, unregisters/destroys
  textures, releases the registrar reference, destroys all views, disconnects
  the overlay allocation handler and releases the overlay layer. WebKitGTK is
  loaded once process-wide and intentionally not `dlclose`'d on plugin
  disposal because asynchronous JavaScript/cookie callbacks may still be
  pending.
- If no WebKitGTK runtime is present, `isAvailable`/`create` return
  `{available: false, reason: ...}` and Dart falls back to the system browser.
- WebKitGTK configuration (`WebKitSettings` where symbols are exported):
  JavaScript follows `javascriptEnabled` from `create` (default true);
  HTML5 local storage/DOM storage enabled; file access from file URLs and
  universal access from file URLs disabled; top navigation to `data:` URLs
  disabled; JavaScript markup disabled; developer extras disabled; Java and
  plugins disabled; automatic JavaScript window opening and clipboard access
  disabled; DNS prefetching and offline web application cache disabled; modal
  dialogs disabled. WebKitGTK has no Safe Browsing API; TLS certificate
  errors are explicitly rejected (`load-failed-with-tls-errors` returns
  `FALSE`, and `load-failed` reports `onError`).
- Navigation policy (`decide-policy` with optional symbols): `loadUrl`
  accepts only `http://`/`https://` URLs with a host (control/whitespace
  rejected). In-page navigation and new-window actions to non-http(s) schemes
  are ignored and reported as `onError` code `-10`; `about:blank` is allowed;
  http(s) `target=_blank`/popup navigations are loaded in the same view
  instead of creating an unparented WebKitGTK view. `load-failed` reports
  `onError` with the WebKit error code/message/URL.
- Custom headers (`setHeaders` / `loadUrl.headers`): stored per `viewId` and,
  when WebKitGTK exports `webkit_uri_request_new`,
  `webkit_uri_request_get_http_headers`, `webkit_web_view_load_request` and
  libsoup `soup_message_headers_replace`, applied to the top-level
  `WebKitURIRequest` headers before loading (header names/values with
  CR/LF/control characters are dropped). If those symbols are unavailable, or
  for in-page navigations/subresources, headers are stored only and not
  attached — a WebKitGTK public-API limitation.
- Cookies (`create`/`loadUrl`/`injectCookies`) are added through the native
  cookie store using `webkit_web_view_get_context` +
  `webkit_web_context_get_cookie_manager` + `webkit_cookie_manager_add_cookie`
  with a `SoupCookie` built by `soup_cookie_new` (secure/HttpOnly/SameSite/
  expiry set when the libsoup setter is exported), with `loadUrl` navigating
  only after the cookie additions finish. Only if those optional symbols are
  missing does the plugin fall back to the old `document.cookie` injection at
  commit/finish (which skips `HttpOnly` cookies rather than downgrading them).
- JavaScript evaluation uses `webkit_web_view_run_javascript`; the plugin
  handles both modern `JSCValue` and legacy `WebKitJavascriptResult` return
  types based on which symbols the runtime exports.
- Known Linux limitations:
  - Texture embedding is opt-in and requires the runner-supplied
    `FlTextureRegistrar` plus WebKitGTK `webkit_web_view_get_snapshot(_finish)`
    symbols; otherwise the plugin reports `textureEmbedding: false` and stays
    on the native overlay/window path. Snapshot rendering uses a ~30 fps GTK
    timer (no damage-driven updates) and logical-pixel-sized frames (no HiDPI
    scale-factor negotiation), and it has not been runtime-tested against a
    real WebKitGTK process here.
  - Texture input forwarding is best-effort synthetic GDK events: pointer
    down/up/move/wheel and single-key press/release work through
    `gtk_widget_event`, but full IME composition, text-input methods, native
    drag-and-drop, cursor shapes, focus-ring/menu handling and multi-touch are
    not implemented. Dart must render the returned `textureId` in a `Texture`
    widget and forward input while in texture mode.
  - The default overlay path is not a Flutter platform view (see above); there
    is no Flutter compositing, clipping, hit-test pass-through or per-pixel
    alpha without switching to texture mode.
  - `setBounds` is applied synchronously only when Dart calls it; the plugin
    does not observe Flutter widget layout. Before the first `setBounds` an
    embedded view fills the overlay layer (texture mode defaults to 800x600).
  - Top-level-window fallback ignores `x`/`y` in `setBounds` (it only resizes
    the separate window) because the Flutter-view coordinate origin does not
    map to the desktop window origin portably.
  - Request headers cannot be attached to subresources/redirects or when the
    optional libsoup/URIRequest symbols are absent.
  - WebKitGTK has no Safe Browsing/fraud-warning setting equivalent to
    Android/WebView2/macOS.
  - Runtime behavior of texture/offscreen rendering, overlay embedding,
    Wayland/X11 stacking, synthetic GDK input and real WebKitGTK 4.0/4.1
    symbol versions has not been executed here (no WebKitGTK runtime or X11/
    Wayland session is available in this environment and no release build was
    run).

### macOS

- `app/macos/Runner/WebViewPlugin.swift` implements the same protocol with
  `WKWebView`. Minimal Flutter macOS Runner scaffolding is checked in:
  `Runner.xcodeproj/project.pbxproj` (Swift Package Manager Flutter framework
  integration matching the Flutter template; `WebViewPlugin.swift` in Compile
  Sources and `WebKit.framework` linked), `Runner.xcworkspace/`, `Info.plist`,
  `Configs/`, `AppDelegate.swift`, `MainFlutterWindow.swift`,
  `DebugProfile.entitlements`, `Release.entitlements`, assets and tests.
- Registration: `MainFlutterWindow.awakeFromNib` creates the
  `FlutterViewController`, calls `RegisterGeneratedPlugins`, then calls
  `WebViewPlugin.register(with: flutterViewController.engine.binaryMessenger,
  hostView: flutterViewController.view)` and stores the returned instance.
  `WebViewPlugin.register(with: registrar)` is also implemented for the
  generated-plugin path and uses `registrar.view` as host view.
- Entitlements: both `DebugProfile.entitlements` and `Release.entitlements`
  enable `com.apple.security.network.client` (plus app sandbox; Debug keeps
  `network.server` and `allow-jit`) so the sandboxed WKWebView can load
  network content. No file-access entitlement is added. `Info.plist` sets
  `NSAllowsArbitraryLoadsInWebContent` (with `NSAllowsArbitraryLoads` false)
  so the WKWebView can also load cleartext `http://` pages while ATS stays
  enforced for other app networking.
- `create` builds a `WKWebViewConfiguration` with JavaScript controlled by
  `javascriptEnabled` (via `defaultWebpagePreferences.allowsContentJavaScript`
  on macOS 11+, `preferences.javaScriptEnabled` otherwise),
  `javaScriptCanOpenWindowsAutomatically = false`, and
  `isFraudulentWebsiteWarningEnabled = true` on macOS 10.15+. On macOS 13.3+
  `isInspectable` is forced to false. `WKUIDelegate.createWebViewWith` blocks
  popups and reports `onError` code `-11`.
- Embedding: views are added as subviews of `hostView` and positioned by
  `setBounds` (top-left Flutter logical coordinates converted to AppKit's
  bottom-left origin when the host view is not flipped) / `setVisible`. If no
  host view is supplied, the plugin falls back to a standalone `NSWindow`.
  As with Linux this is an AppKit subview overlay, not a Flutter platform-view
  texture, so Flutter cannot clip/transform/draw over it and Dart must call
  `setBounds` when the host resizes.
- URL policy: `loadUrl` accepts only `http://`/`https://` URLs with a host
  and rejects control/whitespace characters; `decidePolicyForNavigationAction`
  allows `about:blank` and http(s), cancels all other schemes (`file:`,
  `data:`, `javascript:`, custom) and reports `onError` code `-10`. The plugin
  never calls `loadFileURL`. Navigation failures report `onError` with the
  `NSError` code/description/failing URL (cancelled navigations are ignored).
- Headers: stored per `viewId` and applied to the `URLRequest` of top-level
  `loadUrl` navigations (invalid header names/values dropped); in-page
  navigations, redirects and subresources do not re-apply the stored headers.
- Cookies: `create`/`loadUrl`/`injectCookies` add cookies through
  `WKHTTPCookieStore.setCookie(_:completionHandler:)` including `Secure`,
  `HttpOnly`, `SameSite` and expires properties; `loadUrl` waits for the
  cookie additions before loading.
- Events: `WKNavigationDelegate` emits `onPageStarted`/`onPageFinished`,
  `onError`, and URL changes; KVO on `title`/`url` catches SPA changes and
  emits `onTitleChanged`/`onUrlChanged`. Page messages use a document-start
  `WKUserScript` shim plus `WKScriptMessageHandler` named `rustBrowser` and
  emit `onMessage` with channel/payload/origin.
- Limitations: Swift, `project.pbxproj` and plists are not compiled/validated
  in this environment (no macOS host or Swift toolchain); Xcode integration,
  real WKWebView runtime behavior, entitlements and the host-view coordinate
  conversion still need a macOS build/run. `setHeaders` applies only to
  top-level `loadUrl`; there is no Safe Browsing API beyond WebKit's
  fraudulent-website warning; `dispose` removes the script handler, user
  scripts, delegates and view/window.

### iOS

- `app/ios/Runner/WebViewPlugin.swift` implements the same protocol version 1
  with `WKWebView` for kind `ios_wkwebview`. Minimal Flutter iOS Runner
  scaffolding is checked in: `Runner.xcodeproj/project.pbxproj` (Swift
  Package Manager Flutter framework integration; `WebViewPlugin.swift` in
  Compile Sources and `WebKit.framework` linked), `Runner.xcworkspace/`,
  `Info.plist`, `AppDelegate.swift`, `SceneDelegate.swift`,
  `Runner-Bridging-Header.h`, seeded `GeneratedPluginRegistrant.{h,m}`,
  storyboards/assets/tests and `Runner/README.md`.
- Registration: `AppDelegate` (`FlutterAppDelegate` +
  `FlutterImplicitEngineDelegate`) calls
  `GeneratedPluginRegistrant.register(with:)` and
  `WebViewPlugin.register(with: engineBridge.applicationRegistrar.messenger(),
  hostView: nil)`, storing the returned instance. The plugin resolves the key
  window / `FlutterViewController` view lazily when `create` is called. The
  standard `WebViewPlugin.register(with: registrar)` FlutterPlugin entry point
  is also implemented and uses `registrar.viewController?.view` as host view.
- Embedding: `create` adds the `WKWebView` as a subview of the resolved host
  view at host/screen bounds; `setBounds` positions it directly in UIKit
  top-left logical points and `setVisible` toggles `isHidden`. `create`
  returns `{available: false, reason: ...}` when no host view exists. This is
  a UIKit subview overlay, not a Flutter `PlatformView` texture, so Flutter
  cannot clip/transform/draw over it and Dart must call `setBounds` again on
  layout/rotation changes.
- Security: JavaScript follows `javascriptEnabled` via
  `defaultWebpagePreferences.allowsContentJavaScript`;
  `isFraudulentWebsiteWarningEnabled = true`;
  `javaScriptCanOpenWindowsAutomatically = false`;
  `allowsBackForwardNavigationGestures = false`; `allowsLinkPreview = false`;
  on iOS 16.4+ `isInspectable = false`; file/content URL access is disabled by
  navigation policy (http(s) and `about:blank` only, other schemes cancelled
  and reported as `onError` code `-10`, never `loadFileURL`); popups are
  blocked in `WKUIDelegate.createWebViewWith` with `onError` code `-11`;
  terminated web content processes report `onError` code `-12`. `Info.plist`
  uses an ATS exception limited to web content
  (`NSAllowsArbitraryLoadsInWebContent`, `NSAllowsArbitraryLoads` false).
- Headers/cookies/messages: identical to macOS — `URLRequest` headers for
  top-level `loadUrl`, `WKHTTPCookieStore.setCookie` (waiting before load),
  document-start `WKUserScript` bridge + `WKScriptMessageHandler` named
  `rustBrowser`, KVO title/url updates.
- Limitations: no iOS host build, Xcode validation or Swift compilation was
  possible in this Linux environment; `PlatformWebViewKind` lacks an iOS enum
  value, so automatic `HostPlatform.iOS` capability selection still needs a
  follow-up in `engine_mode.dart` (the wire-kind helper works already);
  `setHeaders` only affects top-level `loadUrl`; Safe Browsing is limited to
  WebKit's fraudulent-website warning.

## Security settings

Common policy implemented across the plugins:

- Only `http://` and `https://` URLs with a host are accepted by `loadUrl`
  (whitespace/control-character URLs rejected). On Android, WebView2, Linux
  (where `decide-policy` symbols exist) and macOS, in-page/top-level
  navigation to other schemes is blocked and reported as `onError`.
- File and content URL access disabled; universal access from file URLs
  disabled (Android settings, WebKitGTK settings, WebView2 defaults, macOS
  navigation policy + never using `loadFileURL`).
- JavaScript and DOM/local storage enabled as required by the contract;
  JavaScript-opening windows disabled on Android/WebKitGTK/macOS; WebView2
  DevTools disabled.
- Android mixed content set to `MIXED_CONTENT_NEVER_ALLOW`, Safe Browsing
  enabled on API 26+, third-party cookies disabled, SSL errors always cancelled
  and reported. The only JS interface is the minimal `postMessage` bridge; no
  reflective bridge or arbitrary Java object exposure.
- WebView2: script enabled, web messages enabled, DevTools/status bar/zoom
  disabled, non-http(s) navigations cancelled in `NavigationStarting`, user data
  stored per view under `%LOCALAPPDATA%\RustBrowser\WebView2\<viewId>`.
- Linux: WebKitGTK settings listed above, TLS errors rejected, Java/plugins/
  devtools disabled, non-http(s) navigation blocked, header/cookie hardening
  via `WebKitURIRequest`/`WebKitCookieManager` where symbols exist.
- macOS: JavaScript controlled by `javascriptEnabled`, fraudulent-website
  warning enabled, popups blocked, non-http(s)/file URLs blocked, inspector
  disabled on macOS 13.3+. Sandbox entitlements include
  `com.apple.security.network.client`; ATS allows arbitrary loads only in web
  content.
- iOS: JavaScript controlled by `javascriptEnabled`
  (`allowsContentJavaScript`), fraudulent-website warning enabled, popups
  blocked, non-http(s)/file URLs blocked, link preview/gestures disabled,
  inspector disabled on iOS 16.4+; ATS allows arbitrary loads only in web
  content.
- Cookies are set through the native cookie store on Android
  (`CookieManager.setCookie`), Windows (`ICoreWebView2CookieManager`), Linux
  (`WebKitCookieManager` when available) and macOS (`WKHTTPCookieStore`).
  Linux falls back to `document.cookie` only when the optional WebKitGTK/
  libsoup cookie-store symbols are unavailable (skipping `HttpOnly` cookies).
  Custom headers are applied to `loadUrl` on Android, to
  `CreateWebResourceRequest` on Windows, best-effort on the top-level
  `WebKitURIRequest` on Linux, and to `URLRequest` on macOS.
- No `addJavascriptInterface` beyond the minimal `@JavascriptInterface`
  `postMessage(channel, json)` bridge on Android; no native file access or
  arbitrary command execution surface is exposed to page content.

## Verification and known limitations

- Run `scripts/check_webview_plugins.sh` for static channel method/event and
  file-presence checks across Dart and all native plugins (Android, Windows,
  Linux and macOS, plus the optional `setBounds`/`setVisible` extensions).
- Static sanity checks performed while making this change (no release or
  platform builds were run):
  - Linux `webview_gtk_plugin.cc` and `my_application.cc` were syntax-checked
    with `g++ -std=c++14 -Wall -Werror -fsyntax-only` against the local
    Flutter Linux embedder headers (`fl_pixel_buffer_texture.h`,
    `fl_texture_registrar.h`, `fl_engine.h`, `fl_view.h`) and system GTK3/
    cairo headers via `pkg-config --cflags gtk+-3.0`, including the new
    offscreen snapshot/texture and synthetic input code.
  - Android Kotlin files were compiled to temporary class files with the
    Gradle-cached `kotlin-compiler-embeddable` against `android-36/android.jar`,
    the cached Flutter embedding jar and AndroidX annotation/lifecycle jars.
    This is a Kotlin compile check only, not a Gradle/APK build.
  - Windows `webview2_plugin.cpp` was syntax/type-checked with
    `g++ -std=c++17 -Wall -Werror -fsyntax-only` using real Flutter C++ client
    wrapper headers plus temporary stub `windows.h` / `WebView2.h` headers, for
    both the SDK-enabled and fallback preprocessor branches. The stubs only
    verify the C++ structure and call signatures; an actual MSVC/Windows SDK
    build and real `WebView2.h` version check are still required.
  - Dart: `flutter analyze --no-pub lib/platform/webview_bridge.dart
    test/webview_embed_test.dart test/webview_fallback_test.dart
    test/webview_apple_test.dart test/webview_linux_texture_test.dart`
    reported no issues, and `flutter test --no-pub` on those four files passed
    61 tests (including 14 new Linux texture capability/mode/pointer/key/
    fallback tests).
  - `bash -n scripts/check_webview_plugins.sh` passed and
    `scripts/check_webview_plugins.sh` passed 378 checks.
  - Apple Dart tests: `flutter test --no-pub test/webview_apple_test.dart
    test/webview_embed_test.dart test/webview_fallback_test.dart` (run on
    Linux) validate macOS/iOS `MethodChannel` probing, optional
    `setBounds`/`setVisible`, payloads and events; static checks validate the
    Apple Xcode project/plist/entitlement structure.
  - macOS/iOS `WebViewPlugin.swift`, `project.pbxproj`, plists and
    entitlements were NOT compiled/validated (no Swift/Xcode toolchain or
    Apple SDKs in this environment); only static checks inspected them.
- No Android/Gradle, Windows/MSVC, Linux release or Apple/Xcode build was run
  for this change. Real-device/emulator runtime behavior, the Android platform
  view embedding path, the Linux GtkOverlay embedding and optional offscreen
  WebKitGTK `FlPixelBufferTexture` snapshot/input path on real Wayland/X11
  sessions, the full Windows WebView2 SDK branch, and the macOS/iOS WKWebView
  projects and embedders remain to be compiled/tested by normal platform CI.
  The Linux texture path requires a real WebKitGTK 4.0/4.1 runtime to verify
  snapshot behavior, texture registration and synthetic GDK input; when those
  features or symbols are unavailable the plugin reports
  `textureEmbedding: false` and falls back to the GtkOverlay/window path.
- `android_geckoview` and `linux_cef` are still not implemented (they report
  unavailable with reasons and fall back to the system browser).
  `HostPlatform.iOS` still has no `PlatformWebViewKind` entry; the iOS plugin
  is reachable via `kIOSWebViewKindId` / `MethodChannelWebViewHost.iosWKWebView`
  until `engine_mode.dart` is extended.
