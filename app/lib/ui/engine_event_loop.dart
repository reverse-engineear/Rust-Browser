// Engine event loop: adapts the cooperative [BusyPeriodScheduler] to the
// Flutter shell's JavaScript timer, fetch/XHR and dynamic-asset background
// work.
//
// The shell used to drive these subsystems with ad-hoc `Timer` instances:
// one timer for the Rust engine's next `setTimeout`/`setInterval` callback and
// a periodic timer inside `DynamicAssetLoader`.  This controller keeps that
// work inside one scheduler so that:
//
// * JS timer polls and fetch/XHR pumps run at `user-blocking` priority.
// * Dynamic asset pumps run at `user-visible` priority.
// * Background/idle work uses `background` tasks and `requestIdleCallback`
//   with browser-style deadlines/timeouts.
// * Due JS timer callbacks are drained through `jsRunTimers` while the next
//   poll is scheduled from `jsNextTimerMs` with a 1ms floor, so a page that
//   reports zero-delay timers cannot busy-spin the shell.
// * Pausing (app lifecycle / inactive tab) freezes the scheduler without
//   losing pending work; resuming continues from the preserved timers.
// * Cancellation and disposal atomically invalidate timer/task handles and
//   ignore late async pump completions.
//
// The controller is deliberately independent of Flutter and the FFI engine so
// it can be unit-tested with a fake bridge and [ManualSchedulerClock].

import 'dart:async';

import '../workers/busy_period_scheduler.dart';

/// Minimal engine surface needed for JS timer integration.
///
/// `BrowserEngine` already provides these two methods; the shell wraps it in
/// a tiny adapter implementing this interface.
abstract class EngineEventLoopBridge {
  /// Milliseconds until the next engine timer callback is due, or a negative
  /// value when no timers are pending.
  double jsNextTimerMs();

  /// Runs due engine timer callbacks; returns how many ran.
  int jsRunTimers();
}

/// Pump callback used for fetch/XHR or dynamic assets.
///
/// The returned integer is the number of requests/assets processed in this
/// pump and is accumulated into [EngineEventLoopMetrics].
typedef EngineEventLoopPump = FutureOr<int> Function();

/// Snapshot of event-loop counters.
class EngineEventLoopMetrics {
  /// Number of scheduler busy periods observed.
  final int busyPeriods;

  /// Number of JS timer poll ticks executed.
  final int ticks;

  /// Total JS timer callbacks reported by [EngineEventLoopBridge.jsRunTimers].
  final int timerCallbacks;

  /// Total fetch/XHR requests reported by the request pump.
  final int requests;

  /// Total dynamic assets reported by the asset pump.
  final int assets;

  /// Number of request pump invocations.
  final int requestPumps;

  /// Number of dynamic asset pump invocations.
  final int assetPumps;

  /// Number of idle callbacks run by the scheduler.
  final int idleCallbacks;

  /// Number of errors captured from callbacks/engine bridge calls.
  final int errors;

  final bool paused;
  final bool disposed;

  /// Underlying scheduler snapshot.
  final SchedulerMetrics scheduler;

  const EngineEventLoopMetrics({
    required this.busyPeriods,
    required this.ticks,
    required this.timerCallbacks,
    required this.requests,
    required this.assets,
    required this.requestPumps,
    required this.assetPumps,
    required this.idleCallbacks,
    required this.errors,
    required this.paused,
    required this.disposed,
    required this.scheduler,
  });

  Map<String, Object?> toJson() => <String, Object?>{
        'busyPeriods': busyPeriods,
        'ticks': ticks,
        'timerCallbacks': timerCallbacks,
        'requests': requests,
        'assets': assets,
        'requestPumps': requestPumps,
        'assetPumps': assetPumps,
        'idleCallbacks': idleCallbacks,
        'errors': errors,
        'paused': paused,
        'disposed': disposed,
        'scheduler': scheduler.toJson(),
      };

  @override
  String toString() => 'EngineEventLoopMetrics(busyPeriods: $busyPeriods, '
      'ticks: $ticks, timerCallbacks: $timerCallbacks, '
      'requests: $requests, assets: $assets, '
      'requestPumps: $requestPumps, assetPumps: $assetPumps, '
      'idleCallbacks: $idleCallbacks, errors: $errors)';
}

