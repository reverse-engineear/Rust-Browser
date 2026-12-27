# Linux GPU Surface Presenter (`rust_browser/gpu_surface`)

Phase 3 Linux prototype for presenting a native compositor surface inside
Flutter. The native side is
`app/linux/runner/gpu_surface_plugin.h` / `gpu_surface_plugin.cc`, wired into
`my_application.cc` and the runner `CMakeLists.txt`; the Dart counterpart is
`app/lib/platform/gpu_surface.dart` (owned by the Dart/platform side and not
modified here).

This is a **readback-to-Flutter-texture bridge**: Dart/native callers supply
straight RGBA bytes, the plugin copies them into a bounded native buffer, and
Flutter's Linux embedder displays the buffer through an
`FlPixelBufferTexture` registered with `FlTextureRegistrar`. It is **not
zero-copy**. There is no Vulkan/EGL external-memory, DMA-BUF, GL texture
sharing, or hardware-GPU presentation path yet. `capabilities` reports
`zeroCopy: false` and `backend: "fl_pixel_buffer_texture"` accordingly.

## Channel protocol

- MethodChannel name: `rust_browser/gpu_surface`
- Protocol version: `protocolVersion = 1` (optional in requests; if present it
  must equal `1`, otherwise the call fails with `UNSUPPORTED`).
- Codec: Flutter standard method codec.
- All methods return a success response on valid input and a standardized
  `FlMethodCall` error (`INVALID_ARGS`, `UNKNOWN_SURFACE`, `LIMIT_EXCEEDED`,
  `UNSUPPORTED_FORMAT`, `UNAVAILABLE`, `OUT_OF_MEMORY`, `DISPOSED`, etc.) on
  malformed input or resource violations. Unknown method names respond with
  `notImplemented`; no path crashes on malformed arguments.

### `capabilities`

Returns a map:

```text
{
  available: true,                    // false if FlTextureRegistrar is unavailable
  textureEmbedding: true,             // matches available
  zeroCopy: false,                    // readback bridge only
  platform: 'linux',
  backend: 'fl_pixel_buffer_texture',
  reason: '',                         // non-empty when available=false
  maxDimension: 4096
}
```

`maxDimension` is `4096` (`kMaxDimension` in the plugin). The value is honest
about the native bound rather than a hardware-query result.

### `createSurface`

Arguments: `width`, `height`, `scaleFactor`, `label`, `mode`.

- Validates positive integer dimensions up to `maxDimension` (4096), bounded
  scale factor (`(0, 16]`, default `1.0`), bounded UTF-8 label (truncated to
  256 bytes) and mode (truncated to 64 bytes).
- Enforces the surface count (8) and total buffer budget (256 MiB).
- Allocates a surface id and a zero-initialized straight-RGBA buffer, creates
  an `FlPixelBufferTexture` subclass, registers it through
  `fl_texture_registrar_register_texture`, marks the initial frame available
  and returns:

```text
{ surfaceId: <int>, textureId: <int> }
```

The Dart side displays `textureId` with Flutter's `Texture` widget. Returns
`UNAVAILABLE` if no `FlTextureRegistrar` was supplied, or `REGISTRATION_FAILED`
if the engine rejects registration.

### `resizeSurface`

Arguments: `id` (also accepts `surfaceId`), `width`, `height`, `scaleFactor`.

Validates the same dimension/scale/budget bounds, replaces the surface's
latest buffer with a zeroed straight-RGBA buffer of the new size, updates the
scale factor, marks the texture frame available and returns `true`. Existing
`render_hold` buffers stay alive until the next render tick or texture
unregistration.

### `presentFrame`

Arguments: `id` (or `surfaceId`), `width`, `height`, `bytes`, `format`,
`sequence`.

- Validates dimensions in `1..4096` and that `bytes` is a `Uint8List` (a list
  of 0..255 integers is also accepted) whose length is exactly
  `width * height * 4`, and that the new buffer fits the total budget.
- `format` must be straight RGBA (`rgba8888`; aliases `rgba`, `rgba8`,
  `rgba_8888`, `rgba8888straight` are accepted). No conversion is performed;
  callers must supply straight alpha RGBA matching Flutter's
  `FlPixelBufferTexture` documentation. Unsupported formats fail with
  `UNSUPPORTED_FORMAT`.
- `sequence` is an optional non-negative integer stored with the frame.
- Copies the bytes into a new `shared_ptr` frame buffer and swaps it into the
  surface under a mutex. Stores sequence, dimensions, byte count and stats.
- **Frame coalescing / back-pressure:** if the previously marked frame has not
  yet been consumed by Flutter's render thread (`frame_pending == true`), the
  new frame replaces the pending `latest` buffer and the redundant
  `fl_texture_registrar_mark_texture_frame_available` call is skipped. The
  in-flight render reads the newest buffer. Counters track presented frames,
  coalesced/dropped frames, bytes, hidden frames, render reads, mark failures
  and recoveries. If a surface is not visible, frames update the latest buffer
  but are not marked available; `setVisible(true)` marks the stored frame.
- Calls `fl_texture_registrar_mark_texture_frame_available` when a new render
  is needed and returns `true`.

### `setVisible`

Arguments: `id` (or `surfaceId`), `visible` (boolean).

Stores visibility and returns `true`. When becoming visible with an existing
frame, marks the Flutter texture frame available so the current buffer is
drawn. When hidden, subsequent `presentFrame` calls update storage without
marking.

### `recoverDevice`

