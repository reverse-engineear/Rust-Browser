# Software Canvas / WebGL / WebGPU CPU Rasterizer

This document describes the pure-Dart CPU pixel-grid rasterizer added under
`app/lib/canvas/` and its optional integration hooks in
`app/lib/ui/canvas_painter.dart`.

The existing Flutter `Canvas` replay in `canvas_painter.dart` remains the
primary path for live UI painting and `TextPainter` text. The software
rasterizer provides real RGBA pixel output for offscreen snapshots,
`getImageData` / `putImageData`, WebGL `readPixels`, pattern/image sampling,
and shader execution without any external packages or GPU.

## Files

| File | Purpose |
|---|---|
| `app/lib/canvas/canvas_color.dart` | CSS/Canvas color parser, `Rgba`, linear/radial gradient definitions with premultiplied stop interpolation |
| `app/lib/canvas/canvas_math.dart` | 2D affine matrix helpers and `CanvasPoint` |
| `app/lib/canvas/pixel_buffer.dart` | RGBA8 straight-alpha pixel buffer, Porter-Duff + blend-mode compositing, sampling, `readPixels`, `SoftwareImageData` |
| `app/lib/canvas/software_path.dart` | Path flattening (`M L Q C A E Z`), adaptive curves, scanline coverage rasterization (nonzero/even-odd), `CoverageMask` |
| `app/lib/canvas/bitmap_font.dart` | Built-in 5x7 fallback glyph table (ASCII, lowercase mapped to uppercase) |
| `app/lib/canvas/software_rasterizer.dart` | Canvas 2D command replay: state stack, transforms, clip masks, fills, strokes, dashes, shadows, gradients, patterns, images, text, putImageData, delegation of `webgl*` / `webgpu*` commands |
| `app/lib/canvas/glsl_interpreter.dart` | Tokenizer/parser/interpreter for a common GLSL ES 1.00 / 3.00 subset, including bounded loops and textured sampler2D sampling |
| `app/lib/canvas/software_webgl.dart` | Software WebGL context: shader/program/buffer/texture state, clipped triangle/line rasterization, depth test, blending, FBO/renderbuffer objects, texture filter/wrap, `readPixels`, recorded command replay |
| `app/lib/canvas/wgsl_interpreter.dart` | Small WGSL subset interpreter (`@vertex`/`@fragment`, structs, locations/builtins, vec/mat math, loops, uniforms, `textureSample`) |
| `app/lib/canvas/software_webgpu.dart` | Software WebGPU surface: legacy clear/colored-triangle path plus WGSL pipelines, vertex/index buffers, textures/samplers, depth, readback |
| `app/lib/canvas/software_canvas_controller.dart` | Per-box pixel canvas controller + manager for `getImageData` / `putImageData` / `readPixels` / snapshots and GPU command delegation |
| `app/test/software_raster_test.dart` | CPU rasterizer, WebGL, GLSL and WebGPU/WGSL tests (see below) |

## Pixel buffer and compositing

`PixelBuffer(width, height)` stores straight-alpha RGBA bytes with a top-left
origin. `CanvasComposite` implements these `globalCompositeOperation` /
compositing keywords:

- Porter-Duff: `source-over`/`normal`, `source-in`, `source-out`,
  `source-atop`, `destination-over`, `destination-in`, `destination-out`/`erase`,
  `destination-atop`, `lighter`/`plus-lighter`, `copy`, `xor`, `clear`
- Separable blend modes: `multiply`, `screen`, `overlay`, `darken`, `lighten`,
  `color-dodge`, `color-burn`, `hard-light`, `soft-light`, `difference`,
  `exclusion`
- Non-separable blend modes: `hue`, `saturation`, `color`, `luminosity`

Gradient stops, image bilinear filtering and text masks are interpolated in
premultiplied space to avoid dark transparent fringes.

## Canvas 2D rasterization