/// Adapts [BusyPeriodScheduler] to the browser shell's background work.
class EngineEventLoop {
  final EngineEventLoopBridge bridge;

  /// Underlying cooperative scheduler. Public for tests/DevTools inspection
  /// (history, pending counts, etc.).
  final BusyPeriodScheduler scheduler;

  /// Maximum delay used for a single JS timer poll. Mirrors the shell's
  /// previous 60s clamp.
  final Duration maxTimerDelay;

  /// Called after [EngineEventLoopBridge.jsRunTimers] with the number of
  /// callbacks that ran. Exceptions are captured without breaking the loop.
  void Function(int ran)? onTimersRan;

  /// Called when a scheduled callback or engine bridge call throws.
  void Function(Object error, StackTrace stack, String? label)? onError;

  EngineEventLoopPump? _pumpRequests;
  EngineEventLoopPump? _pumpDynamicAssets;
  Duration _assetPollInterval = const Duration(milliseconds: 100);

  bool _disposed = false;
  int _epoch = 0;
  int _assetGen = 0;

  bool _unconditionalPaused = false;
  final Set<Object> _pauseReasons = <Object>{};

  SchedulerHandle? _timerHandle;

  SchedulerHandle? _requestPumpHandle;
  bool _requestPumpScheduled = false;
  bool _requestPumpInFlight = false;
  bool _requestPumpDirty = false;

  SchedulerHandle? _assetPumpTaskHandle;
  bool _assetPumpTaskScheduled = false;
  SchedulerHandle? _assetPollHandle;
  bool _assetPumpInFlight = false;
  bool _assetPumpDirty = false;

  int _ticks = 0;
  int _timerCallbacks = 0;
  int _requests = 0;
  int _assets = 0;
  int _requestPumps = 0;
  int _assetPumps = 0;
  int _errorCount = 0;
  final List<Object> _errors = <Object>[];

  EngineEventLoop({
    required this.bridge,
    SchedulerConfig config = const SchedulerConfig(),
    SchedulerClock? clock,
    BusyPeriodScheduler? scheduler,
    EngineEventLoopPump? pumpRequests,
    EngineEventLoopPump? pumpDynamicAssets,
    Duration assetPollInterval = const Duration(milliseconds: 100),
    this.maxTimerDelay = const Duration(seconds: 60),
    this.onTimersRan,
    this.onError,
  })  : scheduler =
            scheduler ?? BusyPeriodScheduler(config: config, clock: clock),
        _pumpRequests = pumpRequests {
    this.scheduler.onError = _handleSchedulerError;
    _assetPollInterval = assetPollInterval;
    if (pumpDynamicAssets != null) {
      setDynamicAssetPump(pumpDynamicAssets, interval: assetPollInterval);
    }
  }

  bool get isDisposed => _disposed;
  bool get isPaused => _unconditionalPaused || _pauseReasons.isNotEmpty;
  bool get isBusy => scheduler.isBusy;
  bool get inIdlePeriod => scheduler.inIdlePeriod;
  bool get hasPendingWork => scheduler.hasPendingWork;

  /// Whether a JS timer poll is currently scheduled.
  bool get hasScheduledEngineTimer => _timerHandle != null;

  /// Whether a request pump task is queued or running.
  bool get isRequestPumpActive =>
      _requestPumpScheduled || _requestPumpInFlight;

  /// Whether a dynamic-asset pump task/timer is queued or running.
  bool get isAssetPumpActive =>
      _assetPumpTaskScheduled || _assetPumpInFlight || _assetPollHandle != null;

  List<Object> get errors => List<Object>.unmodifiable(_errors);

  EngineEventLoopMetrics get metrics {
    final sm = scheduler.metrics;
    return EngineEventLoopMetrics(
      busyPeriods: sm.busyPeriodCount,
      ticks: _ticks,
      timerCallbacks: _timerCallbacks,
      requests: _requests,
      assets: _assets,
      requestPumps: _requestPumps,
      assetPumps: _assetPumps,
      idleCallbacks: sm.idleCallbacksRun,
      errors: _errorCount,
      paused: isPaused,
      disposed: _disposed,
      scheduler: sm,
    );
  }