Arguments: none (optional `protocolVersion`).

Resets every surface's state: replaces the latest buffer with a zeroed frame
of the same dimensions, resets the stored sequence to 0, preserves any
`render_hold` buffer already handed to Flutter until the next render tick,
marks each texture frame available and returns `true`. In this pixel-buffer
prototype there is no GPU device object to recreate; this method resets the
software/buffer state and is the hook for a future GPU backend.

### `disposeSurface`

Arguments: `id` (or `surfaceId`).

Unregisters the `FlPixelBufferTexture` through
`fl_texture_registrar_unregister_texture`, releases the GObject reference and
frees native buffers, subtracts the surface's bytes from the total budget and
returns `true`. Unknown ids fail gracefully with `UNKNOWN_SURFACE`.

### Plugin shutdown

`gpu_surface_plugin_dispose` detaches the MethodChannel handler, marks the
plugin disposed, unregisters and frees every remaining texture/buffer, releases
the registrar/channel/codec references and deletes the plugin.
`my_application.cc` creates the plugin with
`fl_view_get_engine(view)` / `fl_engine_get_binary_messenger` and
`gpu_surface_plugin_new(messenger, engine)` and disposes it in
`my_application_shutdown` and again safely from `my_application_dispose`.
Existing WebView (`rust_browser/webview`), CDM (`rust_browser/cdm`) and MSE
(`rust_browser/mse`) plugin wiring is kept unchanged.

## Native texture implementation

- `GpuSurfaceTexture` subclasses `FlPixelBufferTexture` via `G_DEFINE_TYPE` and
  overrides `copy_pixels` (`FL_PIXEL_BUFFER_TEXTURE_CLASS(klass)->copy_pixels`).
- `copy_pixels` runs on Flutter's **render thread**. It takes only the
  per-texture `std::mutex`, never the plugin mutex, copies the current
  `latest` shared buffer into `render_hold`, clears `frame_pending`, updates
  the rendered counter, and returns the buffer pointer plus logical width and
  height. `render_hold` keeps the returned pointer alive until the next
  `copy_pixels` call or texture finalization, matching the lifetime contract
  documented in `fl_pixel_buffer_texture.h`.
- Pixel data is straight RGBA8 (4 bytes per pixel, row-major top-down, no
  premultiplication or channel swap). The plugin validates exact byte length
  and performs no hidden color conversion.
- The registrar is referenced with `g_object_ref` in
  `gpu_surface_plugin_new`; all textures are unregistered before their
  references are dropped in `disposeSurface` and plugin disposal.
- The plugin mutex serializes MethodChannel calls; texture state is guarded by
  a separate mutex. Lock ordering is plugin mutex -> texture mutex; the render
  thread only ever takes the texture mutex.

## Resource bounds and security considerations

| Bound | Value |
| --- | --- |
| Max dimension (width or height) | `4096` (`kMaxDimension`) |
| Bytes per pixel | `4` (straight RGBA8) |
| Max single-surface buffer | `64 MiB` (`kMaxSurfaceBytes`) |
| Max live surfaces | `8` (`kMaxSurfaces`) |
| Max total logical buffer bytes | `256 MiB` (`kMaxTotalBufferBytes`) |
| Scale factor range | finite `(0, 16]` |
| Label / mode storage | truncated to 256 / 64 bytes |

- Every dimension, byte length, scale factor, id, sequence, format and byte
  list element is type-checked before allocation or marking. Negative/zero,
  oversized, non-finite, mismatched-length and unknown-surface requests fail
  with an error response rather than aborting or allocating unbounded memory.
- Native allocations are wrapped in `try/catch (std::bad_alloc)` and respond
  `OUT_OF_MEMORY` instead of terminating.
- Frame buffers are reference-counted and at most a latest frame plus the
  render-held previous frame exist per surface, keeping memory use bounded
  under coalescing; total accounting rejects new/resized buffers past the
  budget.
- The plugin has no filesystem, network, subprocess or arbitrary-path access.
  It accepts only pixels/integers/strings over the local engine channel and
  registers only engine-owned Flutter textures.
- This is a trusted in-process Flutter channel, not a sandbox boundary:
  callers can still send up to 64 MiB frames and consume the CPU/memory budget
  described above.

## Limitations / verification

- **No live runtime verification here:** this workspace has no running
  X11/Wayland/Xvfb Flutter desktop session, so the plugin has only been
  statically checked and syntax-compiled with
  `g++ -fsyntax-only` against the local Flutter Linux headers
  (`app/linux/flutter/ephemeral/flutter_linux`) and GTK3 headers; no real
  window, texture upload, frame pacing, resize, device-loss or shutdown run was
  performed. Real X11/Wayland/Xvfb verification on a Flutter Linux host remains
  open.
- **Not zero-copy:** pixels are copied from Dart bytes into a native
  `std::vector`, copied/read by Flutter's pixel-buffer texture upload path, and
  read back/uploaded by the embedder; `zeroCopy: false` is reported.
- **No Vulkan/EGL external memory, DMA-BUF or GL texture sharing yet.** The
  `recoverDevice` hook only resets buffers/state because no GPU device is owned
  by this prototype.
- **No GPU timing or zero-copy measurement claims.** No performance numbers
  are reported from this environment; frame pacing/coalescing counters exist
  for a future live host measurement.
- The Dart channel client and host-level Flutter test coverage are owned by the
  corresponding Dart phase work; this document covers the Linux native plugin
  and integration only.
