// Bounded concurrent subresource scheduler used by the page/network pipeline.
//
// Features:
//  - global concurrency cap and per-host (origin-host) cap
//  - stable result ordering for `scheduleAll` independent of completion order
//  - cancellation token support: queued work never starts and in-flight
//    waiters fail promptly with [SubresourceCancelledException]
//  - fail-soft per-task error/cancel fallbacks
//  - instrumentation counters (scheduled/started/completed/failed/cancelled,
//    active/pending, peak global concurrency and peak per-host concurrency)

import 'dart:async';

/// Thrown when a scheduled task (or a request gated by it) is cancelled.
class SubresourceCancelledException implements Exception {
  final String? reason;

  const SubresourceCancelledException([this.reason]);

  @override
  String toString() => reason == null
      ? 'SubresourceCancelledException'
      : 'SubresourceCancelledException: $reason';
}

/// Cooperative cancellation token shared by a page load / navigation scope.
class SubresourceCancelToken {
  bool _cancelled = false;
  final Completer<void> _cancelledCompleter = Completer<void>();

  bool get isCancelled => _cancelled;
  Future<void> get whenCancelled => _cancelledCompleter.future;

  void cancel([String? reason]) {
    if (_cancelled) return;
    _cancelled = true;
    if (!_cancelledCompleter.isCompleted) _cancelledCompleter.complete();
  }

  void throwIfCancelled() {
    if (_cancelled) throw const SubresourceCancelledException();
  }
}

/// Immutable snapshot of scheduler counters.
class SubresourceSchedulerStats {
  final int maxConcurrency;
  final int perHostConcurrency;
  final int scheduled;
  final int started;
  final int completed;
  final int failed;
  final int cancelled;
  final int active;
  final int pending;
  final int peakConcurrency;
  final Map<String, int> peakPerHost;

  const SubresourceSchedulerStats({
    required this.maxConcurrency,
    required this.perHostConcurrency,
    required this.scheduled,
    required this.started,
    required this.completed,
    required this.failed,
    required this.cancelled,
    required this.active,
    required this.pending,
    required this.peakConcurrency,
    required this.peakPerHost,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'maxConcurrency': maxConcurrency,
        'perHostConcurrency': perHostConcurrency,
        'scheduled': scheduled,
        'started': started,
        'completed': completed,
        'failed': failed,
        'cancelled': cancelled,
        'active': active,
        'pending': pending,
        'peakConcurrency': peakConcurrency,
        'peakPerHost': peakPerHost,
      };

  @override
  String toString() => 'SubresourceSchedulerStats(scheduled: $scheduled, '
      'started: $started, completed: $completed, failed: $failed, '
      'cancelled: $cancelled, active: $active, pending: $pending, '
      'peakConcurrency: $peakConcurrency)';
}

class _ScheduledTask<T> {
  final String host;
  final Future<T> Function() task;
  final Completer<T> completer;
  final SubresourceCancelToken? token;
  bool started = false;
  bool cancelled = false;
  bool done = false;
  bool slotReleased = false;

  _ScheduledTask({
    required this.host,
    required this.task,
    required this.completer,
    required this.token,
  });
}

/// Bounded concurrent task scheduler with per-host limits and cancellation.
class SubresourceScheduler {
  final int maxConcurrency;
  final int perHostConcurrency;
  final SubresourceCancelToken? cancelToken;

  SubresourceScheduler({
    int maxConcurrency = 8,
    int perHostConcurrency = 6,
    this.cancelToken,
  })  : maxConcurrency = maxConcurrency < 1 ? 1 : maxConcurrency,
        perHostConcurrency = perHostConcurrency < 1 ? 1 : perHostConcurrency {
    final token = cancelToken;
    if (token != null) {
      if (token.isCancelled) {
        _cancelled = true;
      } else {
        unawaited(token.whenCancelled.then((_) => cancel()));
      }
    }
  }

