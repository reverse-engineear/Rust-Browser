#!/usr/bin/env bash
# Static consistency checks for the native rust_browser/webview plugins.
# Verifies file presence, registration wiring, channel name, protocol version
# and that every Dart contract method/event is handled/emitted by each native
# plugin implementation. Exits non-zero on any mismatch.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ERRORS=0
CHECKS=0

fail() {
  echo "FAIL: $*" >&2
  ERRORS=$((ERRORS + 1))
}

ok() {
  CHECKS=$((CHECKS + 1))
}

check_file() {
  local path="$1"
  if [[ ! -s "$path" ]]; then
    fail "missing or empty file: ${path#$ROOT/}"
  else
    ok
  fi
}

check_contains() {
  local path="$1"
  local needle="$2"
  local label="$3"
  if [[ ! -f "$path" ]]; then
    fail "missing file for $label: ${path#$ROOT/}"
    return
  fi
  if grep -qF -- "$needle" "$path"; then
    ok
  else
    fail "$label: '${needle}' not found in ${path#$ROOT/}"
  fi
}

check_absent() {
  local path="$1"
  local needle="$2"
  local label="$3"
  if [[ -f "$path" ]] && grep -qF -- "$needle" "$path"; then
    fail "$label: forbidden '${needle}' found in ${path#$ROOT/}"
  else
    ok
  fi
}

check_token_any() {
  local label="$1"
  local token="$2"
  shift 2
  local found=0
  local path
  for path in "$@"; do
    if [[ -f "$path" ]] && grep -qE "(^|[^A-Za-z0-9_])${token}([^A-Za-z0-9_]|$)" "$path"; then
      found=1
      break
    fi
  done
  if [[ "$found" -eq 1 ]]; then
    ok
  else
    local files=""
    local f
    for f in "$@"; do
      files+=" ${f#$ROOT/}"
    done
    fail "$label: token '$token' not found in:$files"
  fi
}

DART="$ROOT/app/lib/platform/webview_bridge.dart"
ANDROID_ACTIVITY="$ROOT/app/android/app/src/main/kotlin/com/example/rust_browser/MainActivity.kt"
ANDROID_PLUGIN="$ROOT/app/android/app/src/main/kotlin/com/example/rust_browser/WebViewPlugin.kt"
ANDROID_CONTROLLER="$ROOT/app/android/app/src/main/kotlin/com/example/rust_browser/WebViewController.kt"
ANDROID_MANIFEST="$ROOT/app/android/app/src/main/AndroidManifest.xml"

WIN_H="$ROOT/app/windows/runner/webview2_plugin.h"
WIN_CPP="$ROOT/app/windows/runner/webview2_plugin.cpp"
WIN_WINDOW_H="$ROOT/app/windows/runner/flutter_window.h"
WIN_WINDOW_CPP="$ROOT/app/windows/runner/flutter_window.cpp"
WIN_CMAKE="$ROOT/app/windows/runner/CMakeLists.txt"

LINUX_H="$ROOT/app/linux/runner/webview_gtk_plugin.h"
LINUX_CC="$ROOT/app/linux/runner/webview_gtk_plugin.cc"
LINUX_APP="$ROOT/app/linux/runner/my_application.cc"
LINUX_CMAKE="$ROOT/app/linux/runner/CMakeLists.txt"

MACOS_SWIFT="$ROOT/app/macos/Runner/WebViewPlugin.swift"
MACOS_README="$ROOT/app/macos/Runner/README.md"
MACOS_PBX="$ROOT/app/macos/Runner.xcodeproj/project.pbxproj"
MACOS_INFO="$ROOT/app/macos/Runner/Info.plist"
MACOS_APPDELEGATE="$ROOT/app/macos/Runner/AppDelegate.swift"
MACOS_WINDOW="$ROOT/app/macos/Runner/MainFlutterWindow.swift"
MACOS_DEBUG_ENT="$ROOT/app/macos/Runner/DebugProfile.entitlements"
MACOS_RELEASE_ENT="$ROOT/app/macos/Runner/Release.entitlements"
MACOS_WORKSPACE="$ROOT/app/macos/Runner.xcworkspace/contents.xcworkspacedata"

