# JavaScript Page-Loading Compatibility Suite

`app/tool/compat_suite.dart` is a self-contained, JS-driven conformance harness
for the load pipeline that turns a URL into a rendered scene:

```
HTTP server (testdata/compat fixtures + API endpoints)
  -> PageLoader.fetch() (HTML/CSS/scripts/modules/import maps/cookies)
  -> BrowserEngine (Rust html5ever DOM -> JS realm -> layout -> scene JSON)
  -> harness pump (fetch/XHR, timers, dynamic assets)
  -> window.__results + scene box assertions
```

It runs real browser-style fixtures through the same code path as the Flutter
shell (`PageLoader.fetch`, `BrowserEngine.loadHtml`, `PageLoader.send`,
`engine.jsDrainRequests/jsResolveRequest`, `jsNextTimerMs/jsRunTimers`, and
`DynamicAssetLoader` when the engine exports the dynamic-asset FFI symbols).
Expected outcomes follow Chromium/Gecko behavior (HTML script scheduling, DOM
event phases, URL/USVString rules, CSS containing blocks, Bidi/forms
semantics), so failures are either regressions or documented engine gaps.

## Commands

Run from `app/`:

```bash
# List cases/checks without loading the engine
dart run tool/compat_suite.dart --list [--only dynamic]

# Analyze tool + target test
dart analyze tool/compat_suite.dart test/compat_loading_test.dart

# Run the full suite against the release engine library
WEBENGINE_LIB=/root/rust_browser/engine/target/release/libwebengine.so \
  timeout -s KILL 80 dart run tool/compat_suite.dart

# Options
#   --only <pattern>    substring match on group/id/title/fixture/check name
#                       (repeatable or comma-separated: --only "importmap,observers")
#   --verbose           print per-case logs, JS results, requests, cookies,
#                       dynamic asset counts and check details
#   --require-all       strict mode (default): every check, including PENDING,
#                       must pass for exit 0
#   --allow-pending     exit 0 when only PENDING checks failed (baseline gate)
#   --fixtures <dir>    override fixture root (default ../testdata/compat)
#   --list / --help

# Target Flutter test (parser/server/core + baseline-only integration assertion)
WEBENGINE_LIB=/root/rust_browser/engine/target/release/libwebengine.so \
  flutter test test/compat_loading_test.dart
```

Exit codes: `0` all requested checks passed (or only pending failed with
`--allow-pending`), `1` check failures, `2` fatal harness error, `64` bad CLI
arguments. Each feature prints `PASS`/`FAIL`, pending failures include the
`[PENDING: reason]` tag, and a `SUMMARY` line reports counts.

## Fixtures and local server

Fixtures live in `testdata/compat/` (HTML at root, JS under `js/`, CSS under
`css/`). `CompatServer` serves them with `Cache-Control: no-store` and MIME
types, honours `?delay=<ms>` on static resources (capped at 3 s), and exposes:

| Endpoint | Behavior |
|---|---|
| `/api/data.json` | JSON `{message:"compat-ok",answer:42,list,nested,user}` |
| `/api/text` | plain text `hello-compat` |
| `/api/echo` | echoes method/path/query/raw+JSON body/selected headers |
| `/api/cookies/set`, `/api/cookies/echo`, `/api/cookies/clear` | `Set-Cookie: server_cookie=1`, cookie echo JSON |
| `/api/missing.json` | 404 JSON |
| `/redirect?to=<path>&code=301/302/303/307/308` | local redirect with Location |
| `/status/<code>` | arbitrary status HTML page |
| `/importmap.json` | import-map JSON |
| unknown path | 404 HTML error document (`<title>404 Not Found</title>`) |
| `server.route(path, handler)` | test/runtime configurable exact-path handler |
| `?delay=` on static files | delayed script/CSS/HTML response for ordering tests |

## Feature matrix

21 cases / 84 checks. All 84 checks now pass against the current release
engine library (71 original baseline checks + 13 previously-pending JS/CSS/
HTML compatibility checks that were fixed and now pass).

