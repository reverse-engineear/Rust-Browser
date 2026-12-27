# Scene compositing hot path (Flutter shell)

This document describes the caching, damage tracking and layer-reuse work in
`app/lib/ui/scene_compositor.dart` and `app/lib/ui/home_page.dart`, the
deterministic performance counters exposed for tests, and the remaining limits.

## 1. Planning and damage cache

`SceneCompositor` stays a stateless, `const`-constructible pure planner. The
shell owns one `SceneCompositorCache` per composited page:

- **Plan cache key**: scene revision + width/height/background + box content
  fingerprints + `fontEpoch`, `bgImageEpoch`, `pixelRatio`, `highlightBoxId`.
  Scroll offsets and animation time are deliberately *not* part of the key.
  An unchanged scene/resolved-box list returns the identical `ScenePlan`
  object (`metrics.planUpdates` does not move, `metrics.planCacheHits` does).
- **Content equivalence**: a new list containing the same immutable boxes (or
  boxes with equal fingerprints) still hits the cache; this avoids replanning
  when a parent rebuild recreates a resolved-box list.
- **Transition frames**: only boxes whose resolved presentation changed move
  to the dynamic layer. Once the static set is stable, the planner reuses the
  previous tile list (`identical(plan.tiles, previous.tiles)`), increments
  `incrementalPlanUpdates`/`staticPlanReuses`, and `diff` reports no dirty
  tiles — only `dynamicDirty` and the dynamic box damage rects.
- **Damage diff cache**: `SceneCompositorCache.diff` memoizes the last diff by
  plan identity + timestamps (`diffCacheHits`). `SceneCompositor.diff` has a
  fast path for `identical(previous, current)` that skips the tile map.
- **Tile planning**: static boxes are placed into each intersecting tile in a
  single O(boxes + intersections) pass instead of scanning every box for every
  tile. Visible-order lists per tile are preserved. Tile keys include the
  scene revision so a new snapshot still invalidates cached raster tiles (the
  existing `scene_compositor_test` contract).
- **Fingerprints and clips**: `SceneBox` is immutable, so
  `sceneBoxFingerprint(box)` (used by plan/tile/layer keys) and
  `sceneClipForBox(box)` (normalized corners + clip rect) are memoized with
  `Expando` caches keyed by box identity. Translated clips reuse the cached
  corners/rect and only allocate the shifted rect.
- **Sticky transforms**: `SceneStickyTransformMemo` returns the same transform
  map for identical boxes/viewport/scroll inputs (`stickyTransformReuses`).

## 2. Runtime layer reuse in `_CompositedPageState`

- **Root scroll** does not call `setState`: `SingleChildScrollView` moves the
  content viewport, while the sticky overlay and scrollbar overlay listen to
  the `ScrollController` via `AnimatedBuilder`.
- **Nested scroll containers**: `scrollTransformsForScene` is memoized by
  scene/scroll-state identity (`scrollTransformReuses`). Tile cache keys now
  include only the transform signature of boxes in that tile plus the tile
  cache key — not a global scroll revision — so a scroll inside one container
  rebuilds only tiles whose content actually translates. Unaffected static
  tiles reuse the same widget and `RepaintBoundary`.
- **Interactive/overlay box layers** (`_boxLayers`, `StickySceneLayer`) use
  `BoxLayerCache`: per-box widget cache keyed by scope + role + box id +
  `sceneBoxFingerprint` + transform signature. Unchanged text, link, image,
  form, frame and video layers reuse the exact widget instance; stable
  `ValueKey`s on `Positioned` layers keep element/state identity (forms keep
  focus/controllers). `StickySceneLayer` memoizes sticky transforms and link/
  semantics overlays separately from the sticky painter.
- **Semantics**: `a11yNodeForBox` results are memoized per box identity, and
  semantics overlay widgets are part of the same box layer cache so scroll
  ticks do not reconstruct or re-resolve accessibility nodes for unchanged
  boxes.
- **Images**: `_PageImage` is stateful and caches its loader future per
  resolved URL instead of restarting the `FutureBuilder` on every build.