The rasterizer consumes the same JSON commands emitted by the Rust Boa Canvas
2D prelude (`fillRect`, `strokeRect`, `fillPath`, `strokePath`, `clip`,
`fillText`, `strokeText`, `drawImage`, `putImageData`, `clear`, `save`,
`restore`, `transform`/`setTransform`, `translate`, `rotate`, `scale`) plus
`clipRect`.

Geometry:

- **Paths**: flattening of `M`, `L`, `Q` (adaptive quadratic subdivision), `C`
  (adaptive cubic subdivision), `A` (circles), `E` (ellipses), `Z`; full-circle
  arcs start a new closed subpath like `Path.addOval`. Open fill subpaths are
  implicitly closed.
- **Fill**: scanline polygon fill with 4 vertical sub-scanlines and analytic
  horizontal span coverage, clipped to the target. `nonzero` (default) and
  `evenodd` fill rules (`rule` / `fillRule`).
- **Stroke**: flattened polylines; width, `butt`/`round`/`square` caps,
  `miter`/`bevel`/`round` joins with miter limit fallback, and basic dash
  patterns via `lineDash` / `dash` / `dashes` plus `lineDashOffset`. Stroke
  geometry is built in user space and transformed, so scaling/rotation of the
  stroke width works. Dashes on closed paths are processed as an open sequence
  starting at the first vertex.
- **Transforms**: Canvas 2D affine `[a,b,c,d,e,f]` matrix multiplication, set,
  translation, rotation, scale; gradients/patterns/images are sampled in user
  space through the inverse transform.
- **Clip**: path clip (nonzero/even-odd) and rect clip intersect an anti-aliased
  coverage mask; `save`/`restore` snapshot the matrix and clip mask.
- **Shadows**: shape coverage is shifted by the transformed `shadowOffsetX/Y`
  and blurred with a 3-pass separable box blur approximating a Gaussian with
  sigma ≈ `shadowBlur / 2`; shadow is composited before the shape with the
  command's composite mode. If a text callback is injected, text shadow
  handling belongs to that callback.
- **Gradients**: `linear` (`x0,y0,x1,y1`) and `radial`
  (`x0,y0,r0,x1,y1,r1`) with sorted stops, 0..1 clamping and premultiplied
  interpolation.
- **Patterns**: `repeat`, `repeat-x`, `repeat-y`, `no-repeat`; tile image is
  resolved from the command `image` payload (`kind:image` via image resolver,
  `kind:canvas` rendered recursively) or `src`; missing image falls back to
  `fallback`/`src` color.
- **Images**: `drawImage` 3-arg (intrinsic size), 5-arg (dest size), 9-arg
  (source crop + dest) with `hasSrc` inference matching the Flutter painter;
  `kind:image` resolved through `images` map/`resolveUrl`, `kind:canvas` /
  `kind:bitmap` nested command lists rendered recursively (depth limit 8).
  `smoothing: false` uses nearest-neighbor, otherwise premultiplied bilinear.
- **Image data**: `putImageData` accepts base64, hex, or numeric byte arrays;
  replaces raw pixels ignoring transform/clip/composite (box opacity still
  scales alpha).
- **Text**: if a `SoftwareTextRasterizer` callback is installed, the rasterizer
  passes a `SoftwareTextRequest` (command, stroke flag, current matrix, opacity,
  composite) and the callback composes pixels via
  `SoftwareRasterizer.compositeDeviceBuffer`. Without a callback, a built-in
  5x7 bitmap fallback renders ASCII text (lowercase mapped to uppercase) using
  the active fill/stroke style, transform, clip, alpha, composite and shadow.

## Controller / manager API

`SoftwareCanvasController` owns one pixel canvas:

- `renderCommands(commands, {opacity, clear, extraImages, overrideTextRasterizer})`
- `getImageData(x, y, w, h)` → `SoftwareImageData` (top-left origin,
  out-of-bounds transparent)
- `putImageData(imageData, dx, dy, {dirtyX, dirtyY, dirtyWidth, dirtyHeight})`
- `readPixels(x, y, w, h, {flipY})` — top-down rows by default; `flipY: true`
  vertically flips the requested region
