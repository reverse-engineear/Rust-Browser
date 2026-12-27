# Workers and Service Workers

This directory contains the Dart-side worker runtime shared by the shell:

- `worker_protocol.dart` — JSON-framed request/response envelopes, structured
  clone approximation (JSON-safe values + `__rbBinary` typed-array encoding),
  size/depth limits and the isolate boot handshake.
- `isolate_worker.dart` — dedicated-isolate Web Worker host. Each worker owns a
  separate `BrowserEngine`/Boa realm and evaluates a WorkerGlobalScope prelude.
  Supports `postMessage`/`onmessage`/`addEventListener`, `close`,
  `setTimeout`/`setInterval` (pumped via `engine.jsRunTimers`), `importScripts`,
  classic/module scripts and isolate-local `fetch` via `dart:io`.
- `service_worker_host.dart` — host-side Service Worker lifecycle and routing:
  registration (`scriptUrl`, `scope`, `state`), `installing` → `installed` →
  `activating` → `activated` (or `redundant`), install/activate events with
  `waitUntil` tracking, `skipWaiting` (including install-time), updates,
  unregistration, scope-matched `fetch` interception returning
  `ServiceWorkerFetchResponse?`, client ↔ worker messaging, the
  `ServiceWorkerClientMessageSink` hook and an optional Cache Storage snapshot
  hook.
- `service_worker_isolate_host.dart` — separate-thread Service Worker host
  (`ServiceWorkerIsolateHost`) and `ServiceWorkerRuntime` adapter
  (`ServiceWorkerIsolateRuntime`).
- `busy_period_scheduler.dart` — deterministic cooperative busy-period / idle
  task scheduler (`BusyPeriodScheduler`) with priorities, timers, microtasks,
  `requestIdleCallback` deadlines, starvation prevention, metrics and history.

## Service Worker architecture

There are two Service Worker execution backends:

1. **Embedded engine simulation** — `BrowserEngineServiceWorkerRuntime` in
   `service_worker_host.dart` drives the Rust engine's embedded Service Worker
   simulation (`engine_js_sw_script` / `engine_js_sw_intercept`). Registration
   loads the worker through the engine's page realm `navigator.serviceWorker`
   implementation and `interceptFetch` converts the engine's
   `SwInterceptResult` into a `ServiceWorkerFetchResponse`. This path shares the
   page realm/thread and keeps the engine's own script registry.
2. **Separate-isolate backend** — `ServiceWorkerIsolateRuntime` adapts
   `ServiceWorkerIsolateHost`, which spawns a dedicated Dart `Isolate`. That
   isolate opens its own `BrowserEngine`/Boa realm (same approach as
   `IsolateWorker`), evaluates a Service Worker scope prelude, then receives
   framed `WorkerRequest`s (`install`, `activate`, `fetch`, `message`,
   `setClients`, `caches`, `terminate`, `ping`) over a `ReceivePort`. All
   traffic is encoded through `worker_protocol.dart`.

Inside the isolate the JS prelude wraps `self`/ServiceWorkerGlobalScope:

- `install`/`activate`/`fetch`/`message` events expose `waitUntil(promise)`.
  The prelude counts pending promises and records rejection as a dispatch
  error; the isolate pumps engine microtasks/jobs, timers
  (`engine.jsRunTimers`) and `dart:io`-fulfilled `fetch()` requests
  (`engine.jsDrainRequests`/`engine.jsResolveRequest`) until all `waitUntil`
  promises settle or `lifecycleTimeout` expires.
- `fetch` events receive a `Request` with URL, method, headers and body.
  `event.respondWith(promise)` captures the resolved `Response` (status,
  statusText, headers, text body and optional `bodyBase64` for binary bodies)
  and returns it to the host as a `ServiceWorkerFetchResponse`; a missing
  `respondWith`, handler error or timeout resolves to `null` so the shell can
  fall back to the network.
- `self.skipWaiting()` and `self.clients.claim()` queue `skipWaiting` /
  `clientsClaim` notifications drained via `engine.jsEval` after each
  evaluation, in addition to the flags returned with the lifecycle response.
  `ServiceWorkerIsolateRuntime` translates `skipWaiting` into
  `ServiceWorkerInstallEvent.skipWaiting()` so `ServiceWorkerHost` promotes the
  waiting worker.
- `event.source.postMessage` and `clients.matchAll()/get().postMessage` queue
  `clientMessage` notifications (`clientId`, JSON/binary-safe data). The host
  emits them on `ServiceWorkerIsolateHost.clientMessages` and invokes
  registered client callbacks; `ServiceWorkerIsolateRuntime` forwards them to
  `ServiceWorkerHost.postMessageToClient` through
  `ServiceWorkerClientMessageSink`.
