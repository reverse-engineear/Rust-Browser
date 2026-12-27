#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"
#include "cdm_plugin.h"
#include "keystore_plugin.h"
#include "mse_plugin.h"
#include "webview2_plugin.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  webview_plugin_ = std::make_unique<WebView2Plugin>();
  webview_plugin_->Initialize(flutter_controller_->engine(),
                              flutter_controller_->view()->GetNativeWindow());

  cdm_plugin_ = std::make_unique<CdmPlugin>();
  cdm_plugin_->Initialize(flutter_controller_->engine());

  mse_plugin_ = std::make_unique<MsePlugin>();
  mse_plugin_->Initialize(flutter_controller_->engine());

  keystore_plugin_ = std::make_unique<KeystorePlugin>();
  keystore_plugin_->Initialize(flutter_controller_->engine());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (keystore_plugin_) {
    keystore_plugin_->Dispose();
    keystore_plugin_.reset();
  }
  if (mse_plugin_) {
    mse_plugin_->Dispose();
    mse_plugin_.reset();
  }
  if (cdm_plugin_) {
    cdm_plugin_->Dispose();
    cdm_plugin_.reset();
  }
  if (webview_plugin_) {
    webview_plugin_->Dispose();
    webview_plugin_.reset();
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_SIZE:
      if (webview_plugin_) {
        webview_plugin_->ResizeViews();
      }
      break;
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