- `snapshot()`, `snapshotRgba()`, `registerImage(key, buffer)`, `resize(...)`

`SoftwareCanvasManager` keeps a `SoftwareCanvasController` keyed by canvas box
identifier (`Object`, e.g. scene box id) and shares an image map and resolver
configuration across boxes. It exposes `controllerFor`, `renderCommands`,
`getImageData`, `putImageData`, `readPixels`, `snapshot`, `remove`, `clear`.

## Canvas painter integration

`paintCanvasCommands` in `app/lib/ui/canvas_painter.dart` keeps the existing
Flutter `Canvas`/`TextPainter` replay intact and adds optional parameters:

- `pixelImages`: pre-decoded CPU pixel buffers for software patterns/images
- `softwareController`: maintains/reuses a per-canvas pixel buffer
- `onSoftwareFrame`: invoked with the CPU `PixelBuffer` frame after replay
- `softwareTextRasterizer`: injected glyph rasterizer
- `rasterizeSoftware`: run the software pass even without a controller/callback

Top-level helpers:

- `rasterizeCanvasCommandsSoftware(width, height, commands, {...})` — synchronous
  CPU render with optional `pixelImages`, `textRasterizer`, URL resolver
- `pixelBuffersFromUiImages(Map<String, ui.Image>)` — async conversion of
  Flutter images to straight RGBA `PixelBuffer`s using
  `ImageByteFormat.rawStraightRgba`
- `rasterizeCanvasCommandsWithFlutterText(...)` — async CPU render that probes
  text commands, renders them through the existing Flutter `TextPainter` path
  (including fonts/shadows/gradients) into full-canvas glyph buffers, then
  composites those buffers into the CPU pixel grid. Requires a Flutter binding.

## Software WebGL executor

`SoftwareWebGLContext(width, height)` implements a CPU framebuffer with RGBA8
color, float depth, and an API mirroring WebGL 1/2 calls used by typical simple
shaders: shader/program creation, compile/link/use, `getAttribLocation` /
`getUniformLocation`, uniform scalars/vectors/matrices, buffers (`bufferData`
from lists/typed arrays/base64), attribute pointers (float/int/byte/short,
normalized), textures (`bindTexture`, `activeTexture`, `texImage2D`,
`setTextureImage`, `texParameteri`), `enable`/`disable` for `DEPTH_TEST`,
`BLEND`, `CULL_FACE`, `SCISSOR_TEST`, `viewport`, `scissor`, `clearColor`,
`clearDepth`, `depthMask`, `depthFunc`, `blendFunc`/`blendFuncSeparate`,
`blendEquation`/`blendEquationSeparate`, `cullFace`, `frontFace`,
`drawArrays`, `drawElements`, and `readPixels`.

Coordinates and conventions:

- Vertex shader output is clip-space `gl_Position`, divided by `w` to NDC.
  Triangles and lines are clipped in clip space against all six frustum planes
  (`w`, near/far `z ± w`, left/right, bottom/top) before projection, with
  linear interpolation of varyings; primitives entirely outside are skipped.
- NDC `(-1,-1)` maps to the **bottom-left** of the recorded viewport and
  `(1,1)` to the top-right (y-up NDC); the viewport/scissor rects are treated
  as top-left pixel rects for consistency with the shell/Flutter painter.
- Internal color/depth buffers are stored top-left; `readPixels` defaults to
  standard WebGL bottom-left origin and bottom-up rows. Pass `flipY: true` to
  use top-left coordinates and top-down rows. `readPixels` reads from the
  currently bound framebuffer (default canvas or attached FBO).
- Depth: NDC z is mapped to window depth `z*0.5+0.5`; initial clear depth 1.0.
  Depth test runs only when `DEPTH_TEST` is enabled; passing fragments write
  depth when `depthMask` is true. `discard` in a fragment shader skips color and
  depth writes.
- Blending: when `BLEND` is enabled, component-wise WebGL factors/equations are
  applied to straight RGBA values; otherwise fragments replace pixels.
