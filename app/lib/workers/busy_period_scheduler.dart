// Deterministic cooperative busy-period / idle scheduler for the shell.
//
// The scheduler models the main-thread scheduling behaviour expected by page
// and worker code without requiring real wall-clock timers:
//
// * `postTask` queues runnables with a `user-blocking`, `user-visible` or
//   `background` priority.
// * `scheduleTimer` queues delayed tasks (one-shot), `queueMicrotask` queues
//   microtasks drained before every task checkpoint.
// * `requestIdleCallback` queues idle callbacks with a browser-like
//   [SchedulerIdleDeadline] (`didTimeout`, `timeRemaining()` and a 50ms default
//   budget).
// * Tasks run cooperatively inside a busy period capped by
//   [SchedulerConfig.maxBusyPeriod] (50ms by default).  When the budget is
//   exhausted the busy period closes and an idle period (at least
//   [SchedulerConfig.idlePeriod]) is yielded before the next busy period.
// * Lower-priority work is protected from starvation by deferral counting and
//   by age (`starvationTimeout`).
//
// Time comes from a [SchedulerClock].  The default [SystemSchedulerClock] uses
// `Stopwatch` + `Timer`; [ManualSchedulerClock] is a controllable fake clock
// used by deterministic tests (advance it with [ManualSchedulerClock.advance]).
//
// Callback errors never break the scheduler loop: they are recorded in
// [BusyPeriodScheduler.errors], history and the optional `onError` callback.

import 'dart:async';
import 'dart:collection';

/// Task priority matching the browser `scheduler.postTask` priority names.
enum SchedulerPriority {
  userBlocking('user-blocking', 0),
  userVisible('user-visible', 1),
  background('background', 2);

  /// Wire/JSON name (`user-blocking`, `user-visible`, `background`).
  final String wireName;

  /// Lower values run earlier.
  final int order;

  const SchedulerPriority(this.wireName, this.order);

  static SchedulerPriority fromWire(String? value) {
    switch ((value ?? '').trim().toLowerCase().replaceAll('_', '-')) {
      case 'user-blocking':
        return SchedulerPriority.userBlocking;
      case 'background':
        return SchedulerPriority.background;
      case 'user-visible':
      default:
        return SchedulerPriority.userVisible;
    }
  }
}

/// Configuration for a [BusyPeriodScheduler].
class SchedulerConfig {
  /// Maximum cooperative busy period before the scheduler yields to idle.
  final Duration maxBusyPeriod;

  /// Minimum idle gap between two busy periods.
  final Duration idlePeriod;

  /// Idle callback budget (`timeRemaining()` starts at this value).
  final Duration idleCallbackBudget;

  /// Age after which a waiting lower-priority task is boosted.
  final Duration starvationTimeout;

  /// Number of higher-priority tasks allowed ahead of a waiting task before it
  /// is boosted to avoid starvation.
  final int maxPriorityBurst;

  /// Cap on microtasks drained in one checkpoint (remaining ones run at the
  /// next checkpoint, preventing a microtask flood from blocking timers).
  final int maxMicrotasksPerCheckpoint;

  /// Number of history entries retained (oldest are discarded).
  final int historyLimit;

  /// Cap on steps per [BusyPeriodScheduler.pump] call.
  final int maxStepsPerPump;

  const SchedulerConfig({
    this.maxBusyPeriod = const Duration(milliseconds: 50),
    this.idlePeriod = const Duration(milliseconds: 50),
    this.idleCallbackBudget = const Duration(milliseconds: 50),
    this.starvationTimeout = const Duration(milliseconds: 250),
    this.maxPriorityBurst = 4,
    this.maxMicrotasksPerCheckpoint = 4096,
    this.historyLimit = 256,
    this.maxStepsPerPump = 10000,
  });
}

/// Time source + wakeup timer abstraction for [BusyPeriodScheduler].
abstract class SchedulerClock {
  /// Current scheduler time (monotonic elapsed duration).
  Duration get now;

  /// Schedules [callback] after [delay]; returns an opaque handle passed to
  /// [cancel].
  Object schedule(Duration delay, void Function() callback);

  /// Cancels a handle returned by [schedule].
  void cancel(Object handle);
}

/// Wall-clock [SchedulerClock] backed by a `Stopwatch` and `Timer`.
class SystemSchedulerClock implements SchedulerClock {
  final Stopwatch _stopwatch = Stopwatch()..start();

  @override
  Duration get now => _stopwatch.elapsed;

  @override
  Object schedule(Duration delay, void Function() callback) {
    final clamped = delay.isNegative ? Duration.zero : delay;
    return Timer(clamped, callback);
  }

  @override
  void cancel(Object handle) {
    if (handle is Timer) handle.cancel();
  }
}

