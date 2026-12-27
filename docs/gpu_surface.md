# Platform GPU Surface / Presentation (Phase 3)

Status: **shared GPU surface abstraction, Dart MethodChannel controller and
Rust offscreen/registry types are implemented. Real Linux GPU texture embedding
(zero-copy) is not verified and is therefore never claimed by default. When
native texture embedding is unavailable the controller falls back to bounded
offscreen RGBA readback.**

Files:

- `engine/src/gpu_surface.rs` (feature-gated `wgpu` module declaration):
  `GpuSurfaceDescriptor`, `GpuSurfaceKind`, `GpuSurfaceCapabilities`,
  `GpuSurfaceError`, `GpuSurfaceFrame`, `GpuSurfaceTrait`,
  `OffscreenGpuSurface`, `GpuSurfaceRegistry`.
- `app/lib/platform/gpu_surface.dart`: protocol v1 host, capability
  normalization/probe, controller and state stream.
- `app/test/gpu_surface_test.dart`: mock MethodChannel protocol tests and fake
  host controller tests.
- `app/linux/runner/gpu_surface_plugin.*` (owned by the Linux runner agent): the
  native MethodChannel handler implementing the contract below.

## MethodChannel protocol v1

Channel: `rust_browser/gpu_surface` (`StandardMethodCodec`). Every Dart -> native
call sends a map with `protocolVersion: 1` plus the method-specific fields.
Binary pixel data is sent as `Uint8List` under `bytes`, never as base64.

| method | request args | response |
| --- | --- | --- |
| `capabilities` | `{protocolVersion}` | `{available, textureEmbedding, zeroCopy, platform, backend, reason, maxDimension}` |
| `createSurface` | `{protocolVersion, width, height, scaleFactor, label, mode}` | `{surfaceId, textureId}` |
| `resizeSurface` | `{protocolVersion, surfaceId, width, height, scaleFactor}` | `null` or `{ok: true}` |
| `presentFrame` | `{protocolVersion, surfaceId, width, height, bytes, format: 'rgba8888', sequence}` | `null` or `{ok: true}` |
| `setVisible` | `{protocolVersion, surfaceId, visible}` | `null` or `{ok: true}` |
| `recoverDevice` | `{protocolVersion, surfaceId}` | `null` or `{ok: true}` |
| `disposeSurface` | `{protocolVersion, surfaceId}` | `null` or `{ok: true}` |

`mode` is `nativeTexture` or `offscreenReadback`. `textureId` is an integer
Flutter texture id for `nativeTexture` surfaces and `null` for
`offscreenReadback` (or when the plugin has not yet produced a texture).

Void methods must either return `null`, a map with `ok` not equal to `false`, or
throw a `PlatformException`. A map `{ok: false, reason|error|message: ...}` is
converted into a `GpuSurfaceException`. `UNSUPPORTED`, `UNIMPLEMENTED`,
`NOT_IMPLEMENTED`, `UNAVAILABLE` and `MISSING_PLUGIN` error codes become
`GpuSurfaceUnavailableException`; other codes become `GpuSurfaceException`.

### Method payload validation

Dart validates before calling the channel (throws `ArgumentError`, no channel
traffic):

- `surfaceId` non-empty; `label` non-empty.
- `width > 0`, `height > 0`; `scaleFactor` finite and `> 0`.
- `format == 'rgba8888'`; `bytes` is a `Uint8List` of exactly
  `width * height * 4` bytes; `sequence >= 0`.
- `createSurface` responses must be a map with a non-empty string `surfaceId`
  and an optional non-negative integer `textureId` (numeric string accepted);
  otherwise `GpuSurfaceProtocolException` is thrown.

## Capability normalization

`GpuSurfaceCapabilities.fromMap` accepts camelCase keys plus the aliases
`texture_embedding`, `zero_copy`, `max_dimension` and `fallbackReason`, and
normalizes loosely typed values (`"true"`, `1`, numeric strings). Honesty rules:

