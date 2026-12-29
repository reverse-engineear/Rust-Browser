// GPU-friendly scene compositing planner.
//
// This file is intentionally free of Flutter/engine FFI imports beyond the
// scene data model. It decides *what* can be cached and *what* has to be
// repainted; the Flutter shell turns those decisions into `RepaintBoundary`
// layers (which Flutter/Impeller uploads and reuses as GPU textures).
//
// The planner is time-independent for static content: animation time only
// affects the dynamic layer damage decision, never the cache key of static
// tiles. Scene revision, viewport width, asset revisions (fonts/background
// images), device pixel ratio and tile box ids/geometry form the cache keys.

import 'dart:convert';
import 'dart:math' as math;

import '../engine/engine.dart';

/// Performance counters for the scene compositor hot path.
///
/// The counters are intentionally simple integers (no timers) so widget and
/// unit tests stay deterministic. [compositorMetrics] is the process-wide
/// instance used by the Flutter shell; tests can `reset()` it in `setUp`.
class CompositorMetrics {
  /// Calls into [SceneCompositorCache.plan].
  int planRequests = 0;

  /// Plan requests satisfied by the cached [ScenePlan] without replanning.
  int planCacheHits = 0;

  /// Plans actually rebuilt by [SceneCompositor.plan].
  int planUpdates = 0;

  /// Plan updates where the static layer/tile keys were unchanged and only
  /// dynamic content moved (transition frames).
  int incrementalPlanUpdates = 0;

  /// Plan updates that reused the previous static cache key.
  int staticPlanReuses = 0;

  /// Calls into [SceneCompositorCache.diff] / [SceneCompositorCache.initialDamage].
  int diffCalls = 0;

  /// Diff calls answered from the small last-diff cache.
  int diffCacheHits = 0;

  /// Total dirty tile plans reported in damage results.
  int damageTiles = 0;

  /// Total reused tile plans reported in damage results.
  int reusedTiles = 0;

  /// Static tile [RepaintBoundary]/painter widgets constructed.
  int tileLayerBuilds = 0;

  /// Static tile widget cache hits (no widget/painter rebuild).
  int tileLayerCacheHits = 0;

  /// Dynamic flow layer widgets constructed.
  int dynamicLayerBuilds = 0;

  /// Fixed static/fixed dynamic layer widgets constructed.
  int fixedLayerBuilds = 0;

  /// Box/interactive layer widgets constructed by `_boxLayers` / sticky layer.
  int boxLayerBuilds = 0;

  /// Box/interactive layer widget cache hits.
  int boxLayerCacheHits = 0;

  /// Semantics overlay widgets constructed.
  int semanticsLayerBuilds = 0;

  /// Aggregate layer reconstruction count (tile + dynamic + fixed + box).
  int layerRebuilds = 0;

  /// Paint calls made by [ScenePainter-like] painters in the shell.
  int paintCalls = 0;

  /// Total scene boxes visited by those paint calls.
  int paintBoxes = 0;

  /// Engine viewport updates forwarded over FFI.
  int viewportUpdates = 0;

  /// Scroll transform map recomputations avoided by memoization.
  int scrollTransformReuses = 0;

  /// Sticky transform map recomputations avoided by memoization.
  int stickyTransformReuses = 0;

  /// Sticky overlay layer rebuilds (scroll/animation ticks).
  int stickyLayerBuilds = 0;

  /// Whole composited page build passes.
  int pageBuilds = 0;

  void reset() {
    planRequests = 0;
    planCacheHits = 0;
    planUpdates = 0;
    incrementalPlanUpdates = 0;
    staticPlanReuses = 0;
    diffCalls = 0;
    diffCacheHits = 0;
    damageTiles = 0;
    reusedTiles = 0;
    tileLayerBuilds = 0;
    tileLayerCacheHits = 0;
    dynamicLayerBuilds = 0;
    fixedLayerBuilds = 0;
    boxLayerBuilds = 0;
    boxLayerCacheHits = 0;
    semanticsLayerBuilds = 0;
    layerRebuilds = 0;
    paintCalls = 0;
    paintBoxes = 0;
    viewportUpdates = 0;
    scrollTransformReuses = 0;
    stickyTransformReuses = 0;
    stickyLayerBuilds = 0;
    pageBuilds = 0;
  }

  Map<String, int> snapshot() => <String, int>{
        'planRequests': planRequests,
        'planCacheHits': planCacheHits,
        'planUpdates': planUpdates,
        'incrementalPlanUpdates': incrementalPlanUpdates,
        'staticPlanReuses': staticPlanReuses,
        'diffCalls': diffCalls,
        'diffCacheHits': diffCacheHits,
        'damageTiles': damageTiles,
        'reusedTiles': reusedTiles,
        'tileLayerBuilds': tileLayerBuilds,
        'tileLayerCacheHits': tileLayerCacheHits,
        'dynamicLayerBuilds': dynamicLayerBuilds,
        'fixedLayerBuilds': fixedLayerBuilds,
        'boxLayerBuilds': boxLayerBuilds,
        'boxLayerCacheHits': boxLayerCacheHits,
        'semanticsLayerBuilds': semanticsLayerBuilds,
        'layerRebuilds': layerRebuilds,
        'paintCalls': paintCalls,
        'paintBoxes': paintBoxes,
        'viewportUpdates': viewportUpdates,
        'scrollTransformReuses': scrollTransformReuses,
        'stickyTransformReuses': stickyTransformReuses,
        'stickyLayerBuilds': stickyLayerBuilds,
        'pageBuilds': pageBuilds,
      };

  @override
  String toString() => 'CompositorMetrics(${snapshot()})';
}

/// Process-wide metrics read by tests and the performance diagnostics UI.
final CompositorMetrics compositorMetrics = CompositorMetrics();

/// A logically separate paint layer in the page.
enum SceneLayerRole {
  /// Time-independent flow boxes rasterized into tiled static layers.
  staticFlow,

  /// Flow boxes that change with animation time or an in-flight transition.
  dynamicFlow,

  /// Flow boxes backed by interactive Flutter widgets (forms/media/frames).
  interactiveFlow,

  /// Fixed-position time-independent boxes.
  fixedStatic,

  /// Fixed-position animated/transitioning boxes.
  fixedDynamic,

  /// Fixed-position interactive widget boxes.
  interactiveFixed,

  /// Sticky positioned boxes (offset is recomputed from scroll position).
  sticky,
}

/// Small dependency-free rectangle used by the planner and its tests.
class SceneRect {
  final double left;
  final double top;
  final double width;
  final double height;

  const SceneRect(this.left, this.top, this.width, this.height);

  double get right => left + width;
  double get bottom => top + height;
  bool get isEmpty => width <= 0 || height <= 0;

  SceneRect inflate(double amount) => SceneRect(
      left - amount, top - amount, width + amount * 2, height + amount * 2);

  bool intersects(SceneRect other) =>
      left < other.right &&
      right > other.left &&
      top < other.bottom &&
      bottom > other.top;

  SceneRect union(SceneRect other) {
    final l = math.min(left, other.left);
    final t = math.min(top, other.top);
    final r = math.max(right, other.right);
    final b = math.max(bottom, other.bottom);
    return SceneRect(l, t, math.max(0.0, r - l), math.max(0.0, b - t));
  }

  /// Returns the overlapping rectangle of [this] and [other], or null when
  /// they do not overlap (or the overlap is empty).
  SceneRect? intersect(SceneRect other) {
    final l = math.max(left, other.left);
    final t = math.max(top, other.top);
    final r = math.min(right, other.right);
    final b = math.min(bottom, other.bottom);
    if (r <= l || b <= t) return null;
    return SceneRect(l, t, r - l, b - t);
  }

  /// Whether [other] lies entirely within this rectangle (within [tolerance]).
  bool containsRect(SceneRect other, {double tolerance = 1e-6}) =>
      other.left >= left - tolerance &&
      other.top >= top - tolerance &&
      other.right <= right + tolerance &&
      other.bottom <= bottom + tolerance;

  bool containsPoint(double x, double y, {double tolerance = 1e-6}) =>
      x >= left - tolerance &&
      x <= right + tolerance &&
      y >= top - tolerance &&
      y <= bottom + tolerance;

  SceneRect translate(double dx, double dy) =>
      SceneRect(left + dx, top + dy, width, height);

  SceneRect shifted(double dx, double dy) => translate(dx, dy);

  @override
  bool operator ==(Object other) =>
      other is SceneRect &&
      other.left == left &&
      other.top == top &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(left, top, width, height);

  @override
  String toString() =>
      'SceneRect($left, $top, ${width}x$height)';
}

/// Normalizes CSS corner radii `[tl, tr, br, bl]` against a clip rectangle.
List<double> normalizeClipCorners(
    List<double>? corners, double width, double height) {
  final limit = math.max(0.0, math.min(width, height) / 2.0);
  double norm(int i) {
    if (corners == null || corners.length <= i) return 0.0;
    final v = corners[i];
    if (v.isNaN || !v.isFinite) return 0.0;
    return v.clamp(0.0, limit).toDouble();
  }

  return [norm(0), norm(1), norm(2), norm(3)];
}

/// A resolved clipping rectangle plus optional border-radius corners.
class SceneClip {
  final SceneRect rect;

  /// Normalized `[topLeft, topRight, bottomRight, bottomLeft]` radii.
  final List<double> corners;

  const SceneClip({required this.rect, this.corners = const [0, 0, 0, 0]});

  bool get isEmpty => rect.width <= 0 || rect.height <= 0;
  bool get hasRoundedCorners =>
      corners.length == 4 && corners.any((c) => c > 0.001);

  SceneClip? intersect(SceneClip other) {
    final r = rect.intersect(other.rect);
    if (r == null) return null;
    // If both clips are rounded the exact intersection is not a rounded rect;
    // keep the tighter rounded corner set as a conservative approximation.
    final c = hasRoundedCorners ? corners : other.corners;
    return SceneClip(rect: r, corners: normalizeClipCorners(c, r.width, r.height));
  }

  @override
  bool operator ==(Object other) =>
      other is SceneClip &&
      rect == other.rect &&
      _listEq(corners, other.corners);

  @override
  int get hashCode => Object.hash(rect, Object.hashAll(corners));

  @override
  String toString() => 'SceneClip($rect, corners=$corners)';
}

class _SceneClipBase {
  final SceneClip clip;

  const _SceneClipBase(this.clip);
}

// SceneBox instances are immutable and their clip metadata rarely changes, so
// normalized clip corners/rect can be memoized by box identity. The Expando
// keeps the cache weak (entries are collected with their boxes) and avoids
// repeated list allocations in the per-frame paint/hit-layer paths.
final Expando<_SceneClipBase> _sceneClipBaseCache =
    Expando<_SceneClipBase>('sceneClipForBox');

/// Parses the optional clip metadata of [box], optionally translating the
/// clip rectangle by [dx]/[dy] (used when an outer scroll container moves the
/// clipping ancestor). Returns null when the box has no ancestor clip.
SceneClip? sceneClipForBox(SceneBox box, {double dx = 0.0, double dy = 0.0}) {
  final raw = box.clip;
  if (raw == null || raw.length < 4) return null;
  var base = _sceneClipBaseCache[box];
  if (base == null) {
    final w = raw[2];
    final h = raw[3];
    base = _SceneClipBase(
      SceneClip(
        rect: SceneRect(raw[0], raw[1], w, h),
        corners: normalizeClipCorners(box.clipCorners, w, h),
      ),
    );
    _sceneClipBaseCache[box] = base;
  }
  if (dx == 0.0 && dy == 0.0) return base.clip;
  return SceneClip(
    rect: base.clip.rect.translate(dx, dy),
    corners: base.clip.corners,
  );
}

/// A 2D translation without a Flutter dependency.
class SceneOffset {
  final double dx;
  final double dy;

  const SceneOffset(this.dx, this.dy);
  static const SceneOffset zero = SceneOffset(0.0, 0.0);

  SceneOffset operator +(SceneOffset other) =>
      SceneOffset(dx + other.dx, dy + other.dy);
  SceneOffset operator -(SceneOffset other) =>
      SceneOffset(dx - other.dx, dy - other.dy);
  SceneOffset operator *(double s) => SceneOffset(dx * s, dy * s);

  bool get isZero => dx.abs() <= 1e-6 && dy.abs() <= 1e-6;