class _ManualTimer {
  final Duration dueAt;
  final int sequence;
  final void Function() callback;
  bool cancelled = false;

  _ManualTimer(this.dueAt, this.sequence, this.callback);
}

/// Controllable fake clock with manually advanced time and timers.
///
/// `advance` fires due timers in due-time / insertion order, including timers
/// scheduled from inside callbacks.  Calling it from inside a callback is safe
/// and never moves time backwards.
class ManualSchedulerClock implements SchedulerClock {
  Duration _now;
  int _sequence = 0;
  final List<_ManualTimer> _timers = <_ManualTimer>[];

  ManualSchedulerClock({Duration startAt = Duration.zero}) : _now = startAt;

  @override
  Duration get now => _now;

  /// Number of currently scheduled (not cancelled) timers.
  int get pendingTimerCount => _timers.where((t) => !t.cancelled).length;

  @override
  Object schedule(Duration delay, void Function() callback) {
    final delta = delay.isNegative ? Duration.zero : delay;
    final timer = _ManualTimer(_now + delta, _sequence++, callback);
    _timers.add(timer);
    return timer;
  }

  @override
  void cancel(Object handle) {
    if (handle is _ManualTimer) handle.cancelled = true;
  }

  /// Advances time by [duration], firing every timer due up to the new time.
  void advance(Duration duration) {
    if (duration.isNegative) {
      throw ArgumentError.value(duration, 'duration', 'must not be negative');
    }
    var target = _now + duration;
    while (true) {
      _ManualTimer? next;
      for (final timer in _timers) {
        if (timer.cancelled) continue;
        if (timer.dueAt > target) continue;
        if (next == null ||
            timer.dueAt < next.dueAt ||
            (timer.dueAt == next.dueAt && timer.sequence < next.sequence)) {
          next = timer;
        }
      }
      if (next == null) break;
      _timers.remove(next);
      if (next.dueAt > _now) _now = next.dueAt;
      next.callback();
      if (_now > target) target = _now;
    }
    _timers.removeWhere((t) => t.cancelled);
    if (target > _now) _now = target;
  }

  /// Alias for [advance].
  void elapse(Duration duration) => advance(duration);
}

/// Kind of entry recorded in [BusyPeriodScheduler.history].
enum SchedulerHistoryKind {
  microtask,
  task,
  idleCallback,
  busyStart,
  busyEnd,
  idleStart,
  idleEnd,
  cancel,
  pause,
  resume,
  error,
}

/// Immutable history record.
class SchedulerHistoryEntry {
  final SchedulerHistoryKind kind;
  final Duration timestamp;
  final SchedulerPriority? priority;
  final String? label;
  final Duration? duration;
  final bool? didTimeout;
  final String? detail;

  const SchedulerHistoryEntry({
    required this.kind,
    required this.timestamp,
    this.priority,
    this.label,
    this.duration,
    this.didTimeout,
    this.detail,
  });

  Map<String, Object?> toJson() => <String, Object?>{
        'kind': kind.name,
        'timestampMs': timestamp.inMicroseconds / 1000.0,
        if (priority != null) 'priority': priority!.wireName,
        if (label != null) 'label': label,
        if (duration != null) 'durationMs': duration!.inMicroseconds / 1000.0,
        if (didTimeout != null) 'didTimeout': didTimeout,
        if (detail != null) 'detail': detail,
      };

  @override
  String toString() =>
      'SchedulerHistoryEntry(${kind.name}, t=${timestamp.inMilliseconds}ms'
      '${priority == null ? '' : ', ${priority!.wireName}'}'
      '${label == null ? '' : ', $label'})';
}

/// Deadline handed to `requestIdleCallback` callbacks.
class SchedulerIdleDeadline {
  final bool didTimeout;
  final Duration _start;
  final Duration _deadlineAt;
  final SchedulerClock _clock;

  const SchedulerIdleDeadline({
    required this.didTimeout,
    required Duration start,
    required Duration deadlineAt,
    required SchedulerClock clock,
  })  : _start = start,
        _deadlineAt = deadlineAt,
        _clock = clock;

  /// Remaining budget in milliseconds (0 when already expired/timed out).
  double timeRemaining() {
    if (didTimeout) return 0.0;
    final remaining = _deadlineAt - _clock.now;
    if (remaining.isNegative) return 0.0;
    return remaining.inMicroseconds / 1000.0;
  }

  /// Remaining budget as a [Duration].
  Duration get timeRemainingDuration {
    if (didTimeout) return Duration.zero;
    final remaining = _deadlineAt - _clock.now;
    return remaining.isNegative ? Duration.zero : remaining;
  }

  /// Configured budget length for this idle turn.
  Duration get budget => didTimeout ? Duration.zero : _deadlineAt - _start;

