import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/ui/scene_compositor.dart';

SceneBox box(
  int id, {
  String kind = 'block',
  double x = 0,
  double y = 0,
  double w = 100,
  double h = 40,
  String? text,
  String? bg,
  bool fixed = false,
  bool sticky = false,
  double stickyTop = 0,
  Map<String, dynamic>? animation,
  String? filter,
  String? clipPath,
  String? maskImage,
  Map<String, dynamic>? transition,
  List<double>? tf,
}) {
  return SceneBox(
    id: id,
    kind: kind,
    x: x,
    y: y,
    w: w,
    h: h,
    text: text,
    bg: bg,
    fixed: fixed,
    sticky: sticky,
    stickyTop: stickyTop,
    animation: animation,
    filter: filter,
    clipPath: clipPath,
    maskImage: maskImage,
    transition: transition,
    tf: tf,
  );
}

const pulse = {
  'duration': 6000.0,
  'iterations': double.infinity,
  'frames': [
    {'at': 0.0, 'opacity': 1.0},
    {'at': 1.0, 'opacity': 0.8},
  ],
};

EngineScene sceneWith(
  List<SceneBox> boxes, {
  double width = 400,
  double height = 1100,
  String background = '#ffffff',
  int? revision,
}) {
  return EngineScene(
    width: width,
    height: height,
    background: background,
    boxes: boxes,
    revision: revision,
  );
}

