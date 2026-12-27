import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/security/sandbox_host.dart';
import 'package:rust_browser/security/sandbox_policy.dart';

class _RunnerCall {
  final String executable;
  final List<String> arguments;
  final Duration timeout;
  _RunnerCall(this.executable, this.arguments, this.timeout);
}

class _FakeProcess implements Process {
  @override
  final int pid;
  final Completer<int> _exitCode = Completer<int>();
  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  bool killed = false;
  ProcessSignal? killedWith;

  _FakeProcess(
    this.pid, {
    String stdoutData = '',
    String stderrData = '',
    int exitCodeValue = 0,
    bool autoComplete = true,
  }) {
    if (autoComplete) {
      Future<void>.microtask(() {
        complete(
          exitCode: exitCodeValue,
          stdoutData: stdoutData,
          stderrData: stderrData,
        );
      });
    }
  }

  void complete({
    int exitCode = 0,
    String stdoutData = '',
    String stderrData = '',
  }) {
    if (stdoutData.isNotEmpty) _stdout.add(utf8.encode(stdoutData));
    if (stderrData.isNotEmpty) _stderr.add(utf8.encode(stderrData));
    if (!_stdout.isClosed) _stdout.close();
    if (!_stderr.isClosed) _stderr.close();
    if (!_exitCode.isCompleted) _exitCode.complete(exitCode);
  }

  @override
  Future<int> get exitCode => _exitCode.future;

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  IOSink get stdin => throw UnimplementedError('stdin not used in tests');

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    killedWith = signal;
    if (!_stdout.isClosed) _stdout.close();
    if (!_stderr.isClosed) _stderr.close();
    if (!_exitCode.isCompleted) _exitCode.complete(-9);
    return true;
  }

  @override
  int get hashCode => pid.hashCode;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StartCall {
  final String executable;
  final List<String> arguments;
  final Map<String, String>? environment;
  final String? workingDirectory;
  _StartCall(
    this.executable,
    this.arguments,
    this.environment,
    this.workingDirectory,
  );
}

