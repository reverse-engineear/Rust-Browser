# CPU + optional GPU Canvas / WebGL / WebGPU rasterizer

Software fallback for canvas painting when Flutter's GPU canvas path is unavailable
or when commands must be rasterized on the CPU (for example to feed software
frames back into the widget tree), plus an optional Flutter-engine GPU path for
paths/gradients/images and a common WebGL shader subset.

## Files

| Area | Path |
| --- | --- |
| Pixel storage, compositing, readback | `lib/canvas/pixel_buffer.dart` |
| Paths / shapes / strokes | `lib/canvas/software_path.dart` |
| Canvas 2D command rasterizer | `lib/canvas/software_rasterizer.dart` |
| Canvas surface manager | `lib/canvas/software_canvas_controller.dart` |
| Software WebGL context | `lib/canvas/software_webgl.dart` |
| GLSL subset interpreter | `lib/canvas/glsl_interpreter.dart` |
| Software WebGPU surface | `lib/canvas/software_webgpu.dart` |
| WGSL subset interpreter | `lib/canvas/wgsl_interpreter.dart` |
| Optional GPU backend / delegate / gradient+filter mapping | `lib/canvas/gpu_canvas_backend.dart` |
| GPU WebGL command executor + CPU fallback | `lib/canvas/gpu_webgl_executor.dart` |
| Optional fragment shader (compiled via pubspec `flutter: shaders:`) | `shaders/canvas_quad.frag` |
| Flutter painter integration | `lib/ui/canvas_painter.dart` |
| CPU tests | `test/software_raster_test.dart` |
| GPU backend / executor tests | `test/gpu_canvas_test.dart` |

## CPU Canvas 2D

`rasterizeCanvasCommandsSoftware(width, height, commands, ...)` executes
recorded canvas commands into a `PixelBuffer` (RGBA8888, top-down rows):

- rect/clear, fills, strokes, paths (lines/curves/arcs), even-odd fill, dashing,
  caps/joins, antialiased edges;
- clips, transforms, save/restore, shadows (approximated blur), bitmap fallback
  text with an injectable glyph rasterizer;
- linear/radial gradients, patterns, `drawImage` (3/5/9-arg), smoothing,
  nested canvases, `putImageData`/`getImageData`, snapshots;
- compositing modes: source/destination variants, plus-lighter, copy, xor,
  multiply/screen/overlay/darken/lighten, color-dodge/burn, hard/soft-light,
  difference/exclusion, hue/saturation/color/luminosity;
- flattened frames are cached for `paintCanvasCommands` software-frame
  callbacks, then painted onto the Flutter canvas.

`PixelBuffer` enforces caps (`8192` pixels per side, `16 * 1024 * 1024` pixels
total).

## Optional Flutter GPU path

`lib/canvas/gpu_canvas_backend.dart` exposes `GpuCanvasBackend` and an injectable
`GpuCanvasDelegate` (`FlutterGpuCanvasDelegate` in production, fake recording
delegates in tests).

- Availability is discovered with `GpuCanvasBackend.probe(...)`: it calls
  `ui.FragmentProgram.fromAsset('shaders/canvas_quad.frag')` inside a guarded
  `try/catch` (or an injected loader/delegate). On missing assets, headless
  test environments or compile failures it returns an unavailable backend with
  `available == false`, `backendName == 'software'` and a `fallbackReason`
  instead of throwing; callers fall back to the existing software rasterizer or
  Flutter painter. A backend constructed from a supported delegate without a
  shader reports `flutter-gpu` and still uses ImageShader/drawVertices.
- `shaders/canvas_quad.frag` is registered under `flutter: shaders:` in
  `pubspec.yaml` and compiled by impellerc. It implements:
  - 4-stop linear and radial gradients (mode 0/1);
  - texture sampling with a 9-tap approximate blur (mode 2/3);
  - brightness, contrast, saturation/grayscale and alpha opacity filters;
  - tint mix and approximate blend channels (normal/multiply/screen/overlay/
    add/difference, exposed as `gpuShaderBlendCode`);
  - premultiplied output and `IMPELLER_TARGET_OPENGLES` y-axis correction.