  @override
  bool operator ==(Object other) =>
      other is SceneOffset &&
      (dx - other.dx).abs() <= 1e-6 &&
      (dy - other.dy).abs() <= 1e-6;

  @override
  int get hashCode => Object.hash((dx * 1e4).round(), (dy * 1e4).round());

  @override
  String toString() => 'SceneOffset($dx, $dy)';
}

/// Paint-time transform for one scene box: scroll translation applied to the
/// box drawing, and the translation applied to its effective clip rectangle.
class SceneBoxPaintTransform {
  final double translateX;
  final double translateY;
  final double clipTranslateX;
  final double clipTranslateY;

  const SceneBoxPaintTransform({
    this.translateX = 0.0,
    this.translateY = 0.0,
    this.clipTranslateX = 0.0,
    this.clipTranslateY = 0.0,
  });

  static const SceneBoxPaintTransform identity = SceneBoxPaintTransform();

  bool get isIdentity =>
      translateX.abs() <= 1e-6 &&
      translateY.abs() <= 1e-6 &&
      clipTranslateX.abs() <= 1e-6 &&
      clipTranslateY.abs() <= 1e-6;

  @override
  bool operator ==(Object other) =>
      other is SceneBoxPaintTransform &&
      (translateX - other.translateX).abs() <= 1e-6 &&
      (translateY - other.translateY).abs() <= 1e-6 &&
      (clipTranslateX - other.clipTranslateX).abs() <= 1e-6 &&
      (clipTranslateY - other.clipTranslateY).abs() <= 1e-6;

  @override
  int get hashCode => Object.hash(
        (translateX * 1e4).round(),
        (translateY * 1e4).round(),
        (clipTranslateX * 1e4).round(),
        (clipTranslateY * 1e4).round(),
      );

  @override
  String toString() =>
      'SceneBoxPaintTransform(t=$translateX,$translateY clip=$clipTranslateX,$clipTranslateY)';
}

/// Resolved scroll state for one scrollable container box.
class SceneScrollContainer {
  final int boxId;
  final int domId;

  /// Container viewport rectangle (border box) in page/content coordinates.
  final SceneRect viewport;

  /// Union of the container viewport and descendant box bounds.
  final SceneRect contentBounds;
  final double scrollX;
  final double scrollY;
  final double maxScrollX;
  final double maxScrollY;
  final bool canScrollX;
  final bool canScrollY;

  const SceneScrollContainer({
    required this.boxId,
    required this.domId,
    required this.viewport,
    required this.contentBounds,
    this.scrollX = 0.0,
    this.scrollY = 0.0,
    required this.maxScrollX,
    required this.maxScrollY,
    required this.canScrollX,
    required this.canScrollY,
  });

  /// Stable-ish key used by shell state: DOM id when present, else box id.
  int get key => domId != 0 ? domId : boxId;

  SceneScrollContainer withOffset(double x, double y) {
    final cx = canScrollX ? x.clamp(0.0, maxScrollX).toDouble() : 0.0;
    final cy = canScrollY ? y.clamp(0.0, maxScrollY).toDouble() : 0.0;
    if ((cx - scrollX).abs() <= 1e-6 && (cy - scrollY).abs() <= 1e-6) {
      return this;
    }
    return SceneScrollContainer(
      boxId: boxId,
      domId: domId,
      viewport: viewport,
      contentBounds: contentBounds,
      scrollX: cx,
      scrollY: cy,
      maxScrollX: maxScrollX,
      maxScrollY: maxScrollY,
      canScrollX: canScrollX,
      canScrollY: canScrollY,
    );
  }

  @override
  String toString() =>
      'SceneScrollContainer(box=$boxId dom=$domId viewport=$viewport '
      'scroll=$scrollX,$scrollY max=$maxScrollX,$maxScrollY)';
}

/// Immutable collection of resolved scroll offsets for every scroll container
/// in a scene. Used by the painter/widget layers for clipping + translation,
/// by sticky positioning to resolve `stickyScroll` scrollports, and by the
/// shell's wheel handler via [scrollByKey].
class SceneScrollState {
  final Map<int, SceneScrollContainer> containers;

  const SceneScrollState({this.containers = const {}});

  static const SceneScrollState empty = SceneScrollState();

  bool get isEmpty => containers.isEmpty;

  SceneScrollContainer? containerForBoxId(int boxId) => containers[boxId];

  SceneScrollContainer? containerForKey(int key) {
    for (final c in containers.values) {
      if (c.key == key) return c;
    }
    return containers[key];
  }

  SceneScrollContainer? containerForDomId(int domId) {
    if (domId == 0) return null;
    for (final c in containers.values) {
      if (c.domId == domId) return c;
    }
    return null;
  }

  /// Builds scroll container state from scene metadata, applying optional
  /// [overrides] keyed by container [SceneScrollContainer.key] (DOM id when
  /// nonzero, otherwise box id). Offsets are clamped to content bounds.
  static SceneScrollState fromScene(
    EngineScene scene, {
    Map<int, SceneOffset>? overrides,
  }) {
    final boxes = scene.boxes;
    final scrollBoxes = <SceneBox>[
      for (final b in boxes)
        if (_isScrollContainerBox(b)) b,
    ];
    if (scrollBoxes.isEmpty) return empty;

    final out = <int, SceneScrollContainer>{};
    for (final c in scrollBoxes) {
      final viewport = SceneRect(c.x, c.y, math.max(0.0, c.w),
          math.max(0.0, c.h));
      final ox = c.overflowX.trim().toLowerCase();
      final oy = c.overflowY.trim().toLowerCase();
      var canX = ox == 'scroll' || ox == 'auto';
      var canY = oy == 'scroll' || oy == 'auto';
      if (c.scrollContainer && !canX && !canY) {
        // Synthetic metadata that marks a scroll container without explicit
        // overflow keywords: allow both axes.
        canX = true;
        canY = true;
      }

      var content = viewport;
      for (final b in boxes) {
        if (!_isScrollDescendantCandidate(c, b)) continue;
        final clip = b.clip;
        if (clip == null || clip.length < 4) continue;
        final clipRect = SceneRect(clip[0], clip[1], clip[2], clip[3]);
        if (!viewport.containsRect(clipRect, tolerance: 0.75)) continue;
        // Skip boxes that definitely precede the container in DOM order when
        // both DOM ids are known (Rust assigns parent ids before descendants).
        if (c.domId != 0 && b.domId != 0 && b.domId < c.domId) continue;
        content = content.union(
          SceneRect(b.x, b.y, math.max(0.0, b.w), math.max(0.0, b.h)),
        );
      }
      final maxX = canX
          ? math.max(0.0, content.right - viewport.right)
          : 0.0;
      final maxY = canY
          ? math.max(0.0, content.bottom - viewport.bottom)
          : 0.0;
      final key = c.domId != 0 ? c.domId : c.id;
      final override = overrides?[key] ?? overrides?[c.id];
      final rawX = override?.dx ?? c.scrollX;
      final rawY = override?.dy ?? c.scrollY;
      final sx = canX ? rawX.clamp(0.0, maxX).toDouble() : 0.0;
      final sy = canY ? rawY.clamp(0.0, maxY).toDouble() : 0.0;
      final container = SceneScrollContainer(
        boxId: c.id,
        domId: c.domId,
        viewport: viewport,
        contentBounds: content,
        scrollX: sx,
        scrollY: sy,
        maxScrollX: maxX,
        maxScrollY: maxY,
        canScrollX: canX,
        canScrollY: canY,
      );
      out[c.id] = container;
    }
    return SceneScrollState(containers: Map.unmodifiable(out));
  }

  SceneScrollState _replace(SceneScrollContainer updated) {
    final next = Map<int, SceneScrollContainer>.of(containers);
    next[updated.boxId] = updated;
    return SceneScrollState(containers: Map.unmodifiable(next));
  }

  /// Returns a copy with container [key] set to ([x], [y]), clamped.
  SceneScrollState withContainerOffset(int key, double x, double y) {
    final c = containerForKey(key);
    if (c == null) return this;
    final updated = c.withOffset(x, y);
    if (identical(updated, c)) return this;
    return _replace(updated);
  }

  /// Returns a copy with container [key] scrolled by ([dx], [dy]), clamped.
  SceneScrollState scrollByKey(int key, double dx, double dy) {
    final c = containerForKey(key);
    if (c == null) return this;
    return withContainerOffset(key, c.scrollX + dx, c.scrollY + dy);
  }

  /// Sum of scroll offsets of containers geometrically enclosing [boxId]'s
  /// container viewport. Used to translate nested scrollports.
  SceneOffset ancestorScrollForContainer(int boxId) {
    final c = containers[boxId];
    if (c == null) return SceneOffset.zero;
    var dx = 0.0;
    var dy = 0.0;
    for (final other in containers.values) {
      if (other.boxId == boxId) continue;
      if (!other.viewport.containsRect(c.viewport, tolerance: 0.75)) continue;
      // Equal viewports: use DOM order to pick the outer container.
      if ((other.viewport.left - c.viewport.left).abs() <= 0.75 &&
          (other.viewport.top - c.viewport.top).abs() <= 0.75 &&
          (other.viewport.width - c.viewport.width).abs() <= 0.75 &&
          (other.viewport.height - c.viewport.height).abs() <= 0.75) {
        if (other.domId != 0 && c.domId != 0 && other.domId >= c.domId) {
          continue;
        }
      }
      if (other.domId != 0 && c.domId != 0 && other.domId > c.domId) {
        continue;
      }
      dx += other.scrollX;
      dy += other.scrollY;
    }
    return SceneOffset(dx, dy);
  }

  SceneScrollContainer? _hitTest(
    double x,
    double y, {
    double rootScrollX = 0.0,
    double rootScrollY = 0.0,
  }) {
    SceneScrollContainer? best;
    var bestArea = double.infinity;
    for (final c in containers.values) {
      final anc = ancestorScrollForContainer(c.boxId);
      final left = c.viewport.left - rootScrollX - anc.dx;
      final top = c.viewport.top - rootScrollY - anc.dy;
      if (x < left ||
          x > left + c.viewport.width ||
          y < top ||
          y > top + c.viewport.height) {
        continue;
      }
      final area = c.viewport.width * c.viewport.height;
      if (area < bestArea) {
        bestArea = area;
        best = c;
      }
    }
    return best;
  }

  /// Finds the innermost scroll container whose rendered viewport contains
  /// the viewport-space point ([x], [y]). [rootScrollX]/[rootScrollY] is the
  /// page viewport scroll offset.
  SceneScrollContainer? scrollContainerAtViewportPoint(
    double x,
    double y, {
    double rootScrollX = 0.0,
    double rootScrollY = 0.0,
  }) =>
      _hitTest(x, y, rootScrollX: rootScrollX, rootScrollY: rootScrollY);

  /// Finds the innermost scroll container at a point given in the root page
  /// content coordinate system (i.e. after adding the page scroll offset but
  /// without outer scroll container translations).
  SceneScrollContainer? scrollContainerAtContentPoint(double x, double y) =>
      _hitTest(x, y);

  /// Returns the scroll chain under a viewport-space point, innermost first
  /// and outermost last. Only containers geometrically nested in the previous
  /// chain entry are included, so overlapping sibling scrollers do not both
  /// receive one drag.
  List<SceneScrollContainer> scrollContainerChainAtViewportPoint(
    double x,
    double y, {
    double rootScrollX = 0.0,
    double rootScrollY = 0.0,
  }) {
    final hits = <SceneScrollContainer>[];
    for (final c in containers.values) {
      final anc = ancestorScrollForContainer(c.boxId);
      final left = c.viewport.left - rootScrollX - anc.dx;
      final top = c.viewport.top - rootScrollY - anc.dy;
      if (x < left ||
          x > left + c.viewport.width ||
          y < top ||
          y > top + c.viewport.height) {
        continue;
      }
      hits.add(c);
    }
    hits.sort((a, b) {
      final areaA = a.viewport.width * a.viewport.height;
      final areaB = b.viewport.width * b.viewport.height;
      if ((areaA - areaB).abs() > 1e-6) return areaA.compareTo(areaB);
      final ad = a.domId == 0 ? a.boxId : a.domId;
      final bd = b.domId == 0 ? b.boxId : b.domId;
      if (ad != bd) return bd.compareTo(ad);
      return a.boxId.compareTo(b.boxId);
    });
    final chain = <SceneScrollContainer>[];
    for (final c in hits) {
      if (chain.isEmpty) {
        chain.add(c);
        continue;
      }
      final inner = chain.last;
      final same = (c.viewport.left - inner.viewport.left).abs() <= 0.75 &&
          (c.viewport.top - inner.viewport.top).abs() <= 0.75 &&
          (c.viewport.width - inner.viewport.width).abs() <= 0.75 &&
          (c.viewport.height - inner.viewport.height).abs() <= 0.75;
      final outer = c.viewport.containsRect(inner.viewport, tolerance: 0.75);
      if (!outer && !same) continue;
      if (same) {
        final cd = c.domId == 0 ? c.boxId : c.domId;
        final id = inner.domId == 0 ? inner.boxId : inner.domId;
        if (cd >= id) continue;
      }
      chain.add(c);
    }
    return chain;
  }