IOS_SWIFT="$ROOT/app/ios/Runner/WebViewPlugin.swift"
IOS_README="$ROOT/app/ios/Runner/README.md"
IOS_APPDELEGATE="$ROOT/app/ios/Runner/AppDelegate.swift"
IOS_SCENE="$ROOT/app/ios/Runner/SceneDelegate.swift"
IOS_INFO="$ROOT/app/ios/Runner/Info.plist"
IOS_PBX="$ROOT/app/ios/Runner.xcodeproj/project.pbxproj"
IOS_BRIDGE="$ROOT/app/ios/Runner/Runner-Bridging-Header.h"
IOS_GENERATED_H="$ROOT/app/ios/Runner/GeneratedPluginRegistrant.h"
IOS_GENERATED_M="$ROOT/app/ios/Runner/GeneratedPluginRegistrant.m"
IOS_WORKSPACE="$ROOT/app/ios/Runner.xcworkspace/contents.xcworkspacedata"

EMBED_TEST="$ROOT/app/test/webview_embed_test.dart"
APPLE_TEST="$ROOT/app/test/webview_apple_test.dart"
LINUX_TEXTURE_TEST="$ROOT/app/test/webview_linux_texture_test.dart"

DOC="$ROOT/docs/native_webview.md"

for f in \
  "$DART" \
  "$ANDROID_ACTIVITY" "$ANDROID_PLUGIN" "$ANDROID_CONTROLLER" "$ANDROID_MANIFEST" \
  "$WIN_H" "$WIN_CPP" "$WIN_WINDOW_H" "$WIN_WINDOW_CPP" "$WIN_CMAKE" \
  "$LINUX_H" "$LINUX_CC" "$LINUX_APP" "$LINUX_CMAKE" \
  "$MACOS_SWIFT" "$MACOS_README" "$EMBED_TEST" \
  "$MACOS_PBX" "$MACOS_INFO" "$MACOS_APPDELEGATE" "$MACOS_WINDOW" \
  "$MACOS_DEBUG_ENT" "$MACOS_RELEASE_ENT" "$MACOS_WORKSPACE" \
  "$IOS_SWIFT" "$IOS_README" "$IOS_APPDELEGATE" "$IOS_SCENE" \
  "$IOS_INFO" "$IOS_PBX" "$IOS_BRIDGE" "$IOS_GENERATED_H" "$IOS_GENERATED_M" \
  "$IOS_WORKSPACE" "$APPLE_TEST" "$LINUX_TEXTURE_TEST" \
  "$DOC"; do
  check_file "$f"
done

METHODS=(
  isAvailable
  create
  loadUrl
  evaluateJavascript
  goBack
  goForward
  reload
  dispose
  postMessage
  injectCookies
  setHeaders
)

EVENTS=(
  onPageStarted
  onPageFinished
  onTitleChanged
  onUrlChanged
  onError
  onMessage
)

# Optional embedded-view extension methods (implemented for Linux/macOS,
# tolerated as missing by the Dart bridge so older hosts keep working).
OPTIONAL_METHODS=(
  setBounds
  setVisible
)

# Linux-only optional Flutter texture/offscreen extension methods. Missing
# methods remain harmless false on other platforms via Dart WebViewHost
# defaults and the optional-channel fallback.
LINUX_TEXTURE_METHODS=(
  setTextureMode
  sendPointer
  sendKey
)

# Dart contract must mention every method/event and the channel name.
for token in "${METHODS[@]}"; do
  check_token_any "dart contract" "$token" "$DART"
done
for token in "${EVENTS[@]}"; do
  check_token_any "dart event contract" "$token" "$DART"
done
for token in "${OPTIONAL_METHODS[@]}"; do
  check_token_any "dart optional contract" "$token" "$DART"
done
for token in "${LINUX_TEXTURE_METHODS[@]}"; do
  check_token_any "dart linux texture contract" "$token" "$DART"
