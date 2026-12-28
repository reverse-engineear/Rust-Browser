# WPT-style Runner (`tool/wpt_runner.dart`)

`app/tool/wpt_runner.dart` is a self-contained, zero-extra-package WPT-style
HTML test runner for the Rust browser engine. It serves a local WPT adapter
fixture directory (or a sparse upstream WPT checkout), loads each selected
HTML test through the real `PageLoader.fetch` + `BrowserEngine.loadHtml`
pipeline, pumps network requests, timers and dynamic assets, and reads
testharness results from the page.

> Note: `tool/wpt_suite.dart` is the project's **52 inline micro-tests** for
> the Rust engine. It is **not** upstream Web Platform Tests and does not use
> `resources/testharness.js`. `tool/wpt_runner.dart` is the runner that
> executes real WPT-style HTML files and testharness assertions.

## Local fixtures

Fixtures live in `testdata/wpt_adapter/`:

| Fixture | What it exercises |
| --- | --- |
| `assertions-sync.html` | `test()`, sync `assert_*`, assertion failures via `AssertionError` |
| `css-selectors.html` | External CSS via `PageLoader` + inline style + `getComputedStyle` / selectors |
| `dom-basic.html` | DOM creation/append/query, `innerHTML` parsing |
| `events-async.html` | `async_test`, timers (`setTimeout`), `dispatchEvent`, `CustomEvent` |
| `promise-fetch.html` | `promise_test`, `fetch()` JSON, promise chains, `promise_rejects_js` |
| `fail-example.html` | Intentional failure, marked expected in `expectations.json` |
| `unsupported-testdriver.html` | Requires WebDriver `testdriver.js`; classified as unsupported |
| `resources/testharness.js` | Minimal WPT-compatible harness exposing `window.__wpt_results` / `__wpt_partial` |
| `resources/testharnessreport.js` | Renders `#log` and exposes `window.__wpt_report` |
| `resources/wpt-styles.css`, `resources/wpt-data.json` | External stylesheet and fetch fixture data |

Fixtures use the standard function-first WPT API (`test(fn, name)`,
`async_test(fn, name)`, `promise_test(fn, name)`). The adapter harness accepts
both function-first and name-first forms.

## Architecture

1. **CLI parsing** (`parseWptArgs`): supports `--wpt-dir` / `WPT_DIR`
   (default `../testdata/wpt_adapter` from `app/`), `--subset` / `--filter`
   (repeatable, comma-separated, substring or `*`/`?` globs),
   `--timeout <seconds>`, `--json`, `--out <file>`, `--baseline <file>`,
   `--list`, `--allow-failures`, `--help`.
2. **Discovery** (`discoverWptFiles`): recursively finds `.html`/`.htm` under
   the WPT directory, skipping hidden directories, `resources/`, `tools/` and
   `node_modules/`. Filters are case-insensitive on relative paths.
3. **Local HTTP server** (`WptServer`): loopback IPv4 static server with MIME
   types, `/dir` → `/dir/` 301 redirects, directory listings when no
   `index.html` exists, `Cache-Control: no-store`, CORS headers, traversal
   rejection, and 404/405 handling. When serving an upstream
   `resources/testharness.js` that lacks `window.__wpt_results`, it appends a
   completion bridge that serializes the standard
   `add_completion_callback(tests, harness_status)` payload, including
   subtests. Local fixture `testharness.js` already exposes `__wpt_results`
   and is served unchanged.
4. **Page execution** (`runWptFile`): resets engine state, fetches through
   `PageLoader.fetch`, registers modules/stylesheets, sets final URL, loads
   HTML, starts `DynamicAssetLoader` when supported, and pumps:
   - engine fetch/XHR requests via `PageLoader.send` → `jsResolveRequest`,
   - microtasks via `jsEval('0')`,
   - timers via `jsNextTimerMs()` / `jsRunTimers()`,
   - dynamic scripts/stylesheets through `DynamicAssetLoader`.
   PageLoader-collected external CSS is also inlined into a `<style>` tag in
   the loaded document because the engine's DOM `getComputedStyle` path only
   observes document-attached styles; `engine.addStylesheet` still receives
   the CSS for layout.
5. **Completion and parsing** (`parseHarnessResults`): waits for
   `window.__wpt_results.complete == true` (or bridge output), with partial
   results from `window.__wpt_partial` on timeout. Parses test entries with
   `name`, numeric/string normalized `status` (`PASS`, `FAIL`, `TIMEOUT`,
   `NOTRUN`, `PRECONDITION_FAILED`), `message`, and recursive `subtests`.
6. **Per-file outcomes**:
   - `passed`: harness completed, at least one test, all tests `PASS`.
   - `failed`: load/parse error, harness error, or any test not `PASS`.
   - `timeout`: file exceeded `--timeout` or harness stalled without pending
     timers/requests; partial tests are preserved.
   - `unsupported`: HTML references `testdriver*.js` or calls `test_driver.*`
     (WebDriver automation is unavailable in the headless runner).
   `expectations.json` `expectedFailures` entries are reported as `FAIL*` in
   the table (matching failures do not fail the run). Unsupported files are
   counted separately and do not fail the run.
7. **Reporting**: fixed-width table with per-file counts, failure details,
   summary of files/tests passed/failed/timeouts/unsupported, JSON report
   (`schema: wpt-runner/v1`), optional `--out` file, and simple `--baseline`
   comparison (regressions/fixed/added/removed; baseline regressions fail the
   run unless `--allow-failures`).

