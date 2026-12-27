// Standalone Browser MCP server (stdio by default, optional loopback HTTP).
//
// Usage:
//   dart run tool/browser_mcp_server.dart --stdio
//   dart run tool/browser_mcp_server.dart --http --port 8765
//   dart run tool/browser_mcp_server.dart --http --port 8765 --cdp-port 9222
//   dart run tool/browser_mcp_server.dart --help
//
// Stdout is reserved for JSON-RPC frames in stdio mode; all logs go to stderr.

import 'dart:async';
import 'dart:io';

import '../lib/devtools/cdp_server.dart';
import '../lib/devtools/headless_session.dart';
import '../lib/devtools/mcp_cli_options.dart';
import '../lib/devtools/mcp_server.dart';
import '../lib/devtools/mcp_tools.dart';

const String _usage = '''
Rust Browser MCP bridge (pure Dart, JSON-RPC 2.0)

Usage: dart run tool/browser_mcp_server.dart [options]

Transport:
  --stdio                 Newline-delimited JSON-RPC over stdin/stdout (default)
  --http                  Start loopback HTTP POST endpoint (127.0.0.1 only, /mcp)
  --port <n>              HTTP port (default 8765; 0 picks a random free port)
  --token <value>         HTTP bearer token (default: random 256-bit token printed on start)
  --cdp                   Also start the Chrome DevTools Protocol (CDP) subset server
  --cdp-port <n>          CDP port (default 9222; 0 picks a random free port; implies --cdp)
  --cdp-token <value>     Optional CDP bearer/query token (default: no auth, loopback only)

Session:
  --url <url>             Optional absolute http(s) URL to load before serving
  --viewport <WxH>        Headless viewport, e.g. 1024x768 (default)

Permissions (default: read-only):
  --read-only             Disable navigation, eval and interaction (default)
  --allow-navigation      Enable browser_navigate/back/forward/reload/tabs_select
  --allow-eval            Enable browser_eval_js and expression waits
  --allow-interaction     Enable browser_click/type/set_value/scroll
  --allow-all             Enable navigation, eval and interaction
  --no-read               Disable read-only inspection tools

Other:
  -h, --help              Show this help

Examples:
  dart run tool/browser_mcp_server.dart --stdio --allow-all
  dart run tool/browser_mcp_server.dart --http --port 8765 --allow-navigation --allow-eval
  dart run tool/browser_mcp_server.dart --http --port 8765 --cdp-port 9222 --allow-all
  curl -s http://127.0.0.1:8765/mcp \\
    -H "Authorization: Bearer <token>" -H "Content-Type: application/json" \\
    -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'

Security: loopback bind only, random bearer token by default, no filesystem or
shell tools. CDP is loopback-only with Host/Origin checks and optional
--cdp-token auth; it implements a documented subset (see docs/cdp.md). The
headless CLI cannot render Flutter pixels, so browser_screenshot and
Page.captureScreenshot return an honest error unless a screenshotCallback is
wired; use the in-app bridge for images.
''';

