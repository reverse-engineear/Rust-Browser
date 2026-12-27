import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/ui/home_page.dart';
import 'package:rust_browser/ui/scene_compositor.dart';

int _px(Uint8List rgba, int width, int x, int y, int channel) =>
    rgba[(y * width + x) * 4 + channel];

Future<Uint8List> _paint(
  EngineScene scene, {
  List<SceneBox>? boxes,
  Map<int, SceneBoxPaintTransform>? transforms,
  int width = 100,
  int height = 100,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(
    recorder,
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
  );
  final painter = ScenePainter(
    scene,
    boxes: boxes,
    transforms: transforms,
  );
  painter.paint(canvas, Size(width.toDouble(), height.toDouble()));
  final picture = recorder.endRecording();
  final image = picture.toImageSync(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  picture.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SceneBox layout metadata parsing', () {
    test('parses stacking, clipping, scroll and sticky metadata', () {
      const raw = '{"width":300.0,"height":200.0,"background":"#ffffff","boxes":['
          '{"id":1,"domId":7,"x":10.0,"y":20.0,"w":120.0,"h":60.0,'
          '"kind":"block","bg":"#111111","stackingContext":true,'
          '"clip":[4.0,5.0,200.0,100.0],"clipCorners":[4.0,8.0,12.0,16.0],'
          '"overflowX":"auto","overflowY":"scroll","scrollContainer":true,'
          '"scrollX":12.5,"scrollY":34.5,"sticky":true,'
          '"stickyTop":7.0,"stickyBottom":3.0,"stickyLeft":2.0,"stickyRight":5.0,'
          '"stickyTopSet":true,"stickyBottomSet":true,'
          '"stickyCB":[0.0,0.0,300.0,400.0],"stickyScroll":42,"stickyOwner":43}]}';
      final box = EngineScene.fromJsonString(raw).boxes.single;
      expect(box.stackingContext, isTrue);
      expect(box.clip, [4.0, 5.0, 200.0, 100.0]);
      expect(box.clipCorners, [4.0, 8.0, 12.0, 16.0]);
      expect(box.overflowX, 'auto');
      expect(box.overflowY, 'scroll');
      expect(box.scrollContainer, isTrue);
      expect(box.scrollX, 12.5);
      expect(box.scrollY, 34.5);
      expect(box.stickyLeft, 2.0);
      expect(box.stickyRight, 5.0);
      expect(box.stickyTopSet, isTrue);
      expect(box.stickyBottomSet, isTrue);
      expect(box.stickyCB, [0.0, 0.0, 300.0, 400.0]);
      expect(box.stickyScroll, 42);
      expect(box.stickyOwner, 43);
    });

    test('defaults metadata when fields are absent and copyWith preserves it',
        () {
      const raw = '{"width":200.0,"height":80.0,"background":"#ffffff","boxes":['
          '{"id":1,"kind":"block","x":0.0,"y":0.0,"w":100.0,"h":20.0}]}';
      final box = EngineScene.fromJsonString(raw).boxes.single;
      expect(box.stackingContext, isFalse);
      expect(box.clip, isNull);
      expect(box.clipCorners, isNull);
      expect(box.overflowX, 'visible');
      expect(box.overflowY, 'visible');
      expect(box.scrollContainer, isFalse);
      expect(box.scrollX, 0.0);
      expect(box.scrollY, 0.0);
      expect(box.stickyLeft, 0.0);
      expect(box.stickyRight, 0.0);
      expect(box.stickyTopSet, isFalse);
      expect(box.stickyBottomSet, isFalse);
      expect(box.stickyCB, isNull);
      expect(box.stickyScroll, 0);
      expect(box.stickyOwner, 0);

      final rich = SceneBox(
        id: 2,
        domId: 9,
        kind: 'block',
        x: 1,
        y: 2,
        w: 30,
        h: 40,
        stackingContext: true,
        clip: const [1, 2, 3, 4],
        clipCorners: const [5, 6, 7, 8],
        overflowX: 'hidden',
        overflowY: 'auto',
        scrollContainer: true,
        scrollX: 11,
        scrollY: 12,
        sticky: true,
        stickyLeft: 3,
        stickyRight: 4,
        stickyTopSet: true,
        stickyBottomSet: true,
        stickyCB: const [10, 20, 300, 400],
        stickyScroll: 21,
        stickyOwner: 22,
      );
      final copied = rich.copyWith(x: 9, opacity: 0.5);
      expect(copied.x, 9);
      expect(copied.opacity, 0.5);
      expect(copied.stackingContext, isTrue);
      expect(copied.clip, [1, 2, 3, 4]);
      expect(copied.clipCorners, [5, 6, 7, 8]);
      expect(copied.overflowX, 'hidden');
      expect(copied.overflowY, 'auto');
      expect(copied.scrollContainer, isTrue);
      expect(copied.scrollX, 11);
      expect(copied.scrollY, 12);
      expect(copied.stickyLeft, 3);
      expect(copied.stickyRight, 4);
      expect(copied.stickyTopSet, isTrue);
      expect(copied.stickyBottomSet, isTrue);
      expect(copied.stickyCB, [10, 20, 300, 400]);
      expect(copied.stickyScroll, 21);
      expect(copied.stickyOwner, 22);
      final changed = rich.copyWith(scrollX: 2, stickyOwner: 99);
      expect(changed.scrollX, 2);
      expect(changed.stickyOwner, 99);
      expect(changed.clip, [1, 2, 3, 4]);
    });

    test('snake_case fallbacks parse too', () {
      final box = SceneBox.fromJson({
        'id': 1,
        'kind': 'block',
        'x': 0,
        'y': 0,
        'w': 10,
        'h': 10,
        'stacking_context': true,
        'clip_corners': [1, 2, 3, 4],
        'overflow_x': 'clip',
        'scroll_container': true,
        'scroll_x': 5,
        'sticky_cb': [1, 2, 3, 4],
        'sticky_scroll': 9,
        'sticky_owner': 10,
        'sticky_top_set': true,
      });
      expect(box.stackingContext, isTrue);
      expect(box.clipCorners, [1, 2, 3, 4]);
      expect(box.overflowX, 'clip');
      expect(box.scrollContainer, isTrue);
      expect(box.scrollX, 5);
      expect(box.stickyCB, [1, 2, 3, 4]);
      expect(box.stickyScroll, 9);
      expect(box.stickyOwner, 10);
      expect(box.stickyTopSet, isTrue);
    });
  });

  group('clip intersection and rounded corner helpers', () {
    test('SceneRect.intersect and containsRect', () {
      const a = SceneRect(0, 0, 100, 100);
      const b = SceneRect(50, 25, 100, 50);
      expect(a.intersect(b), const SceneRect(50, 25, 50, 50));
      expect(a.intersect(const SceneRect(200, 200, 10, 10)), isNull);
      expect(a.containsRect(const SceneRect(10, 10, 80, 80)), isTrue);
      expect(a.containsRect(b), isFalse);
    });

    test('normalizeClipCorners clamps to half the smaller dimension', () {
      expect(normalizeClipCorners(null, 100, 40), [0, 0, 0, 0]);
      expect(normalizeClipCorners([100, 5, -2, 4], 100, 40),
          [20.0, 5.0, 0.0, 4.0]);
      expect(normalizeClipCorners([1, 2], 100, 40), [1.0, 2.0, 0.0, 0.0]);
    });

    test('sceneClipForBox translates and intersects clips', () {
      final box = SceneBox(
        id: 1,
        kind: 'block',
        x: 0,
        y: 0,
        w: 10,
        h: 10,
        clip: const [10, 20, 100, 80],
        clipCorners: const [5, 6, 7, 8],
      );
      final clip = sceneClipForBox(box, dx: -4, dy: 3)!;
      expect(clip.rect, const SceneRect(6, 23, 100, 80));
      expect(clip.corners, [5, 6, 7, 8]);
      expect(clip.hasRoundedCorners, isTrue);
      final inner = clip.intersect(const SceneClip(
        rect: SceneRect(50, 50, 20, 20),
        corners: [0, 0, 0, 0],
      ))!;
      expect(inner.rect, const SceneRect(50, 50, 20, 20));
      expect(inner.corners, [5, 6, 7, 8]);
      expect(
          clip.intersect(const SceneClip(rect: SceneRect(500, 500, 10, 10))),
          isNull);
      final emptyBox = SceneBox(
        id: 2,
        kind: 'block',
        x: 0,
        y: 0,
        w: 10,
        h: 10,
        clip: const [0, 0, 0, 10],
      );
      expect(sceneClipForBox(emptyBox)!.isEmpty, isTrue);
    });
  });

  group('scroll state and transforms', () {
    EngineScene scrollScene() => EngineScene(
          width: 400,
          height: 600,
          background: '#ffffff',
          boxes: [
            SceneBox(
              id: 1,
              domId: 11,
              kind: 'block',
              x: 10,
              y: 20,
              w: 200,
              h: 100,
              overflowX: 'auto',
              overflowY: 'auto',
              scrollContainer: true,
              bg: '#111111',
            ),
            SceneBox(
              id: 2,
              domId: 12,
              kind: 'block',
              x: 15,
              y: 25,
              w: 300,
              h: 40,
              clip: const [10, 20, 200, 100],
              bg: '#222222',
            ),
            SceneBox(
              id: 3,
              domId: 13,
              kind: 'block',
              x: 15,
              y: 25,
              w: 100,
              h: 300,
              clip: const [10, 20, 200, 100],
              bg: '#333333',
            ),
            SceneBox(
              id: 4,
              domId: 14,
              kind: 'block',
              x: 0,
              y: 0,
              w: 500,
              h: 500,
              bg: '#444444',
            ),
          ],
        );

    test('computes content bounds and clamps offsets per axis', () {
      final scene = scrollScene();
      final state = SceneScrollState.fromScene(scene);
      final c = state.containerForBoxId(1)!;
      expect(c.key, 11);
      expect(c.viewport, const SceneRect(10, 20, 200, 100));
      expect(c.canScrollX, isTrue);
      expect(c.canScrollY, isTrue);
      // Widest child right = 315 -> maxX = 315 - 210 = 105.
      expect(c.maxScrollX, closeTo(105, 0.01));
      // Tallest child bottom = 325 -> maxY = 325 - 120 = 205.
      expect(c.maxScrollY, closeTo(205, 0.01));

      final scrolled = state.scrollByKey(11, 50, 100);
      final c2 = scrolled.containerForKey(11)!;
      expect(c2.scrollX, 50);
      expect(c2.scrollY, 100);

      final clamped = scrolled.scrollByKey(11, 1000, 1000);
      final c3 = clamped.containerForKey(11)!;
      expect(c3.scrollX, closeTo(105, 0.01));
      expect(c3.scrollY, closeTo(205, 0.01));

      final viaOverride = SceneScrollState.fromScene(
        scene,
        overrides: const {11: SceneOffset(-10, 9999)},
      );
      final c4 = viaOverride.containerForKey(11)!;
      expect(c4.scrollX, 0);
      expect(c4.scrollY, closeTo(205, 0.01));
      expect(viaOverride.scrollByKey(999, 10, 10), same(viaOverride));
    });

    test('transforms translate descendants and clip via scrollport', () {
      final scene = scrollScene();
      final state = SceneScrollState.fromScene(scene)
          .scrollByKey(11, 50, 100);
      final transforms = scrollTransformsForScene(scene, state);
      final child = transforms[2]!;
      expect(child.translateX, -50);
      expect(child.translateY, -100);
      // Child clip equals the scrollport: clip stays fixed while content moves.
      expect(child.clipTranslateX, 0);
      expect(child.clipTranslateY, 0);
      // Unclipped unrelated boxes are not translated.
      expect(transforms.containsKey(4), isFalse);
      // Scroll container itself has no ancestor clip and is not shifted.
      expect(transforms.containsKey(1), isFalse);
    });

    test('nested scroll containers translate outer clip and inner content', () {
      final scene = EngineScene(
        width: 400,
        height: 300,
        background: '#ffffff',
        boxes: [
          SceneBox(
            id: 10,
            domId: 20,
            kind: 'block',
            x: 0,
            y: 0,
            w: 400,
            h: 200,
            overflowX: 'auto',
            overflowY: 'auto',
            scrollContainer: true,
          ),
          SceneBox(
            id: 11,
            domId: 21,
            kind: 'block',
            x: 20,
            y: 30,
            w: 200,
            h: 100,
            overflowX: 'auto',
            overflowY: 'auto',
            scrollContainer: true,
            clip: const [0, 0, 400, 200],
          ),
          SceneBox(
            id: 12,
            domId: 22,
            kind: 'block',
            x: 25,
            y: 35,
            w: 100,
            h: 300,
            clip: const [20, 30, 200, 100],
          ),
        ],
      );
      final state = SceneScrollState.fromScene(
        scene,
        overrides: const {
          20: SceneOffset(0, 40),
          21: SceneOffset(0, 70),
        },
      );
      expect(state.containerForBoxId(10)!.scrollY, 40);
      expect(state.containerForBoxId(11)!.scrollY, 70);
      final transforms = scrollTransformsForScene(scene, state);
      final child = transforms[12]!;
      expect(child.translateY, -110);
      // Outer viewport [0,0,400,200] strictly contains the inner clip.
      expect(child.clipTranslateY, -40);
      final inner = transforms[11]!;
      expect(inner.translateY, -40);
      expect(inner.clipTranslateY, 0);
    });

    test('content point hit testing selects innermost scroll container', () {
      final scene = EngineScene(
        width: 400,
        height: 300,
        background: '#ffffff',
        boxes: [
          SceneBox(
            id: 1,
            domId: 10,
            kind: 'block',
            x: 0,
            y: 0,
            w: 400,
            h: 300,
            overflowX: 'auto',
            overflowY: 'auto',
            scrollContainer: true,
          ),
          SceneBox(
            id: 2,
            domId: 11,
            kind: 'block',
            x: 20,
            y: 20,
            w: 100,
            h: 80,
            overflowX: 'auto',
            overflowY: 'auto',
            scrollContainer: true,
            clip: const [0, 0, 400, 300],
          ),
          SceneBox(
            id: 3,
            domId: 12,
            kind: 'block',
            x: 25,
            y: 25,
            w: 50,
            h: 300,
            clip: const [20, 20, 100, 80],
          ),
        ],
      );
      final state = SceneScrollState.fromScene(scene);
      expect(state.scrollContainerAtContentPoint(30, 30)?.boxId, 2);
      expect(state.scrollContainerAtContentPoint(200, 200)?.boxId, 1);
      expect(state.scrollContainerAtContentPoint(500, 500), isNull);
      expect(
        state.scrollContainerAtViewportPoint(30, 50, rootScrollY: 20)?.boxId,
        2,
      );
    });
  });

  group('sticky clamp math', () {
    SceneBox stickyBox({
      double x = 10,
      double y = 100,
      double w = 50,
      double h = 20,
      double top = 10,
      double bottom = 0,
      bool topSet = true,
      bool bottomSet = false,
      double left = 0,
      double right = 0,
      List<double>? cb,
      int stickyScroll = 0,
      List<double>? clip,
    }) =>
        SceneBox(
          id: 1,
          domId: 9,
          kind: 'block',
          x: x,
          y: y,
          w: w,
          h: h,
          sticky: true,
          stickyTop: top,
          stickyBottom: bottom,
          stickyTopSet: topSet,
          stickyBottomSet: bottomSet,
          stickyLeft: left,
          stickyRight: right,
          stickyCB: cb,
          stickyScroll: stickyScroll,
          clip: clip,
        );

    test('clamps root viewport top sticky to inset', () {
      final b = stickyBox();
      expect(
        computeStickyShift(b, viewportWidth: 300, viewportHeight: 200).dy,
        0,
      );
      expect(
        computeStickyShift(b,
            viewportWidth: 300, viewportHeight: 200, scrollY: 50).dy,
        -50,
      );
      // natural y = 100 - 120 = -20, clamped to sticky top 10.
      expect(
        computeStickyShift(b,
            viewportWidth: 300, viewportHeight: 200, scrollY: 120).dy,
        -90,
      );
    });

    test('clamps bottom and containing block bounds', () {
      final bottomBox = stickyBox(
        y: 500,
        top: 0,
        topSet: false,
        bottom: 10,
        bottomSet: true,
      );
      expect(
        computeStickyShift(bottomBox,
                viewportWidth: 300, viewportHeight: 200, scrollY: 100)
            .dy,
        -330,
      );

      final cbBox = stickyBox(h: 30, cb: const [0, 0, 300, 200]);
      // At scrollY=180 the CB viewport is y=-180..20; max top is 20-30=-10.
      expect(
        computeStickyShift(cbBox,
            viewportWidth: 300, viewportHeight: 300, scrollY: 180).dy,
        -110,
      );
    });

    test('supports horizontal sticky left/right', () {
      final leftBox = stickyBox(x: 100, left: 5);
      expect(
        computeStickyShift(leftBox,
            viewportWidth: 300, viewportHeight: 200, scrollX: 130).dx,
        -95,
      );
      final rightBox = stickyBox(x: 400, w: 40, right: 10);
      expect(
        computeStickyShift(rightBox,
            viewportWidth: 300, viewportHeight: 200).dx,
        -150,
      );
    });

    test('uses stickyCB and stickyScroll scrollport inside a scroller', () {
      final scene = EngineScene(
        width: 300,
        height: 500,
        background: '#ffffff',
        boxes: [
          SceneBox(
            id: 1,
            domId: 7,
            kind: 'block',
            x: 10,
            y: 20,
            w: 200,
            h: 100,
            overflowX: 'auto',
            overflowY: 'auto',
            scrollContainer: true,
          ),
          SceneBox(
            id: 2,
            domId: 8,
            kind: 'block',
            x: 15,
            y: 25,
            w: 100,
            h: 300,
            clip: const [10, 20, 200, 100],
          ),
          stickyBox(
            x: 15,
            y: 25,
            w: 100,
            h: 20,
            top: 5,
            cb: const [15, 25, 180, 90],
            stickyScroll: 7,
            clip: const [10, 20, 200, 100],
          ),
        ],
      );
      final state50 = SceneScrollState.fromScene(
        scene,
        overrides: const {7: SceneOffset(0, 50)},
      );
      final b = scene.boxes.last;
      // natural viewport y = 25-50 = -25 -> sticky top 20+5 = 25.
      expect(
        computeStickyShift(b,
                viewportWidth: 300,
                viewportHeight: 300,
                scrollState: state50)
            .dy,
        0,
      );
      final state100 = SceneScrollState.fromScene(
        scene,
        overrides: const {7: SceneOffset(0, 100)},
      );
      // CB viewport bottom = 115-100 = 15 -> max top = 15-20 = -5.
      expect(
        computeStickyShift(b,
                viewportWidth: 300,
                viewportHeight: 300,
                scrollState: state100)
            .dy,
        -30,
      );
      // Root scroll moves the scroller viewport and the sticky box with it.
      final shifted = computeStickyShift(b,
          viewportWidth: 300,
          viewportHeight: 300,
          scrollY: 30,
          scrollState: state50);
      final transforms = stickyScrollTransformsForScene(
        scene: scene,
        boxes: [b],
        viewportWidth: 300,
        viewportHeight: 300,
        scrollY: 30,
        scrollState: state50,
      );
      expect(shifted.dy, -30);
      expect(transforms[b.id]!.translateY, -30);
      expect(transforms[b.id]!.clipTranslateY, -30);
    });

    test('legacy sticky box without inset flags still pins to top 0', () {
      final b = stickyBox(top: 0, topSet: false);
      expect(
        computeStickyShift(b,
            viewportWidth: 300, viewportHeight: 200, scrollY: 40).dy,
        -40,
      );
    });
  });

  group('compositor integration', () {
    test('keeps scroll-clipped boxes in tiles covering their scrollport', () {
      final scene = EngineScene(
        width: 200,
        height: 1600,
        background: '#ffffff',
        boxes: [
          SceneBox(
            id: 1,
            domId: 7,
            kind: 'block',
            x: 0,
            y: 600,
            w: 200,
            h: 100,
            overflowX: 'auto',
            overflowY: 'auto',
            scrollContainer: true,
            bg: '#111111',
          ),
          SceneBox(
            id: 2,
            domId: 8,
            kind: 'block',
            x: 0,
            y: 1400,
            w: 200,
            h: 20,
            clip: const [0, 600, 200, 100],
            bg: '#222222',
          ),
        ],
      );
      const compositor = SceneCompositor();
      final plan = compositor.plan(scene);
      // Tile 1 covers y=512..1024 and intersects the scrollport 600..700.
      final tile1 = plan.tiles.firstWhere((t) => t.index == 1);
      expect(tile1.boxIds, contains(2));
      // Tile 2 covers the original layout bounds too.
      final tile2 = plan.tiles.firstWhere((t) => t.index == 2);
      expect(tile2.boxIds, contains(2));
      // The scroll container itself is drawn in tile 1.
      expect(tile1.boxIds, contains(1));
    });

    test('metadata changes invalidate cache fingerprints', () {
      const compositor = SceneCompositor();
      SceneBox make({List<double>? clip, double scrollY = 0}) => SceneBox(
            id: 1,
            kind: 'block',
            x: 0,
            y: 10,
            w: 100,
            h: 40,
            clip: clip,
            scrollY: scrollY,
          );
      final a = compositor.plan(
        EngineScene(width: 200, height: 200, background: '#fff', boxes: [
          make(clip: const [0, 0, 100, 50]),
        ], revision: 1),
      );
      final b = compositor.plan(
        EngineScene(width: 200, height: 200, background: '#fff', boxes: [
          make(clip: const [0, 0, 100, 30]),
        ], revision: 1),
      );
      final c = compositor.plan(
        EngineScene(width: 200, height: 200, background: '#fff', boxes: [
          make(clip: const [0, 0, 100, 50], scrollY: 8),
        ], revision: 1),
      );
      expect(a.staticCacheKey, isNot(b.staticCacheKey));
      expect(a.staticCacheKey, isNot(c.staticCacheKey));
    });
  });

  group('painter clipping and scroll transforms', () {
    test('clips child painting to ancestor rect and rounded corners', () async {
      final scene = EngineScene(
        width: 100,
        height: 100,
        background: '#ffffff',
        boxes: [
          SceneBox(
            id: 1,
            kind: 'block',
            x: 10,
            y: 10,
            w: 40,
            h: 40,
            bg: '#0000ff',
          ),
          SceneBox(
            id: 2,
            kind: 'block',
            x: 0,
            y: 0,
            w: 100,
            h: 100,
            bg: '#ff0000',
            clip: const [10, 10, 40, 40],
          ),
        ],
      );
      final rgba = await _paint(scene);
      expect(_px(rgba, 100, 5, 5, 0), greaterThan(240));
      expect(_px(rgba, 100, 20, 20, 0), 255);
      expect(_px(rgba, 100, 20, 20, 1), 0);
      expect(_px(rgba, 100, 60, 60, 0), 255);
      expect(_px(rgba, 100, 60, 60, 1), 255);

      final rounded = EngineScene(
        width: 100,
        height: 100,
        background: '#ffffff',
        boxes: [
          SceneBox(
            id: 2,
            kind: 'block',
            x: 0,
            y: 0,
            w: 100,
            h: 100,
            bg: '#ff0000',
            clip: const [10, 10, 40, 40],
            clipCorners: const [20, 20, 20, 20],
          ),
        ],
      );
      final rgbaR = await _paint(rounded);
      // Outside the rounded corner radius near (11,11) remains background.
      expect(_px(rgbaR, 100, 12, 12, 1), 255);
      expect(_px(rgbaR, 100, 12, 12, 0), greaterThan(220));
      // Center is painted red.
      expect(_px(rgbaR, 100, 30, 30, 0), 255);
      expect(_px(rgbaR, 100, 30, 30, 1), 0);
    });

    test('applies scroll paint transform while keeping clip fixed', () async {
      final scene = EngineScene(
        width: 100,
        height: 100,
        background: '#ffffff',
        boxes: [
          SceneBox(
            id: 1,
            kind: 'block',
            x: 10,
            y: 50,
            w: 20,
            h: 20,
            bg: '#ff0000',
            clip: const [0, 0, 100, 100],
          ),
        ],
      );
      final rgba = await _paint(
        scene,
        transforms: const {
          1: SceneBoxPaintTransform(
            translateX: 0,
            translateY: -40,
            clipTranslateX: 0,
            clipTranslateY: 0,
          ),
        },
      );
      expect(_px(rgba, 100, 15, 15, 0), 255);
      expect(_px(rgba, 100, 15, 15, 1), 0);
      expect(_px(rgba, 100, 15, 50, 0), 255);
      expect(_px(rgba, 100, 15, 50, 1), 255);
      // Clip shifted by an outer scroll container moves the visible region.
      final clipped = await _paint(
        scene,
        transforms: const {
          1: SceneBoxPaintTransform(
            translateX: 0,
            translateY: -40,
            clipTranslateX: 0,
            clipTranslateY: -40,
          ),
        },
      );
      // Clip is now y=-40..60, which still contains y=10..30 -> red.
      expect(_px(clipped, 100, 15, 15, 0), 255);
    });
  });

  group('widget smoke tests', () {
    testWidgets('StickySceneLayer recomputes sticky shift on scroll',
        (tester) async {
      final scene = EngineScene(
        width: 300,
        height: 1000,
        background: '#ffffff',
        boxes: [
          SceneBox(
            id: 1,
            domId: 2,
            kind: 'block',
            x: 0,
            y: 100,
            w: 100,
            h: 20,
            bg: '#ff0000',
            sticky: true,
            stickyTop: 10,
            stickyTopSet: true,
          ),
        ],
      );
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 300,
            height: 200,
            child: Stack(
              children: [
                SingleChildScrollView(
                  controller: controller,
                  child: const SizedBox(height: 1000),
                ),
                StickySceneLayer(
                  scene: scene,
                  boxes: scene.boxes,
                  scrollController: controller,
                  viewportWidth: 300,
                  viewportHeight: 200,
                  baseUrl: '',
                  onNavigate: (_) {},
                ),
              ],
            ),
          ),
        ),
      ));
      await tester.pump();
      ScenePainter currentPainter() {
        final paint = tester.widget<CustomPaint>(
          find.descendant(
            of: find.byType(StickySceneLayer),
            matching: find.byType(CustomPaint),
          ),
        );
        return paint.painter! as ScenePainter;
      }

      expect(currentPainter().transforms?[1]?.translateY ?? 0, closeTo(0, 1e-6));
      controller.jumpTo(150);
      await tester.pump();
      // desired viewport y = max(100 - 150, stickyTop 10) = 10 -> shift -90.
      expect(currentPainter().transforms?[1]?.translateY ?? 0,
          closeTo(-90, 0.01));
    });

    testWidgets('positionedSceneBoxLayer clips hit/overlay boxes',
        (tester) async {
      final box = SceneBox(
        id: 1,
        kind: 'block',
        x: 40,
        y: 50,
        w: 20,
        h: 20,
        clip: const [10, 10, 50, 40],
      );
      final layer = positionedSceneBoxLayer(
        box,
        const ColoredBox(color: Color(0xFFFF0000)),
        key: const ValueKey('test-layer'),
        transforms: const {
          1: SceneBoxPaintTransform(
            translateX: 5,
            translateY: -10,
            clipTranslateX: -20,
            clipTranslateY: 0,
          ),
        },
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(width: 100, height: 100, child: Stack(children: [layer])),
        ),
      ));
      final outer =
          tester.widget<Positioned>(find.byKey(const ValueKey('test-layer')));
      // Clip rect [10,10,50,40] translated by clipTranslateX -20 -> x=-10.
      expect(outer.left, -10);
      expect(outer.top, 10);
      expect(outer.width, 50);
      expect(outer.height, 40);
      expect(find.byType(ClipRect), findsOneWidget);
      final inner = tester.widget<Positioned>(
        find.descendant(
          of: find.byType(ClipRect),
          matching: find.byType(Positioned),
        ),
      );
      // Box [40,50] + draw translation (5,-10) relative to clip (-10,10).
      expect(inner.left, 55);
      expect(inner.top, 30);
    });
  });
}