- `self.location`, `self.registration.scope`, `importScripts` (pre-fetched map
  or `data:` URLs), `setTimeout`/`setInterval`, `queueMicrotask`, `fetch`,
  `caches`, `indexedDB`, `Response`/`Request`/`Blob` and a compatible `Headers`
  implementation are exposed to the worker script.

### `ServiceWorkerIsolateHost` API

```dart
final host = ServiceWorkerIsolateHost(
  scriptUrl: 'https://example.test/app/sw.js',
  scope: 'https://example.test/app/',
  source: swSource,
  options: const ServiceWorkerIsolateOptions(
    name: 'app-sw',
    lifecycleTimeout: Duration(seconds: 5),
    shutdownGrace: Duration(milliseconds: 20),
    offlineFallback: true, // explicit opt-in
  ),
);
await host.start();
final installResult = await host.install();   // waits for install waitUntil
final activateResult = await host.activate(); // waits for activate waitUntil
final response = await host.fetch(
  'https://example.test/app/data',
  method: 'POST',
  headers: {'x-test': '1'},
  body: 'payload',
);
final ok = await host.postMessage({'hello': 'sw'}, clientId: 'c1');
host.addClient(ServiceWorkerClient(id: 'c1', url: 'https://example.test/app/page'));
final caches = await host.cachesSnapshot();
await host.dispose(); // terminate() + await done
```

Exposed members:

- Lifecycle/operations: `start()`, `install()`, `activate()`, `fetch()` (aliases
  `interceptFetch`, `handleFetch`, `fetchRequest`), `sendMessage()` (alias
  `postMessage`), `addClient()`/`removeClient()`, `cachesSnapshot()`,
  `terminate()`, `close()`, `dispose()`, `done`.
- Streams/callbacks: `events` (`ServiceWorkerIsolateEventType.ready/install/
  activate/fetch/message/skipWaiting/clientsClaim/clientMessage/stateChange/
  error/close/fallback`), `errors`, `clientMessages`, `eventHistory`, plus
  `onEvent`, `onError`, `onClientMessage`, `onClose`.
- State: `state` (`ServiceWorkerState`), `isStarted`, `isRunning`, `isClosed`,
  `isDisposed`, `isFallback`, `resolvedScriptUrl`, `resolvedScope`, `clients`.

`ServiceWorkerIsolateRuntime` implements `ServiceWorkerRuntime` and
`ServiceWorkerClientMessageSink`, so it plugs into `ServiceWorkerHost`:

```dart
final host = ServiceWorkerHost(
  baseUrl: 'https://example.test/',
  runtimeFactory: () => ServiceWorkerIsolateRuntime(
    options: const ServiceWorkerIsolateOptions(offlineFallback: true),
  ),
);
await host.register('/app/sw.js', scope: '/app/', source: swSource);
final response = await host.interceptFetch('/app/data');
```

### Offline fallback

`ServiceWorkerIsolateOptions.offlineFallback` defaults to `false`: if the
native engine library cannot be opened the isolate sends an
`ENGINE_UNAVAILABLE` handshake error and `start()` fails with
`ServiceWorkerIsolateException`. When `offlineFallback: true`, the host instead
enters degraded fallback mode (`isFallback == true`):

- `install()`/`activate()` complete immediately and advance `state`;
- `fetch()` returns the configurable fallback response
  (`offlineFallbackStatus`, `offlineFallbackStatusText`, `offlineFallbackBody`,
  `offlineFallbackHeaders`; default `503 Service Unavailable`);
- `postMessage()` returns `false`;
- the `fallback`/`ready` events are emitted.

`forceOfflineFallback: true` skips spawning/opening the engine entirely and
requires `offlineFallback: true`; this is useful on platforms without the
native library and makes fallback tests deterministic.

## Busy-period idle scheduler

`BusyPeriodScheduler` in `busy_period_scheduler.dart` is a deterministic
cooperative scheduler for shell/worker event-loop work:

- **Queues**: `postTask` (`userBlocking`/`userVisible`/`background`),
  `scheduleTimer` (one-shot, optional delay/priority), `queueMicrotask` /
  `scheduleMicrotask` (drained before every task checkpoint),
  `requestIdleCallback` / `scheduleIdleCallback` (with optional timeout).
- **Idle deadlines**: each idle callback receives a `SchedulerIdleDeadline`
  with `didTimeout`, `timeRemaining()` (milliseconds), `timeRemainingDuration`
  and a 50ms default `idleCallbackBudget`. Timed-out callbacks report
  `didTimeout == true` and `timeRemaining() == 0`.
- **Busy periods**: tasks run inside a busy period capped by
  `SchedulerConfig.maxBusyPeriod` (50ms default). When the budget is exhausted
  with due work still queued, the busy period closes and an idle period of at
  least `SchedulerConfig.idlePeriod` is yielded before the next busy period;
  idle callbacks can run during that gap. Busy/idle periods, `hasPendingWork`,
  `pause()`/`resume()` and cancellation via `SchedulerHandle.cancel()` are all
  tracked.
