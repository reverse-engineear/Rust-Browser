# Isolate Workers and Service Worker Host

This document summarizes the Dart Web Worker / Service Worker background
runtime in `app/lib/workers/`:

| File | Responsibility |
| --- | --- |
| `app/lib/workers/worker_protocol.dart` | Versioned JSON framing for host ↔ isolate traffic, structured-clone approximation (with binary typed-array marker), error/event serialization, and the boot handshake envelope. |
| `app/lib/workers/isolate_worker.dart` | Real Dart-isolate-backed `Worker` runtime. Each `IsolateWorker` owns its own Rust `BrowserEngine`/Boa realm inside a spawned isolate. |
| `app/lib/workers/service_worker_host.dart` | Dart-hosted Service Worker registration + lifecycle state machine (`installing → installed → activating → activated / redundant`), `install`/`activate` `waitUntil`, fetch `respondWith` capture, client messaging, caches hook, and pluggable JS runtimes (`FakeServiceWorkerRuntime`, `BrowserEngineServiceWorkerRuntime`). |
| `app/test/isolate_worker_test.dart` | Protocol, real-isolate worker, and Service Worker host tests. Engine-dependent cases skip gracefully when the native library cannot be loaded. |

## Worker protocol (`worker_protocol.dart`)

- Every request/response frame is a JSON object:
  `{"rbWorker": <version>, "kind": "request"|"response", "body": {...}}`.
  `WorkerRequest` / `WorkerResponse` carry an `id`, `type`, optional `url`,
  `scriptType`, `transferables`, and a cloned `payload`; `error` uses
  `WorkerError` (name/message/stack/filename/line/column/code).
- Frames are capped by `maxFrameBytes` (default `kDefaultMaxWorkerFrameBytes`
  = 8 MiB); oversized or malformed/wrong-kind/unknown-version frames throw
  `WorkerMessageTooLargeException` / `WorkerProtocolException`.
- Values cross the boundary via a JSON-safe deep clone:
  - Supported: `null`, `bool`, finite `num`, `String`, `List`, `Map` with
    `String` keys, and typed-data views (`Uint8List`, `Int8List`,
    `Uint8ClampedList`, `Int16List`, `Uint16List`, `Int32List`, `Uint32List`,
    `Int64List`, `Uint64List`, `Float32List`, `Float64List`, `ByteData`).
  - Typed arrays are encoded as
    `{"__rbBinary": {"type": "Uint8Array", "base64": "..."}}` and decoded back
    to Dart typed lists / `ByteData` matching the JS view type. The injected
    Boa prelude uses the same marker so JS ↔ Dart binary round-trips work.
  - Rejected (`WorkerDataCloneException`): functions/closures, arbitrary
    objects, non-string map keys, non-finite numbers, cycles, and nesting
    deeper than `kDefaultMaxWorkerCloneDepth` (64). Shared non-cyclic
    references are allowed.
- Scope -> isolate boot uses a raw map `WorkerHandshake` carrying the
  `SendPort` command channel plus the initial ready response.

## Isolate worker (`isolate_worker.dart`)

- `IsolateWorker` resolves/loads the script (`source`, `scriptLoader`, or
  built-in HTTP loader), spawns a named Dart isolate, waits for the ready
  handshake (`startupTimeout`), then exchanges framed requests/responses over
  `SendPort`/`ReceivePort`.
- Inside the isolate a dedicated `BrowserEngine` is opened, an empty document
  is loaded, and a WorkerGlobalScope prelude is evaluated to provide:
  `self`, `postMessage`, `onmessage` / `addEventListener('message')`,
  `close`, `location`, `importScripts` (from caller-supplied pre-fetched
  sources or `data:` URLs), `setTimeout` / `setInterval` / `clear*`,
  `queueMicrotask`, `fetch` (routed through `jsDrainRequests` and resolved via
  `jsResolveRequest` using `dart:io` `HttpClient`), `console`, `navigator`,
  `caches`/`Response`/`Request`/`Headers` where the engine supplies them.
