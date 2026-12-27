# Network & subresource loading performance

This document describes the subresource fetch pipeline in
`app/lib/net/page_loader.dart`, the bounded scheduler in
`app/lib/net/subresource_scheduler.dart`, the HTTP/2 connection pool, and the
instrumentation used by tests/tools.

## Pipeline overview

`PageLoader.fetch()` parses the document, resolves `<base href>`, applies CSP
and the import map, then launches **all** subresource work for the page through
one shared `SubresourceScheduler`:

1. **Classic external scripts** — all unique `<script src>` URLs are fetched
   concurrently into a per-page result map. HTML reassembly still walks the
   original script tags in document order, so inline / `defer` / `async` /
   module output and script execution order are unchanged (including escaped
   source and SRI failures).
2. **ES module graphs** — a per-load `_ModuleGraphLoader` fetches module bytes
   once per resolved URL (`Map<String, Future<...>>`) while exploring sibling
   imports concurrently. Each entry/import edge is still checked against
   extension block rules, CSP, mixed content, size caps and SRI/import-map
   integrity; depth is capped at 8 and cycles are broken by a visited set.
   Modules are merged into `LoadedPage.modules` in document order with a
   deterministic depth-first/import-source order, so map insertion order does
   not depend on which response arrived first.
3. **Stylesheets** — top-level `<link rel=stylesheet>` targets are fetched
   concurrently (deduped by URL). Recursive `@import` fetches inside a
   stylesheet are also launched concurrently; the returned CSS string is
   reassembled from ordered segments after all imports settle, preserving the
   exact import position. Broken imports/404s are skipped fail-soft.
4. **Images / srcset / CSS backgrounds and fonts** — prefetch runs through the
   same pipeline (cookies, referer policy, block rules, CSP/mixed content,
   Service Worker interception, HTTP cache, download scan):
   - `<img src>`, lazy `data-src`/`data-original`/`data-lazy-src`/`data-url`,
     `srcset`/`data-srcset`, `<source srcset/src>` (image sources only) and
     `<link rel=preload as=image|font>`;
   - `url(...)` resources from inline `<style>` blocks and fetched/inlined
     CSS (classified as `font` for `.woff/.woff2/.ttf/.otf/.eot`, otherwise
     `image`).
   Prefetch is best-effort and never throws; resources with cache headers are
   stored in the existing memory/disk HTTP cache so later
   `PageLoader.fetchResource()` / UI image loads hit the cache.
5. **Failure isolation** — a failed script, stylesheet, import, module, image
   or font becomes a placeholder/skip; it does not fail the page. Only
   cancellation aborts `fetch()` (with `SubresourceCancelledException`).

### Bounded scheduler

`SubresourceScheduler` provides:

- global `maxConcurrency` (default **8**) and per-host `perHostConcurrency`
  (default **6**; host key is the lowercased host name);
- stable `scheduleAll()` result order independent of completion order;
- queue scanning so one host at its per-host cap does not block other hosts;
- cooperative cancellation via `SubresourceCancelToken`: queued tasks never
  start, in-flight waiters fail promptly, and underlying HTTP/1 request abort /
  HTTP/2 `RST_STREAM(CANCEL)` paths are triggered when applicable;
- fail-soft `onError`/`onCancel` fallbacks and counters (`scheduled`, `started`,
  `completed`, `failed`, `cancelled`, `active`, `pending`, `peakConcurrency`,
  `peakPerHost`).

For a page load the scheduler slot wraps the actual network exchange
(`_sendRaw`, including retries/redirect hops) rather than recursive
orchestration, which avoids deadlocks between parent requests and discovered
imports/dependencies and keeps global/per-host caps accurate on the wire.

Cancellation entry points:

- `PageLoader.fetch(..., cancelToken: token)`; token cancellation throws
  `SubresourceCancelledException`.
- `PageLoader.cancelActiveLoads()` / `PageLoader.cancelActiveFetches()`
  cancels all in-flight page fetches (navigation/dispose hook); the active
  token set is exposed via `PageLoader.activeLoadCount`.