- **Starvation prevention**: a waiting task is promoted after
  `maxPriorityBurst` higher-priority tasks or once it has waited
  `starvationTimeout`, so continuous `userBlocking` work cannot starve
  `background` tasks.
- **Determinism/testing**: time comes from a `SchedulerClock`.
  `SystemSchedulerClock` uses `Stopwatch` + `Timer`; `ManualSchedulerClock`
  provides controllable fake time (`clock.advance(duration)`) and fake timers.
  `pump()` synchronously drains immediately runnable work.
- **Observability**: `metrics` (`SchedulerMetrics` with counts, per-priority
  run counts, total/max busy and idle durations, queue peaks, cancellations,
  starvation boosts, errors) and bounded `history` (`SchedulerHistoryEntry`).
  Callback errors are captured in `errors`/history and `onError` rather than
  breaking the scheduler loop.
- **Dispose**: `dispose()` cancels pending work/handles and rejects further
  scheduling (`StateError`). It is idempotent.

## Limitations

- Structured clone is a JSON-safe approximation: functions/symbols, cycles,
  non-string map keys and non-finite numbers are rejected; `Map`/`Set`, `Date`,
  `Blob` and transferable ownership semantics are not fully modelled.
- Worker and Service Worker communication uses the Rust/Boa engine and FFI; a
  worker isolate cannot directly call back into Dart objects.
- The separate-isolate Service Worker host has its own Boa realm, but it is a
  simulated Service Worker environment: there is no push messaging (Web Push),
  Background Sync / Periodic Background Sync, Background Fetch,
  `navigationPreload`, payment handler, or spec-complete `ServiceWorkerContainer`
  lifecycle/update handling. There is also no browser-managed process-level
  event loop that keeps the worker alive across restarts.
- Service Worker lifecycle events are event-dispatch scoped: `waitUntil` is
  awaited by the host command pump. Timers outside an active event are pumped
  only by a lightweight idle pump while the isolate is alive; suspending or
  terminating the host drops pending timers/promises.
- The isolate host is request/response based: request/response bodies are
  materialized (strings for fetch request bodies, text + optional base64 for
  response bodies), streaming bodies, `ReadableStream`, redirects/cookies
  through the worker and full CORS/Fetch semantics are not implemented.
- `Request` headers are transported as lower-cased string pairs; `Request` and
  `Response` objects are engine/prelude approximations and do not implement
  every Fetch API property or validation rule.
- Cache Storage inside an isolate is in-memory for that isolate (the engine's
  `webStorageJson()` snapshot is exposed through `cachesSnapshot()`); there is
  no durable disk-backed Cache/IndexedDB store or quota manager in this
  package, and Cache Storage is not shared between separate isolates or with
  the page realm.
- Client simulation is limited to registered client IDs/URLs: there are no
  real window handles, focus/visibility transitions, `clients.openWindow`,
  navigation preload responses or multi-tab client routing.
- The fallback mode is only entered when explicitly enabled via
  `offlineFallback`; it is not a full offline caching engine.
- `BusyPeriodScheduler` is cooperative: a callback cannot be preempted
  mid-execution, so a single long callback can overrun `maxBusyPeriod` (the
  measured busy period records the actual overrun). Microtask floods are capped
  per checkpoint (`maxMicrotasksPerCheckpoint`) and resumed at the next
  checkpoint. The scheduler does not itself execute callbacks on a separate
  isolate; callers integrate it with isolates/event loops by driving it from
  their timer or message pumps.
- `BrowserEngineServiceWorkerRuntime` relies on the engine's embedded
  install/activate lifecycle, so Dart-level `waitUntil` inspection and
  Dart → SW `message` delivery are not exposed there (the fake adapter and
  `ServiceWorkerIsolateRuntime` support both fully).
- Client `postMessage` delivery is host-driven (`postMessageToClient(s)`); the
  embedded engine does not yet push `self.clients` messages into Dart callbacks
  (the isolate runtime does).
- Cache Storage through `BrowserEngineServiceWorkerRuntime` is read-only via
  `cachesSnapshot()`; there is no Dart API for mutating caches through the
  host.
- Service Worker script loading uses `scriptLoader` when supplied, otherwise
  HTTP(S) via `dart:io` or inline `data:` URLs.
- Tests: `test/isolate_worker_test.dart` covers protocol, Web Worker isolate,
  fake Service Worker runtime lifecycle/fetch/message, separate-isolate Service
  Worker host (guarded by a `BrowserEngine.open()` probe), `ServiceWorkerHost`
  bridging, and explicit offline fallback;
  `test/busy_period_scheduler_test.dart` covers deterministic ordering,
  priorities, timers, microtasks, idle deadlines/timeouts, busy/idle metrics,
  starvation prevention, cancellation, pause/resume, error capture and dispose.