  @override
  String toString() =>
      'SchedulerIdleDeadline(didTimeout: $didTimeout, '
      'timeRemaining: ${timeRemaining().toStringAsFixed(1)}ms)';
}

/// Handle returned for queued tasks, timers, microtasks and idle callbacks.
class SchedulerHandle {
  final int id;
  final String? label;
  bool _cancelled = false;
  bool _completed = false;
  bool Function()? _onCancel;

  SchedulerHandle._(this.id, this.label, this._onCancel);

  bool get isCancelled => _cancelled;
  bool get isCompleted => _completed;

  /// Cancels the entry if it has not started yet. Returns true when cancelled.
  bool cancel() {
    if (_cancelled || _completed) return false;
    final callback = _onCancel;
    if (callback == null) return false;
    final didCancel = callback();
    if (didCancel) _cancelled = true;
    return didCancel;
  }

  @override
  String toString() =>
      'SchedulerHandle($id${label == null ? '' : ', $label'}, '
      'cancelled: $_cancelled, completed: $_completed)';
}

/// Snapshot of scheduler counters and busy/idle measurements.
class SchedulerMetrics {
  final int tasksPosted;
  final int tasksRun;
  final int microtasksRun;
  final int idleCallbacksRun;
  final int cancelled;
  final int starvationBoosts;
  final int busyPeriodCount;
  final int idlePeriodCount;
  final int wakeups;
  final int peakQueueLength;
  final int errorCount;
  final int currentQueueLength;
  final Duration totalBusyTime;
  final Duration totalIdleTime;
  final Duration maxBusyPeriodObserved;
  final Duration lastBusyPeriod;
  final Duration lastIdlePeriod;
  final Map<SchedulerPriority, int> tasksRunByPriority;

  const SchedulerMetrics({
    this.tasksPosted = 0,
    this.tasksRun = 0,
    this.microtasksRun = 0,
    this.idleCallbacksRun = 0,
    this.cancelled = 0,
    this.starvationBoosts = 0,
    this.busyPeriodCount = 0,
    this.idlePeriodCount = 0,
    this.wakeups = 0,
    this.peakQueueLength = 0,
    this.errorCount = 0,
    this.currentQueueLength = 0,
    this.totalBusyTime = Duration.zero,
    this.totalIdleTime = Duration.zero,
    this.maxBusyPeriodObserved = Duration.zero,
    this.lastBusyPeriod = Duration.zero,
    this.lastIdlePeriod = Duration.zero,
    this.tasksRunByPriority = const <SchedulerPriority, int>{},
  });

  Map<String, Object?> toJson() => <String, Object?>{
        'tasksPosted': tasksPosted,
        'tasksRun': tasksRun,
        'microtasksRun': microtasksRun,
        'idleCallbacksRun': idleCallbacksRun,
        'cancelled': cancelled,
        'starvationBoosts': starvationBoosts,
        'busyPeriodCount': busyPeriodCount,
        'idlePeriodCount': idlePeriodCount,
        'wakeups': wakeups,
        'peakQueueLength': peakQueueLength,
        'errorCount': errorCount,
        'currentQueueLength': currentQueueLength,
        'totalBusyMs': totalBusyTime.inMicroseconds / 1000.0,
        'totalIdleMs': totalIdleTime.inMicroseconds / 1000.0,
        'maxBusyPeriodObservedMs':
            maxBusyPeriodObserved.inMicroseconds / 1000.0,
        'lastBusyPeriodMs': lastBusyPeriod.inMicroseconds / 1000.0,
        'lastIdlePeriodMs': lastIdlePeriod.inMicroseconds / 1000.0,
        'tasksRunByPriority': <String, int>{
          for (final entry in tasksRunByPriority.entries)
            entry.key.wireName: entry.value,
        },
      };
}

class _MicrotaskEntry {
  final SchedulerHandle handle;
  final void Function() callback;

  _MicrotaskEntry(this.handle, this.callback);
}

class _TaskEntry {
  final SchedulerHandle handle;
  final void Function() callback;
  final SchedulerPriority priority;
  final Duration dueAt;
  final Duration enqueuedAt;
  final int sequence;
  int deferrals = 0;

  _TaskEntry({
    required this.handle,
    required this.callback,
    required this.priority,
    required this.dueAt,
    required this.enqueuedAt,
    required this.sequence,
  });
}

class _IdleEntry {
  final SchedulerHandle handle;
  final void Function(SchedulerIdleDeadline deadline) callback;
  final Duration? timeout;
  final Duration enqueuedAt;
  final int sequence;

  _IdleEntry({
    required this.handle,
    required this.callback,
    required this.timeout,
    required this.enqueuedAt,
    required this.sequence,
  });

