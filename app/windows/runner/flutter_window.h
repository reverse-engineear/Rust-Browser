#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>

#include "win32_window.h"

class WebView2Plugin;
class CdmPlugin;
class MsePlugin;
class KeystorePlugin;

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Native WebView2 MethodChannel plugin (rust_browser/webview).
  std::unique_ptr<WebView2Plugin> webview_plugin_;

  // Native Media Foundation/PlayReady CDM MethodChannel plugin
  // (rust_browser/cdm).
  std::unique_ptr<CdmPlugin> cdm_plugin_;

  // Native Media Foundation MSE MethodChannel plugin (rust_browser/mse).
  std::unique_ptr<MsePlugin> mse_plugin_;

  // Native DPAPI platform keystore MethodChannel plugin
  // (rust_browser/keystore).
  std::unique_ptr<KeystorePlugin> keystore_plugin_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