| Group | Case / fixture | Coverage (check names) | Tier |
|---|---|---|---|
| scripts | `a-classic-order.html` | classic inline/external order (`classic-order`), non-JS script types ignored (`non-js-types-ignored`), `nomodule` skipped (`nomodule-ignored`) | baseline |
| scripts | `a-module-imports.html` | external module graph + static imports (`module-graph-imports`), inline module import + DOM update (`inline-module-import-and-dom`) | baseline |
| scripts | `a-importmap.html` | `<script type="importmap">` bare specifier resolution (`importmap-bare-specifier`) | baseline |
| scripts | `a-defer-async.html` | defer after parse (`defer-after-parse`), defer document order with delayed server resources (`defer-document-order`), async non-blocking (`async-non-blocking`) | baseline |
| scripts | `a-module-order.html` | module scripts deferred after classic parse, before DOMContentLoaded (`module-deferred-after-classics`) | baseline |
| dynamic | `b-dynamic-script.html` | `createElement('script')` inline append execute (`dynamic-inline-script`), external fetch+execute+onload (`dynamic-external-onload`), 404 onerror (`dynamic-external-onerror`), onload DOM/scene update (`dynamic-script-dom-scene`) | passing |
| dynamic | `b-dynamic-stylesheet.html` | static stylesheet baseline (`static-stylesheet-baseline`), dynamic `<link rel=stylesheet>` apply+onload (`dynamic-stylesheet-applied`), onerror (`dynamic-stylesheet-onerror`) | passing |
| dynamic | `b-document-write.html` | document.write markup insertion (`document-write-markup`), written `<script>` executes (`document-write-script-executes`) | passing |
| webapi | `c-fetch-xhr.html` | fetch JSON promise+DOM (`fetch-json-promise`), XHR status/text/readyState (`xhr-basic`), POST JSON+headers (`fetch-post-json`), redirect follow (`fetch-follows-redirect`), 404 response (`fetch-404-response`), `document.cookie` -> fetch header (`fetch-cookie-roundtrip`), server `Set-Cookie` roundtrip (`fetch-set-cookie-roundtrip`) | passing |
| webapi | `c-web-apis.html` | URL absolute/relative parsing (`url-parsing`), URLSearchParams mutation (`urlsearchparams`), JSON roundtrip (`json-roundtrip`), URI encoding (`uri-encoding`), Promise chain + timer (`promise-chain-and-timer`), form-urlencoded `+` serialization (`urlsearchparams-form-encoding`), URL.href after searchParams mutation (`url-href-reflects-searchparams`) | passing |
| webapi | `c-dom-apis.html` | matches/closest/contains (`dom-matches-closest-contains`), cloneNode (`dom-clone-node`), outerHTML get/set (`dom-outer-html`), all four insertAdjacentHTML positions (`dom-insert-adjacent-html`), replaceChildren (`dom-replace-children`) | baseline |
| webapi | `c-events.html` | capture/target/bubble order + phases (`event-capture-bubble-order`), once (`event-once-listener`), preventDefault+dispatch return (`event-prevent-default`), CustomEvent detail (`event-custom-detail`), stopPropagation (`event-stop-propagation`) | baseline |
| webapi | `c-forms.html` | FormData(form) (`formdata-from-form`), FormData API (`formdata-api`), constraint validation/customError/typeMismatch/invalid (`constraint-validation`), select/textarea values (`select-textarea-values`), scene form boxes (`form-scene-controls`) | baseline |
| webapi | `c-observers.html` | constructors (`observer-constructors`), MutationObserver batched attributes+childList delivery (`mutation-observer-delivery`), ResizeObserver contentRect (`resize-observer-initial`), IntersectionObserver viewport intersection (`intersection-observer-initial`), disconnect/unobserve/takeRecords (`observer-cleanup-api`) | baseline |
| css | `d-css-selectors.html` | `:is/:where` (`css-is-where`), `:not(.skip)` (`css-not-list`), `:has()` (`css-has`), attr operators `[= ^= $= *=]` (`css-attribute-operators`), `:first-child/:nth-child` (`css-structural-pseudos`), `+`/`~` siblings (`css-sibling-combinators`), `:root` var (`css-root-custom-property`) | baseline |
| css | `d-css-values.html` | var/fallback (`css-vars-and-fallback`), var fallback in border-radius (`css-var-fallback-border-radius`), calc px (`css-calc-px`), calc % vs width:% consistency (`css-calc-percent-consistency`), clamp/rem (`css-clamp-and-rem`), %/aspect-ratio (`css-percent-and-aspect-ratio`), rgb/hsl/radius corners/opacity (`css-colors-radius-opacity`), transform tf (`css-transform`), media query (`css-media-query`), logical props (`css-logical-properties`) | passing |
| css | `d-css-flex-grid.html` | flex gap/grow (`css-flex-row-gap-grow`), flex order (`css-flex-order`), flex column gap (`css-flex-column-gap`), grid columns/span (`css-grid-columns-span`), repeat(2,1fr) wrap (`css-grid-repeat-fr-wrap`) | baseline |
| intl | `e-rtl-text.html` | Arabic/Bengali/Hebrew text + dir/lang (`rtl-document-attrs-and-text`), direction + logical start alignment (`rtl-direction-and-align`), inherited dir (`rtl-inherited-direction`), Noto font-family (`complex-script-font-family`), html root lang/dir (`html-root-dir-lang-attributes`) | passing |
| a11y | `e-forms-a11y.html` | label/aria/placeholder/alt/checked/disabled DOM attributes (`a11y-dom-attributes`), scene controls/labels/select/image alt (`a11y-scene-controls`) | baseline |
| server | redirect target `/redirect?...` | PageLoader follows 302 and updates finalUrl (`server-redirect-follow`) | baseline |
| server | `/missing-compat-page` | 404 status preserved and HTML error document rendered (`server-404-rendered`) | baseline |