  final List<_ScheduledTask<dynamic>> _queue = <_ScheduledTask<dynamic>>[];
  final Set<_ScheduledTask<dynamic>> _activeTasks =
      <_ScheduledTask<dynamic>>{};
  final Map<String, int> _activePerHost = <String, int>{};
  final Map<String, int> _peakPerHost = <String, int>{};

  bool _cancelled = false;
  bool _dispatching = false;
  int _scheduled = 0;
  int _started = 0;
  int _completed = 0;
  int _failed = 0;
  int _cancelledCount = 0;
  int _active = 0;
  int _peakConcurrency = 0;

  bool get isCancelled => _cancelled;

  int get activeCount => _active;
  int get pendingCount => _queue.length;
  int get startedCount => _started;
  int get cancelledCount => _cancelledCount;
  int get peakConcurrency => _peakConcurrency;

  /// Normalizes a URL or bare host string into a per-host bucket key.
  static String hostKeyOf(String? raw) {
    final value = raw?.trim() ?? '';
    if (value.isEmpty) return '';
    if (value.contains('://')) {
      try {
        return Uri.parse(value).host.toLowerCase();
      } catch (_) {
        return value.toLowerCase();
      }
    }
    return value.toLowerCase();
  }

  SubresourceSchedulerStats get stats => SubresourceSchedulerStats(
        maxConcurrency: maxConcurrency,
        perHostConcurrency: perHostConcurrency,
        scheduled: _scheduled,
        started: _started,
        completed: _completed,
        failed: _failed,
        cancelled: _cancelledCount,
        active: _active,
        pending: _queue.length,
        peakConcurrency: _peakConcurrency,
        peakPerHost: Map<String, int>.unmodifiable(_peakPerHost),
      );

  /// Runs [task] once both the global and per-host slots are available.
  ///
  /// [host] may be a URL (the host is extracted) or a bare host key. The task
  /// receives no slot while queued; [cancelToken] (falling back to this
  /// scheduler's token) cancels pending entries and fails in-flight waiters
  /// promptly.
  Future<T> run<T>(
    Future<T> Function() task, {
    String? host,
    SubresourceCancelToken? token,
  }) {
    final effectiveToken = token ?? cancelToken;
    if (_cancelled || (effectiveToken?.isCancelled ?? false)) {
      _cancelledCount++;
      return Future<T>.error(const SubresourceCancelledException());
    }
    final completer = Completer<T>();
    final entry = _ScheduledTask<T>(
      host: hostKeyOf(host),
      task: task,
      completer: completer,
      token: effectiveToken,
    );
    _scheduled++;
    _queue.add(entry);
    if (effectiveToken != null) {
      unawaited(effectiveToken.whenCancelled.then((_) {
        if (!entry.done && !entry.cancelled) _cancelEntry(entry);
      }));
    }
    _dispatch();
    return completer.future;
  }

  /// Runs [task] with a scheduler slot for the duration of [action].
  ///
  /// Alias of [run] kept for callers that prefer explicit slot terminology.
  Future<T> withSlot<T>(
    Future<T> Function() action, {
    String? host,
    SubresourceCancelToken? token,
  }) =>
      run<T>(action, host: host, token: token);

  /// Schedules [items] with bounded concurrency and returns results in the
  /// same order as [items], regardless of completion order.
  ///
  /// [onError] / [onCancel] provide fail-soft fallbacks. When omitted, the
  /// corresponding error is propagated. Tasks are started in input order and
  /// queue fairness allows later hosts to progress past a host that is at its
  /// per-host cap.
  Future<List<R>> scheduleAll<T, R>(
    List<T> items,
    Future<R> Function(T item) task, {
    String? Function(T item)? hostOf,
    R Function(T item, Object error)? onError,
    R Function(T item)? onCancel,
    SubresourceCancelToken? token,
  }) async {
    if (items.isEmpty) return <R>[];
    final futures = <Future<R>>[];
    for (final item in items) {
      final host = hostOf?.call(item);
      final future = run<R>(() => task(item), host: host, token: token);
      futures.add(future.catchError((Object error, StackTrace stackTrace) {
        if (error is SubresourceCancelledException) {
          if (onCancel != null) return onCancel(item);
          throw error;
        }
        if (onError != null) return onError(item, error);
        throw error;
      }));
    }
    return Future.wait<R>(futures);
  }