- `zeroCopy` is forced to `false` unless `textureEmbedding` is `true`.
- When `available` is `false`/missing, both `textureEmbedding` and `zeroCopy`
  are `false` and `reason` is always non-null.
- A non-positive `maxDimension` demotes an otherwise available report to
  unavailable with a reason.
- Missing/non-map responses and platform errors yield `available: false` with a
  reason instead of throwing.

`PlatformGpuSurfaceCapabilities.probe({host, channel})` wraps `capabilities`
and never throws. A missing plugin (including the test-messenger
`MissingPluginException` path) produces an unavailable report whose `reason`
mentions `MissingPluginException`.

## Controller lifecycle

`GpuSurfaceController` wraps a `GpuSurfaceHost`
(`MethodChannelGpuSurfaceHost` in production, fakes in tests):

1. `idle` -> `initialize(...)`: probes capabilities. If the host reports
   `available == false` (or probing fails), status becomes `unsupported` with a
   non-null `fallbackReason` and `initialize` returns `false`; no surface is
   created and no exception escapes.
2. Mode selection: prefers `nativeTexture` only when the probe reports
   `available && textureEmbedding`; otherwise selects `offscreenReadback` and
   records why native embedding was skipped. If native `createSurface` fails,
   one offscreen create retry is attempted for recoverable errors; missing or
   explicitly unsupported plugin errors go straight to `unsupported`.
3. `ready`: accepts `resize`, `presentFrame`, `setVisible`, `recoverDevice` and
   `dispose`. Calling lifecycle methods in the wrong state throws `StateError`;
   invalid arguments throw `ArgumentError`. Host failures transition to `error`
   with `error` populated and rethrow the typed `GpuSurfaceException`.
4. `recoverDevice()`: allowed from `ready` or `error`; drops pending frames
   (counted as dropped), sets `recovering`, calls the host, and returns to
   `ready` on success or `error` on failure. Sequence numbers remain monotonic.
5. `dispose()`: idempotent and terminal (`disposed`). It calls `disposeSurface`
   if a surface exists; host dispose failures are recorded in `error` but the
   controller still ends disposed. Subsequent lifecycle calls throw `StateError`.

`stateStream` is a broadcast `Stream<GpuSurfaceState>` emitted on every
transition and frame activity. Snapshots expose status, surface id, texture id,
mode, capabilities, fallbackReason, error, visibility, dimensions, scale
factor, last sequence, presented/dropped counters, in-flight and pending flags.
`close()` closes the stream.

### Latest-frame drop and backpressure

Frames are handed to the host one at a time. While a `presentFrame` call is in
flight (or any pending frame is waiting), newly submitted frames replace the
single pending slot: only the newest pending frame is kept, every replaced
pending frame increments `droppedFrames`, and no unbounded queue is built. The
future returned by `presentFrame` completes when the current drain burst has
finished, or fails with the typed error and leaves status `error`. Sequence
numbers are assigned monotonically by the controller starting at 1 unless an
explicit sequence is supplied (which advances the counter past it). Resizing or
recovering drops any pending frame for the old dimensions/device.

## Rust abstraction

All items live in `engine/src/gpu_surface.rs`, compiled only when the `wgpu`
feature is enabled (no dependency on the `wgpu` crate itself).

- `GpuSurfaceDescriptor { width, height, scale_factor, label }` with validation
  against `max_dimension` and overflow-checked `expected_rgba_len`.
- `GpuSurfaceKind { OffscreenReadback, NativeTexture }` with wire names
  matching Dart (`offscreenReadback`, `nativeTexture`).
- `GpuSurfaceCapabilities { available, texture_embedding, zero_copy, platform,
  backend, reason, max_dimension }` with `unavailable(...)` and `sanitized()`
  (zero-copy requires texture embedding; unavailable implies no embedding, no
  zero-copy and a reason; `max_dimension == 0` demotes availability).
- `GpuSurfaceFrame { seq, width, height, rgba: Option<Vec<u8>>,
  texture_id: Option<u64>, bytes }`: readback frames carry `rgba`; native
  texture frames carry `texture_id` and no CPU pixels.