  /// Chain variant using root page content coordinates (no root scroll).
  List<SceneScrollContainer> scrollContainerChainAtContentPoint(
    double x,
    double y,
  ) =>
      scrollContainerChainAtViewportPoint(x, y);
}

/// Clamps a scroll offset to `[0, maxScroll]` (or `0` when non-positive).
double clampScrollOffset(double value, double maxScroll) {
  if (!value.isFinite) return 0.0;
  final max = maxScroll.isFinite && maxScroll > 0.0 ? maxScroll : 0.0;
  return value.clamp(0.0, max).toDouble();
}

/// Result of applying a drag/wheel/inertia delta through a scroll chain and
/// the root viewport. Coordinates are scroll-offset deltas: positive `dx`/`dy`
/// increase `scrollLeft`/`scrollTop`.
class SceneScrollDragResult {
  final SceneScrollState state;
  final double rootScrollX;
  final double rootScrollY;
  final double consumedX;
  final double consumedY;
  final double residualX;
  final double residualY;
  final List<int> changedContainerKeys;
  final bool rootChanged;

  const SceneScrollDragResult({
    required this.state,
    required this.rootScrollX,
    required this.rootScrollY,
    required this.consumedX,
    required this.consumedY,
    required this.residualX,
    required this.residualY,
    required this.changedContainerKeys,
    required this.rootChanged,
  });

  bool get changed => changedContainerKeys.isNotEmpty || rootChanged;
}

/// Applies a scroll delta to the innermost scroll container under
/// [pointerX]/[pointerY] (or the explicit [chainKeys]), chaining any leftover
/// to containing scroll containers and finally the root viewport. All offsets
/// are clamped, so overscroll is discarded into [SceneScrollDragResult.residualX]
/// / [residualY] rather than bouncing.
SceneScrollDragResult applySceneScrollDrag({
  required SceneScrollState state,
  required double rootScrollX,
  required double rootScrollY,
  required double rootMaxScrollX,
  required double rootMaxScrollY,
  double pointerX = 0.0,
  double pointerY = 0.0,
  double dx = 0.0,
  double dy = 0.0,
  List<int>? chainKeys,
}) {
  var next = state;
  var remX = dx.isFinite ? dx : 0.0;
  var remY = dy.isFinite ? dy : 0.0;
  var consumedX = 0.0;
  var consumedY = 0.0;
  final changedKeys = <int>[];

  if (remX.abs() > 1e-9 || remY.abs() > 1e-9) {
    final chain = <SceneScrollContainer>[];
    if (chainKeys != null) {
      for (final key in chainKeys) {
        final c = state.containerForKey(key);
        if (c != null) chain.add(c);
      }
    } else {
      chain.addAll(state.scrollContainerChainAtViewportPoint(
        pointerX,
        pointerY,
        rootScrollX: rootScrollX,
        rootScrollY: rootScrollY,
      ));
    }
    for (final original in chain) {
      final c = next.containerForBoxId(original.boxId) ??
          next.containerForKey(original.key);
      if (c == null) continue;
      var nx = c.scrollX;
      var ny = c.scrollY;
      if (remX.abs() > 1e-9 && c.canScrollX) {
        nx = clampScrollOffset(c.scrollX + remX, c.maxScrollX);
        final applied = nx - c.scrollX;
        if (applied.abs() > 1e-9) {
          remX -= applied;
          consumedX += applied;
        }
      }
      if (remY.abs() > 1e-9 && c.canScrollY) {
        ny = clampScrollOffset(c.scrollY + remY, c.maxScrollY);
        final applied = ny - c.scrollY;
        if (applied.abs() > 1e-9) {
          remY -= applied;
          consumedY += applied;
        }
      }
      if ((nx - c.scrollX).abs() > 1e-9 || (ny - c.scrollY).abs() > 1e-9) {
        next = next.withContainerOffset(c.key, nx, ny);
        if (!changedKeys.contains(c.key)) changedKeys.add(c.key);
      }
    }
  }

  final nextRootX = clampScrollOffset(rootScrollX + remX, rootMaxScrollX);
  final nextRootY = clampScrollOffset(rootScrollY + remY, rootMaxScrollY);
  final appliedRootX = nextRootX - rootScrollX;
  final appliedRootY = nextRootY - rootScrollY;
  if (appliedRootX.abs() > 1e-9) {
    consumedX += appliedRootX;
    remX -= appliedRootX;
  }
  if (appliedRootY.abs() > 1e-9) {
    consumedY += appliedRootY;
    remY -= appliedRootY;
  }
  final rootChanged = appliedRootX.abs() > 1e-9 || appliedRootY.abs() > 1e-9;
  return SceneScrollDragResult(
    state: next,
    rootScrollX: nextRootX,
    rootScrollY: nextRootY,
    consumedX: consumedX,
    consumedY: consumedY,
    residualX: remX,
    residualY: remY,
    changedContainerKeys: List<int>.unmodifiable(changedKeys),
    rootChanged: rootChanged,
  );
}

/// One scroll target request emitted by page JavaScript
/// (`scrollTop`/`scrollLeft` setters, `scrollTo`/`scrollBy`, or
/// `scrollIntoView`). `domId == 0` targets the root viewport.
class SceneScrollRequest {
  final int domId;
  final double x;
  final double y;
  /// `smooth` requests animate to the target (CSS `scroll-behavior: smooth`
  /// or `scrollTo({behavior: 'smooth'})`); `auto` jumps immediately.
  final String behavior;

  const SceneScrollRequest({
    required this.domId,
    required this.x,
    required this.y,
    this.behavior = 'auto',
  });

  bool get isSmooth => behavior == 'smooth';

  factory SceneScrollRequest.fromJson(Map<String, dynamic> j) => SceneScrollRequest(
        domId: (j['domId'] as num?)?.toInt() ?? 0,
        x: (j['x'] as num?)?.toDouble() ?? 0.0,
        y: (j['y'] as num?)?.toDouble() ?? 0.0,
        behavior: (j['behavior'] ?? 'auto').toString().toLowerCase() == 'smooth'
            ? 'smooth'
            : 'auto',
      );
}

/// Cubic ease-out used by JS-initiated smooth scrolling.
double smoothScrollEase(double t) {
  final x = t.clamp(0.0, 1.0).toDouble();
  final inv = 1.0 - x;
  return 1.0 - inv * inv * inv;
}

/// Interpolates between [from] and [to] using the smooth-scroll easing.
double smoothScrollOffset(double from, double to, double t) =>
    from + (to - from) * smoothScrollEase(t);

/// Parses the JSON array returned by `engine_js_drain_scroll_requests`.
/// Malformed input is ignored (returns an empty list).
List<SceneScrollRequest> parseSceneScrollRequests(String raw) {
  if (raw.trim().isEmpty) return const [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    final out = <SceneScrollRequest>[];
    for (final item in decoded) {
      if (item is Map) {
        out.add(SceneScrollRequest.fromJson(Map<String, dynamic>.from(item)));
      }
      if (out.length >= 64) break;
    }
    return out;
  } catch (_) {
    return const [];
  }
}

class SceneScrollRequestApplyResult {
  final SceneScrollState state;
  final double rootScrollX;
  final double rootScrollY;
  final bool changed;

  const SceneScrollRequestApplyResult({
    required this.state,
    required this.rootScrollX,
    required this.rootScrollY,
    required this.changed,
  });
}

/// Applies shell-side parsed JS scroll requests to the immutable scroll state
/// and root scroll offsets, clamping every target to its current range.
SceneScrollRequestApplyResult applySceneScrollRequests({
  required SceneScrollState state,
  required double rootScrollX,
  required double rootScrollY,
  required double rootMaxScrollX,
  required double rootMaxScrollY,
  required List<SceneScrollRequest> requests,
}) {
  var nextState = state;
  var nextRootX = rootScrollX;
  var nextRootY = rootScrollY;
  var changed = false;
  for (final req in requests) {
    if (req.domId == 0) {
      final nx = clampScrollOffset(req.x, rootMaxScrollX);
      final ny = clampScrollOffset(req.y, rootMaxScrollY);
      if ((nx - nextRootX).abs() > 1e-6 ||
          (ny - nextRootY).abs() > 1e-6) {
        nextRootX = nx;
        nextRootY = ny;
        changed = true;
      }
      continue;
    }
    final c = nextState.containerForDomId(req.domId) ??
        nextState.containerForKey(req.domId);
    if (c == null) continue;
    final updated = nextState.withContainerOffset(c.key, req.x, req.y);
    if (!identical(updated, nextState)) {
      nextState = updated;
      changed = true;
    }
  }
  return SceneScrollRequestApplyResult(
    state: nextState,
    rootScrollX: nextRootX,
    rootScrollY: nextRootY,
    changed: changed,
  );
}

/// Builds the JSON-serializable payload pushed from the Flutter shell to
/// `engine_apply_scroll_offsets`:
/// `{x, y, elements: {<domId>: {x, y, scrollWidth, scrollHeight,
/// clientWidth, clientHeight}}}`.
Map<String, dynamic> buildScrollOffsetPayload(
  SceneScrollState state, {
  double rootX = 0.0,
  double rootY = 0.0,
  double? rootScrollWidth,
  double? rootScrollHeight,
  double? clientWidth,
  double? clientHeight,
}) {
  final elements = <String, dynamic>{};
  for (final c in state.containers.values) {
    if (c.domId == 0) continue;
    final sw = math.max(
      c.viewport.width,
      c.contentBounds.right - c.viewport.left,
    );
    final sh = math.max(
      c.viewport.height,
      c.contentBounds.bottom - c.viewport.top,
    );
    elements['${c.domId}'] = <String, dynamic>{
      'x': c.scrollX,
      'y': c.scrollY,
      'scrollWidth': sw.isFinite ? sw : c.viewport.width,
      'scrollHeight': sh.isFinite ? sh : c.viewport.height,
      'clientWidth': c.viewport.width,
      'clientHeight': c.viewport.height,
    };
  }
  return <String, dynamic>{
    'x': rootX.isFinite ? rootX : 0.0,
    'y': rootY.isFinite ? rootY : 0.0,
    'elements': elements,
    if (rootScrollWidth != null && rootScrollWidth.isFinite)
      'scrollWidth': rootScrollWidth,
    if (rootScrollHeight != null && rootScrollHeight.isFinite)
      'scrollHeight': rootScrollHeight,
    if (clientWidth != null && clientWidth.isFinite) 'clientWidth': clientWidth,
    if (clientHeight != null && clientHeight.isFinite)
      'clientHeight': clientHeight,
  };
}

/// Scrollbar track/thumb geometry in viewport (or container-local) pixels.
class SceneScrollbarMetrics {
  final SceneRect? verticalTrack;
  final SceneRect? verticalThumb;
  final SceneRect? horizontalTrack;
  final SceneRect? horizontalThumb;

  const SceneScrollbarMetrics({
    this.verticalTrack,
    this.verticalThumb,
    this.horizontalTrack,
    this.horizontalThumb,
  });

  bool get hasVertical =>
      verticalTrack != null &&
      verticalThumb != null &&
      verticalThumb!.height > 0.0;
  bool get hasHorizontal =>
      horizontalTrack != null &&
      horizontalThumb != null &&
      horizontalThumb!.width > 0.0;
}

