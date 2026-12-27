import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/security/sandbox_policy.dart';
import 'package:rust_browser/security/sandbox_protocol.dart';
import 'package:rust_browser/security/sandbox_renderer.dart';
import 'package:rust_browser/security/sandbox_resources.dart';
import 'package:rust_browser/security/sandbox_site_host.dart';
import 'package:rust_browser/security/sandbox_supervisor.dart';
import 'package:rust_browser/security/site_isolation.dart';

// ---------------------------------------------------------------------------
// Fake supervisor for deterministic renderer/host tests.
// ---------------------------------------------------------------------------

class _FakeSupervisor extends SandboxSupervisor {
  final bool fakeEnforced;
  final bool helperExists;
  bool _started = false;
  final List<Map<String, dynamic>> launches = [];
  final List<(String, SandboxEnvelope)> sent = [];
  final Map<String, SandboxWorker> _workers = {};
  final StreamController<SandboxEnvelope> _messages =
      StreamController<SandboxEnvelope>.broadcast(sync: true);
  final SandboxSupervisorProbe _probe;
  int _workerSeq = 0;
  int _pidSeq = 1000;
  bool autoRespond = true;
  bool echoMode = false;
  bool disposed = false;
  int killCount = 0;

  _FakeSupervisor({
    this.fakeEnforced = true,
    this.helperExists = true,
    SandboxPolicy? policy,
    bool autoRestart = false,
    int maxRestarts = 0,
  })  : _probe = SandboxSupervisorProbe(
          helperAvailable: helperExists,
          supervisorSupported: helperExists,
          protocolVersion: helperExists ? sandboxProtocolVersion : 0,
          noNewPrivs: helperExists,
          seccomp: helperExists,
          arch: 'x86_64',
          rawOutput: '{}',
          helperPath: helperExists ? '/fake/sandbox_helper' : null,
          error: helperExists ? null : 'sandbox_helper not found',
        ),
        super(
          policy: policy,
          maxProcs: 4,
          autoRestart: autoRestart,
          maxRestarts: maxRestarts,
        );

  @override
  bool get enforced => fakeEnforced;

  @override
  SandboxSupervisorMode get mode => fakeEnforced
      ? SandboxSupervisorMode.helper
      : SandboxSupervisorMode.directFallback;

  @override
  bool get isStarted => _started;

  @override
  String? get helperPath => helperExists ? '/fake/sandbox_helper' : null;

  @override
  SandboxSupervisorProbe? get lastProbe => _probe;

  @override
  String? get lastError =>
      fakeEnforced ? null : 'sandbox_helper unavailable (fake)';

  @override
  List<SandboxWorker> get workers => List.unmodifiable(_workers.values);

  @override
  SandboxWorker? worker(String id) => _workers[id];

  @override
  Stream<SandboxEnvelope> get messages => _messages.stream;

  @override
  Future<SandboxSupervisorProbe> probe({
    Duration timeout = SandboxSupervisor.defaultProbeTimeout,
  }) async =>
      _probe;

  @override
  Future<SandboxSupervisorStartResult> start() async {
    _started = true;
    final probe = _probe;
    return SandboxSupervisorStartResult(
      ok: true,
      enforced: fakeEnforced,
      mode: mode,
      probe: probe,
      helperPid: fakeEnforced ? 555 : null,
      fallbackReason: fakeEnforced ? null : 'sandbox_helper unavailable',
      detail: fakeEnforced ? 'fake helper ready' : 'fake direct fallback',
    );
  }

  @override
  Future<SandboxWorkerLaunchResult> launchWorker({
    required String siteKey,
    required ProcessRole role,
    List<String>? command,
    Duration? timeout,
    Set<SandboxCapability> requestedCapabilities = const {},
    Set<String> grantedPermissions = const {},
  }) async {
    final args = command ?? const <String>[];
    if (args.isEmpty) {
      return const SandboxWorkerLaunchResult(
        ok: false,
        enforced: false,
        error: 'empty command',
      );
    }
    final workerId = 'worker-${++_workerSeq}';
    final assignment = siteManager.assign(
      url: siteKey,
      documentId: workerId,
      siteKey: siteKeyFor(siteKey, opaqueNonce: siteKey),
      opaqueNonce: siteKey,
    );
    final now = DateTime.now();
    final worker = SandboxWorker(
      id: workerId,
      siteKey: assignment.siteKey.serialized,
      role: role,
      command: args,
      timeout: timeout,
      createdAt: now,
      startedAt: now,
      lastActivityAt: now,
      enforced: fakeEnforced,
      siteProcessId: assignment.processId,
      pid: ++_pidSeq,
      state: SandboxWorkerState.running,
    );
    _workers[workerId] = worker;
    launches.add({
      'workerId': workerId,
      'siteKey': siteKey,
      'role': role.name,
      'command': args,
      'siteProcessId': assignment.processId,
    });
    return SandboxWorkerLaunchResult(
      ok: true,
      worker: worker,
      enforced: fakeEnforced,
      fallbackReason: fakeEnforced ? null : 'sandbox_helper unavailable',
    );
  }

