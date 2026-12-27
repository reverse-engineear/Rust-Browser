import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/ui/home_page.dart';
import 'package:rust_browser/ui/scene_compositor.dart';

const Map<String, dynamic> _pulse = {
  'duration': 6000.0,
  'iterations': double.infinity,
  'frames': [
    {'at': 0.0, 'opacity': 1.0},
    {'at': 1.0, 'opacity': 0.8},
  ],
};

SceneBox _box(
  int id, {
  String kind = 'block',
  double x = 0,
  double y = 0,
  double w = 200,
  double h = 32,
  String? text,
  String? bg = '#f6f8fa',
  bool fixed = false,
  bool sticky = false,
  bool stickyTopSet = false,
  double stickyTop = 0,
  Map<String, dynamic>? animation,
  Map<String, dynamic>? transition,
  String? href,
  String? src,
  List<double>? clip,
  bool scrollContainer = false,
  String overflowX = 'visible',
  String overflowY = 'visible',
}) {
  return SceneBox(
    id: id,
    domId: id,
    kind: kind,
    x: x,
    y: y,
    w: w,
    h: h,
    text: text,
    bg: bg,
    fixed: fixed,
    sticky: sticky,
    stickyTopSet: stickyTopSet,
    stickyTop: stickyTop,
    animation: animation,
    transition: transition,
    href: href,
    src: src,
    clip: clip,
    scrollContainer: scrollContainer,
    overflowX: overflowX,
    overflowY: overflowY,
  );
}