/// Computes overlay scrollbar geometry for a viewport/scroll container.
SceneScrollbarMetrics computeScrollbarMetrics({
  required SceneRect viewport,
  required double scrollX,
  required double scrollY,
  required double maxScrollX,
  required double maxScrollY,
  double thickness = 6.0,
  double margin = 2.0,
  double minThumbExtent = 24.0,
}) {
  if (viewport.width <= 0.0 || viewport.height <= 0.0) {
    return const SceneScrollbarMetrics();
  }
  final hasV = maxScrollY > 0.5;
  final hasH = maxScrollX > 0.5;
  final safeThickness = math.max(1.0, thickness);
  final safeMargin = math.max(0.0, margin);

  SceneRect? vTrack;
  SceneRect? vThumb;
  if (hasV) {
    final trackH = math.max(
      0.0,
      viewport.height -
          safeMargin * 2 -
          (hasH ? safeThickness + safeMargin : 0.0),
    );
    final trackLeft = viewport.right - safeMargin - safeThickness;
    final track = SceneRect(
      trackLeft,
      viewport.top + safeMargin,
      safeThickness,
      trackH,
    );
    if (trackH > 0.0) {
      final contentH = viewport.height + maxScrollY;
      var thumbH = trackH * (viewport.height / contentH);
      thumbH = thumbH.clamp(
        math.min(minThumbExtent, trackH),
        trackH,
      ).toDouble();
      final progress =
          maxScrollY <= 0.0 ? 0.0 : (scrollY / maxScrollY).clamp(0.0, 1.0);
      vTrack = track;
      vThumb = SceneRect(
        track.left,
        track.top + (trackH - thumbH) * progress.toDouble(),
        track.width,
        thumbH,
      );
    }
  }

  SceneRect? hTrack;
  SceneRect? hThumb;
  if (hasH) {
    final trackW = math.max(
      0.0,
      viewport.width -
          safeMargin * 2 -
          (hasV ? safeThickness + safeMargin : 0.0),
    );
    final trackTop = viewport.bottom - safeMargin - safeThickness;
    final track = SceneRect(
      viewport.left + safeMargin,
      trackTop,
      trackW,
      safeThickness,
    );
    if (trackW > 0.0) {
      final contentW = viewport.width + maxScrollX;
      var thumbW = trackW * (viewport.width / contentW);
      thumbW = thumbW.clamp(
        math.min(minThumbExtent, trackW),
        trackW,
      ).toDouble();
      final progress =
          maxScrollX <= 0.0 ? 0.0 : (scrollX / maxScrollX).clamp(0.0, 1.0);
      hTrack = track;
      hThumb = SceneRect(
        track.left + (trackW - thumbW) * progress.toDouble(),
        track.top,
        thumbW,
        track.height,
      );
    }
  }

  return SceneScrollbarMetrics(
    verticalTrack: vTrack,
    verticalThumb: vThumb,
    horizontalTrack: hTrack,
    horizontalThumb: hThumb,
  );
}

/// One pointer sample used to derive fling velocity.
class SceneDragSample {
  final double timeMs;
  final double x;
  final double y;

  const SceneDragSample(this.timeMs, this.x, this.y);
}

/// Estimated pointer velocity in pixels/second from recent [samples], using
/// the earliest sample within [maxAgeMs] of the latest sample.
SceneOffset computeScrollVelocity(
  List<SceneDragSample> samples, {
  double maxAgeMs = 120.0,
}) {
  if (samples.length < 2) return SceneOffset.zero;
  final last = samples.last;
  SceneDragSample? anchor;
  for (final s in samples) {
    if (last.timeMs - s.timeMs <= maxAgeMs) {
      anchor = s;
      break;
    }
  }
  if (anchor == null) return SceneOffset.zero;
  final dtMs = last.timeMs - anchor.timeMs;
  if (!(dtMs > 0.5) || !dtMs.isFinite) return SceneOffset.zero;
  final vx = (last.x - anchor.x) / (dtMs / 1000.0);
  final vy = (last.y - anchor.y) / (dtMs / 1000.0);
  if (!vx.isFinite || !vy.isFinite) return SceneOffset.zero;
  return SceneOffset(vx, vy);
}

/// Deterministic exponential-friction fling/inertia integrator.
class ScrollInertiaTracker {
  double velocityX;
  double velocityY;
  final double friction;
  final double minVelocity;
  final double maxDurationSeconds;
  double _elapsedSeconds = 0.0;
  bool _active = false;

  ScrollInertiaTracker({
    this.friction = 5.0,
    this.minVelocity = 30.0,
    this.maxDurationSeconds = 2.0,
  })  : assert(friction > 0.0),
        assert(minVelocity >= 0.0),
        assert(maxDurationSeconds > 0.0),
        velocityX = 0.0,
        velocityY = 0.0;

  bool get isActive => _active;

  void stop() {
    _active = false;
    velocityX = 0.0;
    velocityY = 0.0;
    _elapsedSeconds = 0.0;
  }

  /// Starts inertia if the initial speed exceeds [minVelocity].
  bool start(double vx, double vy) {
    final sx = vx.isFinite ? vx : 0.0;
    final sy = vy.isFinite ? vy : 0.0;
    final speed = math.sqrt(sx * sx + sy * sy);
    if (speed <= minVelocity) {
      stop();
      return false;
    }
    velocityX = sx;
    velocityY = sy;
    _elapsedSeconds = 0.0;
    _active = true;
    return true;
  }

  /// Advances inertia by [dtSeconds] and returns the displacement for this
  /// tick. When the velocity decays below [minVelocity] or the maximum
  /// duration elapses, the returned step is still applied and [isActive]
  /// becomes false.
  ScrollInertiaStep advance(double dtSeconds) {
    if (!_active || !dtSeconds.isFinite || dtSeconds <= 0.0) {
      return ScrollInertiaStep(0.0, 0.0, _active);
    }
    final dt = math.min(dtSeconds, 0.1);
    _elapsedSeconds += dt;
    final decay = math.exp(-friction * dt);
    final factor = (1.0 - decay) / friction;
    final dx = velocityX * factor;
    final dy = velocityY * factor;
    velocityX *= decay;
    velocityY *= decay;
    final speed = math.sqrt(velocityX * velocityX + velocityY * velocityY);
    if (speed < minVelocity || _elapsedSeconds >= maxDurationSeconds) {
      _active = false;
      velocityX = 0.0;
      velocityY = 0.0;
    }
    return ScrollInertiaStep(dx, dy, _active);
  }
}

class ScrollInertiaStep {
  final double dx;
  final double dy;
  final bool active;

  const ScrollInertiaStep(this.dx, this.dy, this.active);
}

/// Computes per-box draw/clip translations produced by scroll container
/// offsets. Descendant detection uses the effective clip metadata emitted by
/// Rust (a descendant's `clip` is contained in its scrollport viewport), with
/// DOM id ordering as an additional guard when available.
Map<int, SceneBoxPaintTransform> scrollTransformsForScene(
  EngineScene scene,
  SceneScrollState scrollState,
) {
  if (scrollState.isEmpty) return const {};
  final containers = scrollState.containers.values.toList(growable: false);
  final out = <int, SceneBoxPaintTransform>{};
  for (final b in scene.boxes) {
    if (b.fixed) continue;
    if (b.id == 0) continue;
    final rawClip = b.clip;
    if (rawClip == null || rawClip.length < 4) continue;
    final clipRect = SceneRect(rawClip[0], rawClip[1], rawClip[2], rawClip[3]);
    var drawDx = 0.0;
    var drawDy = 0.0;
    var clipDx = 0.0;
    var clipDy = 0.0;
    for (final c in containers) {
      if (c.boxId == b.id) continue;
      if (c.domId != 0 && b.domId != 0 && b.domId < c.domId) continue;
      if (!c.viewport.containsRect(clipRect, tolerance: 0.75)) continue;
      drawDx -= c.scrollX;
      drawDy -= c.scrollY;
      // A container whose viewport strictly contains the effective clip is
      // above the clipping ancestor, so its content translation also moves the
      // clip rectangle. A container equal to the clip defines the scrollport
      // itself and only translates the content.
      final same = (c.viewport.left - clipRect.left).abs() <= 0.75 &&
          (c.viewport.top - clipRect.top).abs() <= 0.75 &&
          (c.viewport.width - clipRect.width).abs() <= 0.75 &&
          (c.viewport.height - clipRect.height).abs() <= 0.75;
      if (!same) {
        clipDx -= c.scrollX;
        clipDy -= c.scrollY;
      }
    }
    if (drawDx.abs() > 1e-6 ||
        drawDy.abs() > 1e-6 ||
        clipDx.abs() > 1e-6 ||
        clipDy.abs() > 1e-6) {
      out[b.id] = SceneBoxPaintTransform(
        translateX: drawDx,
        translateY: drawDy,
        clipTranslateX: clipDx,
        clipTranslateY: clipDy,
      );
    }
  }
  return out;
}

/// Result of sticky positioning for a box, expressed as an offset added to
/// the box's original box coordinates so it can be painted in a viewport
/// overlay layer.
class StickyShift {
  final double dx;
  final double dy;

  const StickyShift(this.dx, this.dy);
  static const StickyShift zero = StickyShift(0.0, 0.0);

  @override
  bool operator ==(Object other) =>
      other is StickyShift &&
      (dx - other.dx).abs() <= 1e-6 &&
      (dy - other.dy).abs() <= 1e-6;

  @override
  int get hashCode => Object.hash((dx * 1e4).round(), (dy * 1e4).round());

  @override
  String toString() => 'StickyShift($dx, $dy)';
}

double _clampWithRange(double value, double min, double max) {
  if (max < min) return min;
  return value.clamp(min, max).toDouble();
}

/// Computes the viewport-overlay shift for a sticky box.
///
/// Supports the root viewport (`stickyScroll == 0`) as well as sticky boxes
/// inside a scroll container (`stickyScroll` matching scroll container DOM id)
/// using its [SceneScrollState]. Travel is clamped to `stickyCB` when present
/// and constrained by the `top`/`bottom`/`left`/`right` sticky insets.
StickyShift computeStickyShift(
  SceneBox b, {
  required double viewportWidth,
  required double viewportHeight,
  double scrollX = 0.0,
  double scrollY = 0.0,
  SceneScrollState? scrollState,
}) {
  final hasLegacyInsets = !b.stickyTopSet && !b.stickyBottomSet;
  final topActive = b.stickyTopSet || b.stickyTop > 1e-4 ||
      (hasLegacyInsets && b.stickyTop == 0 && b.stickyBottom == 0);
  final bottomActive = b.stickyBottomSet || b.stickyBottom > 1e-4;
  final leftActive = b.stickyLeft.abs() > 1e-4;
  final rightActive = b.stickyRight.abs() > 1e-4;

  SceneScrollContainer? container;
  if (b.stickyScroll != 0 && scrollState != null) {
    container = scrollState.containerForDomId(b.stickyScroll) ??
        scrollState.containerForKey(b.stickyScroll);
  }

  if (container != null) {
    final anc = scrollState?.ancestorScrollForContainer(container.boxId) ??
        SceneOffset.zero;
    final spLeft = container.viewport.left - scrollX - anc.dx;
    final spTop = container.viewport.top - scrollY - anc.dy;
    final spRight = spLeft + container.viewport.width;
    final spBottom = spTop + container.viewport.height;

    final extraRootX = scrollX + anc.dx + container.scrollX;
    final extraRootY = scrollY + anc.dy + container.scrollY;
    var desiredX = b.x - extraRootX;
    var desiredY = b.y - extraRootY;

    if (leftActive) desiredX = math.max(desiredX, spLeft + b.stickyLeft);
    if (rightActive) {
      desiredX = math.min(desiredX, spRight - b.stickyRight - b.w);
    }
    if (topActive) desiredY = math.max(desiredY, spTop + b.stickyTop);
    if (bottomActive) {
      desiredY = math.min(desiredY, spBottom - b.stickyBottom - b.h);
    }

    final cb = b.stickyCB;
    if (cb != null && cb.length >= 4) {
      final cbLeft = cb[0] - extraRootX;
      final cbTop = cb[1] - extraRootY;
      final cbRight = cbLeft + cb[2];
      final cbBottom = cbTop + cb[3];
      desiredX = _clampWithRange(desiredX, cbLeft, cbRight - b.w);
      desiredY = _clampWithRange(desiredY, cbTop, cbBottom - b.h);
    }
    return StickyShift(desiredX - b.x, desiredY - b.y);
  }

  // Root viewport sticky (also fallback when stickyScroll id is unknown).
  final spLeft = 0.0;
  final spTop = 0.0;
  final spRight = viewportWidth;
  final spBottom = viewportHeight;
  var desiredX = b.x - scrollX;
  var desiredY = b.y - scrollY;
  if (leftActive) desiredX = math.max(desiredX, spLeft + b.stickyLeft);
  if (rightActive) {
    desiredX = math.min(desiredX, spRight - b.stickyRight - b.w);
  }
  if (topActive) desiredY = math.max(desiredY, spTop + b.stickyTop);
  if (bottomActive) {
    desiredY = math.min(desiredY, spBottom - b.stickyBottom - b.h);
  }
  final cb = b.stickyCB;
  if (cb != null && cb.length >= 4) {
    final cbLeft = cb[0] - scrollX;
    final cbTop = cb[1] - scrollY;
    final cbRight = cbLeft + cb[2];
    final cbBottom = cbTop + cb[3];
    desiredX = _clampWithRange(desiredX, cbLeft, cbRight - b.w);
    desiredY = _clampWithRange(desiredY, cbTop, cbBottom - b.h);
  }
  return StickyShift(desiredX - b.x, desiredY - b.y);
}