## Commands

Run the local adapter fixtures from `app/`:

```bash
WEBENGINE_LIB=/root/rust_browser/engine/target/release/libwebengine.so \
  dart run tool/wpt_runner.dart --wpt-dir ../testdata/wpt_adapter
```

Other examples:

```bash
# List matched files without starting the engine
dart run tool/wpt_runner.dart --list --subset "dom" --wpt-dir ../testdata/wpt_adapter

# Filter + timeout + JSON file
WEBENGINE_LIB=../engine/target/release/libwebengine.so \
  dart run tool/wpt_runner.dart --wpt-dir ../testdata/wpt_adapter \
    --subset "events,promise" --timeout 5 --json --out /tmp/wpt.json

# Allow failures (exit 0) or compare to a saved baseline
dart run tool/wpt_runner.dart --wpt-dir ../testdata/wpt_adapter --allow-failures
dart run tool/wpt_runner.dart --wpt-dir ../testdata/wpt_adapter --baseline /tmp/wpt.json

# Static analysis + targeted tests
dart analyze tool/wpt_runner.dart test/wpt_runner_test.dart
WEBENGINE_LIB=/root/rust_browser/engine/target/release/libwebengine.so \
  /root/rust_browser/scripts/fl.sh test test/wpt_runner_test.dart
```

The process exits non-zero on unexpected failures (failed/timeout files,
malformed results, harness errors, or baseline regressions) unless
`--allow-failures` is passed. CLI usage errors exit 64.

## Local results

Recorded on this checkout with
`WEBENGINE_LIB=/root/rust_browser/engine/target/release/libwebengine.so dart run tool/wpt_runner.dart --wpt-dir ../testdata/wpt_adapter`:

- 7 HTML fixtures discovered:
  - 5 passed (`assertions-sync`, `css-selectors`, `dom-basic`, `events-async`, `promise-fetch`), 2 tests each.
  - 1 expected failure (`fail-example.html`: 1 pass, 1 expected fail; reported `FAIL*`, exit 0).
  - 1 unsupported (`unsupported-testdriver.html`, requires WebDriver `testdriver.js`).
  - 0 timeouts.
- Tests: total 12, passed 11, failed 1 (expected), timeouts 0, notrun 0.
- Process exit code: 0 (no unexpected failures).
- Targeted `flutter test test/wpt_runner_test.dart`: 17 tests passed, including
  CLI parser, server/MIME/redirect/bridge injection, JSON parsing/aggregation,
  baseline comparison, output JSON, and engine-guarded fixture + timeout runs.

Note: exact wall-clock timings vary by engine build; each local fixture
currently completes in roughly 0.5–1.0 s including engine setup.

## Upstream WPT subset

Use `scripts/fetch_wpt_subset.sh` from the repo root. It only downloads files;
it never runs the runner or tests.

```bash
# Default: sparse checkout of resources + small selected dirs into
# testdata/wpt_upstream (depth 1, blobless clone)
scripts/fetch_wpt_subset.sh

# Custom target / dirs
scripts/fetch_wpt_subset.sh --target /tmp/wpt-subset \
  --dirs "resources dom/events css/css-syntax"

# Curl-only fallback: shared testharness files + explicit files
scripts/fetch_wpt_subset.sh --mode curl --target /tmp/wpt-subset \
  --files "dom/events/Event-constructors.html"

# Run a subset from app/
WEBENGINE_LIB=../engine/target/release/libwebengine.so \
  dart run tool/wpt_runner.dart --wpt-dir /tmp/wpt-subset \
    --subset "dom/events" --timeout 10 --json --out /tmp/upstream.json
```

The runner requires `resources/testharness.js` in the selected WPT directory.
For an upstream checkout, the local server appends the completion bridge to
that file; upstream `testharnessreport.js` and other support files are served
statically from the checkout. Subsets are usually necessary because many
upstream tests need browser features, WebDriver, HTTPS/wptserve endpoints or
externally fetched resources not present in this engine.

## Limitations

- Only static HTML files are discovered/run. WPT `.js` tests, `.any.js`
  variants, `.https.` tests, reftests/screenshot tests and Python `wptserve`
  handlers are not supported.
- The server is a simple static file server: no `.sub.` host routing, TLS
  certificates, custom headers, WebSocket/WebDriver endpoints or query-driven
  server behavior.
- `testdriver.js` / `test_driver.*` tests are classified as unsupported
  rather than executed (no WebDriver automation channel).
- The fixture `resources/testharness.js` intentionally implements a subset of
  the WPT harness API used by local fixtures; upstream checkouts use their own
  full harness plus the injected completion bridge. Harness features relying
  on browser automation or report transports are not emulated.
- Tests execute sequentially in one engine instance with a 1024×768 viewport
  and reset state between files; cross-file/session isolation is limited to
  the engine's reset APIs.
- External stylesheets collected by `PageLoader` are inlined into the loaded
  document for CSSOM compatibility, so tests inspecting the literal DOM
  `<link>`/`styleSheets` structure may see an extra injected `<style>` element.
- Timeout handling reports partial harness results when available; tests
  blocked on unresolved promises with no timers/requests are terminated early
  as timeouts.
- The engine's JS/DOM/CSS coverage is incomplete relative to Chromium/Gecko, so
  upstream failure counts reflect engine conformance gaps, not necessarily
  runner bugs.