## Baseline results (current workspace, release engine library)

Run:

```bash
WEBENGINE_LIB=/root/rust_browser/engine/target/release/libwebengine.so \
  timeout -s KILL 80 dart run tool/compat_suite.dart
```

Result: `cases=21 checks=84 passed=84 failed=0 baselineFailed=0
pendingFailed=0 pendingPassed=13 loadErrors=0 requests=8 elapsed≈10.1s`.

All fixtures pass, including dynamic script/stylesheet loading, `document.write`
script execution, fetch `Set-Cookie` roundtrip, `URLSearchParams` form encoding
and live `URL.href`, `var()` fallback border-radius, containing-block `calc()`
percentage consistency, and `<html lang dir>` root attributes. The tool still
labels the second-tier checks `pending: passed` in output; the strict default
now exits 0. `flutter test test/compat_loading_test.dart` passes 13 tests (CLI
parser, case metadata/filtering, server endpoint/redirect/404/cookie/delay/
custom-route/traversal checks, and baseline-only integration assertion).

## Resolved compatibility checks (previously pending)

| Check | Resolution |
|---|---|
| Dynamic scripts/stylesheets/`document.write` scripts | Rust Boa dynamic asset queue + `engine_js_drain_dynamic_assets`/`engine_js_resolve_dynamic_asset` FFI, `DynamicAssetLoader` polling + `HomePage` wiring, module graph registration |
| `fetch` `Set-Cookie` roundtrip | `js::resolve_request` syncs host state/cookies into page Boa realm before resolving; `sync_into` no longer overwrites host cookie jar |
| `URLSearchParams` encoding + live `URL.href` | form-urlencoded `+` spaces/encoding, `+` decoding, `searchParams` mutation live-binds `search`/`href`, URL setters/getters + relative resolution |
| `var()` fallback in `border-radius` | deferred var/fallback resolution for shorthand/longhand radii; text boxes preserve resolved radius |
| `calc()` percentage basis | deferred percentage-bearing math resolved against containing-block width/height for width/min/max/height/flex/grid/absolute/media/table paths |
| `<html lang dir>` root attributes | compat fixture corrected to include `lang="ar" dir="rtl"`; root attribute lookup verified through DOM/documentElement |

## Dynamic CSP and live smoke pumping

`PageLoader` now parses both header and `<meta http-equiv>` CSP policy lists
with CSP3 script semantics on top of `CspPolicy`: `'nonce-...'` and hash
sources allow matching scripts, and `'strict-dynamic'` propagates trust from
nonce/hash/trusted-initiated scripts to dynamically appended `<script>` and
ES module requests while blocking parser-inserted scripts without a nonce
(including `'self'` / allowlisted hosts). Policies without `'strict-dynamic'`
keep existing host enforcement, and untrusted dynamic fetches remain blocked.

`DynamicAssetLoader` forwards optional `nonce` and `initiatorTrusted` request
metadata (with engine-drained dynamic requests defaulting to a trusted
initiator because the engine only executes CSP-vetted scripts) through
`PageLoader.fetchWorkerScript` / `fetchModuleGraphForWorker`. `tool/live_smoke.dart`
now pumps dynamic assets, fetch/XHR requests and timers for a bounded 2s
window after load and appends `pump=`, `dyn=` and `req=` counters to each
result line, while cleaning up the loader and cache in guarded `finally`
blocks.

`test/dynamic_csp_test.dart` covers local HttpServer fixtures for strict-dynamic
script/module trust propagation, nonce matching/mismatch, meta CSP, non-strict
CSP blocking, `DynamicAssetLoader` metadata forwarding/default fetch, and a
guarded real-engine dynamic script/module execution check.

Notes / limitations:

- Observer fixtures use explicit inline sizes on the observed boxes because the
  Boa layout approximation currently gives unstyled block boxes surprising
  default heights; full viewport-aware Resize/Intersection integration remains
  tracked in TASKS Phase 4 "Remaining Web APIs".
- The harness tests JS/DOM/layout scene semantics, not pixel painting. It uses
  local loopback HTTP only (no proxy/TLS/network variability), pumps async work
  with a bounded deadline per case, and intentionally runs the full suite with
  `--require-all` strictness by default so new regressions are visible.
- `test/compat_loading_test.dart` asserts the baseline subset plus parser/server core tests; the full `tool/compat_suite.dart` run verifies all 84 checks, including the 13 promoted JS/CSS/HTML checks.
- Checks are JS/DOM/scene semantics, not pixel painting; local loopback HTTP only. Real-site network variability is covered separately by `tool/live_smoke.dart`.

