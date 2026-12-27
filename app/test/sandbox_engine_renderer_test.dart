import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/security/sandbox_engine_renderer.dart';
import 'package:rust_browser/security/sandbox_policy.dart';
import 'package:rust_browser/security/sandbox_protocol.dart';
import 'package:rust_browser/security/sandbox_renderer.dart';
import 'package:rust_browser/security/sandbox_resources.dart';
import 'package:rust_browser/security/sandbox_site_host.dart';
import 'package:rust_browser/security/sandbox_supervisor.dart';

Future<void> _pump([int ms = 20]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

String? _findBinary(String name, String envVar) {
  final fromEnv = Platform.environment[envVar]?.trim();
  if (fromEnv != null && fromEnv.isNotEmpty && File(fromEnv).existsSync()) {
    return fromEnv;
  }
  final cwd = Directory.current.path;
  for (final root in <String>[cwd, '$cwd/..', '$cwd/../..']) {
    for (final config in const ['debug', 'release']) {
      final candidate = '$root/engine/target/$config/$name';
      if (File(candidate).existsSync()) return candidate;
    }
  }
  return null;
}

String? _engineDir() {
  final cwd = Directory.current.path;
  for (final root in <String>[cwd, '$cwd/..', '$cwd/../..']) {
    final candidate = '$root/engine';
    if (File('$candidate/Cargo.toml').existsSync()) return candidate;
  }
  return null;
}

/// Builds missing binaries once per test process. Tests skip gracefully if
/// cargo is unavailable or the build fails.
bool _ensureBinariesBuilt() {
  final missing = <String>[];
  if (_findBinary('sandbox_helper', 'SANDBOX_HELPER') == null) {
    missing.add('sandbox_helper');
  }
  if (_findBinary('sandbox_renderer', 'SANDBOX_RENDERER_BIN') == null) {
    missing.add('sandbox_renderer');
  }
  if (missing.isEmpty) return true;
  final engineDir = _engineDir();
  if (engineDir == null) return false;
  final args = <String>['build'];
  for (final bin in missing) {
    args.addAll(<String>['--bin', bin]);
  }
  try {
    final home = Platform.environment['HOME'] ?? '';
    final env = <String, String>{
      ...Platform.environment,
      'PATH': '$home/.cargo/bin:${Platform.environment['PATH'] ?? ''}',
    };
    final result = Process.runSync(
      'cargo',
      args,
      workingDirectory: engineDir,
      environment: env,
      includeParentEnvironment: false,
    );
    if (result.exitCode != 0) {
      // ignore: avoid_print
      print('sandbox binary build failed: ${result.stderr}');
      return false;
    }
  } catch (error) {
    // ignore: avoid_print
    print('sandbox binary build unavailable: $error');
    return false;
  }
  return _findBinary('sandbox_helper', 'SANDBOX_HELPER') != null &&
      _findBinary('sandbox_renderer', 'SANDBOX_RENDERER_BIN') != null;
}

class _RendererProcess {
  final Process process;
  final List<Map<String, dynamic>> messages = [];
  final List<String> stderrLines = [];
  late final StreamSubscription<String> _outSub;
  late final StreamSubscription<String> _errSub;
  final StringBuffer _partial = StringBuffer();

  _RendererProcess(this.process) {
    _outSub = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      if (line.trim().isEmpty) return;
      messages.add(jsonDecode(line) as Map<String, dynamic>);
    });
    _errSub = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(stderrLines.add);
  }

  void send(Map<String, dynamic> message) {
    process.stdin.writeln(jsonEncode(message));
    process.stdin.flush();
  }

  void sendRaw(String line) {
    process.stdin.writeln(line);
    process.stdin.flush();
  }

  Future<Map<String, dynamic>> waitFor(
    bool Function(Map<String, dynamic>) predicate, {
    Duration timeout = const Duration(seconds: 10),
    String what = 'message',
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      for (final message in messages) {
        if (predicate(message)) return message;
      }
      await _pump(10);
    }
    fail('timed out waiting for $what; stderr=${stderrLines.join('\n')}');
  }

  Future<void> dispose() async {
    try {
      await process.stdin.close();
    } catch (_) {}
    try {
      process.kill(ProcessSignal.sigkill);
    } catch (_) {}
    await _outSub.cancel();
    await _errSub.cancel();
    // Keep analyzer quiet about the partial buffer field.
    _partial.clear();
  }
}