- `paintCanvasCommands(..., gpuBackend: backend, enableGpuBackend: true)` is
  opt-in; omitting `gpuBackend` keeps the legacy painter/software path
  byte-for-byte unchanged (existing painter tests/goldens are preserved). When
  an available backend is passed:
  - identity-transformed gradient `fillRect` uses the custom shader quad via
    `drawVertices` (falls back to native `ui.Gradient` + `drawRect` for >4
    stops/shader failures);
  - `drawImage` with an optional `filter`/`imageFilter` uses the custom shader
    for full-image brightness/contrast/saturation/blur quads, otherwise
    `drawImageRect` with `ColorFilter.matrix` and `ImageFilter.blur`; image
    opacity is folded into the color matrix; invert/sepia use the exact color
    matrix path;
  - shadows continue to use Flutter `MaskFilter.blur`; patterns use
    `ImageShader`; nested canvases use `saveLayer`; path/other gradient fills
    use native Flutter/Impeller GPU gradients;
  - pure `webgl*` recordings are executed by `GpuWebGlExecutor` (below); if the
    stream uses an unsupported feature the already-rendered software buffer is
    blitted to the Canvas as a CPU fallback.

### GpuWebGlExecutor

`lib/canvas/gpu_webgl_executor.dart` maps recorded WebGL commands onto Flutter
Canvas GPU primitives while always replaying the same commands into
`SoftwareWebGLContext` for fallback/readback:

- legacy `webglClear` -> `drawRect` (src blend), legacy `webglDraw` -> flat or
  per-vertex colored `drawVertices`;
- stateful schema for a common GLSL subset: pass-through vertex shaders
  (`gl_Position = vec4(a_pos, ...)`), solid literal/uniform colors, varying
  vertex colors, `texture2D(u_tex, v_uv)` with clamp/repeat/mirror wrap and
  nearest/linear quality mapped to `ImageShader` + `drawVertices`, optional
  uniform tint via `ColorFilter.mode`, and `mix(u_a, u_b, v_x)` evaluated into
  per-vertex colors;
- triangles/triangle strips/fans via `drawArrays` and indexed `drawElements`;
  viewport/scissor clipping, clear color, and common GL blend factor
  combinations mapped to `BlendMode` (`src`, `srcOver`, `plus`);
- `GpuWebGlExecution.usedGpu` is true only when the whole stream stayed in the
  GPU subset; unsupported shaders (loops, matrices, arbitrary expressions),
  depth test/cull, non-default framebuffers, texture sub-image updates, lines/
  points or unsupported blend factors set `fallbackReason` and render through
  the software buffer instead;
- `webglReadPixels` populates `readbacks`/`lastReadPixels` from the software
  buffer synchronously; `readPixelsAsync(...)` first tries a real GPU→CPU
  readback (`PictureRecorder` -> `toImage` -> `rawStraightRgba` -> crop/flip)
  and falls back to the software buffer if GPU readback is unavailable or
  disabled (`allowGpuReadback: false`).

Buffer helpers in `gpu_canvas_backend.dart` convert between straight-alpha
`PixelBuffer`, premultiplied RGBA bytes, row-flipped WebGL buffers and
`ui.Image` (`rgbaBytesFromPixelBuffer`, `pixelBufferFromRgbaBytes`,
`premultiplyRgbaBytes`/`unpremultiplyRgbaBytes`, `uiImageFromPixelBuffer`,
`pixelBufferFromUiImage`). On Skia builds where
`decodeImageFromPixelsSync` is unavailable, `uiImageFromPixelBuffer` falls back
to painting pixel runs into a `Picture` and `toImageSync`.

### GPU limits and caveats

- Custom shader: 4 color stops maximum; blur is a 9-tap separable approximation;
  shader filter supports brightness/contrast/saturation/blur (invert/sepia use
  `ColorFilter.matrix`); transformed gradient fills use native Flutter
  gradients rather than the custom quad; runtime shader assets require
  impellerc at build time and are unavailable on unsupported/headless setups
  (fallback is automatic).
