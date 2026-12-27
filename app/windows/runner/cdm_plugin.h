#ifndef RUNNER_CDM_PLUGIN_H_
#define RUNNER_CDM_PLUGIN_H_

#include <memory>

namespace flutter {
class FlutterEngine;
}

// Native Windows implementation of the `rust_browser/cdm` MethodChannel.
//
// Capabilities are probed honestly at runtime:
//  - Media Foundation (`mfplat.dll!MFStartup`), PlayReady runtime registry
//    keys, WebView2 Runtime and optional Widevine files are detected.
//  - The Media Foundation Content Decryption Module COM implementation is
//    compiled only when the Windows SDK provides
//    <mfcontentdecryptionmodule.h> / <mfmediaengine.h> / <propsys.h> /
//    WRL headers. Only when the SDK headers are present AND an actual
//    IMFContentDecryptionModule can be created at runtime does the probe report
//    `available: true`; otherwise it returns an honest unavailable map with an
//    FFmpeg external-key fallback signal so the Dart registry falls back.
class CdmPlugin {
 public:
  CdmPlugin();
  ~CdmPlugin();

  CdmPlugin(const CdmPlugin&) = delete;
  CdmPlugin& operator=(const CdmPlugin&) = delete;

  // Registers the MethodChannel handler on |engine|.
  bool Initialize(flutter::FlutterEngine* engine);

  // Releases all sessions and unregisters the MethodChannel handler.
  void Dispose();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_CDM_PLUGIN_H_