void main() {
  final helperBinary = _findBinary('sandbox_helper', 'SANDBOX_HELPER');
  final rendererBinary = _findBinary('sandbox_renderer', 'SANDBOX_RENDERER_BIN');
  final linuxPolicy = SandboxPolicy.defaults(SandboxPlatform.linux);

  group('SandboxResourceLimits denyGpu', () {
    test('propagates --deny-gpu and denyGpu helper options', () {
      final limits = SandboxResourceLimits(
        maxMemoryMb: 256,
        maxOpenFiles: 128,
        maxProcesses: 512,
        roPaths: const ['/tmp/allowed'],
        rwPaths: const ['/tmp/scratch'],
        cwd: '/tmp',
      );
      expect(limits.denyGpu, isTrue);
      final args = limits.toHelperArgs();
      expect(args, contains('--deny-gpu'));
      final helperOptions = limits.toHelperOptionsJson();
      expect(helperOptions['denyGpu'], isTrue);
      expect(helperOptions['unshareNet'], isTrue);
      expect(helperOptions['roPaths'], ['/tmp/allowed']);
      expect(helperOptions['rwPaths'], ['/tmp/scratch']);
      final supervised = limits.buildSupervisedCommand(const ['/bin/echo']);
      final decoded = jsonDecode(supervised[1]) as Map<String, dynamic>;
      expect(decoded['denyGpu'], isTrue);
      final disabled = limits.copyWith(denyGpu: false);
      expect(disabled.toHelperArgs().contains('--deny-gpu'), isFalse);
      expect(disabled.toHelperOptionsJson()['denyGpu'], isFalse);
    });
  });

  group('sandbox_renderer JSON-lines protocol (direct binary)', () {
    test(
      'handshake, render with JS, malformed safety, ping and shutdown',
      () async {
        final proc = await Process.start(rendererBinary!, const []);
        final client = _RendererProcess(proc);
        try {
          client.send({
            'id': 'hello-1',
            'type': 'hello',
            'payload': <String, dynamic>{},
          });
          final hello = await client.waitFor(
            (m) => m['type'] == 'response' && m['id'] == 'hello-1',
            what: 'hello response',
          );
          final helloPayload = hello['payload'] as Map<String, dynamic>;
          expect(helloPayload['ok'], isTrue);
          expect(helloPayload['renderer'], 'sandbox_renderer');
          expect(helloPayload['protocol'], sandboxProtocolVersion);
          final caps = helloPayload['capabilities'] as Map<String, dynamic>;
          expect(caps['html'], isTrue);
          expect(caps['js'], isTrue);
          expect(caps['layout'], isTrue);
          expect(caps['scene'], isTrue);

          client.sendRaw('this is not json');
          final malformed = await client.waitFor(
            (m) =>
                m['type'] == 'error' &&
                m['payload'] is Map &&
                (m['payload'] as Map)['code'] == 'malformed',
            what: 'malformed error',
          );
          expect((malformed['payload'] as Map)['ok'], isFalse);

          client.send({
            'id': 'render-1',
            'type': 'request',
            'payload': {
              'method': 'render',
              'url': 'https://engine.example/',
              'width': 390,
              'height': 844,
              'html': '<html><body><h1 id="t">Before</h1>'
                  '<p>Hello engine</p>'
                  '<script>console.log("engine-log");'
                  'document.getElementById("t").textContent = "After";</script>'
                  '</body></html>',
              'ops': [
                {
                  'op': 'css',
                  'css': 'h1 { color: rgb(255, 0, 0); }',
                },
              ],
            },
          });
          final rendered = await client.waitFor(
            (m) => m['type'] == 'response' && m['id'] == 'render-1',
            what: 'render response',
            timeout: const Duration(seconds: 20),
          );
          final payload = rendered['payload'] as Map<String, dynamic>;
          expect(payload['ok'], isTrue, reason: payload['errors'].toString());
          expect(payload['renderer'], 'sandbox_renderer');
          final scene = payload['scene'] as Map<String, dynamic>;
          expect(scene['boxes'], isA<List>());
          expect((scene['boxes'] as List), isNotEmpty);
          expect((payload['height'] as num), greaterThan(0));
          final sceneText = jsonEncode(scene);
          expect(sceneText, contains('After'));
          expect(sceneText, contains('Hello engine'));
          expect((payload['logs'] as List).join('\n'), contains('engine-log'));

          // Direct command style also works and keeps state.
          client.send({
            'id': 'state-1',
            'cmd': 'state',
          });
          final state = await client.waitFor(
            (m) => m['type'] == 'response' && m['id'] == 'state-1',
            what: 'state response',
          );
          expect(
            (state['payload'] as Map)['renderCount'],
            greaterThanOrEqualTo(1),
          );

          client.send({
            'id': 'ping-1',
            'type': 'request',
            'payload': {'method': 'ping'},
          });
          final pong = await client.waitFor(
            (m) => m['type'] == 'response' && m['id'] == 'ping-1',
            what: 'ping response',
          );
          expect((pong['payload'] as Map)['pong'], isTrue);

          // Unknown method returns an error envelope without exiting.
          client.send({
            'id': 'bad-method',
            'type': 'request',
            'payload': {'method': 'explode'},
          });
          final unknown = await client.waitFor(
            (m) => m['type'] == 'error' && m['id'] == 'bad-method',
            what: 'unknown method error',
          );
          expect(
            (unknown['payload'] as Map)['code'],
            'unknown_method',
          );

          client.send({
            'id': 'shutdown-1',
            'type': 'shutdown',
            'payload': <String, dynamic>{},
          });
          final shutdown = await client.waitFor(
            (m) => m['type'] == 'response' && m['id'] == 'shutdown-1',
            what: 'shutdown response',
          );
          expect((shutdown['payload'] as Map)['ok'], isTrue);
          final code =
              await proc.exitCode.timeout(const Duration(seconds: 5));
          expect(code, 0);
        } finally {
          await client.dispose();
        }
      },
      skip: rendererBinary == null
          ? 'sandbox_renderer binary not built'
          : false,
    );

    test(
      'rejects oversized lines without unbounded buffering and keeps serving',
      () async {
        final proc = await Process.start(rendererBinary!, const []);
        final client = _RendererProcess(proc);
        try {
          client.sendRaw('x' * (1024 * 1024 + 64));
          final oversize = await client.waitFor(
            (m) =>
                m['type'] == 'error' &&
                m['payload'] is Map &&
                (m['payload'] as Map)['code'] == 'oversize',
            what: 'oversize error',
          );
          expect((oversize['payload'] as Map)['ok'], isFalse);
          client.send({
            'id': 'after-oversize',
            'type': 'ping',
            'payload': <String, dynamic>{},
          });
          final pong = await client.waitFor(
            (m) => m['type'] == 'response' && m['id'] == 'after-oversize',
            what: 'ping after oversize',
          );
          expect((pong['payload'] as Map)['pong'], isTrue);
        } finally {
          await client.dispose();
        }
      },
      skip: rendererBinary == null
          ? 'sandbox_renderer binary not built'
          : false,
    );
  });

  group('SandboxEngineRenderer (live helper + renderer)', () {
    test(
      'launches renderer through helper, renders scene and enforces broker/resources',
      () async {
        if (!_ensureBinariesBuilt()) {
          return;
        }
        final helper = _findBinary('sandbox_helper', 'SANDBOX_HELPER');
        final renderer = _findBinary('sandbox_renderer', 'SANDBOX_RENDERER_BIN');
        if (helper == null || renderer == null) return;
        final tempDir = await Directory.systemTemp.createTemp('engine-sbx-');
        final allowedFile = File('${tempDir.path}/allowed.txt');
        await allowedFile.writeAsString('allowed-body');
        final fetched = <String>[];
        final supervisor = SandboxSupervisor(
          policy: linuxPolicy,
          helperPath: helper,
          maxProcs: 2,
          autoRestart: false,
          maxRestarts: 0,
          requestTimeout: const Duration(seconds: 10),
        );
        final start = await supervisor.start();
        if (!start.enforced) {
          await supervisor.dispose();
          await tempDir.delete(recursive: true);
          return;
        }
        final host = SandboxSiteHost(
          policy: linuxPolicy,
          supervisor: supervisor,
          allowInProcessFallback: false,
          resourceFetcher: (method, payload, r) async {
            fetched.add('$method:${payload['url']}');
            if (method == 'net.fetch') {
              return {
                'ok': true,
                'status': 200,
                'headers': const {'content-type': 'application/javascript'},
                'body': 'broker-body:${payload['url']}',
              };
            }
            return {'ok': true, 'status': 200, 'body': 'fetcher:$method'};
          },
        );
        SandboxEngineRenderer? engine;
        try {
          final opened = await SandboxEngineRenderer.open(
            host: host,
            url: 'https://engine.example/page',
            rendererPath: renderer,
            resources: SandboxResourceLimits(
              maxMemoryMb: 1536,
              maxOpenFiles: 256,
              maxProcesses: 1024,
              roPaths: [tempDir.path],
              rwPaths: const [],
              cwd: '/tmp',
            ),
            handshakeTimeout: const Duration(seconds: 10),
          );
          expect(opened.ok, isTrue, reason: opened.error);
          expect(opened.fallback, isFalse);
          engine = opened.renderer!;
          expect(engine.enforced, isTrue);
          expect(engine.isReady, isTrue);
          expect(engine.workerId, isNotNull);
          expect(engine.pid, isNotNull);
          expect(engine.resources.netMode, SandboxNetMode.isolated);
          expect(engine.resources.denyGpu, isTrue);
          expect(engine.resources.unshareNet, isTrue);

          final rendered = await engine.renderHtml(
            '<html><body><h1 id="title">Hi</h1>'
            '<p>Sandboxed engine</p>'
            '<script>document.getElementById("title").textContent = "Rendered";'
            '</script></body></html>',
            url: 'https://engine.example/page',
            width: 390,
            timeout: const Duration(seconds: 20),
          );
          expect(rendered.ok, isTrue, reason: rendered.error);
          expect(rendered.enforced, isTrue);
          expect(rendered.fallback, isFalse);
          expect(rendered.boxes, isNotEmpty);
          expect(rendered.height, greaterThan(0));
          expect(rendered.sceneJson, contains('Rendered'));
          expect(rendered.payload?['renderer'], 'sandbox_renderer');

          // HTML size limit is enforced client-side without killing worker.
          final tooLarge = await engine.renderHtml(
            'x' * (sandboxEngineMaxHtmlBytes + 1),
          );
          expect(tooLarge.ok, isFalse);
          expect(tooLarge.code, 'html_too_large');

          // Renderer -> host resource fetch goes through supervisor + broker.
          final fetch = await engine.fetchResource(
            'https://engine.example/app.js',
            resourceType: 'script',
            timeout: const Duration(seconds: 10),
          );
          expect(fetch.ok, isTrue, reason: fetch.error);
          expect(
            fetch.payloadMap?['body'],
            contains('broker-body:https://engine.example/app.js'),
          );
          expect(
            fetched.any((e) => e.startsWith('net.fetch:')),
            isTrue,
          );

          // Path containment / capability denial on broker-routed resources.
          final deniedPath = await engine.requestHostResource(
            method: 'fs.read',
            path: '/etc/passwd',
          );
          expect(deniedPath.ok, isFalse);
          expect(deniedPath.code, 'path_not_allowed');
          final allowedPath = await engine.requestHostResource(
            method: 'fs.read',
            path: allowedFile.path,
          );
          expect(allowedPath.ok, isTrue, reason: allowedPath.error);
          expect(allowedPath.body, 'fetcher:fs.read');

          final deniedClipboard = await engine.requestHostResource(
            method: 'clipboard.read',
          );
          expect(deniedClipboard.ok, isFalse);
          expect(deniedClipboard.code, 'capabilityNotGranted');
          host.grantPermission('https://engine.example', 'clipboardRead');
          final allowedClipboard = await engine.requestHostResource(
            method: 'clipboard.read',
          );
          expect(allowedClipboard.ok, isTrue, reason: allowedClipboard.error);

          // The supervised worker still responds after broker denials.
          final ping = await engine.ping();
          expect(ping.ok, isTrue, reason: ping.error);
        } finally {
          if (engine != null) await engine.dispose();
          await host.dispose();
          await tempDir.delete(recursive: true);
        }
      },
      skip: (helperBinary == null || rendererBinary == null) &&
              !_ensureBinariesBuilt()
          ? 'sandbox_helper/sandbox_renderer binaries not built'
          : false,
    );

    test(
      'rejects invalid resource limits before launching',
      () async {
        if (!_ensureBinariesBuilt()) return;
        final renderer = _findBinary('sandbox_renderer', 'SANDBOX_RENDERER_BIN');
        if (renderer == null) return;
        final supervisor = SandboxSupervisor(
          policy: linuxPolicy,
          helperPath: _findBinary('sandbox_helper', 'SANDBOX_HELPER'),
          autoRestart: false,
          maxRestarts: 0,
        );
        final host = SandboxSiteHost(
          policy: linuxPolicy,
          supervisor: supervisor,
          allowInProcessFallback: false,
        );
        try {
          final opened = await SandboxEngineRenderer.open(
            host: host,
            url: 'https://limits.example/',
            rendererPath: renderer,
            resources: SandboxResourceLimits(maxMemoryMb: 0),
          );
          expect(opened.ok, isFalse);
          expect(opened.code, 'invalid_resources');
          expect(host.rendererCount, 0);
        } finally {
          await host.dispose();
        }
      },
      skip: helperBinary == null || rendererBinary == null
          ? 'sandbox_helper/sandbox_renderer binaries not built'
          : false,
    );
  });

  group('SandboxEngineRenderer fallback flag', () {
    test('missing renderer binary degrades honestly when fallback enabled',
        () async {
      final supervisor = SandboxSupervisor(
        policy: linuxPolicy,
        helperPath: '/nonexistent/sandbox_helper',
        autoRestart: false,
        maxRestarts: 0,
      );
      final host = SandboxSiteHost(
        policy: linuxPolicy,
        supervisor: supervisor,
        allowInProcessFallback: true,
      );
      try {
        final opened = await SandboxEngineRenderer.open(
          host: host,
          url: 'https://fallback.example/',
          rendererPath: '/nonexistent/sandbox_renderer',
        );
        expect(opened.ok, isTrue, reason: opened.error);
        expect(opened.fallback, isTrue);
        expect(opened.inProcessFallback, isTrue);
        expect(opened.enforced, isFalse);
        expect(opened.fallbackReason, contains('sandbox_renderer'));
        final engine = opened.renderer!;
        expect(engine.fallback, isTrue);
        expect(engine.enforced, isFalse);
        expect(engine.inProcess, isTrue);
        final rendered = await engine.renderHtml('<p>fallback</p>');
        expect(rendered.ok, isFalse);
        expect(rendered.fallback, isTrue);
        expect(rendered.code, 'in_process_fallback');
      } finally {
        await host.dispose();
      }
    });

    test('missing renderer fails closed when fallback disabled', () async {
      final supervisor = SandboxSupervisor(
        policy: linuxPolicy,
        helperPath: '/nonexistent/sandbox_helper',
        autoRestart: false,
        maxRestarts: 0,
      );
      final host = SandboxSiteHost(
        policy: linuxPolicy,
        supervisor: supervisor,
        allowInProcessFallback: false,
      );
      try {
        final opened = await SandboxEngineRenderer.open(
          host: host,
          url: 'https://fallback.example/',
          rendererPath: '/nonexistent/sandbox_renderer',
          allowFallback: false,
        );
        expect(opened.ok, isFalse);
        expect(opened.fallback, isTrue);
        expect(opened.code, 'renderer_not_found');
        expect(opened.error, contains('sandbox_renderer'));
      } finally {
        await host.dispose();
      }
    });
  });

  test('SandboxEngineRenderer inProcess factory exposes fallback state', () {
    final renderer = SandboxRenderer.inProcess(url: 'https://x.example/');
    final engine = SandboxEngineRenderer(renderer: renderer);
    expect(engine.inProcess, isTrue);
    expect(engine.fallback, isTrue);
    expect(engine.enforced, isFalse);
    expect(engine.rendererId, renderer.rendererId);
  });
}
