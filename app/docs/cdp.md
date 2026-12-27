# Chrome DevTools Protocol (CDP) subset + MCP transport

Rust Browser exposes a small, loopback-only Chrome DevTools Protocol (CDP)
subset so external CDP clients, Playwright-style agents and DevTools MCP
adapters can inspect and drive the same `McpBrowserSession` used by the MCP
bridge.

> **Not full CDP.** This is an intentional compatibility subset, not a
> replacement for Chromium's DevTools backend. See
> [Limitations](#limitations) before pointing a full DevTools frontend at it.

Implementation: `app/lib/devtools/cdp_server.dart` (`CdpServer`,
alias `BrowserCdpServer`). Pure Dart (`dart:io` HTTP + WebSocket), no external
packages.

## Enabling CDP

### Standalone MCP CLI

```bash
# Start MCP HTTP + CDP on loopback, sharing one headless session
dart run tool/browser_mcp_server.dart --http --port 8765 --cdp-port 9222 --allow-all

# Random free CDP port, optional bearer/query token
dart run tool/browser_mcp_server.dart --http --cdp-port 0 --cdp-token secret

# CDP alongside stdio MCP (CDP endpoint is printed to stderr only, so stdout
# JSON-RPC frames stay clean)
dart run tool/browser_mcp_server.dart --stdio --cdp --allow-all
```

Flags:

| Flag | Meaning |
| --- | --- |
| `--cdp` | Enable the CDP server (default port `9222`). |
| `--cdp-port <n>` | Enable CDP on port `<n>`; `0` picks a free port. Implies `--cdp`. `--cdp-port=<n>` and `--cdp=<n>` are also accepted. |
| `--cdp-token <value>` | Optional auth token. When set, HTTP requests need `Authorization: Bearer <value>` or `?token=<value>`; WebSocket handshakes accept the same header or query parameter. Default: no auth (loopback + Host/Origin checks only). |

When started via `--http`, the CLI prints:

```
CDP HTTP: http://127.0.0.1:<port>/json
CDP WS:   ws://127.0.0.1:<port>/devtools/browser/<id>
```

### Programmatic / in-app

```dart
final cdp = CdpServer(
  session: session,          // same McpBrowserSession as BrowserMcpServer
  requestedPort: 0,          // 0 = ephemeral
  token: null,               // optional auth token
);
final mcp = BrowserMcpHttpServer(
  server: rpc,
  requestedPort: 0,
  cdpServer: cdp,            // start()/stop() manage both on one session
);
await mcp.start();
```

`BrowserMcpHttpServer.start()` starts CDP after MCP HTTP; if CDP fails to bind,
the HTTP listener is stopped and the error is rethrown. `stop()` stops both.

MCP HTTP remains `POST /mcp` with `Authorization: Bearer <token>` and JSON body
only (no SSE GET endpoint).

## HTTP endpoints

All endpoints are served on `127.0.0.1` only. Non-loopback `Host` headers are
rejected (`400`). Cross-origin `Origin` headers are rejected (`403`) unless they
are loopback (`http://127.0.0.1:*`, `http://localhost:*`, `http://[::1]:*`) or
`devtools://` / `chrome-devtools://`. If a token is configured, missing/invalid
auth returns `401` with `WWW-Authenticate: Bearer realm="browser-cdp"`.

| Endpoint | Method | Description |
| --- | --- | --- |
| `/json/version` | GET | `Browser`, `Protocol-Version` (`1.3`), `User-Agent`, `V8-Version`, `WebKit-Version`, and browser-level `webSocketDebuggerUrl`. |
| `/json/list` (alias `/json`) | GET | Page targets: `id`, `type: "page"`, `title`, `url`, `description`, `devtoolsFrontendUrl`, `webSocketDebuggerUrl`, `active`. Target ids are `TAB-1`, `TAB-2`, … in session tab order. |
| `/json/new?url=...` | GET, POST, PUT | Creates a new tab through `McpBrowserSession.newTab` and returns its target JSON. `url` may be in the query string or a JSON body `{"url": "..."}`; omitted/`about:blank` creates a blank tab. Returns `501` when the session cannot create tabs (for example the in-app `CallbackMcpSession` without `onNewTab`). |
| `/json/activate/{id}` | GET, POST | Selects the target's tab via `selectTab`; returns `Target activated`. Unknown target: `404`. |
| `/json/close/{id}` | GET, POST | Closes the target's tab via `closeTab`; returns `Target is closing`. Unknown target: `404`. |
| `/json/protocol` | GET | Minimal protocol descriptor: `version` plus `domains` for the supported domains (commands/events/types arrays are empty placeholders). |

## WebSocket endpoints

* `ws://127.0.0.1:<port>/devtools/page/{tabId}` — bound to one page target.
  Page-domain commands operate on that tab (the server activates it if needed).
* `ws://127.0.0.1:<port>/devtools/browser/{browserId}` — browser-level endpoint
  for `Browser.*` and `Target.*`. Page-domain commands without a `sessionId`
  fall back to the active tab. Flat sessions are supported: call
  `Target.attachToTarget` and pass the returned `sessionId` with commands;
  responses/events echo that `sessionId`.

Messages are standard CDP JSON-RPC objects without a `jsonrpc` field:

```jsonc
// request
{"id": 1, "method": "Runtime.evaluate", "params": {"expression": "1 + 2", "returnByValue": true}}
// success
{"id": 1, "result": {"result": {"type": "number", "value": 3, "description": "3"}}}
// error
{"id": 1, "error": {"code": -32601, "message": "Method not found: Foo.bar"}}
// event
{"method": "Page.frameNavigated", "params": {"frame": {"id": "main", "url": "..."}}}
```

* Parse errors use `-32700` (invalid JSON/UTF-8), invalid requests/ids use
  `-32600`, invalid params use `-32602`, unknown methods use `-32601`, and
  command/session failures use `-32000`.
* `id` may be a number, string, or null. Notifications (no `id`) execute without
  a response.
* Connections are bounded (`maxClients`, default `32`); excess upgrades get
  HTTP `503`. Oversized frames (`maxMessageBytes`, default 4 MiB) are rejected.
* `CdpServer.stop()` closes all WebSocket clients and the HTTP listener. It does
  not close the shared session (the owner does).

## Supported CDP methods

### Browser

| Method | Behavior |
| --- | --- |
| `Browser.getVersion` | Returns protocol version, product, revision, effective user agent (including any `Emulation.setUserAgentOverride`), and JS version. |
| `Browser.getBrowserCommandLine` | Empty arguments array. |
| `Browser.close` | No-op success (does not kill the host process). |
| `Browser.getWindowForTarget` / `Browser.setWindowBounds` | Minimal single window bounds stub. |

### Target

| Method | Behavior |
| --- | --- |
| `Target.getTargets` | Lists session tabs as page target infos. |
| `Target.getTargetInfo` | Info for a target id or the active tab. |
| `Target.createTarget` | Calls `newTab`; emits `Target.targetCreated` for the caller and browser clients with discovery/auto-attach enabled. |
| `Target.activateTarget` | Calls `selectTab`. |
| `Target.closeTarget` | Calls `closeTab`; removes attached sessions for that target and emits `Target.targetDestroyed`. |
| `Target.attachToTarget` | Creates a flat session id mapped to a target (no-op `flatten` flag accepted). |
| `Target.detachFromTarget` | Removes a session id or all sessions for a target. |
| `Target.setAutoAttach` | Stores the flag and emits `Target.attachedToTarget` for existing targets not yet attached. |
| `Target.setDiscoverTargets` | Stores the flag and emits `Target.targetCreated` for existing tabs. |
| `Target.getBrowserContexts` / `createBrowserContext` / `disposeBrowserContext` | Minimal single-context stubs. |

### Page

| Method | Behavior |
| --- | --- |
| `Page.enable` / `Page.disable` | Toggles `Page.frameNavigated` / `Page.loadEventFired` events. |
| `Page.navigate` | Calls `navigate(url)`, returns `{frameId: "main", loaderId, url}`, emits frame/load events and network log events. |
| `Page.reload` | Calls `reload()`, emits frame/load events. |
| `Page.getNavigationHistory` | Normalizes `navigationHistory()` to `{currentIndex, entries:[{id,url,title,transitionType,...}]}`. |
| `Page.captureScreenshot` | Calls `screenshot(format: "png")` and returns `{data: <base64 PNG>}`. Only `png` is accepted; requires a session screenshot callback (in-app bridge or injected `screenshotCallback`). |
| `Page.getFrameTree` | Single main frame synthesized from the active tab. |
| `Page.addScriptToEvaluateOnNewDocument` | Validates `source` (≤ `maxScriptChars`), registers it with the adapter when supported (headless runs it on each document render), and returns `{identifier}`. `runImmediately: true` evaluates once right away. |
| `Page.removeScriptToEvaluateOnNewDocument` | Removes a registered script by `identifier`; unknown ids return `-32000`. |
| `Page.getResourceTree` | Main `frameTree` with adapter resources (`url`, `type`, `mimeType`, `contentSize`, `frameId`); always includes the document URL. |
| `Page.getResourceContent` | Returns `{content, base64Encoded}` for `frameId: "main"` and a resource URL from the adapter; unknown frame/resource returns `-32000`. |
| `Page.getLayoutMetrics` | Viewport/content sizes from `getScene`. |
| `Page.bringToFront` | Activates the target's tab. |
| `Page.stopLoading` | No-op success. |
| `Page.setLifecycleEventsEnabled`, `Page.setDownloadBehavior` | No-op success. |

### Runtime

| Method | Behavior |
| --- | --- |
| `Runtime.enable` / `Runtime.disable` | Toggles console/runtime events; `enable` emits `Runtime.executionContextCreated` (context id `1`). |
| `Runtime.evaluate` | Calls `session.evaluate(expression)`. Supports `returnByValue`, `awaitPromise`, `objectGroup`, and `timeout` (ms). Primitive values are returned typed, JSON-looking object/array strings are parsed heuristically, objects without `returnByValue` get a `cdp-object-*` id and are accessible through `Runtime.getProperties`/`Runtime.callFunctionOn`. `awaitPromise` installs a promise wrapper and polls `pumpEventLoop` until settled or timed out. JS errors become `exceptionDetails` plus an error result object. |
| `Runtime.callFunctionOn` | Invokes a safe mini-evaluator (`function`/arrow declarations, `this`, `arguments` by value/objectId, operators/property access) over a stored `cdp-object-*` with `returnByValue`/`objectGroup`; unsupported syntax returns `-32000`. |
| `Runtime.getProperties` | Lists own properties of stored `cdp-object-*` objects/arrays. |
| `Runtime.releaseObject` | Drops one stored object id. |
| `Runtime.releaseObjectGroup` | Drops all stored object ids belonging to `objectGroup`. |
| `Runtime.terminateExecution` | No-op success (synthetic runtime; does not interrupt a running JS evaluation). |
| `Runtime.runIfWaitingForDebugger` | No-op success. |

### DOM

| Method | Behavior |
| --- | --- |
| `DOM.enable` / `DOM.disable` | Toggles the DOM flag (queries still work). |
| `DOM.getDocument` | Builds a basic document tree (`#document` → `HTML` → `BODY` → bounded text nodes from the session snapshot). Supports integer `depth` (default full). |
| `DOM.querySelector` | Runs an injected `document.querySelector(selector)` through `session.evaluate`; returns `{nodeId}` or `{nodeId: 0}`. |
| `DOM.querySelectorAll` | Runs `document.querySelectorAll(selector).length` and returns bounded synthetic `nodeIds` (max 500). |
| `DOM.describeNode` | Basic description for document/html/body, synthetic text ids and queried node ids. |
| `DOM.getOuterHTML` | Accepts `nodeId` (or `backendNodeId`) for html/body/queried nodes and returns `{outerHTML}` via the session's `getOuterHTML` (headless executes real DOM; callback adapters can override). |
| `DOM.setAttributeValue` / `DOM.removeAttribute` | Sets/removes attribute `name` (`value` must be a string) on the node's selector through the session adapter; missing element returns `-32000`. |

### CSS

| Method | Behavior |
| --- | --- |
| `CSS.enable` / `CSS.disable` | Toggles the CSS flag; first enable queues a synthetic `CSS.styleSheetAdded` event with `styleSheetId: "stylesheet-1"` and the page URL. |
| `CSS.getComputedStyleForNode` | Resolves a synthetic `nodeId` to a selector and returns sorted `{computedStyle: [{name, value}]}` from the session's `computedStyle` (supports optional `pseudo`). Headless queries real `getComputedStyle`. |
| `CSS.getMatchedStylesForNode` | Parses the adapter's stylesheet text into rules, tests matching selectors on the node, and returns `{inlineStyle, attributesStyle, matchedCSSRules, pseudoElements, inherited}`. |
| `CSS.getInlineStylesForNode` | Parses the node's inline `style` attribute and presentational attributes (`width`, `height`, `bgcolor`, `align`) into CDP style objects. |

### Debugger

| Method | Behavior |
| --- | --- |
| `Debugger.enable` / `Debugger.disable` | Enables the synthetic debugger, scans page HTML/resources for inline `<script>` blocks, and emits `Debugger.scriptParsed` (synthesizes one empty script if none). `disable` clears paused state. |
| `Debugger.getScriptSource` | Returns `{scriptSource}` for a known script id; unknown ids return `-32000`. |
| `Debugger.setBreakpointByUrl` / `setBreakpointsByUrl` | Sets URL/regex breakpoints (bookkeeping only); emits `Debugger.breakpointResolved` for matching parsed scripts. |
| `Debugger.setBreakpoint` / `removeBreakpoint` | Sets/removes a script-location breakpoint. |
| `Debugger.pause` / `resume` | Emits `Debugger.paused` with a synthetic call frame / `Debugger.resumed`; pause requires enable. |
| `Debugger.stepOver` / `stepInto` / `stepOut` | While paused, emits `Debugger.resumed` then a fresh `Debugger.paused`; otherwise `-32000`. |
| `Debugger.evaluateOnCallFrame` | Evaluates an expression while paused using the paused synthetic `callFrameId` (same runtime result shape as `Runtime.evaluate`). |
| `Debugger.setBreakpointsActive`, `setPauseOnExceptions`, `setSkipAllPauses` | No-op success. |

### Fetch

| Method | Behavior |
| --- | --- |
| `Fetch.enable` / `Fetch.disable` | Installs/removes the session's request-paused hook (requires `supportsRequestInterception`: headless or callback `onRequestPaused`; otherwise `-32000`). Accepts `patterns` (`urlPattern` with `*`/`?` wildcards, `resourceType`, request stage). Disable aborts pending requests with `Aborted`. |
| `Fetch.requestPaused` event | Emitted on the client when a matching navigation or fetch/XHR request is paused; includes `requestId`, `request` (`url`, `method`, `headers`, optional `postData`), `frameId: "main"`, and `resourceType`. |
| `Fetch.continueRequest` | Resumes with optional `url`, `method`, `postData` (base64) and `headers` overrides. Decisions bypass the client command queue so paused requests can resolve immediately. |
| `Fetch.failRequest` | Fails the request with `errorReason` (default `Failed`). |
| `Fetch.fulfillRequest` | Fulfills with `responseCode` (validated status code), decoded base64 `body`, and optional `responseHeaders`; returns `{action: "fulfill", statusCode, headers, body}` to the adapter. |
| `Fetch.getResponseBody` | Minimal empty-body stub. |

### Storage

| Method | Behavior |
| --- | --- |
| `Storage.getCookies` | Returns normalized CDP-style cookies from the session jar (headless engine cookie jar; callback hooks when provided). |
| `Storage.setCookie` | Validates `cookie.name`/`value` and requires `url` or `domain`; adds/replaces a cookie and returns `{success: true}`. |
| `Storage.deleteCookies` | Deletes cookies matching optional `name`/`url`/`domain`/`path`. |
| `Storage.clearCookies` | Clears the session cookie jar. |
| `Storage.getStorageKeyForFrame` | Returns the origin for `frameId: "main"`; other frame ids return `-32000`. |

### Network

| Method | Behavior |
| --- | --- |
| `Network.enable` / `Network.disable` | Enables polling of `session.networkLog()` every 80 ms and flushes after each command. Enabling replays existing log entries. (Replaying is intentional so late-attaching agents see the current page load.) |
| Events | `Network.requestWillBeSent`, `Network.responseReceived`, `Network.loadingFinished` for normal entries; `Network.requestWillBeSent` + `Network.loadingFailed` for `status == 0`/error entries. |
| Stubs | `setCacheDisabled`, `setBypassServiceWorker`, `emulateNetworkConditions`, `setExtraHTTPHeaders`, `setUserAgentOverride`, `clearBrowserCache` are no-ops; `clearBrowserCookies` clears the session cookie jar; `getCookies` returns adapter cookies (empty list when unsupported). |

### Log

| Method | Behavior |
| --- | --- |
| `Log.enable` / `Log.disable` | Enables polling of `session.consoleLogs()`; enabling when no console stream was already active replays existing logs. |
| Emitted events | `Log.entryAdded` (`source: "javascript"`, level inferred as `info`/`warning`/`error`) and, when `Runtime` is enabled, `Runtime.consoleAPICalled`. |
| `Log.clear`, `Log.startViolationsReport` | No-op success. |

### Emulation

| Method | Behavior |
| --- | --- |
| `Emulation.setDeviceMetricsOverride` | Validates `width`/`height` (1–16384) and calls `session.setViewport`; stores metrics for `Browser.getWindowForTarget`. |
| `Emulation.clearDeviceMetricsOverride` | Clears stored metrics. |
| `Emulation.setTouchEmulationEnabled` | No-op success. |
| `Emulation.setUserAgentOverride` | Validates a non-empty `userAgent` (optional `acceptLanguage`/`platform`) and calls `session.setUserAgent`; headless applies it to `navigator.userAgent` and outgoing request headers, callback sessions receive `onSetUserAgent`. |
| `Emulation.setEmulatedMedia` | Validates `{name, value}` feature entries and calls `session.setEmulatedMedia` (stored on the session and forwarded to callback hooks; headless stores it but does not re-layout media queries). |
| `Emulation.setScriptExecutionDisabled` | Requires boolean `value`, calls `session.setScriptExecutionDisabled`; headless blocks `evaluate`/DOM helpers while disabled and `Runtime.evaluate` returns an `exceptionDetails` error. |
| `Emulation.setTimezoneOverride`, `setGeolocationOverride` | No-op success. |

### Input

| Method | Behavior |
| --- | --- |
| `Input.dispatchMouseEvent` | `mousePressed` (left/none) calls `session.click(x:, y:)`; `mouseWheel` calls `session.scroll(dx: deltaX, dy: deltaY)`; `mouseMoved`/`mouseReleased`/others are no-ops. Requires numeric `x`/`y`. |
| `Input.insertText` | Calls `session.typeText(text: text)` on the focused element (selector null). Empty text is a no-op. |
| `Input.dispatchKeyEvent` | For key/char events with non-empty `text`, forwards to `session.typeText`. No key-code handling or Enter submission. |
| `Input.dispatchTouchEvent`, `Input.setIgnoreInputEvents` | No-op success. |

## Limitations

- **Headless `Runtime.evaluate` object literals**: the Rust JS bridge returns
  completion values as strings; an object literal can arrive as
  `[object Object]`. Use `JSON.stringify(...)` (parsed into a stored
  `cdp-object-*` for `Runtime.callFunctionOn`/`Runtime.getProperties`) when
  inspecting objects on the headless adapter.

* **Subset only.** No `DOMDebugger`, `CSS` source editing, `Debugger` live
  breakpoint execution, `Profiler`, `Performance`, `Security`,
  `Page.navigateToHistoryEntry`, or real multi-process target isolation.
  Unimplemented methods return JSON-RPC `-32601`.
* **CSS is inspector-oriented and synthetic.** `CSS.enable` emits one synthetic
  `CSS.styleSheetAdded` header. Computed style delegates to the session's
  engine (`getComputedStyle`); matched styles parse inline `<style>`/fetched CSS
  text and test selectors through `element.matches`; inline/attribute styles
  are parsed from `outerHTML`. No CSS editing/rule mutation or authored
  stylesheet source ranges.
* **Debugger is synthetic.** Scripts are parsed from the page HTML/resource;
  `Debugger.pause` emits a synthetic call frame, stepping re-emits paused and
  never suspends the real JS realm, and breakpoints are bookkeeping only.
* **Fetch interception depends on the session adapter.**
  `HeadlessBrowserSession` and `CallbackMcpSession(onRequestPaused: ...)` pause
  document and fetch/XHR requests; sessions without an interception hook return
  `-32000` on `Fetch.enable`. `Fetch` currently represents the request stage
  only, passes base64 bodies decoded to UTF-8 text, ignores response headers
  during headless fulfillment, and covers navigation plus engine fetch/XHR
  requests rather than every subresource.
* **Storage cookie access depends on the adapter.** Headless uses the real
  engine cookie jar; callback/in-app sessions expose cookies only when the
  corresponding `onGetCookies`/`onSetCookie` hooks are installed. Cookie
  `sameSite`/`expires`/partitioning fields are normalized pragmatically.
* **DOM tree is synthesized** from the session snapshot, not from real engine
  node ids. Query selectors work by injecting JavaScript into the engine, so
  they require a session whose `evaluate` is functional and are capped at 500
  synthetic nodes. `DOM.describeNode` is minimal; no `boxModel` or mutation
  events. `DOM.getOuterHTML`, `setAttributeValue`, and `removeAttribute` call
  adapter hooks (headless executes real DOM/JS; callback sessions can omit
  hooks and fall back to engine evaluation where available).
* **Runtime values are string-based.** The engine returns JS results as strings;
  `Runtime.evaluate` infers number/boolean/null/JSON shapes heuristically. A
  string expression result that happens to look like JSON may be returned as an
  object. `awaitPromise` uses a wrapper plus `pumpEventLoop` polling (bounded by
  `timeout`/command timeout); `Runtime.callFunctionOn` evaluates a small safe
  expression subset over stored JSON values and does not execute arbitrary JS.
  Only top-level evaluated objects/arrays are stored for
  `Runtime.getProperties`/`Runtime.callFunctionOn`; `releaseObjectGroup` drops
  all ids in that group.
* **Emulation is adapter-applied.** Headless applies UA overrides to navigator
  and outgoing requests and enforces `scriptExecutionDisabled`; emulated media
  features are stored/forwarded to adapter hooks (media query re-layout is not
  implemented). Timezone/geolocation remain no-op stubs.
* **Page new-document scripts** are evaluated by `HeadlessBrowserSession`
  after each document render, or fall back to post-navigation CDP evaluation
  for adapters without native support. Resource tree/content delegates to the
  adapter (`HeadlessBrowserSession` exposes the document and loaded modules).
* **Screenshots are host-dependent.** The standalone headless CLI has no
  rendering surface, so `Page.captureScreenshot` returns an error unless a
  `screenshotCallback` is injected. The in-app bridge provides real PNGs.
* **Tab creation/closing is session-dependent.** `HeadlessBrowserSession`
  implements `newTab`/`closeTab` (closing the last tab resets it to
  `about:blank`). `CallbackMcpSession` only supports them when `onNewTab` /
  `onCloseTab` hooks are supplied; otherwise `/json/new` and
  `Target.createTarget` return `501`/`-32000`.
* **Viewport overrides are best-effort.** Headless resizes its engine viewport;
  the fixed-size in-app Flutter session treats `setViewport` as a no-op.
* **Navigation history** is accurate for `HeadlessBrowserSession`; the default
  adapter exposes only the active page as a single entry.
* **Input is not full browser input.** Mouse clicks map to session coordinate
  clicks, which only resolve interactive scene boxes; keyboard events do not
  synthesize key codes, shortcuts, or IME composition.
* **Events are polled**, not pushed from engine internals. Network/console
  events are derived from the session log buffers (bounded, newest-first) and
  flush roughly every 80 ms or after each command. Entries with identical
  fields can collapse during diffing.
* **CDP auth is off by default** for local Chrome-client compatibility; use
  `--cdp-token` when other local users/processes could reach the loopback port.
  Loopback Host/Origin validation is always enforced.
* The full Chrome DevTools frontend expects many more commands and will not
  fully work; use it for targeted CDP scripting/agents that stay within the
  methods above.

## Quick check

```bash
curl -s http://127.0.0.1:9222/json/version
curl -s http://127.0.0.1:9222/json/list
```

A minimal WebSocket flow (once connected to a page target):

```json
{"id":1,"method":"Page.enable"}
{"id":2,"method":"Page.navigate","params":{"url":"https://example.com/"}}
{"id":3,"method":"Runtime.evaluate","params":{"expression":"document.title","returnByValue":true}}
{"id":4,"method":"Page.captureScreenshot","params":{"format":"png"}}
```

## Tests

```bash
flutter test test/cdp_advanced_test.dart test/cdp_bridge_test.dart test/mcp_bridge_test.dart --no-pub
```

`test/cdp_bridge_test.dart` covers HTTP endpoints (`/json/version`, `/list`,
`/new`, `/activate`, `/close`, `/protocol`), optional auth and Origin/Host
checks, real loopback HTTP/WebSocket handshakes, page/browser commands, events,
invalid JSON-RPC/id/params/method handling, client bounds and disposal, shared
MCP HTTP + CDP lifecycle, CLI flag parsing and headless adapter additions.
`test/cdp_advanced_test.dart` covers the advanced CSS/Debugger/Fetch/Storage/
Runtime/DOM/Emulation/Page methods over WebSocket (including paused fetch
decisions, auth, parse and unsupported errors) plus real headless-engine
computed style, DOM mutation, cookie, resource, UA, script-disabled,
new-document-script and navigation interception paths.
