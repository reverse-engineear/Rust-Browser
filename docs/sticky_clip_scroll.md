# Sticky positioning, clipping, scroll containers and stacking metadata (Flutter shell)

This document describes how the Flutter shell (`app/lib/engine/engine.dart`,
`app/lib/ui/scene_compositor.dart`, `app/lib/ui/home_page.dart`) consumes the
layout metadata emitted by Rust (`engine/src/layout.rs`, `engine/src/scene.rs`).

## 1. Scene metadata consumed by `SceneBox`

`SceneBox.fromJson` parses the optional fields emitted by `Scene::to_json`.
Every field has a backward-compatible default, is preserved by `copyWith`, and
helps invalidate compositor cache fingerprints (scene/static/tile keys).

| JSON field | Dart field | Default | Meaning |
| --- | --- | --- | --- |
| `stackingContext` | `stackingContext` | `false` | Owning element establishes a CSS stacking context. Scene box order from Rust is already paint-sorted and is not re-sorted in Flutter. |
| `clip` | `clip` (`[x,y,w,h]`) | `null` | Effective ancestor overflow/contain clip rectangle (already intersected in Rust). |
| `clipCorners` | `clipCorners` (`[tl,tr,br,bl]`) | `null` | Rounded corners of the nearest clipping ancestor. |
| `overflowX` / `overflowY` | `overflowX` / `overflowY` | `visible` | Computed overflow keyword. |
| `scrollContainer` | `scrollContainer` | `false` | Box is a `scroll`/`auto` scroll container. |
| `scrollX` / `scrollY` | `scrollX` / `scrollY` | `0` | Initial/engine scroll offsets for the container. |
| `stickyLeft` / `stickyRight` | `stickyLeft` / `stickyRight` | `0` | Inline sticky insets. |
| `stickyTopSet` / `stickyBottomSet` | `stickyTopSet` / `stickyBottomSet` | `false` | Whether explicit `top`/`bottom` sticky insets were declared. |
| `stickyCB` | `stickyCB` (`[x,y,w,h]`) | `null` | Containing-block content rectangle bounding sticky travel. |
| `stickyScroll` | `stickyScroll` | `0` | DOM id of the nearest scrollport ancestor (`0` = root viewport). |
| `stickyOwner` | `stickyOwner` | `0` | DOM id of the sticky element shared by its subtree. |

Snake-case aliases (`stacking_context`, `clip_corners`, `overflow_x`,
`scroll_container`, `scroll_x`, `sticky_cb`, ...) are accepted for defensive
parsing. Rects are only accepted when they contain four numeric entries.

## 2. Clipping in the paint path

`ScenePainter` (public in `home_page.dart`) applies every box's effective
ancestor clip before any box translation, transform, blend/filter layer or
content paint:

1. `sceneClipForBox(box, dx: clipTranslateX, dy: clipTranslateY)` resolves the
   clip rect and clamps corner radii to half the smaller clip dimension
   (`normalizeClipCorners`).
2. If the clip is empty the box is skipped entirely.
3. Otherwise the painter does `canvas.save()`, then `clipRRect` when rounded
   corner radii are present (otherwise `clipRect`), and only then translates
   for scroll offsets/transitions/sticky and applies clip-path/transforms.
   This masks background, border, text, images, SVG and canvas content of
   every clipped descendant, including descendants painted in separate tiles
   or the dynamic layer.
4. Sticky and fixed overlay layers apply the same clip metadata. For sticky
   boxes inside a scroll container the scrollport clip is translated into the
   overlay's viewport coordinate space.

Rounded clip corners are an approximation from the nearest clipping ancestor
(Rust emits one `clipCorners` set alongside the intersected clip rect).

## 3. Sticky positioning

`computeStickyShift` in `scene_compositor.dart` is a pure helper shared by
`StickySceneLayer` and tests. `StickySceneLayer` is an `AnimatedBuilder` on the
page `ScrollController` and paints sticky boxes in the viewport overlay.