- `DynamicAssetLoader.cancel()` / `dispose()` cancel their own token and pass
  it into `fetchResource`, module-graph and worker-script fetches; the loader
  also enforces `perHostConcurrency` (default 6) in addition to its existing
  `maxConcurrency` queue.

## HTTP/2 connection reuse & multiplexing

Previously each PageLoader HTTP/2 request opened `Http2Client.connect(...)`
and closed the connection in `finally`. Now:

- `PageLoader` keeps a per-origin pool keyed by `scheme://host:port`
  (`_http2ConnectionPool`, bounded to 8 connections, LRU eviction).
- Concurrent requests to the same origin await one shared in-flight connect
  future (`_http2Connecting`), avoiding duplicate DNS/TCP/TLS handshakes.
- Requests on a reused connection are multiplexed as concurrent streams within
  the peer's `MAX_CONCURRENT_STREAMS` queue; `page_loader.dart` no longer closes
  the connection after each stream.
- Closed / GOAWAY / retryable-failed connections are evicted; the existing
  retry path reconnects. ALPN `http/1.1` fallback origins are cached in
  `_http2FallbackOrigins` so later HTTPS requests to that origin skip the
  throwaway h2 probe connection.
- `PageLoader.closeHttpClients()` now closes pooled HTTP/2 connections as well
  as HTTP/1.1 `HttpClient`s and HTTP/3 route clients, bumps the pool
  generation so late connects are discarded, and clears fallback origins.
- `Http2Connection.request/get/post` accept an optional `cancelSignal`
  (`Future<void>`), sending `RST_STREAM(CANCEL)` on cancellation.
- HTTP/2 and HTTP/3 requests advertise `Accept-Encoding: gzip` (unless the
  caller supplied one) and decode gzip responses in-process. HTTP/1.1 keeps
  Dart `HttpClient.autoUncompress` semantics; SOCKS5 keeps
  `Socks5HttpClient`'s gzip/deflate handling. Brotli is not requested because
  `dart:io` has no built-in decoder; unsupported encodings are left untouched.

## Preserved network semantics

- **HTTP cache / ETag / 304**: memory and disk cache lookups remain, with
  conditional `If-None-Match` / `If-Modified-Since` requests and cached-body
  reuse on `304`. Concurrent identical cacheable GETs are coalesced through
  `_inflightGetRequests` (key includes URL, size cap, SW kind, page URL and
  cancel-token identity) so duplicate parallel fetches become one request.
- **SRI/CSP/SW/block rules**: module, script, CSS and prefetch paths check
  extension rules, CSP/mixed-content/referrer policy, Service Worker
  interception and integrity exactly as before; prefetch uses the document's
  CSP/page context captured for that load rather than relying only on mutable
  globals.
- **Cookies**: cookie headers are read synchronously on the main isolate at
  request dispatch and `Set-Cookie` updates are applied synchronously when
  responses arrive, so parallel responses cannot race the cookie jar data
  structures (parallel requests observe the cookie state at their dispatch
  time, as in browsers).

## Instrumentation

`PageLoader.networkMetrics` (aliases: `networkMetricsSnapshot()`,
`PageLoader.metrics`; reset with `resetNetworkMetrics()`) returns an immutable
`NetworkMetrics` snapshot:

| Field | Meaning |
| --- | --- |
| `requests` | HTTP transport requests sent (document + subresources + retry/redirect hops) |
| `inFlight`, `peakConcurrency` | current/peak simultaneous network exchanges (`concurrencyPeak` alias) |
| `cacheHits`, `cacheMisses`, `revalidations`, `cacheHitRate` | fresh hits + 304 cache reuse / cache misses / 304 count |
| `bytes` (`bytesReceived` alias) | decoded response body bytes received from network |
| `totalMs` (`ms` alias), `maxRequestMs` | cumulative/maximum request attempt wall time |
| `pageLoads`, `pageLoadMs`, `lastPageLoadMs` | completed `PageLoader.fetch()` count/total/last wall time |
| `http2Connections`, `http2Reused`, `http2Streams`, `http2Fallbacks`, `http1Requests` | transport reuse/multiplexing counters |
| `dedupedRequests` | concurrent identical GETs coalesced |
| `cancelled`, `failures` | cancellation / failed network attempts |
| `schedulerPeakConcurrency` | max peak concurrency across schedulers used by fetches |