/// Deterministic 1000-box mixed scene: static blocks/text, a few animated and
/// fixed boxes, links and images (interactive layer cache exercise).
EngineScene _bigScene({int revision = 1}) {
  final boxes = <SceneBox>[];
  for (var i = 1; i <= 1000; i++) {
    final y = (i - 1) * 40.0;
    if (i % 100 == 0) {
      boxes.add(_box(i, y: y, h: 36, animation: _pulse));
    } else if (i % 50 == 0) {
      boxes.add(_box(i, y: y, h: 36, fixed: true, bg: '#111111'));
    } else if (i % 7 == 0) {
      boxes.add(_box(i,
          kind: 'text',
          y: y,
          h: 28,
          text: 'Row $i — cached text',
          href: i % 14 == 0 ? 'https://example.test/$i' : null));
    } else if (i % 23 == 0) {
      boxes.add(_box(i,
          kind: 'image',
          y: y,
          h: 28,
          src: 'https://example.test/img/$i.png',
          text: null,
          bg: null));
    } else {
      boxes.add(_box(i, y: y, h: 36));
    }
  }
  return EngineScene(
    width: 800,
    height: 41000,
    background: '#ffffff',
    boxes: boxes,
    revision: revision,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('scene plan caching and incremental damage', () {
    test('1000-box unchanged scene/resolved inputs reuse the cached plan', () {
      final metrics = CompositorMetrics();
      final cache = SceneCompositorCache(metrics: metrics);
      final scene = _bigScene();
      final first = cache.plan(scene);
      expect(first.tiles, isNotEmpty);
      expect(first.staticFlowBoxes.length, greaterThan(800));
      expect(first.dynamicFlowBoxes, isNotEmpty);
      expect(metrics.planRequests, 1);
      expect(metrics.planUpdates, 1);
      expect(metrics.planCacheHits, 0);

      final second = cache.plan(scene, resolvedBoxes: scene.boxes);
      expect(identical(second, first), isTrue);
      expect(metrics.planRequests, 2);
      expect(metrics.planUpdates, 1);
      expect(metrics.planCacheHits, 1);

      // A new list with the same immutable box instances is content-equal.
      final third = cache.plan(
        scene,
        resolvedBoxes: List<SceneBox>.of(scene.boxes),
      );
      expect(identical(third, first), isTrue);
      expect(metrics.planCacheHits, 2);
      expect(metrics.planUpdates, 1);

      // A new scene wrapper at the same revision with equal box fingerprints
      // also hits the revision/content keyed cache.
      final equivalentScene = EngineScene(
        width: scene.width,
        height: scene.height,
        background: scene.background,
        boxes: List<SceneBox>.of(scene.boxes),
        revision: scene.revision,
      );
      final fourth = cache.plan(equivalentScene);
      expect(identical(fourth, first), isTrue);
      expect(metrics.planUpdates, 1);
      expect(metrics.planCacheHits, 3);

      final snapshot = metrics.snapshot();
      expect(snapshot['planUpdates'], 1);
      expect(snapshot['planCacheHits'], 3);
      expect(snapshot['planRequests'], 4);
    });

    test('scroll-only nested viewport change does not replan the scene', () {
      final metrics = CompositorMetrics();
      final cache = SceneCompositorCache(metrics: metrics);
      final boxes = <SceneBox>[
        _box(1, x: 0, y: 0, w: 400, h: 60, bg: '#dbeafe'),
        _box(2,
            x: 0,
            y: 80,
            w: 400,
            h: 200,
            scrollContainer: true,
            overflowY: 'auto',
            clip: const [0, 80, 400, 200]),
        for (var i = 0; i < 100; i++)
          _box(10 + i,
              y: 80.0 + i * 30.0,
              h: 24,
              w: 380,
              clip: const [0, 80, 400, 200]),
      ];
      final scene = EngineScene(
        width: 400,
        height: 1200,
        background: '#ffffff',
        boxes: boxes,
        revision: 9,
      );
      final plan = cache.plan(scene);
      final baseScroll = SceneScrollState.fromScene(scene);
      final containerKey = baseScroll.containers.values.first.key;
      final before = scrollTransformsForScene(scene, baseScroll);
      final scrolled = baseScroll.withContainerOffset(containerKey, 0, 75);
      final after = scrollTransformsForScene(scene, scrolled);
      expect(after, isNot(equals(before)));
      expect(after[11]?.translateY, closeTo(-75, 1e-6));

      // Scroll state changes never enter the plan cache key.
      final stillCached = cache.plan(scene, resolvedBoxes: scene.boxes);
      expect(identical(stillCached, plan), isTrue);
      expect(metrics.planUpdates, 1);
      expect(metrics.planCacheHits, 1);

      final damage = cache.diff(plan, plan);
      expect(damage.hasDamage, isFalse);
      expect(damage.staticReusable, isTrue);
      expect(damage.dirtyTiles, isEmpty);
    });

    test('transition frames reuse static tiles and damage only dynamic layer',
        () {
      final metrics = CompositorMetrics();
      final cache = SceneCompositorCache(metrics: metrics);
      final baseBoxes = <SceneBox>[
        for (var i = 1; i <= 100; i++)
          _box(i,
              y: (i - 1) * 50.0,
              h: 40,
              transition: i == 5 ? {'duration': '200ms'} : null),
      ];
      final scene = EngineScene(
        width: 800,
        height: 6000,
        background: '#ffffff',
        boxes: baseBoxes,
        revision: 3,
      );
      final beforeTransition = cache.plan(scene);
      expect(beforeTransition.staticFlowBoxes.length, 100);

      final resolvedA = <SceneBox>[
        for (final b in baseBoxes)
          b.id == 5 ? b.copyWith(x: 30, opacity: 0.5) : b,
      ];
      final frameA = cache.plan(scene, resolvedBoxes: resolvedA);
      expect(frameA.staticCacheKey, isNot(beforeTransition.staticCacheKey));
      expect(frameA.dynamicFlowBoxes.map((b) => b.id), contains(5));
      expect(frameA.staticFlowBoxes.length, 99);

      final resolvedB = <SceneBox>[
        for (final b in baseBoxes)
          b.id == 5 ? b.copyWith(x: 60, opacity: 0.75) : b,
      ];
      final frameB = cache.plan(scene, resolvedBoxes: resolvedB);
      expect(frameB.staticCacheKey, frameA.staticCacheKey);
      expect(frameB.dynamicCacheKey, isNot(frameA.dynamicCacheKey));
      // Static tile plan list is reused without rebuilding.
      expect(identical(frameB.tiles, frameA.tiles), isTrue);
      expect(metrics.staticPlanReuses, 1);
      expect(metrics.incrementalPlanUpdates, 1);

      final damage = cache.diff(
        frameA,
        frameB,
        previousTimeMs: 16,
        nextTimeMs: 32,
      );
      expect(damage.fullRepaint, isFalse);
      expect(damage.staticDirty, isFalse);
      expect(damage.dirtyTiles, isEmpty);
      expect(damage.reusedTiles, hasLength(frameA.tiles.length));
      expect(damage.dynamicDirty, isTrue);
      expect(damage.staticReusable, isTrue);
      expect(metrics.damageTiles, 0);
      expect(metrics.reusedTiles, frameA.tiles.length);
    });

    test('damage diff reports tiles on revision changes and caches repeats', () {
      final metrics = CompositorMetrics();
      final cache = SceneCompositorCache(metrics: metrics);
      final a = cache.plan(_bigScene(revision: 1));
      final initial = cache.initialDamage(a);
      expect(initial.fullRepaint, isTrue);
      expect(initial.dirtyTiles, isNotEmpty);
      expect(metrics.damageTiles, initial.dirtyTiles.length);

      final b = cache.plan(_bigScene(revision: 2));
      final changed = cache.diff(a, b);
      expect(changed.fullRepaint, isTrue);
      expect(changed.staticDirty, isTrue);
      expect(changed.dirtyTiles, isNotEmpty);
      expect(changed.reusedTiles, isEmpty);
      expect(metrics.damageTiles,
          initial.dirtyTiles.length + changed.dirtyTiles.length);

      final beforeCalls = metrics.diffCalls;
      final beforeHits = metrics.diffCacheHits;
      final again = cache.diff(a, b);
      expect(identical(again, changed), isTrue);
      expect(metrics.diffCalls, beforeCalls + 1);
      expect(metrics.diffCacheHits, beforeHits + 1);

      final tick1 = cache.diff(b, b, previousTimeMs: 0, nextTimeMs: 16);
      final tick2 = cache.diff(b, b, previousTimeMs: 0, nextTimeMs: 16);
      expect(identical(tick1, tick2), isTrue);
      expect(tick1.dynamicDirty, isTrue);
      expect(tick1.staticDirty, isFalse);
      expect(tick1.dirtyTiles, isEmpty);
      expect(tick1.fullRepaint, isFalse);
    });

    test('fingerprint, clip and sticky transform memoization', () {
      final box = _box(1, x: 40, y: 50, w: 60, h: 30,
          clip: const [10, 12, 120, 80]);
      final fpA = sceneBoxFingerprint(box);
      final fpB = sceneBoxFingerprint(box);
      expect(identical(fpA, fpB), isTrue);
      expect(fpA, contains('40'));

      final clipA = sceneClipForBox(box);
      final clipB = sceneClipForBox(box);
      expect(identical(clipA, clipB), isTrue);
      expect(clipA!.rect, const SceneRect(10, 12, 120, 80));
      final shifted = sceneClipForBox(box, dx: -5, dy: 7);
      expect(shifted!.rect, const SceneRect(5, 19, 120, 80));
      expect(shifted.corners, clipA.corners);

      final stickyBoxes = <SceneBox>[
        _box(2,
            kind: 'text',
            text: 'Sticky',
            y: 100,
            w: 200,
            h: 30,
            sticky: true,
            stickyTopSet: true,
            stickyTop: 10),
      ];
      final stickyMetrics = CompositorMetrics();
      final memo = SceneStickyTransformMemo();
      final m1 = memo.transformsFor(
        boxes: stickyBoxes,
        viewportWidth: 400,
        viewportHeight: 300,
        scrollY: 150,
        metrics: stickyMetrics,
      );
      expect(m1[2]?.translateY, closeTo(-90, 1e-6));
      final sameInstance = memo.transformsFor(
        boxes: stickyBoxes,
        viewportWidth: 400,
        viewportHeight: 300,
        scrollY: 150,
        metrics: stickyMetrics,
      );
      expect(identical(sameInstance, m1), isTrue);
      expect(stickyMetrics.stickyTransformReuses, 1);
      final m2 = memo.transformsFor(
        boxes: stickyBoxes,
        viewportWidth: 400,
        viewportHeight: 300,
        scrollY: 60,
        metrics: stickyMetrics,
      );
      expect(identical(m2, m1), isFalse);
      expect(m2[2]?.translateY, closeTo(-60, 1e-6));
    });

    test('1000-box cached plan lookups stay inside a generous budget', () {
      final cache = SceneCompositorCache(metrics: CompositorMetrics());
      final scene = _bigScene();
      final sw = Stopwatch()..start();
      final plan = cache.plan(scene);
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(5000),
          reason: 'first 1000-box plan should be fast');

      sw
        ..reset()
        ..start();
      for (var i = 0; i < 100; i++) {
        expect(identical(cache.plan(scene), plan), isTrue);
      }
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(2000),
          reason: '100 cached plan lookups should be near-free');
    });
  });

  group('box layer cache', () {
    test('scroll-only transform changes rebuild only affected box layers', () {
      final metrics = CompositorMetrics();
      final cache = BoxLayerCache(metrics: metrics);
      const count = 1000;
      for (var i = 0; i < count; i++) {
        cache.getOrBuild('scope|box-$i|t=0', () => SizedBox(width: i + 1.0));
      }
      cache.sweep();
      expect(cache.buildCount, count);
      expect(cache.hitCount, 0);
      expect(cache.length, count);
      expect(metrics.boxLayerBuilds, count);

      // Scroll moves two boxes: only those get new transform-qualified keys.
      for (var i = 0; i < count; i++) {
        final t = i == 10 ? '1,0,0,0' : (i == 500 ? '0,-25,0,0' : '0');
        cache.getOrBuild('scope|box-$i|t=$t', () => SizedBox(width: i + 1.0));
      }
      cache.sweep();
      expect(cache.buildCount, count + 2);
      expect(cache.hitCount, count - 2);
      expect(cache.evictionCount, 2);
      expect(cache.length, count);
      expect(metrics.boxLayerBuilds, count + 2);
      expect(metrics.boxLayerCacheHits, count - 2);

      // Same scroll state: all layers hit, nothing rebuilt or evicted.
      for (var i = 0; i < count; i++) {
        final t = i == 10 ? '1,0,0,0' : (i == 500 ? '0,-25,0,0' : '0');
        cache.getOrBuild('scope|box-$i|t=$t', () => SizedBox(width: i + 1.0));
      }
      cache.sweep();
      expect(cache.buildCount, count + 2);
      expect(cache.hitCount, (count - 2) + count);
      expect(cache.evictionCount, 2);
    });
  });

  group('widget scroll benchmark', () {
    testWidgets(
        'pinned sticky overlay scroll reuses layers and avoids repaint',
        (tester) async {
      final boxes = <SceneBox>[
        for (var i = 0; i < 120; i++)
          _box(1000 + i,
              kind: 'text',
              x: 8,
              y: 0,
              w: 360,
              h: 24,
              text: 'Pinned row $i',
              href: i % 2 == 0 ? 'https://example.test/$i' : null,
              sticky: true,
              stickyTopSet: true,
              stickyTop: 0),
      ];
      final scene = EngineScene(
        width: 400,
        height: 4000,
        background: '#ffffff',
        boxes: boxes,
        revision: 4,
      );
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 400,
            height: 300,
            child: Stack(
              children: [
                SingleChildScrollView(
                  controller: controller,
                  child: const SizedBox(height: 4000),
                ),
                StickySceneLayer(
                  scene: scene,
                  boxes: scene.boxes,
                  scrollController: controller,
                  viewportWidth: 400,
                  viewportHeight: 300,
                  baseUrl: 'https://example.test/',
                  onNavigate: (_) {},
                ),
              ],
            ),
          ),
        ),
      ));
      await tester.pump();
      expect(tester.takeException(), isNull);
      final initialSemantics = compositorMetrics.semanticsLayerBuilds;
      final initialBoxBuilds = compositorMetrics.boxLayerBuilds;
      expect(initialBoxBuilds, greaterThan(0));
      expect(initialSemantics, greaterThan(0));

      compositorMetrics.reset();
      final sw = Stopwatch()..start();
      for (var frame = 1; frame <= 40; frame++) {
        controller.jumpTo(frame * 20.0);
        await tester.pump();
      }
      sw.stop();
      expect(tester.takeException(), isNull);
      // Pinned boxes have zero sticky shift at every offset: all positioned
      // overlay widgets should hit the layer cache and the sticky painter
      // should not repaint because its transform map is unchanged.
      expect(compositorMetrics.boxLayerBuilds, 0);
      expect(compositorMetrics.semanticsLayerBuilds, 0);
      expect(compositorMetrics.boxLayerCacheHits, greaterThan(0));
      expect(compositorMetrics.paintCalls, lessThanOrEqualTo(2));
      expect(compositorMetrics.stickyLayerBuilds, 40);
      expect(sw.elapsedMilliseconds, lessThan(6000),
          reason: '40 scroll ticks over 120 pinned overlays');
    });

    testWidgets('moving sticky overlay updates transforms and time notifier',
        (tester) async {
      final boxes = <SceneBox>[
        _box(1,
            kind: 'text',
            text: 'Moving sticky',
            y: 100,
            w: 200,
            h: 30,
            href: 'https://example.test/move',
            sticky: true,
            stickyTopSet: true,
            stickyTop: 10,
            animation: _pulse),
      ];
      final scene = EngineScene(
        width: 300,
        height: 2000,
        background: '#ffffff',
        boxes: boxes,
        revision: 5,
      );
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final time = ValueNotifier<double>(0.0);
      addTearDown(time.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 300,
            height: 200,
            child: Stack(
              children: [
                SingleChildScrollView(
                  controller: controller,
                  child: const SizedBox(height: 2000),
                ),
                StickySceneLayer(
                  scene: scene,
                  boxes: scene.boxes,
                  scrollController: controller,
                  viewportWidth: 300,
                  viewportHeight: 200,
                  baseUrl: 'https://example.test/',
                  onNavigate: (_) {},
                  timeListenable: time,
                ),
              ],
            ),
          ),
        ),
      ));
      await tester.pump();
      ScenePainter painter() {
        final paint = tester.widget<CustomPaint>(
          find
              .descendant(
                of: find.byType(StickySceneLayer),
                matching: find.byType(CustomPaint),
              )
              .first,
        );
        return paint.painter! as ScenePainter;
      }

      expect(painter().transforms?[1]?.translateY ?? 0, closeTo(0, 1e-6));
      controller.jumpTo(150);
      await tester.pump();
      expect(painter().transforms?[1]?.translateY ?? 0, closeTo(-90, 0.01));
      time.value = 123.0;
      await tester.pump();
      expect(painter().timeMs, 123.0);
      expect(tester.takeException(), isNull);
    });
  });
}