- **Animations vs transitions**: `_TransitionClock` updates a
  `ValueNotifier<double>` on pure CSS-animation ticks and only dynamic/fixed
  dynamic/sticky layers wrap it in `ValueListenableBuilder`; the page tree,
  static tiles and flow layers do not rebuild per frame. Transition frames
  (which change resolved geometry) still rebuild the page but reuse the plan
  cache/static tiles via the incremental path.
- **Viewport sync**: `BrowserHome` calls `_engine.setViewport` only when the
  logical viewport size actually changes (`viewportUpdates`).

## 3. Metrics

`CompositorMetrics` in `scene_compositor.dart` provides deterministic integer
counters via the process-wide `compositorMetrics` instance; tests can call
`reset()` and inspect `snapshot()`. Key counters:

| Counter | Meaning |
| --- | --- |
| `planRequests` / `planCacheHits` / `planUpdates` | plan cache effectiveness |
| `incrementalPlanUpdates` / `staticPlanReuses` | transition frames reusing static tiles |
| `damageTiles` / `reusedTiles` / `diffCacheHits` | diff damage output |
| `tileLayerBuilds` / `tileLayerCacheHits` | static tile widget reuse |
| `dynamicLayerBuilds` / `fixedLayerBuilds` | dynamic/fixed layer reconstruction |
| `boxLayerBuilds` / `boxLayerCacheHits` | interactive/semantics overlay reuse |
| `semanticsLayerBuilds` | semantics overlay reconstruction |
| `layerRebuilds` | aggregate tile + dynamic + fixed + box layer builds |
| `paintCalls` / `paintBoxes` | `ScenePainter.paint` executions and boxes visited |
| `scrollTransformReuses` / `stickyTransformReuses` | memoized transform maps |
| `pageBuilds` / `stickyLayerBuilds` | page / sticky overlay build passes |
| `viewportUpdates` | FFI viewport updates |

`BoxLayerCache` also exposes local `buildCount`, `hitCount`, `evictionCount`
and `stats()` for isolated unit tests.

## 4. Tests and budgets

`test/compositor_performance_test.dart` covers:

- 1000-box synthetic scene: cached plan identity, content-equivalent lists,
  scroll-only changes not replanning, transition frames reusing static tile
  lists with zero dirty tiles, revision changes reporting damage tiles, diff
  cache hits, fingerprint/clip/sticky memoization.
- Generous wall-clock budget for first 1000-box plan (< 5 s) and 100 cached
  lookups (< 2 s), plus deterministic counter assertions as the primary guard.
- `BoxLayerCache`: scroll moving 2 of 1000 boxes rebuilds exactly 2 layers,
  evicts 2, and reuses 998.
- Widget tests: a 120-box pinned sticky overlay scrolled 40 ticks reuses all
  overlay layers (`boxLayerBuilds == 0`, `semanticsLayerBuilds == 0`) with no
  sticky painter repaints and a generous < 6 s budget; moving sticky transforms
  and `timeListenable` updates still repaint correctly.

Existing suites (`home_screen_test`, `sticky_clip_scroll_test`,
`scroll_interaction_test`, `scene_compositor_test`, `visual_fidelity_test`)
remain the regression contract for hit testing, clipping, sticky math and
painting.

## 5. Known limits

- Static tile raster keys include `EngineScene.revision`; a new snapshot with
  identical content still invalidates plan tiles by design. The widget cache
  only avoids rebuilding when the plan/tile cache key is unchanged; a future
  content-hash-only tile key could preserve rasters across no-op snapshots.
- Transition frames still create a new `ScenePlan` object and recompute dynamic
  layer keys/scene key strings; static tile geometry and tile lists are reused.
- `ScenePainter` still lays out text/caches SVG drawables lazily per paint;
  unchanged static tiles rely on `RepaintBoundary` raster caching rather than
  per-glyph caches.
- Semantics/a11y `Expando` caches are keyed by box object identity; resolved
  transition copies of the same box content get a fresh lookup.
- Paused/offscreen tile culling is not implemented: all static tiles are
  mounted in the scroll stack and rasterized by Flutter when visible.
