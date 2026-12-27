# Engine event loop (Flutter shell background work)

`lib/ui/engine_event_loop.dart` adapts the cooperative
`BusyPeriodScheduler` (`lib/workers/busy_period_scheduler.dart`) to the
background work that the Flutter shell (`lib/ui/home_page.dart`) performs for a
loaded page. It replaces the previous ad-hoc `Timer` for engine JS timers and
the periodic `Timer` inside `DynamicAssetLoader`.

## Architecture

```
HomePage (_BrowserHomeState)
  ├─ _BrowserEngineEventLoopBridge  → BrowserEngine.jsNextTimerMs/jsRunTimers
  ├─ pumpRequests: _pumpEngineRequestsTask   (fetch / XMLHttpRequest)
  └─ pumpDynamicAssets: _pumpDynamicAssetsTask (script / stylesheet)
                 │
                 ▼
         EngineEventLoop
           ├─ BusyPeriodScheduler (cooperative busy periods, priorities, idle callbacks)
           ├─ engine timer poll (single scheduled handle)
           ├─ coalesced request pump (user-blocking)
           ├─ coalesced dynamic-asset pump + periodic poll (user-visible)
           └─ background / idle helpers
```

### Priority mapping

| Work | Scheduler priority | Notes |
| --- | --- | --- |
| JS timer polls (`jsRunTimers`) | `user-blocking` | Single pending handle, replaced atomically |
| Fetch/XHR pump | `user-blocking` | Coalesced; re-queued if requested in flight |
| Dynamic asset pump / poll | `user-visible` | Coalesced; poll uses `loader.pollInterval` (100ms) |
| Save / deferred maintenance | `background` | `scheduleBackground` |
| Idle maintenance | idle callback | `requestIdleCallback` with optional timeout |

### JS timer polling without busy spin

1. `HomePage` calls `_eventLoop.scheduleEngineTimer()` after page load,
   interaction, navigation check and whenever a timer-backed subsystem
   changes state.
2. `EngineEventLoop` cancels the previous timer handle, reads
   `engine.jsNextTimerMs()`, and schedules a `user-blocking` scheduler timer
   with delay clamped to `[1ms, maxTimerDelay]` (60s default).
3. When the timer task runs, it calls `engine.jsRunTimers()` once, updates
   metrics, invokes `onTimersRan`, then schedules the next poll from the new
   `jsNextTimerMs()` value.
4. A zero/negative/erroneous delay never produces an immediate loop:
   zero-delay timers are floored to 1ms, negative means "no timer", and bridge
   exceptions are captured as loop errors.

Microtasks queued on the scheduler are drained before each task checkpoint,
including between timer callbacks.

### Fetch/XHR and dynamic assets

* `HomePage._pumpEngineRequests()` now only calls
  `requestRequestPump()`. The actual multi-round `jsDrainRequests` /
  `PageLoader.send` / `jsResolveRequest` logic runs in the user-blocking
  scheduler task and returns the number of requests handled for metrics.
* `_setupDynamicAssets` creates `DynamicAssetLoader` with
  `loader.start(timer: false)` and installs `_pumpDynamicAssetsTask` via
  `setDynamicAssetPump(..., interval: 100ms)`. The event loop performs an
  immediate `user-visible` pump and then periodic polls. Each pump returns the
  delta of resolved assets for metrics.
* When a pump finishes, the loop re-syncs the JS timer poll and coalesces any
  requests that arrived while it was in flight (`dirty` flag).
* Request-pump completion schedules `_saveData()` as a `background` task.

### Pause, resume and cancellation

* `HomePage` mixes in `WidgetsBindingObserver`. Lifecycle `resumed` resumes the
  loop; `inactive`/`paused`/`hidden`/`detached` pause it with reason
  `'lifecycle'`.
* Internal pages (`engine://home`, no live JS realm) pause the loop with reason
  `'inactive'`; navigating/loading a real entry or selecting a tab resumes it.
  Independent reasons allow one owner to resume without clobbering the other.
* Pausing freezes the scheduler and preserves pending timers/tasks. Resuming
  schedules the scheduler wakeup; tasks that became due during the pause run
  on the next tick.
* `EngineEventLoop.dispose()` increments an epoch, clears callback references,
  drops handles and disposes the scheduler atomically. Late async pump
  completions are ignored and cannot reschedule work or update state.
* `setDynamicAssetPump(null)` / `clearDynamicAssetPump()` increments a separate
  asset generation and cancels the poll timer/pending task, so an old loader's
  late completion cannot affect a newly configured one.

### Metrics

`EngineEventLoop.metrics` exposes `EngineEventLoopMetrics` (and `toJson()`):

* `busyPeriods` — scheduler busy-period count
* `ticks` — JS timer poll ticks executed
* `timerCallbacks` — total callbacks reported by `jsRunTimers`
* `requests` / `assets` — processed counts reported by pump callbacks
* `requestPumps` / `assetPumps` — pump invocation counts
* `idleCallbacks`, `errors`, `paused`, `disposed`
* `scheduler` — full `SchedulerMetrics` snapshot

In debug builds (`BROWSER_DEBUG=1`), `HomePage.dispose()` logs the final
metrics snapshot and event-loop errors are logged with their task label.

## Limits

* The event loop runs on the Flutter UI isolate; it cooperatively yields
  between scheduler tasks but cannot preempt a long synchronous Rust/JS call.
  The 50ms busy-period budget is enforced between tasks, not inside one.
* Network I/O (`PageLoader`) remains asynchronous and is not cancellable at
  the socket layer. Disposal ignores late results but does not abort in-flight
  requests.
* Pausing preserves pending scheduler timers relative to scheduler clock
  due times; it does not rewrite page-visible JS timer timestamps.
* `DynamicAssetLoader`'s own `pollInterval` timer is disabled in `HomePage`;
  tests and other callers that construct the loader directly keep the original
  periodic timer behavior.
* Animation/transition tickers (`_TransitionClock`) are Flutter frame-driven
  and intentionally remain outside the engine event loop. Inline frame bridge
  timers also remain independent widget-level timers.
* `EngineEventLoop` operates on one active engine/page at a time, matching the
  shell's single active `BrowserEngine`; background tabs do not get per-tab
  loops.