  @override
  Future<SandboxSupervisorResult> send(
    String id,
    Object message, {
    Duration? timeout,
  }) async {
    if (disposed) {
      return const SandboxSupervisorResult(
        ok: false,
        enforced: false,
        code: 'disposed',
        error: 'disposed',
      );
    }
    final envelope = message is SandboxEnvelope
        ? message
        : SandboxEnvelope.fromJson(
            message is Map ? message : <String, dynamic>{},
          );
    sent.add((id, envelope));
    final worker = _workers[id];
    if (worker == null) {
      return SandboxSupervisorResult.failure(
        enforced: fakeEnforced,
        code: 'unknown_worker',
        error: 'unknown worker $id',
      );
    }
    if (envelope.type == SandboxMessageType.shutdown) {
      worker.state = SandboxWorkerState.killed;
      return SandboxSupervisorResult.success(
        enforced: fakeEnforced,
        workerId: id,
        pid: worker.pid,
      );
    }
    if (autoRespond && envelope.id != null) {
      final reqId = envelope.id!;
      final payload = envelope.payload is Map
          ? Map<String, dynamic>.from(envelope.payload as Map)
          : <String, dynamic>{};
      Future<void>.microtask(() {
        if (disposed || _messages.isClosed) return;
        if (echoMode) {
          _messages.add(SandboxEnvelope(
            id: reqId,
            type: envelope.type,
            payload: envelope.payload,
            seq: 1,
            pid: worker.pid,
            workerId: id,
          ));
          return;
        }
        if (envelope.type == SandboxMessageType.error) {
          _messages.add(SandboxEnvelope(
            id: reqId,
            type: SandboxMessageType.error,
            payload: payload,
            seq: 1,
            pid: worker.pid,
            workerId: id,
          ));
          return;
        }
        _messages.add(SandboxEnvelope(
          id: reqId,
          type: SandboxMessageType.response,
          payload: {
            'ok': true,
            'method': payload['method'] ?? envelope.type.name,
            'echo': payload,
            'payload': payload,
          },
          seq: 1,
          pid: worker.pid,
          workerId: id,
        ));
      });
    }
    return SandboxSupervisorResult.success(
      enforced: fakeEnforced,
      workerId: id,
      pid: worker.pid,
    );
  }

  @override
  Future<SandboxSupervisorResult> killWorker(String id) async {
    killCount += 1;
    final worker = _workers[id];
    if (worker != null) {
      worker.state = SandboxWorkerState.killed;
    }
    return SandboxSupervisorResult.success(
      enforced: fakeEnforced,
      workerId: id,
      pid: worker?.pid,
    );
  }

  void pushEnvelope(SandboxEnvelope envelope) {
    if (!_messages.isClosed) _messages.add(envelope);
  }

  void pushEvent(
    String event,
    Map<String, dynamic> data, {
    required String workerId,
    int? pid,
  }) {
    final worker = _workers[workerId];
    pushEnvelope(SandboxEnvelope(
      type: SandboxMessageType.event,
      payload: {'event': event, ...data},
      pid: pid ?? worker?.pid ?? 0,
      workerId: workerId,
    ));
  }

  Future<void> simulateExit(
    String workerId, {
    int? exitCode = 1,
    int? signal,
    String reason = 'exited',
  }) async {
    final worker = _workers[workerId];
    if (worker == null) return;
    worker.state = exitCode == 0 && signal == null
        ? SandboxWorkerState.exited
        : SandboxWorkerState.failed;
    pushEvent(
      'worker-exited',
      {
        'workerId': workerId,
        'pid': worker.pid,
        'exitCode': exitCode,
        'signal': signal,
        'reason': reason,
      },
      workerId: workerId,
    );
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    if (!_messages.isClosed) await _messages.close();
  }
}

Future<void> _pump([int ms = 20]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

Future<void> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
  String what = 'condition',
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (predicate()) return;
    await _pump(10);
  }
  fail('timed out waiting for $what');
}

String? _findHelperBinary() {
  final env = Platform.environment['SANDBOX_HELPER'];
  if (env != null && env.isNotEmpty && File(env).existsSync()) return env;
  final cwd = Directory.current.path;
  for (final candidate in <String>[
    '$cwd/../engine/target/debug/sandbox_helper',
    '$cwd/engine/target/debug/sandbox_helper',
    '/root/rust_browser/engine/target/debug/sandbox_helper',
  ]) {
    if (File(candidate).existsSync()) return candidate;
  }
  return null;
}

