# Scene binary protocol

The Rust engine exposes both the legacy JSON scene (`engine_scene_json`, used
by tools/tests) and a compact versioned binary scene (`engine_scene_binary`)
for the layout → Flutter hot path. Both payloads describe the same
`scene::Scene` / `EngineScene` model; the binary path avoids JSON number
formatting, escaping, parsing and intermediate `Map` allocation.

## FFI ABI

```c
// Serialize current scene. Writes length to *out_len (must be non-null).
// Returns an owned buffer or NULL (with *out_len = 0) on error.
uint8_t *engine_scene_binary(void *engine, uint64_t *out_len);

// Release a buffer returned by engine_scene_binary. len must be the exact
// length written by engine_scene_binary.
void engine_scene_binary_free(uint8_t *ptr, uint64_t len);
```

* The returned buffer is a Rust `Box<[u8]>` and must only be freed through
  `engine_scene_binary_free(ptr, len)`. Do not pass it to `engine_string_free`.
* Dart (`BrowserEngine.sceneBinary` / `sceneBinaryBytes`) copies the bytes into
  a `Uint8List` and frees the native buffer immediately.
  `BrowserEngine.sceneBinaryScene()` decodes the copy;
  `BrowserEngine.currentScene()`/`loadHtml()` use it when `useBinaryScene` is
  true (the default). If the engine library does not export the symbols, or the
  payload fails to decode, the binding falls back to `sceneJson()`.
* Maximum payload size is `u32::MAX` bytes (enforced by the encoder/decoder).

## Format version 1

All integers are unsigned unless noted, and all multi-byte values are
little-endian. `f32` is IEEE-754 binary32 little-endian; geometry/colors are
stored at full `f32` precision, so binary values can differ from the JSON API,
which rounds some numbers for readability (e.g. `x` to one decimal). Strings
are UTF-8, stored once in a per-scene string table and referenced by `u32`
index. `0xFFFFFFFF` (`NONE_REF`) is reserved as "absent" for optional string
references.

### Header (40 bytes)

| Offset | Type | Field |
|-------:|------|-------|
| 0 | `[u8;4]` | magic `RBSB` (`52 42 53 42`) |
| 4 | `u16` | version = `1` |
| 6 | `u16` | flags = `0` (reserved; must be 0 in v1) |
| 8 | `u32` | total payload length in bytes (including header) |
| 12 | `f32` | viewport/scene width |
| 16 | `f32` | scene height |
| 20 | `u32` | string count |
| 24 | `u32` | box count |
| 28 | `u32` | background string ref |
| 32 | `u32` | document title string ref (empty string when unavailable) |
| 36 | `u32` | document URL string ref (empty string when unavailable) |

### String table

Immediately follows the header, `string count` entries:

```
u32 byte_len
u8[byte_len] utf8
```

Strings are de-duplicated in deterministic first-use order, so repeated colors,
fonts, URLs and style strings appear once. The encoder output is deterministic
for an unchanged scene. Scene-level scroll metrics are not currently fields on
`Scene`; scroll/sticky metrics live in each box's `BoxMeta` below.

### Box records

Each box begins with:

```
u32 box_flags
u32 id
u32 dom_id
f32 x, y, w, h
```

Then optional box fields in ascending set-bit order:

| Bit | Mask | Field payload |
|----:|-----:|---------------|
| 0 | `0x1` | `f32` opacity (only when JSON would emit it, i.e. `< 0.999`, clamped 0..1) |
| 1 | `0x2` | no payload: `fixed = true` |
| 2 | `0x4` | `f32 sticky_top`, `f32 sticky_bottom` |
| 3 | `0x8` | 4×`f32` transform `[a,b,c,d]`; decoder expands to `[a,b,c,d,0,0]` |
| 4 | `0x10` | `i32 z_index` |
| 5 | `0x20` | string ref `direction` |
| 6 | `0x40` | string ref `unicode_bidi` |
| 7 | `0x80` | string ref `bg_image` |
| 8 | `0x100` | string ref `bg_size` |
| 9 | `0x200` | string ref `bg_position` |
| 10 | `0x400` | string ref `bg_repeat` |
| 11 | `0x800` | string ref `blend_mode` |
| 12 | `0x1000` | string ref `bg_blend_mode` |
| 13 | `0x2000` | 4×`f32` `radius_corners` `[tl,tr,br,bl]` |
| 14 | `0x4000` | string ref `animation` (raw JSON object text) |
| 15 | `0x8000` | string ref `filter` |
| 16 | `0x10000` | string ref `clip_path` |
| 17 | `0x20000` | string ref `mask_image` |
| 18 | `0x40000` | string ref `transition` (raw JSON object text) |

