// Command-line option parsing for tool/browser_mcp_server.dart.
//
// Kept in lib/ so unit tests can exercise flag parsing without spawning a
// process or opening the Rust engine.

class BrowserMcpCliOptions {
  bool http = false;
  bool help = false;
  int port = 8765;
  String? token;
  String? url;
  double viewportWidth = 1024;
  double viewportHeight = 768;
  bool allowRead = true;
  bool allowEval = false;
  bool allowNavigation = false;
  bool allowInteraction = false;
  bool cdp = false;
  int cdpPort = 9222;
  String? cdpToken;
}

BrowserMcpCliOptions parseBrowserMcpCliArgs(List<String> args) {
  final opts = BrowserMcpCliOptions();
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    String nextValue() {
      if (i + 1 >= args.length) {
        throw FormatException('Missing value for $arg');
      }
      return args[++i];
    }

    if (arg == '--help' || arg == '-h') {
      opts.help = true;
    } else if (arg == '--stdio') {
      opts.http = false;
    } else if (arg == '--http') {
      opts.http = true;
    } else if (arg == '--port') {
      opts.port = int.parse(nextValue());
    } else if (arg.startsWith('--port=')) {
      opts.port = int.parse(arg.substring('--port='.length));
    } else if (arg == '--token') {
      opts.token = nextValue();
    } else if (arg.startsWith('--token=')) {
      opts.token = arg.substring('--token='.length);
    } else if (arg == '--url') {
      opts.url = nextValue();
    } else if (arg.startsWith('--url=')) {
      opts.url = arg.substring('--url='.length);
    } else if (arg == '--viewport') {
      parseBrowserMcpViewport(opts, nextValue());
    } else if (arg.startsWith('--viewport=')) {
      parseBrowserMcpViewport(opts, arg.substring('--viewport='.length));
    } else if (arg == '--read-only') {
      opts.allowRead = true;
      opts.allowEval = false;
      opts.allowNavigation = false;
      opts.allowInteraction = false;
    } else if (arg == '--allow-all') {
      opts.allowRead = true;
      opts.allowEval = true;
      opts.allowNavigation = true;
      opts.allowInteraction = true;
    } else if (arg == '--allow-eval') {
      opts.allowEval = true;
    } else if (arg == '--allow-navigation') {
      opts.allowNavigation = true;
    } else if (arg == '--allow-interaction') {
      opts.allowInteraction = true;
    } else if (arg == '--no-read') {
      opts.allowRead = false;
    } else if (arg == '--cdp') {
      opts.cdp = true;
    } else if (arg.startsWith('--cdp=')) {
      final raw = arg.substring('--cdp='.length);
      if (raw.isEmpty) {
        throw const FormatException('Missing value for --cdp=');
      }
      opts.cdp = true;
      opts.cdpPort = int.parse(raw);
    } else if (arg == '--cdp-port') {
      opts.cdp = true;
      opts.cdpPort = int.parse(nextValue());
    } else if (arg.startsWith('--cdp-port=')) {
      opts.cdp = true;
      opts.cdpPort = int.parse(arg.substring('--cdp-port='.length));
    } else if (arg == '--cdp-token') {
      opts.cdpToken = nextValue();
    } else if (arg.startsWith('--cdp-token=')) {
      opts.cdpToken = arg.substring('--cdp-token='.length);
    } else {
      throw FormatException('Unknown option: $arg');
    }
  }
  if (opts.port < 0 || opts.port > 65535) {
    throw const FormatException('Port must be between 0 and 65535');
  }
  if (opts.cdpPort < 0 || opts.cdpPort > 65535) {
    throw const FormatException('CDP port must be between 0 and 65535');
  }
  if (opts.token != null && opts.token!.trim().isEmpty) {
    throw const FormatException('--token must not be empty');
  }
  if (opts.cdpToken != null && opts.cdpToken!.trim().isEmpty) {
    throw const FormatException('--cdp-token must not be empty');
  }
  return opts;
}

void parseBrowserMcpViewport(BrowserMcpCliOptions opts, String raw) {
  final parts = raw.toLowerCase().split('x');
  if (parts.length != 2) {
    throw FormatException('Invalid viewport "$raw" (expected WxH)');
  }
  final w = double.tryParse(parts[0]);
  final h = double.tryParse(parts[1]);
  if (w == null || h == null || w <= 0 || h <= 0) {
    throw FormatException('Invalid viewport "$raw" (expected positive WxH)');
  }
  opts.viewportWidth = w;
  opts.viewportHeight = h;
}