done
check_contains "$DART" "textureEmbedding" "dart texture capability field"
check_contains "$DART" "WebViewKindCapabilities" "dart capability result type"
check_contains "$DART" "probeKindCapabilities" "dart capability probe"
check_contains "$DART" "probeCapabilities" "dart kind capability probe"
check_contains "$DART" "textureId" "dart texture id parsing"
check_contains "$DART" "usesTexture" "dart texture mode state"
check_contains "$DART" "textureFallbackReason" "dart texture fallback reason"
check_contains "$DART" "sendPointer" "dart pointer forwarding"
check_contains "$DART" "sendKey" "dart key forwarding"
check_contains "$DART" "rust_browser/webview" "dart channel name"
check_contains "$DART" "kWebViewProtocolVersion" "dart protocol version"
check_contains "$DART" "_invokeOptionalBool" "dart optional method fallback"
check_contains "$DART" "kIOSWebViewKindId" "dart iOS kind constant"
check_contains "$DART" "ios_wkwebview" "dart iOS kind id"
check_contains "$DART" "iosWKWebView" "dart iOS host factory"
check_contains "$DART" "probeKindIdAvailability" "dart raw kind probe"
check_contains "$DART" "probeIOSWKWebViewAvailability" "dart iOS availability probe"

# Android implementation and registration.
for token in "${METHODS[@]}" "${EVENTS[@]}"; do
  check_token_any "android native" "$token" "$ANDROID_PLUGIN" "$ANDROID_CONTROLLER"
done
check_contains "$ANDROID_PLUGIN" "rust_browser/webview" "android channel name"
check_contains "$ANDROID_PLUGIN" "PROTOCOL_VERSION = 1" "android protocol version"
check_contains "$ANDROID_ACTIVITY" "WebViewPlugin.register" "android plugin registration"
check_contains "$ANDROID_PLUGIN" "registerViewFactory" "android PlatformViewFactory registration"
check_contains "$ANDROID_CONTROLLER" "PlatformViewFactory" "android platform view factory"
check_contains "$ANDROID_MANIFEST" "android.permission.INTERNET" "android INTERNET permission"
check_contains "$ANDROID_CONTROLLER" "allowFileAccess = false" "android file access disabled"
check_contains "$ANDROID_CONTROLLER" "allowUniversalAccessFromFileURLs = false" "android universal file URL access disabled"
check_contains "$ANDROID_CONTROLLER" "MIXED_CONTENT_NEVER_ALLOW" "android mixed content policy"
check_contains "$ANDROID_CONTROLLER" "safeBrowsingEnabled = true" "android safe browsing"
check_contains "$ANDROID_CONTROLLER" "@JavascriptInterface" "android minimal JS bridge annotation"
check_absent "$ANDROID_CONTROLLER" "allowFileAccess = true" "android file access must stay disabled"
check_absent "$ANDROID_CONTROLLER" "allowUniversalAccessFromFileURLs = true" "android universal file access must stay disabled"

# Windows implementation and registration.
for token in "${METHODS[@]}" "${EVENTS[@]}"; do
  check_token_any "windows native" "$token" "$WIN_CPP"
done
check_contains "$WIN_CPP" "rust_browser/webview" "windows channel name"
check_contains "$WIN_CPP" "kProtocolVersion = 1" "windows protocol version"
check_contains "$WIN_H" "WebView2Plugin" "windows plugin header"
check_contains "$WIN_WINDOW_H" "WebView2Plugin" "windows window plugin member"
check_contains "$WIN_WINDOW_CPP" "WebView2Plugin" "windows plugin construction"
check_contains "$WIN_WINDOW_CPP" "webview_plugin_->Initialize" "windows plugin initialize"
check_contains "$WIN_WINDOW_CPP" "webview_plugin_->Dispose" "windows plugin dispose"
check_contains "$WIN_CMAKE" "webview2_plugin.cpp" "windows CMake source"
check_contains "$WIN_CPP" "put_AreDevToolsEnabled(FALSE)" "windows devtools disabled"
check_contains "$WIN_CPP" "put_IsScriptEnabled(TRUE)" "windows script setting"
check_contains "$WIN_CPP" "IsHttpUrlWide" "windows http(s) URL validation"

# Linux implementation and registration.
for token in "${METHODS[@]}" "${EVENTS[@]}"; do
  check_token_any "linux native" "$token" "$LINUX_CC"