void main() {
  final linuxPolicy = SandboxPolicy.defaults(SandboxPlatform.linux);
  final helperBinary = _findHelperBinary();

  group('SandboxResourceLimits', () {
    test('validates limits, paths and builds helper/supervisor args', () {
      final limits = SandboxResourceLimits(
        maxMemoryMb: 256,
        maxOpenFiles: 128,
        maxProcesses: 32,
        roPaths: const ['/tmp/allowed'],
        rwPaths: const ['/tmp/scratch'],
        cwd: '/tmp',
      );
      expect(limits.validate(), isEmpty);
      final args = limits.toHelperArgs();
      expect(args, containsAll(<String>[
        '--unshare-net',
        '--unshare-mount',
        '--unshare-user',
        '--no-new-privs',
        '--ro-path',
        '/tmp/allowed',
        '--rw-path',
        '/tmp/scratch',
        '--rlimit-nofile',
        '128',
        '--rlimit-nproc',
        '32',
        '--max-memory-mb',
        '256',
        '--cwd',
        '/tmp',
      ]));
      final workerArgs = limits.buildWorkerArgs(const ['/bin/echo', 'ok']);
      expect(workerArgs.sublist(workerArgs.length - 3),
          ['--', '/bin/echo', 'ok']);
      final supervised = limits.buildSupervisedCommand(const ['/bin/echo']);
      expect(supervised.first, '--worker-options');
      final decoded = jsonDecode(supervised[1]) as Map<String, dynamic>;
      expect(decoded['unshareNet'], isTrue);
      expect(decoded['rlimitNofile'], 128);
      expect(decoded['rlimitNproc'], 32);
      expect(decoded['maxMemoryMb'], 256);
      expect(decoded['roPaths'], ['/tmp/allowed']);
      expect(decoded['cwd'], '/tmp');
      expect(supervised.sublist(2), ['--', '/bin/echo']);
    });

    test('rejects invalid values and overlapping paths', () {
      expect(
        SandboxResourceLimits(roPaths: const ['relative/path']).validate(),
        isNotEmpty,
      );
      expect(
        SandboxResourceLimits(roPaths: const ['/tmp/a/../b']).validate(),
        isNotEmpty,
      );
      expect(
        SandboxResourceLimits(maxOpenFiles: 0).validate(),
        isNotEmpty,
      );
      expect(
        SandboxResourceLimits(maxProcesses: 99999999).validate(),
        isNotEmpty,
      );
      expect(
        SandboxResourceLimits(maxMemoryMb: -1).validate(),
        isNotEmpty,
      );
      expect(
        SandboxResourceLimits(
          roPaths: const ['/tmp/same'],
          rwPaths: const ['/tmp/same'],
        ).validate(),
        isNotEmpty,
      );
      expect(
        SandboxResourceLimits(noNewPrivs: false).validate(),
        isNotEmpty,
      );
      expect(
        SandboxResourceLimits(cwd: 'tmp').validate(),
        isNotEmpty,
      );
      expect(
        () => SandboxResourceLimits(roPaths: const ['rel']).buildWorkerArgs(
          const ['/bin/true'],
        ),
        throwsArgumentError,
      );
    });

    test('path root containment is lexical and rejects traversal', () {
      expect(isPathWithinRoots('/tmp/allowed/a.txt', ['/tmp/allowed']), isTrue);
      expect(isPathWithinRoots('/tmp/allowed', ['/tmp/allowed']), isTrue);
      expect(isPathWithinRoots('/tmp/allowed2/a', ['/tmp/allowed']), isFalse);
      expect(isPathWithinRoots('/tmp/allowed/../secret', ['/tmp/allowed']), isFalse);
      expect(isPathWithinRoots('relative', ['/tmp/allowed']), isFalse);
      expect(canonicalizeResourcePath('/tmp//a/./b'), '/tmp/a/b');
    });
  });

  group('SandboxRenderer (fake supervisor)', () {
    test('performs hello handshake, dispatches IPC and shuts down', () async {
      final supervisor = _FakeSupervisor(policy: linuxPolicy, fakeEnforced: true);
      final renderer = SandboxRenderer(
        url: 'https://a.example/page',
        supervisor: supervisor,
        command: const ['/bin/mock-renderer'],
        resources: SandboxResourceLimits(
          maxMemoryMb: 128,
          maxOpenFiles: 64,
          maxProcesses: 16,
          roPaths: const ['/tmp/allowed'],
          cwd: '/tmp',
        ),
        crossOriginIsolated: true,
      );
      var readyCalls = 0;
      renderer.onReady = (_) => readyCalls++;
      final start = await renderer.start();
      expect(start.ok, isTrue, reason: start.error);
      expect(start.enforced, isTrue);
      expect(start.state, SandboxRendererState.ready);
      expect(renderer.workerId, 'worker-1');
      expect(renderer.pid, isNotNull);
      expect(renderer.siteProcessId, isNotNull);
      expect(readyCalls, 1);
      expect(supervisor.launches, hasLength(1));
      final launchCommand =
          supervisor.launches.single['command'] as List<String>;
      expect(launchCommand.first, '--worker-options');
      final optionsJson =
          jsonDecode(launchCommand[1]) as Map<String, dynamic>;
      expect(optionsJson['maxMemoryMb'], 128);
      expect(optionsJson['rlimitNofile'], 64);
      expect(optionsJson['rlimitNproc'], 16);
      expect(optionsJson['roPaths'], ['/tmp/allowed']);
      expect(optionsJson['unshareNet'], isTrue);
      expect(launchCommand.sublist(2), ['--', '/bin/mock-renderer']);

      final hello = supervisor.sent.first.$2;
      expect(hello.type, SandboxMessageType.hello);
      expect(hello.id, isNotNull);
      expect((hello.payload as Map)['rendererId'], renderer.rendererId);
      expect((hello.payload as Map)['crossOriginIsolated'], isTrue);

      final nav = await renderer.navigate('https://a.example/next');
      expect(nav.ok, isTrue, reason: nav.error);
      expect(nav.payloadMap?['method'], 'navigate');
      expect((nav.payloadMap?['echo'] as Map)['url'], 'https://a.example/next');

      final rendered = await renderer.render(const {'layers': 2});
      expect(rendered.ok, isTrue);
      expect(rendered.payloadMap?['method'], 'render');

      final cmd = await renderer.dispatchCommand('set-title', payload: {'t': 'x'});
      expect(cmd.ok, isTrue);
      expect(cmd.payloadMap?['method'], 'command');

      final fetch = await renderer.fetchResource('https://a.example/r',
          resourceType: 'script');
      expect(fetch.ok, isTrue);
      expect(fetch.payloadMap?['method'], 'resource.fetch');

      await renderer.shutdown();
      expect(renderer.state, SandboxRendererState.stopped);
      expect(renderer.isDisposed, isFalse);
      await renderer.dispose();
      expect(renderer.isDisposed, isTrue);
      await supervisor.dispose();
    });

    test('handles renderer resource request and sends response/error', () async {
      final supervisor = _FakeSupervisor(policy: linuxPolicy, fakeEnforced: true);
      final renderer = SandboxRenderer(
        url: 'https://res.example/',
        supervisor: supervisor,
        command: const ['/bin/mock-renderer'],
      );
      final received = <SandboxRendererResourceRequest>[];
      renderer.resourceHandler = (r, request) {
        received.add(request);
        if (request.url.contains('deny')) {
          return SandboxRendererResourceResponse.failure(
            'denied',
            'nope',
          );
        }
        return SandboxRendererResourceResponse.success(body: 'ok-body');
      };
      final start = await renderer.start();
      expect(start.ok, isTrue);
      final workerId = renderer.workerId!;
      final pid = renderer.pid!;

      supervisor.pushEnvelope(SandboxEnvelope(
        id: 'res-1',
        type: SandboxMessageType.request,
        payload: {
          'method': 'net.fetch',
          'url': 'https://res.example/a.js',
          'headers': {'accept': '*/*'},
        },
        pid: pid,
        workerId: workerId,
      ));
      await _waitFor(
        () => supervisor.sent.any(
          (e) => e.$2.id == 'res-1' && e.$2.type == SandboxMessageType.response,
        ),
        what: 'resource response envelope',
      );
      expect(received, hasLength(1));
      expect(received.first.method, 'net.fetch');
      expect(received.first.headers['accept'], '*/*');
      final response = supervisor.sent
          .firstWhere((e) => e.$2.id == 'res-1' && e.$2.type == SandboxMessageType.response)
          .$2;
      expect((response.payload as Map)['ok'], isTrue);
      expect((response.payload as Map)['body'], 'ok-body');

      supervisor.pushEnvelope(SandboxEnvelope(
        id: 'res-2',
        type: SandboxMessageType.request,
        payload: {'method': 'fs.read', 'url': 'https://res.example/deny'},
        pid: pid,
        workerId: workerId,
      ));
      await _waitFor(
        () => supervisor.sent.any(
          (e) => e.$2.id == 'res-2' && e.$2.type == SandboxMessageType.error,
        ),
        what: 'resource error envelope',
      );
      final errorEnvelope = supervisor.sent
          .firstWhere((e) => e.$2.id == 'res-2' && e.$2.type == SandboxMessageType.error)
          .$2;
      expect((errorEnvelope.payload as Map)['code'], 'denied');

      await renderer.dispose();
      await supervisor.dispose();
    });

    test('recovers from a crashed worker by relaunching and re-handshaking',
        () async {
      final supervisor = _FakeSupervisor(policy: linuxPolicy, fakeEnforced: true);
      final crashes = <SandboxRendererCrashInfo>[];
      var restarts = 0;
      final renderer = SandboxRenderer(
        url: 'https://crash.example/',
        supervisor: supervisor,
        command: const ['/bin/mock-renderer'],
        autoRecover: true,
        maxRecoveryAttempts: 2,
      );
      renderer.onCrash = (_, info) => crashes.add(info);
      renderer.onRestart = (_, attempt) {
        expect(attempt, greaterThan(0));
        restarts++;
      };
      final start = await renderer.start();
      expect(start.ok, isTrue);
      final firstWorker = renderer.workerId!;
      final firstPid = renderer.pid;
      await supervisor.simulateExit(firstWorker, exitCode: 1);
      await _waitFor(
        () =>
            renderer.state == SandboxRendererState.ready &&
            renderer.workerId != firstWorker,
        what: 'renderer recovery',
      );
      expect(crashes, hasLength(1));
      expect(restarts, 1);
      expect(renderer.restartCount, 1);
      expect(renderer.workerId, isNot(firstWorker));
      expect(renderer.pid, isNot(firstPid));
      final result = await renderer.dispatchCommand('after-crash');
      expect(result.ok, isTrue);
      expect(supervisor.launches, hasLength(2));
      await renderer.dispose();
      await supervisor.dispose();
    });

    test('accepts echo-style worker responses for hello and requests', () async {
      final supervisor = _FakeSupervisor(policy: linuxPolicy, fakeEnforced: true)
        ..echoMode = true;
      final renderer = SandboxRenderer(
        url: 'https://echo.example/',
        supervisor: supervisor,
        command: const ['/bin/cat'],
      );
      final start = await renderer.start();
      expect(start.ok, isTrue, reason: start.error);
      final nav = await renderer.navigate('https://echo.example/x');
      expect(nav.ok, isTrue);
      expect(nav.echoed, isTrue);
      await renderer.dispose();
      await supervisor.dispose();
    });
  });

  group('SandboxSiteHost (fake supervisor)', () {
    test('orchestrates renderers, COOP/COEP isolation decision and limits',
        () async {
      final supervisor = _FakeSupervisor(policy: linuxPolicy, fakeEnforced: true);
      final host = SandboxSiteHost(
        policy: linuxPolicy,
        supervisor: supervisor,
        maxRenderers: 1,
        defaultResources: SandboxResourceLimits(maxMemoryMb: 128),
      );
      final isolated = await host.openRenderer(
        'https://isolated.example/',
        responseHeaders: const {
          'Cross-Origin-Opener-Policy': 'same-origin',
          'Cross-Origin-Embedder-Policy': 'require-corp',
        },
      );
      expect(isolated.ok, isTrue, reason: isolated.error);
      expect(isolated.enforced, isTrue);
      expect(isolated.crossOriginIsolated, isTrue);
      expect(isolated.isolationContext?.allowsSharedArrayBuffer, isTrue);
      expect(isolated.renderer?.siteProcessId, isNotNull);
      expect(isolated.renderer?.isReady, isTrue);
      expect(host.enforced, isTrue);
      expect(host.rendererCount, 1);

      final blocked = await host.openRenderer('https://other.example/');
      expect(blocked.ok, isFalse);
      expect(blocked.code, 'max_renderers');

      await host.closeRenderer(isolated.renderer!);
      expect(host.rendererCount, 0);

      final notIsolated = await host.openRenderer(
        'https://isolated.example/',
        responseHeaders: const {
          'Cross-Origin-Opener-Policy': 'same-origin',
        },
      );
      expect(notIsolated.ok, isTrue);
      expect(notIsolated.crossOriginIsolated, isFalse);
      expect(notIsolated.isolationContext?.allowsSharedArrayBuffer, isFalse);
      await host.dispose();
    });

    test('reuses same-site renderer only when requested and isolation matches',
        () async {
      final supervisor = _FakeSupervisor(policy: linuxPolicy, fakeEnforced: true);
      final host = SandboxSiteHost(
        policy: linuxPolicy,
        supervisor: supervisor,
        maxRenderers: 2,
      );
      final first = await host.openRenderer('https://site.example/a',
          reuseExisting: true);
      expect(first.ok, isTrue);
      final second = await host.openRenderer('https://site.example/b',
          reuseExisting: true);
      expect(second.ok, isTrue);
      expect(second.reused, isTrue);
      expect(second.rendererId, first.rendererId);
      expect(host.rendererCount, 1);
      await host.dispose();
    });

    test('enforces total memory limit across renderers', () async {
      final supervisor = _FakeSupervisor(policy: linuxPolicy, fakeEnforced: true);
      final host = SandboxSiteHost(
        policy: linuxPolicy,
        supervisor: supervisor,
        maxRenderers: 3,
        maxTotalMemoryMb: 256,
        defaultResources: SandboxResourceLimits(maxMemoryMb: 200),
      );
      final first = await host.openRenderer('https://mem1.example/');
      expect(first.ok, isTrue);
      final second = await host.openRenderer('https://mem2.example/');
      expect(second.ok, isFalse);
      expect(second.code, 'memory_limit_exceeded');
      await host.dispose();
    });

    test('routes resource requests through broker policy and allowed roots',
        () async {
      final supervisor = _FakeSupervisor(policy: linuxPolicy, fakeEnforced: true);
      final fetcherCalls = <String>[];
      final host = SandboxSiteHost(
        policy: linuxPolicy,
        supervisor: supervisor,
        maxRenderers: 2,
        defaultResources: SandboxResourceLimits(
          roPaths: const ['/tmp/allowed'],
          rwPaths: const ['/tmp/scratch'],
        ),
        resourceFetcher: (method, payload, renderer) async {
          fetcherCalls.add(method);
          if (method == 'net.fetch') {
            return {
              'ok': true,
              'status': 200,
              'headers': {'content-type': 'text/plain'},
              'body': 'net-body:${payload['url']}',
            };
          }
          return {'ok': true, 'status': 200, 'body': 'fetcher:$method'};
        },
      );
      final opened = await host.openRenderer('https://a.example/');
      expect(opened.ok, isTrue);
      final renderer = opened.renderer!;

      final net = await host.handleResourceRequest(
        renderer,
        const SandboxRendererResourceRequest(
          method: 'net.fetch',
          url: 'https://a.example/data',
          payload: {'method': 'net.fetch', 'url': 'https://a.example/data'},
        ),
      );
      expect(net.ok, isTrue, reason: net.error);
      expect(net.body, contains('net-body'));
      expect(fetcherCalls, ['net.fetch']);

      final deniedPath = await host.handleResourceRequest(
        renderer,
        const SandboxRendererResourceRequest(
          method: 'fs.read',
          path: '/etc/passwd',
          payload: {'method': 'fs.read', 'path': '/etc/passwd'},
        ),
      );
      expect(deniedPath.ok, isFalse);
      expect(deniedPath.code, 'path_not_allowed');

      final allowedPath = await host.handleResourceRequest(
        renderer,
        const SandboxRendererResourceRequest(
          method: 'fs.read',
          path: '/tmp/allowed/file.txt',
          payload: {'method': 'fs.read', 'path': '/tmp/allowed/file.txt'},
        ),
      );
      expect(allowedPath.ok, isTrue, reason: allowedPath.error);

      final writeDenied = await host.handleResourceRequest(
        renderer,
        const SandboxRendererResourceRequest(
          method: 'fs.write',
          path: '/tmp/outside/file.txt',
          payload: {'method': 'fs.write', 'path': '/tmp/outside/file.txt'},
        ),
      );
      expect(writeDenied.ok, isFalse);
      expect(writeDenied.code, 'path_not_allowed');

      final writeAllowed = await host.handleResourceRequest(
        renderer,
        const SandboxRendererResourceRequest(
          method: 'fs.write',
          path: '/tmp/scratch/file.txt',
          payload: {'method': 'fs.write', 'path': '/tmp/scratch/file.txt'},
        ),
      );
      expect(writeAllowed.ok, isTrue, reason: writeAllowed.error);

      final unknown = await host.handleResourceRequest(
        renderer,
        const SandboxRendererResourceRequest(
          method: 'shell.exec',
          payload: {'method': 'shell.exec'},
        ),
      );
      expect(unknown.ok, isFalse);
      expect(unknown.code, 'method_not_allowed');

      await host.dispose();
    });

    test('gates clipboard/media/permission resources and sharedMemory on COI',
        () async {
      final supervisor = _FakeSupervisor(policy: linuxPolicy, fakeEnforced: true);
      final host = SandboxSiteHost(
        policy: linuxPolicy,
        supervisor: supervisor,
        maxRenderers: 2,
      );
      final opened = await host.openRenderer('https://perm.example/');
      expect(opened.ok, isTrue);
      final renderer = opened.renderer!;

      final clipboardDenied = await host.handleResourceRequest(
        renderer,
        const SandboxRendererResourceRequest(
          method: 'clipboard.read',
          payload: {'method': 'clipboard.read'},
        ),
      );
      expect(clipboardDenied.ok, isFalse);
      expect(clipboardDenied.code, 'capabilityNotGranted');

      final mediaDenied = await host.handleResourceRequest(
        renderer,
        const SandboxRendererResourceRequest(
          method: 'media.play',
          payload: {'method': 'media.play'},
        ),
      );
      expect(mediaDenied.ok, isFalse);
      expect(mediaDenied.code, 'capabilityNotGranted');

      host.grantPermission('https://perm.example/', 'clipboardRead');
      host.grantPermission('https://perm.example', 'media');
      final clipboardAllowed = await host.handleResourceRequest(
        renderer,
        const SandboxRendererResourceRequest(
          method: 'clipboard.read',
          payload: {'method': 'clipboard.read'},
        ),
      );
      expect(clipboardAllowed.ok, isTrue, reason: clipboardAllowed.error);
      final mediaAllowed = await host.handleResourceRequest(
        renderer,
        const SandboxRendererResourceRequest(
          method: 'media.play',
          payload: {'method': 'media.play'},
        ),
      );
      expect(mediaAllowed.ok, isTrue, reason: mediaAllowed.error);

      // sharedMemory also requires a permission grant AND cross-origin
      // isolation; non-isolated renderer must be denied first.
      host.grantPermission('https://perm.example/', 'sharedMemory');
      final sharedDenied = await host.handleResourceRequest(
        renderer,
        const SandboxRendererResourceRequest(
          method: 'sharedMemory.create',
          payload: {'method': 'sharedMemory.create'},
        ),
      );
      expect(sharedDenied.ok, isFalse);
      expect(sharedDenied.code, 'cross_origin_isolation_required');

      final isolated = await host.openRenderer(
        'https://isolated-perm.example/',
        responseHeaders: const {
          'Cross-Origin-Opener-Policy': 'same-origin',
          'Cross-Origin-Embedder-Policy': 'require-corp',
        },
      );
      expect(isolated.ok, isTrue);
      host.grantPermission('https://isolated-perm.example', 'sharedMemory');
      final sharedAllowed = await host.handleResourceRequest(
        isolated.renderer!,
        const SandboxRendererResourceRequest(
          method: 'sharedMemory.create',
          payload: {'method': 'sharedMemory.create'},
        ),
      );
      expect(sharedAllowed.ok, isTrue, reason: sharedAllowed.error);

      expect(
        host.auditLog.any((e) => !e.allowed && e.code == 'capabilityNotGranted'),
        isTrue,
      );
      await host.dispose();
    });

    test('falls back to honest in-process/unenforced mode when helper absent',
        () async {
      final supervisor = _FakeSupervisor(
        policy: linuxPolicy,
        fakeEnforced: false,
        helperExists: false,
      );
      final host = SandboxSiteHost(
        policy: linuxPolicy,
        supervisor: supervisor,
        allowInProcessFallback: true,
      );
      final opened = await host.openRenderer('https://fallback.example/');
      expect(opened.ok, isTrue, reason: opened.error);
      expect(opened.enforced, isFalse);
      expect(opened.inProcessFallback, isTrue);
      expect(opened.renderer?.inProcess, isTrue);
      expect(opened.renderer?.state, SandboxRendererState.ready);
      expect(host.enforced, isFalse);
      expect(host.fallbackMode, isTrue);
      expect(host.usesInProcessFallback, isTrue);
      expect(opened.renderer?.fallbackReason, isNotNull);

      final nav = await opened.renderer!.navigate('https://fallback.example/2');
      expect(nav.ok, isTrue);
      expect(nav.inProcess, isTrue);
      expect(nav.enforced, isFalse);
      final cmd = await opened.renderer!.dispatchCommand('ping');
      expect(cmd.ok, isTrue);
      expect(cmd.inProcess, isTrue);

      // Broker policy checks still apply in fallback mode.
      final denied = await host.handleResourceRequest(
        opened.renderer!,
        const SandboxRendererResourceRequest(
          method: 'clipboard.read',
          payload: {'method': 'clipboard.read'},
        ),
      );
      expect(denied.ok, isFalse);
      expect(denied.code, 'capabilityNotGranted');

      await host.dispose();
      expect(host.isDisposed, isTrue);
    });
  });

  group('sandbox_helper CLI (live binary)', () {
    test(
      '--check --json reports namespaces, rlimits and helper capabilities',
      () async {
        final process = await Process.run(
          helperBinary!,
          const ['--check', '--json'],
          stdoutEncoding: utf8,
        ).timeout(const Duration(seconds: 10));
        expect(process.exitCode, 0, reason: '${process.stderr}');
        final json = jsonDecode(process.stdout as String) as Map<String, dynamic>;
        final namespaces = json['namespaces'] as Map<String, dynamic>;
        for (final key in const ['user', 'mount', 'net', 'pid']) {
          expect(namespaces[key], isA<bool>(), reason: 'namespace $key');
        }
        expect(json['rlimits'], isTrue);
        final caps = json['helper_capabilities'] as Map<String, dynamic>;
        expect(caps['rlimits'], isTrue);
        expect(caps['cwd'], isTrue);
        expect(caps['envSanitize'], isTrue);
        expect((caps['namespaces'] as Map)['user'], isA<bool>());
        expect((caps['workerOptions'] as List).contains('--unshare-net'), isTrue);
        expect(json['supervisor'], isTrue);
        expect(json['protocol_version'], sandboxProtocolVersion);
        expect(json['seccomp'], isA<bool>());
        expect(json['no_new_privs'], isA<bool>());
      },
      skip: helperBinary == null
          ? 'sandbox_helper binary not built (run cargo build --bin sandbox_helper)'
          : false,
    );

    test(
      'rejects malformed worker/supervisor options',
      () async {
        for (final args in <List<String>>[
          ['--worker', '--cwd', 'relative', '--', '/bin/true'],
          ['--worker', '--unknown-flag', '--', '/bin/true'],
          ['--worker', '--rlimit-nofile', '0', '--', '/bin/true'],
          ['--worker', '--max-memory-mb', 'abc', '--', '/bin/true'],
          ['--worker', '--ro-path', '/tmp/a', '--rw-path', '/tmp/a', '--', '/bin/true'],
          ['--supervise', '--max-procs', '1', '--ro-path', 'relative'],
          ['--supervise', '--max-procs', '1', '--rlimit-nproc', '99999999'],
        ]) {
          final result = await Process.run(
            helperBinary!,
            args,
            stdoutEncoding: utf8,
            stderrEncoding: utf8,
          ).timeout(const Duration(seconds: 10));
          expect(result.exitCode, 2, reason: 'args=$args stderr=${result.stderr}');
        }
      },
      skip: helperBinary == null
          ? 'sandbox_helper binary not built (run cargo build --bin sandbox_helper)'
          : false,
    );

    test(
      'runs a restricted worker with rlimits, cwd and env sanitization',
      () async {
        final result = await Process.run(
          helperBinary!,
          const [
            '--worker',
            '--no-new-privs',
            '--rlimit-nofile',
            '64',
            '--rlimit-nproc',
            '1024',
            '--max-memory-mb',
            '512',
            '--cwd',
            '/tmp',
            '--',
            '/bin/sh',
            '-c',
            r'printf "cwd=%s nofile=%s ldpath=[%s] timeout=[%s]\n" "$(pwd)" "$(ulimit -n)" "$LD_LIBRARY_PATH" "$SANDBOX_TIMEOUT_SECS"',
          ],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
          environment: const {
            'LD_LIBRARY_PATH': '/nonexistent/preload',
            'SANDBOX_TIMEOUT_SECS': '99',
          },
          includeParentEnvironment: true,
        ).timeout(const Duration(seconds: 10));
        expect(result.exitCode, 0, reason: '${result.stderr}');
        final out = result.stdout as String;
        expect(out, contains('cwd=/tmp'));
        expect(out, contains('nofile=64'));
        expect(out, contains('ldpath=[]'));
        expect(out, contains('timeout=[]'));
      },
      skip: helperBinary == null
          ? 'sandbox_helper binary not built (run cargo build --bin sandbox_helper)'
          : false,
    );

    test(
      'gracefully skips unavailable namespaces without breaking worker runs',
      () async {
        final result = await Process.run(
          helperBinary!,
          const [
            '--worker',
            '--unshare-net',
            '--unshare-mount',
            '--unshare-user',
            '--ro-path',
            '/tmp',
            '--',
            '/bin/sh',
            '-c',
            'echo namespace-skip-ok',
          ],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        ).timeout(const Duration(seconds: 10));
        expect(result.exitCode, 0, reason: '${result.stderr}');
        expect(result.stdout, contains('namespace-skip-ok'));
      },
      skip: helperBinary == null
          ? 'sandbox_helper binary not built (run cargo build --bin sandbox_helper)'
          : false,
    );

    test(
      'supervisor hello reports capabilities and launch options propagate',
      () async {
        final proc = await Process.start(
          helperBinary!,
          const ['--supervise', '--max-procs', '2', '--json-lines'],
        );
        final messages = <Map<String, dynamic>>[];
        final stderrLines = <String>[];
        final stdoutSub = proc.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
          if (line.trim().isEmpty) return;
          messages.add(jsonDecode(line) as Map<String, dynamic>);
        });
        final stderrSub = proc.stderr
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen(stderrLines.add);

        void send(Map<String, dynamic> msg) {
          proc.stdin.writeln(jsonEncode(msg));
          proc.stdin.flush();
        }

        Future<Map<String, dynamic>> waitFor(
          bool Function(Map<String, dynamic>) predicate,
          String what,
        ) async {
          final deadline = DateTime.now().add(const Duration(seconds: 8));
          while (DateTime.now().isBefore(deadline)) {
            for (final msg in messages) {
              if (predicate(msg)) return msg;
            }
            await _pump(20);
          }
          fail('timed out waiting for $what; stderr=${stderrLines.join('\n')}');
        }

        try {
          final ready = await waitFor(
            (m) =>
                m['type'] == 'event' &&
                m['payload'] is Map &&
                (m['payload'] as Map)['event'] == 'ready',
            'ready event',
          );
          final readyCaps = (ready['payload'] as Map)['capabilities'] as Map;
          expect((readyCaps['namespaces'] as Map)['user'], isA<bool>());
          expect(readyCaps['rlimits'], isTrue);

          send({'id': 'hello-1', 'type': 'hello', 'payload': {}});
          final hello = await waitFor(
            (m) => m['type'] == 'response' && m['id'] == 'hello-1',
            'hello response',
          );
          final helloCaps = (hello['payload'] as Map)['capabilities'] as Map;
          expect(helloCaps['rlimits'], isTrue);
          expect((helloCaps['workerOptions'] as List).contains('--ro-path'), isTrue);

          // Malformed/denied launch options are rejected.
          send({
            'id': 'bad-opt',
            'type': 'launch',
            'payload': {
              'workerId': 'bad',
              'command': ['/bin/cat'],
              'options': {'bogusOption': true},
            },
          });
          final bad = await waitFor(
            (m) => m['type'] == 'error' && m['id'] == 'bad-opt',
            'invalid options error',
          );
          expect((bad['payload'] as Map)['code'], 'invalid_options');

          send({
            'id': 'deny-opt',
            'type': 'launch',
            'payload': {
              'workerId': 'deny',
              'command': ['/bin/cat'],
              'options': {'noNewPrivs': false},
            },
          });
          final denied = await waitFor(
            (m) => m['type'] == 'error' && m['id'] == 'deny-opt',
            'denied option error',
          );
          expect((denied['payload'] as Map)['code'], 'denied_option');

          send({
            'id': 'launch-1',
            'type': 'launch',
            'payload': {
              'workerId': 'opt-worker',
              'command': ['/bin/cat'],
              'options': {
                'unshareNet': true,
                'roPaths': ['/tmp'],
                'rlimitNofile': 48,
                'maxMemoryMb': 256,
                'cwd': '/tmp',
              },
            },
          });
          final launch = await waitFor(
            (m) => m['type'] == 'response' && m['id'] == 'launch-1',
            'launch response',
          );
          final launchedOptions = (launch['payload'] as Map)['options'] as Map;
          expect(launchedOptions['unshareNet'], isTrue);
          expect(launchedOptions['rlimitNofile'], 48);
          expect(launchedOptions['maxMemoryMb'], 256);
          expect(launchedOptions['cwd'], '/tmp');
          final pid = (launch['payload'] as Map)['pid'] as int;

          send({
            'id': 'send-1',
            'type': 'send',
            'payload': {
              'workerId': 'opt-worker',
              'message': {
                'id': 'echo-1',
                'type': 'ping',
                'payload': {'n': 7},
              },
            },
          });
          final echoed = await waitFor(
            (m) => m['type'] == 'ping' && m['id'] == 'echo-1',
            'worker echo',
          );
          expect(echoed['workerId'], 'opt-worker');
          expect(echoed['pid'], pid);
          expect((echoed['payload'] as Map)['n'], 7);

          send({'id': 'shutdown-1', 'type': 'shutdown', 'payload': {}});
          await waitFor(
            (m) => m['type'] == 'response' && m['id'] == 'shutdown-1',
            'shutdown response',
          );
          final code = await proc.exitCode.timeout(const Duration(seconds: 5));
          expect(code, 0);
        } finally {
          await stdoutSub.cancel();
          await stderrSub.cancel();
          try {
            proc.kill(ProcessSignal.sigkill);
          } catch (_) {}
        }
      },
      skip: helperBinary == null
          ? 'sandbox_helper binary not built (run cargo build --bin sandbox_helper)'
          : false,
    );

    test(
      'SandboxSiteHost.runSelfTest spawns echo worker via helper and passes IPC',
      () async {
        final supervisor = SandboxSupervisor(
          policy: linuxPolicy,
          helperPath: helperBinary,
          maxProcs: 2,
          autoRestart: false,
          maxRestarts: 0,
          requestTimeout: const Duration(seconds: 5),
        );
        final host = SandboxSiteHost(
          policy: linuxPolicy,
          supervisor: supervisor,
          allowInProcessFallback: false,
        );
        final result = await host.runSelfTest();
        if (result.skipped) {
          await host.dispose();
          return;
        }
        expect(result.ok, isTrue, reason: result.error ?? result.checks.toString());
        expect(result.enforced, isTrue);
        expect(result.checks['handshake'], isTrue);
        expect(result.checks['command'], isTrue);
        expect(result.checks['navigate'], isTrue);
        expect(result.checks['render'], isTrue);
        expect(result.checks['resourceFetch'], isTrue);
        await host.dispose();
        expect(host.isDisposed, isTrue);
      },
      skip: helperBinary == null
          ? 'sandbox_helper binary not built (run cargo build --bin sandbox_helper)'
          : false,
    );
  });
}
