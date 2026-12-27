#ifndef RUNNER_GPU_SURFACE_PLUGIN_H_
#define RUNNER_GPU_SURFACE_PLUGIN_H_

#include <flutter_linux/flutter_linux.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct _GpuSurfacePlugin GpuSurfacePlugin;

// Creates the `rust_browser/gpu_surface` MethodChannel (protocol v1).
//
// The plugin presents CPU-side straight RGBA frames to Flutter through the
// Linux embedder's FlTextureRegistrar using FlPixelBufferTexture. Pixels are
// copied into a bounded native buffer (readback-to-Flutter-texture bridge);
// this is not zero-copy, Vulkan/EGL external-memory or hardware-GPU interop.
//
// |engine| supplies the FlTextureRegistrar (fl_engine_get_texture_registrar).
// |messenger| is normally fl_engine_get_binary_messenger(engine). If the
// engine has no texture registrar the channel is still created and
// `capabilities` honestly reports available=false with a reason. The plugin
// takes its own reference to the registrar and unregisters/destroys all
// registered textures on gpu_surface_plugin_dispose().
//
// Channel methods:
//   capabilities
//   createSurface(width, height, scaleFactor, label, mode)
//   resizeSurface(id, width, height, scaleFactor)
//   presentFrame(id, width, height, bytes, format, sequence)
//   setVisible(id, visible)
//   recoverDevice
//   disposeSurface(id)
GpuSurfacePlugin* gpu_surface_plugin_new(FlBinaryMessenger* messenger,
                                         FlEngine* engine);

// Unregisters every texture, frees native buffers, detaches the MethodChannel
// handler and destroys the plugin. Safe to call with NULL. Must be called on
// the same thread that owns the Flutter platform channel (the GTK main loop).
void gpu_surface_plugin_dispose(GpuSurfacePlugin* plugin);

#ifdef __cplusplus
}
#endif

#endif  // RUNNER_GPU_SURFACE_PLUGIN_H_