- `WorkerOptions.type` supports `classic` scripts and `module` workers
  (module sources are pre-registered with `engine.addModule` and evaluated
  through the engine module loader).
- Main-isolate API:
  - `start()`, `spawn(...)`, `postMessage(data, transferables: [...])`,
    `terminate()`, `dispose()`, `done`.
  - Callbacks: `onMessage`, `onError`, `onClose`, `onOnline`.
  - Broadcast streams: `messages`, `errors`, `events`, `eventHistory`.
  - Events include `online` after ready, `message` for worker `postMessage`,
    `error` for script/init/uncaught errors (serialized `WorkerError`), and
    `close` on `self.close()` (`reason: 'closed'`), termination
    (`reason: 'terminated'`), or isolate exit.
- Timer callbacks and fetch completion are pumped asynchronously in the
  isolate; `terminate()` sends a best-effort `terminate` request (so an idle
  isolate can dispose its engine) and hard-kills after `shutdownGrace`.
- Failure handling: script load errors fail `start()` with
  `WorkerLoadException`; prelude/initialization errors return a failed
  handshake immediately; isolates that exit unexpectedly emit `close` and
  complete `done`.

## Service Worker host (`service_worker_host.dart`)

- `ServiceWorkerHost` keeps registrations keyed by resolved scope (longest
  matching scope wins for fetch routing) and drives versions through
  `installing → installed → activating → activated`, with failures/unregister
  moving versions to `redundant`.
- `register(scriptUrl, {scope, source})` loads the script through `source`,
  `scriptLoader`, `data:` URL, or HTTP; the first registration activates
  immediately. Re-registering an existing scope (or `update(...)`) creates an
  updated version. With an existing active worker the update waits as
  `waiting` (`state == installed`) until `skipWaiting(...)` or an
  `event.skipWaiting()` call during install promotes it; the previous active
  worker becomes `redundant` and is disposed.
- Events (`install`, `activate`, `fetch`, `message`) extend
  `ServiceWorkerExtendableEvent`; `waitUntil(Future)` work is awaited before
  the lifecycle step completes. A rejected `waitUntil` fails installation /
  activation, marks the version `redundant`, disposes the runtime, and throws
  `ServiceWorkerException` (a failed update keeps the existing active worker).
- `interceptFetch(url, ...)` / `handleFetch(...)` select the active worker for
  the scope, create a `ServiceWorkerFetchEvent`, invoke the runtime, and
  resolve the `respondWith(...)` future to a `ServiceWorkerFetchResponse`
  (status, statusText, lower-cased headers, body/bytes, optional URL). Returns
  `null` when no active worker matches, the handler does not call
  `respondWith`, or the handler fails/throws (network fallback semantics).
- Clients and messaging:
  - `addClient` / `removeClient` register `ServiceWorkerClient`s with an
    optional `onMessage` callback.
  - `postMessageToServiceWorker(data, {scope, scriptUrl, clientId})` clones the
    payload, dispatches a `ServiceWorkerMessageEvent` with optional client
    source; `event.reply(data)` / `event.source.postMessage(data)` delivers a
    reply to the source client.
  - `postMessageToClient` / `postMessageToClients` deliver worker → client
    messages and also publish `ServiceWorkerClientMessage` on
    `host.clientMessages`.
- Caches hook: `cachesSnapshot(...)` forwards to the active runtime's
  `cachesSnapshot()`. `FakeServiceWorkerRuntime` exposes its in-memory
  `caches` map; `BrowserEngineServiceWorkerRuntime` reads the engine's web
  storage snapshot (`webStorageJson().caches`) when supported.
- Runtimes:
  - `ServiceWorkerRuntime` is the injectable adapter interface
    (`initialize`, `dispatchInstall`, `dispatchActivate`, `dispatchFetch`,
    `dispatchMessage`, optional `cachesSnapshot`, `dispose`).
  - `FakeServiceWorkerRuntime` is a pure-Dart test adapter with callbacks,
    event logs, and in-memory caches.
  - `BrowserEngineServiceWorkerRuntime` uses the Rust engine's embedded
    Service Worker support (`engine.swScript` registration and
    `engine.swIntercept` fetch decisions, `supportsServiceWorker` guard).
    It accepts an injected `BrowserEngine`; otherwise it opens and owns a
    private engine.
