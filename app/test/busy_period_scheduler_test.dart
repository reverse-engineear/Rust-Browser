import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/workers/busy_period_scheduler.dart';

void main() {
  group('BusyPeriodScheduler', () {
    test('orders priorities, timers and microtasks deterministically', () {
      final clock = ManualSchedulerClock();
      final scheduler = BusyPeriodScheduler(
        clock: clock,
        config: const SchedulerConfig(
          maxBusyPeriod: Duration(seconds: 5),
          idlePeriod: Duration(milliseconds: 100),
        ),
      );
      addTearDown(scheduler.dispose);

      final order = <String>[];
      scheduler.postTask(() => order.add('bg1'),
          priority: SchedulerPriority.background, label: 'bg1');
      scheduler.postTask(() => order.add('uv1'),
          priority: SchedulerPriority.userVisible, label: 'uv1');
      scheduler.postTask(() => order.add('ub1'),
          priority: SchedulerPriority.userBlocking, label: 'ub1');
      scheduler.postTask(() {
        order.add('uv2');
        scheduler.queueMicrotask(() => order.add('micro-in-uv2'));
      }, priority: SchedulerPriority.userVisible, label: 'uv2');
      scheduler.queueMicrotask(() {
        order.add('micro1');
        scheduler.queueMicrotask(() => order.add('micro2'));
      }, label: 'micro1');
      scheduler.scheduleTimer(
        Duration(milliseconds: 10),
        () => order.add('later-timer'),
        label: 'timed',
      );

      final steps = scheduler.pump();
      expect(steps, greaterThan(0));
      expect(order, <String>[
        'micro1',
        'micro2',
        'ub1',
        'uv1',
        'uv2',
        'micro-in-uv2',
        'bg1',
      ]);
      // Only the future timer remains.
      expect(scheduler.pendingTaskCount, 1);
      expect(scheduler.hasPendingWork, isTrue);

      clock.advance(const Duration(milliseconds: 10));
      expect(order.last, 'later-timer');
      expect(scheduler.hasPendingWork, isFalse);

      final metrics = scheduler.metrics;
      expect(metrics.tasksPosted, 5);
      expect(metrics.tasksRun, 5);
      expect(metrics.microtasksRun, 3);
      expect(metrics.tasksRunByPriority[SchedulerPriority.userBlocking], 1);
      // uv1, uv2 and the default user-visible timer.
      expect(metrics.tasksRunByPriority[SchedulerPriority.userVisible], 3);
      expect(metrics.tasksRunByPriority[SchedulerPriority.background], 1);
      expect(metrics.busyPeriodCount, greaterThanOrEqualTo(1));
      expect(metrics.peakQueueLength, greaterThanOrEqualTo(4));
    });

    test('cancellation removes tasks, timers, microtasks and idle callbacks',
        () {
      final clock = ManualSchedulerClock();
      final scheduler = BusyPeriodScheduler(
        clock: clock,
        config: const SchedulerConfig(
          maxBusyPeriod: Duration(seconds: 5),
          idlePeriod: Duration(milliseconds: 10),
        ),
      );
      addTearDown(scheduler.dispose);

      final ran = <String>[];
      final cancelledTask =
          scheduler.postTask(() => ran.add('task'), label: 'task');
      final keptTask =
          scheduler.postTask(() => ran.add('kept'), label: 'kept');
      final timer = scheduler.scheduleTimer(
        const Duration(milliseconds: 20),
        () => ran.add('timer'),
        label: 'timer',
      );
      final microtask =
          scheduler.scheduleMicrotask(() => ran.add('micro'), label: 'micro');
      final idle = scheduler.requestIdleCallback(
        (_) => ran.add('idle'),
        label: 'idle',
      );

      expect(cancelledTask.cancel(), isTrue);
      expect(cancelledTask.isCancelled, isTrue);
      expect(cancelledTask.cancel(), isFalse);
      expect(timer.cancel(), isTrue);
      expect(microtask.cancel(), isTrue);
      expect(idle.cancel(), isTrue);
      expect(scheduler.metrics.cancelled, 4);

      scheduler.pump();
      expect(ran, <String>['kept']);
      expect(keptTask.isCompleted, isTrue);
      expect(scheduler.hasPendingWork, isFalse);
      expect(
        scheduler.history
            .where((e) => e.kind == SchedulerHistoryKind.cancel)
            .length,
        4,
      );
    });

    test('timers fire in due order on the manual clock', () {
      final clock = ManualSchedulerClock();
      final scheduler = BusyPeriodScheduler(
        clock: clock,
        config: const SchedulerConfig(
          maxBusyPeriod: Duration(seconds: 5),
        ),
      );
      addTearDown(scheduler.dispose);

      final order = <String>[];
      scheduler.scheduleTimer(
        const Duration(milliseconds: 50),
        () => order.add('t50'),
        label: 't50',
      );
      final cancelled = scheduler.scheduleTimer(
        const Duration(milliseconds: 30),
        () => order.add('t30'),
        label: 't30',
      );
      scheduler.scheduleTimer(
        const Duration(milliseconds: 10),
        () => order.add('t10'),
        label: 't10',
      );
      expect(cancelled.cancel(), isTrue);

      clock.advance(const Duration(milliseconds: 5));
      expect(order, isEmpty);
      clock.advance(const Duration(milliseconds: 5));
      expect(order, <String>['t10']);
      clock.advance(const Duration(milliseconds: 40));
      expect(order, <String>['t10', 't50']);
      expect(scheduler.hasPendingWork, isFalse);
    });

    test('idle callbacks get a 50ms deadline budget and timeRemaining', () {
      final clock = ManualSchedulerClock();
      final scheduler = BusyPeriodScheduler(
        clock: clock,
        config: const SchedulerConfig(
          maxBusyPeriod: Duration(milliseconds: 50),
          idlePeriod: Duration(milliseconds: 50),
          idleCallbackBudget: Duration(milliseconds: 50),
        ),
      );
      addTearDown(scheduler.dispose);

      final order = <String>[];
      var capturedDeadline = false;
      scheduler.postTask(() => order.add('task'), label: 'task');
      scheduler.requestIdleCallback((deadline) {
        order.add('idle');
        capturedDeadline = true;
        expect(deadline.didTimeout, isFalse);
        expect(deadline.timeRemaining(), closeTo(50.0, 0.01));
        expect(deadline.timeRemainingDuration,
            const Duration(milliseconds: 50));
        clock.advance(const Duration(milliseconds: 20));
        expect(deadline.timeRemaining(), closeTo(30.0, 0.01));
      }, label: 'idle');

      scheduler.pump();
      expect(capturedDeadline, isTrue);
      expect(order, <String>['task', 'idle']);
      expect(
        scheduler.history.any((e) =>
            e.kind == SchedulerHistoryKind.idleCallback &&
            e.didTimeout == false),
        isTrue,
      );
      expect(scheduler.metrics.idleCallbacksRun, 1);
    });

    test('idle callback timeout reports didTimeout after paused time', () {
      final clock = ManualSchedulerClock();
      final scheduler = BusyPeriodScheduler(clock: clock);
      addTearDown(scheduler.dispose);

      var ran = false;
      var didTimeout = false;
      double? remaining;
      scheduler.pause();
      scheduler.requestIdleCallback((deadline) {
        ran = true;
        didTimeout = deadline.didTimeout;
        remaining = deadline.timeRemaining();
      }, timeout: const Duration(milliseconds: 30));

      clock.advance(const Duration(milliseconds: 40));
      expect(ran, isFalse);
      expect(scheduler.hasPendingWork, isTrue);

      scheduler.resume();
      scheduler.pump();
      expect(ran, isTrue);
      expect(didTimeout, isTrue);
      expect(remaining, 0.0);
      expect(scheduler.hasPendingWork, isFalse);
    });

    test('busy period budget yields idle period before next task batch', () {
      final clock = ManualSchedulerClock();
      final scheduler = BusyPeriodScheduler(
        clock: clock,
        config: const SchedulerConfig(
          maxBusyPeriod: Duration(milliseconds: 50),
          idlePeriod: Duration(milliseconds: 50),
        ),
      );
      addTearDown(scheduler.dispose);

      final order = <String>[];
      scheduler.postTask(() {
        order.add('t1');
        // Simulate a cooperative task taking 60ms.
        clock.advance(const Duration(milliseconds: 60));
      }, label: 't1');
      scheduler.postTask(() => order.add('t2'), label: 't2');
      scheduler.requestIdleCallback((_) => order.add('idle'), label: 'idle');

      scheduler.pump();
      expect(order, <String>['t1', 'idle']);
      expect(scheduler.hasPendingWork, isTrue);
      expect(scheduler.pendingTaskCount, 1);
      var metrics = scheduler.metrics;
      expect(metrics.busyPeriodCount, 1);
      expect(metrics.maxBusyPeriodObserved,
          greaterThanOrEqualTo(const Duration(milliseconds: 50)));
      expect(metrics.idleCallbacksRun, 1);

      // Next busy period starts only after the idle period elapses.
      clock.advance(const Duration(milliseconds: 50));
      expect(order, <String>['t1', 'idle', 't2']);
      expect(scheduler.hasPendingWork, isFalse);
      metrics = scheduler.metrics;
      expect(metrics.busyPeriodCount, 2);
      expect(metrics.idlePeriodCount, 1);
      expect(metrics.lastIdlePeriod,
          greaterThanOrEqualTo(const Duration(milliseconds: 50)));
      expect(
        scheduler.history
            .where((e) =>
                e.kind == SchedulerHistoryKind.busyEnd ||
                e.kind == SchedulerHistoryKind.idleStart ||
                e.kind == SchedulerHistoryKind.idleEnd ||
                e.kind == SchedulerHistoryKind.busyStart)
            .map((e) => e.kind)
            .toList(),
        <SchedulerHistoryKind>[
          SchedulerHistoryKind.busyStart,
          SchedulerHistoryKind.busyEnd,
          SchedulerHistoryKind.idleStart,
          SchedulerHistoryKind.idleEnd,
          SchedulerHistoryKind.busyStart,
          SchedulerHistoryKind.busyEnd,
        ],
      );
    });

    test('prevents lower-priority starvation', () {
      final clock = ManualSchedulerClock();
      final scheduler = BusyPeriodScheduler(
        clock: clock,
        config: const SchedulerConfig(
          maxBusyPeriod: Duration(seconds: 1),
          idlePeriod: Duration(milliseconds: 10),
          maxPriorityBurst: 4,
        ),
      );
      addTearDown(scheduler.dispose);

      final order = <String>[];
      scheduler.postTask(() => order.add('bg'),
          priority: SchedulerPriority.background, label: 'bg');
      for (var i = 0; i < 6; i++) {
        scheduler.postTask(() => order.add('hi$i'),
            priority: SchedulerPriority.userBlocking, label: 'hi$i');
      }

      scheduler.pump();
      expect(order, <String>['hi0', 'hi1', 'hi2', 'hi3', 'bg', 'hi4', 'hi5']);
      expect(scheduler.metrics.starvationBoosts, 1);
    });

    test('pause/resume preserves pending work and handles callback errors', () {
      final clock = ManualSchedulerClock();
      final errors = <Object>[];
      final scheduler = BusyPeriodScheduler(
        clock: clock,
        onError: (error, stack, label) => errors.add(error),
      );
      addTearDown(scheduler.dispose);

      final order = <String>[];
      final handle = scheduler.postTask(() => order.add('first'), label: 'first');
      scheduler.postTask(() => throw StateError('boom'), label: 'boom');
      scheduler.postTask(() => order.add('last'), label: 'last');

      scheduler.pause();
      expect(scheduler.isPaused, isTrue);
      expect(scheduler.pump(), 0);
      clock.advance(const Duration(milliseconds: 10));
      expect(order, isEmpty);
      expect(handle.isCompleted, isFalse);

      scheduler.resume();
      expect(scheduler.isPaused, isFalse);
      scheduler.pump();
      expect(order, <String>['first', 'last']);
      expect(errors, hasLength(1));
      expect(errors.single, isA<StateError>());
      expect(scheduler.metrics.errorCount, 1);
      expect(scheduler.errors, hasLength(1));
      expect(
        scheduler.history.where((e) => e.kind == SchedulerHistoryKind.error),
        hasLength(1),
      );
    });

    test('dispose cancels pending work and rejects further scheduling', () {
      final clock = ManualSchedulerClock();
      final scheduler = BusyPeriodScheduler(clock: clock);

      final order = <String>[];
      final task = scheduler.postTask(() => order.add('task'));
      final idle = scheduler.requestIdleCallback((_) => order.add('idle'));
      final timer = scheduler.scheduleTimer(
        const Duration(milliseconds: 100),
        () => order.add('timer'),
      );
      expect(scheduler.hasPendingWork, isTrue);

      scheduler.dispose();
      expect(scheduler.isDisposed, isTrue);
      expect(scheduler.hasPendingWork, isFalse);
      expect(task.isCancelled, isTrue);
      expect(idle.isCancelled, isTrue);
      expect(timer.isCancelled, isTrue);
      scheduler.dispose(); // idempotent

      expect(scheduler.pump(), 0);
      clock.advance(const Duration(milliseconds: 200));
      expect(order, isEmpty);
      expect(() => scheduler.postTask(() {}), throwsStateError);
      expect(() => scheduler.scheduleTimer(Duration.zero, () {}),
          throwsStateError);
      expect(() => scheduler.requestIdleCallback((_) {}), throwsStateError);
      expect(() => scheduler.scheduleMicrotask(() {}), throwsStateError);
      expect(() => scheduler.pause(), throwsStateError);
      expect(() => scheduler.resume(), throwsStateError);
    });

    test('history is bounded by historyLimit and exposes JSON metrics', () {
      final clock = ManualSchedulerClock();
      final scheduler = BusyPeriodScheduler(
        clock: clock,
        config: const SchedulerConfig(
          maxBusyPeriod: Duration(seconds: 5),
          historyLimit: 5,
        ),
      );
      addTearDown(scheduler.dispose);

      for (var i = 0; i < 12; i++) {
        scheduler.postTask(() {}, label: 't$i');
      }
      scheduler.pump();
      expect(scheduler.history.length, lessThanOrEqualTo(5));
      final json = scheduler.metrics.toJson();
      expect(json['tasksRun'], 12);
      expect(json['tasksRunByPriority'], isA<Map>());
      expect(scheduler.history.first.toJson()['kind'], isA<String>());
    });
  });
}