void main() {
  final linuxPolicy = SandboxPolicy.defaults(SandboxPlatform.linux);
  final rendererProfile = linuxPolicy.profileFor(ProcessRole.renderer);

  SandboxHostProbe goodProbe({String helper = '/fake/sandbox_helper'}) {
    return SandboxHostProbe(
      helperAvailable: true,
      noNewPrivs: true,
      seccomp: true,
      namespaces: true,
      arch: 'aarch64',
      kernel: '6.17.0-test',
      rustVersion: 'rustc 1.80.0',
      rawOutput: '{}',
      helperPath: helper,
    );
  }

  group('SandboxHostProbe', () {
    test('parses JSON fields and namespace detail', () {
      final probe = SandboxHostProbe.fromJson(
        {
          'arch': 'x86_64',
          'kernel': '6.1.0',
          'no_new_privs': true,
          'seccomp_available': true,
          'seccomp_filter_installable': true,
          'namespaces_detail': {'user': true, 'mount': false},
          'rust_version': 'rustc 1.79.0',
        },
        rawOutput: '{"ok":true}',
        helperPath: '/h',
      );
      expect(probe.helperAvailable, isTrue);
      expect(probe.noNewPrivs, isTrue);
      expect(probe.seccomp, isTrue);
      expect(probe.namespaces, isTrue);
      expect(probe.arch, 'x86_64');
      expect(probe.kernel, '6.1.0');
      expect(probe.rustVersion, 'rustc 1.79.0');
      expect(probe.rawOutput, '{"ok":true}');
      expect(probe.helperPath, '/h');
    });

    test('parses seccomp_available only when filter installable', () {
      final probe = SandboxHostProbe.fromJson({
        'seccomp_available': true,
        'seccomp_filter_installable': false,
      });
      expect(probe.seccomp, isFalse);
    });

    test('unavailable probe has honest defaults', () {
      final probe = SandboxHostProbe.unavailable(error: 'nope');
      expect(probe.helperAvailable, isFalse);
      expect(probe.noNewPrivs, isFalse);
      expect(probe.seccomp, isFalse);
      expect(probe.namespaces, isFalse);
      expect(probe.error, 'nope');
    });
  });

  group('SandboxHost.probe', () {
    test('runs helper --check --json and parses output', () async {
      final calls = <_RunnerCall>[];
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        runner: (exe, args, timeout) async {
          calls.add(_RunnerCall(exe, args, timeout));
          return SandboxCommandResult(
            exitCode: 0,
            stdout: jsonEncode({
              'arch': 'aarch64',
              'kernel': '6.17.0-PRoot-Distro',
              'no_new_privs': true,
              'seccomp': false,
              'namespaces': false,
              'rust_version': 'rustc 1.80.0',
            }),
          );
        },
      );
      final probe = await host.probe();
      expect(calls, hasLength(1));
      expect(calls.single.executable, '/fake/helper');
      expect(calls.single.arguments, ['--check', '--json']);
      expect(calls.single.timeout, const Duration(seconds: 5));
      expect(probe.helperAvailable, isTrue);
      expect(probe.noNewPrivs, isTrue);
      expect(probe.seccomp, isFalse);
      expect(probe.namespaces, isFalse);
      expect(probe.arch, 'aarch64');
      expect(host.lastProbe, same(probe));
      expect(host.auditLog.single.action, 'probe');
      expect(host.auditLog.single.allowed, isTrue);
    });

    test('invalid JSON is non-fatal and keeps raw output', () async {
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        runner: (exe, args, timeout) async => const SandboxCommandResult(
          exitCode: 0,
          stdout: 'not json at all',
        ),
      );
      final probe = await host.probe();
      expect(probe.helperAvailable, isTrue);
      expect(probe.noNewPrivs, isFalse);
      expect(probe.seccomp, isFalse);
      expect(probe.rawOutput, 'not json at all');
      expect(probe.error, contains('invalid JSON'));
      expect(host.auditLog.single.allowed, isFalse);
    });

    test('runner exception returns unavailable probe and lastError', () async {
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        runner: (exe, args, timeout) async {
          throw ProcessException(exe, args, 'no such file', 2);
        },
      );
      final probe = await host.probe();
      expect(probe.helperAvailable, isFalse);
      expect(probe.error, contains('probe failed'));
      expect(host.lastError, contains('probe failed'));
      expect(host.auditLog.single.allowed, isFalse);
    });

    test('non-zero exit returns unavailable with stderr', () async {
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        runner: (exe, args, timeout) async => const SandboxCommandResult(
          exitCode: 3,
          stdout: '',
          stderr: 'boom',
        ),
      );
      final probe = await host.probe();
      expect(probe.helperAvailable, isFalse);
      expect(probe.error, contains('exited with 3'));
      expect(probe.error, contains('boom'));
    });

    test('custom timeout is forwarded', () async {
      Duration? seen;
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        runner: (exe, args, timeout) async {
          seen = timeout;
          return const SandboxCommandResult(exitCode: 0, stdout: '{}');
        },
      );
      await host.probe(timeout: const Duration(seconds: 2));
      expect(seen, const Duration(seconds: 2));
    });
  });

  group('SandboxHost.buildLaunchCommand', () {
    test('builds helper wrapped command when probe supports seccomp', () {
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/sandbox_helper',
      );
      final plan = host.buildLaunchCommand(
        rendererProfile,
        ProcessRole.renderer,
        ['engine', '--type=renderer'],
        probe: goodProbe(),
      );
      expect(plan.enforced, isTrue);
      expect(plan.fallbackReason, isNull);
      expect(plan.command, [
        '/fake/sandbox_helper',
        '--run',
        '--',
        'engine',
        '--type=renderer',
      ]);
      expect(plan.directCommand, ['engine', '--type=renderer']);
      expect(plan.helperPath, '/fake/sandbox_helper');
    });

    test('falls back to direct command when helper unavailable', () {
      final host = SandboxHost(policy: linuxPolicy);
      final plan = host.buildLaunchCommand(
        rendererProfile,
        ProcessRole.renderer,
        ['engine', '--type=renderer'],
        probe: SandboxHostProbe.unavailable(error: 'missing helper'),
      );
      expect(plan.enforced, isFalse);
      expect(plan.command, ['engine', '--type=renderer']);
      expect(plan.fallbackReason, contains('missing helper'));
    });

    test('falls back when probe not run', () {
      final host = SandboxHost(policy: linuxPolicy);
      final plan = host.buildLaunchCommand(
        rendererProfile,
        ProcessRole.renderer,
        ['engine'],
      );
      expect(plan.enforced, isFalse);
      expect(plan.fallbackReason, contains('probe not run'));
    });

    test('falls back when helper reports seccomp unavailable', () {
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
      );
      final plan = host.buildLaunchCommand(
        rendererProfile,
        ProcessRole.renderer,
        ['engine'],
        probe: SandboxHostProbe(
          helperAvailable: true,
          noNewPrivs: true,
          seccomp: false,
          namespaces: false,
          helperPath: '/fake/helper',
        ),
      );
      expect(plan.enforced, isFalse);
      expect(plan.fallbackReason, contains('seccomp unavailable'));
    });

    test('requireEnforcement rejects fallback', () {
      final host = SandboxHost(policy: linuxPolicy);
      expect(
        () => host.buildLaunchCommand(
          rendererProfile,
          ProcessRole.renderer,
          ['engine'],
          probe: SandboxHostProbe.unavailable(error: 'gone'),
          requireEnforcement: true,
        ),
        throwsA(isA<SandboxHostException>()),
      );
      expect(host.lastError, contains('cannot enforce'));
    });

    test('browser profile without noNewPrivs/seccomp uses direct command', () {
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
      );
      final browserProfile = linuxPolicy.profileFor(ProcessRole.browser);
      final plan = host.buildLaunchCommand(
        browserProfile,
        ProcessRole.browser,
        ['engine', '--type=browser'],
        probe: goodProbe(),
      );
      // Linux browser default has seccomp=true, so helper is still used.
      expect(plan.enforced, isTrue);

      final custom = SandboxProfile(
        platform: SandboxPlatform.linux,
        role: ProcessRole.browser,
        capabilities: SandboxCapabilities(network: true),
      );
      final host2 = SandboxHost(
        policy: SandboxPolicy(
          platform: SandboxPlatform.linux,
          profiles: {
            ProcessRole.browser: custom,
            ProcessRole.renderer: rendererProfile,
          },
        ),
        helperPath: '/fake/helper',
      );
      final direct = host2.buildLaunchCommand(
        custom,
        ProcessRole.browser,
        ['engine'],
        probe: goodProbe(),
      );
      expect(direct.enforced, isFalse);
      expect(direct.command, ['engine']);
      expect(direct.fallbackReason, contains('does not request'));
    });

    test('rejects mismatched role', () {
      final host = SandboxHost(policy: linuxPolicy);
      expect(
        () => host.buildLaunchCommand(
          rendererProfile,
          ProcessRole.browser,
          ['engine'],
          probe: goodProbe(),
        ),
        throwsA(isA<SandboxEscalationException>()),
      );
    });

    test('rejects empty executable args', () {
      final host = SandboxHost(policy: linuxPolicy);
      expect(
        () => host.buildLaunchCommand(
          rendererProfile,
          ProcessRole.renderer,
          const [],
          probe: goodProbe(),
        ),
        throwsArgumentError,
      );
    });

    test('rejects capability escalation via enforcer', () {
      final host = SandboxHost(policy: linuxPolicy);
      expect(
        () => host.buildLaunchCommand(
          rendererProfile,
          ProcessRole.renderer,
          ['engine'],
          probe: goodProbe(),
          requestedCapabilities: const {SandboxCapability.network},
        ),
        throwsA(isA<SandboxEscalationException>()),
      );
    });

    test('rejects non-linux policy platform', () {
      final windowsPolicy = SandboxPolicy.defaults(SandboxPlatform.windows);
      final host = SandboxHost(policy: windowsPolicy);
      expect(
        () => host.buildLaunchCommand(
          windowsPolicy.profileFor(ProcessRole.renderer),
          ProcessRole.renderer,
          ['engine.exe'],
          probe: goodProbe(),
        ),
        throwsA(isA<SandboxEscalationException>()),
      );
    });
  });

  group('SandboxHost.launch and runToCompletion', () {
    test('launch wraps command, tracks pid, passes timeout env', () async {
      final starts = <_StartCall>[];
      final fakeProcess = _FakeProcess(4242, autoComplete: false);
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        starter: (exe, args,
            {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async {
          starts.add(_StartCall(exe, args, environment, workingDirectory));
          return fakeProcess;
        },
      );
      final result = await host.launch(
        rendererProfile,
        ProcessRole.renderer,
        ['engine', '--type=renderer'],
        probe: goodProbe(helper: '/fake/helper'),
        workingDirectory: '/work',
        environment: const {'A': 'B'},
        timeout: const Duration(seconds: 7),
      );
      expect(result.ok, isTrue);
      expect(result.pid, 4242);
      expect(result.enforced, isTrue);
      expect(result.command, [
        '/fake/helper',
        '--run',
        '--',
        'engine',
        '--type=renderer',
      ]);
      expect(starts, hasLength(1));
      expect(starts.single.executable, '/fake/helper');
      expect(starts.single.arguments, [
        '--run',
        '--',
        'engine',
        '--type=renderer',
      ]);
      expect(starts.single.workingDirectory, '/work');
      expect(starts.single.environment, {
        'A': 'B',
        'SANDBOX_TIMEOUT_SECS': '7.000',
      });
      expect(host.activeProcessCount, 1);
      expect(host.auditLog.last.action, 'launch');
      expect(host.auditLog.last.pid, 4242);
      expect(host.auditLog.last.enforced, isTrue);
    });

    test('launch uses direct command on fallback', () async {
      final starts = <_StartCall>[];
      final fakeProcess = _FakeProcess(99);
      final host = SandboxHost(
        policy: linuxPolicy,
        starter: (exe, args,
            {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async {
          starts.add(_StartCall(exe, args, environment, workingDirectory));
          return fakeProcess;
        },
      );
      final result = await host.launch(
        rendererProfile,
        ProcessRole.renderer,
        ['engine', '--type=renderer'],
        probe: SandboxHostProbe.unavailable(error: 'no helper'),
      );
      expect(result.ok, isTrue);
      expect(result.enforced, isFalse);
      expect(result.pid, 99);
      expect(starts.single.executable, 'engine');
      expect(starts.single.arguments, ['--type=renderer']);
      expect(host.auditLog.last.enforced, isFalse);
    });

    test('launch starter failure returns error result and audits', () async {
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        starter: (exe, args,
            {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async {
          throw ProcessException(exe, args, 'cannot start', 2);
        },
      );
      final result = await host.launch(
        rendererProfile,
        ProcessRole.renderer,
        ['engine'],
        probe: goodProbe(),
      );
      expect(result.ok, isFalse);
      expect(result.process, isNull);
      expect(result.pid, isNull);
      expect(result.error, contains('failed to start'));
      expect(host.lastError, contains('failed to start'));
      expect(host.auditLog.last.allowed, isFalse);
    });

    test('launch rejected for invalid profile returns error result', () async {
      final host = SandboxHost(policy: linuxPolicy);
      final result = await host.launch(
        rendererProfile,
        ProcessRole.browser,
        ['engine'],
        probe: goodProbe(),
      );
      expect(result.ok, isFalse);
      expect(result.error, contains('launch rejected'));
      expect(host.auditLog.last.action, 'launch');
      expect(host.auditLog.last.allowed, isFalse);
    });

    test('runToCompletion collects output and exit code', () async {
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        starter: (exe, args,
            {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async {
          return _FakeProcess(
            777,
            stdoutData: 'hello out',
            stderrData: 'hello err',
            exitCodeValue: 0,
          );
        },
      );
      final result = await host.runToCompletion(
        rendererProfile,
        ProcessRole.renderer,
        ['engine'],
        probe: goodProbe(),
        timeout: const Duration(seconds: 2),
      );
      expect(result.ok, isTrue);
      expect(result.exitCode, 0);
      expect(result.stdout, 'hello out');
      expect(result.stderr, 'hello err');
      expect(result.timedOut, isFalse);
      expect(result.launch.enforced, isTrue);
      expect(host.activeProcessCount, 0);
      expect(host.auditLog.last.action, 'exit');
      expect(host.auditLog.last.allowed, isTrue);
    });

    test('runToCompletion kills timed out process with SIGKILL', () async {
      final fakeProcess = _FakeProcess(555, autoComplete: false);
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        starter: (exe, args,
            {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async {
          return fakeProcess;
        },
      );
      final result = await host.runToCompletion(
        rendererProfile,
        ProcessRole.renderer,
        ['engine'],
        probe: goodProbe(),
        timeout: const Duration(milliseconds: 80),
      );
      expect(result.ok, isFalse);
      expect(result.timedOut, isTrue);
      expect(result.exitCode, -9);
      expect(result.error, contains('timed out'));
      expect(fakeProcess.killed, isTrue);
      expect(fakeProcess.killedWith, ProcessSignal.sigkill);
      expect(host.activeProcessCount, 0);
      expect(host.auditLog.last.action, 'timeout');
      expect(host.auditLog.last.allowed, isFalse);
    });
  });

  group('audit and disposal', () {
    test('audit log is bounded and drops oldest entries', () async {
      var tick = 0;
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        maxAuditEntries: 3,
        clock: () => DateTime.utc(2026, 1, 1).add(Duration(seconds: tick++)),
        runner: (exe, args, timeout) async => const SandboxCommandResult(
          exitCode: 0,
          stdout: '{"no_new_privs":true,"seccomp":true}',
        ),
      );
      for (var i = 0; i < 5; i++) {
        await host.probe();
      }
      expect(host.auditLog, hasLength(3));
      expect(host.auditLog.map((e) => e.action), everyElement('probe'));
      expect(host.auditLog.first.timestamp, isNot(host.auditLog.last.timestamp));
    });

    test('dispose kills active processes and rejects later use', () async {
      final fakeProcess = _FakeProcess(321, autoComplete: false);
      final host = SandboxHost(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        starter: (exe, args,
            {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async {
          return fakeProcess;
        },
      );
      await host.launch(
        rendererProfile,
        ProcessRole.renderer,
        ['engine'],
        probe: goodProbe(),
      );
      expect(host.activeProcessCount, 1);
      await host.dispose();
      expect(host.isDisposed, isTrue);
      expect(fakeProcess.killed, isTrue);
      expect(fakeProcess.killedWith, ProcessSignal.sigkill);
      expect(host.activeProcessCount, 0);
      expect(host.auditLog.last.action, 'dispose');
      await host.dispose(); // idempotent
      expect(
        () => host.buildLaunchCommand(
          rendererProfile,
          ProcessRole.renderer,
          ['engine'],
          probe: goodProbe(),
        ),
        throwsA(isA<SandboxHostException>()),
      );
      expect(
        () => host.probe(),
        throwsA(isA<SandboxHostException>()),
      );
    });
  });
}