- Culling: `CULL_FACE` with `cullFace(back|front|frontAndBack)` and
  `frontFace(ccw|cw)` uses the projected screen winding; back faces are culled
  by default when enabled.
- Triangles: `TRIANGLES`, `TRIANGLE_STRIP`, `TRIANGLE_FAN`; lines/points also
  rasterize with simple width-1 paths. Screen-space barycentrics with
  perspective-correct varying interpolation (`1/w` weighting). Shared triangle
  edges use a simple tolerance rather than a strict top-left fill rule.
- Textures: sampler uniforms select bound active texture units; `texture2D` /
  `texture` sample RGBA8 textures with premultiplied linear or nearest filtering
  according to `TEXTURE_MAG_FILTER` / `TEXTURE_MIN_FILTER`, and
  `CLAMP_TO_EDGE` / `REPEAT` / `MIRRORED_REPEAT` wrap modes for S/T.
  `texImage2D` accepts `Uint8List`/typed arrays, numeric lists, base64/hex,
  `PixelBuffer`, or `{width, height, data}` maps; `texSubImage2D` updates a
  sub-rectangle of an existing texture. Mipmap filters are accepted and
  `generateMipmap` is recorded, but mip levels are **not generated**: sampling
  uses base level 0 and logs the omission once.
- Framebuffers: `createFramebuffer`/`bindFramebuffer`/
  `framebufferTexture2D`/`createRenderbuffer`/`bindRenderbuffer`/
  `renderbufferStorage`/`framebufferRenderbuffer`/`checkFramebufferStatus`
  support a color attachment backed by a texture image or color renderbuffer
  plus an optional depth renderbuffer; draws/clears/readPixels target the bound
  FBO. Stencil renderbuffers, MRT and `blitFramebuffer` are not implemented.
- Bounded work: draw vertex/index counts are capped (200k), loop iterations are
  capped (10k) and shader steps are capped (250k); malformed huge or short
  buffers/textures are logged and ignored instead of crashing or hanging.

### Recorded command replay

`replayCommand` / `replayCommands` support:

1. **Legacy Rust recordings**:
   - `{"op":"webglClear","color":[r,g,b,a],"mask":...,"viewport":[x,y,w,h],"width":..,"height":..}`
   - `{"op":"webglDraw","mode":4,"vertices":[ndc x,y ...],"color":[r,g,b,a],"viewport":[...],"width":..,"height":..}`
     rendered as flat-colored NDC primitives (with source-over blending when
     the color alpha is less than 1).
2. **Extended stateful recording schema** (all ops prefixed `webgl`):
   - lifecycle: `webglCreateShader` (`id`, `type`), `webglShaderSource`
     (`shader`, `source`), `webglCompileShader`, `webglCreateProgram`,
     `webglAttachShader`, `webglBindAttribLocation`, `webglLinkProgram`,
     `webglUseProgram`, `webglCreateBuffer`, `webglBindBuffer`,
     `webglBufferData` (`data` list/typed/base64/size), `webglCreateTexture`,
     `webglBindTexture`, `webglActiveTexture`, `webglTexImage2D` (`width`,
     `height`, `data`/`image`), `webglTexSubImage2D`,
     `webglTexParameteri`/`webglTexParameterf`, `webglGenerateMipmap`,
     `webglCreateFramebuffer`/`webglDeleteFramebuffer`/`webglBindFramebuffer`,
     `webglFramebufferTexture2D`, `webglCreateRenderbuffer`/
     `webglDeleteRenderbuffer`/`webglBindRenderbuffer`,
     `webglRenderbufferStorage`, `webglFramebufferRenderbuffer`,
     `webglCheckFramebufferStatus` (result in `framebufferStatus[key]` /
     `lastFramebufferStatus`), `webglEnableVertexAttribArray`,
     `webglDisableVertexAttribArray`, `webglVertexAttribPointer`,
     `webglVertexAttrib4f`
   - state/uniforms: `webglUniform1i/1f/2f/3f/4f` (`program`, `name` or
     `location`, `x/y/z/w` or `v`), `webglUniform1fv..4fv`, `webglUniform1iv`,
     `webglUniformMatrix2fv/3fv/4fv` (`v`, `transpose`), `webglViewport`,
     `webglScissor`, `webglEnable`, `webglDisable`, `webglClearColor`,
     `webglClearDepth`, `webglDepthFunc`, `webglDepthMask`, `webglColorMask`,
     `webglBlendFunc`, `webglBlendFuncSeparate`, `webglBlendEquation`,
     `webglBlendEquationSeparate`, `webglCullFace`, `webglFrontFace`
   - draw/read: `webglDrawArrays`, `webglDrawElements`, `webglReadPixels`
     (stores result in `lastReadPixels` and `readbacks[key]` if `key` set)