done
check_contains "$LINUX_CC" "rust_browser/webview" "linux channel name"
check_contains "$LINUX_CC" "protocol_version != 0 && protocol_version != 1" "linux protocol version"
check_contains "$LINUX_H" "webview_gtk_plugin_new" "linux plugin header"
check_contains "$LINUX_CC" "dlopen" "linux dynamic WebKitGTK loading"
check_contains "$LINUX_CC" "libwebkit2gtk-4.1.so.0" "linux WebKitGTK 4.1 library name"
check_contains "$LINUX_CC" "libwebkit2gtk-4.0.so.0" "linux WebKitGTK 4.0 library name"
check_contains "$LINUX_APP" "webview_gtk_plugin_new" "linux plugin registration"
check_contains "$LINUX_APP" "webview_gtk_plugin_dispose" "linux plugin disposal"
check_contains "$LINUX_CMAKE" "webview_gtk_plugin.cc" "linux CMake source"
check_contains "$LINUX_CMAKE" "CMAKE_DL_LIBS" "linux dl link library"
check_contains "$LINUX_CC" "settings_set_allow_file_access_from_file_urls" "linux file access setting"
check_contains "$LINUX_CC" "IsHttpUrl" "linux http(s) URL validation"
check_contains "$LINUX_H" "webview_gtk_plugin_set_overlay" "linux overlay registration API"
check_contains "$LINUX_CC" "gtk_overlay_add_overlay" "linux GtkFixed overlay layer"
check_contains "$LINUX_APP" "gtk_overlay_new" "linux runner GtkOverlay wrapper"
check_contains "$LINUX_APP" "webview_gtk_plugin_set_overlay" "linux runner overlay wiring"
for token in "${OPTIONAL_METHODS[@]}"; do
  check_token_any "linux optional native" "$token" "$LINUX_CC"
done
for token in "${LINUX_TEXTURE_METHODS[@]}"; do
  check_token_any "linux texture native" "$token" "$LINUX_CC"
done
check_contains "$LINUX_CC" "textureEmbedding" "linux texture capability field"
check_contains "$LINUX_CC" "embeddedTexture" "linux embedded texture fallback flag"
check_contains "$LINUX_CC" "FlPixelBufferTexture" "linux Flutter pixel buffer texture"
check_contains "$LINUX_CC" "fl_texture_registrar_register_texture" "linux texture register"
check_contains "$LINUX_CC" "fl_texture_registrar_mark_texture_frame_available" "linux texture frame mark"
check_contains "$LINUX_CC" "fl_texture_registrar_unregister_texture" "linux texture unregister"
check_contains "$LINUX_CC" "webkit_web_view_get_snapshot_finish" "linux WebKitGTK snapshot finish symbol"
check_contains "$LINUX_CC" "webkit_web_view_get_snapshot" "linux WebKitGTK snapshot symbol"
check_contains "$LINUX_CC" "gtk_offscreen_window_new" "linux offscreen GTK window"
check_contains "$LINUX_CC" "gtk_widget_event" "linux synthetic GDK input dispatch"
check_contains "$LINUX_CC" "GdkEventKey" "linux synthetic key event"
check_contains "$LINUX_CC" "GdkEventScroll" "linux synthetic scroll event"
check_contains "$LINUX_H" "webview_gtk_plugin_set_texture_registrar" "linux texture registrar API"
check_contains "$LINUX_H" "FlTextureRegistrar" "linux texture registrar type"
check_contains "$LINUX_APP" "webview_gtk_plugin_set_texture_registrar" "linux runner texture registrar wiring"
check_contains "$LINUX_APP" "fl_engine_get_texture_registrar" "linux engine texture registrar lookup"
check_contains "$LINUX_CMAKE" "FlPixelBufferTexture" "linux CMake texture embedding note"
check_contains "$LINUX_CC" "webkit_cookie_manager_add_cookie" "linux native cookie manager"
check_contains "$LINUX_CC" "soup_cookie_new" "linux libsoup cookie construction"
check_contains "$LINUX_CC" "webkit_uri_request_get_http_headers" "linux request header bridge"
check_contains "$LINUX_CC" "soup_message_headers_replace" "linux header mutation"
check_contains "$LINUX_CC" "load-failed-with-tls-errors" "linux TLS error rejection"
check_contains "$LINUX_CC" "settings_set_enable_javascript" "linux JavaScript setting"
check_contains "$LINUX_CC" "settings_set_enable_html5_local_storage" "linux DOM storage setting"
check_contains "$LINUX_CC" "settings_set_javascript_can_open_windows_automatically" "linux window open setting"
check_contains "$LINUX_CC" "decide-policy" "linux navigation policy"
check_contains "$LINUX_CC" "webkit_user_script_new" "linux document-start page bridge script"