Future<void> main(List<String> argv) async {
  BrowserMcpCliOptions opts;
  try {
    opts = parseBrowserMcpCliArgs(argv);
  } on FormatException catch (e) {
    stderr.writeln('Error: ${e.message}');
    stderr.writeln(_usage);
    exitCode = 2;
    return;
  }
  if (opts.help) {
    stdout.writeln(_usage);
    exitCode = 0;
    return;
  }

  final policy = McpPermissionPolicy(
    allowRead: opts.allowRead,
    allowEval: opts.allowEval,
    allowNavigation: opts.allowNavigation,
    allowInteraction: opts.allowInteraction,
  );

  HeadlessBrowserSession? session;
  BrowserMcpHttpServer? httpServer;
  CdpServer? cdpServer;
  StreamSubscription<ProcessSignal>? sigintSub;
  StreamSubscription<ProcessSignal>? sigtermSub;
  try {
    session = HeadlessBrowserSession(
      viewportWidth: opts.viewportWidth,
      viewportHeight: opts.viewportHeight,
    );
    final rpc = BrowserMcpServer(session: session, policy: policy);

    final initialUrl = opts.url?.trim();
    if (initialUrl != null && initialUrl.isNotEmpty) {
      final loaded = await session.navigate(initialUrl);
      if (!opts.http) {
        stderr.writeln(
            'Loaded ${loaded['url']} — "${loaded['title']}" (${loaded['boxCount']} boxes)');
      }
    }

    if (opts.cdp) {
      cdpServer = CdpServer(
        session: session,
        requestedPort: opts.cdpPort,
        token: opts.cdpToken,
        onLog: (message) => stderr.writeln('[cdp] $message'),
      );
    }

    if (opts.http) {
      httpServer = BrowserMcpHttpServer(
        server: rpc,
        requestedPort: opts.port,
        token: opts.token,
        cdpServer: cdpServer,
        onLog: (message) => stderr.writeln('[mcp] $message'),
      );
      try {
        await httpServer.start();
      } catch (e) {
        stderr.writeln(
            'Failed to start HTTP server on 127.0.0.1:${opts.port}: $e');
        exitCode = 1;
        return;
      }
      stdout.writeln('Browser MCP bridge (HTTP, loopback only)');
      stdout.writeln('Endpoint: ${httpServer.endpoint}');
      stdout.writeln('Token:    ${httpServer.token}');
      if (cdpServer != null) {
        stdout.writeln('CDP HTTP: ${cdpServer.httpEndpoint}/json');
        stdout.writeln('CDP WS:   ${cdpServer.wsBrowserEndpoint}');
        if (cdpServer.authRequired) {
          stdout.writeln('CDP token: ${cdpServer.token}');
        }
      }
      stdout.writeln('Policy:   ${policy.toJson()}');
      stdout.writeln('Tools:    ${rpc.tools.toolNames.length} registered');
      stdout.writeln('Press Ctrl+C to stop.');
      await stdout.flush();

      final done = Completer<void>();
      Future<void> shutdown() async {
        if (done.isCompleted) return;
        await httpServer?.stop();
        await session?.close();
        if (!done.isCompleted) done.complete();
      }

      sigintSub = ProcessSignal.sigint.watch().listen((_) {
        unawaited(shutdown());
      });
      try {
        sigtermSub = ProcessSignal.sigterm.watch().listen((_) {
          unawaited(shutdown());
        });
      } catch (_) {
        // SIGTERM watcher is unavailable on some platforms.
      }
      await done.future;
    } else {
      if (cdpServer != null) {
        try {
          await cdpServer.start();
        } catch (e) {
          stderr.writeln(
              'Failed to start CDP server on 127.0.0.1:${opts.cdpPort}: $e');
          exitCode = 1;
          return;
        }
        stderr.writeln('CDP HTTP: ${cdpServer.httpEndpoint}/json');
        stderr.writeln('CDP WS:   ${cdpServer.wsBrowserEndpoint}');
      }
      stderr.writeln('browser-mcp stdio ready '
          '(policy=${policy.toJson()}, tools=${rpc.tools.toolNames.length})');
      await rpc.serveStream(
        stdin,
        stdout,
        source: 'stdio',
        closeOutput: false,
      );
      await stdout.flush();
    }
  } catch (e) {
    stderr.writeln('Error: $e');
    if ('$e'.contains('Could not load the Rust engine library')) {
      stderr.writeln(
          'Set WEBENGINE_LIB=/path/to/libwebengine.so or build the Rust engine '
          '(cargo build --release in engine/).');
    }
    exitCode = 1;
  } finally {
    await sigintSub?.cancel();
    await sigtermSub?.cancel();
    await httpServer?.stop();
    await cdpServer?.stop();
    await session?.close();
  }
}