Behavior:

- Root viewport sticky (`stickyScroll == 0`, or unknown scrollport fallback):
  natural position is `box.y - pageScrollY`; top/bottom insets clamp against
  the viewport, and left/right insets clamp against the viewport width when
  horizontal sticky insets are present.
- Scroll-container sticky (`stickyScroll` matches a container DOM id in
  `SceneScrollState`): the container viewport rect is translated by the page
  scroll plus enclosing scroll-container offsets; the sticky box's natural
  position also includes the container's own `scrollX/Y`. Insets clamp against
  that scrollport.
- When `stickyCB` is present, the resolved position is clamped inside the
  containing block content rect (translated by page/container scroll) so the
  sticky box exits with its parent instead of escaping it.
- `stickyTopSet` / `stickyBottomSet` distinguish bottom-only sticky boxes from
  the legacy no-flag behavior (a box with neither inset flag keeps the old
  shell behavior of pinning to the top edge at `0`). `stickyLeft`/`stickyRight`
  are active when non-zero (Rust omits zero-valued fields, so an explicit
  `left: 0`/`right: 0` sticky inset cannot be distinguished from unset).
- Link hit targets and semantics overlays in `StickySceneLayer` use the same
  computed transform and clip wrapper as the painter.

## 4. Scroll containers and scroll state

`SceneScrollState` (in `scene_compositor.dart`, no Flutter imports) is the
immutable shell state API used by the painter and widget layers:

- `SceneScrollState.fromScene(scene, overrides: ...)` discovers boxes with
  `scrollContainer`, `overflowX/Y` in `scroll`/`auto`, or non-zero `scrollX/Y`.
  It calculates viewport rect, descendant content bounds and max scroll
  extents per axis, then clamps initial offsets (from `overrides`, then scene
  `scrollX/Y`). Overrides are keyed by DOM id when present, otherwise box id.
- `scrollByKey(key, dx, dy)` / `withContainerOffset(key, x, y)` return a new
  clamped state.
- `scrollContainerAtContentPoint(x, y)` and
  `scrollContainerAtViewportPoint(x, y, rootScrollX/Y)` find the innermost
  scroll container under a pointer.
- `scrollTransformsForScene(scene, state)` returns per-box draw and clip
  translations. Descendant detection uses Rust clip metadata: a descendant's
  `clip` rectangle lies inside its scroll container viewport. A scroll
  container equal to the effective clip defines the scrollport (content moves,
  clip stays fixed); an outer scroll container whose viewport strictly
  contains the clip translates both content and clip. Nested scroll containers
  accumulate translations.
- `scrollContainerChainAtViewportPoint` / `...AtContentPoint` return the
  innermost-to-outermost scroll chain under a point (geometric nesting, DOM-id
  tiebreak for equal viewports).
- `applySceneScrollDrag` applies a drag/wheel/inertia delta to that chain and
  then the root viewport, clamping each axis and passing any leftover delta
  outward (scroll chaining). Overscroll is discarded into `residualX/Y` rather
  than bounced; `changedContainerKeys`/`rootChanged` report mutations.
- `clampScrollOffset(value, maxScroll)` is the shared clamp helper.
- `computeScrollbarMetrics(...)` returns `SceneScrollbarMetrics` with vertical
  and horizontal track/thumb `SceneRect`s (minimum thumb extent, fraction of
  scroll range, clamped to track).
- `computeScrollVelocity(samples)` derives pointer velocity (px/s) from recent
  `SceneDragSample`s; `ScrollInertiaTracker` integrates exponential friction
  (`advance(dtSeconds)` → `ScrollInertiaStep(dx, dy, active)`), stopping below
  `minVelocity` or after `maxDurationSeconds`.