Object ids in replay commands use explicit numeric `id` fields where provided,
otherwise auto-incrementing ids. Unknown `webgl*` ops are logged.

### Supported GLSL subset

`GlslShaderModule.compile` accepts GLSL ES 1.00 and common 3.00 syntax:

- Stages and qualifiers: `attribute`/`in` (vertex inputs), `varying`/`out`
  (vertex outputs), `varying`/`in` (fragment inputs), `out` (fragment output,
  first out variable or `gl_FragColor`), `uniform`, `const`, precision
  qualifiers (`precision mediump float;`), `layout(location = N) in ...`,
  `#version` lines (other preprocessor directives like `#define` are rejected)
- Types: `float`, `int`, `bool`, `vec2/3/4`, `ivec2/3/4`, `bvec2/3/4`,
  `mat2/3/4`, `sampler2D`; constructors with scalar broadcast and column-major
  matrix initialization (`mat4(1.0)` yields identity)
- Expressions: arithmetic `+ - * / %`, unary `+ - ! ++ --`, postfix `++ --`,
  comparisons, `&& ||`, ternary `?:`, constructor calls, swizzles
  (`.xyzw`, `.rgba`, `.stpq` including assignment), user-defined non-recursive
  functions
- Statements: blocks, local variable declarations, assignments and compound
  assignments, `if`/`else`, bounded `for` and `while` loops with
  `break`/`continue`, `return`, `discard`
- Built-ins: `gl_Position`, `gl_FragColor`, `gl_FragCoord`, `gl_PointSize`,
  `texture2D`/`texture`, `mix`, `clamp`, `step`, `smoothstep`, `min`, `max`,
  `abs`, `sign`, `floor`, `ceil`, `round`, `trunc`, `fract`, `sqrt`,
  `inversesqrt`, `pow`, `mod`, `exp`, `exp2`, `log`, `log2`, `sin`, `cos`,
  `tan`, `asin`, `acos`, `atan`, `radians`, `degrees`, `length`, `distance`,
  `dot`, `cross`, `normalize`, `reflect`, `isnan`, `isinf`, `any`, `all`, `not`;
  `dFdx`/`dFdy`/`fwidth` return zero (not true derivatives)

Unsupported constructs are **rejected with a logged diagnostic** (stored in
`logs` and passed to `onLog`) and the shader fails compile or the draw is
skipped — they do not crash: arrays, structs, `do`/`switch`, `#define`, bitwise
operators, sampler types other than `sampler2D`, `out`/`inout` function
parameters, and matrix indexing/swizzle members. Runtime errors (unknown
function/builtin, undefined identifier, etc.) and loop/step limits are logged
and the current vertex/fragment or draw is skipped.

## Software WebGPU surface

`SoftwareWebGpuSurface(width, height)` is a CPU render-pass surface with two
draw paths:

- **Legacy recording subset**: `webgpuConfigure`, `webgpuClear`,
  `webgpuRenderPass` (`loadOp: clear|load`, `clear`/`clearColor`, `viewport`,
  `draws`/`draw`), `webgpuDraw`/`webgpuDrawArrays`/`webgpuDrawIndexed`
  (`vertices` as flat NDC array or `{x,y,z}` maps, `colors` per-vertex RGBA,
  `color`, `viewport`, `scissor`, `mode: triangle-list|triangle-strip|
  triangle-fan` or numeric, `depthTest`, `depthFunc`, `blend`),
  `webgpuSetViewport`, `webgpuSetScissor`.
