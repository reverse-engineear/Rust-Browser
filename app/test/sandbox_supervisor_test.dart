import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/security/ipc_broker.dart';
import 'package:rust_browser/security/sandbox_host.dart'
    show SandboxCommandResult;
import 'package:rust_browser/security/sandbox_policy.dart';
import 'package:rust_browser/security/sandbox_protocol.dart';
import 'package:rust_browser/security/sandbox_supervisor.dart';

// ---------------------------------------------------------------------------
// Fake process + sink helpers
// ---------------------------------------------------------------------------

class _FakeSink implements IOSink {
  final void Function(String line) onLine;
  final StringBuffer buffer = StringBuffer();
  bool closed = false;
  final Completer<void> _done = Completer<void>();
  bool flushed = false;

  _FakeSink(this.onLine);

  @override
  Encoding encoding = utf8;

  void _feed(String data) {
    if (closed) return;
    buffer.write(data);
    var content = buffer.toString();
    var index = content.indexOf('\n');
    while (index >= 0) {
      final line = content.substring(0, index);
      content = content.substring(index + 1);
      onLine(line.endsWith('\r') ? line.substring(0, line.length - 1) : line);
      index = content.indexOf('\n');
    }
    buffer
      ..clear()
      ..write(content);
  }

  @override
  void add(List<int> data) => _feed(utf8.decode(data));

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
    }
  }

  @override
  Future<void> close() async {
    if (closed) return _done.future;
    closed = true;
    if (!_done.isCompleted) _done.complete();
    return _done.future;
  }

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> flush() async {
    flushed = true;
  }

  @override
  void write(Object? object) => _feed(object.toString());

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) {
    write(objects.join(separator));
  }

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  @override
  void writeln([Object? object = '']) => write('$object\n');
}

class _FakeProcess implements Process {
  @override
  final int pid;
  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  final Completer<int> _exitCode = Completer<int>();
  late final _FakeSink stdinSink;
  bool killed = false;
  ProcessSignal? killedWith;

  _FakeProcess(
    this.pid, {
    void Function(String line)? onStdinLine,
  }) {
    stdinSink = _FakeSink(onStdinLine ?? (_) {});
  }

  void emitStdout(String data) {
    if (!_stdout.isClosed) _stdout.add(utf8.encode(data));
  }

  void emitStdoutBytes(List<int> bytes) {
    if (!_stdout.isClosed) _stdout.add(bytes);
  }

  void emitStderr(String data) {
    if (!_stderr.isClosed) _stderr.add(utf8.encode(data));
  }

  void exit([int code = 0]) {
    if (!_stdout.isClosed) _stdout.close();
    if (!_stderr.isClosed) _stderr.close();
    if (!_exitCode.isCompleted) _exitCode.complete(code);
  }

  @override
  Future<int> get exitCode => _exitCode.future;

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  IOSink get stdin => stdinSink;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    killedWith = signal;
    if (!_exitCode.isCompleted) {
      Future<void>.microtask(() => exit(-9));
    }
    return true;
  }

  @override
  int get hashCode => pid.hashCode;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHelperWorker {
  final String id;
  final int pid;
  final List<String> command;

  _FakeHelperWorker(this.id, this.pid, this.command);
}

/// Simulates `sandbox_helper --supervise` JSON-lines protocol.
class _FakeHelper {
  final int pid;
  late final _FakeProcess process;
  final Map<String, _FakeHelperWorker> workersByStdoutId = {};
  final List<Map<String, dynamic>> received = [];
  final List<String> launchOrder = [];
  int _seq = 0;
  int _nextPid = 9000;
  bool echoSends = true;
  bool readyEmitted = true;

  _FakeHelper(this.pid, {int maxProcs = 4, bool emitReady = true}) {
    readyEmitted = emitReady;
    process = _FakeProcess(pid, onStdinLine: _handleLine);
    if (emitReady) {
      _emitEvent('ready', {
        'supervisor': true,
        'protocol': sandboxProtocolVersion,
        'maxProcs': maxProcs,
        'pid': pid,
      });
    }
  }

  void emitReady({int maxProcs = 4}) {
    readyEmitted = true;
    _emitEvent('ready', {
      'supervisor': true,
      'protocol': sandboxProtocolVersion,
      'maxProcs': maxProcs,
      'pid': pid,
    });
  }

  void _write({
    String? id,
    required String type,
    Object? payload,
    int? senderPid,
    String? workerId,
  }) {
    final map = <String, dynamic>{
      'id': id,
      'type': type,
      'payload': payload,
      'seq': ++_seq,
      'pid': senderPid ?? pid,
      if (workerId != null) 'workerId': workerId,
    };
    process.emitStdout('${jsonEncode(map)}\n');
  }

  void _emitEvent(String event, Map<String, dynamic> data) {
    _write(
      type: 'event',
      payload: {'event': event, ...data},
    );
  }

  void crashWorker(
    String workerId, {
    String reason = 'exited',
    int? exitCode = 1,
    int? signal,
  }) {
    final worker = workersByStdoutId.remove(workerId);
    if (worker == null) return;
    _emitEvent('worker-exited', {
      'workerId': workerId,
      'pid': worker.pid,
      'exitCode': exitCode,
      'signal': signal,
      'reason': reason,
    });
  }

  void emitWorkerMessage(
    String workerId, {
    String? id,
    required String type,
    Object? payload,
  }) {
    final worker = workersByStdoutId[workerId];
    if (worker == null) return;
    _write(
      id: id,
      type: type,
      payload: payload,
      senderPid: worker.pid,
      workerId: workerId,
    );
  }

  void emitRaw(String raw) {
    process.emitStdout(raw);
  }