  Duration? get timeoutAt => timeout == null ? null : enqueuedAt + timeout!;
}

/// Deterministic cooperative busy-period idle scheduler.
class BusyPeriodScheduler {
  final SchedulerConfig config;
  final SchedulerClock clock;

  /// Optional callback invoked when a scheduled callback throws.
  void Function(Object error, StackTrace stack, String? label)? onError;

  final Queue<_MicrotaskEntry> _microtasks = Queue<_MicrotaskEntry>();
  final List<_TaskEntry> _tasks = <_TaskEntry>[];
  final List<_IdleEntry> _idles = <_IdleEntry>[];
  final List<SchedulerHistoryEntry> _history = <SchedulerHistoryEntry>[];
  final List<Object> _errors = <Object>[];

  int _sequence = 0;
  int _nextHandleId = 1;

  Object? _wakeupHandle;
  bool _wakeupScheduled = false;
  bool _processing = false;
  bool _paused = false;
  bool _disposed = false;

  Duration? _busyStart;
  Duration? _idleStart;
  Duration? _nextBusyAllowedAt;
  bool _inIdlePeriod = false;
  Duration? _idleTurnEnd;

  int _tasksPosted = 0;
  int _tasksRun = 0;
  int _microtasksRun = 0;
  int _idleCallbacksRun = 0;
  int _cancelled = 0;
  int _starvationBoosts = 0;
  int _busyPeriodCount = 0;
  int _idlePeriodCount = 0;
  int _wakeups = 0;
  int _peakQueueLength = 0;
  int _errorCount = 0;
  Duration _totalBusyTime = Duration.zero;
  Duration _totalIdleTime = Duration.zero;
  Duration _maxBusyObserved = Duration.zero;
  Duration _lastBusyPeriod = Duration.zero;
  Duration _lastIdlePeriod = Duration.zero;
  final Map<SchedulerPriority, int> _runByPriority =
      <SchedulerPriority, int>{};

  BusyPeriodScheduler({
    this.config = const SchedulerConfig(),
    SchedulerClock? clock,
    this.onError,
  }) : clock = clock ?? SystemSchedulerClock();

  bool get isPaused => _paused;
  bool get isDisposed => _disposed;
  bool get isBusy => _busyStart != null;
  bool get inIdlePeriod => _inIdlePeriod;
  bool get isProcessing => _processing;

  /// True when there is any pending microtask, task, timer or idle callback.
  bool get hasPendingWork =>
      !_disposed &&
      (_microtasks.isNotEmpty ||
          _tasks.isNotEmpty ||
          _idles.isNotEmpty);

  /// Number of queued task/timer entries.
  int get pendingTaskCount => _tasks.length;

  /// Number of queued idle callbacks.
  int get pendingIdleCount => _idles.length;

  /// Number of queued microtasks.
  int get pendingMicrotaskCount => _microtasks.length;

  /// Recent errors captured from callbacks.
  List<Object> get errors => List<Object>.unmodifiable(_errors);

  /// Bounded execution/transition history.
  List<SchedulerHistoryEntry> get history =>
      List<SchedulerHistoryEntry>.unmodifiable(_history);

  /// Immutable metrics snapshot.
  SchedulerMetrics get metrics => SchedulerMetrics(
        tasksPosted: _tasksPosted,
        tasksRun: _tasksRun,
        microtasksRun: _microtasksRun,
        idleCallbacksRun: _idleCallbacksRun,
        cancelled: _cancelled,
        starvationBoosts: _starvationBoosts,
        busyPeriodCount: _busyPeriodCount,
        idlePeriodCount: _idlePeriodCount,
        wakeups: _wakeups,
        peakQueueLength: _peakQueueLength,
        errorCount: _errorCount,
        currentQueueLength: _microtasks.length + _tasks.length + _idles.length,
        totalBusyTime: _totalBusyTime,
        totalIdleTime: _totalIdleTime,
        maxBusyPeriodObserved: _maxBusyObserved,
        lastBusyPeriod: _lastBusyPeriod,
        lastIdlePeriod: _lastIdlePeriod,
        tasksRunByPriority: Map<SchedulerPriority, int>.unmodifiable(
          <SchedulerPriority, int>{
            for (final priority in SchedulerPriority.values)
              priority: _runByPriority[priority] ?? 0,
          },
        ),
      );

  // -------------------------------------------------------------------------
  // Public scheduling API
  // -------------------------------------------------------------------------