/// Builds paint transforms for the sticky overlay layer, including sticky
/// positioning shifts and the clip translation of each box's scrollport into
/// viewport coordinates.
Map<int, SceneBoxPaintTransform> stickyScrollTransformsForScene({
  EngineScene? scene,
  required List<SceneBox> boxes,
  required double viewportWidth,
  required double viewportHeight,
  double scrollX = 0.0,
  double scrollY = 0.0,
  SceneScrollState? scrollState,
}) {
  final out = <int, SceneBoxPaintTransform>{};
  for (final b in boxes) {
    final shift = computeStickyShift(
      b,
      viewportWidth: viewportWidth,
      viewportHeight: viewportHeight,
      scrollX: scrollX,
      scrollY: scrollY,
      scrollState: scrollState,
    );
    var clipDx = 0.0;
    var clipDy = 0.0;
    if (b.clip != null && b.stickyScroll != 0 && scrollState != null) {
      final container = scrollState.containerForDomId(b.stickyScroll) ??
          scrollState.containerForKey(b.stickyScroll);
      if (container != null) {
        final anc =
            scrollState.ancestorScrollForContainer(container.boxId);
        clipDx = -(scrollX + anc.dx);
        clipDy = -(scrollY + anc.dy);
      }
    }
    if (shift.dx.abs() > 1e-6 ||
        shift.dy.abs() > 1e-6 ||
        clipDx.abs() > 1e-6 ||
        clipDy.abs() > 1e-6) {
      out[b.id] = SceneBoxPaintTransform(
        translateX: shift.dx,
        translateY: shift.dy,
        clipTranslateX: clipDx,
        clipTranslateY: clipDy,
      );
    }
  }
  return out;
}

/// Stable, compact string representation of a paint transform used as part of
/// layer cache keys. Returns `'0'` for identity/missing transforms.
String sceneBoxPaintTransformKey(SceneBoxPaintTransform? t) {
  if (t == null || t.isIdentity) return '0';
  int r(double v) => (v * 1e5).round();
  return '${r(t.translateX)},${r(t.translateY)},'
      '${r(t.clipTranslateX)},${r(t.clipTranslateY)}';
}

/// Memoizes sticky overlay transforms across scroll ticks.
///
/// Sticky painters are rebuilt whenever the scroll offset changes, but the
/// transform math is skipped when the inputs are unchanged (e.g. nested scene
/// rebuilds, same scroll offset, or a sticky layer whose boxes did not move).
class SceneStickyTransformMemo {
  List<SceneBox>? _boxes;
  SceneScrollState? _scrollState;
  double _viewportWidth = double.nan;
  double _viewportHeight = double.nan;
  double _scrollX = double.nan;
  double _scrollY = double.nan;
  Map<int, SceneBoxPaintTransform> _last = const {};

  Map<int, SceneBoxPaintTransform> transformsFor({
    required List<SceneBox> boxes,
    required double viewportWidth,
    required double viewportHeight,
    double scrollX = 0.0,
    double scrollY = 0.0,
    SceneScrollState? scrollState,
    CompositorMetrics? metrics,
  }) {
    if (identical(_boxes, boxes) &&
        identical(_scrollState, scrollState) &&
        (viewportWidth - _viewportWidth).abs() <= 1e-6 &&
        (viewportHeight - _viewportHeight).abs() <= 1e-6 &&
        (scrollX - _scrollX).abs() <= 1e-6 &&
        (scrollY - _scrollY).abs() <= 1e-6) {
      (metrics ?? compositorMetrics).stickyTransformReuses++;
      return _last;
    }
    _last = stickyScrollTransformsForScene(
      boxes: boxes,
      viewportWidth: viewportWidth,
      viewportHeight: viewportHeight,
      scrollX: scrollX,
      scrollY: scrollY,
      scrollState: scrollState,
    );
    _boxes = boxes;
    _scrollState = scrollState;
    _viewportWidth = viewportWidth;
    _viewportHeight = viewportHeight;
    _scrollX = scrollX;
    _scrollY = scrollY;
    return _last;
  }

  void clear() {
    _boxes = null;
    _scrollState = null;
    _last = const {};
    _viewportWidth = double.nan;
    _viewportHeight = double.nan;
    _scrollX = double.nan;
    _scrollY = double.nan;
  }
}

bool _isScrollContainerBox(SceneBox b) {
  final ox = b.overflowX.trim().toLowerCase();
  final oy = b.overflowY.trim().toLowerCase();
  return b.scrollContainer ||
      ox == 'scroll' ||
      ox == 'auto' ||
      oy == 'scroll' ||
      oy == 'auto' ||
      b.scrollX.abs() > 1e-4 ||
      b.scrollY.abs() > 1e-4;
}

bool _isScrollDescendantCandidate(SceneBox container, SceneBox other) {
  if (other.id == container.id) return false;
  if (other.fixed) return false;
  return true;
}