  // -------------------------------------------------------------------------
  // Public scheduling API
  // -------------------------------------------------------------------------

  /// Replaces (or clears) the fetch/XHR request pump callback.
  void setRequestPump(EngineEventLoopPump? pump) {
    _pumpRequests = pump;
    if (pump == null) {
      _requestPumpHandle?.cancel();
      _requestPumpHandle = null;
      _requestPumpScheduled = false;
      _requestPumpDirty = false;
    }
  }

  /// Installs the dynamic-asset pump callback and starts its periodic poll.
  ///
  /// Passing `null` clears it. Calling this with a new callback atomically
  /// cancels the previous callback's pending poll/task and ignores its late
  /// async completion.
  void setDynamicAssetPump(
    EngineEventLoopPump? pump, {
    Duration? interval,
  }) {
    if (interval != null) {
      _assetPollInterval =
          interval.isNegative ? Duration.zero : interval;
    }
    _assetGen++;
    _pumpDynamicAssets = pump;
    _cancelAssetPoll();
    _assetPumpTaskHandle?.cancel();
    _assetPumpTaskHandle = null;
    _assetPumpTaskScheduled = false;
    _assetPumpInFlight = false;
    _assetPumpDirty = false;
    if (pump == null || _disposed) return;
    requestDynamicAssetPump();
  }

  /// Removes the dynamic-asset pump and cancels its pending work.
  void clearDynamicAssetPump() => setDynamicAssetPump(null);

  /// Requests a coalesced fetch/XHR pump at `user-blocking` priority.
  void requestRequestPump() {
    if (_disposed || _pumpRequests == null) return;
    if (_requestPumpInFlight) {
      _requestPumpDirty = true;
      return;
    }
    if (_requestPumpScheduled) return;
    _requestPumpScheduled = true;
    _requestPumpHandle = scheduler.postTask(
      () {
        _requestPumpHandle = null;
        _requestPumpScheduled = false;
        if (_disposed || _pumpRequests == null) return;
        _startRequestPump();
      },
      priority: SchedulerPriority.userBlocking,
      label: 'engine.requests',
    );
  }

  /// Requests a coalesced dynamic-asset pump at `user-visible` priority.
  void requestDynamicAssetPump() {
    if (_disposed || _pumpDynamicAssets == null) return;
    if (_assetPumpInFlight) {
      _assetPumpDirty = true;
      return;
    }
    if (_assetPumpTaskScheduled) return;
    final gen = _assetGen;
    _assetPumpTaskScheduled = true;
    _cancelAssetPoll();
    _assetPumpTaskHandle = scheduler.postTask(
      () {
        _assetPumpTaskHandle = null;
        _assetPumpTaskScheduled = false;
        if (_disposed || !_isAssetCurrent(gen)) return;
        _startAssetPump();
      },
      priority: SchedulerPriority.userVisible,
      label: 'engine.assets',
    );
  }

  /// Synchronizes the JS timer poll with `engine.jsNextTimerMs()`.
  ///
  /// A non-negative delay is clamped to `[1ms, maxTimerDelay]`. The previous
  /// poll handle is cancelled first so only one poll can be pending. A
  /// negative value (or an engine error) cancels the pending poll.
  void scheduleEngineTimer() {
    if (_disposed) return;
    _timerHandle?.cancel();
    _timerHandle = null;
    final raw = _readNextTimerMs();
    if (raw == null) return;
    final maxMs =
        maxTimerDelay.inMilliseconds < 1 ? 1 : maxTimerDelay.inMilliseconds;
    final ms = raw.ceil().clamp(1, maxMs).toInt();
    _timerHandle = scheduler.scheduleTimer(
      Duration(milliseconds: ms),
      _onEngineTimerTask,
      priority: SchedulerPriority.userBlocking,
      label: 'engine.timer',
    );
  }

  /// Cancels any pending JS timer poll without changing engine state.
  void cancelEngineTimer() {
    _timerHandle?.cancel();
    _timerHandle = null;
  }

  /// Queues a background-priority task.
  SchedulerHandle scheduleBackground(void Function() callback, {String? label}) =>
      scheduler.postTask(
        callback,
        priority: SchedulerPriority.background,
        label: label ?? 'background',
      );