  /// Posts a runnable task.  `delay` is optional and defaults to immediate.
  SchedulerHandle postTask(
    void Function() callback, {
    SchedulerPriority priority = SchedulerPriority.userVisible,
    String? label,
    Duration delay = Duration.zero,
  }) {
    _ensureNotDisposed();
    final now = clock.now;
    final safeDelay = delay.isNegative ? Duration.zero : delay;
    final entry = _TaskEntry(
      handle: _makeHandle(label),
      callback: callback,
      priority: priority,
      dueAt: now + safeDelay,
      enqueuedAt: now,
      sequence: _sequence++,
    );
    entry.handle._onCancel = () => _cancelTask(entry);
    _tasks.add(entry);
    _tasksPosted++;
    _updatePeak();
    _scheduleWakeup();
    return entry.handle;
  }

  /// Schedules a one-shot timer callback after [delay].
  SchedulerHandle scheduleTimer(
    Duration delay,
    void Function() callback, {
    SchedulerPriority priority = SchedulerPriority.userVisible,
    String? label,
  }) =>
      postTask(callback, priority: priority, label: label, delay: delay);

  /// Queues a microtask drained before the next task/idle callback.
  SchedulerHandle queueMicrotask(
    void Function() callback, {
    String? label,
  }) =>
      scheduleMicrotask(callback, label: label);

  /// Alias for [queueMicrotask].
  SchedulerHandle scheduleMicrotask(
    void Function() callback, {
    String? label,
  }) {
    _ensureNotDisposed();
    final entry = _MicrotaskEntry(_makeHandle(label), callback);
    entry.handle._onCancel = () => _cancelMicrotask(entry);
    _microtasks.add(entry);
    _scheduleWakeup();
    return entry.handle;
  }

  /// Queues an idle callback.
  SchedulerHandle requestIdleCallback(
    void Function(SchedulerIdleDeadline deadline) callback, {
    Duration? timeout,
    String? label,
  }) {
    _ensureNotDisposed();
    final entry = _IdleEntry(
      handle: _makeHandle(label),
      callback: callback,
      timeout: timeout,
      enqueuedAt: clock.now,
      sequence: _sequence++,
    );
    entry.handle._onCancel = () => _cancelIdle(entry);
    _idles.add(entry);
    _updatePeak();
    _scheduleWakeup();
    return entry.handle;
  }

  /// Alias for [requestIdleCallback].
  SchedulerHandle scheduleIdleCallback(
    void Function(SchedulerIdleDeadline deadline) callback, {
    Duration? timeout,
    String? label,
  }) =>
      requestIdleCallback(callback, timeout: timeout, label: label);

  // -------------------------------------------------------------------------
  // State control
  // -------------------------------------------------------------------------

  /// Pauses processing. Pending work (including due tasks) is preserved.
  void pause() {
    _ensureNotDisposed();
    if (_paused) return;
    _paused = true;
    _cancelWakeup();
    _recordHistory(SchedulerHistoryKind.pause);
  }

  /// Resumes processing and schedules a wakeup for pending work.
  void resume() {
    _ensureNotDisposed();
    if (!_paused) return;
    _paused = false;
    _recordHistory(SchedulerHistoryKind.resume);
    _scheduleWakeup();
  }

  /// Processes immediately runnable work until only future/blocked work
  /// remains. Returns the number of steps executed.
  int pump({int? maxSteps}) {
    if (_disposed || _paused) return 0;
    if (_processing) {
      return 0;
    }
    _cancelWakeup();
    _processing = true;
    var steps = 0;
    final limit = maxSteps ?? config.maxStepsPerPump;
    try {
      while (steps < limit && !_disposed && !_paused) {
        if (!_stepOnce()) break;
        steps++;
      }
    } finally {
      _processing = false;
    }
    if (!_disposed && !_paused) _scheduleWakeup();
    return steps;
  }