bool _listEq(List<double> a, List<double> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

class SceneCompositorConfig {
  /// Nominal height of one static raster tile in logical pixels.
  final double tileHeight;

  /// Vertical overlap margin around animated/dynamic boxes so transforms,
  /// shadows and filters are not clipped by the dynamic layer.
  final double dynamicOverflowMargin;

  const SceneCompositorConfig({
    this.tileHeight = 512.0,
    this.dynamicOverflowMargin = 64.0,
  }) : assert(tileHeight > 0);
}

/// A planned layer with a stable, time-independent cache key.
class SceneLayerPlan {
  final String id;
  final SceneLayerRole role;
  final List<SceneBox> boxes;
  final List<int> boxIds;
  final SceneRect bounds;
  final bool cacheable;
  final String cacheKey;

  const SceneLayerPlan({
    required this.id,
    required this.role,
    required this.boxes,
    required this.boxIds,
    required this.bounds,
    required this.cacheable,
    required this.cacheKey,
  });

  bool get isEmpty => boxes.isEmpty;
}

/// A horizontal slice of the static flow layer. Its painter can be wrapped in
/// a `RepaintBoundary` so Flutter rasterizes the tile once and reuses the GPU
/// layer while only the dynamic layer is repainted.
class SceneTilePlan {
  final int index;
  final SceneRect rect;
  final List<SceneBox> boxes;
  final List<int> boxIds;
  final String layerId;
  final String cacheKey;

  const SceneTilePlan({
    required this.index,
    required this.rect,
    required this.boxes,
    required this.boxIds,
    required this.layerId,
    required this.cacheKey,
  });

  bool get hasContent => boxes.isNotEmpty;
}

/// Immutable result of planning one scene state.
class ScenePlan {
  final int sceneRevision;
  final double sceneWidth;
  final double sceneHeight;
  final String background;
  final int fontEpoch;
  final int bgImageEpoch;
  final double pixelRatio;
  final double tileHeight;
  final int? highlightBoxId;

  final List<SceneLayerPlan> layers;
  final List<SceneTilePlan> tiles;

  final List<SceneBox> flowBoxes;
  final List<SceneBox> staticFlowBoxes;
  final List<SceneBox> dynamicFlowBoxes;
  final List<SceneBox> interactiveFlowBoxes;
  final List<SceneBox> fixedBoxes;
  final List<SceneBox> fixedStaticBoxes;
  final List<SceneBox> fixedDynamicBoxes;
  final List<SceneBox> interactiveFixedBoxes;
  final List<SceneBox> stickyBoxes;

  final String _sceneKey;
  final String _staticCacheKey;
  final String _dynamicCacheKey;
  final String _interactiveCacheKey;
  final String _fixedStaticCacheKey;
  final String _fixedDynamicCacheKey;
  final String _stickyCacheKey;
  final String _overlayCacheKey;

  const ScenePlan({
    required this.sceneRevision,
    required this.sceneWidth,
    required this.sceneHeight,
    required this.background,
    required this.fontEpoch,
    required this.bgImageEpoch,
    required this.pixelRatio,
    required this.tileHeight,
    required this.highlightBoxId,
    required this.layers,
    required this.tiles,
    required this.flowBoxes,
    required this.staticFlowBoxes,
    required this.dynamicFlowBoxes,
    required this.interactiveFlowBoxes,
    required this.fixedBoxes,
    required this.fixedStaticBoxes,
    required this.fixedDynamicBoxes,
    required this.interactiveFixedBoxes,
    required this.stickyBoxes,
    required String sceneKey,
    required String staticCacheKey,
    required String dynamicCacheKey,
    required String interactiveCacheKey,
    required String fixedStaticCacheKey,
    required String fixedDynamicCacheKey,
    required String stickyCacheKey,
    required String overlayCacheKey,
  })  : _sceneKey = sceneKey,
        _staticCacheKey = staticCacheKey,
        _dynamicCacheKey = dynamicCacheKey,
        _interactiveCacheKey = interactiveCacheKey,
        _fixedStaticCacheKey = fixedStaticCacheKey,
        _fixedDynamicCacheKey = fixedDynamicCacheKey,
        _stickyCacheKey = stickyCacheKey,
        _overlayCacheKey = overlayCacheKey;

  /// Whole-scene identity key (revision + geometry + asset revisions + DPR).
  String get sceneKey => _sceneKey;

  /// Cache keys for each logical layer. Time never appears in any of these.
  String get staticCacheKey => _staticCacheKey;
  String get dynamicCacheKey => _dynamicCacheKey;
  String get interactiveCacheKey => _interactiveCacheKey;
  String get fixedStaticCacheKey => _fixedStaticCacheKey;
  String get fixedDynamicCacheKey => _fixedDynamicCacheKey;
  String get stickyCacheKey => _stickyCacheKey;
  String get overlayCacheKey => _overlayCacheKey;

  String get cacheKey => _sceneKey;

  SceneLayerPlan? layerFor(SceneLayerRole role) {
    for (final l in layers) {
      if (l.role == role) return l;
    }
    return null;
  }

  bool get hasDynamicFlow => dynamicFlowBoxes.isNotEmpty;
}

/// Result of comparing two plans (and optionally two animation timestamps).
class SceneDamage {
  final bool fullRepaint;
  final bool staticDirty;
  final bool dynamicDirty;
  final bool interactiveDirty;
  final bool fixedStaticDirty;
  final bool fixedDynamicDirty;
  final bool stickyDirty;
  final bool overlayDirty;
  final List<SceneTilePlan> dirtyTiles;
  final List<SceneTilePlan> reusedTiles;
  final List<SceneRect> dirtyRects;

  const SceneDamage({
    required this.fullRepaint,
    required this.staticDirty,
    required this.dynamicDirty,
    required this.interactiveDirty,
    required this.fixedStaticDirty,
    required this.fixedDynamicDirty,
    required this.stickyDirty,
    required this.overlayDirty,
    required this.dirtyTiles,
    required this.reusedTiles,
    required this.dirtyRects,
  });

  bool get hasDamage =>
      fullRepaint ||
      staticDirty ||
      dynamicDirty ||
      interactiveDirty ||
      fixedStaticDirty ||
      fixedDynamicDirty ||
      stickyDirty ||
      overlayDirty ||
      dirtyTiles.isNotEmpty;

  bool get staticReusable => !fullRepaint && !staticDirty && dirtyTiles.isEmpty;
}

class SceneCompositor {
  final SceneCompositorConfig config;

  const SceneCompositor({this.config = const SceneCompositorConfig()});

  /// Plans layers and static tiles for [scene].
  ///
  /// [resolvedBoxes] carries transition-resolved overrides (position, opacity,
  /// transform, colours). Any box whose presentation differs from the scene's
  /// base box is placed on the dynamic layer instead of static tiles.
  /// [previousPlan] lets incremental transition frames reuse the previous
  /// static tile list when the static cache key is unchanged.
  ScenePlan plan(
    EngineScene scene, {
    List<SceneBox>? resolvedBoxes,
    int fontEpoch = 0,
    int bgImageEpoch = 0,
    double pixelRatio = 1.0,
    int? highlightBoxId,
    ScenePlan? previousPlan,
  }) {
    final boxes = resolvedBoxes ?? scene.boxes;
    final originalById = <int, SceneBox>{
      for (final b in scene.boxes) b.id: b,
    };

    final flow = <SceneBox>[];
    final staticFlow = <SceneBox>[];
    final dynamicFlow = <SceneBox>[];
    final interactiveFlow = <SceneBox>[];
    final fixed = <SceneBox>[];
    final fixedStatic = <SceneBox>[];
    final fixedDynamic = <SceneBox>[];
    final interactiveFixed = <SceneBox>[];
    final sticky = <SceneBox>[];

    for (final b in boxes) {
      if (b.fixed) {
        fixed.add(b);
        final dynamic = _isDynamic(b, originalById[b.id]);
        if (_isInteractiveKind(b.kind)) interactiveFixed.add(b);
        if (dynamic) {
          fixedDynamic.add(b);
        } else {
          fixedStatic.add(b);
        }
        continue;
      }
      if (b.sticky) {
        sticky.add(b);
        continue;
      }
      flow.add(b);
      if (_isInteractiveKind(b.kind)) interactiveFlow.add(b);
      if (_isDynamic(b, originalById[b.id])) {
        dynamicFlow.add(b);
      } else if (_isPaintableKind(b.kind)) {
        staticFlow.add(b);
      }
    }

    final scrollContainers = [
      for (final b in scene.boxes)
        if (_isScrollContainerBox(b)) b,
    ];
    final staticBounds = _boundsOf(staticFlow);
    final dynamicBounds =
        _dynamicBoundsOf(dynamicFlow, scene, scrollContainers: scrollContainers);
    final fixedStaticBounds = _boundsOf(fixedStatic);
    final fixedDynamicBounds = _boundsOf(fixedDynamic);
    final stickyBounds = _boundsOf(sticky);

    final staticKey = _layerKey(
      'static-flow',
      scene,
      staticFlow,
      fontEpoch,
      bgImageEpoch,
      pixelRatio,
    );
    final dynamicKey = _layerKey(
      'dynamic-flow',
      scene,
      dynamicFlow,
      fontEpoch,
      bgImageEpoch,
      pixelRatio,
    );
    final interactiveKey = _layerKey(
      'interactive-flow',
      scene,
      interactiveFlow,
      fontEpoch,
      bgImageEpoch,
      pixelRatio,
    );
    final fixedStaticKey = _layerKey(
      'fixed-static',
      scene,
      fixedStatic,
      fontEpoch,
      bgImageEpoch,
      pixelRatio,
    );
    final fixedDynamicKey = _layerKey(
      'fixed-dynamic',
      scene,
      fixedDynamic,
      fontEpoch,
      bgImageEpoch,
      pixelRatio,
    );
    final stickyKey = _layerKey(
      'sticky',
      scene,
      sticky,
      fontEpoch,
      bgImageEpoch,
      pixelRatio,
    );
    final overlayBoxes = <SceneBox>[
      if (highlightBoxId != null)
        ...boxes.where((b) => b.id == highlightBoxId),
    ];
    final overlayKey = stableHash(
      'overlay|rev=${scene.revision}|id=$highlightBoxId|'
      '${overlayBoxes.map(_boxFingerprint).join(';')}',
    );

    final tiles = previousPlan != null &&
            previousPlan.tileHeight == config.tileHeight &&
            previousPlan.staticCacheKey == staticKey &&
            previousPlan.sceneRevision == scene.revision &&
            previousPlan.sceneWidth == scene.width &&
            previousPlan.sceneHeight == scene.height &&
            previousPlan.pixelRatio == pixelRatio &&
            previousPlan.fontEpoch == fontEpoch &&
            previousPlan.bgImageEpoch == bgImageEpoch
        ? previousPlan.tiles
        : _buildTiles(
            scene: scene,
            boxes: staticFlow,
            containers: scrollContainers,
            fontEpoch: fontEpoch,
            bgImageEpoch: bgImageEpoch,
            pixelRatio: pixelRatio,
          );

    final layers = <SceneLayerPlan>[
      SceneLayerPlan(
        id: 'static-flow',
        role: SceneLayerRole.staticFlow,
        boxes: staticFlow,
        boxIds: [for (final b in staticFlow) b.id],
        bounds: staticBounds,
        cacheable: true,
        cacheKey: staticKey,
      ),
      SceneLayerPlan(
        id: 'dynamic-flow',
        role: SceneLayerRole.dynamicFlow,
        boxes: dynamicFlow,
        boxIds: [for (final b in dynamicFlow) b.id],
        bounds: dynamicBounds,
        cacheable: dynamicFlow.isEmpty,
        cacheKey: dynamicKey,
      ),
      SceneLayerPlan(
        id: 'interactive-flow',
        role: SceneLayerRole.interactiveFlow,
        boxes: interactiveFlow,
        boxIds: [for (final b in interactiveFlow) b.id],
        bounds: _boundsOf(interactiveFlow),
        cacheable: interactiveFlow.every(
            (b) => !_isDynamic(b, originalById[b.id])),
        cacheKey: interactiveKey,
      ),
      SceneLayerPlan(
        id: 'fixed-static',
        role: SceneLayerRole.fixedStatic,
        boxes: fixedStatic,
        boxIds: [for (final b in fixedStatic) b.id],
        bounds: fixedStaticBounds,
        cacheable: true,
        cacheKey: fixedStaticKey,
      ),
      SceneLayerPlan(
        id: 'fixed-dynamic',
        role: SceneLayerRole.fixedDynamic,
        boxes: fixedDynamic,
        boxIds: [for (final b in fixedDynamic) b.id],
        bounds: fixedDynamicBounds,
        cacheable: fixedDynamic.isEmpty,
        cacheKey: fixedDynamicKey,
      ),
      SceneLayerPlan(
        id: 'interactive-fixed',
        role: SceneLayerRole.interactiveFixed,
        boxes: interactiveFixed,
        boxIds: [for (final b in interactiveFixed) b.id],
        bounds: _boundsOf(interactiveFixed),
        cacheable: true,
        cacheKey: _layerKey(
          'interactive-fixed',
          scene,
          interactiveFixed,
          fontEpoch,
          bgImageEpoch,
          pixelRatio,
        ),
      ),
      SceneLayerPlan(
        id: 'sticky',
        role: SceneLayerRole.sticky,
        boxes: sticky,
        boxIds: [for (final b in sticky) b.id],
        bounds: stickyBounds,
        cacheable: true,
        cacheKey: stickyKey,
      ),
    ];

    final sceneKey = stableHash(
      'scene|rev=${scene.revision}|w=${_n(scene.width)}|'
      'h=${_n(scene.height)}|bg=${scene.background}|font=$fontEpoch|'
      'bgimg=$bgImageEpoch|dpr=${_n(pixelRatio)}|'
      '${boxes.map(_boxFingerprint).join(';')}',
    );

    return ScenePlan(
      sceneRevision: scene.revision,
      sceneWidth: scene.width,
      sceneHeight: scene.height,
      background: scene.background,
      fontEpoch: fontEpoch,
      bgImageEpoch: bgImageEpoch,
      pixelRatio: pixelRatio,
      tileHeight: config.tileHeight,
      highlightBoxId: highlightBoxId,
      layers: layers,
      tiles: tiles,
      flowBoxes: flow,
      staticFlowBoxes: staticFlow,
      dynamicFlowBoxes: dynamicFlow,
      interactiveFlowBoxes: interactiveFlow,
      fixedBoxes: fixed,
      fixedStaticBoxes: fixedStatic,
      fixedDynamicBoxes: fixedDynamic,
      interactiveFixedBoxes: interactiveFixed,
      stickyBoxes: sticky,
      sceneKey: sceneKey,
      staticCacheKey: staticKey,
      dynamicCacheKey: dynamicKey,
      interactiveCacheKey: interactiveKey,
      fixedStaticCacheKey: fixedStaticKey,
      fixedDynamicCacheKey: fixedDynamicKey,
      stickyCacheKey: stickyKey,
      overlayCacheKey: overlayKey,
    );
  }

  /// Initial damage for a freshly mounted scene (everything must be painted).
  SceneDamage initialDamage(ScenePlan plan) {
    return SceneDamage(
      fullRepaint: true,
      staticDirty: plan.staticFlowBoxes.isNotEmpty,
      dynamicDirty: plan.dynamicFlowBoxes.isNotEmpty,
      interactiveDirty: plan.interactiveFlowBoxes.isNotEmpty,
      fixedStaticDirty: plan.fixedStaticBoxes.isNotEmpty,
      fixedDynamicDirty: plan.fixedDynamicBoxes.isNotEmpty,
      stickyDirty: plan.stickyBoxes.isNotEmpty,
      overlayDirty: plan.highlightBoxId != null,
      dirtyTiles: [for (final t in plan.tiles) if (t.hasContent) t],
      reusedTiles: const [],
      dirtyRects: [
        for (final t in plan.tiles)
          if (t.hasContent) t.rect,
      ],
    );
  }

  /// Compares [previous] and [current] plans to decide which cached layers and
  /// static tiles can be reused. Animation ticks pass the same plan twice with
  /// a new [nextTimeMs]; only the dynamic layer is marked dirty then.
  SceneDamage diff(
    ScenePlan previous,
    ScenePlan current, {
    double? previousTimeMs,
    double? nextTimeMs,
  }) {
    final timeChanged = previousTimeMs != null &&
        nextTimeMs != null &&
        previousTimeMs != nextTimeMs;
    if (identical(previous, current)) {
      // Common animation/rebuild path: no tile map or fingerprint work needed.
      final dynamicDirty = current.dynamicFlowBoxes.isNotEmpty && timeChanged;
      final fixedDynamicDirty =
          current.fixedDynamicBoxes.isNotEmpty && timeChanged;
      final stickyDirty = current.stickyBoxes.isNotEmpty &&
          timeChanged &&
          current.stickyBoxes.any((b) => b.animation != null);
      return SceneDamage(
        fullRepaint: false,
        staticDirty: false,
        dynamicDirty: dynamicDirty,
        interactiveDirty: false,
        fixedStaticDirty: false,
        fixedDynamicDirty: fixedDynamicDirty,
        stickyDirty: stickyDirty,
        overlayDirty: false,
        dirtyTiles: const [],
        reusedTiles: current.tiles,
        dirtyRects: [
          if (dynamicDirty)
            for (final b in current.dynamicFlowBoxes) _boxBounds(b),
          if (stickyDirty)
            for (final b in current.stickyBoxes) _boxBounds(b),
        ],
      );
    }
    final previousByIndex = <int, SceneTilePlan>{
      for (final t in previous.tiles) t.index: t,
    };
    final dirtyTiles = <SceneTilePlan>[];
    final reusedTiles = <SceneTilePlan>[];
    for (final tile in current.tiles) {
      final old = previousByIndex[tile.index];
      if (old != null &&
          old.cacheKey == tile.cacheKey &&
          old.rect == tile.rect) {
        reusedTiles.add(tile);
      } else {
        dirtyTiles.add(tile);
      }
    }

    final hasStatic = previous.staticFlowBoxes.isNotEmpty ||
        current.staticFlowBoxes.isNotEmpty;
    final hasDynamic = previous.dynamicFlowBoxes.isNotEmpty ||
        current.dynamicFlowBoxes.isNotEmpty;
    final hasInteractive = previous.interactiveFlowBoxes.isNotEmpty ||
        current.interactiveFlowBoxes.isNotEmpty;
    final hasFixedStatic = previous.fixedStaticBoxes.isNotEmpty ||
        current.fixedStaticBoxes.isNotEmpty;
    final hasFixedDynamic = previous.fixedDynamicBoxes.isNotEmpty ||
        current.fixedDynamicBoxes.isNotEmpty;
    final hasSticky = previous.stickyBoxes.isNotEmpty ||
        current.stickyBoxes.isNotEmpty;
    final staticDirty = hasStatic &&
        previous.staticCacheKey != current.staticCacheKey;
    final dynamicDirty = hasDynamic &&
        (previous.dynamicCacheKey != current.dynamicCacheKey || timeChanged);
    final interactiveDirty = hasInteractive &&
        previous.interactiveCacheKey != current.interactiveCacheKey;
    final fixedStaticDirty = hasFixedStatic &&
        previous.fixedStaticCacheKey != current.fixedStaticCacheKey;
    final fixedDynamicDirty = hasFixedDynamic &&
        (previous.fixedDynamicCacheKey != current.fixedDynamicCacheKey ||
            timeChanged);
    final stickyDirty = hasSticky &&
        (previous.stickyCacheKey != current.stickyCacheKey ||
            (timeChanged &&
                (previous.stickyBoxes.any((b) => b.animation != null) ||
                    current.stickyBoxes.any((b) => b.animation != null))));
    final overlayDirty = previous.overlayCacheKey != current.overlayCacheKey;
    final fullRepaint = previous.sceneRevision != current.sceneRevision ||
        previous.sceneWidth != current.sceneWidth ||
        previous.sceneHeight != current.sceneHeight ||
        previous.background != current.background ||
        previous.fontEpoch != current.fontEpoch ||
        previous.bgImageEpoch != current.bgImageEpoch ||
        previous.pixelRatio != current.pixelRatio;

    final dirtyRects = <SceneRect>[
      for (final t in dirtyTiles)
        if (t.hasContent) t.rect,
      if (dynamicDirty)
        for (final b in current.dynamicFlowBoxes) _boxBounds(b),
      if (overlayDirty)
        for (final b in current.flowBoxes)
          if (b.id == current.highlightBoxId) _boxBounds(b),
      if (overlayDirty)
        for (final b in current.fixedBoxes)
          if (b.id == current.highlightBoxId) _boxBounds(b),
      if (stickyDirty)
        for (final b in current.stickyBoxes) _boxBounds(b),
    ];

    return SceneDamage(
      fullRepaint: fullRepaint,
      staticDirty: staticDirty,
      dynamicDirty: dynamicDirty,
      interactiveDirty: interactiveDirty,
      fixedStaticDirty: fixedStaticDirty,
      fixedDynamicDirty: fixedDynamicDirty,
      stickyDirty: stickyDirty,
      overlayDirty: overlayDirty,
      dirtyTiles: dirtyTiles,
      reusedTiles: reusedTiles,
      dirtyRects: dirtyRects,
    );
  }

  /// Returns whether a tile plan can reuse the raster of [previous].
  static bool canReuseTile(SceneTilePlan previous, SceneTilePlan next) =>
      previous.index == next.index &&
      previous.cacheKey == next.cacheKey &&
      previous.rect == next.rect;

  // ---------------------------------------------------------------------
  // Planning helpers
  // ---------------------------------------------------------------------

  List<SceneTilePlan> _buildTiles({
    required EngineScene scene,
    required List<SceneBox> boxes,
    required List<SceneBox> containers,
    required int fontEpoch,
    required int bgImageEpoch,
    required double pixelRatio,
  }) {
    if (config.tileHeight <= 0) return const [];
    var extent = math.max(0.0, scene.height);
    for (final b in boxes) {
      extent = math.max(extent, b.y + b.h);
    }
    if (extent <= 0) return const [];

    final tileH = config.tileHeight;
    final tileCount = (extent / tileH).ceil();
    final tileRects = <SceneRect>[];
    final tileTops = <double>[];
    final tileBottoms = <double>[];
    final tileBoxes = <List<SceneBox>>[];
    for (var i = 0; i < tileCount; i++) {
      final top = i * tileH;
      final bottom = math.min(extent, top + tileH);
      tileTops.add(top);
      tileBottoms.add(bottom);
      tileRects.add(
          SceneRect(0, top, math.max(0.0, scene.width), bottom - top));
      tileBoxes.add(<SceneBox>[]);
    }

    // Place each static box into every tile it can paint into in one pass
    // instead of scanning all boxes per tile. Iterating boxes in scene paint
    // order preserves the per-tile paint order.
    final width = math.max(0.0, scene.width);
    for (final b in boxes) {
      final bounds = _boxBounds(b);
      final scrolledClip = _scrollClipRectForBox(b, containers);
      final touched = <int>{};
      void addRect(SceneRect r) {
        if (!(r.left < width && r.right > 0.0)) return;
        var first = (r.top / tileH).floor();
        var last = (r.bottom / tileH).ceil() - 1;
        if (first < 0) first = 0;
        if (last >= tileCount) last = tileCount - 1;
        for (var i = first; i <= last; i++) {
          if (r.intersects(tileRects[i])) touched.add(i);
        }
      }

      addRect(bounds);
      if (scrolledClip != null) addRect(scrolledClip);
      if (touched.isEmpty) continue;
      final ordered = touched.toList(growable: false)..sort();
      for (final i in ordered) {
        tileBoxes[i].add(b);
      }
    }

    final out = <SceneTilePlan>[];
    for (var i = 0; i < tileCount; i++) {
      final top = tileTops[i];
      final bottom = tileBottoms[i];
      final boxesInTile = tileBoxes[i];
      final keySource = StringBuffer()
        ..write('tile|rev=${scene.revision}|')
        ..write('w=${_n(scene.width)}|h=${_n(scene.height)}|')
        ..write('dpr=${_n(pixelRatio)}|font=$fontEpoch|bgimg=$bgImageEpoch|')
        ..write('i=$i|top=${_n(top)}|bottom=${_n(bottom)}|');
      for (final b in boxesInTile) {
        keySource
          ..write(b.id)
          ..write(':')
          ..write(sceneBoxFingerprint(b))
          ..write(';');
      }
      out.add(SceneTilePlan(
        index: i,
        rect: tileRects[i],
        boxes: boxesInTile,
        boxIds: [for (final b in boxesInTile) b.id],
        layerId: 'static-flow',
        cacheKey: stableHash(keySource.toString()),
      ));
    }
    return out;
  }

  SceneRect _boundsOf(List<SceneBox> boxes) {
    if (boxes.isEmpty) return const SceneRect(0, 0, 0, 0);
    var out = _boxBounds(boxes.first);
    for (var i = 1; i < boxes.length; i++) {
      out = out.union(_boxBounds(boxes[i]));
    }
    return out;
  }

  SceneRect _dynamicBoundsOf(
    List<SceneBox> boxes,
    EngineScene scene, {
    List<SceneBox>? scrollContainers,
  }) {
    if (boxes.isEmpty) return const SceneRect(0, 0, 0, 0);
    final containers = scrollContainers ??
        [
          for (final b in scene.boxes)
            if (_isScrollContainerBox(b)) b,
        ];
    var out = _boxBounds(boxes.first);
    for (var i = 1; i < boxes.length; i++) {
      out = out.union(_boxBounds(boxes[i]));
    }
    for (final b in boxes) {
      final scrolled = _scrollClipRectForBox(b, containers);
      if (scrolled != null) out = out.union(scrolled);
    }
    out = out.inflate(config.dynamicOverflowMargin);
    final left = math.max(0.0, out.left);
    final right =
        scene.width > 0 ? math.min(scene.width, out.right) : out.right;
    return SceneRect(left, out.top, math.max(0.0, right - left), out.height);
  }

  String _layerKey(
    String prefix,
    EngineScene scene,
    List<SceneBox> boxes,
    int fontEpoch,
    int bgImageEpoch,
    double pixelRatio, {
    bool includeSceneRevision = true,
  }) {
    final buf = StringBuffer()
      ..write(prefix)
      ..write('|w=${_n(scene.width)}|h=${_n(scene.height)}|')
      ..write('dpr=${_n(pixelRatio)}|font=$fontEpoch|bgimg=$bgImageEpoch|');
    if (includeSceneRevision) buf.write('rev=${scene.revision}|');
    for (final b in boxes) {
      buf
        ..write(b.id)
        ..write(':')
        ..write(sceneBoxFingerprint(b))
        ..write(';');
    }
    return stableHash(buf.toString());
  }
}

/// Revision/content-keyed [ScenePlan] and [SceneDamage] cache for one page.
///
/// `SceneCompositor` remains a stateless pure planner (const-constructible for
/// tests); the shell keeps one [SceneCompositorCache] per page so unchanged
/// scene snapshots, resolved-box lists produced by transition ticks and
/// repeated rebuilds reuse the previous plan without re-fingerprinting boxes
/// or rebuilding tile plans. Scroll offsets do not enter the plan cache key:
/// scroll is applied by paint transforms and widget layer keys, so scrolling
/// never replans the scene.
class SceneCompositorCache {
  final SceneCompositor compositor;
  final CompositorMetrics metrics;

  SceneCompositorCache({
    SceneCompositor? compositor,
    CompositorMetrics? metrics,
  })  : compositor = compositor ?? const SceneCompositor(),
        metrics = metrics ?? compositorMetrics;

  ScenePlan? _plan;
  EngineScene? _scene;
  List<SceneBox>? _resolved;
  int _fontEpoch = 0;
  int _bgImageEpoch = 0;
  double _pixelRatio = 1.0;
  int? _highlightBoxId;

  ScenePlan? _diffPrevious;
  ScenePlan? _diffCurrent;
  double? _diffPrevTime;
  double? _diffNextTime;
  SceneDamage? _diffResult;

  ScenePlan? get cachedPlan => _plan;

  /// Plans [scene], reusing the cached plan when the scene content, resolved
  /// boxes and cache options are unchanged.
  ScenePlan plan(
    EngineScene scene, {
    List<SceneBox>? resolvedBoxes,
    int fontEpoch = 0,
    int bgImageEpoch = 0,
    double pixelRatio = 1.0,
    int? highlightBoxId,
  }) {
    metrics.planRequests++;
    final resolved = resolvedBoxes ?? scene.boxes;
    final previous = _plan;
    final optionsSame = previous != null &&
        _fontEpoch == fontEpoch &&
        _bgImageEpoch == bgImageEpoch &&
        _pixelRatio == pixelRatio &&
        _highlightBoxId == highlightBoxId;
    final sameScene = previous != null &&
        (identical(_scene, scene) ||
            (_scene != null &&
                _scene!.revision == scene.revision &&
                _scene!.width == scene.width &&
                _scene!.height == scene.height &&
                _scene!.background == scene.background &&
                _boxesEquivalent(_scene!.boxes, scene.boxes)));
    if (optionsSame &&
        sameScene &&
        (_resolved != null && _boxesEquivalent(_resolved!, resolved))) {
      metrics.planCacheHits++;
      return previous;
    }

    final sameSceneObject = previous != null && identical(_scene, scene);
    final next = compositor.plan(
      scene,
      resolvedBoxes: resolvedBoxes,
      fontEpoch: fontEpoch,
      bgImageEpoch: bgImageEpoch,
      pixelRatio: pixelRatio,
      highlightBoxId: highlightBoxId,
      previousPlan: previous,
    );
    metrics.planUpdates++;
    if (previous != null &&
        previous.staticCacheKey == next.staticCacheKey) {
      metrics.staticPlanReuses++;
      if (sameSceneObject &&
          (previous.dynamicCacheKey != next.dynamicCacheKey ||
              previous.fixedDynamicCacheKey != next.fixedDynamicCacheKey ||
              previous.interactiveCacheKey != next.interactiveCacheKey ||
              previous.stickyCacheKey != next.stickyCacheKey)) {
        metrics.incrementalPlanUpdates++;
      }
    }
    _plan = next;
    _scene = scene;
    _resolved = resolved;
    _fontEpoch = fontEpoch;
    _bgImageEpoch = bgImageEpoch;
    _pixelRatio = pixelRatio;
    _highlightBoxId = highlightBoxId;
    return next;
  }

  SceneDamage initialDamage(ScenePlan plan) {
    metrics.diffCalls++;
    final damage = compositor.initialDamage(plan);
    metrics.damageTiles += damage.dirtyTiles.length;
    metrics.reusedTiles += damage.reusedTiles.length;
    _diffPrevious = null;
    _diffCurrent = null;
    _diffResult = null;
    return damage;
  }

  SceneDamage diff(
    ScenePlan previous,
    ScenePlan current, {
    double? previousTimeMs,
    double? nextTimeMs,
  }) {
    metrics.diffCalls++;
    if (identical(_diffPrevious, previous) &&
        identical(_diffCurrent, current) &&
        _diffPrevTime == previousTimeMs &&
        _diffNextTime == nextTimeMs) {
      metrics.diffCacheHits++;
      return _diffResult!;
    }
    final damage = compositor.diff(
      previous,
      current,
      previousTimeMs: previousTimeMs,
      nextTimeMs: nextTimeMs,
    );
    metrics.damageTiles += damage.dirtyTiles.length;
    metrics.reusedTiles += damage.reusedTiles.length;
    _diffPrevious = previous;
    _diffCurrent = current;
    _diffPrevTime = previousTimeMs;
    _diffNextTime = nextTimeMs;
    _diffResult = damage;
    return damage;
  }

  void clear() {
    _plan = null;
    _scene = null;
    _resolved = null;
    _diffPrevious = null;
    _diffCurrent = null;
    _diffResult = null;
  }

  static bool _boxesEquivalent(List<SceneBox> a, List<SceneBox> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (identical(a[i], b[i])) continue;
      if (sceneBoxFingerprint(a[i]) != sceneBoxFingerprint(b[i])) {
        return false;
      }
    }
    return true;
  }
}