# macOS WKWebView implementation and integration docs.
for token in "${METHODS[@]}" "${OPTIONAL_METHODS[@]}" "${EVENTS[@]}"; do
  check_token_any "macos native" "$token" "$MACOS_SWIFT"
done
check_contains "$MACOS_SWIFT" "rust_browser/webview" "macos channel name"
check_contains "$MACOS_SWIFT" "protocolVersion = 1" "macos protocol version"
check_contains "$MACOS_SWIFT" "macos_wkwebview" "macos kind"
check_contains "$MACOS_SWIFT" "WKWebView" "macos WKWebView implementation"
check_contains "$MACOS_SWIFT" "WKScriptMessageHandler" "macos script message handler"
check_contains "$MACOS_SWIFT" "httpCookieStore" "macos WKHTTPCookieStore cookies"
check_contains "$MACOS_SWIFT" "URLRequest" "macos request headers"
check_contains "$MACOS_SWIFT" "evaluateJavaScript" "macos JavaScript evaluation"
check_contains "$MACOS_SWIFT" "WKNavigationDelegate" "macos navigation delegate"
check_contains "$MACOS_SWIFT" "WKUIDelegate" "macos UI delegate"
check_contains "$MACOS_SWIFT" "decidePolicyFor" "macos navigation policy"
check_contains "$MACOS_SWIFT" "isHttpURL" "macos http(s) URL validation"
check_contains "$MACOS_SWIFT" "isFraudulentWebsiteWarningEnabled" "macos fraud warning"
check_contains "$MACOS_SWIFT" "javaScriptCanOpenWindowsAutomatically = false" "macos window open disabled"
check_contains "$MACOS_SWIFT" "isInspectable = false" "macos inspector disabled"
check_contains "$MACOS_SWIFT" "removeScriptMessageHandler" "macos script handler cleanup"
check_absent "$MACOS_SWIFT" "loadFileURL" "macos file URL loading must not be used"
check_contains "$MACOS_README" "Xcode" "macos integration docs"
check_contains "$MACOS_README" "WebViewPlugin.register" "macos registration docs"
check_contains "$MACOS_README" "project.pbxproj" "macos Xcode project docs"
check_contains "$MACOS_PBX" "WebViewPlugin.swift in Sources" "macos Xcode plugin source"
check_contains "$MACOS_PBX" "WebKit.framework" "macos Xcode WebKit link"
check_contains "$MACOS_PBX" "FlutterGeneratedPluginSwiftPackage" "macos Xcode Flutter package"
check_contains "$MACOS_PBX" "rootObject = 33CC10E52044A3C60003C045" "macos Xcode project root"
check_absent "$MACOS_PBX" "{{" "macos Xcode project templates resolved"
check_contains "$MACOS_WINDOW" "WebViewPlugin.register" "macos window plugin registration"
check_contains "$MACOS_WINDOW" "hostView: flutterViewController.view" "macos window host view"
check_contains "$MACOS_WINDOW" "flutterViewController.engine.binaryMessenger" "macos window messenger"
check_contains "$MACOS_WINDOW" "RegisterGeneratedPlugins" "macos window generated plugins"
check_contains "$MACOS_APPDELEGATE" "FlutterAppDelegate" "macos app delegate"
check_contains "$MACOS_INFO" "NSMainNibFile" "macos Info.plist main nib"
check_contains "$MACOS_INFO" "NSAllowsArbitraryLoadsInWebContent" "macos ATS web content"
check_contains "$MACOS_DEBUG_ENT" "com.apple.security.network.client" "macos debug network client"
check_contains "$MACOS_DEBUG_ENT" "com.apple.security.app-sandbox" "macos debug sandbox"
check_contains "$MACOS_RELEASE_ENT" "com.apple.security.network.client" "macos release network client"
check_contains "$MACOS_RELEASE_ENT" "com.apple.security.app-sandbox" "macos release sandbox"
check_contains "$MACOS_WORKSPACE" "Runner.xcodeproj" "macos workspace project reference"

# iOS WKWebView implementation, runner scaffold and registration.
for token in "${METHODS[@]}" "${OPTIONAL_METHODS[@]}" "${EVENTS[@]}"; do
  check_token_any "ios native" "$token" "$IOS_SWIFT"