  /// Cancels all pending work and prevents further scheduling.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cancelWakeup();
    for (final entry in _microtasks) {
      if (!entry.handle._cancelled && !entry.handle._completed) {
        entry.handle._cancelled = true;
        _cancelled++;
      }
    }
    for (final entry in _tasks) {
      if (!entry.handle._cancelled && !entry.handle._completed) {
        entry.handle._cancelled = true;
        _cancelled++;
      }
    }
    for (final entry in _idles) {
      if (!entry.handle._cancelled && !entry.handle._completed) {
        entry.handle._cancelled = true;
        _cancelled++;
      }
    }
    _microtasks.clear();
    _tasks.clear();
    _idles.clear();
    _busyStart = null;
    _idleStart = null;
    _nextBusyAllowedAt = null;
    _inIdlePeriod = false;
    _idleTurnEnd = null;
  }

  // -------------------------------------------------------------------------
  // Internals
  // -------------------------------------------------------------------------

  SchedulerHandle _makeHandle(String? label) {
    final handle = SchedulerHandle._(_nextHandleId++, label, null);
    return handle;
  }

  void _ensureNotDisposed() {
    if (_disposed) throw StateError('BusyPeriodScheduler has been disposed');
  }

  int get _queueLength => _microtasks.length + _tasks.length + _idles.length;

  void _updatePeak() {
    final length = _queueLength;
    if (length > _peakQueueLength) _peakQueueLength = length;
  }

  bool _cancelMicrotask(_MicrotaskEntry entry) {
    if (!_microtasks.remove(entry)) return false;
    _cancelled++;
    _recordHistory(
      SchedulerHistoryKind.cancel,
      label: entry.handle.label,
      detail: 'microtask',
    );
    _scheduleWakeup();
    return true;
  }

  bool _cancelTask(_TaskEntry entry) {
    if (!_tasks.remove(entry)) return false;
    _cancelled++;
    _recordHistory(
      SchedulerHistoryKind.cancel,
      priority: entry.priority,
      label: entry.handle.label,
      detail: 'task',
    );
    _scheduleWakeup();
    return true;
  }

  bool _cancelIdle(_IdleEntry entry) {
    if (!_idles.remove(entry)) return false;
    _cancelled++;
    _recordHistory(
      SchedulerHistoryKind.cancel,
      label: entry.handle.label,
      detail: 'idleCallback',
    );
    _scheduleWakeup();
    return true;
  }

  void _recordHistory(
    SchedulerHistoryKind kind, {
    SchedulerPriority? priority,
    String? label,
    Duration? duration,
    bool? didTimeout,
    String? detail,
  }) {
    _history.add(SchedulerHistoryEntry(
      kind: kind,
      timestamp: _disposed ? Duration.zero : clock.now,
      priority: priority,
      label: label,
      duration: duration,
      didTimeout: didTimeout,
      detail: detail,
    ));
    final overflow = _history.length - config.historyLimit;
    if (overflow > 0) _history.removeRange(0, overflow);
  }

  void _recordError(Object error, StackTrace stack, String? label) {
    _errors.add(error);
    if (_errors.length > config.historyLimit) {
      _errors.removeRange(0, _errors.length - config.historyLimit);
    }
    _errorCount++;
    _recordHistory(
      SchedulerHistoryKind.error,
      label: label,
      detail: '$error',
    );
    try {
      onError?.call(error, stack, label);
    } catch (_) {}
  }

  void _cancelWakeup() {
    final handle = _wakeupHandle;
    _wakeupHandle = null;
    final wasScheduled = _wakeupScheduled;
    _wakeupScheduled = false;
    if (wasScheduled && handle != null) {
      try {
        clock.cancel(handle);
      } catch (_) {}
    }
  }

  void _scheduleWakeup() {
    if (_disposed || _paused || _processing) return;
    _cancelWakeup();
    final nextAt = _nextWakeupTime();
    if (nextAt == null) return;
    final now = clock.now;
    var delay = nextAt - now;
    if (delay.isNegative) delay = Duration.zero;
    try {
      final handle = clock.schedule(delay, _onWakeup);
      _wakeupHandle = handle;
      _wakeupScheduled = true;
    } catch (_) {
      _wakeupHandle = null;
      _wakeupScheduled = false;
    }
  }

  void _onWakeup() {
    _wakeupHandle = null;
    _wakeupScheduled = false;
    if (_disposed || _paused) return;
    if (_processing) return;
    _wakeups++;
    pump();
  }

  Duration? _nextWakeupTime() {
    final now = clock.now;
    if (_microtasks.isNotEmpty) return now;

    Duration? earliest;
    void consider(Duration at) {
      if (earliest == null || at < earliest!) earliest = at;
    }

    for (final entry in _idles) {
      if (entry.handle._cancelled || entry.handle._completed) continue;
      consider(now);
      final timeoutAt = entry.timeoutAt;
      if (timeoutAt != null) consider(timeoutAt);
    }
    for (final task in _tasks) {
      if (task.handle._cancelled || task.handle._completed) continue;
      var due = task.dueAt;
      final allowed = _nextBusyAllowedAt;
      if (_inIdlePeriod && allowed != null && due < allowed) due = allowed;
      consider(due);
    }
    if (earliest != null && earliest! < now) return now;
    return earliest;
  }

  bool _stepOnce() {
    if (_disposed || _paused) return false;

    // 1. Microtask checkpoint runs before any task/idle callback.
    if (_microtasks.isNotEmpty) {
      _drainMicrotasks();
      return true;
    }

    var now = clock.now;

    // 2. If nothing is pending, close any open busy/idle tracking period.
    if (!hasPendingWork) {
      if (_busyStart != null) _endBusyPeriod(now);
      if (_inIdlePeriod) _endIdlePeriod(now);
      return false;
    }

    // 3. Close a busy period that exhausted its cooperative budget or has no
    //    due tasks left; yield an idle period before the next busy period.
    if (_busyStart != null) {
      final elapsed = now - _busyStart!;
      final hasDueTask = _hasDueTask(now);
      if (elapsed >= config.maxBusyPeriod) {
        _endBusyPeriod(now);
        // Yield an idle period only when due work was queued behind the
        // exhausted budget. Future timers/idle callbacks should keep their own
        // due times instead of being pushed out by the idle gap.
        if (hasDueTask) _beginIdlePeriod(now);
        return true;
      }
      if (!hasDueTask) {
        _endBusyPeriod(now);
        return true;
      }
    }

    // 4. End an elapsed idle period.
    if (_inIdlePeriod) {
      final allowed = _nextBusyAllowedAt;
      if (allowed == null || now >= allowed) {
        _endIdlePeriod(now);
        return true;
      }
    }

    now = clock.now;

    // 5. Expired idle callbacks (didTimeout: true) run even with tasks queued.
    final expiredIdle = _takeExpiredIdle(now);
    if (expiredIdle != null) {
      _runIdleCallback(expiredIdle, now, didTimeout: true);
      return true;
    }

    // 6. Regular due tasks (blocked while an idle period is active).
    final tasksAllowed = !_inIdlePeriod ||
        (_nextBusyAllowedAt != null && now >= _nextBusyAllowedAt!);
    if (tasksAllowed) {
      final due = <_TaskEntry>[
        for (final task in _tasks)
          if (!task.handle._cancelled &&
              !task.handle._completed &&
              task.dueAt <= now)
            task,
      ];
      if (due.isNotEmpty) {
        if (_busyStart == null) _beginBusyPeriod(now);
        final selected = _selectTask(due, now);
        for (final other in due) {
          if (identical(other, selected)) continue;
          if (selected.priority.order < other.priority.order) {
            other.deferrals++;
          }
        }
        _tasks.remove(selected);
        _runTask(selected, now, starved: _isStarved(selected, now));
        return true;
      }
    }

    // 7. Idle callbacks run when no regular task is due, or during the idle
    //    period between busy periods.
    if (_canRunIdle(now)) {
      final idle = _takeNextIdle();
      if (idle != null) {
        _runIdleCallback(idle, now, didTimeout: false);
        return true;
      }
    }

    return false;
  }

  bool _hasDueTask(Duration now) {
    for (final task in _tasks) {
      if (task.handle._cancelled || task.handle._completed) continue;
      if (task.dueAt <= now) return true;
    }
    return false;
  }

  bool _canRunIdle(Duration now) {
    if (_idles.isEmpty) return false;
    var hasDueTask = false;
    for (final task in _tasks) {
      if (task.handle._cancelled || task.handle._completed) continue;
      if (task.dueAt <= now) {
        hasDueTask = true;
        break;
      }
    }
    if (_inIdlePeriod) return true;
    if (_busyStart != null) return false;
    return !hasDueTask;
  }

  void _drainMicrotasks() {
    var count = 0;
    final limit = config.maxMicrotasksPerCheckpoint;
    while (_microtasks.isNotEmpty && count < limit) {
      final entry = _microtasks.removeFirst();
      count++;
      if (entry.handle._cancelled || entry.handle._completed) continue;
      entry.handle._completed = true;
      _microtasksRun++;
      final start = clock.now;
      try {
        entry.callback();
      } catch (e, st) {
        _recordError(e, st, entry.handle.label);
      }
      final duration = clock.now - start;
      _recordHistory(
        SchedulerHistoryKind.microtask,
        label: entry.handle.label,
        duration: duration,
      );
    }
  }

  bool _isStarved(_TaskEntry task, Duration now) {
    if (task.deferrals >= config.maxPriorityBurst) return true;
    if (config.starvationTimeout > Duration.zero &&
        now - task.enqueuedAt >= config.starvationTimeout) {
      return true;
    }
    return false;
  }

  _TaskEntry _selectTask(List<_TaskEntry> due, Duration now) {
    int effective(_TaskEntry task) =>
        _isStarved(task, now) ? -1 : task.priority.order;
    due.sort((a, b) {
      final cmp = effective(a).compareTo(effective(b));
      if (cmp != 0) return cmp;
      final dueCmp = a.dueAt.compareTo(b.dueAt);
      if (dueCmp != 0) return dueCmp;
      return a.sequence.compareTo(b.sequence);
    });
    return due.first;
  }

  void _runTask(_TaskEntry task, Duration now, {required bool starved}) {
    if (task.handle._cancelled || task.handle._completed) return;
    task.handle._completed = true;
    if (starved && task.priority != SchedulerPriority.userBlocking) {
      _starvationBoosts++;
    }
    _tasksRun++;
    _runByPriority[task.priority] = (_runByPriority[task.priority] ?? 0) + 1;
    final start = clock.now;
    try {
      task.callback();
    } catch (e, st) {
      _recordError(e, st, task.handle.label);
    }
    final duration = clock.now - start;
    _recordHistory(
      SchedulerHistoryKind.task,
      priority: task.priority,
      label: task.handle.label,
      duration: duration,
    );
  }

  _IdleEntry? _takeExpiredIdle(Duration now) {
    _IdleEntry? chosen;
    for (final entry in _idles) {
      if (entry.handle._cancelled || entry.handle._completed) continue;
      final timeoutAt = entry.timeoutAt;
      if (timeoutAt == null || now < timeoutAt) continue;
      if (chosen == null || entry.sequence < chosen.sequence) chosen = entry;
    }
    if (chosen != null) _idles.remove(chosen);
    return chosen;
  }

  _IdleEntry? _takeNextIdle() {
    _IdleEntry? chosen;
    for (final entry in _idles) {
      if (entry.handle._cancelled || entry.handle._completed) continue;
      if (chosen == null ||
          entry.sequence < chosen.sequence ||
          (entry.sequence == chosen.sequence &&
              entry.enqueuedAt < chosen.enqueuedAt)) {
        chosen = entry;
      }
    }
    if (chosen != null) _idles.remove(chosen);
    return chosen;
  }

  void _runIdleCallback(_IdleEntry entry, Duration now,
      {required bool didTimeout}) {
    if (entry.handle._cancelled || entry.handle._completed) return;
    entry.handle._completed = true;
    _idleCallbacksRun++;
    final start = clock.now;
    late final SchedulerIdleDeadline deadline;
    if (didTimeout) {
      deadline = SchedulerIdleDeadline(
        didTimeout: true,
        start: start,
        deadlineAt: start,
        clock: clock,
      );
    } else {
      var budgetEnd = start + config.idleCallbackBudget;
      if (_inIdlePeriod && _nextBusyAllowedAt != null) {
        if (_nextBusyAllowedAt! < budgetEnd) budgetEnd = _nextBusyAllowedAt!;
      }
      final currentTurnEnd = _idleTurnEnd;
      if (currentTurnEnd == null || start >= currentTurnEnd) {
        _idleTurnEnd = budgetEnd;
      } else if (currentTurnEnd < budgetEnd) {
        budgetEnd = currentTurnEnd;
      }
      deadline = SchedulerIdleDeadline(
        didTimeout: false,
        start: start,
        deadlineAt: budgetEnd,
        clock: clock,
      );
      _idleTurnEnd = budgetEnd;
    }
    try {
      entry.callback(deadline);
    } catch (e, st) {
      _recordError(e, st, entry.handle.label);
    }
    final duration = clock.now - start;
    _recordHistory(
      SchedulerHistoryKind.idleCallback,
      label: entry.handle.label,
      duration: duration,
      didTimeout: didTimeout,
    );
    if (!didTimeout && _idleTurnEnd != null && clock.now >= _idleTurnEnd!) {
      _idleTurnEnd = null;
    }
  }

  void _beginBusyPeriod(Duration now) {
    if (_idleStart != null) _endIdlePeriod(now);
    _busyStart = now;
    _idleTurnEnd = null;
    _recordHistory(SchedulerHistoryKind.busyStart);
  }

  void _endBusyPeriod(Duration now) {
    final start = _busyStart;
    if (start == null) return;
    var duration = now - start;
    if (duration.isNegative) duration = Duration.zero;
    _busyStart = null;
    _busyPeriodCount++;
    _lastBusyPeriod = duration;
    _totalBusyTime += duration;
    if (duration > _maxBusyObserved) _maxBusyObserved = duration;
    _recordHistory(
      SchedulerHistoryKind.busyEnd,
      duration: duration,
    );
  }

  void _beginIdlePeriod(Duration now) {
    _idleStart = now;
    _inIdlePeriod = true;
    _nextBusyAllowedAt = now + config.idlePeriod;
    _idleTurnEnd = null;
    _recordHistory(SchedulerHistoryKind.idleStart);
  }

  void _endIdlePeriod(Duration now) {
    final start = _idleStart;
    if (start == null) {
      _inIdlePeriod = false;
      _nextBusyAllowedAt = null;
      _idleTurnEnd = null;
      return;
    }
    var duration = now - start;
    if (duration.isNegative) duration = Duration.zero;
    _idleStart = null;
    _inIdlePeriod = false;
    _nextBusyAllowedAt = null;
    _idleTurnEnd = null;
    _idlePeriodCount++;
    _lastIdlePeriod = duration;
    _totalIdleTime += duration;
    _recordHistory(
      SchedulerHistoryKind.idleEnd,
      duration: duration,
    );
  }
}