- `parseSceneScrollRequests(json)` / `applySceneScrollRequests(...)` decode JS
  scroll requests and clamp/apply them to a `SceneScrollState` plus root
  offsets; `buildScrollOffsetPayload(state, rootX, rootY, ...)` produces the
  shell→engine JSON payload (root offsets, per-DOM-id offsets, and
  `scrollWidth`/`scrollHeight`/`clientWidth`/`clientHeight` from scene content
  bounds).

Rendering and interaction wired in `_CompositedPageState`:

- `_CompositedPageState` owns the current `SceneScrollState` plus a per-page
  override map (preserved across scene refreshes by container DOM id, clamped
  on each refresh) and a scroll revision that invalidates cached tile/dynamic/
  flow layer widgets. The root `SingleChildScrollView` uses
  `NeverScrollableScrollPhysics`; all pointer drag/wheel/fling handling goes
  through `SceneScrollDragDetector`, while programmatic `ScrollController`
  jumps/animations (find-in-page, MCP, JS scroll requests) still work.
- `SceneScrollDragDetector` wraps the page viewport in a raw `Listener` (no
  gesture-arena claim, so links/forms/text selection still receive taps):
  - touch/mouse/stylus drag beyond a 4px slop reports scroll deltas and derives
    fling velocity on pointer-up;
  - fling inertia runs on a `Ticker` with `ScrollInertiaTracker`, applying each
    tick through `applySceneScrollDrag` on the chain captured at drag start;
  - pointer wheel events register with `PointerSignalResolver`, scroll the
    innermost container chain and chain leftover delta to outer containers and
    the root viewport; at a boundary/outside a container the page scrolls;
  - a new drag, wheel or cancel stops active inertia; disposal stops/disposes
    the ticker, removes the scroll listener and detaches the scroll bridge.
- `_ScrollbarOverlayPainter` (IgnorePointer, wrapped in an `AnimatedBuilder` on
  the page `ScrollController`) paints subtle vertical/horizontal scrollbar
  tracks/thumbs for scroll containers (translated into viewport coordinates)
  and the root viewport.
- Static tile membership in `SceneCompositor` is expanded for scroll-affected
  boxes: any tile intersecting the box's effective clip/scrollport rect also
  receives the box, so content scrolled back into a container's viewport is
  still painted even when its original layout position was in a different
  tile. Dynamic layer bounds similarly include the scrollport clip rect.
- Interactive widgets (links, text long-press, inputs, buttons, selects,
  images, frames, video, semantics and the highlight/selection overlay) are
  positioned with `positionedSceneBoxLayer`, which applies the same scroll
  translation and wraps clipped boxes in `ClipRect`/`ClipRRect` so painted
  content, hit testing and selection overlays stay aligned. Interactive layers
  are emitted in scene paint order instead of grouping by kind.

## 4.1 JS / engine scroll synchronization (FFI)

Rust exports two FFI symbols (`engine/src/ffi.rs`) and the Dart
`BrowserEngine` exposes optional bindings (`supportsScrollSync`, loaded with
`try` lookup so older engine libraries still open):

- `int engine_apply_scroll_offsets(Engine* e, const uint8_t* data, uint64_t len)`
  — payload is UTF-8 JSON:
  ```json
  {
    "x": 0.0, "y": 120.0,
    "elements": {
      "7": { "x": 10.0, "y": 30.0,
             "scrollWidth": 320.0, "scrollHeight": 450.0,
             "clientWidth": 96.0, "clientHeight": 96.0 }
    }
  }
  ```
  Optional root `scrollWidth`/`scrollHeight`/`clientWidth`/`clientHeight` are
  accepted too. Returns `0` on success, `-1` for a null engine, `-2` for
  invalid UTF-8 or non-object JSON, `-3` if the JS helper failed. If no Boa
  page realm exists yet the payload is stored and prepended to the next
  `engine_js_eval`. Applying shell offsets updates JS scroll values and
  dispatches `scroll`/`scrollend` events but never queues a request back to the
  shell.
