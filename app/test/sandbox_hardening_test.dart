import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/security/sandbox_host.dart';
import 'package:rust_browser/security/sandbox_policy.dart';
import 'package:rust_browser/security/sandbox_protocol.dart';
import 'package:rust_browser/security/sandbox_renderer.dart';
import 'package:rust_browser/security/sandbox_resources.dart';
import 'package:rust_browser/security/sandbox_supervisor.dart';
import 'package:rust_browser/security/site_isolation.dart';

String? _findBinary(String name, String envVar) {
  final env = Platform.environment[envVar]?.trim();
  if (env != null && env.isNotEmpty && File(env).existsSync()) return env;
  final cwd = Directory.current.path;
  for (final root in <String>[cwd, '$cwd/..', '$cwd/../..']) {
    for (final config in const ['debug', 'release']) {
      final candidate = '$root/engine/target/$config/$name';
      if (File(candidate).existsSync()) return candidate;
    }
  }
  return null;
}

class _IsoSupervisor extends SandboxSupervisor {
  final bool mountApplied;
  final bool userApplied;
  final bool netApplied;
  final StreamController<SandboxEnvelope> _messages =
      StreamController<SandboxEnvelope>.broadcast(sync: true);
  final Map<String, SandboxWorker> _workers = {};
  int _seq = 0;
  int _pid = 2000;

  _IsoSupervisor({
    this.mountApplied = true,
    SandboxPolicy? policy,
  })  : userApplied = true,
        netApplied = true,
        super(policy: policy, maxProcs: 4, autoRestart: false);

  @override
  bool get enforced => true;

  @override
  bool get isStarted => true;

  @override
  SandboxSupervisorMode get mode => SandboxSupervisorMode.helper;

  @override
  String? get helperPath => '/fake/sandbox_helper';

  @override
  String? get lastError => null;

  @override
  List<SandboxWorker> get workers => List.unmodifiable(_workers.values);

  @override
  SandboxWorker? worker(String id) => _workers[id];

  @override
  Stream<SandboxEnvelope> get messages => _messages.stream;

  @override
  Future<SandboxSupervisorStartResult> start() async {
    final probe = SandboxSupervisorProbe(
      helperAvailable: true,
      supervisorSupported: true,
      protocolVersion: sandboxProtocolVersion,
      noNewPrivs: true,
      seccomp: true,
      arch: 'aarch64',
      rawOutput: '{}',
      helperPath: '/fake/sandbox_helper',
    );
    return SandboxSupervisorStartResult(
      ok: true,
      enforced: true,
      mode: SandboxSupervisorMode.helper,
      probe: probe,
      helperPid: 555,
      detail: 'fake helper ready',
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
    final workerId = 'iso-worker-${_workers.length + 1}';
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
      command: command ?? const ['/bin/echo'],
      timeout: timeout,
      createdAt: now,
      startedAt: now,
      lastActivityAt: now,
      enforced: true,
      siteProcessId: assignment.processId,
      pid: ++_pid,
      state: SandboxWorkerState.running,
    );
    _workers[workerId] = worker;
    _messages.add(SandboxEnvelope(
      type: SandboxMessageType.event,
      payload: {
        'event': 'worker-started',
        'workerId': workerId,
        'pid': worker.pid,
        'applied_namespaces': {
          'user': userApplied,
          'mount': mountApplied,
          'net': netApplied,
          'pid': false,
        },
        'appliedIsolation': {
          'applied_namespaces': {
            'user': userApplied,
            'mount': mountApplied,
            'net': netApplied,
            'pid': false,
          },
          'seccompProfile': 'strict',
          'denyNet': true,
          'root': {'path': null, 'applied': false, 'method': null},
          'gpu': {'policy': true, 'denied': true, 'reason': 'absent'},
          'skipped': mountApplied ? [] : ['mount_namespace'],
        },
      },
      pid: worker.pid,
      workerId: workerId,
    ));
    return SandboxWorkerLaunchResult(
      ok: true,
      worker: worker,
      enforced: true,
    );
  }