done
check_contains "$IOS_SWIFT" "rust_browser/webview" "ios channel name"
check_contains "$IOS_SWIFT" "protocolVersion = 1" "ios protocol version"
check_contains "$IOS_SWIFT" "ios_wkwebview" "ios kind"
check_contains "$IOS_SWIFT" "WKWebView" "ios WKWebView implementation"
check_contains "$IOS_SWIFT" "WKScriptMessageHandler" "ios script message handler"
check_contains "$IOS_SWIFT" "httpCookieStore" "ios WKHTTPCookieStore cookies"
check_contains "$IOS_SWIFT" "setCookie" "ios native cookie store"
check_contains "$IOS_SWIFT" "URLRequest" "ios request headers"
check_contains "$IOS_SWIFT" "evaluateJavaScript" "ios JavaScript evaluation"
check_contains "$IOS_SWIFT" "WKNavigationDelegate" "ios navigation delegate"
check_contains "$IOS_SWIFT" "WKUIDelegate" "ios UI delegate"
check_contains "$IOS_SWIFT" "decidePolicyFor" "ios navigation policy"
check_contains "$IOS_SWIFT" "createWebViewWith" "ios popup handling"
check_contains "$IOS_SWIFT" "isHttpURL" "ios http(s) URL validation"
check_contains "$IOS_SWIFT" "isFraudulentWebsiteWarningEnabled" "ios fraud warning"
check_contains "$IOS_SWIFT" "allowsContentJavaScript" "ios JavaScript setting"
check_contains "$IOS_SWIFT" "javaScriptCanOpenWindowsAutomatically = false" "ios window open disabled"
check_contains "$IOS_SWIFT" "allowsBackForwardNavigationGestures = false" "ios navigation gestures disabled"
check_contains "$IOS_SWIFT" "allowsLinkPreview = false" "ios link preview disabled"
check_contains "$IOS_SWIFT" "isInspectable = false" "ios inspector disabled"
check_contains "$IOS_SWIFT" "removeScriptMessageHandler" "ios script handler cleanup"
check_contains "$IOS_SWIFT" "UIWindowScene" "ios key window host resolution"
check_contains "$IOS_SWIFT" "host.addSubview(webView)" "ios WKWebView host attachment"
check_contains "$IOS_SWIFT" "isHidden" "ios visibility handling"
check_absent "$IOS_SWIFT" "loadFileURL" "ios file URL loading must not be used"
check_absent "$IOS_SWIFT" "allowingReadAccessTo" "ios file access must not be used"
check_contains "$IOS_APPDELEGATE" "FlutterImplicitEngineDelegate" "ios app delegate implicit engine"
check_contains "$IOS_APPDELEGATE" "GeneratedPluginRegistrant.register" "ios generated plugins"
check_contains "$IOS_APPDELEGATE" "WebViewPlugin.register" "ios plugin registration"
check_contains "$IOS_APPDELEGATE" "engineBridge.applicationRegistrar.messenger()" "ios plugin messenger"
check_contains "$IOS_SCENE" "FlutterSceneDelegate" "ios scene delegate"
check_contains "$IOS_INFO" "UIApplicationSceneManifest" "ios Info.plist scene manifest"
check_contains "$IOS_INFO" "NSAllowsArbitraryLoadsInWebContent" "ios ATS web content"
check_contains "$IOS_INFO" "UILaunchStoryboardName" "ios launch storyboard"
check_contains "$IOS_BRIDGE" "GeneratedPluginRegistrant.h" "ios bridging header registrant"
check_contains "$IOS_GENERATED_H" "registerWithRegistry" "ios registrant header"
check_contains "$IOS_GENERATED_M" "registerWithRegistry" "ios registrant implementation"
check_contains "$IOS_PBX" "WebViewPlugin.swift in Sources" "ios Xcode plugin source"
check_contains "$IOS_PBX" "WebKit.framework" "ios Xcode WebKit link"
check_contains "$IOS_PBX" "FlutterGeneratedPluginSwiftPackage" "ios Xcode Flutter package"
check_contains "$IOS_PBX" "rootObject = 97C146E61CF9000F007C117D" "ios Xcode project root"
check_absent "$IOS_PBX" "{{" "ios Xcode project templates resolved"
check_contains "$IOS_WORKSPACE" "Runner.xcodeproj" "ios workspace project reference"
check_contains "$IOS_README" "Xcode" "ios integration docs"
check_contains "$IOS_README" "WebViewPlugin.register" "ios registration docs"
check_contains "$IOS_README" "ios_wkwebview" "ios docs kind"
check_contains "$IOS_README" "limitation" "ios docs limitations"