Next is `u32 meta_flags` and optional `BoxMeta` fields in ascending set-bit
order. The encoder mirrors the JSON omission rules so decoding produces the
same `SceneBox` values as `SceneBox.fromJson`:

| Bit | Mask | Field payload |
|----:|-----:|---------------|
| 0 | `0x1` | no payload: `stacking_context` |
| 1 | `0x2` | 4×`f32` `clip` |
| 2 | `0x4` | 4×`f32` `clip_corners` |
| 3 | `0x8` | string ref `overflow_x` |
| 4 | `0x10` | string ref `overflow_y` |
| 5 | `0x20` | no payload: `scroll_container` |
| 6 | `0x40` | `f32 scroll_x` |
| 7 | `0x80` | `f32 scroll_y` |
| 8 | `0x100` | `f32 sticky_left` |
| 9 | `0x200` | `f32 sticky_right` |
| 10 | `0x400` | no payload: `sticky_top_set` (only emitted when box `sticky`) |
| 11 | `0x800` | no payload: `sticky_bottom_set` (only when `sticky`) |
| 12 | `0x1000` | 4×`f32` `sticky_cb` |
| 13 | `0x2000` | `u32 sticky_scroll_dom_id` |
| 14 | `0x4000` | `u32 sticky_owner_dom_id` |
| 15 | `0x8000` | string ref `object_fit` |
| 16 | `0x10000` | string ref `object_position` |
| 17 | `0x20000` | string ref `backdrop_filter` |
| 18 | `0x40000` | string ref `scroll_snap_type` |
| 19 | `0x80000` | string ref `scroll_snap_align` |
| 20 | `0x100000` | no payload: `scroll_snap_stop` |
| 21 | `0x200000` | `u32 pseudo_host` |
| 22 | `0x400000` | `u8 pseudo_slot` |
| 23 | `0x800000` | no payload: `aria_hidden` |
| 24 | `0x1000000` | string ref `aria_role` |
| 25 | `0x2000000` | string ref `aria_label` |
| 26 | `0x4000000` | string ref `role` |
| 27 | `0x8000000` | string ref `aria_live` |
| 28 | `0x10000000` | `i32 aria_level` |

(Note: `object_fit`, `object_position`, `backdrop_filter`, `scroll_snap_*`
and `pseudo_*` are encoded for completeness/forward compatibility; the Dart
`SceneBox` model currently ignores them, matching the JSON decoder.)

### Box kind payload

A `u8 kind` tag follows the box metadata:

| Tag | Kind | Payload |
|----:|------|---------|
| 0 | `text` | `u32 flags`, ref `text`, `f32 fontSize`, ref `color`, ref `align`, optional fields below |
| 1 | `block` | `u32 flags`, `f32 radius`, optional fields |
| 2 | `video` | ref `src` |
| 3 | `frame` | `u32 flags`, ref `src`, optional fields |
| 4 | `canvas` | ref `commands` (raw JSON array text or `[]`) |
| 5 | `image` | ref `src`, ref `alt` |
| 6 | `input` | `u32 flags`, ref `inputType`, ref `value`, ref `placeholder`, optional fields |
| 7 | `button` | `u32 flags`, ref `label`, ref `buttonType`, optional fields |
| 8 | `select` | `u32 flags`, ref `value`, `u32 option_count`, repeated (`ref value`, `ref label`) |
| 9 | `svg` | 4×`f32` `view_box`, `u32 shape_count`, repeated shape records |

