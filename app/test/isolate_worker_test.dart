import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/workers/isolate_worker.dart';
import 'package:rust_browser/workers/service_worker_host.dart';
import 'package:rust_browser/workers/service_worker_isolate_host.dart';
import 'package:rust_browser/workers/worker_protocol.dart';

void main() {
  group('worker protocol', () {
    test('clones JSON-safe values and binary views', () {
      final source = <String, Object?>{
        'null': null,
        'bool': true,
        'int': 42,
        'double': 3.5,
        'string': 'hello',
        'list': <Object?>[1, 'two', false, null],
        'nested': <String, Object?>{'a': <Object?>[1, 2]},
        'bytes': Uint8List.fromList(<int>[1, 2, 255]),
        'i16': Int16List.fromList(<int>[-1, 32767]),
        'u32': Uint32List.fromList(<int>[1, 4294967295]),
        'f64': Float64List.fromList(<double>[1.5, -2.25]),
      };

      final encoded = encodeWorkerValue(source);
      final decoded = decodeWorkerValue(encoded) as Map<String, Object?>;

      expect(decoded['null'], isNull);
      expect(decoded['bool'], isTrue);
      expect(decoded['int'], 42);
      expect(decoded['double'], 3.5);
      expect(decoded['string'], 'hello');
      expect(decoded['list'], <Object?>[1, 'two', false, null]);
      expect(decoded['nested'], <String, Object?>{'a': <Object?>[1, 2]});
      expect(decoded['bytes'], isA<Uint8List>());
      expect((decoded['bytes'] as Uint8List).toList(), <int>[1, 2, 255]);
      expect((decoded['i16'] as Int16List).toList(), <int>[-1, 32767]);
      expect((decoded['u32'] as Uint32List).toList(), <int>[1, 4294967295]);
      expect((decoded['f64'] as Float64List).toList(), <double>[1.5, -2.25]);

      // Deep copies rather than aliasing the source containers.
      expect(identical(encoded, source), isFalse);
      expect(identical(decoded['list'], source['list']), isFalse);

      final encodedBinary = encoded as Map<String, Object?>;
      final bytesMap = encodedBinary['bytes'] as Map<String, Object?>;
      expect(bytesMap.containsKey(kWorkerBinaryMarker), isTrue);
      expect((bytesMap[kWorkerBinaryMarker] as Map)['type'], 'Uint8Array');
    });

    test('rejects uncloneable values, cycles, deep nesting and non-finite', () {
      expect(
        () => encodeWorkerValue(<String, Object?>{'fn': () => 1}),
        throwsA(isA<WorkerDataCloneException>()),
      );
      expect(
        () => encodeWorkerValue(<Object?>[Object()]),
        throwsA(isA<WorkerDataCloneException>()),
      );
      expect(
        () => encodeWorkerValue(<Object, Object?>{1: 'bad key'}),
        throwsA(isA<WorkerDataCloneException>()),
      );
      expect(
        () => encodeWorkerValue(<Object?>[double.nan]),
        throwsA(isA<WorkerDataCloneException>()),
      );
      expect(
        () => encodeWorkerValue(<Object?>[double.infinity]),
        throwsA(isA<WorkerDataCloneException>()),
      );

      final cyclic = <String, Object?>{};
      cyclic['self'] = cyclic;
      expect(
        () => encodeWorkerValue(cyclic),
        throwsA(isA<WorkerDataCloneException>()),
      );

      final shared = <String, Object?>{'ok': 1};
      expect(
        () => encodeWorkerValue(<String, Object?>{'a': shared, 'b': shared}),
        returnsNormally,
        reason: 'shared non-cyclic references are cloneable',
      );

      Object? nested = 'leaf';
      for (var i = 0; i < 8; i++) {
        nested = <Object?>[nested];
      }
      expect(
        () => encodeWorkerValue(nested, maxDepth: 3),
        throwsA(isA<WorkerDataCloneException>()),
      );
    });

    test('frames requests and responses with kind/version validation', () {
      final request = WorkerRequest(
        id: 7,
        type: 'postMessage',
        url: 'https://example.test/worker.js',
        scriptType: 'classic',
        payload: <String, Object?>{'n': 1, 'bytes': Uint8List.fromList(<int>[9, 8])},
        transferables: const <String>['bytes'],
      );
      final encodedRequest = request.encode();
      expect(isWorkerRequestFrame(encodedRequest), isTrue);
      expect(isWorkerResponseFrame(encodedRequest), isFalse);
      final decodedRequest = WorkerRequest.decode(encodedRequest);
      expect(decodedRequest.id, 7);
      expect(decodedRequest.type, 'postMessage');
      expect(decodedRequest.url, 'https://example.test/worker.js');
      expect(decodedRequest.scriptType, 'classic');
      expect(decodedRequest.transferables, <String>['bytes']);
      final payload = decodedRequest.payload as Map<String, Object?>;
      expect(payload['n'], 1);
      expect((payload['bytes'] as Uint8List).toList(), <int>[9, 8]);

      // A request frame is rejected by the response decoder.
      expect(
        () => decodeWorkerResponseFrame(encodedRequest),
        throwsA(isA<WorkerProtocolException>()),
      );

      final response = WorkerResponse.success(
        7,
        'message',
        payload: <Object?>['ok', 2],
      );
      final encodedResponse = response.encode();
      expect(isWorkerResponseFrame(encodedResponse), isTrue);
      final decodedResponse = WorkerResponse.decode(encodedResponse);
      expect(decodedResponse.ok, isTrue);
      expect(decodedResponse.id, 7);
      expect(decodedResponse.type, 'message');
      expect(decodedResponse.payload, <Object?>['ok', 2]);

      final failing = WorkerResponse.failure(
        9,
        'fetch',
        const WorkerError(
          name: 'TypeError',
          message: 'boom',
          stack: 'at sw.js:1',
          code: 'E_BOOM',
        ),
      );
      final decodedFailure = WorkerResponse.decode(failing.encode());
      expect(decodedFailure.ok, isFalse);
      expect(decodedFailure.error!.name, 'TypeError');
      expect(decodedFailure.error!.message, 'boom');
      expect(decodedFailure.error!.stack, 'at sw.js:1');
      expect(decodedFailure.error!.code, 'E_BOOM');
    });

    test('rejects malformed, wrong-kind and oversized frames', () {
      expect(
        () => decodeWorkerRequestFrame(''),
        throwsA(isA<WorkerProtocolException>()),
      );
      expect(
        () => decodeWorkerRequestFrame('not json'),
        throwsA(isA<WorkerProtocolException>()),
      );
      expect(
        () => decodeWorkerRequestFrame('{"rbWorker":99,"kind":"request","body":{}}'),
        throwsA(isA<WorkerProtocolException>()),
      );
      expect(
        () => decodeWorkerRequestFrame('{"rbWorker":1,"kind":"response","body":{}}'),
        throwsA(isA<WorkerProtocolException>()),
      );
      expect(
        () => decodeWorkerRequestFrame('{"rbWorker":1,"kind":"request","body":{}}'),
        throwsA(isA<WorkerProtocolException>()),
      );

      final request = WorkerRequest(
        id: 1,
        type: 'postMessage',
        payload: 'x' * 200,
      );
      expect(
        () => request.encode(maxFrameBytes: 64),
        throwsA(isA<WorkerMessageTooLargeException>()),
      );
      final frame = request.encode(maxFrameBytes: 4096);
      expect(
        () => WorkerRequest.decode(frame, maxFrameBytes: 10),
        throwsA(isA<WorkerMessageTooLargeException>()),
      );
    });

    test('serialises events and boot handshakes', () {
      final event = WorkerEvent(
        type: WorkerEventType.message,
        data: <String, Object?>{'value': 5},
        origin: 'https://example.test',
        timestamp: DateTime.fromMillisecondsSinceEpoch(1234),
      );
      final decoded = WorkerEvent.fromJson(
        Map<String, dynamic>.from(event.toJson()),
      );
      expect(decoded.type, WorkerEventType.message);
      expect(decoded.data, <String, Object?>{'value': 5});
      expect(decoded.origin, 'https://example.test');
      expect(decoded.timestamp.millisecondsSinceEpoch, 1234);

      final handshake = WorkerHandshake(
        ready: WorkerResponse.success(0, 'ready', payload: 'ok'),
      ).toWire();
      expect(WorkerHandshake.isHandshake(handshake), isTrue);
      final parsed = WorkerHandshake.fromWire(handshake);
      expect(parsed.ready.ok, isTrue);
      expect(parsed.ready.type, 'ready');
      expect(parsed.commandPort, isNull);
    });
  });

  group('IsolateWorker', () {
    test('real isolate roundtrip, isolation, timer, error and terminate',
        () async {
      // Guard the FFI engine: if the native library is unavailable, skip the
      // real-isolate portion rather than failing unrelated protocol tests.
      try {
        final probe = BrowserEngine.open();
        probe.dispose();
      } catch (_) {
        // Engine unavailable in this environment.
        return;
      }

      const source = r'''
        var count = 0;
        self.onmessage = function(ev) {
          var d = ev.data;
          if (d && d.type === 'timer') {
            setTimeout(function() {
              self.postMessage({ timer: true, value: d.value });
            }, 5);
            return;
          }
          if (d && d.type === 'throw') {
            throw new Error('boom-from-worker');
          }
          count++;
          self.postMessage({ echo: d, count: count });
        };
      ''';

      Future<void> collect(IsolateWorker worker, List<Object?> inbox,
          List<Completer<Object?>> waiters) {
        worker.messages.listen((message) {
          if (waiters.isNotEmpty) {
            waiters.removeAt(0).complete(message);
          } else {
            inbox.add(message);
          }
        });
        return Future<void>.value();
      }

      Future<Object?> nextMessage(
              List<Object?> inbox, List<Completer<Object?>> waiters) =>
          inbox.isNotEmpty
              ? Future<Object?>.value(inbox.removeAt(0))
              : (() {
                  final completer = Completer<Object?>();
                  waiters.add(completer);
                  return completer.future
                      .timeout(const Duration(seconds: 8));
                })();

      final worker1 = IsolateWorker(
        scriptUrl: 'https://example.test/worker.js',
        source: source,
        options: const WorkerOptions(
          name: 'proto-test-1',
          startupTimeout: Duration(seconds: 10),
          shutdownGrace: Duration(milliseconds: 20),
        ),
      );
      final worker2 = IsolateWorker(
        scriptUrl: 'https://example.test/worker.js',
        source: source,
        options: const WorkerOptions(
          name: 'proto-test-2',
          startupTimeout: Duration(seconds: 10),
          shutdownGrace: Duration(milliseconds: 20),
        ),
      );
      addTearDown(() async {
        if (!worker1.isClosed) await worker1.dispose();
        if (!worker2.isClosed) await worker2.dispose();
      });

      await Future.wait(<Future<void>>[worker1.start(), worker2.start()]);
      expect(worker1.isRunning, isTrue);
      expect(worker2.isRunning, isTrue);

      final inbox1 = <Object?>[];
      final inbox2 = <Object?>[];
      final waiters1 = <Completer<Object?>>[];
      final waiters2 = <Completer<Object?>>[];
      await collect(worker1, inbox1, waiters1);
      await collect(worker2, inbox2, waiters2);

      worker1.postMessage(<String, Object?>{'hello': 'world'});
      worker2.postMessage(<String, Object?>{'hello': 'other'});
      final reply1 = await nextMessage(inbox1, waiters1);
      final reply2 = await nextMessage(inbox2, waiters2);
      expect(reply1, <String, Object?>{
        'echo': <String, Object?>{'hello': 'world'},
        'count': 1,
      });
      expect(reply2, <String, Object?>{
        'echo': <String, Object?>{'hello': 'other'},
        'count': 1,
      });

      // Second message on worker1 alone proves per-isolate globals.
      worker1.postMessage(<String, Object?>{'second': true});
      expect(await nextMessage(inbox1, waiters1), <String, Object?>{
        'echo': <String, Object?>{'second': true},
        'count': 2,
      });

      // Timer callbacks are pumped through engine.jsRunTimers.
      worker1.postMessage(<String, Object?>{'type': 'timer', 'value': 'tick'});
      expect(await nextMessage(inbox1, waiters1), <String, Object?>{
        'timer': true,
        'value': 'tick',
      });

      // Uncaught worker errors surface as WorkerError events.
      final errorFuture = worker1.errors.first.timeout(const Duration(seconds: 8));
      worker1.postMessage(<String, Object?>{'type': 'throw'});
      final error = await errorFuture;
      expect(error.message, contains('boom-from-worker'));

      // Termination closes the worker and makes later posts a no-op.
      await worker1.dispose();
      expect(worker1.isClosed, isTrue);
      worker1.postMessage('ignored-after-close');
      await worker1.done.timeout(const Duration(seconds: 3));
    });

    test('start failure is reported for invalid script loader', () async {
      try {
        final probe = BrowserEngine.open();
        probe.dispose();
      } catch (_) {
        return;
      }
      final worker = IsolateWorker(
        scriptUrl: 'https://example.test/missing.js',
        source: null,
        scriptLoader: (_) async => null,
        options: const WorkerOptions(
          name: 'proto-test-fail',
          startupTimeout: Duration(seconds: 5),
        ),
      );
      await expectLater(worker.start(), throwsA(isA<WorkerLoadException>()));
      await worker.done.timeout(const Duration(seconds: 3));
    });
  });

  group('ServiceWorkerHost', () {
    test('lifecycle order tracks install/activate waitUntil', () async {
      final fakes = <FakeServiceWorkerRuntime>[];
      final states = <ServiceWorkerState>[];
      final host = ServiceWorkerHost(
        baseUrl: 'https://example.test/',
        scriptLoader: (url) async => '// source for $url',
        runtimeFactory: () {
          final fake = FakeServiceWorkerRuntime();
          fake.onInstall = (event) {
            fake.log.add('install-handler');
            event.waitUntil(Future<void>.delayed(
              const Duration(milliseconds: 25),
              () => fake.log.add('install-wait-done'),
            ));
          };
          fake.onActivate = (event) {
            fake.log.add('activate-handler');
            event.waitUntil(Future<void>.delayed(
              const Duration(milliseconds: 15),
              () => fake.log.add('activate-wait-done'),
            ));
          };
          fakes.add(fake);
          return fake;
        },
        onRegistrationChanged: (registration) => states.add(registration.state),
      );
      addTearDown(host.dispose);

      final registration =
          await host.register('app/sw.js', scope: 'app/');
      expect(registration.scriptUrl, 'https://example.test/app/sw.js');
      expect(registration.scope, 'https://example.test/app/');
      expect(registration.state, ServiceWorkerState.activated);
      expect(registration.hasActive, isTrue);
      expect(registration.hasWaiting, isFalse);

      expect(states, <ServiceWorkerState>[
        ServiceWorkerState.installing,
        ServiceWorkerState.installed,
        ServiceWorkerState.activating,
        ServiceWorkerState.activated,
      ]);
      expect(fakes, hasLength(1));
      expect(fakes.single.log, <String>[
        'initialize:https://example.test/app/sw.js',
        'install',
        'install-handler',
        'install-wait-done',
        'activate',
        'activate-handler',
        'activate-wait-done',
      ]);
      expect(host.registrations, hasLength(1));
      expect(host.registrationForScope('https://example.test/app/')!.state,
          ServiceWorkerState.activated);
      expect(host.activeRegistrationForUrl('https://example.test/app/page')
          ?.scope,
          'https://example.test/app/');
    });

    test('install waitUntil failure marks worker redundant and throws',
        () async {
      final fakes = <FakeServiceWorkerRuntime>[];
      final host = ServiceWorkerHost(
        baseUrl: 'https://example.test/',
        scriptLoader: (_) async => '// source',
        runtimeFactory: () {
          final fake = FakeServiceWorkerRuntime();
          fake.onInstall = (event) {
            event.waitUntil(Future<void>.delayed(
              const Duration(milliseconds: 5),
              () => throw StateError('install failed'),
            ));
          };
          fakes.add(fake);
          return fake;
        },
      );
      addTearDown(host.dispose);

      await expectLater(
        host.register('/sw.js', scope: '/'),
        throwsA(isA<ServiceWorkerException>()),
      );
      expect(fakes.single.disposed, isTrue);
      expect(fakes.single.activateEvents, isEmpty);
      expect(host.registrations, isEmpty);
      expect(host.activeRegistrationForUrl('https://example.test/x'), isNull);
    });

    test('update waits, skipWaiting promotes, unregister tears down', () async {
      final fakes = <FakeServiceWorkerRuntime>[];
      final host = ServiceWorkerHost(
        baseUrl: 'https://example.test/',
        scriptLoader: (_) async => '// source',
        runtimeFactory: () {
          final index = fakes.length;
          final fake = FakeServiceWorkerRuntime();
          fake.onFetch = (event) {
            event.respondWith(ServiceWorkerFetchResponse(
              status: 200,
              body: 'v${index + 1}',
            ));
          };
          fakes.add(fake);
          return fake;
        },
      );
      addTearDown(host.dispose);

      final first = await host.register('/sw.js', scope: '/');
      expect(first.state, ServiceWorkerState.activated);
      expect((await host.interceptFetch('/api'))!.body, 'v1');

      // Updating with an active worker leaves the new version waiting.
      final second = await host.register('/sw.js', scope: '/');
      expect(fakes, hasLength(2));
      expect(second.state, ServiceWorkerState.installed);
      expect(second.hasActive, isTrue);
      expect(second.hasWaiting, isTrue);
      expect(fakes[0].disposed, isFalse);
      expect((await host.interceptFetch('/api'))!.body, 'v1');

      final promoted = await host.skipWaiting(scope: 'https://example.test/');
      expect(promoted!.state, ServiceWorkerState.activated);
      expect(promoted.hasWaiting, isFalse);
      expect(fakes[0].disposed, isTrue);
      expect((await host.interceptFetch('/api'))!.body, 'v2');

      // A second update via update() fetches the script loader again.
      var loaderCalls = 0;
      final host2 = ServiceWorkerHost(
        baseUrl: 'https://example.test/',
        scriptLoader: (_) async {
          loaderCalls++;
          return '// source $loaderCalls';
        },
        runtimeFactory: () {
          final fake = FakeServiceWorkerRuntime();
          fakes.add(fake);
          return fake;
        },
      );
      addTearDown(host2.dispose);
      await host2.register('/app/sw.js', scope: '/app/');
      await host2.update('https://example.test/app/');
      expect(loaderCalls, 2);

      // unregister terminates all versions and removes the registration.
      expect(await host.unregister('https://example.test/'), isTrue);
      expect(fakes[1].disposed, isTrue);
      expect(host.registrations, isEmpty);
      expect(await host.interceptFetch('/api'), isNull);
      expect(await host.unregister('https://example.test/'), isFalse);
    });

    test('install-time skipWaiting activates immediately over active', () async {
      final fakes = <FakeServiceWorkerRuntime>[];
      final host = ServiceWorkerHost(
        baseUrl: 'https://example.test/',
        scriptLoader: (_) async => '// source',
        runtimeFactory: () {
          final index = fakes.length;
          final fake = FakeServiceWorkerRuntime();
          fake.onInstall = (event) async {
            if (index == 1) {
              event.skipWaiting();
              event.waitUntil(Future<void>.delayed(
                const Duration(milliseconds: 5),
                () {},
              ));
            }
          };
          fake.onFetch = (event) {
            event.respondWith(
                ServiceWorkerFetchResponse(body: 'version-${index + 1}'));
          };
          fakes.add(fake);
          return fake;
        },
      );
      addTearDown(host.dispose);

      await host.register('/sw.js', scope: '/');
      final updated = await host.register('/sw.js', scope: '/');
      expect(updated.state, ServiceWorkerState.activated);
      expect(updated.hasWaiting, isFalse);
      expect(fakes[0].disposed, isTrue);
      expect((await host.interceptFetch('/x'))!.body, 'version-2');
    });

    test('failed update keeps the existing active worker', () async {
      final fakes = <FakeServiceWorkerRuntime>[];
      final host = ServiceWorkerHost(
        baseUrl: 'https://example.test/',
        scriptLoader: (_) async => '// source',
        runtimeFactory: () {
          final index = fakes.length;
          final fake = FakeServiceWorkerRuntime();
          if (index == 1) {
            fake.onInstall = (event) {
              event.waitUntil(Future<void>.delayed(
                const Duration(milliseconds: 5),
                () => throw StateError('bad update'),
              ));
            };
          }
          fake.onFetch = (event) {
            event.respondWith(
                ServiceWorkerFetchResponse(body: 'active-${index + 1}'));
          };
          fakes.add(fake);
          return fake;
        },
      );
      addTearDown(host.dispose);

      await host.register('/sw.js', scope: '/');
      await expectLater(
        host.register('/sw.js', scope: '/'),
        throwsA(isA<ServiceWorkerException>()),
      );
      final reg = host.registrationForScope('https://example.test/')!;
      expect(reg.state, ServiceWorkerState.activated);
      expect(reg.hasWaiting, isFalse);
      expect(fakes[0].disposed, isFalse);
      expect(fakes[1].disposed, isTrue);
      expect((await host.interceptFetch('/x'))!.body, 'active-1');
      expect(await host.skipWaiting(), isNull);
    });

    test('fetch interception scopes requests and resolves responses',
        () async {
      final fakes = <FakeServiceWorkerRuntime>[];
      final host = ServiceWorkerHost(
        baseUrl: 'https://example.test/',
        scriptLoader: (_) async => '// source',
        runtimeFactory: () {
          final fake = FakeServiceWorkerRuntime();
          fake.onFetch = (event) {
            final req = event.request;
            if (req.url.endsWith('/app/data')) {
              event.respondWith(ServiceWorkerFetchResponse(
                status: 201,
                statusText: 'Created',
                headers: <String, String>{'X-SW': 'yes'},
                body: 'hello ${req.method}',
              ));
            } else if (req.url.endsWith('/app/async')) {
              event.respondWith(Future<ServiceWorkerFetchResponse>.delayed(
                const Duration(milliseconds: 5),
                () => ServiceWorkerFetchResponse(body: 'async-body'),
              ));
            } else if (req.url.endsWith('/app/boom')) {
              throw StateError('handler crashed');
            }
          };
          fakes.add(fake);
          return fake;
        },
      );
      addTearDown(host.dispose);

      await host.register('/app/sw.js', scope: '/app/');

      final response = await host.interceptFetch(
        '/app/data',
        method: 'post',
        headers: const <String, String>{'x-req': '1'},
        body: 'payload',
        clientId: 'c1',
      );
      expect(response, isNotNull);
      expect(response!.status, 201);
      expect(response.statusText, 'Created');
      expect(response.headers['x-sw'], 'yes');
      expect(response.header('X-SW'), 'yes');
      expect(response.body, 'hello POST');
      expect(response.bytes, isA<Uint8List>());

      final request = fakes.single.fetchEvents.single.request;
      expect(request.url, 'https://example.test/app/data');
      expect(request.method, 'POST');
      expect(request.headers['x-req'], '1');
      expect(request.body, 'payload');
      expect(request.clientId, 'c1');

      expect((await host.interceptFetch('/app/async'))!.body, 'async-body');
      expect(await host.interceptFetch('/app/boom'), isNull);
      expect(await host.interceptFetch('/outside'), isNull);
      expect(await host.interceptFetch('https://other.test/app/data'), isNull);
    });

    test('client and Service Worker postMessage delivery', () async {
      final fakes = <FakeServiceWorkerRuntime>[];
      final host = ServiceWorkerHost(
        baseUrl: 'https://example.test/',
        scriptLoader: (_) async => '// source',
        runtimeFactory: () {
          final fake = FakeServiceWorkerRuntime();
          fake.onMessage = (event) {
            final data = event.data as Map;
            event.reply(<String, Object?>{
              'ack': data['hello'],
              'client': event.source?.id,
            });
          };
          fakes.add(fake);
          return fake;
        },
      );
      addTearDown(host.dispose);
      await host.register('/sw.js', scope: '/');

      final received = <Object?>[];
      final fromScopes = <String?>[];
      final client = ServiceWorkerClient(
        id: 'c1',
        url: 'https://example.test/page',
        onMessage: (data, {from}) {
          received.add(data);
          fromScopes.add(from);
        },
      );
      host.addClient(client);
      expect(host.clients.keys, contains('c1'));

      final streamMessages = <ServiceWorkerClientMessage>[];
      final subscription = host.clientMessages.listen(streamMessages.add);
      addTearDown(subscription.cancel);

      expect(
        await host.postMessageToServiceWorker(
          <String, Object?>{'hello': 'sw'},
          clientId: 'c1',
        ),
        isTrue,
      );
      expect(fakes.single.messageEvents, hasLength(1));
      expect(fakes.single.messageEvents.single.source!.id, 'c1');
      expect(received, hasLength(1));
      expect(received.single, <String, Object?>{'ack': 'sw', 'client': 'c1'});
      expect(fromScopes.single, 'https://example.test/');
      await Future<void>.delayed(Duration.zero);
      expect(streamMessages, hasLength(1));
      expect(streamMessages.single.clientId, 'c1');
      expect(streamMessages.single.fromScope, 'https://example.test/');

      expect(host.postMessageToClients(<String, Object?>{'broadcast': true}), 1);
      expect(received, hasLength(2));
      expect(received.last, <String, Object?>{'broadcast': true});
      expect(host.postMessageToClient('missing', 'x'), isFalse);
      expect(host.removeClient('c1'), isTrue);
      expect(host.postMessageToClient('c1', 'x'), isFalse);
    });

    test('caches hook is optional and exposed from the active runtime', () async {
      final fakes = <FakeServiceWorkerRuntime>[];
      final host = ServiceWorkerHost(
        baseUrl: 'https://example.test/',
        scriptLoader: (_) async => '// source',
        runtimeFactory: () {
          final fake = FakeServiceWorkerRuntime();
          fake.caches['main'] = <String, Object?>{
            '/cached': <String, Object?>{'status': 200, 'body': 'cached'},
          };
          fakes.add(fake);
          return fake;
        },
      );
      addTearDown(host.dispose);
      expect(await host.cachesSnapshot(), isNull);
      await host.register('/sw.js', scope: '/');
      final snapshot =
          await host.cachesSnapshot(scope: 'https://example.test/');
      expect(snapshot, isNotNull);
      expect(snapshot!['main'], isA<Map>());
      expect((snapshot['main'] as Map)['/cached'], isA<Map>());
    });

    test('BrowserEngine runtime integrates when the engine supports SW',
        () async {
      BrowserEngine? engine;
      try {
        engine = BrowserEngine.open();
      } catch (_) {
        return;
      }
      addTearDown(engine.dispose);
      if (!engine.supportsServiceWorker) return;

      final host = ServiceWorkerHost(
        baseUrl: 'https://example.test/',
        runtimeFactory: () =>
            BrowserEngineServiceWorkerRuntime(engine: engine),
      );
      addTearDown(host.dispose);

      final registration = await host.register(
        'sw.js',
        source: r'''
          self.addEventListener('fetch', function(e) {
            e.respondWith(new Response('from-engine', {
              status: 203,
              headers: { 'x-sw': 'engine' }
            }));
          });
        ''',
      );
      expect(registration.state, ServiceWorkerState.activated);
      final response = await host.interceptFetch('/api');
      expect(response, isNotNull);
      expect(response!.status, 203);
      expect(response.header('x-sw'), 'engine');
      expect(response.body, 'from-engine');
    });
  });

  group('ServiceWorkerIsolateHost', () {
    const swSource = r'''
      var log = [];
      self.addEventListener('install', function(e) {
        log.push('install-start');
        self.skipWaiting();
        e.waitUntil(new Promise(function(resolve) {
          setTimeout(function() { log.push('install-wait-done'); resolve(); }, 10);
        }));
      });
      self.addEventListener('activate', function(e) {
        log.push('activate-start');
        e.waitUntil(self.clients.claim());
        e.waitUntil(new Promise(function(resolve) {
          setTimeout(function() { log.push('activate-wait-done'); resolve(); }, 5);
        }));
      });
      self.addEventListener('fetch', function(e) {
        log.push('fetch:' + e.request.method + ':' + e.request.url);
        if (e.request.url.indexOf('/state') >= 0) {
          e.respondWith(new Response(JSON.stringify({ log: log }), {
            status: 200,
            headers: { 'content-type': 'application/json', 'x-log-count': String(log.length) }
          }));
        } else if (e.request.url.indexOf('/echo') >= 0) {
          var hdr = (e.request.headers && e.request.headers.get) ? e.request.headers.get('x-test') : null;
          e.respondWith(new Response(JSON.stringify({
            method: e.request.method,
            header: hdr,
            body: e.request.body
          }), {
            status: 201,
            headers: { 'x-sw': 'isolate' }
          }));
        } else if (e.request.url.indexOf('/delayed') >= 0) {
          e.respondWith(new Promise(function(resolve) {
            setTimeout(function() { resolve(new Response('delayed-body', { status: 202 })); }, 5);
          }));
        }
      });
      self.addEventListener('message', function(e) {
        e.waitUntil(Promise.resolve().then(function() {
          if (e.source && e.source.postMessage) {
            e.source.postMessage({ echo: e.data, client: e.source.id });
          }
        }));
      });
    ''';

    test('offline fallback requires the explicit flag and serves fallback',
        () async {
      final disabled = ServiceWorkerIsolateHost(
        scriptUrl: 'https://example.test/sw.js',
        source: '// source',
        options: const ServiceWorkerIsolateOptions(
          forceOfflineFallback: true,
          offlineFallback: false,
        ),
      );
      await expectLater(
        disabled.start(),
        throwsA(isA<ServiceWorkerIsolateException>()
            .having((e) => e.code, 'code', 'ENGINE_UNAVAILABLE')),
      );
      await disabled.done.timeout(const Duration(seconds: 3));

      final host = ServiceWorkerIsolateHost(
        scriptUrl: 'https://example.test/sw.js',
        scope: 'https://example.test/app/',
        source: '// source',
        options: const ServiceWorkerIsolateOptions(
          name: 'sw-fallback',
          offlineFallback: true,
          forceOfflineFallback: true,
          offlineFallbackStatus: 503,
          offlineFallbackBody: 'offline-body',
          offlineFallbackHeaders: <String, String>{
            'content-type': 'text/plain',
            'x-mode': 'offline',
          },
        ),
      );
      addTearDown(host.dispose);
      final events = <ServiceWorkerIsolateEventType>[];
      final subscription = host.events.listen((e) => events.add(e.type));
      addTearDown(subscription.cancel);

      await host.start();
      expect(host.isFallback, isTrue);
      expect(host.isRunning, isFalse);
      final install = await host.install();
      expect(install.skipWaiting, isFalse);
      expect(host.state, ServiceWorkerState.installed);
      await host.activate();
      expect(host.state, ServiceWorkerState.activated);

      final response = await host.fetch('/app/missing');
      expect(response, isNotNull);
      expect(response!.status, 503);
      expect(response.body, 'offline-body');
      expect(response.headers['x-mode'], 'offline');
      expect(await host.postMessage(<String, Object?>{'x': 1}), isFalse);
      await Future<void>.delayed(Duration.zero);

      expect(events, contains(ServiceWorkerIsolateEventType.fallback));
      expect(events, contains(ServiceWorkerIsolateEventType.ready));
      expect(events, contains(ServiceWorkerIsolateEventType.install));
      expect(events, contains(ServiceWorkerIsolateEventType.activate));
      expect(events, contains(ServiceWorkerIsolateEventType.fetch));

      await host.dispose();
      expect(host.isClosed, isTrue);
      expect(await host.fetch('/app/missing'), isNull);
      await expectLater(host.done, completes);
    });

    test('real isolate lifecycle, waitUntil, fetch respondWith, message, terminate',
        () async {
      try {
        final probe = BrowserEngine.open();
        probe.dispose();
      } catch (_) {
        return;
      }

      final host = ServiceWorkerIsolateHost(
        scriptUrl: 'https://example.test/app/sw.js',
        scope: 'https://example.test/app/',
        source: swSource,
        options: const ServiceWorkerIsolateOptions(
          name: 'sw-real-1',
          startupTimeout: Duration(seconds: 10),
          shutdownGrace: Duration(milliseconds: 20),
          lifecycleTimeout: Duration(seconds: 5),
        ),
      );
      addTearDown(() async {
        if (!host.isClosed) await host.dispose();
      });
      final events = <ServiceWorkerIsolateEvent>[];
      final eventSub = host.events.listen(events.add);
      final clientMessages = <ServiceWorkerIsolateClientMessage>[];
      final clientSub = host.clientMessages.listen(clientMessages.add);
      addTearDown(eventSub.cancel);
      addTearDown(clientSub.cancel);

      await host.start();
      expect(host.isRunning, isTrue);
      expect(host.isFallback, isFalse);
      expect(host.resolvedScriptUrl, 'https://example.test/app/sw.js');
      expect(host.resolvedScope, 'https://example.test/app/');

      final install = await host.install();
      expect(install.skipWaiting, isTrue);
      expect(host.state, ServiceWorkerState.installed);
      final activate = await host.activate();
      expect(activate.clientsClaimed, isTrue);
      expect(host.state, ServiceWorkerState.activated);
      await Future<void>.delayed(Duration.zero);

      expect(
        events.where((e) => e.type == ServiceWorkerIsolateEventType.skipWaiting),
        isNotEmpty,
      );
      expect(
        events.where((e) => e.type == ServiceWorkerIsolateEventType.clientsClaim),
        isNotEmpty,
      );

      // waitUntil ordering: install wait resolves before activate starts and
      // activate wait resolves before fetch observes the log.
      final stateResponse =
          await host.fetch('https://example.test/app/state');
      expect(stateResponse, isNotNull);
      expect(stateResponse!.status, 200);
      expect(stateResponse.headers['content-type'], 'application/json');
      expect(stateResponse.headers['x-log-count'], isNotNull);
      final stateJson = jsonDecode(stateResponse.body) as Map<String, dynamic>;
      final log = (stateJson['log'] as List).cast<String>();
      expect(log.indexOf('install-start'), greaterThanOrEqualTo(0));
      expect(log.indexOf('install-wait-done'),
          greaterThan(log.indexOf('install-start')));
      expect(log.indexOf('activate-start'),
          greaterThan(log.indexOf('install-wait-done')));
      expect(log.indexOf('activate-wait-done'),
          greaterThan(log.indexOf('activate-start')));

      // fetch respondWith captures request URL/method/headers and response
      // status/headers/body.
      final echo = await host.fetch(
        'https://example.test/app/echo',
        method: 'post',
        headers: const <String, String>{'x-test': 'abc'},
        body: 'payload-1',
      );
      expect(echo, isNotNull);
      expect(echo!.status, 201);
      expect(echo.headers['x-sw'], 'isolate');
      final echoJson = jsonDecode(echo.body) as Map<String, dynamic>;
      expect(echoJson['method'], 'POST');
      expect(echoJson['header'], 'abc');
      expect(echoJson['body'], 'payload-1');

      // respondWith may resolve asynchronously via a timer-backed Promise.
      final delayed = await host.fetch('https://example.test/app/delayed');
      expect(delayed, isNotNull);
      expect(delayed!.status, 202);
      expect(delayed.body, 'delayed-body');

      // Handler without respondWith falls back to the network (null).
      expect(await host.fetch('https://example.test/app/unhandled?x=1'),
          isNull);

      // Client -> worker postMessage with event.source.postMessage reply.
      host.addClient(ServiceWorkerClient(
        id: 'c1',
        url: 'https://example.test/app/page',
      ));
      await Future<void>.delayed(Duration.zero);
      expect(
        await host.postMessage(
          <String, Object?>{'hello': 'sw'},
          clientId: 'c1',
        ),
        isTrue,
      );
      await Future<void>.delayed(Duration.zero);
      expect(clientMessages, hasLength(1));
      expect(clientMessages.single.clientId, 'c1');
      expect(clientMessages.single.data, <String, Object?>{
        'echo': <String, Object?>{'hello': 'sw'},
        'client': 'c1',
      });

      // Graceful termination closes the host and stops further fetches.
      await host.dispose();
      expect(host.isClosed, isTrue);
      expect(host.isRunning, isFalse);
      expect(host.state, ServiceWorkerState.redundant);
      await host.done.timeout(const Duration(seconds: 3));
      expect(await host.fetch('https://example.test/app/echo'), isNull);
      expect(await host.postMessage('ignored'), isFalse);
    });

    test('isolate install waitUntil rejection marks host redundant', () async {
      try {
        final probe = BrowserEngine.open();
        probe.dispose();
      } catch (_) {
        return;
      }
      final host = ServiceWorkerIsolateHost(
        scriptUrl: 'https://example.test/sw.js',
        source: r'''
          self.addEventListener('install', function(e) {
            e.waitUntil(Promise.reject(new Error('install-rejected')));
          });
        ''',
        options: const ServiceWorkerIsolateOptions(
          name: 'sw-reject',
          startupTimeout: Duration(seconds: 10),
          shutdownGrace: Duration(milliseconds: 20),
          lifecycleTimeout: Duration(seconds: 5),
        ),
      );
      addTearDown(() async {
        if (!host.isClosed) await host.dispose();
      });
      await host.start();
      await expectLater(
        host.install(),
        throwsA(isA<ServiceWorkerIsolateException>()
            .having((e) => e.message, 'message', contains('install-rejected'))),
      );
      expect(host.state, ServiceWorkerState.redundant);
    });

    test('bridges ServiceWorkerHost lifecycle, fetch and client messages',
        () async {
      try {
        final probe = BrowserEngine.open();
        probe.dispose();
      } catch (_) {
        return;
      }
      final states = <ServiceWorkerState>[];
      final hostWithStates = ServiceWorkerHost(
        baseUrl: 'https://example.test/',
        scriptLoader: (_) async => swSource,
        runtimeFactory: () => ServiceWorkerIsolateRuntime(
          options: const ServiceWorkerIsolateOptions(
            name: 'sw-bridge-2',
            startupTimeout: Duration(seconds: 10),
            shutdownGrace: Duration(milliseconds: 20),
            lifecycleTimeout: Duration(seconds: 5),
          ),
        ),
        onRegistrationChanged: (registration) => states.add(registration.state),
      );
      addTearDown(hostWithStates.dispose);

      final registration =
          await hostWithStates.register('/app/sw.js', scope: '/app/');
      expect(registration.state, ServiceWorkerState.activated);
      expect(states, <ServiceWorkerState>[
        ServiceWorkerState.installing,
        ServiceWorkerState.installed,
        ServiceWorkerState.activating,
        ServiceWorkerState.activated,
      ]);

      final response = await hostWithStates.interceptFetch(
        '/app/echo',
        method: 'POST',
        headers: const <String, String>{'x-test': 'bridged'},
        body: 'via-host',
      );
      expect(response, isNotNull);
      expect(response!.status, 201);
      expect(response.headers['x-sw'], 'isolate');
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      expect(body['method'], 'POST');
      expect(body['header'], 'bridged');
      expect(body['body'], 'via-host');

      final received = <Object?>[];
      final fromScopes = <String?>[];
      hostWithStates.addClient(ServiceWorkerClient(
        id: 'c1',
        url: 'https://example.test/app/page',
        onMessage: (data, {from}) {
          received.add(data);
          fromScopes.add(from);
        },
      ));
      expect(
        await hostWithStates.postMessageToServiceWorker(
          <String, Object?>{'hello': 'host'},
          clientId: 'c1',
        ),
        isTrue,
      );
      await Future<void>.delayed(Duration.zero);
      expect(received, hasLength(1));
      expect(received.single, <String, Object?>{
        'echo': <String, Object?>{'hello': 'host'},
        'client': 'c1',
      });
      expect(fromScopes.single, 'https://example.test/app/');

      expect(await hostWithStates.unregister('https://example.test/app/'),
          isTrue);
      expect(hostWithStates.registrations, isEmpty);
      expect(await hostWithStates.interceptFetch('/app/echo'), isNull);
    });
  });
}