  /// Cancels pending tasks and fails in-flight waiters. Underlying work is
  /// expected to observe its own [SubresourceCancelToken] and wind down.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final pending = _queue.toList(growable: false);
    _queue.clear();
    for (final entry in pending) {
      _cancelEntry(entry, pendingOnly: true);
    }
    final active = _activeTasks.toList(growable: false);
    for (final entry in active) {
      _cancelEntry(entry);
    }
  }

  void _cancelEntry(_ScheduledTask<dynamic> entry, {bool pendingOnly = false}) {
    if (entry.done || entry.cancelled) return;
    entry.cancelled = true;
    _cancelledCount++;
    if (!entry.completer.isCompleted) {
      entry.completer.completeError(const SubresourceCancelledException());
    }
    if (!entry.started || pendingOnly) {
      // Pending entries are removed by cancel(); a task that has not started
      // yet but was already removed from the queue is counted via _active.
      if (!entry.started) {
        final idx = _queue.indexOf(entry);
        if (idx >= 0) _queue.removeAt(idx);
        return;
      }
    }
    // Started tasks are cancelled immediately for callers. Their orphaned
    // futures keep running (and are ignored); the slot is released right away
    // because a cancelled scheduler never dispatches new work.
    _releaseActive(entry);
  }

  void _releaseActive(_ScheduledTask<dynamic> entry) {
    if (entry.slotReleased) return;
    entry.slotReleased = true;
    _activeTasks.remove(entry);
    _active--;
    if (_active < 0) _active = 0;
    final host = entry.host;
    if (host.isNotEmpty) {
      final remaining = (_activePerHost[host] ?? 0) - 1;
      if (remaining <= 0) {
        _activePerHost.remove(host);
      } else {
        _activePerHost[host] = remaining;
      }
    }
  }

  void _dispatch() {
    if (_dispatching) return;
    _dispatching = true;
    try {
      while (!_cancelled && _active < maxConcurrency) {
        _ScheduledTask<dynamic>? next;
        for (final entry in _queue) {
          if (entry.cancelled || entry.done) continue;
          final hostActive = _activePerHost[entry.host] ?? 0;
          if (hostActive < perHostConcurrency) {
            next = entry;
            break;
          }
        }
        if (next == null) break;
        _queue.remove(next);
        _start(next);
      }
    } finally {
      _dispatching = false;
    }
  }

  void _start(_ScheduledTask<dynamic> entry) {
    entry.started = true;
    _started++;
    _active++;
    _activeTasks.add(entry);
    if (_active > _peakConcurrency) _peakConcurrency = _active;
    final host = entry.host;
    if (host.isNotEmpty) {
      final nextCount = (_activePerHost[host] ?? 0) + 1;
      _activePerHost[host] = nextCount;
      final peak = _peakPerHost[host] ?? 0;
      if (nextCount > peak) _peakPerHost[host] = nextCount;
    }
    Future<dynamic> future;
    try {
      future = Future<dynamic>.sync(entry.task);
    } catch (error, stackTrace) {
      future = Future<dynamic>.error(error, stackTrace);
    }
    future.then((value) {
      _finish(entry);
      if (!entry.cancelled && !entry.completer.isCompleted) {
        _completed++;
        entry.completer.complete(value);
      }
    }, onError: (Object error, StackTrace stackTrace) {
      _finish(entry);
      if (!entry.cancelled && !entry.completer.isCompleted) {
        _failed++;
        entry.completer.completeError(error, stackTrace);
      }
    });
  }

  void _finish(_ScheduledTask<dynamic> entry) {
    if (entry.done) return;
    entry.done = true;
    _releaseActive(entry);
    _dispatch();
  }
}