  @override
  Future<SandboxSupervisorResult> send(
    String id,
    Object message, {
    Duration? timeout,
  }) async {
    final worker = _workers[id];
    if (worker == null) {
      return SandboxSupervisorResult.failure(
        enforced: true,
        code: 'unknown_worker',
        error: 'unknown worker $id',
      );
    }
    final envelope = message is SandboxEnvelope
        ? message
        : SandboxEnvelope.fromJson(
            message is Map ? message : <String, dynamic>{},
          );
    if (envelope.type == SandboxMessageType.shutdown) {
      worker.state = SandboxWorkerState.exited;
      return SandboxSupervisorResult.success(
        enforced: true,
        workerId: id,
        pid: worker.pid,
      );
    }
    final requestId = envelope.id;
    if (requestId != null) {
      final payload = envelope.payload is Map
          ? Map<String, dynamic>.from(envelope.payload as Map)
          : <String, dynamic>{};
      Future<void>.microtask(() {
        if (_messages.isClosed) return;
        _messages.add(SandboxEnvelope(
          id: requestId,
          type: SandboxMessageType.response,
          payload: {
            'ok': true,
            'method': payload['method'] ?? envelope.type.name,
            'renderer': 'fake',
          },
          seq: ++_seq,
          pid: worker.pid,
          workerId: id,
        ));
      });
    }
    return SandboxSupervisorResult.success(
      enforced: true,
      workerId: id,
      pid: worker.pid,
    );
  }

  @override
  Future<SandboxSupervisorResult> killWorker(String id) async {
    final worker = _workers[id];
    if (worker != null) worker.state = SandboxWorkerState.killed;
    return SandboxSupervisorResult.success(
      enforced: true,
      workerId: id,
      pid: worker?.pid,
    );
  }

  Future<void> close() async {
    if (!_messages.isClosed) await _messages.close();
  }
}

SandboxHostProbe _fullProbe({
  bool strict = true,
  bool renderer = true,
  bool mount = true,
  bool root = true,
  bool requireIsolation = true,
  bool denyNet = true,
}) {
  return SandboxHostProbe(
    helperAvailable: true,
    noNewPrivs: true,
    seccomp: true,
    namespaces: true,
    arch: 'aarch64',
    rawOutput: '{}',
    helperPath: '/fake/sandbox_helper',
    namespaceSupport: {
      'user': true,
      'mount': mount,
      'net': true,
      'pid': true,
    },
    seccompProfiles: {
      'default': true,
      'strict': strict,
      'renderer': renderer,
    },
    seccompProfile: 'default',
    denyNetSupported: denyNet,
    rootConfinement: root,
    requireIsolationSupported: requireIsolation,
    workerOptions: const [
      '--unshare-mount',
      '--seccomp-profile',
      '--deny-net',
      '--root',
      '--require-isolation',
    ],
  );
}

