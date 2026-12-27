import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/ui/engine_event_loop.dart';
import 'package:rust_browser/workers/busy_period_scheduler.dart';

class _FakeEngineBridge implements EngineEventLoopBridge {
  double nextMs;
  double afterRunMs;
  final List<int> runResults;
  bool throwOnNext = false;
  bool throwOnRun = false;
  int nextReads = 0;
  int runCalls = 0;

  _FakeEngineBridge({
    this.nextMs = -1,
    this.afterRunMs = -1,
    List<int> runResults = const <int>[],
  }) : runResults = List<int>.from(runResults);

  @override
  double jsNextTimerMs() {
    nextReads++;
    if (throwOnNext) throw StateError('next failed');
    return nextMs;
  }

  @override
  int jsRunTimers() {
    runCalls++;
    if (throwOnRun) throw StateError('run failed');
    nextMs = afterRunMs;
    if (runResults.isEmpty) return 0;
    return runResults.removeAt(0);
  }
}

class _LoopOwner extends StatefulWidget {
  final EngineEventLoop loop;

  const _LoopOwner({required this.loop});

  @override
  State<_LoopOwner> createState() => _LoopOwnerState();
}

class _LoopOwnerState extends State<_LoopOwner> {
  @override
  void dispose() {
    widget.loop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

void main() {
  group('EngineEventLoop timers', () {
    test('pumps due engine timers on the manual clock without early ticks', () {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge(
        nextMs: 20,
        afterRunMs: -1,
        runResults: <int>[2],
      );
      final events = <String>[];
      final loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        config: const SchedulerConfig(
          maxBusyPeriod: Duration(seconds: 1),
          idlePeriod: Duration(milliseconds: 10),
        ),
        onTimersRan: (ran) => events.add('ran:$ran'),
      );
      addTearDown(loop.dispose);

      loop.scheduleEngineTimer();
      expect(loop.hasScheduledEngineTimer, isTrue);
      expect(bridge.runCalls, 0);

      clock.advance(const Duration(milliseconds: 19));
      expect(bridge.runCalls, 0);
      expect(events, isEmpty);

      clock.advance(const Duration(milliseconds: 1));
      expect(bridge.runCalls, 1);
      expect(events, <String>['ran:2']);
      expect(loop.hasScheduledEngineTimer, isFalse);
      final metrics = loop.metrics;
      expect(metrics.ticks, 1);
      expect(metrics.timerCallbacks, 2);
      expect(metrics.busyPeriods, greaterThanOrEqualTo(1));
    });

    test('drains microtasks between scheduled work and timer callbacks', () {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge(
        nextMs: 5,
        afterRunMs: -1,
        runResults: <int>[1],
      );
      final order = <String>[];
      late final EngineEventLoop loop;
      loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        config: const SchedulerConfig(maxBusyPeriod: Duration(seconds: 1)),
        onTimersRan: (ran) {
          order.add('timer:$ran');
          loop.queueMicrotask(() => order.add('micro-after-timer'),
              label: 'timer microtask');
        },
      );
      addTearDown(loop.dispose);

      loop.queueMicrotask(() => order.add('micro-before'), label: 'micro');
      loop.scheduleBackground(() => order.add('background'),
          label: 'background');
      loop.pump();
      expect(order, <String>['micro-before', 'background']);

      order.clear();
      loop.scheduleEngineTimer();
      clock.advance(const Duration(milliseconds: 5));
      expect(order, <String>['timer:1', 'micro-after-timer']);
      final kinds = loop.scheduler.history.map((e) => e.kind).toList();
      expect(
          kinds.contains(SchedulerHistoryKind.microtask), isTrue);
    });

    test('zero-delay engine timers are clamped to 1ms and cannot busy-spin', () {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge(
        nextMs: 0,
        afterRunMs: 0,
        runResults: <int>[1, 1, 1],
      );
      final loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        config: const SchedulerConfig(maxBusyPeriod: Duration(seconds: 1)),
      );
      addTearDown(loop.dispose);

      loop.scheduleEngineTimer();
      // A poll at the same instant must not run (the 1ms floor applies).
      loop.pump();
      expect(bridge.runCalls, 0);

      clock.advance(const Duration(milliseconds: 1));
      expect(bridge.runCalls, 1);

      // Still at the same frozen time: the next poll is another 1ms away.
      loop.pump();
      expect(bridge.runCalls, 1);

      clock.advance(const Duration(milliseconds: 1));
      expect(bridge.runCalls, 2);
      clock.advance(const Duration(milliseconds: 1));
      expect(bridge.runCalls, 3);
      expect(loop.metrics.ticks, 3);
      expect(loop.metrics.timerCallbacks, 3);
    });

    test('cancels and replaces stale timer handles atomically', () {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge(
        nextMs: 20,
        afterRunMs: -1,
        runResults: <int>[1],
      );
      final loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        config: const SchedulerConfig(maxBusyPeriod: Duration(seconds: 1)),
      );
      addTearDown(loop.dispose);

      loop.scheduleEngineTimer();
      loop.cancelEngineTimer();
      expect(loop.hasScheduledEngineTimer, isFalse);
      clock.advance(const Duration(milliseconds: 50));
      expect(bridge.runCalls, 0);

      bridge.nextMs = 30;
      loop.scheduleEngineTimer();
      bridge.nextMs = 60;
      loop.scheduleEngineTimer();
      clock.advance(const Duration(milliseconds: 30));
      expect(bridge.runCalls, 0);
      clock.advance(const Duration(milliseconds: 30));
      expect(bridge.runCalls, 1);
      expect(loop.metrics.ticks, 1);
    });

