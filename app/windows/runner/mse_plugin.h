#ifndef RUNNER_MSE_PLUGIN_H_
#define RUNNER_MSE_PLUGIN_H_

#include <memory>

namespace flutter {
class FlutterEngine;
}

// Native Windows implementation of the `rust_browser/mse` MethodChannel.
//
// Media Foundation is probed honestly at runtime:
//  - `mfplat.dll!MFStartup` and `mfreadwrite.dll!MFCreateSourceReaderFromURL`
//    are detected dynamically (LoadLibraryW/GetProcAddress).
//  - Real Media Foundation session/source-reader creation is compiled only when
//    the Windows SDK provides <mfapi.h>, <mfidl.h>, <mfreadwrite.h>,
//    <mferror.h> and WRL headers (`RUST_BROWSER_HAS_MF_MSE`).
//  - Per-session temp files under %TEMP% accumulate appended MSE bytes; each
//    session owns an IMFSourceReader created from that file when available,
//    and playback state (play/pause/seek/position) is tracked as an honest
//    state skeleton (no audio/video renderer or Flutter surface is attached).
//  - Without SDK headers or at runtime when MFStartup fails, `available` is
//    false and session methods return UNAVAILABLE with an FFmpeg fallback
//    signal so Dart falls back to MsePlayerController.
class MsePlugin {
 public:
  MsePlugin();
  ~MsePlugin();

  MsePlugin(const MsePlugin&) = delete;
  MsePlugin& operator=(const MsePlugin&) = delete;

  // Registers the MethodChannel handler on |engine|.
  bool Initialize(flutter::FlutterEngine* engine);

  // Releases all sessions (deleting temp files) and unregisters the channel.
  void Dispose();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_MSE_PLUGIN_H_