`SubresourceScheduler.stats` exposes a per-scheduler `toJson()` snapshot.
Both metric objects expose `toJson()` for perf tools.

## Configuration

| Setting | Default | Effect |
| --- | --- | --- |
| `BROWSER_NET_MAX_CONCURRENCY` / `BROWSER_NET_CONCURRENCY` | `8` | Global subresource concurrency; mutable at runtime via `PageLoader.subresourceMaxConcurrency` |
| `BROWSER_NET_PER_HOST_CONCURRENCY` / `BROWSER_NET_HOST_CONCURRENCY` | `6` | Per-host cap; mutable via `PageLoader.subresourcePerHostConcurrency` |
| `BROWSER_PREFETCH_SUBRESOURCES` | `1` (enabled) | Set `0` or `PageLoader.prefetchSubresources = false` to skip HTML/CSS image/font prefetch |
| `BROWSER_DEBUG=1` | off | Existing PageLoader debug logging |

## Measurements & tests

`test/net_performance_test.dart` contains local `HttpServer` and minimal h2c
server tests covering:

- scheduler cap/order/fail-soft/cancellation;
- concurrent page load of scripts, CSS `@import`, modules, images/srcset and
  CSS backgrounds/fonts with deterministic output and per-host/global caps;
- cache hits, ETag 304 revalidation, SRI, CSP, Service Worker interception and
  missing-resource fail-soft;
- navigation cancellation stopping queued work promptly;
- HTTP/2 single-connection reuse + multiplexed streams + gzip response;
- HTTP/1.1 gzip decode/cache;
- synthetic serial-vs-parallel wall-time comparison.

Measured in this environment with the Flutter test VM (debug/JIT), synthetic
page with 9 delayed subresources (4 scripts, 3 CSS incl. `@import`, 2 images,
70 ms server delay, warm-up fetch first), `BROWSER_PERF_REPORT=1`:

- serialized (`maxConcurrency=1`): ~1007–1252 ms
- parallel (`maxConcurrency=9`): ~428–571 ms
- wall-time speedup: **~2.2–2.4×**, observed peak concurrency 8 (9 requested;
  the document fetch completes before resource waves).
- Larger 20-resource fixture: server observed max 4 concurrent handlers with
  `maxConcurrency=4`, all 15 resource paths fetched once, second navigation
  served all subresources from memory cache with `requests == 1`.

Run targeted tests/analyzer:

```bash
scripts/fl.sh test \
  app/test/net_performance_test.dart \
  app/test/page_loader_test.dart \
  app/test/http2_client_test.dart \
  app/test/module_integrity_test.dart \
  app/test/sw_shell_wiring_test.dart \
  app/test/dynamic_csp_test.dart \
  app/test/script_loading_test.dart \
  app/test/dynamic_asset_loader_test.dart
scripts/fl.sh analyze app/lib/net/page_loader.dart \
  app/lib/net/subresource_scheduler.dart \
  app/lib/net/http2_client.dart \
  app/lib/net/dynamic_asset_loader.dart
```

## Limits / follow-ups

- Prefetch waits for discovered image/font/CSS-background requests before
  `fetch()` returns, so large assets extend page-fetch wall time (bounded by
  `PageLoader.requestTimeout` and cancellation); a render-first streaming API
  could return the document earlier and fill the cache asynchronously.
- Prefetched responses without any cache headers are not stored in the HTTP
  cache (existing cache semantics preserved), so a later UI
  `fetchResource()` re-fetches them.
- HTTP/2 connection pool is per-origin in `PageLoader`; `Http2Client.connect`
  itself remains a single-connection constructor. Idle connections rely on
  peer close detection or `closeHttpClients()`; there is no periodic idle
  reaper yet.
- `_inflightGetRequests` coalesces only cacheable non-top-level GETs and does
  not include arbitrary request headers in the key; different request
  destinations/pages/tokens stay separate.
- Brotli responses are not decoded; only gzip is requested/decoded.
- Cancellation isn't fully wired through UI navigation lifecycle yet because
  UI files were outside this change's ownership; `cancelActiveLoads()` is the
  hook available to navigation/dispose code.
