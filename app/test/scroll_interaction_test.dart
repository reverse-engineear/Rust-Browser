import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/ui/home_page.dart';
import 'package:rust_browser/ui/scene_compositor.dart';

EngineScene _nestedScene({double height = 300}) => EngineScene(
      width: 400,
      height: height,
      background: '#ffffff',
      boxes: [
        // Outer scroll container: viewport 0,0,400,200; child extends to 500.
        SceneBox(
          id: 10,
          domId: 100,
          kind: 'block',
          x: 0,
          y: 0,
          w: 400,
          h: 200,
          overflowX: 'auto',
          overflowY: 'auto',
          scrollContainer: true,
        ),
        // Inner scroll container inside outer: viewport 20,30,200,100.
        SceneBox(
          id: 11,
          domId: 101,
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
        // Inner content bounds: right 120 -> 220, bottom 35 -> 335.
        SceneBox(
          id: 12,
          domId: 102,
          kind: 'block',
          x: 25,
          y: 35,
          w: 195,
          h: 300,
          clip: const [20, 30, 200, 100],
        ),
        // Outer content bounds: right 500, bottom 200 -> maxX 100.
        SceneBox(
          id: 13,
          domId: 103,
          kind: 'block',
          x: 20,
          y: 30,
          w: 480,
          h: 150,
          clip: const [0, 0, 400, 200],
        ),
      ],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('scene scroll chaining and clamping', () {
    test('clamps nested drag then chains leftover to outer and root', () {
      final scene = _nestedScene();
      final base = SceneScrollState.fromScene(scene);
      final inner = base.containerForDomId(101)!;
      final outer = base.containerForDomId(100)!;
      // Inner maxY = 335 - 130 = 205; outer maxX = 500 - 400 = 100.
      expect(inner.maxScrollY, closeTo(205, 0.01));
      expect(outer.maxScrollX, closeTo(100, 0.01));

      // Drag starting inside inner container (pointer 60,60 viewport coords).
      final r1 = applySceneScrollDrag(
        state: base,
        rootScrollX: 0,
        rootScrollY: 0,
        rootMaxScrollX: 0,
        rootMaxScrollY: 500,
        pointerX: 60,
        pointerY: 60,
        dx: 30,
        dy: 150,
      );
      final innerAfter = r1.state.containerForDomId(101)!;
      final outerAfter = r1.state.containerForDomId(100)!;
      expect(innerAfter.scrollY, closeTo(150, 0.01));
      expect(outerAfter.scrollY, closeTo(0, 0.01));
      expect(r1.rootScrollY, closeTo(0, 0.01));
      expect(r1.consumedY, closeTo(150, 0.01));
      expect(r1.consumedX, closeTo(30, 0.01));
      // X is not scrollable on inner (maxX = 220 - 220 = 0), so chains to outer.
      expect(outerAfter.scrollX, closeTo(30, 0.01));

      // Push past inner's max: leftover chains to outer then root.
      final r2 = applySceneScrollDrag(
        state: r1.state,
        rootScrollX: 0,
        rootScrollY: r1.rootScrollY,
        rootMaxScrollX: 0,
        rootMaxScrollY: 500,
        pointerX: 60,
        pointerY: 60,
        dx: 0,
        dy: 120,
      );
      final inner2 = r2.state.containerForDomId(101)!;
      final outer2 = r2.state.containerForDomId(100)!;
      // Inner takes 55 (to 205), outer takes 65 (maxY outer = 335-200=135).
      expect(inner2.scrollY, closeTo(205, 0.01));
      expect(outer2.scrollY, closeTo(65, 0.01));
      expect(r2.rootScrollY, closeTo(0, 0.01));

      final r3 = applySceneScrollDrag(
        state: r2.state,
        rootScrollX: 0,
        rootScrollY: r2.rootScrollY,
        rootMaxScrollX: 0,
        rootMaxScrollY: 500,
        pointerX: 60,
        pointerY: 60,
        dx: 0,
        dy: 300,
      );
      // Inner full, outer takes its remaining 70 (to 135), root gets 230.
      expect(r3.state.containerForDomId(101)!.scrollY, closeTo(205, 0.01));
      expect(r3.state.containerForDomId(100)!.scrollY, closeTo(135, 0.01));
      expect(r3.rootScrollY, closeTo(230, 0.01));

      // Push at top boundary: negative delta chains outward to root.
      final top = applySceneScrollDrag(
        state: base,
        rootScrollX: 0,
        rootScrollY: 20,
        rootMaxScrollX: 0,
        rootMaxScrollY: 500,
        pointerX: 60,
        pointerY: 60,
        dx: 0,
        dy: -90,
      );
      expect(top.state.containerForDomId(101)!.scrollY, 0);
      expect(top.state.containerForDomId(100)!.scrollY, 0);
      expect(top.rootScrollY, 0);
      expect(top.consumedY, closeTo(-20, 0.01));
      expect(top.residualY, closeTo(-70, 0.01));

      // Root clamping discards overscroll (no bounce).
      final over = applySceneScrollDrag(
        state: base,
        rootScrollX: 0,
        rootScrollY: 490,
        rootMaxScrollX: 0,
        rootMaxScrollY: 500,
        dx: 0,
        dy: 80,
      );
      expect(over.rootScrollY, 500);
      expect(over.residualY, closeTo(70, 0.01));
      expect(clampScrollOffset(-5, 100), 0);
      expect(clampScrollOffset(250, 100), 100);
    });

    test('smooth scroll requests parse behavior and ease monotonically', () {
      final parsed = parseSceneScrollRequests(jsonEncode([
        {'domId': 0, 'x': 12, 'y': 400, 'behavior': 'smooth'},
        {'domId': 101, 'x': 0, 'y': 20},
        {'domId': 100, 'x': 1, 'y': 2, 'behavior': 'instant'},
      ]));
      expect(parsed, hasLength(3));
      expect(parsed[0].isSmooth, isTrue);
      expect(parsed[0].behavior, 'smooth');
      expect(parsed[1].isSmooth, isFalse);
      expect(parsed[1].behavior, 'auto');
      expect(parsed[2].behavior, 'auto');

      expect(smoothScrollEase(0), 0);
      expect(smoothScrollEase(1), 1);
      expect(smoothScrollOffset(100, 300, 0), 100);
      expect(smoothScrollOffset(100, 300, 1), 300);
      var prev = -1.0;
      for (var i = 0; i <= 10; i++) {
        final v = smoothScrollOffset(100, 300, i / 10);
        expect(v, greaterThanOrEqualTo(prev));
        prev = v;
      }
      expect(smoothScrollEase(0.5), greaterThan(0.5));
    });

    test('root horizontal offsets clamp and chain to viewport root', () {
      final scene = _nestedScene();
      final base = SceneScrollState.fromScene(scene);
      final parsed = parseSceneScrollRequests(jsonEncode([
        {'domId': 0, 'x': 180, 'y': 900, 'behavior': 'auto'},
      ]));
      final applied = applySceneScrollRequests(
        state: base,
        rootScrollX: 20,
        rootScrollY: 10,
        rootMaxScrollX: 140,
        rootMaxScrollY: 300,
        requests: parsed,
      );
      expect(applied.rootScrollX, 140);
      expect(applied.rootScrollY, 300);
      expect(applied.changed, isTrue);

      final drag = applySceneScrollDrag(
        state: base,
        rootScrollX: 0,
        rootScrollY: 0,
        rootMaxScrollX: 140,
        rootMaxScrollY: 0,
        pointerX: 390,
        pointerY: 250,
        dx: 70,
        dy: 0,
      );
      // Outside all nested containers, horizontal drag scrolls the root.
      expect(drag.rootScrollX, closeTo(70, 0.01));
      expect(drag.consumedX, closeTo(70, 0.01));
      expect(drag.residualX, closeTo(0, 0.01));
    });

    test('explicit chain keys keep scrolling captured nested target', () {
      final scene = _nestedScene();
      final state = SceneScrollState.fromScene(scene);
      final result = applySceneScrollDrag(
        state: state,
        rootScrollX: 0,
        rootScrollY: 0,
        rootMaxScrollX: 0,
        rootMaxScrollY: 1000,
        chainKeys: const [101, 100],
        dx: 0,
        dy: 40,
      );
      expect(result.state.containerForDomId(101)!.scrollY, closeTo(40, 0.01));
      expect(result.state.containerForDomId(100)!.scrollY, 0);
      expect(result.rootScrollY, 0);
    });

    test('content bounds drive scrollHeight/scrollWidth payload and requests',
        () {
      final scene = _nestedScene();
      final base = SceneScrollState.fromScene(scene);
      final parsed = parseSceneScrollRequests(
        jsonEncode([
          {'domId': 0, 'x': 0, 'y': 900},
          {'domId': 101, 'x': 40, 'y': 999},
          {'domId': 9999, 'x': 5, 'y': 5},
        ]),
      );
      expect(parsed, hasLength(3));
      final applied = applySceneScrollRequests(
        state: base,
        rootScrollX: 0,
        rootScrollY: 0,
        rootMaxScrollX: 0,
        rootMaxScrollY: 500,
        requests: parsed,
      );
      expect(applied.changed, isTrue);
      expect(applied.rootScrollY, 500);
      expect(applied.state.containerForDomId(101)!.scrollY, closeTo(205, 0.01));
      // Inner maxX is 0; left stays 0.
      expect(applied.state.containerForDomId(101)!.scrollX, 0);

      final payload = buildScrollOffsetPayload(
        applied.state,
        rootX: 0,
        rootY: applied.rootScrollY,
        rootScrollWidth: 400,
        rootScrollHeight: 900,
        clientWidth: 400,
        clientHeight: 600,
      );
      expect(payload['x'], 0);
      expect(payload['y'], 500);
      expect(payload['scrollHeight'], 900);
      final elements = payload['elements'] as Map<String, dynamic>;
      final outer = elements['100'] as Map<String, dynamic>;
      final inner = elements['101'] as Map<String, dynamic>;
      expect(outer['scrollWidth'], closeTo(500, 0.01));
      expect(outer['clientWidth'], 400);
      expect(inner['scrollHeight'], closeTo(305, 0.01));
      expect(inner['scrollHeight'], greaterThan(inner['clientHeight']));
      expect(inner['y'], closeTo(205, 0.01));
    });

    test('fake shell/engine roundtrip clamps and mirrors offsets', () {
      final scene = _nestedScene();
      var shellState = SceneScrollState.fromScene(scene);
      var shellRootY = 0.0;
      Map<String, dynamic> jsMirror = {};

      // Fake engine FFI: apply shell offsets into a JS-like mirror.
      void applyOffsets(String payloadJson) {
        final decoded = jsonDecode(payloadJson) as Map<String, dynamic>;
        jsMirror = {
          'root': {'x': decoded['x'], 'y': decoded['y']},
          'elements': decoded['elements'],
        };
      }

      String drainRequests() => jsonEncode([
            {'domId': 0, 'x': 0, 'y': 999},
            {'domId': 101, 'x': 10, 'y': 999},
          ]);

      final requests = parseSceneScrollRequests(drainRequests());
      final result = applySceneScrollRequests(
        state: shellState,
        rootScrollX: 0,
        rootScrollY: shellRootY,
        rootMaxScrollX: 0,
        rootMaxScrollY: 700,
        requests: requests,
      );
      shellState = result.state;
      shellRootY = result.rootScrollY;
      applyOffsets(jsonEncode(buildScrollOffsetPayload(
        shellState,
        rootX: 0,
        rootY: shellRootY,
      )));

      expect(jsMirror['root']['y'], 700);
      expect(shellRootY, 700);
      final mirroredInner =
          (jsMirror['elements'] as Map<String, dynamic>)['101']
              as Map<String, dynamic>;
      expect(mirroredInner['y'], closeTo(205, 0.01));
      expect(mirroredInner['scrollHeight'], closeTo(305, 0.01));
      // Requests for unknown ids are ignored without corrupting state.
      expect(parseSceneScrollRequests('not-json'), isEmpty);
    });
  });

  group('scrollbar geometry', () {
    test('vertical and horizontal thumbs track scroll fraction', () {
      const viewport = SceneRect(10, 20, 200, 100);
      final top = computeScrollbarMetrics(
        viewport: viewport,
        scrollX: 0,
        scrollY: 0,
        maxScrollX: 100,
        maxScrollY: 300,
      );
      expect(top.hasVertical, isTrue);
      expect(top.hasHorizontal, isTrue);
      expect(top.verticalTrack!.right, lessThanOrEqualTo(viewport.right));
      expect(top.verticalThumb!.top, top.verticalTrack!.top);
      // Thumb height min 24 because 100/(100+300)*track ~ 23.
      expect(top.verticalThumb!.height, closeTo(24, 0.01));
      expect(top.horizontalThumb!.left, top.horizontalTrack!.left);

      final bottom = computeScrollbarMetrics(
        viewport: viewport,
        scrollX: 100,
        scrollY: 300,
        maxScrollX: 100,
        maxScrollY: 300,
      );
      expect(
        bottom.verticalThumb!.bottom,
        closeTo(bottom.verticalTrack!.bottom, 0.01),
      );
      expect(
        bottom.horizontalThumb!.right,
        closeTo(bottom.horizontalTrack!.right, 0.01),
      );

      final none = computeScrollbarMetrics(
        viewport: viewport,
        scrollX: 0,
        scrollY: 0,
        maxScrollX: 0,
        maxScrollY: 0,
      );
      expect(none.hasVertical, isFalse);
      expect(none.hasHorizontal, isFalse);
      final zero =
          computeScrollbarMetrics(
            viewport: const SceneRect(0, 0, 0, 100),
            scrollX: 0,
            scrollY: 0,
            maxScrollX: 0,
            maxScrollY: 50,
          );
      expect(zero.hasVertical, isFalse);
    });

    test('thumb position clamps to track', () {
      const viewport = SceneRect(0, 0, 100, 100);
      final metrics = computeScrollbarMetrics(
        viewport: viewport,
        scrollX: 0,
        scrollY: 9999,
        maxScrollX: 0,
        maxScrollY: 100,
      );
      expect(metrics.verticalThumb!.top, greaterThanOrEqualTo(viewport.top));
      expect(metrics.verticalThumb!.bottom,
          lessThanOrEqualTo(viewport.bottom + 1e-6));
    });
  });

  group('inertia and fling math', () {
    test('exponential inertia decays and stops deterministically', () {
      final tracker = ScrollInertiaTracker(
        friction: 5.0,
        minVelocity: 20.0,
        maxDurationSeconds: 2.0,
      );
      expect(tracker.start(0, 0), isFalse);
      expect(tracker.isActive, isFalse);
      expect(tracker.start(0, 1000), isTrue);
      expect(tracker.isActive, isTrue);
      var totalY = 0.0;
      var steps = 0;
      while (tracker.isActive && steps < 1000) {
        final step = tracker.advance(1 / 60);
        totalY += step.dy;
        steps++;
        expect(step.dy, greaterThanOrEqualTo(0));
      }
      expect(tracker.isActive, isFalse);
      expect(steps, lessThan(1000));
      expect(totalY, greaterThan(100));
      expect(totalY, lessThan(1000));
    });

    test('velocity estimate uses recent pointer samples', () {
      final v = computeScrollVelocity(const [
        SceneDragSample(0, 0, 0),
        SceneDragSample(50, 0, -100),
        SceneDragSample(100, 0, -200),
      ]);
      expect(v.dx, closeTo(0, 1e-6));
      expect(v.dy, closeTo(-2000, 1e-3));
      expect(computeScrollVelocity(const []), SceneOffset.zero);
      expect(
        computeScrollVelocity(const [SceneDragSample(0, 0, 0)]),
        SceneOffset.zero,
      );
    });
  });

  group('ffi scroll roundtrip', () {
    test('real BrowserEngine scrollTop/Left/events/metrics (guarded)', () async {
      BrowserEngine engine;
      try {
        engine = BrowserEngine.open();
      } catch (_) {
        return;
      }
      addTearDown(engine.dispose);
      if (!engine.supportsScrollSync) return;
      engine.setUrl('https://example.test/');
      engine.loadHtml(
        '<html><body>'
        '<div id="scroller" style="width:100px;height:100px;overflow:auto">'
        '<div id="content" style="width:300px;height:400px"></div>'
        '</div></body></html>',
      );
      engine.jsEval(r'''
        window.__events = [];
        const scroller = document.getElementById('scroller');
        window.__scroller = scroller;
        window.__sid = scroller.__id;
        scroller.addEventListener('scroll', () => window.__events.push('scroll:' + scroller.scrollTop + ',' + scroller.scrollLeft));
        scroller.addEventListener('scrollend', () => window.__events.push('scrollend'));
        window.scrollTo(0, 80);
        scroller.scrollTop = 40;
        scroller.scrollLeft = 15;
        scroller.scrollBy(0, 10);
      ''');
      final requestJson = engine.jsDrainScrollRequestsJson();
      final reqs = parseSceneScrollRequests(requestJson);
      expect(reqs, hasLength(2));
      expect(reqs[0].domId, 0);
      expect(reqs[0].y, 80);
      expect(reqs[1].domId, greaterThan(0));
      expect(reqs[1].x, 15);
      expect(reqs[1].y, 50);

      final sid = int.parse(engine.jsEval('String(window.__sid)'));
      final payload = jsonEncode({
        'x': 0.0,
        'y': 120.0,
        'elements': {
          '$sid': {
            'x': 10.0,
            'y': 30.0,
            'scrollWidth': 320.0,
            'scrollHeight': 450.0,
            'clientWidth': 96.0,
            'clientHeight': 96.0,
          }
        }
      });
      expect(engine.applyScrollOffsets(payload), 0);
      final values = engine.jsEval(
          'JSON.stringify({y: window.scrollY, py: window.pageYOffset, l: window.__scroller.scrollLeft, t: window.__scroller.scrollTop, sw: window.__scroller.scrollWidth, sh: window.__scroller.scrollHeight, cw: window.__scroller.clientWidth, ch: window.__scroller.clientHeight})');
      final decoded = jsonDecode(values) as Map<String, dynamic>;
      expect(decoded['y'], 120);
      expect(decoded['py'], 120);
      expect(decoded['l'], 10);
      expect(decoded['t'], 30);
      expect(decoded['sw'], 320);
      expect(decoded['sh'], 450);
      expect(decoded['cw'], 96);
      expect(decoded['ch'], 96);
      expect(engine.jsDrainScrollRequestsJson().trim(), '[]');
      final events = engine.jsEval('JSON.stringify(window.__events)');
      expect(events, contains('scroll:30,10'));

      // Let the JS scrollend debounce timer become due, then pump timers.
      await Future<void>.delayed(const Duration(milliseconds: 80));
      engine.jsRunTimers();
      final afterEnd = engine.jsEval('JSON.stringify(window.__events)');
      expect(afterEnd, contains('scrollend'));
    });
  });

  group('widget pointer drag smoke', () {
    testWidgets('SceneScrollDragDetector emits drag deltas and tap is inert',
        (tester) async {
      final updates = <String>[];
      var starts = 0;
      var ends = 0;
      double? endVy;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 300,
            height: 300,
            child: SceneScrollDragDetector(
              onDragStart: (_, __) => starts++,
              onDragUpdate: (dx, dy, local) =>
                  updates.add('${dx.toStringAsFixed(1)},${dy.toStringAsFixed(1)}'),
              onDragEnd: (vx, vy) {
                ends++;
                endVy = vy;
              },
              child: const ColoredBox(
                key: ValueKey('drag-surface'),
                color: Color(0xFF202020),
                child: SizedBox(width: 300, height: 300),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.byKey(const ValueKey('drag-surface')));
      await tester.pump();
      expect(starts, 0);
      expect(updates, isEmpty);
      expect(ends, 0);

      final gesture = await tester.startGesture(const Offset(150, 150));
      await tester.pump(const Duration(milliseconds: 10));
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.moveBy(const Offset(0, -30));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.up();
      await tester.pump();
      expect(starts, 1);
      expect(updates, isNotEmpty);
      // Finger moved up -> positive scroll delta (scrollTop increases).
      expect(double.parse(updates.first.split(',')[1]), greaterThan(0));
      expect(ends, 1);
      expect(endVy, isNotNull);
    });
  });
}