- **WGSL subset path**: `webgpuSetPipeline` / `webgpuCreateRenderPipeline`
  accepts `wgsl`/`shader`/`code` source (or inline `wgsl` on a draw),
  `vertexEntry`/`fragmentEntry` (defaults to the first matching `@vertex` /
  `@fragment`), `mode`/`primitive`, `blend`, `depthTest`/`depthWrite`/
  `depthCompare`/`depthFunc`, and pipeline-level `vertexBuffers`/`uniforms`.
  `webgpuDraw` accepts `vertices` (flat arrays, `{x,y,z}` maps, or per-location
  maps), `vertexBuffers` (lists of flat component arrays or
  `{data, attributes:[{location, offset, components|format}], stride, stepMode}`
  maps), `indices`/`indexBuffer` (list, typed array, or buffer id with
  `indexType`), `texture`/`textures` (width/height/data/hex/base64 or buffer
  id), `sampler` (`filter: nearest|linear`, `wrapS`/`wrapT: clamp|repeat|mirror`),
  and `uniforms` keyed by declared uniform name (scalars, vectors, matrices,
  arrays-as-flat-lists, and structs as field maps).
- **Readback**: `readPixels`, `copyTextureToBuffer`, `webgpuCopyTextureToBuffer`
  and `webgpuReadPixels`/`webgpuReadback` fill `lastReadPixels` and
  `readbacks[key]` (with optional `flipY`). Unsupported WGSL and unknown
  `webgpu*` ops compile/draw-skip and log diagnostics rather than throwing.

The WGSL interpreter (`wgsl_interpreter.dart`) supports:

- `@vertex`/`@fragment` entry points and helper functions, multi-function
  modules with entry selection, structs for vertex outputs/inputs, and
  `@group`/`@binding` declarations.
- Parameters and outputs with `@location(n)`, `@builtin(position)`,
  `@builtin(vertex_index)` and `@builtin(instance_index)`.
- Types `f32`, `i32`, `u32`, `bool`, `vecN<T>`, `matCxR<f32>` (f32 matrices),
  `texture_2d<f32>` and `sampler`; scalar/vector/matrix constructors, swizzles,
  indexing, arithmetic/comparison/logical/ternary expressions and
  matrix×vector / matrix×matrix multiply.
- `var`/`let`/`const` local and global declarations, `if`/`else`, bounded
  `for`/`while`/`loop` with `break`/`continue`, `return` and `discard`.
- Built-ins: `abs`, `sign`, `min`, `max`, `clamp`, `mix`, `step`,
  `smoothstep`, `pow`, `sqrt`, `exp`, `log`, `sin`/`cos`/`tan`, `floor`,
  `ceil`, `fract`, `length`, `distance`, `dot`, `cross`, `normalize`,
  `select`/`any`/`all`, and `textureSample`/`textureSampleLevel` (bilinear or
  nearest according to the sampler, clamp/repeat/mirror wrap).
- Uniform values decoded from scalar/list/struct-map command payloads; raw
  texture specs decoded to RGBA8 `PixelBuffer`s.

Explicit limitations: arrays, pointers, atomics, compute shaders, storage
buffers, bitwise operators, derivative built-ins, non-2D textures and sampler
comparisons are rejected with `WgslUnsupported` diagnostics. WGSL draws use
viewport/scissor clipping and depth compare/write but do not yet implement
near-plane polygon clipping or culling; per-vertex outputs are interpolated with
screen-space barycentric weights (no `1/w` correction in the WGSL path).
Legacy WebGPU triangles have no culling and per-vertex colors are interpolated.

## Limitations

- Pure-Dart CPU execution, not a real GPU: rasterization is software scanline /
  barycentric loops suitable for correctness and offscreen use; large canvases
  with many stroke segments/paths are slower than Flutter/Skia.