- `dispose()` disposes all runtimes, clears registrations/clients, and closes
  the client-message stream. `onRegistrationChanged` reports snapshot states
  after lifecycle transitions.

## Tests

`app/test/isolate_worker_test.dart` covers:

- Protocol cloning (nested containers, typed arrays/binary marker, cycles,
  depth limits, uncloneable values/non-finite numbers) plus request/response
  framing, version/kind/malformed/oversize rejection, event and handshake
  serialization.
- Real `IsolateWorker` two-worker message round-trip and per-isolate global
  isolation, timer pumping, uncaught error events, termination/`done`, and
  script-loader startup failure.
- `ServiceWorkerHost` lifecycle ordering + `waitUntil` ordering/failure,
  update waiting + `skipWaiting` promotion + unregister, install-time
  `skipWaiting`, failed-update fallback to active worker, scoped fetch
  interception (sync + async + handler crash/out-of-scope), client/worker
  messaging and streams, caches snapshot hook, and optional real
  `BrowserEngineServiceWorkerRuntime` fetch integration.

Run targeted tests with the prebuilt engine library:

```bash
cd /root/rust_browser/app
WEBENGINE_LIB=/root/rust_browser/engine/target/release/libwebengine.so \
  timeout -s KILL 160 /root/rust_browser/scripts/fl.sh \
  test test/isolate_worker_test.dart --no-pub
```

Analyze the implementation:

```bash
cd /root/rust_browser/app
timeout -s KILL 120 /tmp/opencode/flutter_src/bin/cache/dart-sdk/bin/dart \
  analyze lib/workers test/isolate_worker_test.dart
```

## Limitations

- **Clone transport is JSON-based**, not full HTML structured clone: `Map`,
  `Set`, `Date`, `RegExp`, `Error`, `ArrayBuffer` transfer/detach semantics,
  shared memory (`SharedArrayBuffer`/`Atomics`), streams, and prototype
  preservation are not implemented. Binary views are base64-inflated by
  roughly 4/3 and subject to frame size caps.
- **Isolate isolation is a separate Dart isolate + separate Rust engine
  handle per worker**, not a separate OS process; the sandbox supervisor is a
  separate subsystem. JavaScript execution is not preemptible: a tight loop in
  a worker blocks that worker isolate's command/timer pump until the host
  kills it with `terminate()`.
- **Worker network/loader subset**: script/module sources and `importScripts`
  targets must be pre-fetched or supplied as `data:` URLs (no dynamic network
  module graph), worker `fetch`/XHR returns status + UTF-8 body through
  `jsResolveRequest` (no streaming/headers/statusText fidelity), response size
  is capped, and nested workers are not supported.
- **Service Worker host is a Dart-level lifecycle controller**. The fake
  runtime tracks `waitUntil`/`respondWith` in Dart; the real
  `BrowserEngineServiceWorkerRuntime` delegates script lifecycle/fetch to the
  engine's embedded Boa Service Worker simulation (`swScript`/`swIntercept`),
  where `dispatchInstall`/`dispatchActivate` are engine-driven and there is
  currently no Dart → JS Service Worker message bridge. It runs in the host
  isolate rather than a dedicated Service Worker isolate.
- Service Workers do not support module scripts in the engine runtime, have no
  push/periodic-sync/background-fetch/navigation-preload APIs, no persistence
  of registrations across process restarts, no background execution after the
  event/`waitUntil` set settles, and no Cache Storage persistence unless the
  engine's web-storage snapshot is saved/restored by the shell.
- `terminate()`/`dispose()` are graceful best-effort followed by an isolate
  hard kill after `shutdownGrace`; engine FFI resource cleanup best-effort may
  be skipped if the isolate is stuck.