# Apple platform Dart tests.
check_contains "$APPLE_TEST" "macos_wkwebview" "apple test macOS kind"
check_contains "$APPLE_TEST" "ios_wkwebview" "apple test iOS kind"
check_contains "$APPLE_TEST" "probeIOSWKWebViewAvailability" "apple test iOS probe"
check_contains "$APPLE_TEST" "iosWKWebView" "apple test iOS host"
check_contains "$APPLE_TEST" "setBounds" "apple test setBounds"
check_contains "$APPLE_TEST" "setVisible" "apple test setVisible"
check_contains "$APPLE_TEST" "WebViewChannelException" "apple test error surfacing"

# Embedded bounds test coverage.
check_contains "$EMBED_TEST" "setBounds" "embed test setBounds"
check_contains "$EMBED_TEST" "setVisible" "embed test setVisible"
check_contains "$EMBED_TEST" "WebViewUnsupportedException" "embed test missing plugin fallback"

# Linux Flutter texture embedding test coverage.
check_contains "$LINUX_TEXTURE_TEST" "setTextureMode" "linux texture test setTextureMode"
check_contains "$LINUX_TEXTURE_TEST" "sendPointer" "linux texture test sendPointer"
check_contains "$LINUX_TEXTURE_TEST" "sendKey" "linux texture test sendKey"
check_contains "$LINUX_TEXTURE_TEST" "textureEmbedding" "linux texture test capability"
check_contains "$LINUX_TEXTURE_TEST" "textureId" "linux texture test texture id"
check_contains "$LINUX_TEXTURE_TEST" "probeCapabilities" "linux texture test capability probe"
check_contains "$LINUX_TEXTURE_TEST" "usesTexture" "linux texture test usage state"
check_contains "$LINUX_TEXTURE_TEST" "textureFallbackReason" "linux texture test fallback reason"
check_contains "$LINUX_TEXTURE_TEST" "WebViewChannelException" "linux texture test error surfacing"

# Documentation coverage.
check_contains "$DOC" "rust_browser/webview" "docs channel name"
for token in "${METHODS[@]}"; do
  check_contains "$DOC" "$token" "docs contract coverage"
done
for token in "${OPTIONAL_METHODS[@]}"; do
  check_contains "$DOC" "$token" "docs optional method coverage"
done
for token in "${LINUX_TEXTURE_METHODS[@]}"; do
  check_contains "$DOC" "$token" "docs linux texture method coverage"
done
check_contains "$DOC" "textureEmbedding" "docs texture capability coverage"
check_contains "$DOC" "FlPixelBufferTexture" "docs Linux Flutter texture implementation"
check_contains "$DOC" "GtkOffscreenWindow" "docs Linux offscreen texture path"
check_contains "$DOC" "WebViewKindCapabilities" "docs Dart capability probe type"
for token in "${EVENTS[@]}"; do
  check_contains "$DOC" "$token" "docs event coverage"
done
check_contains "$DOC" "macos_wkwebview" "docs macOS kind"
check_contains "$DOC" "ios_wkwebview" "docs iOS kind"
check_contains "$DOC" "WKWebView" "docs Apple WKWebView implementation"
check_contains "$DOC" "GtkOverlay" "docs Linux embedded overlay"
check_contains "$DOC" "Android" "docs Android status"
check_contains "$DOC" "Windows" "docs Windows status"
check_contains "$DOC" "Linux" "docs Linux status"
check_contains "$DOC" "iOS" "docs iOS status"
check_contains "$DOC" "com.apple.security.network.client" "docs sandbox network entitlement"
check_contains "$DOC" "kIOSWebViewKindId" "docs Dart iOS helper"
check_contains "$DOC" "limitation" "docs limitations"

if [[ "$ERRORS" -ne 0 ]]; then
  echo "WebView plugin static checks FAILED: $ERRORS error(s), $CHECKS check(s) passed." >&2
  exit 1
fi

echo "WebView plugin static checks PASSED: $CHECKS checks."