- `char* engine_js_drain_scroll_requests(Engine* e)` — returns a JSON array of
  `{domId, x, y}` requests (domId `0` = root viewport) and drains the queue
  atomically. The JS queue coalesces per target and is capped at 64 entries;
  unknown/malformed input yields `[]`. Free with `engine_string_free`.
- Dart: `BrowserEngine.applyScrollOffsets(String payloadJson) -> int` and
  `BrowserEngine.jsDrainScrollRequestsJson() -> String`; the shell parses with
  `parseSceneScrollRequests` and builds payloads with
  `buildScrollOffsetPayload`.

JS behavior in `engine/src/js/boa_runtime.rs` prelude:

- `Element.scrollTop` / `scrollLeft` setters, `scrollTo` / `scrollBy` / `scroll`
  (numeric and `{left,top,x,y}` object forms) update local values immediately,
  queue a shell scroll request (`domId = element id`) and schedule `scroll`
  (microtask, one per element) plus debounced `scrollend` (60 ms timer, at most
  one pending timer per target).
- `window.scrollX` / `scrollY` / `pageXOffset` / `pageYOffset`, `window.scrollTo`
  / `scrollBy` / `scroll` and `Element.scrollIntoView` queue root requests
  (`domId = 0`); window `scroll`/`scrollend` dispatch through `document` with
  bubbling.
- `Element.scrollWidth` / `scrollHeight` / `clientWidth` / `clientHeight` use
  shell-pushed metrics when available and otherwise approximate content bounds
  from DOM layout descendants (skipping non-rendered tags).
- `getBoundingClientRect` / `getClientRects` / `offsetLeft` / `offsetTop`
  subtract root scroll and ancestor element scroll offsets so coordinates
  reflect shell-pushed and JS-driven scroll.
- `window.__rbApplyScrollOffsets(payload)` and
  `window.__rbDrainScrollRequests()` are the internal helpers called by FFI.

Shell integration: `_CompositedPageState` pushes offsets on container scroll,
root `ScrollController` changes, initial post-frame layout and clamped JS
request application. `BrowserHome` owns `_ScrollBridge` (attached by the active
`_CompositedPageState`, detached on dispose/tab switch) and drains pending JS
requests after JS eval/timers/fetch/dynamic assets/devtools, bounded to 8 outer
rounds and 4 internal rounds per call. Pushes are coalesced in a microtask and
skip duplicate payloads; scene refreshes keep overrides by DOM id while
clearing live-key cleanup, and disposal/tab switches clear bridge/state.

## 5. Stacking order

Rust (`sort_boxes_by_stacking_order`) already orders scene boxes by CSS
stacking context rules (negative z, normal flow, positioned/in-flow contexts,
positive z, with descendants trapped inside their context). Flutter does not
re-sort boxes by `zIndex`; `ScenePainter` preserves the order of the box list it
is given, and interactive widget layers now follow the same scene order.

## 6. Tests

`app/test/sticky_clip_scroll_test.dart` covers:

- `SceneBox` metadata parsing, defaults, snake-case fallbacks and `copyWith`
  preservation.
- `SceneRect.intersect`, clip corner normalization, `sceneClipForBox`
  translation/intersection and empty clips.
- `SceneScrollState` bounds/max-scroll clamping, nested scroll transforms,
  content/viewport hit testing and override handling.
- Sticky clamp math for root top/bottom/horizontal sticky, containing-block
  clamping, scroll-container `stickyScroll`/scrollport positioning and legacy
  no-flag sticky boxes.
- `SceneCompositor` tile membership for scroll-clipped boxes and cache
  fingerprint invalidation on metadata changes.
- Pixel-level `ScenePainter` smoke tests for rectangular clip masks, rounded
  clip corners, scroll translation and clip translation.
- Widget smoke tests for `StickySceneLayer` updating its shift when the
  `ScrollController` moves and `positionedSceneBoxLayer` clipping/alignment.

