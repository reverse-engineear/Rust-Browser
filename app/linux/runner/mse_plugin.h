#ifndef RUNNER_MSE_PLUGIN_H_
#define RUNNER_MSE_PLUGIN_H_

#include <flutter_linux/flutter_linux.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct _MsePlugin MsePlugin;

// Creates the `rust_browser/mse` MethodChannel handler on |messenger|.
//
// GStreamer (`libgstreamer-1.0.so.0`, with optional `libgstapp-1.0.so.0` /
// `libgstpbutils-1.0.so.0`) and FFmpeg (`libavcodec.so.*`, `ffmpeg`/`ffplay`
// executables) are probed with dlopen/access at runtime; no GStreamer or FFmpeg
// development headers are required at build time. Appended MSE bytes are
// written to a per-session temp file under the system temp directory's
// `rust_browser_mse` folder (never a Dart-supplied path), deleted on
// close/release. Playback is attempted through a dynamically loaded GStreamer
// `playbin` pipeline when its symbols are available; otherwise the plugin
// honestly reports unavailable with an explicit FFmpeg fallback signal. A GLib
// timer polls the pipeline GstBus for error/EOS/state/duration/stream-start
// events and emits `mseEvents` (`ended`, `error`, `stateChanged`,
// `durationChanged`, periodic `position`). When `libgstapp` appsink symbols are
// available playbin's video-sink is an appsink and `takeVideoFrame` returns
// bounded RGBA/I420-family frames; otherwise `frameBridge: false` is reported.
// `setVolume`/`mute` map to playbin properties; autoaudiosink remains the
// default audio sink. Encrypted content keys are validated and stored per
// session but no GStreamer decryptor is bundled, so `addKey` returns an
// explicit `ffmpeg_external_keys` fallback signal instead of claiming
// decryption.
MsePlugin* mse_plugin_new(FlBinaryMessenger* messenger);

void mse_plugin_dispose(MsePlugin* plugin);

#ifdef __cplusplus
}
#endif

#endif  // RUNNER_MSE_PLUGIN_H_