- `GpuSurfaceTrait { initialize, resize, present_frame, capabilities,
  recover_device, shutdown }` plus `kind()`.
- `OffscreenGpuSurface`: bounded one-slot latest-frame readback handoff.
  `present_frame` validates exact RGBA byte length, assigns a monotonic `seq`,
  replaces any unacknowledged pending frame and increments `dropped_frames`.
  `ack_frame(seq)` clears only a matching pending frame (`true`); stale or
  duplicate acks return `false` without disturbing a newer pending frame.
  `resize` and `recover_device` clear pending frames; recovery increments
  `device_epoch` and keeps sequences monotonic. `shutdown` is idempotent and
  terminal. Its capability report is always honest: `available: true`,
  `texture_embedding: false`, `zero_copy: false`, backend
  `offscreen-readback`.
- `GpuSurfaceRegistry`: registers sanitized capability reports, selects
  `NativeTexture` only when available **and** texture-embedding, otherwise falls
  back to `OffscreenReadback` with a `fallback_reason` explaining why (including
  when both paths are unavailable). `create(kind)` returns an offscreen surface
  or `Unsupported` for native textures, which are owned by the platform plugin.

## Linux native plugin contract

`app/linux/runner/gpu_surface_plugin.*` registers a `MethodChannel` named
`rust_browser/gpu_surface` using the standard codec and handles the seven
methods above on the platform/UI thread:

- `capabilities`: return the exact camelCase capability map. Only report
  `textureEmbedding: true` / `zeroCopy: true` when a real Flutter texture
  registration path is wired and verified; otherwise return
  `available: true, textureEmbedding: false, zeroCopy: false` with a reason, or
  `available: false` with a reason when no GPU surface can be created.
  `maxDimension` must be positive.
- `createSurface`: validate dimensions/scale/label/mode, allocate/register the
  offscreen surface or native texture, return `{surfaceId, textureId}`. For
  `mode: offscreenReadback`, `textureId` is `null`.
- `presentFrame`: accept `bytes` as a raw byte list (`Uint8List` encoded by
  `StandardMethodCodec`), validate `bytes.length == width * height * 4` and
  `format == 'rgba8888'`, track the supplied `sequence`, and present/copy the
  latest frame. Keep only the latest pending frame if presentation is busy.
- `resizeSurface`, `setVisible`, `recoverDevice`, `disposeSurface`: operate on
  `surfaceId`; unknown ids should return a `PlatformException` with code
  `UNSUPPORTED`/`BAD_ARGUMENT` or `{ok: false, reason: ...}`. `disposeSurface`
  must be idempotent and release textures/native handles.
- Missing handlers or plugin registration failures surface in Dart as
  `MissingPluginException` and degrade gracefully.

The Dart plugin test uses a mock handler on the same channel; no Linux runner
file is modified by the Dart/Rust GPU surface work.

## Fallback and limitations

- **Zero-copy is not claimed until verified on the platform.** The default and
  fallback backend is offscreen RGBA readback (`backend: offscreen-readback`),
  which copies pixels through Dart/native memory and is not zero-copy. The
  capability string `zeroCopy` is preserved only when both the native plugin
  reports it and `textureEmbedding` is true.
- **Native texture embedding is opt-in.** The Rust registry never creates a
  native texture; it only selects `NativeTexture` if the platform reports
  `texture_embedding` and returns `Unsupported` from `create` otherwise.
- **No real GPU/Flutter texture integration has been validated in this
  change.** Rust tests cover offscreen readback/handoff and registry fallback
  logic; Dart tests cover protocol payloads, normalization, missing-plugin
  fallback, latest-frame drop, recovery and lifecycle errors using mock
  channels/fake hosts. Linux plugin compilation and on-device texture/readback
  rendering remain external validation items.
- **Offscreen readback is bounded** to a single latest pending frame; dropped
  frames are counted, never queued. Frame data is RGBA8888 only; no GPU-side
  color conversion or partial damage regions are modeled.
- The `protocolVersion` key is additive: the Linux plugin should ignore unknown
  keys and may validate `protocolVersion == 1`.