- WebGL executor: one texture per fragment shader, no mipmaps, no depth/cull/
  FBO GPU path, no lines/points, no texture sub-image updates, no shader loops/
  matrices; the software context is replayed alongside GPU op generation so
  CPU readback and fallback stay exact. The Flutter test runner uses a software
  rasterizer behind the Canvas API, so tests validate primitive generation and
  engine shader compilation/pixels rather than hardware GPU timing.
- GPU→CPU `readPixelsAsync` requires a live engine/rasterizer; in pure headless
  contexts it automatically uses the software buffer.

## Software WebGL

`SoftwareWebGLContext` replays `webgl*` commands (shaders, programs, buffers,
attributes, uniforms, textures, viewport/scissor, blending, depth, framebuffers,
`readPixels`, draw arrays/elements). Shaders run through the GLSL ES subset
interpreter in `glsl_interpreter.dart`:

- vertex/fragment stages, attributes/varyings, uniforms, matrices, textures;
- scalars/vectors/matrices, constructors, arithmetic, swizzles, comparisons,
  ternary, built-ins (`mix`, `clamp`, `dot`, `length`, `normalize`, `texture2D`,
  etc.);
- local declarations, assignments, `if/else`, bounded `for/while`, `break`,
  `continue`, `return`, `discard`, non-recursive helper functions;
- texture sampling honors nearest/linear filters and clamp/repeat/mirrored
  repeat wrap modes. Mipmap min filters are accepted but select base level 0
  and log once;
- unsupported GLSL (structs, arrays, other sampler types, unsupported
  built-ins/syntax) fails compilation with a logged diagnostic instead of
  crashing; runtime and loop/step caps are enforced.

Command replay includes `webglCreateShader` / `webglShaderSource` /
`webglCompileShader` / program link / buffer and texture uploads / draw and
`webglReadPixels` (named results land in `ctx.readbacks` and `lastReadPixels`).

## Software WebGPU / WGSL subset

`SoftwareWebGpuSurface` supports recording commands:

- `webgpuConfigure`, `webgpuClear`, `webgpuRenderPass` (`loadOp: clear|load`,
  `clear`/`clearColor`, `viewport`, `scissor`, inline `draws`/`draw`);
- `webgpuSetPipeline` / `webgpuCreateRenderPipeline` (stores `wgsl`, entry
  names, vertex buffers/indices, uniforms, texture/sampler, blend/depth);
- `webgpuDraw`, `webgpuDrawArrays`, `webgpuDrawIndexed`;
- `webgpuCopyTextureToBuffer`, `webgpuReadPixels`, `webgpuReadback`: fill
  `readbacks[key]` and `lastReadPixels`; `readPixels` /
  `copyTextureToBuffer` are also available directly.

### Legacy draw path

Without WGSL, `webgpuDraw` accepts NDC `vertices` (flat xyz/xy or `{x,y,z}` maps),
optional flat/per-vertex `colors`, `mode` (`triangle-list` / `triangle-strip` /
`triangle-fan`), `color`, `depthTest`, `depthFunc`, `blend` and
`viewport`/`scissor` clipping.

### WGSL draw path

Pass `wgsl` (or `shader` / `shaderSource`) inline on a draw or once via
`webgpuSetPipeline`; optional `vertexEntry` / `fragmentEntry` select entries
(otherwise the first `@vertex` / `@fragment` entry is used).

Supported WGSL subset (`wgsl_interpreter.dart`):

- `@vertex fn` / `@fragment fn`, helper functions (no recursion), `@location(N)`
  parameters/returns, `@builtin(position)` (vertex output and fragment input),
  `@builtin(vertex_index)` / `@builtin(instance_index)`;
- lightweight `struct` definitions for vertex outputs / varying locations,
  constructions and member access (structs must be declared before use);
- module `const`/`override`/private `var`, `var<uniform>` globals (filled from
  `uniforms` command map), `texture_2d<f32>` and `sampler` bindings
  (`@group`/`@binding` accepted and ignored);
- statements: `let`/`var`/`const`, assignment (`+= -= *= /=`), `if/else`,
  bounded `for`/`while` with `break`/`continue`, `return`, `discard`, blocks;