// ---------------------------------------------------------------------------
// Box classification / fingerprint helpers
// ---------------------------------------------------------------------------

bool _isInteractiveKind(String kind) {
  switch (kind) {
    case 'input':
    case 'button':
    case 'select':
    case 'frame':
    case 'video':
    case 'image':
      return true;
    default:
      return false;
  }
}

bool _isPaintableKind(String kind) {
  switch (kind) {
    case 'block':
    case 'text':
    case 'svg':
    case 'video':
    case 'image':
    case 'canvas':
      return true;
    case 'input':
    case 'button':
    case 'select':
    case 'frame':
      return false;
    default:
      return true;
  }
}

bool _listDiffers(List<double>? a, List<double>? b) {
  if (identical(a, b)) return false;
  if (a == null || b == null || a.length != b.length) return true;
  for (var i = 0; i < a.length; i++) {
    if ((a[i] - b[i]).abs() > 1e-6) return true;
  }
  return false;
}

bool _isDynamic(SceneBox resolved, SceneBox? original) {
  if (resolved.animation != null) return true;
  if (original == null) return resolved.transition != null;
  if (resolved.animation != null || original.animation != null) return true;
  if ((resolved.x - original.x).abs() > 1e-6 ||
      (resolved.y - original.y).abs() > 1e-6 ||
      (resolved.opacity - original.opacity).abs() > 1e-6 ||
      resolved.bg != original.bg ||
      resolved.color != original.color ||
      _listDiffers(resolved.tf, original.tf)) {
    return true;
  }
  return false;
}

