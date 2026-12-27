import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/workers/isolate_worker.dart';
import 'package:rust_browser/workers/service_worker_isolate_host.dart';
import 'package:rust_browser/workers/worker_protocol.dart';

Future<Object?> _nextMessage(IsolateWorker worker) {
  final completer = Completer<Object?>();
  late StreamSubscription<Object?> sub;
  sub = worker.messages.listen((message) {
    if (!completer.isCompleted) completer.complete(message);
    sub.cancel();
  });
  return completer.future;
}

Future<void> _waitForReplies(
  List<Object?> replies,
  int count, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final watch = Stopwatch()..start();
  while (replies.length < count) {
    if (watch.elapsed > timeout) {
      fail('Timed out waiting for $count replies (got ${replies.length})');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

bool _engineAvailable() {
  try {
    final probe = BrowserEngine.open();
    probe.dispose();
    return true;
  } catch (_) {
    return false;
  }
}

void main() {
  group('worker transport performance primitives', () {
    test('binary transport avoids base64 and uses transferable bytes', () {
      final bytes = Uint8List.fromList(
        List<int>.generate(64 * 1024, (i) => i & 0xFF),
      );
      final request = WorkerRequest(
        id: 1,
        type: 'postMessage',
        payload: <String, Object?>{'bin': bytes, 'n': 7},
      );
      final frame = encodeWorkerRequestTransportFrame(request);
      expect(isWorkerTransportFrame(frame), isTrue);
      expect(isWorkerRequestFrame(frame), isTrue);
      expect(frame['binary'], 1);

      final body = Map<String, Object?>.from(frame['body'] as Map);
      final payload = Map<String, Object?>.from(body['payload'] as Map);
      final wrapper = Map<String, Object?>.from(payload['bin'] as Map);
      final marker =
          Map<String, Object?>.from(wrapper[kWorkerBinaryMarker] as Map);
      expect(marker['type'], 'Uint8Array');
      expect(marker['bytes'], isA<TransferableTypedData>());
      expect(marker['length'], bytes.length);
      // No base64 string exists on the host transport path.
      expect(marker.values.whereType<String>().any((s) => s.length > 100),
          isFalse);

      final transport =
          decodeWorkerRequestTransport(frame, maxFrameBytes: 8 * 1024 * 1024);
      expect(transport.binaryCount, 1);
      expect(transport.bytes, greaterThan(bytes.length));
      final decoded = transport.decode();
      final decodedPayload = decoded.payload as Map<String, Object?>;
      final decodedBytes = decodedPayload['bin'] as Uint8List;
      expect(decodedBytes.length, bytes.length);
      expect(decodedBytes[0], 0);
      expect(decodedBytes[65535], 255);
      expect(decodedPayload['n'], 7);

      // A transport frame is also accepted by the public frame decoders
      // (encode a fresh frame because transferable bytes materialize once).
      final frame2 = encodeWorkerRequestTransportFrame(WorkerRequest(
        id: 2,
        type: 'postMessage',
        payload: <String, Object?>{
          'bin': Uint8List.fromList(List<int>.generate(64 * 1024, (i) => i & 0xFF)),
          'n': 7,
        },
      ));
      final compat = decodeWorkerRequestFrame(frame2);
      final compatBytes = (compat.payload as Map<String, Object?>)['bin']
          as Uint8List;
      expect(compatBytes.length, bytes.length);
    });

    test('JS JSON bridge round-trips binary and simple values', () {
      final encoded = encodeWorkerTransportValue(<String, Object?>{
        'text': 'hello',
        'list': <Object?>[1, true, null],
        'bin': Uint8List.fromList(<int>[1, 2, 3, 255]),
      });
      expect(encoded.hasBinary, isTrue);
      expect(encoded.binaryCount, 1);
      final js = workerTransportToJsJson(encoded.value);
      expect(js, contains('"__rbBinary"'));
      expect(js, contains('"type":"Uint8Array"'));
      final parsed = jsonDecode(js);
      final transport = jsonValueToWorkerTransport(parsed);
      final decoded =
          decodeWorkerValueTransport(transport) as Map<String, Object?>;
      expect(decoded['text'], 'hello');
      expect(decoded['list'], <Object?>[1, true, null]);
      expect((decoded['bin'] as Uint8List).toList(), <int>[1, 2, 3, 255]);

      final roundTrip = jsonDecode(jsonEncode(parsed));
      expect(decodeWorkerValue(roundTrip), isA<Map<String, Object?>>());
    });

    test('UTF-8 byte length and metrics snapshots are consistent', () {
      const text = 'héllo \u{1F600} worker';
      expect(workerUtf8ByteLength(text), utf8.encode(text).length);
      expect(workerUtf8ByteLength('a' * 1000), 1000);

      final acc = WorkerMetricsAccumulator()
        ..spawnMs = 12.5
        ..initMs = 4.25
        ..messagesIn = 3
        ..messagesOut = 4
        ..bytesIn = 100
        ..bytesOut = 250
        ..rounds = 2
        ..dropped = 1
        ..framesIn = 3
        ..framesOut = 4
        ..batches = 1
        ..binaryPayloads = 2
        ..fetchRequests = 5;
      final snapshot = acc.snapshot();
      expect(snapshot.spawnMs, 12.5);
      expect(snapshot.initMs, 4.25);
      expect(snapshot.messagesIn, 3);
      expect(snapshot.messagesOut, 4);
      expect(snapshot.bytes, 350);
      expect(snapshot.rounds, 2);
      expect(snapshot.dropped, 1);
      expect(snapshot.toJson()['bytes'], 350);
      acc.reset();
      expect(acc.snapshot().messagesOut, 0);
    });

    test('queue limit records dropped frames without throwing', () async {
      if (!_engineAvailable()) return;
      final worker = IsolateWorker(
        scriptUrl: 'https://perf.test/slow.js',
        source: null,
        scriptLoader: (_) async {
          await Future<void>.delayed(const Duration(milliseconds: 120));
          return 'self.onmessage = function(e) { self.postMessage(e.data); };';
        },
        options: const WorkerOptions(
          name: 'perf-queue',
          startupTimeout: Duration(seconds: 10),
          shutdownGrace: Duration(milliseconds: 20),
          maxQueuedMessages: 2,
        ),
      );
      addTearDown(() async {
        if (!worker.isClosed) await worker.dispose();
      });
      final replies = <Object?>[];
      final sub = worker.messages.listen(replies.add);
      final startFuture = worker.start();
      worker.postMessage(1);
      worker.postMessage(2);
      worker.postMessage(3);
      worker.postMessage(4);
      await startFuture;
      await _waitForReplies(replies, 2);
      expect(replies, <Object?>[1, 2]);
      final metrics = worker.metrics;
      expect(metrics.messagesOut, 2);
      expect(metrics.dropped, 2);
      await sub.cancel();
      await worker.dispose();
    });
  });

  group('IsolateWorker performance', () {
    test('startup, 100 message burst, binary payload and dispose metrics',
        () async {
      if (!_engineAvailable()) return;
      final baselineIsolates = IsolateWorker.activeIsolateCount;
      const source = r'''
        var count = 0;
        self.onmessage = function(ev) {
          count++;
          self.postMessage({ echo: ev.data, count: count });
        };
      ''';
      final worker = IsolateWorker(
        scriptUrl: 'https://perf.test/worker.js',
        source: source,
        options: const WorkerOptions(
          name: 'perf-worker',
          startupTimeout: Duration(seconds: 10),
          shutdownGrace: Duration(milliseconds: 20),
        ),
      );
      addTearDown(() async {
        if (!worker.isClosed) await worker.dispose();
      });

      final startupWatch = Stopwatch()..start();
      await worker.start();
      startupWatch.stop();
      expect(startupWatch.elapsed, lessThan(const Duration(seconds: 15)));
      final startup = worker.metrics;
      expect(startup.spawnMs, greaterThan(0));
      expect(startup.initMs, greaterThan(0));
      expect(startup.dropped, 0);

      final replies = <Object?>[];
      final sub = worker.messages.listen(replies.add);
      addTearDown(sub.cancel);

      // 100 pipelined message round-trips should coalesce into a handful of
      // isolate batches instead of 100 cross-isolate round-trips.
      final burstWatch = Stopwatch()..start();
      for (var i = 0; i < 100; i++) {
        worker.postMessage(<String, Object?>{'i': i});
      }
      await _waitForReplies(replies, 100);
      burstWatch.stop();
      for (var i = 0; i < 100; i++) {
        final reply = replies[i] as Map;
        expect((reply['echo'] as Map)['i'], i);
        expect(reply['count'], i + 1);
      }
      final burst = worker.metrics;
      expect(burst.messagesOut, 100);
      expect(burst.messagesIn, 100);
      expect(burst.framesOut, 100);
      expect(burst.framesIn, 100);
      expect(burst.bytesOut, greaterThan(0));
      expect(burst.bytesIn, greaterThan(0));
      expect(burst.rounds, lessThan(30),
          reason: '100 messages should batch, not take 100 rounds');
      expect(burst.batches, greaterThanOrEqualTo(2));
      expect(burst.dropped, 0);

      // Binary payload uses the raw-bytes/transferable path.
      final binary = Uint8List.fromList(
        List<int>.generate(40 * 1024, (i) => (i * 7) & 0xFF),
      );
      worker.postMessage(<String, Object?>{'bin': binary});
      await _waitForReplies(replies, 101);
      final binaryReply = replies[100] as Map;
      final echoed = (binaryReply['echo'] as Map)['bin'] as Uint8List;
      expect(echoed.length, binary.length);
      expect(echoed[0], binary[0]);
      expect(echoed[binary.length - 1], binary[binary.length - 1]);
      final afterBinary = worker.metrics;
      expect(afterBinary.binaryPayloads, greaterThanOrEqualTo(2));
      expect(afterBinary.messagesIn, 101);
      expect(afterBinary.bytes, greaterThan(burst.bytes));

      expect(burstWatch.elapsed, lessThan(const Duration(seconds: 15)));

      await worker.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(worker.isClosed, isTrue);
      expect(IsolateWorker.activeIsolateCount, baselineIsolates);
      worker.postMessage('ignored-after-close');
      expect(worker.metrics.dropped, greaterThanOrEqualTo(1));
    });
  });

  group('IsolateWorkerPool', () {
    test('warm acquire fast path reuses isolate but resets realm', () async {
      if (!_engineAvailable()) return;
      final baselineIsolates = IsolateWorker.activeIsolateCount;
      final pool = IsolateWorkerPool(
        maxWorkers: 1,
        options: const WorkerOptions(
          name: 'perf-pool',
          startupTimeout: Duration(seconds: 10),
          shutdownGrace: Duration(milliseconds: 20),
        ),
      );
      addTearDown(() async {
        if (!pool.isDisposed) await pool.dispose();
      });

      final warmWatch = Stopwatch()..start();
      await pool.warmUp();
      warmWatch.stop();
      expect(pool.idleCount, 1);
      expect(pool.spawnedIsolates, 1);
      expect(pool.openIsolateCount, 1);
      expect(pool.reuseCount, 0);

      final acquireWatch = Stopwatch()..start();
      final first = await pool.acquire(
        scriptUrl: 'https://perf.test/pool.js',
        source: r'''
          globalThis.leakedGlobal = 42;
          Array.prototype.__leakedProto = 1;
          self.onmessage = function(e) {
            self.postMessage({ leaked: globalThis.leakedGlobal, echo: e.data });
          };
        ''',
      );
      acquireWatch.stop();
      expect(acquireWatch.elapsed, lessThan(const Duration(seconds: 15)));
      expect(first.metrics.spawnMs, greaterThan(0));
      expect(first.metrics.initMs, greaterThan(0));
      final firstReply = _nextMessage(first);
      first.postMessage('one');
      final firstData = await firstReply.timeout(const Duration(seconds: 5));
      expect(firstData, <String, Object?>{
        'leaked': 42,
        'echo': 'one',
      });
      await first.dispose();
      expect(first.isClosed, isTrue);
      await pool.waitForWarm().timeout(const Duration(seconds: 15));
      expect(pool.idleCount, 1);
      expect(pool.spawnedIsolates, 1);
      expect(pool.reuseCount, 0);

      final reuseWatch = Stopwatch()..start();
      final second = await pool.acquire(
        scriptUrl: 'https://perf.test/pool.js',
        source: r'''
          self.onmessage = function(e) {
            self.postMessage({
              globalLeak: typeof globalThis.leakedGlobal,
              protoLeak: typeof [].__leakedProto,
              echo: e.data
            });
          };
        ''',
      );
      reuseWatch.stop();
      expect(pool.reuseCount, 1);
      expect(pool.spawnedIsolates, 1,
          reason: 'the second job should reuse the warmed isolate');
      final secondReply = _nextMessage(second);
      second.postMessage('two');
      final secondData = await secondReply.timeout(const Duration(seconds: 5));
      expect(secondData, <String, Object?>{
        'globalLeak': 'undefined',
        'protoLeak': 'undefined',
        'echo': 'two',
      });
      await second.dispose();
      await pool.waitForWarm().timeout(const Duration(seconds: 15));

      final poolMetrics = pool.metrics;
      expect(poolMetrics.messagesOut, greaterThanOrEqualTo(2));
      expect(poolMetrics.messagesIn, greaterThanOrEqualTo(2));
      expect(poolMetrics.bytes, greaterThan(0));
      expect(poolMetrics.dropped, 0);
      expect(reuseWatch.elapsed, lessThan(const Duration(seconds: 15)));

      await pool.dispose();
      expect(pool.isDisposed, isTrue);
      expect(pool.idleCount, 0);
      expect(pool.activeCount, 0);
      expect(pool.openIsolateCount, 0);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(IsolateWorker.activeIsolateCount, baselineIsolates);
    });
  });

  group('ServiceWorkerIsolateHost performance', () {
    test('fetch burst metrics, binary response and clean dispose', () async {
      if (!_engineAvailable()) return;
      const source = r'''
        self.addEventListener('install', function(e) {});
        self.addEventListener('activate', function(e) {});
        self.addEventListener('fetch', function(e) {
          if (e.request.url.indexOf('/bin') >= 0) {
            e.respondWith(new Response(
              new Uint8Array([0, 1, 2, 254, 255]),
              { status: 200 }
            ));
            return;
          }
          var parts = e.request.url.split('/');
          var last = parts[parts.length - 1];
          e.respondWith(new Response('burst-' + last, { status: 200 }));
        });
      ''';
      final host = ServiceWorkerIsolateHost(
        scriptUrl: 'https://perf.test/sw.js',
        scope: 'https://perf.test/',
        source: source,
        options: const ServiceWorkerIsolateOptions(
          name: 'perf-sw',
          startupTimeout: Duration(seconds: 10),
          shutdownGrace: Duration(milliseconds: 20),
          lifecycleTimeout: Duration(seconds: 5),
        ),
      );
      addTearDown(() async {
        if (!host.isClosed) await host.dispose();
      });

      final startupWatch = Stopwatch()..start();
      await host.start();
      startupWatch.stop();
      expect(startupWatch.elapsed, lessThan(const Duration(seconds: 15)));
      expect(host.metrics.spawnMs, greaterThan(0));
      expect(host.metrics.initMs, greaterThan(0));
      await host.install();
      await host.activate();

      final burstWatch = Stopwatch()..start();
      for (var i = 0; i < 30; i++) {
        final response = await host.fetch('https://perf.test/item/$i');
        expect(response, isNotNull);
        expect(response!.status, 200);
        expect(response.body, 'burst-$i');
      }
      burstWatch.stop();
      expect(burstWatch.elapsed, lessThan(const Duration(seconds: 15)));
      final burst = host.metrics;
      expect(burst.fetchRequests, greaterThanOrEqualTo(30));
      expect(burst.messagesOut, greaterThanOrEqualTo(30));
      expect(burst.messagesIn, greaterThanOrEqualTo(30));
      expect(burst.framesOut, greaterThanOrEqualTo(30));
      expect(burst.bytesOut, greaterThan(0));
      expect(burst.bytesIn, greaterThan(0));
      expect(burst.rounds, greaterThan(0));
      expect(burst.dropped, 0);

      final binaryResponse = await host.fetch('https://perf.test/bin');
      expect(binaryResponse, isNotNull);
      expect(binaryResponse!.status, 200);
      expect(binaryResponse.bodyBytes?.toList(), <int>[0, 1, 2, 254, 255]);
      expect(host.metrics.binaryPayloads, greaterThanOrEqualTo(1));

      // Concurrent cache snapshot requests coalesce into one round-trip.
      final snapshotA = host.cachesSnapshot();
      final snapshotB = host.cachesSnapshot();
      expect(identical(snapshotA, snapshotB), isTrue);
      await Future.wait(<Future<Object?>>[snapshotA, snapshotB]);

      await host.dispose();
      expect(host.isClosed, isTrue);
      expect(host.isRunning, isFalse);
      await host.done.timeout(const Duration(seconds: 3));
      expect(await host.fetch('https://perf.test/item/after-dispose'), isNull);
    });
  });
}