  /// Queues an idle callback with optional timeout.
  SchedulerHandle requestIdleCallback(
    void Function(SchedulerIdleDeadline deadline) callback, {
    Duration? timeout,
    String? label,
  }) =>
      scheduler.requestIdleCallback(
        callback,
        timeout: timeout,
        label: label ?? 'idle',
      );

  /// Queues a scheduler timer at the given priority.
  SchedulerHandle scheduleTimer(
    Duration delay,
    void Function() callback, {
    SchedulerPriority priority = SchedulerPriority.userVisible,
    String? label,
  }) =>
      scheduler.scheduleTimer(
        delay,
        callback,
        priority: priority,
        label: label,
      );

  /// Queues a microtask on the scheduler.
  SchedulerHandle queueMicrotask(void Function() callback, {String? label}) =>
      scheduler.queueMicrotask(callback, label: label);

  /// Processes currently runnable scheduler work. Exposed for tests and for
  /// shells that want to drive the scheduler manually.
  int pump({int? maxSteps}) {
    if (_disposed) return 0;
    return scheduler.pump(maxSteps: maxSteps);
  }

  // -------------------------------------------------------------------------
  // Pause / resume / dispose
  // -------------------------------------------------------------------------

  /// Pauses processing without dropping pending tasks or timers.
  ///
  /// An optional [reason] lets independent owners (app lifecycle and active
  /// tab state) pause/resume without one resuming work still paused by the
  /// other. Calling without a reason pauses unconditionally and is cleared by
  /// [resume] without a reason.
  void pause([Object? reason]) {
    if (_disposed) return;
    if (reason == null) {
      _unconditionalPaused = true;
    } else {
      _pauseReasons.add(reason);
    }
    if (!scheduler.isPaused) scheduler.pause();
  }

  /// Resumes processing. With a [reason], only that reason is cleared.
  void resume([Object? reason]) {
    if (_disposed) return;
    if (reason == null) {
      _unconditionalPaused = false;
      _pauseReasons.clear();
    } else {
      _pauseReasons.remove(reason);
    }
    if (!isPaused && scheduler.isPaused) scheduler.resume();
  }