- GLSL support is a deliberately small interpreter subset (see above); no
  arrays, structs, user-defined struct fields, `do`/`switch`, true derivatives,
  samplerCube, or bitwise operators. `for`/`while` loops are bounded and
  malformed/non-terminating shaders log a runtime error and skip the draw.
- WebGL texture minification/magnification uses the explicit filter settings
  where provided; without derivatives there is no per-fragment LOD selection,
  so minification uses the min filter and mipmap filters fall back to base
  level 0 with a one-time log. Framebuffer support covers a single color
  attachment (texture or renderbuffer) plus optional depth renderbuffer;
  stencil operations, MRT and asynchronous pixel pack/store state are not
  implemented.
- CPU pixel buffers are capped at 8192 px per side and 16M pixels; flattened
  paths cap segments (20k), subpaths (4096), per-subpath points (20k) and total
  points (100k); WebGL/WebGPU draws cap vertices/indices and shader execution.
- Shadows use an approximated 3-pass box blur rather than Skia's exact blur.
  Stroke geometry is a union of convex segment/join/cap polygons; coverage is
  combined with max. Dashes on closed paths are treated as open sequences.
- Text fallback is a 5x7 ASCII bitmap font (lowercase maps to uppercase).
  Accurate fonts require the async Flutter `TextPainter` adapter
  (`rasterizeCanvasCommandsWithFlutterText`) or a custom `SoftwareTextRasterizer`;
  the synchronous `paintCanvasCommands` Flutter path remains the normal live
  text renderer.
- WebGPU WGSL execution is a small subset (see above): no compute/storage
  buffers, arrays, pointers, atomics or non-2D textures; WGSL draws do not
  implement near-plane clipping/culling and legacy WebGPU uses simple triangle
  rasterization. The Rust WebGPU prelude still emits no canvas commands, so
  these commands are consumed when recordings are supplied directly.
- Conic gradients are not implemented (the Rust Canvas prelude currently maps
  `createConicGradient` to a linear gradient payload).

## Tests

Run analyzer and targeted tests from `app/`:

```bash
/tmp/opencode/flutter_src/bin/cache/dart-sdk/bin/dart analyze \
  lib/canvas lib/ui/canvas_painter.dart test/software_raster_test.dart
timeout -s KILL 150 /root/rust_browser/scripts/fl.sh test \
  test/software_raster_test.dart --no-pub
```

`test/software_raster_test.dart` covers:

- transparent/colored rects, global alpha, clear, compositing modes
- path fills (triangles, fractional antialias coverage, even-odd/nonzero,
  quadratic curves, arcs), strokes (width/caps/joins/miter/dash, strokeRect,
  transforms)
- linear/radial gradients and premultiplied translucent stop interpolation
- pattern tiling/repeat/no-repeat/fallback, drawImage 3/5/9 args, smoothing,
  nested canvas sources, putImageData/getImageData/readPixels/snapshots
- per-box `SoftwareCanvasManager`, clip paths/rects, transforms/restore,
  shadows, bitmap fallback text and injected glyph callback
- legacy WebGL clear/draw, GLSL uniform triangle, varyings/attributes,
  texture sampling/filters/wrap/active units/mipmap omission, for/while loops
  and math builtins, depth test/viewport/scissor/blend, uniform mat4 + indexed
  drawElements (uint8/16/32), culling, near-plane clipping, FBO texture and
  renderbuffer attach/readPixels, unsupported GLSL/malformed buffer logging
  without crash, extended command replay/readback
- WebGPU render pass clear/draw/depth, WGSL vertex/fragment triangle,
  struct varyings/interpolation, uniforms, loops/matrices, textureSample,
  pipeline reuse + depth test, triangle-strip/loadOp/readback, malformed WGSL
  logging without crash, unknown op logging, and `paintCanvasCommands`
  software-frame callback integration
- async `rasterizeCanvasCommandsWithFlutterText` Flutter TextPainter adapter