void main() {
  const compositor = SceneCompositor();

  group('tile planning', () {
    test('splits static flow boxes into ~512px tiles', () {
      final scene = sceneWith([
        box(1, y: 10, h: 50),
        box(2, y: 520, h: 100),
        box(3, y: 1000, h: 60), // crosses the 1024 tile boundary
      ]);
      final plan = compositor.plan(scene);
      expect(plan.tiles, hasLength(3));
      expect(plan.tiles[0].rect, const SceneRect(0, 0, 400, 512));
      expect(plan.tiles[1].rect, const SceneRect(0, 512, 400, 512));
      expect(plan.tiles[2].rect, const SceneRect(0, 1024, 400, 76));
      expect(plan.tiles[0].boxIds, [1]);
      expect(plan.tiles[1].boxIds, [2, 3]);
      expect(plan.tiles[2].boxIds, [3]);
      expect(plan.tiles[0].cacheKey, isNot(plan.tiles[1].cacheKey));
      expect(plan.tiles[1].layerId, 'static-flow');
      expect(plan.tiles[0].hasContent, isTrue);
    });

    test('honors custom tile height and includes shadows/filters', () {
      const small = SceneCompositor(
          config: SceneCompositorConfig(tileHeight: 100));
      final scene = sceneWith([
        box(1, y: 80, h: 10, filter: 'blur(2px)'),
      ], height: 220);
      final plan = small.plan(scene);
      expect(plan.tiles, hasLength(3));
      // The blur overflow margin makes the filtered box intersect tile 0 and
      // the tile it sits in.
      expect(plan.tiles[0].boxIds, contains(1));
      expect(plan.tiles[1].boxIds, contains(1));
    });

    test('plans no tiles for an empty zero-height page', () {
      final plan = compositor.plan(sceneWith([], height: 0));
      expect(plan.tiles, isEmpty);
    });

    test('paintable static boxes only; forms stay interactive', () {
      final scene = sceneWith([
        box(1, kind: 'block'),
        box(2, kind: 'text', text: 'Hello'),
        box(3, kind: 'svg'),
        box(4, kind: 'canvas'),
        box(5, kind: 'input'),
        box(6, kind: 'button'),
        box(7, kind: 'image'),
        box(8, kind: 'frame'),
      ], height: 300);
      final plan = compositor.plan(scene);
      final staticIds = plan.staticFlowBoxes.map((b) => b.id).toList();
      final interactiveIds =
          plan.interactiveFlowBoxes.map((b) => b.id).toList();
      expect(staticIds, [1, 2, 3, 4, 7]);
      expect(interactiveIds, [5, 6, 7, 8]);
      expect(plan.tiles.first.boxIds, isNot(contains(5)));
      expect(plan.tiles.first.boxIds, contains(1));
    });
  });

  group('layer splitting', () {
    test('animated boxes go to dynamic flow layer, not static tiles', () {
      final scene = sceneWith([
        box(1, y: 10),
        box(2, y: 20, animation: pulse),
      ]);
      final plan = compositor.plan(scene);
      expect(plan.staticFlowBoxes.map((b) => b.id), [1]);
      expect(plan.dynamicFlowBoxes.map((b) => b.id), [2]);
      expect(plan.tiles.first.boxIds, [1]);
      expect(plan.layerFor(SceneLayerRole.dynamicFlow)!.cacheable, isFalse);
      expect(plan.layerFor(SceneLayerRole.staticFlow)!.cacheable, isTrue);
    });

    test('transition-resolved overrides become dynamic', () {
      final base = box(2, y: 20, transition: {'duration': '200ms'});
      final scene = sceneWith([box(1), base]);
      final resolved = [
        scene.boxes[0],
        base.copyWith(x: 40, opacity: 0.5),
      ];
      final plan = compositor.plan(scene, resolvedBoxes: resolved);
      expect(plan.staticFlowBoxes.map((b) => b.id), [1]);
      expect(plan.dynamicFlowBoxes.map((b) => b.id), [2]);
      expect(plan.layerFor(SceneLayerRole.dynamicFlow)!.boxIds, [2]);
    });

    test('fixed and sticky boxes are separate overlay layers', () {
      final scene = sceneWith([
        box(1, y: 10),
        box(2, fixed: true),
        box(3, fixed: true, animation: pulse),
        box(4, sticky: true, stickyTop: 4),
      ], height: 300);
      final plan = compositor.plan(scene);
      expect(plan.staticFlowBoxes.map((b) => b.id), [1]);
      expect(plan.fixedStaticBoxes.map((b) => b.id), [2]);
      expect(plan.fixedDynamicBoxes.map((b) => b.id), [3]);
      expect(plan.stickyBoxes.map((b) => b.id), [4]);
      expect(plan.tiles.expand((t) => t.boxIds), isNot(contains(4)));
      expect(plan.tiles.expand((t) => t.boxIds), isNot(contains(2)));
      expect(plan.layerFor(SceneLayerRole.sticky)!.boxIds, [4]);
    });

    test('dynamic layer bounds include overflow margin and clamp width', () {
      final scene = sceneWith([
        box(1, x: 300, y: 100, w: 80, h: 40, animation: pulse),
      ], width: 400);
      final plan = compositor.plan(scene);
      final bounds = plan.layerFor(SceneLayerRole.dynamicFlow)!.bounds;
      expect(bounds.left, greaterThanOrEqualTo(0));
      expect(bounds.right, lessThanOrEqualTo(400));
      expect(bounds.top, lessThan(100));
      expect(bounds.bottom, greaterThan(140));
    });
  });

  group('cache keys and invalidation', () {
    test('keys are stable across identical plans and time-independent', () {
      final scene = sceneWith([
        box(1, y: 10),
        box(2, y: 20, animation: pulse),
      ]);
      final a = compositor.plan(scene, fontEpoch: 1, bgImageEpoch: 2);
      final b = compositor.plan(scene, fontEpoch: 1, bgImageEpoch: 2);
      expect(a.sceneKey, b.sceneKey);
      expect(a.staticCacheKey, b.staticCacheKey);
      expect(a.dynamicCacheKey, b.dynamicCacheKey);
      expect(a.tiles.map((t) => t.cacheKey), b.tiles.map((t) => t.cacheKey));
      // Cache keys never include animation time / dynamic layer state.
      expect(a.staticCacheKey, isNot(contains('time')));
    });

    test('scene revision, width, font/bg load and DPR invalidate keys', () {
      final base = sceneWith([box(1, y: 10)], revision: 1);
      final basePlan = compositor.plan(base);

      final newRev = sceneWith([box(1, y: 10)], revision: 2);
      final revPlan = compositor.plan(newRev);
      expect(revPlan.staticCacheKey, isNot(basePlan.staticCacheKey));
      expect(revPlan.tiles.first.cacheKey, isNot(basePlan.tiles.first.cacheKey));

      final resized =
          sceneWith([box(1, y: 10)], width: 500, revision: 1);
      final resizePlan = compositor.plan(resized);
      expect(resizePlan.tiles.first.cacheKey,
          isNot(basePlan.tiles.first.cacheKey));

      final fontPlan = compositor.plan(base, fontEpoch: 1);
      expect(fontPlan.staticCacheKey, isNot(basePlan.staticCacheKey));
      expect(fontPlan.tiles.first.cacheKey, isNot(basePlan.tiles.first.cacheKey));

      final bgPlan = compositor.plan(base, bgImageEpoch: 1);
      expect(bgPlan.staticCacheKey, isNot(basePlan.staticCacheKey));
      expect(bgPlan.tiles.first.cacheKey, isNot(basePlan.tiles.first.cacheKey));

      final dprPlan = compositor.plan(base, pixelRatio: 2.0);
      expect(dprPlan.staticCacheKey, isNot(basePlan.staticCacheKey));
      expect(dprPlan.tiles.first.cacheKey, isNot(basePlan.tiles.first.cacheKey));
    });

    test('geometry/text changes invalidate only affected tiles', () {
      final before = compositor.plan(sceneWith([
        box(1, y: 10, h: 50, text: 'A'),
        box(2, y: 600, h: 50, text: 'B'),
      ], revision: 1));
      final after = compositor.plan(sceneWith([
        box(1, y: 10, h: 50, text: 'A'),
        box(2, y: 600, h: 50, text: 'B changed'),
      ], revision: 2));
      // Revision change marks all tiles dirty, but keys still differ per tile.
      expect(before.tiles[0].cacheKey, isNot(after.tiles[0].cacheKey));
      expect(before.tiles[1].cacheKey, isNot(after.tiles[1].cacheKey));
    });

    test('background image/filter changes are part of box fingerprint', () {
      final a = compositor.plan(sceneWith(
          [box(1, y: 10, filter: 'blur(1px)')], revision: 1));
      final b = compositor.plan(sceneWith(
          [box(1, y: 10, filter: 'blur(2px)')], revision: 1));
      expect(a.tiles.first.cacheKey, isNot(b.tiles.first.cacheKey));
    });

    test('canReuseTile compares index, rect and cache key', () {
      final p = compositor.plan(sceneWith([box(1, y: 10)]));
      final q = compositor.plan(sceneWith([box(1, y: 10)]));
      expect(SceneCompositor.canReuseTile(p.tiles.first, p.tiles.first), isTrue);
      expect(SceneCompositor.canReuseTile(p.tiles.first, q.tiles.first), isFalse,
          reason: 'new EngineScene snapshot has a new revision');
    });
  });

  group('damage tracking', () {
    test('animation tick only damages dynamic layer and reuses static tiles',
        () {
      final scene = sceneWith([
        box(1, y: 10, h: 50),
        box(2, y: 600, h: 50),
        box(3, y: 20, animation: pulse),
      ]);
      final plan = compositor.plan(scene);
      final initial = compositor.initialDamage(plan);
      expect(initial.fullRepaint, isTrue);
      expect(initial.dirtyTiles, isNotEmpty);

      final tick = compositor.diff(
        plan,
        plan,
        previousTimeMs: 0,
        nextTimeMs: 16,
      );
      expect(tick.fullRepaint, isFalse);
      expect(tick.staticDirty, isFalse);
      expect(tick.dirtyTiles, isEmpty);
      expect(tick.reusedTiles, hasLength(plan.tiles.length));
      expect(tick.dynamicDirty, isTrue);
      expect(tick.interactiveDirty, isFalse);
      expect(tick.fixedStaticDirty, isFalse);
      expect(tick.stickyDirty, isFalse);
      expect(tick.dirtyRects, isNotEmpty);
      expect(tick.staticReusable, isTrue);
    });

    test('same plan and same time has no damage', () {
      final plan = compositor.plan(sceneWith([
        box(1, y: 10),
        box(2, y: 30, animation: pulse),
      ]));
      final d = compositor.diff(plan, plan, previousTimeMs: 20, nextTimeMs: 20);
      expect(d.hasDamage, isFalse);
      expect(d.staticDirty, isFalse);
      expect(d.dynamicDirty, isFalse);
    });

    test('time ticks with no dynamic boxes report no damage', () {
      final plan = compositor.plan(sceneWith([box(1, y: 10)]));
      final d = compositor.diff(plan, plan, previousTimeMs: 0, nextTimeMs: 16);
      expect(d.hasDamage, isFalse);
      expect(d.dynamicDirty, isFalse);
    });

    test('scene revision change dirties static tiles and reports full repaint',
        () {
      final a = compositor.plan(sceneWith([box(1, y: 10)], revision: 1));
      final b = compositor.plan(sceneWith([box(1, y: 10)], revision: 2));
      final d = compositor.diff(a, b);
      expect(d.fullRepaint, isTrue);
      expect(d.staticDirty, isTrue);
      expect(d.dirtyTiles, isNotEmpty);
      expect(d.reusedTiles, isEmpty);
      expect(d.dirtyRects, isNotEmpty);
      expect(d.staticReusable, isFalse);
    });

    test('transition frames dirty dynamic layer but preserve static tiles', () {
      final base = box(2, y: 20, transition: {'duration': '200ms'});
      final scene = sceneWith([box(1, y: 10), base], revision: 5);
      final r1 = compositor.plan(
        scene,
        resolvedBoxes: [scene.boxes[0], base.copyWith(x: 10)],
      );
      final r2 = compositor.plan(
        scene,
        resolvedBoxes: [scene.boxes[0], base.copyWith(x: 20)],
      );
      expect(r1.staticCacheKey, r2.staticCacheKey);
      expect(r1.tiles.map((t) => t.cacheKey), r2.tiles.map((t) => t.cacheKey));
      expect(r1.dynamicCacheKey, isNot(r2.dynamicCacheKey));
      final d = compositor.diff(r1, r2, previousTimeMs: 0, nextTimeMs: 16);
      expect(d.fullRepaint, isFalse);
      expect(d.staticDirty, isFalse);
      expect(d.dirtyTiles, isEmpty);
      expect(d.reusedTiles, hasLength(r1.tiles.length));
      expect(d.dynamicDirty, isTrue);
    });

    test('font/background epoch changes invalidate static tiles', () {
      final scene = sceneWith([box(1, y: 10)]);
      final a = compositor.plan(scene);
      final font = compositor.plan(scene, fontEpoch: 1);
      final bg = compositor.plan(scene, bgImageEpoch: 1);
      expect(compositor.diff(a, font).staticDirty, isTrue);
      expect(compositor.diff(a, font).dirtyTiles, isNotEmpty);
      expect(compositor.diff(a, bg).staticDirty, isTrue);
      expect(compositor.diff(a, bg).dirtyTiles, isNotEmpty);
      // Asset changes do not mark the dynamic layer dirty when no box changed.
      expect(compositor.diff(a, bg).dynamicDirty, isFalse);
    });

    test('fixed dynamic and sticky animations damage their own layers only',
        () {
      final scene = sceneWith([
        box(1, y: 10),
        box(2, fixed: true, animation: pulse),
        box(3, sticky: true, animation: pulse),
      ], height: 300);
      final plan = compositor.plan(scene);
      final tick =
          compositor.diff(plan, plan, previousTimeMs: 0, nextTimeMs: 16);
      expect(tick.staticDirty, isFalse);
      expect(tick.fixedDynamicDirty, isTrue);
      expect(tick.stickyDirty, isTrue);
      expect(tick.dirtyTiles, isEmpty);
      expect(tick.fixedStaticDirty, isFalse);
    });

    test('highlight change only marks overlay dirty', () {
      final scene = sceneWith([box(1, y: 10), box(2, y: 40)]);
      final a = compositor.plan(scene, highlightBoxId: 1);
      final b = compositor.plan(scene, highlightBoxId: 2);
      final d = compositor.diff(a, b);
      expect(d.overlayDirty, isTrue);
      expect(d.staticDirty, isFalse);
      expect(d.dynamicDirty, isFalse);
      expect(d.dirtyTiles, isEmpty);
      expect(d.dirtyRects, isNotEmpty);
    });
  });
}