  /// Atomically cancels all pending timers/tasks and prevents further work.
  ///
  /// In-flight async pumps are invalidated by the epoch and will not reschedule
  /// or update state after completion.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _epoch++;
    _assetGen++;
    _timerHandle = null;
    _requestPumpHandle = null;
    _requestPumpScheduled = false;
    _requestPumpDirty = false;
    _assetPumpTaskHandle = null;
    _assetPumpTaskScheduled = false;
    _assetPollHandle = null;
    _assetPumpDirty = false;
    _pumpRequests = null;
    _pumpDynamicAssets = null;
    onTimersRan = null;
    if (!scheduler.isDisposed) scheduler.dispose();
  }

  // -------------------------------------------------------------------------
  // Internals
  // -------------------------------------------------------------------------

  bool _isCurrent(int epoch) => !_disposed && epoch == _epoch;
  bool _isAssetCurrent(int gen) =>
      !_disposed && gen == _assetGen && _pumpDynamicAssets != null;

  double? _readNextTimerMs() {
    try {
      final raw = bridge.jsNextTimerMs();
      if (raw.isNaN || !raw.isFinite || raw < 0) return null;
      return raw;
    } catch (e, st) {
      _handleError(e, st, 'engine.timer.next');
      return null;
    }
  }

  void _onEngineTimerTask() {
    _timerHandle = null;
    if (_disposed) return;
    final epoch = _epoch;
    _ticks++;
    var ran = 0;
    try {
      final result = bridge.jsRunTimers();
      if (result > 0) {
        ran = result;
        _timerCallbacks += result;
      }
    } catch (e, st) {
      _handleError(e, st, 'engine.timer.run');
    }
    if (!_isCurrent(epoch)) return;
    try {
      onTimersRan?.call(ran);
    } catch (e, st) {
      _handleError(e, st, 'engine.timer.callback');
    }
    if (!_isCurrent(epoch)) return;
    if (ran > 0) {
      requestRequestPump();
      if (_pumpDynamicAssets != null) requestDynamicAssetPump();
    }
    _scheduleNextTimerPoll();
  }

  void _scheduleNextTimerPoll() {
    if (_disposed) return;
    _timerHandle?.cancel();
    _timerHandle = null;
    final raw = _readNextTimerMs();
    if (raw == null) return;
    final maxMs =
        maxTimerDelay.inMilliseconds < 1 ? 1 : maxTimerDelay.inMilliseconds;
    final ms = raw.ceil().clamp(1, maxMs).toInt();
    _timerHandle = scheduler.scheduleTimer(
      Duration(milliseconds: ms),
      _onEngineTimerTask,
      priority: SchedulerPriority.userBlocking,
      label: 'engine.timer',
    );
  }

  void _startRequestPump() {
    final pump = _pumpRequests;
    if (pump == null || _disposed) return;
    final epoch = _epoch;
    _requestPumpInFlight = true;
    _requestPumpDirty = false;
    FutureOr<int> result;
    try {
      result = pump();
    } catch (e, st) {
      _handleError(e, st, 'engine.requests');
      _finishRequestPump(epoch, 0);
      return;
    }
    if (result is Future<int>) {
      result.then<void>(
        (value) {
          _finishRequestPump(epoch, value);
        },
        onError: (Object error, StackTrace stack) {
          _handleError(error, stack, 'engine.requests');
          _finishRequestPump(epoch, 0);
        },
      );
    } else {
      _finishRequestPump(epoch, result);
    }
  }

  void _finishRequestPump(int epoch, int count) {
    if (!_isCurrent(epoch)) return;
    _requestPumpInFlight = false;
    _requestPumps++;
    if (count > 0) _requests += count;
    if (_disposed) return;
    _scheduleNextTimerPoll();
    if (_pumpDynamicAssets != null) requestDynamicAssetPump();
    if (_requestPumpDirty) {
      _requestPumpDirty = false;
      requestRequestPump();
    }
  }

  void _startAssetPump() {
    final pump = _pumpDynamicAssets;
    if (pump == null || _disposed) return;
    if (_assetPumpInFlight) {
      _assetPumpDirty = true;
      return;
    }
    final gen = _assetGen;
    final epoch = _epoch;
    _assetPumpInFlight = true;
    _assetPumpDirty = false;
    _cancelAssetPoll();
    FutureOr<int> result;
    try {
      result = pump();
    } catch (e, st) {
      _handleError(e, st, 'engine.assets');
      _finishAssetPump(gen, epoch, 0);
      return;
    }
    if (result is Future<int>) {
      result.then<void>(
        (value) {
          _finishAssetPump(gen, epoch, value);
        },
        onError: (Object error, StackTrace stack) {
          _handleError(error, stack, 'engine.assets');
          _finishAssetPump(gen, epoch, 0);
        },
      );
    } else {
      _finishAssetPump(gen, epoch, result);
    }
  }

  void _finishAssetPump(int gen, int epoch, int count) {
    if (!_isAssetCurrent(gen) || !_isCurrent(epoch)) return;
    _assetPumpInFlight = false;
    _assetPumps++;
    if (count > 0) _assets += count;
    if (_disposed || _pumpDynamicAssets == null) return;
    if (_assetPumpDirty) {
      _assetPumpDirty = false;
      _startAssetPump();
      return;
    }
    _scheduleAssetPoll();
  }

  void _scheduleAssetPoll() {
    _cancelAssetPoll();
    if (_disposed || _pumpDynamicAssets == null) return;
    final gen = _assetGen;
    _assetPollHandle = scheduler.scheduleTimer(
      _assetPollInterval,
      () {
        _assetPollHandle = null;
        if (_disposed || !_isAssetCurrent(gen)) return;
        _startAssetPump();
      },
      priority: SchedulerPriority.userVisible,
      label: 'engine.assets.poll',
    );
  }

  void _cancelAssetPoll() {
    _assetPollHandle?.cancel();
    _assetPollHandle = null;
  }

  void _handleSchedulerError(Object error, StackTrace stack, String? label) {
    _handleError(error, stack, label);
  }

  void _handleError(Object error, StackTrace stack, String? label) {
    _errorCount++;
    _errors.add(error);
    if (_errors.length > 64) _errors.removeAt(0);
    final cb = onError;
    if (cb == null) return;
    try {
      cb(error, stack, label);
    } catch (_) {}
  }
}