SceneRect _boxBounds(SceneBox b) {
  var left = b.x;
  var top = b.y;
  var right = b.x + b.w;
  var bottom = b.y + b.h;

  final tf = b.tf;
  if (tf != null &&
      tf.length >= 4 &&
      ((tf[0] - 1.0).abs() > 1e-4 ||
          tf[1].abs() > 1e-4 ||
          tf[2].abs() > 1e-4 ||
          (tf[3] - 1.0).abs() > 1e-4)) {
    final a = tf[0], bb = tf[1], c = tf[2], d = tf[3];
    final cx = b.x + b.w / 2.0;
    final cy = b.y + b.h / 2.0;
    double tx(double x, double y) => a * (x - cx) + c * (y - cy) + cx;
    double ty(double x, double y) => bb * (x - cx) + d * (y - cy) + cy;
    final xs = <double>[
      tx(b.x, b.y),
      tx(b.x + b.w, b.y),
      tx(b.x, b.y + b.h),
      tx(b.x + b.w, b.y + b.h),
    ];
    final ys = <double>[
      ty(b.x, b.y),
      ty(b.x + b.w, b.y),
      ty(b.x, b.y + b.h),
      ty(b.x + b.w, b.y + b.h),
    ];
    left = xs.reduce(math.min);
    right = xs.reduce(math.max);
    top = ys.reduce(math.min);
    bottom = ys.reduce(math.max);
  }

  var pad = 1.0;
  if (b.shadow) pad = math.max(pad, 24.0);
  final filter = b.filter?.trim() ?? '';
  if (filter.isNotEmpty && filter.toLowerCase() != 'none') {
    pad = math.max(pad, 48.0);
  }
  final blend = b.blendMode.trim().toLowerCase();
  if (blend.isNotEmpty && blend != 'normal') pad = math.max(pad, 48.0);
  return SceneRect(left - pad, top - pad, (right - left) + pad * 2,
      (bottom - top) + pad * 2);
}

/// When [b] descends from a scroll container (its effective clip is contained
/// in a scroll container viewport), it may paint anywhere inside that clip as
/// its container scrolls, so tile/layer bounds use the clip rectangle.
SceneRect? _scrollClipRectForBox(
  SceneBox b,
  List<SceneBox> scrollContainers,
) {
  if (scrollContainers.isEmpty || b.fixed) return null;
  final raw = b.clip;
  if (raw == null || raw.length < 4) return null;
  final clipRect = SceneRect(raw[0], raw[1], raw[2], raw[3]);
  if (clipRect.isEmpty) return null;
  for (final c in scrollContainers) {
    if (c.id == b.id) continue;
    if (c.domId != 0 && b.domId != 0 && b.domId < c.domId) continue;
    final viewport = SceneRect(c.x, c.y, math.max(0.0, c.w),
        math.max(0.0, c.h));
    if (viewport.containsRect(clipRect, tolerance: 0.75)) {
      return clipRect;
    }
  }
  return null;
}

String _n(double v) {
  if (v == v.roundToDouble()) return v.toInt().toString();
  return v.toStringAsFixed(3);
}

List<double>? _toDoubleList(Object? raw) {
  if (raw is List) {
    return [for (final e in raw) if (e is num) e.toDouble()];
  }
  return null;
}

/// Deterministic FNV-1a 64-bit hash rendered as hex. Used for compact cache
/// keys; collisions are harmless because the underlying plan equality also
/// checks tile geometry.
String stableHash(String input) {
  var hash = 0xcbf29ce484222325;
  const prime = 0x100000001b3;
  for (final code in input.codeUnits) {
    hash ^= code;
    hash = (hash * prime) & 0xFFFFFFFFFFFFFFFF;
  }
  return hash.toRadixString(16).padLeft(16, '0');
}

final Expando<String> _boxFingerprintCache =
    Expando<String>('sceneBoxFingerprint');

/// Returns the cached content/style fingerprint for [b].
///
/// [SceneBox] instances are immutable, so the full field serialization only
/// runs once per box instance. This makes repeated scene planning, tile key
/// generation and widget layer cache keys cheap during scroll/animation.
String sceneBoxFingerprint(SceneBox b) {
  final cached = _boxFingerprintCache[b];
  if (cached != null) return cached;
  final value = _computeBoxFingerprint(b);
  _boxFingerprintCache[b] = value;
  return value;
}

String _boxFingerprint(SceneBox b) => sceneBoxFingerprint(b);

String _computeBoxFingerprint(SceneBox b) {
  final buf = StringBuffer()
    ..write(b.id)
    ..write(',')
    ..write(b.domId)
    ..write(',')
    ..write(b.kind)
    ..write(',')
    ..write(_n(b.x))
    ..write(',')
    ..write(_n(b.y))
    ..write(',')
    ..write(_n(b.w))
    ..write(',')
    ..write(_n(b.h))
    ..write(',')
    ..write(b.text ?? '')
    ..write(',')
    ..write(_n(b.fontSize))
    ..write(',')
    ..write(b.bold ? 1 : 0)
    ..write(',')
    ..write(b.color ?? '')
    ..write(',')
    ..write(b.bg ?? '')
    ..write(',')
    ..write(b.align)
    ..write(',')
    ..write(_n(b.radius))
    ..write(',')
    ..write(_n(b.opacity))
    ..write(',')
    ..write(b.fixed ? 1 : 0)
    ..write(',')
    ..write(b.zIndex)
    ..write(',')
    ..write(b.gradient?.join(',') ?? '')
    ..write(',')
    ..write(b.border ?? '')
    ..write(',')
    ..write(_n(b.borderWidth))
    ..write(',')
    ..write(b.shadow ? 1 : 0)
    ..write(',')
    ..write(b.src ?? '')
    ..write(',')
    ..write(b.srcdoc ?? '')
    ..write(',')
    ..write(b.sandbox ?? '')
    ..write(',')
    ..write(b.alt ?? '')
    ..write(',')
    ..write(b.href ?? '')
    ..write(',')
    ..write(b.nowrap ? 1 : 0)
    ..write(',')
    ..write(b.whiteSpace)
    ..write(',')
    ..write(b.maxLines ?? '')
    ..write(',')
    ..write(b.ellipsis ? 1 : 0)
    ..write(',')
    ..write(b.letterSpacing ?? '')
    ..write(',')
    ..write(b.wordSpacing ?? '')
    ..write(',')
    ..write(b.italic ? 1 : 0)
    ..write(',')
    ..write(b.underline ? 1 : 0)
    ..write(',')
    ..write(b.strike ? 1 : 0)
    ..write(',')
    ..write(b.inputType)
    ..write(',')
    ..write(b.value)
    ..write(',')
    ..write(b.placeholder)
    ..write(',')
    ..write(b.checked ? 1 : 0)
    ..write(',')
    ..write(b.disabled ? 1 : 0)
    ..write(',')
    ..write(b.buttonType)
    ..write(',')
    ..write(b.options.map((o) => '${o.value}:${o.label}').join(','))
    ..write(',')
    ..write(b.viewBox.join(','))
    ..write(',')
    ..write(_toDoubleList(b.tf)?.join(',') ?? '')
    ..write(',')
    ..write(b.sticky ? 1 : 0)
    ..write(',')
    ..write(_n(b.stickyTop))
    ..write(',')
    ..write(_n(b.stickyBottom))
    ..write(',')
    ..write(b.filter ?? '')
    ..write(',')
    ..write(b.clipPath ?? '')
    ..write(',')
    ..write(b.maskImage ?? '')
    ..write(',')
    ..write(b.direction ?? '')
    ..write(',')
    ..write(b.unicodeBidi)
    ..write(',')
    ..write(b.fontFamily ?? '')
    ..write(',')
    ..write(b.bgImage ?? '')
    ..write(',')
    ..write(b.bgSize)
    ..write(',')
    ..write(b.bgPosition)
    ..write(',')
    ..write(b.bgRepeat)
    ..write(',')
    ..write(b.blendMode)
    ..write(',')
    ..write(b.bgBlendMode)
    ..write(',')
    ..write(_toDoubleList(b.radiusCorners)?.join(',') ?? '')
    ..write(',')
    ..write(b.stackingContext ? 1 : 0)
    ..write(',')
    ..write(b.clip?.join(',') ?? '')
    ..write(',')
    ..write(b.clipCorners?.join(',') ?? '')
    ..write(',')
    ..write(b.overflowX)
    ..write(',')
    ..write(b.overflowY)
    ..write(',')
    ..write(b.scrollContainer ? 1 : 0)
    ..write(',')
    ..write(_n(b.scrollX))
    ..write(',')
    ..write(_n(b.scrollY))
    ..write(',')
    ..write(_n(b.stickyLeft))
    ..write(',')
    ..write(_n(b.stickyRight))
    ..write(',')
    ..write(b.stickyTopSet ? 1 : 0)
    ..write(',')
    ..write(b.stickyBottomSet ? 1 : 0)
    ..write(',')
    ..write(b.stickyCB?.join(',') ?? '')
    ..write(',')
    ..write(b.stickyScroll)
    ..write(',')
    ..write(b.stickyOwner);
  if (b.svgShapes.isNotEmpty) {
    buf
      ..write(',')
      ..write(jsonEncode(b.svgShapes));
  }
  if (b.canvasCommands.isNotEmpty) {
    buf
      ..write(',')
      ..write(jsonEncode(b.canvasCommands));
  }
  return buf.toString();
}