    test('captures bridge errors without breaking the loop', () {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge()..throwOnNext = true;
      final errors = <Object>[];
      final loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        onError: (error, stack, label) => errors.add(error),
      );
      addTearDown(loop.dispose);

      loop.scheduleEngineTimer();
      expect(loop.hasScheduledEngineTimer, isFalse);
      expect(errors, hasLength(1));
      expect(loop.metrics.errors, 1);

      bridge.throwOnNext = false;
      bridge.nextMs = 10;
      bridge.throwOnRun = true;
      loop.scheduleEngineTimer();
      clock.advance(const Duration(milliseconds: 10));
      expect(bridge.runCalls, 1);
      expect(errors, hasLength(2));
      expect(loop.metrics.errors, 2);
    });

    test('timer poll delay is capped by maxTimerDelay', () {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge(
        nextMs: 500000,
        afterRunMs: -1,
        runResults: <int>[1],
      );
      final loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        maxTimerDelay: const Duration(seconds: 10),
      );
      addTearDown(loop.dispose);

      loop.scheduleEngineTimer();
      clock.advance(const Duration(seconds: 9));
      expect(bridge.runCalls, 0);
      clock.advance(const Duration(seconds: 1));
      expect(bridge.runCalls, 1);
    });
  });

  group('EngineEventLoop pumps and priorities', () {
    test('runs fetch before dynamic assets before background and tracks metrics',
        () {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge();
      final events = <String>[];
      final loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        config: const SchedulerConfig(maxBusyPeriod: Duration(seconds: 1)),
        pumpRequests: () {
          events.add('fetch');
          return 2;
        },
      );
      addTearDown(loop.dispose);

      // Deliberately queue assets and background first; priorities must win.
      loop.setDynamicAssetPump(() {
        events.add('assets');
        return 1;
      }, interval: const Duration(milliseconds: 100));
      loop.scheduleBackground(() => events.add('background'), label: 'bg');
      loop.requestRequestPump();

      loop.pump();
      expect(events, <String>['fetch', 'assets', 'background']);

      final metrics = loop.metrics;
      expect(metrics.requests, 2);
      expect(metrics.assets, 1);
      expect(metrics.requestPumps, 1);
      expect(metrics.assetPumps, 1);
      expect(metrics.busyPeriods, greaterThanOrEqualTo(1));
      expect(metrics.ticks, 0);
    });

    test('coalesces in-flight fetch pumps and drains a dirty rerun', () async {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge();
      final completers = <Completer<int>>[];
      final loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        config: const SchedulerConfig(maxBusyPeriod: Duration(seconds: 1)),
        pumpRequests: () {
          final completer = Completer<int>();
          completers.add(completer);
          return completer.future;
        },
      );
      addTearDown(loop.dispose);

      loop.requestRequestPump();
      loop.requestRequestPump();
      loop.pump();
      expect(completers, hasLength(1));
      expect(loop.isRequestPumpActive, isTrue);

      // Requested while in flight: stored as dirty, not run concurrently.
      loop.requestRequestPump();
      completers.first.complete(3);
      await Future<void>.delayed(Duration.zero);
      expect(loop.metrics.requests, 3);
      expect(loop.metrics.requestPumps, 1);
      expect(completers, hasLength(1));
      expect(loop.isRequestPumpActive, isTrue);

      clock.advance(Duration.zero);
      expect(completers, hasLength(2));
      completers.last.complete(1);
      await Future<void>.delayed(Duration.zero);
      expect(loop.metrics.requests, 4);
      expect(loop.metrics.requestPumps, 2);
      expect(loop.isRequestPumpActive, isFalse);
    });

    test('periodically polls dynamic assets after the configured interval', () {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge();
      var calls = 0;
      final loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        config: const SchedulerConfig(maxBusyPeriod: Duration(seconds: 1)),
      );
      addTearDown(loop.dispose);

      loop.setDynamicAssetPump(() {
        calls++;
        return 1;
      }, interval: const Duration(milliseconds: 100));
      expect(calls, 0);

      clock.advance(const Duration(milliseconds: 1));
      expect(calls, 1);
      expect(loop.metrics.assets, 1);

      // The immediate pump ran at t=0 and scheduled the next poll for t=100.
      clock.advance(const Duration(milliseconds: 98));
      expect(calls, 1);
      clock.advance(const Duration(milliseconds: 1));
      expect(calls, 2);
      expect(loop.metrics.assets, 2);
      expect(loop.metrics.assetPumps, 2);

      loop.clearDynamicAssetPump();
      clock.advance(const Duration(milliseconds: 500));
      expect(calls, 2);
      expect(loop.isAssetPumpActive, isFalse);
    });

    test('an async dynamic-asset pump coalesces dirty requests', () async {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge();
      final completers = <Completer<int>>[];
      final loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        config: const SchedulerConfig(maxBusyPeriod: Duration(seconds: 1)),
      );
      addTearDown(loop.dispose);

      loop.setDynamicAssetPump(() {
        final completer = Completer<int>();
        completers.add(completer);
        return completer.future;
      }, interval: const Duration(milliseconds: 100));
      loop.pump();
      expect(completers, hasLength(1));

      loop.requestDynamicAssetPump();
      loop.requestDynamicAssetPump();
      completers.first.complete(2);
      await Future<void>.delayed(Duration.zero);
      expect(loop.metrics.assets, 2);
      expect(completers, hasLength(2));

      completers.last.complete(0);
      await Future<void>.delayed(Duration.zero);
      expect(loop.metrics.assets, 2);
      expect(loop.metrics.assetPumps, 2);
    });
  });

  group('EngineEventLoop idle, pause, cancel and dispose', () {
    test('idle callbacks get a deadline budget and timeout after pause', () {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge();
      final loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        config: const SchedulerConfig(
          maxBusyPeriod: Duration(seconds: 1),
          idleCallbackBudget: Duration(milliseconds: 25),
        ),
      );
      addTearDown(loop.dispose);

      SchedulerIdleDeadline? seen;
      loop.requestIdleCallback((deadline) => seen = deadline,
          timeout: const Duration(milliseconds: 50), label: 'idle');
      loop.pump();
      expect(seen, isNotNull);
      expect(seen!.didTimeout, isFalse);
      expect(seen!.timeRemaining(), closeTo(25.0, 0.01));
      expect(loop.metrics.idleCallbacks, 1);

      loop.pause('lifecycle');
      var didTimeout = false;
      var remaining = -1.0;
      var ran = false;
      loop.requestIdleCallback((deadline) {
        ran = true;
        didTimeout = deadline.didTimeout;
        remaining = deadline.timeRemaining();
      }, timeout: const Duration(milliseconds: 30), label: 'timed');
      clock.advance(const Duration(milliseconds: 40));
      expect(ran, isFalse);
      loop.resume('lifecycle');
      loop.pump();
      expect(ran, isTrue);
      expect(didTimeout, isTrue);
      expect(remaining, 0.0);
      expect(loop.metrics.idleCallbacks, 2);
    });

    test('pause/resume supports independent reasons and preserves work',
        () async {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge(
        nextMs: 30,
        afterRunMs: -1,
        runResults: <int>[1],
      );
      var requests = 0;
      final loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        config: const SchedulerConfig(maxBusyPeriod: Duration(seconds: 1)),
        pumpRequests: () {
          requests++;
          return 1;
        },
      );
      addTearDown(loop.dispose);

      loop.scheduleEngineTimer();
      loop.requestRequestPump();
      // Flush the due request pump before pausing; timer is still future.
      loop.pump();
      expect(requests, 1);

      loop.pause('lifecycle');
      loop.pause('inactive');
      expect(loop.isPaused, isTrue);
      expect(loop.scheduler.isPaused, isTrue);

      loop.resume('lifecycle');
      expect(loop.isPaused, isTrue);
      expect(loop.scheduler.isPaused, isTrue);

      clock.advance(const Duration(seconds: 1));
      expect(bridge.runCalls, 0);

      loop.resume('inactive');
      expect(loop.isPaused, isFalse);
      expect(loop.scheduler.isPaused, isFalse);
      // The preserved timer was due during the pause and runs on resume.
      clock.advance(Duration.zero);
      expect(bridge.runCalls, 1);

      // Unconditional pause/resume.
      loop.pause();
      expect(loop.isPaused, isTrue);
      loop.resume();
      expect(loop.isPaused, isFalse);
    });

    test('dispose cancels timers/tasks and ignores late async completions',
        () async {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge(
        nextMs: 10,
        afterRunMs: -1,
        runResults: <int>[1],
      );
      final completer = Completer<int>();
      final loop = EngineEventLoop(
        bridge: bridge,
        clock: clock,
        config: const SchedulerConfig(maxBusyPeriod: Duration(seconds: 1)),
        pumpRequests: () => completer.future,
      );

      loop.scheduleEngineTimer();
      loop.requestRequestPump();
      loop.pump();
      expect(loop.isRequestPumpActive, isTrue);
      loop.requestRequestPump();

      loop.dispose();
      expect(loop.isDisposed, isTrue);
      expect(loop.scheduler.isDisposed, isTrue);
      expect(loop.hasPendingWork, isFalse);

      // Late completion and cancellation calls must be harmless.
      completer.complete(7);
      await Future<void>.delayed(Duration.zero);
      clock.advance(const Duration(milliseconds: 100));
      expect(bridge.runCalls, 0);
      expect(loop.metrics.requests, 0);
      expect(loop.metrics.requestPumps, 0);
      expect(loop.metrics.disposed, isTrue);
      expect(loop.metrics.toJson()['disposed'], isTrue);
      expect(() => loop.requestRequestPump(), returnsNormally);
      expect(() => loop.requestDynamicAssetPump(), returnsNormally);
      expect(() => loop.scheduleEngineTimer(), returnsNormally);
      expect(() => loop.pause(), returnsNormally);
      expect(() => loop.resume(), returnsNormally);
      expect(() => loop.dispose(), returnsNormally);
    });

    testWidgets('widget dispose disposes the engine event loop',
        (tester) async {
      final clock = ManualSchedulerClock();
      final bridge = _FakeEngineBridge(
        nextMs: 25,
        afterRunMs: -1,
        runResults: <int>[1],
      );
      final loop = EngineEventLoop(bridge: bridge, clock: clock);
      loop.scheduleEngineTimer();
      expect(loop.hasScheduledEngineTimer, isTrue);

      await tester.pumpWidget(MaterialApp(home: _LoopOwner(loop: loop)));
      expect(loop.isDisposed, isFalse);

      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      expect(loop.isDisposed, isTrue);
      clock.advance(const Duration(milliseconds: 50));
      expect(bridge.runCalls, 0);
      expect(loop.metrics.ticks, 0);
    });
  });
}