  void _handleLine(String line) {
    final decoded = jsonDecode(line);
    final message = Map<String, dynamic>.from(decoded as Map);
    received.add(message);
    final id = message['id'] as String?;
    final type = message['type'] as String?;
    final payload = message['payload'];
    final payloadMap = payload is Map
        ? Map<String, dynamic>.from(payload)
        : const <String, dynamic>{};
    switch (type) {
      case 'hello':
        _write(
          id: id,
          type: 'response',
          payload: {
            'ok': true,
            'protocol': sandboxProtocolVersion,
            'supervisor': true,
            'maxProcs': 4,
            'pid': pid,
          },
        );
        break;
      case 'ping':
        _write(
          id: id,
          type: 'pong',
          payload: {'ok': true, 'protocol': sandboxProtocolVersion},
        );
        break;
      case 'launch':
        final workerId = payloadMap['workerId']?.toString() ??
            'w-${workersByStdoutId.length + 1}';
        final command = (payloadMap['command'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const <String>[];
        final worker = _FakeHelperWorker(workerId, _nextPid++, command);
        workersByStdoutId[workerId] = worker;
        launchOrder.add(workerId);
        _write(
          id: id,
          type: 'response',
          payload: {
            'ok': true,
            'workerId': workerId,
            'pid': worker.pid,
            'command': command,
          },
          workerId: workerId,
        );
        _emitEvent('worker-started', {
          'workerId': workerId,
          'pid': worker.pid,
          'command': command,
        });
        break;
      case 'send':
        final workerId = payloadMap['workerId']?.toString();
        final worker =
            workerId == null ? null : workersByStdoutId[workerId];
        if (worker == null) {
          _write(
            id: id,
            type: 'error',
            payload: {
              'ok': false,
              'code': 'unknown_worker',
              'message': 'unknown worker',
            },
            workerId: workerId,
          );
          break;
        }
        final msgRaw = payloadMap['message'];
        if (echoSends && msgRaw is Map) {
          final msg = Map<String, dynamic>.from(msgRaw);
          _write(
            id: msg['id']?.toString(),
            type: (msg['type'] ?? 'event').toString(),
            payload: msg['payload'],
            senderPid: worker.pid,
            workerId: workerId,
          );
        }
        _write(
          id: id,
          type: 'response',
          payload: {
            'ok': true,
            'workerId': workerId,
            'pid': worker.pid,
          },
          workerId: workerId,
        );
        break;
      case 'kill':
        final workerId = payloadMap['workerId']?.toString();
        final worker = workerId == null
            ? null
            : workersByStdoutId.remove(workerId);
        if (worker == null) {
          _write(
            id: id,
            type: 'error',
            payload: {
              'ok': false,
              'code': 'unknown_worker',
              'message': 'unknown worker',
            },
            workerId: workerId,
          );
          break;
        }
        _write(
          id: id,
          type: 'response',
          payload: {
            'ok': true,
            'killed': true,
            'workerId': workerId,
            'pid': worker.pid,
          },
          workerId: workerId,
        );
        _emitEvent('worker-exited', {
          'workerId': workerId,
          'pid': worker.pid,
          'exitCode': null,
          'signal': 9,
          'reason': 'killed',
        });
        break;
      case 'list':
        final list = workersByStdoutId.values
            .map((w) => {
                  'workerId': w.id,
                  'pid': w.pid,
                  'command': w.command,
                })
            .toList();
        _write(
          id: id,
          type: 'response',
          payload: {
            'ok': true,
            'workers': list,
            'count': list.length,
            'maxProcs': 4,
            'protocol': sandboxProtocolVersion,
            'pid': pid,
          },
        );
        break;
      case 'shutdown':
        _write(
          id: id,
          type: 'response',
          payload: {'ok': true, 'shuttingDown': true},
        );
        _emitEvent('shutdown', {'reason': 'shutdown'});
        Future<void>.delayed(const Duration(milliseconds: 5), () {
          if (!process._exitCode.isCompleted) process.exit(0);
        });
        break;
      default:
        _write(
          id: id,
          type: 'error',
          payload: {
            'ok': false,
            'code': 'unknown_type',
            'message': 'unknown type $type',
          },
        );
    }
  }
}

Future<void> _pump([int ms = 20]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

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
  final rendererProfile = linuxPolicy.profileFor(ProcessRole.renderer);

  SandboxSupervisorProbe helperProbe({String helper = '/fake/sandbox_helper'}) {
    return SandboxSupervisorProbe(
      helperAvailable: true,
      supervisorSupported: true,
      protocolVersion: sandboxProtocolVersion,
      noNewPrivs: true,
      seccomp: true,
      arch: 'aarch64',
      rawOutput: '{}',
      helperPath: helper,
    );
  }

  group('SandboxEnvelope / protocol', () {
    test('parses valid envelope and round-trips', () {
      final line = jsonEncode({
        'id': 'req-1',
        'type': 'request',
        'payload': {
          'method': 'ping',
          'n': 1,
        },
        'seq': 3,
        'pid': 42,
        'workerId': 'w-1',
      });
      final envelope = SandboxEnvelope.fromLine(line);
      expect(envelope.id, 'req-1');
      expect(envelope.type, SandboxMessageType.request);
      expect((envelope.payload as Map)['method'], 'ping');
      expect(envelope.seq, 3);
      expect(envelope.pid, 42);
      expect(envelope.workerId, 'w-1');
      final reparsed = SandboxEnvelope.fromLine(envelope.toLine());
      expect(reparsed.type, envelope.type);
      expect(reparsed.id, envelope.id);
      expect(reparsed.seq, envelope.seq);
    });

    test('rejects malformed json, non-objects, unknown/missing types', () {
      expect(
        () => SandboxEnvelope.fromLine('not json'),
        throwsA(isA<SandboxProtocolException>().having(
            (e) => e.kind, 'kind', SandboxProtocolErrorKind.invalidJson)),
      );
      expect(
        () => SandboxEnvelope.fromLine('[1,2,3]'),
        throwsA(isA<SandboxProtocolException>().having(
            (e) => e.kind, 'kind', SandboxProtocolErrorKind.notObject)),
      );
      expect(
        () => SandboxEnvelope.fromLine('{"payload":{}}'),
        throwsA(isA<SandboxProtocolException>().having(
            (e) => e.kind, 'kind', SandboxProtocolErrorKind.missingType)),
      );
      expect(
        () => SandboxEnvelope.fromLine('{"type":"bogus"}'),
        throwsA(isA<SandboxProtocolException>().having(
            (e) => e.kind, 'kind', SandboxProtocolErrorKind.unknownType)),
      );
      expect(
        () => SandboxEnvelope.fromLine('{"type":"ping","seq":-1}'),
        throwsA(isA<SandboxProtocolException>().having(
            (e) => e.kind, 'kind', SandboxProtocolErrorKind.invalidSeq)),
      );
      expect(
        () => SandboxEnvelope.fromLine('{"type":"ping","pid":"x"}'),
        throwsA(isA<SandboxProtocolException>().having(
            (e) => e.kind, 'kind', SandboxProtocolErrorKind.invalidPid)),
      );
      expect(
        () => SandboxEnvelope.fromLine('{"type":"ping","id":""}'),
        throwsA(isA<SandboxProtocolException>().having(
            (e) => e.kind, 'kind', SandboxProtocolErrorKind.invalidId)),
      );
    });

    test('encodes oversize message with exception', () {
      final envelope = SandboxEnvelope(
        id: 'big',
        type: SandboxMessageType.event,
        payload: {'data': 'x' * 200},
      );
      expect(
        () => envelope.toLine(maxBytes: 64),
        throwsA(isA<SandboxProtocolException>().having(
            (e) => e.kind, 'kind', SandboxProtocolErrorKind.oversize)),
      );
    });

    test('framer buffers partial chunks and split UTF-8 bytes', () {
      final framer = SandboxLineFramer();
      final line = utf8.encode(
        '${jsonEncode({'id': 'm1', 'type': 'event', 'payload': {'text': 'héllo'}})}\r\n',
      );
      final cut1 = line.sublist(0, 10);
      final cut2 = line.sublist(10, 17);
      final cut3 = line.sublist(17);
      expect(framer.addBytes(cut1), isEmpty);
      expect(framer.addBytes(cut2), isEmpty);
      final events = framer.addBytes(cut3);
      expect(events, hasLength(1));
      expect(events.single.isEnvelope, isTrue);
      final envelope = events.single.envelope!;
      expect(envelope.id, 'm1');
      expect(envelope.type, SandboxMessageType.event);
      expect((envelope.payload as Map)['text'], 'héllo');
      expect(framer.bufferedBytes, 0);
    });

    test('framer emits errors for malformed lines and continues', () {
      final framer = SandboxLineFramer();
      final events = framer.addString(
        'not json\n'
        '[]\n'
        '{"type":"ping"}\n',
      );
      expect(events, hasLength(3));
      expect(events[0].error?.kind, SandboxProtocolErrorKind.invalidJson);
      expect(events[1].error?.kind, SandboxProtocolErrorKind.notObject);
      expect(events[2].isEnvelope, isTrue);
    });

    test('framer enforces max line size without unbounded buffering', () {
      final framer = SandboxLineFramer(maxLineBytes: 16);
      final big = framer.addString('{"type":"ping","payload":"${'x' * 50}"}\n');
      expect(big, hasLength(1));
      expect(big.single.error?.kind, SandboxProtocolErrorKind.oversize);
      expect(framer.bufferedBytes, 0);
      expect(framer.isDiscardingOversize, isFalse);
      final next = framer.addString('{"type":"pong"}\n');
      expect(next, hasLength(1));
      expect(next.single.envelope?.type, SandboxMessageType.pong);
    });

    test('framer finish flushes trailing line and oversize', () {
      final framer = SandboxLineFramer(maxLineBytes: 16);
      framer.addString('{"type":"ping"}');
      expect(framer.finish().single.envelope?.type, SandboxMessageType.ping);
      final framer2 = SandboxLineFramer(maxLineBytes: 8);
      framer2.addString('{"type":"ping","x":1}');
      final finished = framer2.finish();
      expect(finished.single.error?.kind, SandboxProtocolErrorKind.oversize);
    });

    test('request correlator matches responses and enforces timeout/dispose',
        () async {
      final correlator = SandboxRequestCorrelator();
      final future = correlator.create('r1');
      expect(correlator.pendingCount, 1);
      expect(
        correlator.complete(SandboxEnvelope.response('other', payload: {})),
        isFalse,
      );
      expect(
        correlator.complete(
          SandboxEnvelope.response('r1', payload: {'ok': true}),
        ),
        isTrue,
      );
      final response = await future;
      expect(response.payload, {'ok': true});
      expect(correlator.pendingCount, 0);

      await expectLater(
        correlator.create('r2', timeout: const Duration(milliseconds: 30)),
        throwsA(isA<TimeoutException>()),
      );
      expect(correlator.pendingCount, 0);

      final pending = correlator.create('r3');
      correlator.dispose();
      await expectLater(pending, throwsA(isA<SandboxProtocolException>()));
      expect(correlator.isDisposed, isTrue);
    });
  });

  group('IpcBroker', () {
    test('routes request/response and records audit entries', () async {
      var tick = 0;
      final broker = IpcBroker(
        policy: linuxPolicy,
        clock: () => DateTime.utc(2026, 1, 1).add(Duration(seconds: tick++)),
      );
      expect(
        broker.registerEndpoint(IpcEndpoint(
          id: 'renderer-1',
          processId: 10,
          role: ProcessRole.renderer,
          origin: 'https://example.com',
        )).ok,
        isTrue,
      );
      expect(
        broker.registerEndpoint(IpcEndpoint(
          id: 'browser',
          processId: 1,
          role: ProcessRole.browser,
        )).ok,
        isTrue,
      );
      broker.setHandler('browser', (request) async {
        final payload = request.payload as Map<String, dynamic>;
        return {'status': 200, 'method': payload['method'], 'url': payload['url']};
      });
      final result = await broker.request(
        from: 'renderer-1',
        to: 'browser',
        method: 'net.fetch',
        payload: {'url': 'https://example.com'},
      );
      expect(result.ok, isTrue);
      expect(result.requestId, isNotNull);
      expect(result.response?.type, SandboxMessageType.response);
      expect(result.response?.id, result.requestId);
      final payload = result.response?.payload as Map<String, dynamic>;
      expect(payload['status'], 200);
      expect(payload['url'], 'https://example.com');
      expect(broker.pendingCount, 0);
      expect(
        broker.auditLog.where((e) => e.action == 'request').single.allowed,
        isTrue,
      );
      expect(
        broker.auditLog
            .where((e) => e.action == 'response' && e.allowed)
            .single
            .requestId,
        result.requestId,
      );
    });

    test('denies unknown method, wrong role and unpermissioned capability',
        () async {
      final broker = IpcBroker(policy: linuxPolicy);
      broker.registerEndpoint(IpcEndpoint(
        id: 'renderer-1',
        processId: 10,
        role: ProcessRole.renderer,
        origin: 'https://example.com',
      ));
      broker.registerEndpoint(IpcEndpoint(
        id: 'browser',
        processId: 1,
        role: ProcessRole.browser,
      ));
      var handled = 0;
      broker.setHandler('browser', (_) {
        handled++;
        return {'ok': true};
      });

      final unknown = await broker.request(
        from: 'renderer-1',
        to: 'browser',
        method: 'evil.destroy',
      );
      expect(unknown.ok, isFalse);
      expect(unknown.reason, IpcBrokerDenialReason.methodNotAllowed);

      final wrongDirection = await broker.request(
        from: 'renderer-1',
        to: 'browser',
        method: 'page.command',
      );
      expect(wrongDirection.ok, isFalse);
      expect(wrongDirection.reason, IpcBrokerDenialReason.wrongRole);

      final noGrant = await broker.request(
        from: 'renderer-1',
        to: 'browser',
        method: 'clipboard.read',
      );
      expect(noGrant.ok, isFalse);
      expect(noGrant.reason, IpcBrokerDenialReason.capabilityNotGranted);
      expect(handled, 0);

      final granted = IpcBroker(policy: linuxPolicy);
      granted.registerEndpoint(IpcEndpoint(
        id: 'renderer-1',
        processId: 10,
        role: ProcessRole.renderer,
        grantedPermissions: const {'clipboard-read'},
      ));
      granted.registerEndpoint(IpcEndpoint(
        id: 'browser',
        processId: 1,
        role: ProcessRole.browser,
      ));
      granted.setHandler('browser', (_) => {'text': 'hello'});
      final allowed = await granted.request(
        from: 'renderer-1',
        to: 'browser',
        method: 'clipboard.read',
      );
      expect(allowed.ok, isTrue);
      expect((allowed.response?.payload as Map)['text'], 'hello');

      // Renderer direct network/gpu escalation must be rejected by profile.
      final gpu = await granted.request(
        from: 'renderer-1',
        to: 'browser',
        method: 'gpu.alloc',
      );
      expect(gpu.ok, isFalse);
      expect(gpu.reason, IpcBrokerDenialReason.policyDenied);
      expect(
        granted.auditLog.where((e) => !e.allowed && e.action == 'request'),
        isNotEmpty,
      );
    });

    test('handler timeout, handler error and correlation mismatch', () async {
      final broker = IpcBroker(policy: linuxPolicy);
      broker.registerEndpoint(IpcEndpoint(
        id: 'renderer-1',
        processId: 10,
        role: ProcessRole.renderer,
      ));
      broker.registerEndpoint(IpcEndpoint(
        id: 'browser',
        processId: 1,
        role: ProcessRole.browser,
      ));
      final never = Completer<Object?>();
      broker.setHandler('browser', (_) => never.future);
      final timedOut = await broker.request(
        from: 'renderer-1',
        to: 'browser',
        method: 'ping',
        timeout: const Duration(milliseconds: 30),
      );
      expect(timedOut.ok, isFalse);
      expect(timedOut.reason, IpcBrokerDenialReason.timeout);
      expect(broker.pendingCount, 0);
      expect(broker.auditLog.any((e) => e.action == 'timeout' && !e.allowed),
          isTrue);
      // Late handler completion must be ignored.
      never.complete({'late': true});
      await _pump(5);

      broker.setHandler('browser', (_) => throw StateError('boom'));
      final failed = await broker.request(
        from: 'renderer-1',
        to: 'browser',
        method: 'ping',
      );
      expect(failed.ok, isFalse);
      expect(failed.reason, IpcBrokerDenialReason.handlerError);
      expect(failed.response?.type, SandboxMessageType.error);

      broker.setHandler(
        'browser',
        (_) => SandboxEnvelope.response('wrong-id', payload: {'ok': true}),
      );
      final mismatch = await broker.request(
        from: 'renderer-1',
        to: 'browser',
        method: 'ping',
      );
      expect(mismatch.ok, isFalse);
      expect(mismatch.reason, IpcBrokerDenialReason.correlationMismatch);
    });

    test('submitResponse correlates an external response by id', () async {
      final broker = IpcBroker(policy: linuxPolicy);
      broker.registerEndpoint(IpcEndpoint(
        id: 'renderer-1',
        processId: 10,
        role: ProcessRole.renderer,
      ));
      broker.registerEndpoint(IpcEndpoint(
        id: 'browser',
        processId: 1,
        role: ProcessRole.browser,
      ));
      final never = Completer<Object?>();
      String? seenId;
      broker.setHandler('browser', (request) {
        seenId = request.id;
        return never.future;
      });
      final future = broker.request(
        from: 'renderer-1',
        to: 'browser',
        method: 'ping',
        timeout: const Duration(seconds: 2),
      );
      await _pump(5);
      expect(seenId, isNotNull);
      final submitted = broker.submitResponse(
        SandboxEnvelope.response(seenId, payload: {'pong': true}),
      );
      expect(submitted.ok, isTrue);
      final result = await future;
      expect(result.ok, isTrue);
      expect((result.response?.payload as Map)['pong'], isTrue);
      expect(
        broker.submitResponse(SandboxEnvelope.response(seenId, payload: {})).ok,
        isFalse,
      );
      never.complete(null);
      await _pump(5);
    });

    test('broadcasts events, handles limits, unregister and dispose', () async {
      final broker = IpcBroker(
        policy: linuxPolicy,
        maxEndpoints: 3,
        maxPendingRequests: 1,
        maxAuditEntries: 5,
      );
      expect(
        broker.registerEndpoint(IpcEndpoint(
          id: 'browser',
          processId: 1,
          role: ProcessRole.browser,
        )).ok,
        isTrue,
      );
      expect(
        broker.registerEndpoint(IpcEndpoint(
          id: 'renderer-1',
          processId: 10,
          role: ProcessRole.renderer,
        )).ok,
        isTrue,
      );
      expect(
        broker.registerEndpoint(IpcEndpoint(
          id: 'renderer-2',
          processId: 11,
          role: ProcessRole.renderer,
        )).ok,
        isTrue,
      );
      final limit = broker.registerEndpoint(IpcEndpoint(
        id: 'gpu',
        processId: 12,
        role: ProcessRole.gpu,
      ));
      expect(limit.ok, isFalse);
      expect(limit.reason, IpcBrokerDenialReason.endpointLimit);

      final events = <SandboxEnvelope>[];
      broker.setEventListener('renderer-1', events.add);
      broker.setEventListener('renderer-2', events.add);
      final broadcast = broker.broadcastEvent(
        from: 'browser',
        event: 'page.loaded',
        data: {'url': 'https://example.com'},
      );
      expect(broadcast.ok, isTrue);
      expect(broadcast.delivered, 2);
      expect(events, hasLength(2));
      expect(events.first.type, SandboxMessageType.event);
      expect((events.first.payload as Map)['event'], 'page.loaded');
      expect(
        broker.auditLog.any((e) => e.action == 'event' && e.allowed),
        isTrue,
      );

      final never = Completer<Object?>();
      broker.setHandler('renderer-1', (_) => never.future);
      final first = broker.request(
        from: 'browser',
        to: 'renderer-1',
        method: 'page.command',
        timeout: const Duration(seconds: 2),
      );
      final second = await broker.request(
        from: 'browser',
        to: 'renderer-1',
        method: 'page.command',
      );
      expect(second.ok, isFalse);
      expect(second.reason, IpcBrokerDenialReason.pendingLimit);

      expect(broker.unregisterEndpoint('renderer-1'), isTrue);
      final unregisteredResult = await first;
      expect(unregisteredResult.ok, isFalse);
      expect(
        unregisteredResult.reason,
        IpcBrokerDenialReason.unknownEndpoint,
      );

      // Pending limit cleared after unregister; pending works then dispose fails.
      final never2 = Completer<Object?>();
      broker.setHandler('renderer-2', (_) => never2.future);
      final pending = broker.request(
        from: 'browser',
        to: 'renderer-2',
        method: 'page.command',
        timeout: const Duration(seconds: 2),
      );
      await _pump(5);
      await broker.dispose();
      final disposed = await pending;
      expect(disposed.ok, isFalse);
      expect(disposed.reason, IpcBrokerDenialReason.disposed);
      expect(broker.isDisposed, isTrue);
      expect(
        broker.registerEndpoint(IpcEndpoint(
          id: 'late',
          processId: 99,
          role: ProcessRole.browser,
        )).reason,
        IpcBrokerDenialReason.disposed,
      );
      expect(
        broker.broadcastEvent(from: 'browser', event: 'x').reason,
        IpcBrokerDenialReason.disposed,
      );
      expect(broker.auditLog.length, lessThanOrEqualTo(5));
      expect(broker.auditLog.any((e) => e.action == 'dispose'), isTrue);
    });
  });

  group('SandboxSupervisor with fake helper', () {
    test('probes helper, starts --supervise, launches/sends/kills worker',
        () async {
      final starts = <List<String>>[];
      final helper = _FakeHelper(5000);
      final messages = <SandboxEnvelope>[];
      final supervisor = SandboxSupervisor(
        policy: linuxPolicy,
        helperPath: '/fake/sandbox_helper',
        maxProcs: 2,
        runner: (exe, args, timeout) async {
          expect(exe, '/fake/sandbox_helper');
          expect(args, ['--check', '--json']);
          return SandboxCommandResult(
            exitCode: 0,
            stdout: jsonEncode({
              'helper': 'sandbox_helper',
              'arch': 'aarch64',
              'no_new_privs': true,
              'seccomp': true,
              'supervisor': true,
              'protocol_version': sandboxProtocolVersion,
              'ok': true,
            }),
          );
        },
        starter: (exe, args,
            {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async {
          starts.add([exe, ...args]);
          return helper.process;
        },
      );
      supervisor.onMessage(messages.add);
      final start = await supervisor.start();
      expect(start.ok, isTrue);
      expect(start.enforced, isTrue);
      expect(start.mode, SandboxSupervisorMode.helper);
      expect(start.helperPid, 5000);
      expect(supervisor.enforced, isTrue);
      expect(starts.single, [
        '/fake/sandbox_helper',
        '--supervise',
        '--max-procs',
        '2',
        '--json-lines',
      ]);
      expect(supervisor.lastProbe?.supervisorSupported, isTrue);

      final launch = await supervisor.launchWorker(
        siteKey: 'https://example.com',
        role: ProcessRole.renderer,
        command: const ['/bin/echo-worker'],
        timeout: const Duration(seconds: 10),
      );
      expect(launch.ok, isTrue);
      expect(launch.enforced, isTrue);
      expect(launch.workerId, 'worker-1');
      expect(launch.pid, 9000);
      expect(launch.worker?.state, SandboxWorkerState.running);
      expect(helper.received.last['type'], 'launch');
      final launchPayload =
          (helper.received.last['payload'] as Map<String, dynamic>);
      expect(launchPayload['workerId'], 'worker-1');
      expect(launchPayload['command'], ['/bin/echo-worker']);
      expect(launchPayload['timeoutMs'], 10000);

      final send = await supervisor.send('worker-1', {
        'id': 'm1',
        'type': 'ping',
        'payload': {'n': 7},
      });
      expect(send.ok, isTrue);
      expect(send.enforced, isTrue);
      await _pump();
      final ping = messages.where((m) => m.type == SandboxMessageType.ping);
      expect(ping, hasLength(1));
      expect(ping.single.id, 'm1');
      expect(ping.single.workerId, 'worker-1');
      expect(ping.single.pid, 9000);
      expect((ping.single.payload as Map)['n'], 7);

      final invalid = await supervisor.send('worker-1', {'type': 'nope'});
      expect(invalid.ok, isFalse);
      expect(invalid.code, 'invalid_message');
      final unknown = await supervisor.send('worker-404', {
        'type': 'ping',
      });
      expect(unknown.ok, isFalse);
      expect(unknown.code, 'unknown_worker');

      final kill = await supervisor.killWorker('worker-1');
      expect(kill.ok, isTrue);
      await _pump();
      expect(supervisor.worker('worker-1')?.state, SandboxWorkerState.killed);
      expect(supervisor.worker('worker-1')?.signal, 9);
      expect(
        supervisor.auditLog.any((e) => e.action == 'workerExit' && e.allowed),
        isTrue,
      );

      await supervisor.shutdown();
      expect(supervisor.isDisposed, isTrue);
      expect(helper.received.any((m) => m['type'] == 'shutdown'), isTrue);
      final disposedSend = await supervisor.send('worker-1', {'type': 'ping'});
      expect(disposedSend.ok, isFalse);
      expect(disposedSend.code, 'disposed');
    });

    test('enforces maxProcs and profile capability checks before helper launch',
        () async {
      final helper = _FakeHelper(5100);
      final supervisor = SandboxSupervisor(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        maxProcs: 1,
        runner: (_, __, ___) async => SandboxCommandResult(
          exitCode: 0,
          stdout: jsonEncode({
            'supervisor': true,
            'protocol_version': sandboxProtocolVersion,
            'no_new_privs': true,
            'seccomp': true,
          }),
        ),
        starter: (_, __,
                {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async =>
            helper.process,
      );
      await supervisor.start();
      final first = await supervisor.launchWorker(
        siteKey: 'https://a.example',
        role: ProcessRole.renderer,
        command: const ['/bin/worker'],
      );
      expect(first.ok, isTrue);
      final second = await supervisor.launchWorker(
        siteKey: 'https://b.example',
        role: ProcessRole.renderer,
        command: const ['/bin/worker'],
      );
      expect(second.ok, isFalse);
      expect(second.error, contains('max worker processes'));
      await supervisor.killWorker(first.workerId!);

      final denied = await supervisor.launchWorker(
        siteKey: 'https://a.example',
        role: ProcessRole.renderer,
        command: const ['/bin/worker'],
        requestedCapabilities: const {SandboxCapability.camera},
      );
      expect(denied.ok, isFalse);
      expect(denied.error, contains('not permitted'));
      final granted = await supervisor.launchWorker(
        siteKey: 'https://a.example',
        role: ProcessRole.renderer,
        command: const ['/bin/worker'],
        requestedCapabilities: const {SandboxCapability.camera},
        grantedPermissions: const {'camera'},
      );
      expect(granted.ok, isTrue);
      await supervisor.shutdown();
    });

    test('detects worker crash, restarts with backoff and enforces maxRestarts',
        () async {
      final helper = _FakeHelper(5200);
      final supervisor = SandboxSupervisor(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        maxRestarts: 2,
        restartBackoff: Duration.zero,
        runner: (_, __, ___) async => SandboxCommandResult(
          exitCode: 0,
          stdout: jsonEncode({
            'supervisor': true,
            'protocol_version': sandboxProtocolVersion,
            'no_new_privs': true,
            'seccomp': true,
          }),
        ),
        starter: (_, __,
                {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async =>
            helper.process,
      );
      await supervisor.start();
      final launch = await supervisor.launchWorker(
        siteKey: 'https://crash.example',
        role: ProcessRole.renderer,
        command: const ['/bin/worker'],
      );
      expect(launch.ok, isTrue);
      final oldPid = launch.pid;
      helper.crashWorker('worker-1', exitCode: 1);
      await _pump(40);
      final afterFirst = supervisor.worker('worker-1')!;
      expect(afterFirst.state, SandboxWorkerState.running);
      expect(afterFirst.restartCount, 1);
      expect(afterFirst.pid, isNot(oldPid));
      expect(afterFirst.pid, 9001);
      expect(
        supervisor.auditLog.any((e) => e.action == 'restartScheduled'),
        isTrue,
      );
      expect(
        supervisor.auditLog.any((e) => e.action == 'workerRestart' && e.allowed),
        isTrue,
      );

      helper.crashWorker('worker-1', exitCode: 2);
      await _pump(40);
      expect(supervisor.worker('worker-1')!.restartCount, 2);
      expect(supervisor.worker('worker-1')!.state, SandboxWorkerState.running);

      helper.crashWorker('worker-1', exitCode: 3);
      await _pump(40);
      final finalWorker = supervisor.worker('worker-1')!;
      expect(finalWorker.restartCount, 2);
      expect(finalWorker.state, SandboxWorkerState.failed);
      expect(
        supervisor.auditLog.any((e) => e.action == 'restartExhausted'),
        isTrue,
      );
      await supervisor.shutdown();
    });

    test('does not restart clean exit or when kill requested', () async {
      final helper = _FakeHelper(5300);
      final supervisor = SandboxSupervisor(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        restartBackoff: Duration.zero,
        runner: (_, __, ___) async => SandboxCommandResult(
          exitCode: 0,
          stdout: jsonEncode({
            'supervisor': true,
            'protocol_version': sandboxProtocolVersion,
            'no_new_privs': true,
            'seccomp': true,
          }),
        ),
        starter: (_, __,
                {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async =>
            helper.process,
      );
      await supervisor.start();
      await supervisor.launchWorker(
        siteKey: 'https://clean.example',
        role: ProcessRole.renderer,
        command: const ['/bin/worker'],
      );
      helper.crashWorker('worker-1', exitCode: 0, reason: 'exited');
      await _pump(30);
      expect(supervisor.worker('worker-1')!.state, SandboxWorkerState.exited);
      expect(supervisor.worker('worker-1')!.restartCount, 0);

      final launch2 = await supervisor.launchWorker(
        siteKey: 'https://kill.example',
        role: ProcessRole.renderer,
        command: const ['/bin/worker'],
      );
      expect(launch2.ok, isTrue);
      await supervisor.killWorker(launch2.workerId!);
      await _pump(30);
      expect(supervisor.worker('worker-2')!.restartCount, 0);
      expect(supervisor.worker('worker-2')!.state, SandboxWorkerState.killed);
      await supervisor.shutdown();
    });

    test('handles malformed/oversize helper output and worker violations',
        () async {
      final helper = _FakeHelper(5400);
      final messages = <SandboxEnvelope>[];
      final supervisor = SandboxSupervisor(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        maxMessageBytes: 512,
        runner: (_, __, ___) async => SandboxCommandResult(
          exitCode: 0,
          stdout: jsonEncode({
            'supervisor': true,
            'protocol_version': sandboxProtocolVersion,
            'no_new_privs': true,
            'seccomp': true,
          }),
        ),
        starter: (_, __,
                {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async =>
            helper.process,
      );
      supervisor.onMessage(messages.add);
      await supervisor.start();
      final launch = await supervisor.launchWorker(
        siteKey: 'https://proto.example',
        role: ProcessRole.renderer,
        command: const ['/bin/worker'],
      );
      expect(launch.ok, isTrue);

      helper.emitRaw('this is not json\n');
      await _pump();
      expect(
        supervisor.auditLog.any(
            (e) => e.action == 'protocolError' && !e.allowed),
        isTrue,
      );
      expect(
        messages.any((m) =>
            m.type == SandboxMessageType.error &&
            (m.payload as Map)['code'] == 'invalidJson'),
        isTrue,
      );

      helper.emitRaw('${'x' * 600}\n');
      await _pump();
      expect(
        messages.any((m) =>
            m.type == SandboxMessageType.error &&
            (m.payload as Map)['code'] == 'oversize'),
        isTrue,
      );
      // Oversize worker message rejected too.
      final oversized = await supervisor.send('worker-1', {
        'type': 'ping',
        'payload': {'data': 'y' * 700},
      });
      expect(oversized.ok, isFalse);
      expect(oversized.code, 'oversize');
      await supervisor.shutdown();
    });

    test('helper crash fails active workers and pending requests', () async {
      final helper = _FakeHelper(5500);
      final messages = <SandboxEnvelope>[];
      final supervisor = SandboxSupervisor(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        runner: (_, __, ___) async => SandboxCommandResult(
          exitCode: 0,
          stdout: jsonEncode({
            'supervisor': true,
            'protocol_version': sandboxProtocolVersion,
            'no_new_privs': true,
            'seccomp': true,
          }),
        ),
        starter: (_, __,
                {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async =>
            helper.process,
      );
      supervisor.onMessage(messages.add);
      await supervisor.start();
      final launch = await supervisor.launchWorker(
        siteKey: 'https://helpercrash.example',
        role: ProcessRole.renderer,
        command: const ['/bin/worker'],
      );
      expect(launch.ok, isTrue);
      helper.process.exit(3);
      await _pump(30);
      expect(supervisor.isHelperRunning, isFalse);
      expect(supervisor.worker('worker-1')!.state, SandboxWorkerState.failed);
      expect(
        supervisor.auditLog.any(
            (e) => e.action == 'helperExit' && !e.allowed),
        isTrue,
      );
      expect(
        messages.any((m) =>
            m.type == SandboxMessageType.event &&
            (m.payload as Map)['event'] == 'helper-exited'),
        isTrue,
      );
      await supervisor.shutdown();
    });
  });

  group('SandboxSupervisor fallback and direct mode', () {
    test('falls back to enforced=false when helper lacks supervisor support',
        () async {
      // Capture writes from supervisor via a sink-backed process.
      final writes = <String>[];
      final fake = _FakeProcess(6000, onStdinLine: writes.add);
      final messages = <SandboxEnvelope>[];
      final starts = <List<String>>[];
      final supervisor = SandboxSupervisor(
        policy: linuxPolicy,
        helperPath: '/fake/helper',
        autoRestart: false,
        maxRestarts: 0,
        runner: (_, __, ___) async => SandboxCommandResult(
          exitCode: 0,
          stdout: jsonEncode({
            'helper': 'sandbox_helper',
            'arch': 'aarch64',
            'no_new_privs': true,
            'seccomp': true,
            'supervisor': false,
          }),
        ),
        starter: (exe, args,
            {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async {
          starts.add([exe, ...args]);
          return fake;
        },
      );
      supervisor.onMessage(messages.add);
      final start = await supervisor.start();
      expect(start.ok, isTrue);
      expect(start.enforced, isFalse);
      expect(start.mode, SandboxSupervisorMode.directFallback);
      expect(start.fallbackReason, contains('--supervise'));
      expect(supervisor.enforced, isFalse);
      expect(starts, isEmpty);

      final launch = await supervisor.launchWorker(
        siteKey: 'https://direct.example',
        role: ProcessRole.renderer,
        command: const ['/bin/echo-worker', '--json-lines'],
      );
      expect(launch.ok, isTrue);
      expect(launch.enforced, isFalse);
      expect(launch.pid, 6000);
      expect(starts.single, ['/bin/echo-worker', '--json-lines']);
      expect(launch.fallbackReason, isNotNull);

      final send = await supervisor.send('worker-1', {
        'id': 'd1',
        'type': 'ping',
        'payload': {'n': 1},
      });
      expect(send.ok, isTrue);
      expect(send.enforced, isFalse);
      expect(writes.single, contains('"type":"ping"'));
      fake.emitStdout(
        '${jsonEncode({'id': 'd1', 'type': 'pong', 'payload': {'ok': true}})}\n',
      );
      await _pump();
      final pong = messages.where((m) => m.type == SandboxMessageType.pong);
      expect(pong, hasLength(1));
      expect(pong.single.workerId, 'worker-1');
      expect(pong.single.pid, 6000);
      expect((pong.single.payload as Map)['ok'], isTrue);

      final kill = await supervisor.killWorker('worker-1');
      expect(kill.ok, isTrue);
      expect(fake.killed, isTrue);
      expect(fake.killedWith, ProcessSignal.sigkill);
      await _pump();
      expect(supervisor.worker('worker-1')!.state, SandboxWorkerState.killed);
      await supervisor.shutdown();
    });

    test('falls back when probe runner throws or helper missing', () async {
      final fake = _FakeProcess(6100);
      final supervisor = SandboxSupervisor(
        policy: linuxPolicy,
        helperPath: '/missing/helper',
        runner: (exe, args, timeout) async {
          throw ProcessException(exe, args, 'missing', 2);
        },
        starter: (_, __,
                {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async =>
            fake,
      );
      final start = await supervisor.start();
      expect(start.ok, isTrue);
      expect(start.enforced, isFalse);
      expect(start.fallbackReason, contains('probe failed'));
      final launch = await supervisor.launchWorker(
        siteKey: 'https://fallback.example',
        role: ProcessRole.browser,
        command: const ['/bin/worker'],
      );
      expect(launch.ok, isTrue);
      expect(launch.enforced, isFalse);
      await supervisor.shutdown();
    });

    test('direct fallback crash restart policy uses backoff', () async {
      final processes = <_FakeProcess>[];
      var nextPid = 7000;
      final supervisor = SandboxSupervisor(
        policy: linuxPolicy,
        helperPath: '/missing/helper',
        autoRestart: true,
        maxRestarts: 1,
        restartBackoff: Duration.zero,
        runner: (_, __, ___) async => SandboxCommandResult(
          exitCode: 0,
          stdout: jsonEncode({'supervisor': false, 'protocol_version': 0}),
        ),
        starter: (_, __,
            {workingDirectory, environment, includeParentEnvironment = true, mode = ProcessStartMode.normal}) async {
          final p = _FakeProcess(nextPid++);
          processes.add(p);
          return p;
        },
      );
      await supervisor.start();
      final launch = await supervisor.launchWorker(
        siteKey: 'https://crash-fallback.example',
        role: ProcessRole.renderer,
        command: const ['/bin/worker'],
      );
      expect(launch.ok, isTrue);
      expect(processes, hasLength(1));
      processes.first.exit(1);
      await _pump(40);
      expect(supervisor.worker('worker-1')!.restartCount, 1);
      expect(supervisor.worker('worker-1')!.state, SandboxWorkerState.running);
      expect(processes, hasLength(2));
      processes.last.exit(2);
      await _pump(40);
      expect(supervisor.worker('worker-1')!.state, SandboxWorkerState.failed);
      await supervisor.shutdown();
    });
  });

  group('SandboxSupervisor live helper integration', () {
    final helperBinary = _findHelperBinary();
    test(
      'real sandbox_helper --supervise echoes JSON lines from sandboxed worker',
      () async {
        var supervisor = SandboxSupervisor(
          policy: linuxPolicy,
          helperPath: helperBinary,
          maxProcs: 2,
          autoRestart: false,
          maxRestarts: 0,
          requestTimeout: const Duration(seconds: 5),
        );
        final start = await supervisor.start();
        if (!start.enforced) {
          // Environment lacks usable helper/seccomp/spawn: degrade gracefully.
          await supervisor.shutdown();
          return;
        }
        expect(start.mode, SandboxSupervisorMode.helper);
        expect(supervisor.helperPid, isNotNull);
        final messages = <SandboxEnvelope>[];
        supervisor.onMessage(messages.add);
        final launch = await supervisor.launchWorker(
          siteKey: 'https://live.example',
          role: ProcessRole.renderer,
          command: const [
            '/bin/sh',
            '-c',
            r'while IFS= read -r line; do printf "%s\n" "$line"; done',
          ],
          timeout: const Duration(seconds: 15),
        );
        expect(launch.ok, isTrue, reason: launch.error);
        expect(launch.enforced, isTrue);
        expect(launch.pid, isNotNull);
        final send = await supervisor.send(launch.workerId!, {
          'id': 'live-1',
          'type': 'ping',
          'payload': {'n': 42},
        });
        expect(send.ok, isTrue, reason: send.error);
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (DateTime.now().isBefore(deadline) &&
            !messages.any((m) => m.id == 'live-1')) {
          await _pump(25);
        }
        final echoed =
            messages.where((m) => m.id == 'live-1').toList();
        expect(echoed, isNotEmpty);
        expect(echoed.first.type, SandboxMessageType.ping);
        expect((echoed.first.payload as Map)['n'], 42);
        expect(echoed.first.workerId, launch.workerId);
        expect(echoed.first.pid, launch.pid);

        final kill = await supervisor.killWorker(launch.workerId!);
        expect(kill.ok, isTrue);
        await _pump(50);
        expect(
          supervisor.worker(launch.workerId!)!.state,
          SandboxWorkerState.killed,
        );
        await supervisor.shutdown();
        expect(supervisor.isDisposed, isTrue);
      },
      skip: helperBinary == null
          ? 'sandbox_helper binary not built (run cargo build --bin sandbox_helper)'
          : false,
    );
  });

  test('renders summary of renderer profile used by supervisor', () {
    expect(rendererProfile.role, ProcessRole.renderer);
    expect(helperProbe().supported, isTrue);
  });
}
