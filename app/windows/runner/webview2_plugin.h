#ifndef RUNNER_WEBVIEW2_PLUGIN_H_
#define RUNNER_WEBVIEW2_PLUGIN_H_

#include <windows.h>

#include <memory>

namespace flutter {
class FlutterEngine;
}

// Native Windows implementation of the `rust_browser/webview` MethodChannel.
//
// The full WebView2 COM implementation is compiled when the WebView2 SDK
// header <WebView2.h> is available on the include path (for example added via
// the Microsoft.Web.WebView2 NuGet package). Without that header the plugin
// still registers the channel, detects the installed WebView2 Runtime
// (registry and WebView2Loader.dll), and honestly reports the WebView2 kind as
// unavailable so the Dart side falls back to the system browser.
class WebView2Plugin {
 public:
  WebView2Plugin();
  ~WebView2Plugin();

  WebView2Plugin(const WebView2Plugin&) = delete;
  WebView2Plugin& operator=(const WebView2Plugin&) = delete;

  // Registers the MethodChannel on |engine| and creates WebView2 child windows
  // under |parent_window| (the Flutter view's native window).
  bool Initialize(flutter::FlutterEngine* engine, HWND parent_window);

  // Keeps all WebView2 host child windows aligned with the Flutter view.
  void ResizeViews();

  // Releases all WebViews and unregisters the MethodChannel handler.
  void Dispose();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_WEBVIEW2_PLUGIN_H_