- expressions: scalar/vector/matrix constructors (`vec3<f32>`, `vec3f`,
  `mat2x2<f32>`, ...), arithmetic/comparison/logical/ternary, swizzles
  (`.xyzw`/`.rgba`/`.stpq`), vector/matrix indexing, math built-ins (`abs`,
  `min`, `max`, `clamp`, `mix`, `floor`, `ceil`, `round`, `fract`, `sqrt`,
  `pow`, `sin/cos/tan`, `dot`, `length`, `distance`, `cross`, `normalize`,
  `reflect`, `step`, `smoothstep`, `select`, ...), and
  `textureSample(texture, sampler, uv)`.

Vertex data options:

- `vertices` as flat numbers for a single input layout (optional
  `vertexStride`), or a list of maps keyed by parameter name / `locN` / `N`;
- `vertexBuffers`: list of flat attribute lists mapped in input order, or maps
  `{data, stride, offset, stepMode, attributes: [{location, offset, components,
  format?}]}`;
- `indices` / `indexBuffer` (with optional `indexOffset`/`indexCount`) for
  indexed triangle lists/strips/fans, or `vertexCount`/`count` for
  non-indexed draws;
- `uniforms`: name → scalar, vector list, matrix column-major nested list;
- `texture`: `PixelBuffer` or `{width, height, data}` (bytes or hex/base64);
- `sampler`/texture filter params: `filter` (`linear` default, `nearest`),
  `wrapS`/`wrapT` (`clamp` default, `repeat`, `mirror`);
- `depthTest`/`depthCompare` (default `less`; `less-equal`, `greater`,
  `greater-equal`, `always`, `never`) and `depthWrite`, plus `blend`.

Clip-space `w` is divided out, NDC maps to the viewport, depth compares
against a float depth buffer initialized to 1.0 on clear. WGSL color output at
`@location(0)` is clamped, then blended (source-over) or written directly.

### Limits and diagnostics

- Source cap: 256 KiB; shader execution caps: 200,000 steps, 10,000 loop
  iterations per loop, call depth 32.
- Draw caps: 65,536 vertices/vertex index, 200,000 indices; textures obey
  `PixelBuffer` caps.
- Unsupported WGSL (arrays, pointers, atomics, compute, other textures,
  storage/workgroup vars, unknown built-ins or syntax) is rejected during
  compile/link and logged as `WGSL ... error: ...`. Draws with a failed shader
  log and skip instead of throwing.
- WebGPU supports one bound 2D texture/sampler per draw in the WGSL path;
  shader modules are cached (up to 16 sources) per surface.
- No mipmaps, MSAA, culling, blending equations other than source-over, or
  multiple color attachments.

## Tests

`test/software_raster_test.dart` (35 tests) covers CPU canvas
primitives/compositing, paths/strokes, gradients/patterns/images,
clips/shadows/text, WebGL GLSL rendering/depth/textures/readback/error logging,
WebGPU legacy draws, WGSL triangles/varyings/uniforms/loops/matrices/depth/
indexed textured quads/strip load+readback/malformed shader diagnostics, WebGL
for-loop/sampler smoke, and painter integration.

`test/gpu_canvas_test.dart` (20 tests) covers guarded shader probe fallback,
fake GPU delegate ImageShader/drawVertices capture, gradient/blend/filter
mappings (including color matrix math), `paintCanvasCommands` optional GPU
routing and CPU fallback, real engine shader gradient/filter rendering when the
asset is available, `GpuWebGlExecutor` legacy/stateful/textured/mix shader
paths, unsupported shader/depth fallback, GPU→CPU readback (with software
fallback), and PixelBuffer/RGBA/ui.Image conversion helpers. Run:

```sh
cd app
/tmp/opencode/flutter_src/bin/cache/dart-sdk/bin/dart analyze lib/canvas lib/ui/canvas_painter.dart test/gpu_canvas_test.dart test/software_raster_test.dart
/root/rust_browser/scripts/fl.sh test test/gpu_canvas_test.dart test/software_raster_test.dart --no-pub
```