`app/test/scroll_interaction_test.dart` covers:

- Nested scroll chaining/clamping (inner → outer → root), overscroll residual,
  explicit drag chain capture, scene scroll bounds and payload/request helpers.
- Fake shell/engine offset roundtrip (clamped requests mirrored into payload
  metrics).
- Scrollbar track/thumb geometry and clamping.
- `ScrollInertiaTracker` decay/stop math and `computeScrollVelocity`.
- Real `BrowserEngine` FFI test (guarded by `supportsScrollSync`) for
  `scrollTop`/`scrollLeft`, drained request JSON, `engine_apply_scroll_offsets`
  roundtrip for root/element offsets, scrollWidth/scrollHeight/client metrics,
  `scroll`/`scrollend` events and no echoed requests.
- Widget smoke test for `SceneScrollDragDetector` drag deltas and tap inertness.

Rust targeted test: `boa_scroll_focus_click_and_web_animations` and
`boa_scroll_shell_offset_requests_events_and_bounds` in
`engine/src/js/boa_runtime.rs` cover JS scroll state/events/requests/bounds and
shell-offset application.

Verification commands used:

```sh
cd /root/rust_browser/app
/root/rust_browser/scripts/fl.sh analyze \
  lib/engine/engine.dart lib/ui/scene_compositor.dart lib/ui/home_page.dart \
  test/scroll_interaction_test.dart
cd /root/rust_browser/engine
/root/.cargo/bin/cargo test --lib boa_scroll -- --nocapture
WEBENGINE_LIB=/root/rust_browser/engine/target/debug/libwebengine.so \
  /root/rust_browser/scripts/fl.sh test \
  test/scroll_interaction_test.dart test/sticky_clip_scroll_test.dart \
  test/home_screen_test.dart test/scene_compositor_test.dart --no-pub
```

## 7. Known gaps / remaining work

- **Parent/ancestor ids in scene JSON:** Rust emits `clip`/`sticky*` metadata
  but not a parent box/dom id. Scroll descendant identification and scroll
  content bounds are therefore inferred from clip-rect containment (plus DOM
  id ordering as a guard). Overlapping unrelated scroll containers with
  identical clip geometry are the main edge case; emitting a `scrollOwner`
  id or parent id in scene JSON would make this exact.
- **Scroll edge behaviors:** touch/mouse drag, fling inertia, nested chaining
  and scrollbars are implemented, but scrollbars are visual-only (not
  draggable), smooth `behavior: 'smooth'` requests apply immediately, and root
  horizontal scrolling is not supported (`window.scrollX` clamps to 0). Layout
  metadata (`SceneBox.scrollX/Y`) is not mutated by JS scrolls; offsets live in
  shell `SceneScrollState` overrides keyed by DOM id.
- **Rounded clip intersection:** when two rounded clip ancestors intersect,
  the shell keeps the tighter corner radii rather than computing an exact
  rounded-rect intersection; clip-path is not intersected into `clip`.
- **Cross-layer z-order:** scene order is preserved within each layer, and
  interactive layers are scene-ordered, but the GPU compositor still paints
  static tiles before the dynamic layer and flow widgets. A box from the
  static layer that should paint above a dynamic/interactive box relies on
  Rust's grouping of stacking contexts into the emitted box order; full
  arbitrary interleaving across cached layers would require splitting dynamic
  layers by stacking rank.
- **Explicit zero horizontal sticky insets:** Rust omits `stickyLeft/Right`
  when zero, so `left: 0`/`right: 0` cannot activate horizontal sticky; left
  and right are treated as active only when non-zero.
- **Root sticky clipping:** the root/body overflow clip rect is treated as
  viewport-fixed in the sticky overlay; a sticky element clipped by a
  non-scroll overflow-hidden ancestor in page content is approximated with
  this same rule.