Text flags/optional order:

* flags: `0x1` bold, `0x2` bg, `0x4` radius, `0x8` href, `0x10` nowrap,
  `0x20` white_space, `0x40` line_clamp, `0x80` ellipsis,
  `0x100` letter_spacing, `0x200` word_spacing, `0x400` italic,
  `0x800` underline, `0x1000` strike, `0x2000` font_family.
* optional payloads in bit order: ref `bg` (0x2), `f32 radius` (0x4),
  ref `href` (0x8), ref `white_space` (0x20), `u32 line_clamp` (0x40),
  `f32 letter_spacing` (0x100), `f32 word_spacing` (0x200),
  ref `font_family` (0x2000).

Block flags/optional order: `0x1` bg (ref), `0x2` gradient (2 refs),
`0x4` border (ref color + `f32 width`), `0x8` shadow (no payload).

Frame flags: `0x1` srcdoc (ref), `0x2` sandbox (ref).

Input flags/optional order: `0x1` checked, `0x2` disabled, `0x4` bg (ref),
`0x8` color (ref), `0x10` border (ref), `0x20` radius (`f32`).

Button flags/optional order: `0x1` disabled, `0x2` bg (ref), `0x4` color
(ref), `0x8` border (ref), `0x10` radius (`f32`). On the Dart side `label` is
mapped to `SceneBox.text`, matching JSON parsing.

Select flags: `0x1` disabled. Options are stored as `(value, label)` string
reference pairs.

SVG shape record:

```
u8 shape_tag        // 0 path, 1 rect, 2 circle, 3 line
u32 shape_flags     // 0x1 fill ref, 0x2 stroke ref, 0x4 tf (6 f32)
... required fields ...
ref fill            (if flag 0x1)
ref stroke          (if flag 0x2)
f32 tf[6]           (if flag 0x4)
f32 stroke_width    (always)
```

Required fields per shape tag: path → ref `d`; rect → `f32 x,y,w,h,rx`;
circle → `f32 cx,cy,r`; line → `f32 x1,y1,x2,y2`. Lines never carry fill.
In the Dart decoder these records reconstruct the same `svgShapes` maps as the
JSON decoder (including omission of `sw` for paint-less paths/rects/circles and
omission of identity transforms).

## Validation and limits

Both decoders reject:

* payloads shorter than 40 bytes or truncated at any field/string/count;
* wrong magic, version ≠ 1, non-zero header flags;
* header `total_len` not equal to actual byte length;
* trailing bytes after the declared box count;
* string reference indices outside the string table (or `NONE_REF` where a
  string is required);
* string table bytes that are not valid UTF-8;
* unknown/out-of-range flag bits, kind tags, shape tags;
* counts that exceed the remaining payload (prevents huge allocations from
  malicious counts).

The Dart decoder throws `FormatException`; `BrowserEngine.sceneBinaryScene()`
catches that and falls back to `sceneJson()`. The Rust `Scene::from_binary` returns
`Result<Scene, String>` and is used for encoder round-trip tests.

## Dart API summary

* `EngineScene.fromBinary(Uint8List bytes)` — fast direct decoder.
* `BrowserEngine.sceneBinary()` — raw copied `Uint8List` bytes from FFI
  (empty if symbols missing/closed).
* `BrowserEngine.sceneBinaryBytes()` — nullable variant for feature probing.
* `BrowserEngine.sceneBinaryScene()` — decoded scene with JSON fallback.
* `BrowserEngine.sceneJson()` — unchanged JSON decoder for tools/tests.
* `BrowserEngine.currentScene()` — chooses binary when `useBinaryScene`
  (default `true`) and symbols exist, else JSON.
* `BrowserEngine.supportsBinaryScene` — feature probe.
* `BrowserEngine.benchmarkSceneCodec({int iterations = 5})` — payload size and
  decode timing helper comparing both codecs.
