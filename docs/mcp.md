# Browser MCP Bridge

The Rust Browser ships an **opt-in Model Context Protocol (MCP) bridge** so
external agents (desktop AI clients, IDEs, scripts) can inspect and drive the
browser over JSON-RPC 2.0. It is implemented in pure Dart with **zero external
pub packages** — no third-party MCP SDK is used.

Two transports are available:

| Transport | Entry point | Binding | Typical use |
|---|---|---|---|
| **stdio** (default) | `dart run tool/browser_mcp_server.dart --stdio` | process stdin/stdout | Desktop AI clients that spawn a command |
| **HTTP POST** | `dart run tool/browser_mcp_server.dart --http` or in-app **Menu → MCP bridge (AI agents)** | `127.0.0.1` loopback only, `/mcp` | Local agents/scripts using `Authorization: Bearer <token>` |

The bridge is **off by default** in the app. Enabling it in the UI starts a
temporary loopback server; closing the app stops it. No server runs in the
background unless you explicitly start one.

---

## Quick start

### 1. Standalone CLI (stdio)

Run from `app/` with a Dart SDK (Flutter's bundled `dart` works):

```bash
# Read-only inspection (default policy)
dart run tool/browser_mcp_server.dart --stdio

# Enable navigation, JS eval and page interaction
dart run tool/browser_mcp_server.dart --stdio \
  --allow-navigation --allow-eval --allow-interaction

# Preload a page and render at a custom viewport
dart run tool/browser_mcp_server.dart --stdio --allow-all \
  --url https://example.com/ --viewport 1024x768

# Show all options
dart run tool/browser_mcp_server.dart --help
```

In stdio mode, **stdout carries only newline-delimited JSON-RPC frames**.
Startup/status logs go to stderr. The engine library is loaded with the same
rules as the app (`WEBENGINE_LIB` or `engine/target/{release,debug}/libwebengine.so`).

Example stdio session (one JSON object per line):

```json
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"my-agent","version":"1.0"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"browser_snapshot","arguments":{"maxChars":12000}}}
```

### 2. Standalone CLI (loopback HTTP)

```bash
dart run tool/browser_mcp_server.dart --http --port 8765 \
  --allow-navigation --allow-eval --allow-interaction
```

Startup prints the loopback endpoint and a random bearer token (a new 256-bit
token is generated unless `--token` is provided):

```
Browser MCP bridge (HTTP, loopback only)
Endpoint: http://127.0.0.1:8765/mcp
Token:    <random base64url token>
Policy:   {read: true, eval: true, navigation: true, interaction: true}
Tools:    18 registered
```

Use `--port 0` to let the OS pick a free port.

```bash
curl -s http://127.0.0.1:8765/mcp \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}'

curl -s http://127.0.0.1:8765/mcp \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"browser_navigate","arguments":{"url":"https://example.com/"}}}'
```

HTTP semantics:

* `POST /mcp` with `Content-Type: application/json` and
  `Authorization: Bearer <token>`.
* Requests with an `id` return `200` with one JSON-RPC response (or a batch
  array for JSON-RPC batches).
* Notifications (no `id`, e.g. `notifications/initialized`) return `202` with
  an empty body.
* `401` missing/invalid token (with `WWW-Authenticate: Bearer`), `403` if an
  `Origin` header is present, `400` non-loopback `Host` header, `404` wrong
  path, `405` non-POST, `413` body over limit, `415` non-JSON content type.

### 3. In-app bridge (Flutter shell)

Open **Menu → MCP bridge (AI agents)**:

1. Toggle **Enable MCP bridge**. The app binds a temporary HTTP server to
   `127.0.0.1` on a random port.
2. The sheet shows the **HTTP endpoint** and a **random bearer token** (copy
   button included) plus a ready-to-paste client config snippet.
3. Permissions are separate switches, default off:
   * **Allow navigation** — `browser_navigate`, `browser_back`,
     `browser_forward`, `browser_reload`, `browser_tabs_select`.
   * **Allow JS eval** — `browser_eval_js` and `browser_wait_for` expression
     conditions.
   * **Allow input & scroll** — `browser_click`, `browser_type`,
     `browser_set_value`, `browser_scroll`.
   Read-only tools are always available.
4. **Recent tool calls** shows an audit summary per call (time, tool, ok/error,
   duration, source, error). The list refreshes automatically while the sheet
   is open.
5. Turning the switch off (or closing the sheet/app) stops the server and
   clears the token. Nothing runs until you enable it again.

The in-app session operates on the real Flutter browser state (active tab,
page HTML, engine JS realm, scene, network log). Unlike the standalone CLI, it
can capture a real PNG screenshot from the rendered page.

---

## External agent configuration

### Stdio client config

Use absolute paths in client configs. Any MCP client that supports stdio servers
can launch the tool:

```json
{
  "mcpServers": {
    "rust-browser": {
      "command": "/path/to/flutter/bin/dart",
      "args": [
        "run",
        "tool/browser_mcp_server.dart",
        "--stdio",
        "--allow-navigation",
        "--allow-eval",
        "--allow-interaction"
      ],
      "cwd": "/path/to/rust_browser/app"
    }
  }
}
```

`--allow-all` is shorthand for enabling navigation, eval, and interaction;
omit the `--allow-*` flags for a read-only agent.

### HTTP / streamable HTTP client config

```json
{
  "mcpServers": {
    "rust-browser": {
      "type": "http",
      "url": "http://127.0.0.1:8765/mcp",
      "headers": {
        "Authorization": "Bearer <token printed on start or shown in the app>"
      }
    }
  }
}
```

The HTTP transport is JSON-RPC over `POST /mcp` (JSON responses). It does not
implement a GET SSE stream or server-initiated notifications. Use stdio when a
client requires those, or configure the client to use plain HTTP POST JSON.

---

## Protocol

* **JSON-RPC 2.0**: `jsonrpc: "2.0"`, string/number ids, object `params`,
  batches accepted, notifications produce no response.
* **Protocol versions**: `2025-06-18`, `2025-03-26`, `2024-11-05`. During
  `initialize`, a supported requested version is echoed; otherwise the server
  responds with `2025-06-18`.
* **Capabilities**: `tools` (`listChanged: false`). No prompts/resources.
* **Methods**:
  * `initialize` → `protocolVersion`, `capabilities`, `serverInfo`
    (`rust-browser-mcp`), `instructions`.
  * `notifications/initialized` → notification, no response.
  * `ping` → `{}`.
  * `tools/list` → `{ "tools": [ { name, title, description, inputSchema, annotations } ] }`.
  * `tools/call` → `{ content, structuredContent?, isError }`.
* **Errors**: JSON-RPC codes `-32700` parse error, `-32600` invalid request,
  `-32601` method not found, `-32602` invalid params/unknown tool/argument
  schema validation, `-32603` internal error. Lines over the size cap are
  dropped and answered with an invalid-request error.
* **Tool results**:
  * Success: `content` contains a JSON text block and `structuredContent` with
    the same object (unless the payload is clamped by result limits).
  * Screenshot: `content` contains `{ "type": "image", "data": "<base64 PNG>", "mimeType": "image/png" }`.
  * Tool-level failures (permission denial, session error, timeout, selector
    not found, screenshot unavailable) return `isError: true` with a text
    message. Argument schema violations are protocol `-32602` errors.

---

## Browser tools

All tools are prefixed `browser_` and operate on the current browser session.
Every tool has a JSON Schema `inputSchema` (`additionalProperties: false`) and
MCP annotations (`readOnlyHint`, `destructiveHint`, `idempotentHint`,
`openWorldHint`).

| Tool | Permission | Inputs | Returns / notes |
|---|---|---|---|
| `browser_navigate` | navigation | `url` (absolute `http(s)://`) | Loads URL in active tab; returns `url`, `title`, `statusCode`, `boxCount`. |
| `browser_back` | navigation | — | History back; returns page info. |
| `browser_forward` | navigation | — | History forward; returns page info. |
| `browser_reload` | navigation | — | Reloads active page. |
| `browser_eval_js` | eval | `script` (≤ 64 KiB) | Evaluates in page realm; returns bounded `result`, `logs`, `error`, optional `truncated`. JS exceptions appear in `error`, not as tool failure. |
| `browser_snapshot` | read | `maxChars` (256–32000, default 12000), `maxBoxes` (default 120) | Title, URL, viewport, scroll, scene text, links, forms, inputs, scene boxes; JSON output guaranteed ≤ `maxChars` (`truncated: true` when trimmed). |
| `browser_get_scene` | read | `maxBoxes` (default 100) | Layout scene JSON: width, height, background, boxes (id/domId/kind/rect/text/href/src/input fields). |
| `browser_click` | interaction | `selector` **or** `x` + `y` | Selector clicks via DOM `element.click()` (engine FFI/JS); coordinates hit-test the top interactive scene box and dispatch a DOM click. Returns `clicked`, `domId`/`selector`, optional `navigatedTo`, current URL/title. |
| `browser_type` | interaction | `selector?`, `text`, `submit?` (bool) | Sets the control value (or focused element when selector omitted), fires `input`/`change`, optionally submits the form. Returns `ok`, `length`, `submitted?`. |
| `browser_set_value` | interaction | `selector`, `value` | Sets form control value + fires `input`/`change`. |
| `browser_scroll` | interaction | `dx?`, `dy?` | Scrolls viewport (in-app scroll controller; headless `window.scrollBy`); returns `scrollX`/`scrollY`. |
| `browser_screenshot` | read | `format?: "png"` | In-app: real PNG capture from the rendered page. Standalone headless: honest `isError` unless a screenshot callback is injected. |
| `browser_console_logs` | read | `limit` (1–200, default 100) | Recent page console entries (last `limit`), total count, optional `lastError`. |
| `browser_network_log` | read | `limit` (1–200, default 100) | Recent network entries (`url`, `method`, `status`, `ms`, `size`, `type`, `time`, error) when exposed by the session. |
| `browser_tabs_list` | read | — | Open tabs with index, title, URL, active/incognito flags. |
| `browser_tabs_select` | navigation | `index` (integer ≥ 0) | Switches active tab; returns selected index and page info. |
| `browser_wait_for` | read (eval for `expression`) | `selector?`, `text?`, `expression?`, `timeoutMs` (0–60000, default 5000) | Waits until **all** provided conditions hold; returns `matched`, `elapsedMs`; timeout or JS syntax error returns `isError`. `expression` requires eval permission. |
| `browser_audit_log` | read | `limit` (1–400, default 50) | Chronological audit entries for recent tool calls (seq, time, tool, truncated arguments, ok, durationMs, error, source). |

There are **no filesystem, shell, process, download, cookie-management, or
arbitrary network tools**. Browser extensions / Safe Browsing / PageLoader
rules still apply to navigations and fetches.

### Permissions

`McpPermissionPolicy` has four flags: `allowRead`, `allowEval`,
`allowNavigation`, `allowInteraction`. Defaults are **read-only**
(`read: true`, everything else `false`). Policy is enforced before tool
handlers run; denials return `isError: true` with a message naming the disabled
capability and are recorded in the audit log. In the app, permission switches
update the running server live. On the CLI:

| Flag | Effect |
|---|---|
| `--read-only` | Default; read tools only |
| `--allow-navigation` | navigate/back/forward/reload/tabs_select |
| `--allow-eval` | eval_js and wait_for expression |
| `--allow-interaction` | click/type/set_value/scroll |
| `--allow-all` | all of the above |
| `--no-read` | disable read tools |

Note: `browser_wait_for` selector waits internally evaluate a fixed
`querySelector` existence check; only user-supplied `expression` requires eval
permission.

### Limits and bounds

Defaults in `McpLimits` (tests can override):

| Limit | Default |
|---|---|
| Request line / HTTP body | 1 MiB |
| `browser_eval_js` script | 64 KiB |
| Text input (`type`/`set_value`) | 64 KiB |
| URL | 8 KiB |
| Snapshot output | 12 KiB default, 32 KiB max |
| Generic result text / structured payload | 32 KiB (`structuredContent` collapses to `{"truncated":true}` when over) |
| Scene boxes | 200 max (100–120 default) |
| Log entries per response | 200 |
| Audit entries | 400 (ring buffer), args truncated (~240 chars) |
| Screenshot base64 | 8 MiB |
| Tool timeout | 30 s |

---

## Security model

* **Explicit opt-in**: the in-app bridge is off until the user toggles it; the
  CLI only listens while the process runs.
* **Loopback only**: HTTP binds `127.0.0.1` (IPv4 loopback). `Host` headers
  other than `127.0.0.1`, `localhost`, or `[::1]` are rejected (DNS rebinding
  defense), as are requests with any `Origin` header (browser cross-origin
  defense).
* **Bearer token auth**: HTTP requires `Authorization: Bearer <token>`.
  Tokens are generated with `Random.secure()` (32 random bytes, base64url)
  unless the user passes `--token`. Comparison is constant-time. The token is
  not written to disk; it is printed on start and shown in the app sheet.
  Unauthenticated requests never reach the JSON-RPC handler or tool audit log.
* **No raw shell/filesystem tools**: only browser session operations exposed
  through `McpBrowserSession` are reachable.
* **Least-privilege defaults**: read-only by default; navigation, JS eval, and
  interaction are separate flags. JS eval is powerful (runs in the active page
  realm and can read page data/mutate the DOM) — enable it only for trusted
  agents.
* **Bounded resources**: request size cap, per-line frame cap, per-tool
  timeout, output char caps, bounded log/audit buffers, bounded snapshot/scene
  boxes.
* **Audit log**: every `tools/call` attempt (including argument errors,
  permission denials, and timeouts) is recorded with a truncated argument
  summary, result status, duration, source (`stdio`, `test`, or
  `http:127.0.0.1`), and error text.
* **Transport caveat**: loopback HTTP is plain HTTP (no TLS). Do not expose the
  port via port-forwarding or proxy; local processes on the same machine may
  attempt connections (they still need the bearer token). Treat the token like
  a password and stop the bridge when finished.

---

## Limitations

* **Standalone screenshots**: the CLI's headless `BrowserEngine` has no
  Flutter/Flutter rendering surface, so `browser_screenshot` returns an honest
  `isError` explaining that the in-app bridge or an injected
  `screenshotCallback` is required. No fake/blank image is returned.
* **Headless tab/history state is a lightweight re-render**: back/forward/
  reload/tab switching re-fetch or re-render stored HTML/CSS, resetting page
  JavaScript state. In-app tabs/back/forward use the real Flutter shell state.
* **No SSE/GET stream**: HTTP transport supports POST JSON responses only (no
  server-initiated notifications or GET SSE channel).
* **No MCP resources/prompts/sampling**: only `tools` capability is advertised.
* **Network log coverage**: in-app exposes the shell's document/fetch log;
  the headless session logs documents plus fetch/XHR requests pumped from the
  engine queue (not every stylesheet/image/script subresource).
* **Console logs**: captured from the Rust JS realm (JSON string list, cleared
  on document load); not DevTools-level structured console objects.
* **Forms**: snapshot form/input metadata is DOM-ish (parsed from HTML for
  forms and used as fallback inputs; scene boxes provide positions/domIds).
  File uploads and multipart form tooling are not exposed.
* **wait_for semantics**: all provided conditions must be true at the same
  poll tick; polling interval is 100 ms; timeout max 60 s.
* **Single browser session**: one bridge serves the current browser instance /
  active tab state; there is no multi-user or per-connection isolation.

---

## Code map and tests

| File | Purpose |
|---|---|
| `app/lib/devtools/mcp_protocol.dart` | JSON-RPC 2.0 messages, errors, protocol versions, newline framing (`McpLineFramer`). |
| `app/lib/devtools/mcp_tools.dart` | Permission policy, limits, audit log, session adapter (`McpBrowserSession`, `CallbackMcpSession`), snapshot/DOM helpers, engine interaction helpers, schema validator, 18 tool definitions + registry. |
| `app/lib/devtools/headless_session.dart` | Standalone `BrowserEngine` + `PageLoader` session (tabs, navigate/history, eval, click/type/scroll, logs, wait_for, screenshot callback). Also implements CDP adapter extensions with the real engine: computed style, outerHTML/attribute mutation, cookie jar, new-document scripts, resource tree/content, request interception, UA/media/script-disabled emulation. |
| `app/lib/devtools/cdp_server.dart` | Loopback CDP HTTP/WebSocket subset over the same `McpBrowserSession` (Browser/Target/Page/Runtime/DOM/CSS/Debugger/Fetch/Storage/Network/Log/Emulation/Input), including optional adapter hooks (`onRequestPaused`, cookies, DOM/style, resources, new-document scripts). |
| `app/lib/devtools/mcp_server.dart` | Transport-independent `BrowserMcpServer` (initialize/ping/tools/list/tools/call, batches, stream serving) and `BrowserMcpHttpServer` (loopback/token/Host/Origin/size checks). |
| `app/lib/devtools/png_encoder.dart` | Pure-Dart RGB→PNG encoder for in-app screenshots. |
| `app/tool/browser_mcp_server.dart` | CLI entry point: `--stdio` (default), `--http`, `--port`, `--token`, `--url`, `--viewport`, permission flags, `--help`. |
| `app/lib/ui/home_page.dart` | Minimal wiring: menu entry + sheet with enable switch, endpoint/token, permission toggles, audit summaries; stops server on dispose. |
| `app/test/mcp_bridge_test.dart` | Framing/protocol tests, schema/list checks, fake-session tool tests, bounds/errors/permissions/audit, PNG, HTTP auth/security/start-stop, guarded real `BrowserEngine` session test. |
| `app/test/cdp_bridge_test.dart` | CDP HTTP/WebSocket subset, auth/Origin/Host checks, target/session handling, events, CLI flags, headless adapter additions. |
| `app/test/cdp_advanced_test.dart` | Advanced CDP domains (CSS/Debugger/Fetch/Storage/Runtime/DOM/Emulation/Page) over WebSocket, fetch pause hooks, error paths, and guarded real-headless engine checks. |

Run analysis and targeted tests from `app/`:

```bash
dart analyze lib/devtools tool/browser_mcp_server.dart lib/ui/home_page.dart test/mcp_bridge_test.dart
flutter test test/cdp_advanced_test.dart test/cdp_bridge_test.dart test/mcp_bridge_test.dart test/home_screen_test.dart --no-pub
```

CDP is documented separately in `app/docs/cdp.md`. Sessions share one adapter;
MCP-only callers can ignore CDP, while CDP advanced domains rely on optional
`McpBrowserSession` hooks (`CallbackMcpSession` fields and the headless engine
implementations) and return honest `-32000` errors when a capability is absent.
