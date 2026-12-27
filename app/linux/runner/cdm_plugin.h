#ifndef RUNNER_CDM_PLUGIN_H_
#define RUNNER_CDM_PLUGIN_H_

#include <flutter_linux/flutter_linux.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct _CdmPlugin CdmPlugin;

// Creates the `rust_browser/cdm` MethodChannel handler on |messenger|.
//
// GStreamer (`libgstreamer-1.0.so.0`) and FFmpeg (`libavcodec.so.*`) are
// probed with dlopen at runtime; no development headers or pkg-config entries
// are required at build time. Linux has no bundled platform CDM license
// decryptor, so `probeCapabilities` honestly reports `available: false` while
// advertising whether the GStreamer/FFmpeg libraries are present for the
// FFmpeg external-key fallback. Session methods return a clear `UNSUPPORTED`
// PlatformException with an `ffmpeg_external_keys` fallback signal.
CdmPlugin* cdm_plugin_new(FlBinaryMessenger* messenger);

void cdm_plugin_dispose(CdmPlugin* plugin);

#ifdef __cplusplus
}
#endif

#endif  // RUNNER_CDM_PLUGIN_H_