void main() {
  final linuxPolicy = SandboxPolicy.defaults(SandboxPlatform.linux);
  final rendererProfile = linuxPolicy.profileFor(ProcessRole.renderer);
  final helperBinary = _findBinary('sandbox_helper', 'SANDBOX_HELPER');

  group('SandboxResourceLimits hardening options', () {
    test('defaults and arg/helper builders include strict seccomp + denyNet',
        () {
      final limits = SandboxResourceLimits();
      expect(limits.seccompProfile, SandboxSeccompProfile.strict);
      expect(limits.denyNet, isTrue);
      expect(limits.requireIsolation, isFalse);
      expect(limits.root, isNull);
      expect(limits.hidePaths, isEmpty);
      expect(limits.validate(), isEmpty);

      final args = limits.toHelperArgs();
      final profileIndex = args.indexOf('--seccomp-profile');
      expect(profileIndex, greaterThanOrEqualTo(0));
      expect(args[profileIndex + 1], 'strict');
      expect(args, contains('--deny-net'));
      expect(args.contains('--require-isolation'), isFalse);

      final options = limits.toHelperOptionsJson();
      expect(options['seccompProfile'], 'strict');
      expect(options['denyNet'], isTrue);
      expect(options['requireIsolation'], isFalse);
      expect(options.containsKey('root'), isFalse);

      final supervised = limits.buildSupervisedCommand(const ['/bin/echo']);
      expect(supervised.first, '--worker-options');
      final decoded = jsonDecode(supervised[1]) as Map<String, dynamic>;
      expect(decoded['seccompProfile'], 'strict');
      expect(decoded['denyNet'], isTrue);
    });

    test('supports renderer profile, root, hidePaths, denyNet=false and JSON',
        () {
      final limits = SandboxResourceLimits(
        seccompProfile: SandboxSeccompProfile.renderer,
        denyNet: false,
        requireIsolation: true,
        root: '/tmp/jail',
        cwd: '/tmp/jail/work',
        roPaths: const ['/tmp/jail/lib'],
        hidePaths: const ['/proc', '/sys'],
      );
      expect(limits.validate(), isEmpty);
      final args = limits.toHelperArgs();
      expect(args, containsAllInOrder(<String>[
        '--seccomp-profile',
        'renderer',
        '--root',
        '/tmp/jail',
        '--require-isolation',
        '--ro-path',
        '/tmp/jail/lib',
        '--hide-path',
        '/proc',
        '--hide-path',
        '/sys',
        '--cwd',
        '/tmp/jail/work',
      ]));
      expect(args.contains('--deny-net'), isFalse);

      final options = limits.toHelperOptionsJson();
      expect(options['seccompProfile'], 'renderer');
      expect(options['denyNet'], isFalse);
      expect(options['requireIsolation'], isTrue);
      expect(options['root'], '/tmp/jail');
      expect(options['hidePaths'], ['/proc', '/sys']);

      final json = limits.toJson();
      expect(json['seccompProfile'], 'renderer');
      expect(json['denyNet'], isFalse);
      expect(json['requireIsolation'], isTrue);
      expect(json['root'], '/tmp/jail');

      final round = SandboxResourceLimits.fromJson(json);
      expect(round.seccompProfile, SandboxSeccompProfile.renderer);
      expect(round.denyNet, isFalse);
      expect(round.requireIsolation, isTrue);
      expect(round.root, '/tmp/jail');
      expect(round.hidePaths, ['/proc', '/sys']);

      final cleared = limits.copyWith(clearRoot: true, denyNet: true);
      expect(cleared.root, isNull);
      expect(cleared.denyNet, isTrue);
    });

    test('rejects invalid root/cwd/hide paths', () {
      expect(
        SandboxResourceLimits(root: 'relative').validate(),
        isNotEmpty,
      );
      expect(
        SandboxResourceLimits(root: '/tmp/jail', cwd: '/etc').validate(),
        isNotEmpty,
      );
      expect(
        SandboxResourceLimits(root: '/tmp/jail', cwd: '/tmp/jail/../etc')
            .validate(),
        isNotEmpty,
      );
      expect(
        SandboxResourceLimits(hidePaths: const ['relative']).validate(),
        isNotEmpty,
      );
      expect(
        SandboxResourceLimits(
          seccompProfile: SandboxSeccompProfile.parse('bogus'),
        ).seccompProfile,
        SandboxSeccompProfile.strict,
      );
      expect(
        SandboxSeccompProfile.parse('renderer'),
        SandboxSeccompProfile.renderer,
      );
      expect(
        SandboxSeccompProfile.defaultProfile.wireName,
        'default',
      );
    });
  });

  group('SandboxHost strict options and enforced reporting', () {
    test('probe parses seccomp profiles, namespace support and isolation caps',
        () {
      final probe = SandboxHostProbe.fromJson({
        'arch': 'aarch64',
        'no_new_privs': true,
        'seccomp': true,
        'seccomp_profiles': {
          'default': true,
          'strict': true,
          'renderer': true,
        },
        'seccomp_profile': 'strict',
        'namespaces_detail': {
          'user': true,
          'mount': false,
          'net': true,
          'pid': false,
        },
        'deny_net': true,
        'root_confinement': true,
        'require_isolation': true,
        'helper_capabilities': {
          'seccompProfiles': {
            'default': true,
            'strict': true,
            'renderer': true,
          },
          'workerOptions': ['--seccomp-profile', '--deny-net'],
        },
      });
      expect(probe.seccompProfiles['strict'], isTrue);
      expect(probe.seccompProfile, 'strict');
      expect(probe.namespaceSupport['mount'], isFalse);
      expect(probe.namespaceSupport['net'], isTrue);
      expect(probe.supportsNamespace('mount'), isFalse);
      expect(probe.supportsNamespace('net'), isTrue);
      expect(probe.supportsSeccompProfile(SandboxSeccompProfile.strict),
          isTrue);
      expect(probe.denyNetSupported, isTrue);
      expect(probe.rootConfinement, isTrue);
      expect(probe.requireIsolationSupported, isTrue);
      expect(probe.workerOptions, contains('--seccomp-profile'));
    });

    test('passes strict seccomp/denyNet/root/requireIsolation to helper --run',
        () {
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/sandbox_helper',
      );
      final resources = SandboxResourceLimits(
        seccompProfile: SandboxSeccompProfile.strict,
        denyNet: true,
        requireIsolation: true,
        root: '/tmp/jail',
        cwd: '/tmp/jail/work',
        roPaths: const ['/tmp/jail/lib'],
        hidePaths: const ['/proc'],
      );
      final plan = host.buildLaunchCommand(
        rendererProfile,
        ProcessRole.renderer,
        const ['/bin/true'],
        probe: _fullProbe(),
        resources: resources,
      );
      expect(plan.enforced, isTrue);
      expect(plan.fallbackReason, isNull);
      expect(plan.seccompProfile, 'strict');
      expect(plan.requestedIsolation, isNotNull);
      expect(plan.command, containsAllInOrder(<String>[
        '/fake/sandbox_helper',
        '--run',
        '--unshare-net',
        '--unshare-mount',
        '--unshare-user',
        '--no-new-privs',
        '--deny-gpu',
        '--deny-net',
        '--seccomp-profile',
        'strict',
        '--root',
        '/tmp/jail',
        '--require-isolation',
        '--ro-path',
        '/tmp/jail/lib',
        '--hide-path',
        '/proc',
        '--cwd',
        '/tmp/jail/work',
        '--',
        '/bin/true',
      ]));
    });

    test('degrades honestly when strict profile or required namespaces fail',
        () {
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/sandbox_helper',
      );
      final strictResources = SandboxResourceLimits(
        seccompProfile: SandboxSeccompProfile.strict,
        requireIsolation: false,
      );
      final noStrict = host.buildLaunchCommand(
        rendererProfile,
        ProcessRole.renderer,
        const ['/bin/true'],
        probe: _fullProbe(strict: false),
        resources: strictResources,
      );
      expect(noStrict.enforced, isFalse);
      expect(noStrict.command, ['/bin/true']);
      expect(noStrict.fallbackReason, contains('seccomp profile strict'));

      final isoResources = SandboxResourceLimits(
        unshareMount: true,
        unshareUser: true,
        requireIsolation: true,
      );
      final noMount = host.buildLaunchCommand(
        rendererProfile,
        ProcessRole.renderer,
        const ['/bin/true'],
        probe: _fullProbe(mount: false),
        resources: isoResources,
      );
      expect(noMount.enforced, isFalse);
      expect(noMount.fallbackReason, contains('mount namespace unavailable'));

      final rootResources = SandboxResourceLimits(
        requireIsolation: true,
        root: '/tmp/jail',
      );
      final noRoot = host.buildLaunchCommand(
        rendererProfile,
        ProcessRole.renderer,
        const ['/bin/true'],
        probe: _fullProbe(root: false),
        resources: rootResources,
      );
      expect(noRoot.enforced, isFalse);
      expect(noRoot.fallbackReason, contains('root confinement'));

      final unsupported = host.buildLaunchCommand(
        rendererProfile,
        ProcessRole.renderer,
        const ['/bin/true'],
        probe: _fullProbe(requireIsolation: false),
        resources: isoResources,
      );
      expect(unsupported.enforced, isFalse);
      expect(
        unsupported.fallbackReason,
        contains('--require-isolation unsupported'),
      );

      expect(
        () => host.buildLaunchCommand(
          rendererProfile,
          ProcessRole.renderer,
          const ['/bin/true'],
          probe: _fullProbe(root: false),
          resources: rootResources,
          requireEnforcement: true,
        ),
        throwsA(isA<SandboxHostException>()),
      );
    });

    test('rejects invalid resource roots before building a command', () {
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/sandbox_helper',
      );
      expect(
        () => host.buildLaunchCommand(
          rendererProfile,
          ProcessRole.renderer,
          const ['/bin/true'],
          probe: _fullProbe(),
          resources: SandboxResourceLimits(
            root: '/tmp/jail',
            cwd: '/etc',
          ),
        ),
        throwsA(isA<SandboxEscalationException>()),
      );
    });
  });

  group('SandboxRenderer applied isolation reporting', () {
    test('records applied_namespaces and keeps enforced=true when all applied',
        () async {
      final supervisor = _IsoSupervisor(policy: linuxPolicy);
      final renderer = SandboxRenderer(
        url: 'https://iso.example/',
        supervisor: supervisor,
        command: const ['/bin/echo'],
        resources: SandboxResourceLimits(requireIsolation: true),
      );
      final start = await renderer.start();
      expect(start.ok, isTrue);
      expect(renderer.enforced, isTrue);
      expect(renderer.appliedNamespaces['user'], isTrue);
      expect(renderer.appliedNamespaces['mount'], isTrue);
      expect(renderer.appliedNamespaces['net'], isTrue);
      expect(start.appliedNamespaces['mount'], isTrue);
      await renderer.dispose();
      await supervisor.close();
    });

    test('flips enforced=false when requireIsolation is not fully applied',
        () async {
      final supervisor = _IsoSupervisor(
        policy: linuxPolicy,
        mountApplied: false,
      );
      final renderer = SandboxRenderer(
        url: 'https://iso-degraded.example/',
        supervisor: supervisor,
        command: const ['/bin/echo'],
        resources: SandboxResourceLimits(
          requireIsolation: true,
          unshareMount: true,
        ),
      );
      final start = await renderer.start();
      expect(start.ok, isTrue);
      expect(renderer.appliedNamespaces['mount'], isFalse);
      expect(renderer.enforced, isFalse);
      expect(renderer.fallbackReason, contains('mount namespace'));
      expect(start.enforced, isFalse);
      await renderer.dispose();
      await supervisor.close();
    });
  });

  group('sandbox_helper hardening CLI (live binary)', () {
    test(
      '--check --json reports seccomp profiles, deny_net, root confinement',
      () async {
        final process = await Process.run(
          helperBinary ?? '',
          const ['--check', '--json'],
          stdoutEncoding: utf8,
        ).timeout(const Duration(seconds: 10));
        expect(process.exitCode, 0, reason: '${process.stderr}');
        final json = jsonDecode(process.stdout as String) as Map<String, dynamic>;
        final profiles = json['seccomp_profiles'] as Map<String, dynamic>;
        for (final name in const ['default', 'strict', 'renderer']) {
          expect(profiles[name], isA<bool>(), reason: name);
        }
        expect(json['seccomp_profile'], 'default');
        expect(
          json['seccomp_profile_supported'],
          profiles['default'],
        );
        expect(json['deny_net'], isTrue);
        expect(json['root_confinement'], isA<bool>());
        expect(json['require_isolation'], isTrue);
        final caps = json['helper_capabilities'] as Map<String, dynamic>;
        expect(caps['seccompProfiles'], profiles);
        expect(caps['seccompProfile'], 'default');
        expect(caps['denyNet'], isTrue);
        expect(caps['requireIsolation'], isTrue);
        expect(caps['appliedNamespacesReporting'], isTrue);
        final workerOptions = (caps['workerOptions'] as List).cast<String>();
        for (final flag in const [
          '--seccomp-profile',
          '--strict-seccomp',
          '--deny-net',
          '--root',
          '--require-isolation',
          '--hide-path',
          '--ro-bind',
          '--bind',
        ]) {
          expect(workerOptions, contains(flag));
        }

        final strict = await Process.run(
          helperBinary ?? '',
          const ['--check', '--json', '--seccomp-profile', 'strict'],
          stdoutEncoding: utf8,
        ).timeout(const Duration(seconds: 10));
        final strictJson =
            jsonDecode(strict.stdout as String) as Map<String, dynamic>;
        expect(strictJson['seccomp_profile'], 'strict');
        expect(
          strictJson['seccomp_profile_supported'],
          profiles['strict'],
        );
      },
      skip: helperBinary == null
          ? 'sandbox_helper binary not built (run cargo build --bin sandbox_helper)'
          : false,
    );

    test(
      '--self-test --strict proves strict denied syscall when seccomp installs',
      () async {
        final result = await Process.run(
          helperBinary ?? '',
          const ['--self-test', '--strict', '--json'],
          stdoutEncoding: utf8,
        ).timeout(const Duration(seconds: 10));
        expect(result.exitCode, 0, reason: '${result.stderr}');
        final json = jsonDecode(result.stdout as String) as Map<String, dynamic>;
        expect(json['seccomp_profile'], 'strict');
        expect(json['denied_strict_syscall'], 'pidfd_open');
        if (json['seccomp_installed'] == true) {
          expect(json['denied_strict_eperm'], isTrue);
          expect(json['denied_strict_errno'], 1);
          expect(json['ok'], isTrue);
        }
      },
      skip: helperBinary == null
          ? 'sandbox_helper binary not built (run cargo build --bin sandbox_helper)'
          : false,
    );

    test(
      'strict worker denies pidfd_open and socket with EPERM',
      () async {
        final which = await Process.run(
          'sh',
          const ['-c', 'command -v python3'],
          stdoutEncoding: utf8,
        ).timeout(const Duration(seconds: 5));
        final python = (which.stdout as String).trim();
        if (which.exitCode != 0 || python.isEmpty) {
          return; // Honest skip when python3 is unavailable.
        }
        final probe = await Process.run(
          helperBinary ?? '',
          const ['--check', '--json'],
          stdoutEncoding: utf8,
        ).timeout(const Duration(seconds: 10));
        final probeJson =
            jsonDecode(probe.stdout as String) as Map<String, dynamic>;
        final strictSupported =
            (probeJson['seccomp_profiles'] as Map)['strict'] == true;
        if (!strictSupported) return;

        const script = r'''
import ctypes, errno, sys
libc = ctypes.CDLL(None, use_errno=True)
def expect_eperm(name, fn):
    ctypes.set_errno(0)
    rc = fn()
    err = ctypes.get_errno()
    if rc != -1 or err != errno.EPERM:
        sys.stderr.write("%s rc=%s errno=%s\n" % (name, rc, err))
        sys.exit(3)
expect_eperm("pidfd_open", lambda: libc.syscall(434, 0, 0))
expect_eperm("socket", lambda: libc.socket(2, 1, 0))
print("strict-seccomp-denied=ok")
''';
        final result = await Process.run(
          helperBinary ?? '',
          [
            '--worker',
            '--no-new-privs',
            '--seccomp-profile',
            'strict',
            '--deny-net',
            '--',
            python,
            '-c',
            script,
          ],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        ).timeout(const Duration(seconds: 15));
        expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
        expect(result.stdout, contains('strict-seccomp-denied=ok'));
      },
      skip: helperBinary == null
          ? 'sandbox_helper binary not built (run cargo build --bin sandbox_helper)'
          : false,
    );

    test(
      'validates new worker options and fails closed under require-isolation',
      () async {
        for (final args in <List<String>>[
          ['--worker', '--seccomp-profile', 'bogus', '--', '/bin/true'],
          ['--worker', '--root', 'relative', '--', '/bin/true'],
          ['--worker', '--root', '/tmp', '--cwd', '/etc', '--', '/bin/true'],
          ['--worker', '--hide-path', 'relative', '--', '/bin/true'],
          ['--worker', '--deny-net=true', '--', '/bin/true'],
        ]) {
          final result = await Process.run(
            helperBinary ?? '',
            args,
            stdoutEncoding: utf8,
            stderrEncoding: utf8,
          ).timeout(const Duration(seconds: 10));
          expect(result.exitCode, 2,
              reason: 'args=$args stderr=${result.stderr}');
        }
        const missingRoot = '/tmp/sandbox-helper-missing-root-does-not-exist';
        final warn = await Process.run(
          helperBinary ?? '',
          const ['--worker', '--root', missingRoot, '--', '/bin/true'],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        ).timeout(const Duration(seconds: 10));
        expect(warn.exitCode, 0, reason: '${warn.stderr}');
        expect(warn.stderr, contains('--root'));

        final required = await Process.run(
          helperBinary ?? '',
          const [
            '--worker',
            '--require-isolation',
            '--root',
            missingRoot,
            '--',
            '/bin/true',
          ],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        ).timeout(const Duration(seconds: 10));
        expect(required.exitCode, 1, reason: '${required.stderr}');
        expect(required.stderr, contains('--root'));
      },
      skip: helperBinary == null
          ? 'sandbox_helper binary not built (run cargo build --bin sandbox_helper)'
          : false,
    );
  });
}
