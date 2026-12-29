import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/net/dns.dart';
import 'package:rust_browser/net/doh.dart';
import 'package:rust_browser/net/net_config.dart';
import 'package:rust_browser/net/page_loader.dart';

List<int> _base64UrlDecodeNoPad(String text) {
  final padded = text.padRight((text.length + 3) & ~3, '=');
  return base64Url.decode(padded);
}

List<int> _u16(int v) => [(v >> 8) & 0xff, v & 0xff];
List<int> _u32(int v) => [
      (v >> 24) & 0xff,
      (v >> 16) & 0xff,
      (v >> 8) & 0xff,
      v & 0xff,
    ];

bool _opensslAvailable() {
  try {
    final r = Process.runSync('openssl', ['version']);
    return r.exitCode == 0;
  } catch (_) {
    return false;
  }
}

class _MemoryDotConnection implements DotConnection {
  final StreamController<List<int>> _incoming =
      StreamController<List<int>>();
  _MemoryDotConnection? peer;
  bool _closed = false;

  @override
  Stream<List<int>> get stream => _incoming.stream;

  @override
  void add(List<int> data) {
    if (peer == null || peer!._closed) return;
    if (!peer!._incoming.isClosed) {
      peer!._incoming.add(List<int>.from(data));
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _incoming.close();
    } catch (_) {}
    final other = peer;
    if (other != null && !other._closed) {
      other._closed = true;
      try {
        await other._incoming.close();
      } catch (_) {}
    }
  }
}

({_MemoryDotConnection client, _MemoryDotConnection server}) _dotPair() {
  final a = _MemoryDotConnection();
  final b = _MemoryDotConnection();
  a.peer = b;
  b.peer = a;
  return (client: a, server: b);
}

void main() {
  group('DNS wire format', () {
    test('encodes and decodes queries with flags, id and EDNS OPT', () {
      final query = DnsMessage.query(
        'Example.COM',
        type: DnsRecordType.aaaa,
        id: 0x1234,
        ednsUdpSize: 1232,
      );
      final wire = query.encode();
      final decoded = DnsMessage.decode(wire);
      expect(decoded.id, 0x1234);
      expect(decoded.isResponse, isFalse);
      expect(decoded.recursionDesired, isTrue);
      expect(decoded.questions, hasLength(1));
      expect(decoded.questions.first.name, 'Example.COM');
      expect(decoded.questions.first.type, DnsRecordType.aaaa);
      expect(decoded.additionals, hasLength(1));
      expect(decoded.additionals.first.type, DnsRecordType.opt);
      expect(decoded.additionals.first.rclass, 1232);
      expect(decoded.truncated, isFalse);
      expect(decoded.rcode, 0);
    });

    test('round-trips A, AAAA, CNAME, TXT and HTTPS records', () {
      final query = DnsMessage.query('www.example.test', id: 0xbeef);
      final httpsRecord = DnsHttpsRecord(
        priority: 1,
        target: '.',
        params: [
          DnsSvcParam(
            DnsSvcParam.keyAlpn,
            [
              2, ...utf8.encode('h3'),
              2, ...utf8.encode('h2'),
            ],
          ),
          DnsSvcParam(DnsSvcParam.keyNoDefaultAlpn, const []),
          DnsSvcParam(DnsSvcParam.keyPort, _u16(8443)),
          DnsSvcParam(
            DnsSvcParam.keyIpv4Hint,
            [93, 184, 216, 34, 1, 1, 1, 1],
          ),
          DnsSvcParam(
            DnsSvcParam.keyIpv6Hint,
            List<int>.generate(16, (i) => i),
          ),
          DnsSvcParam(DnsSvcParam.keyEch, [0xaa, 0xbb, 0xcc]),
        ],
      );
      final response = DnsMessage.response(
        query,
        authoritative: true,
        answers: [
          DnsRecord.cname('www.example.test', 'cdn.example.test'),
          DnsRecord.a('cdn.example.test', '203.0.113.10', ttl: 120),
          DnsRecord.aaaa('cdn.example.test', '2001:db8::10', ttl: 90),
          DnsRecord.txt('txt.example.test', ['hello', 'world']),
          DnsRecord.https('example.test', httpsRecord, ttl: 60),
        ],
      );
      final decoded = DnsMessage.decode(response.encode());
      expect(decoded.isResponse, isTrue);
      expect(decoded.authoritative, isTrue);
      expect(decoded.recursionDesired, isTrue);
      expect(decoded.recursionAvailable, isTrue);
      expect(decoded.id, 0xbeef);
      expect(decoded.questions.first.name, 'www.example.test');
      expect(decoded.answers, hasLength(5));

      final cname = decoded.answers[0];
      expect(cname.type, DnsRecordType.cname);
      expect(cname.domainName, 'cdn.example.test');

      final a = decoded.answers[1];
      expect(a.type, DnsRecordType.a);
      expect(a.address?.address, '203.0.113.10');
      expect(a.ttl, 120);

      final aaaa = decoded.answers[2];
      expect(aaaa.type, DnsRecordType.aaaa);
      expect(aaaa.address?.address, '2001:db8::10');

      final txt = decoded.answers[3];
      expect(txt.type, DnsRecordType.txt);
      expect(txt.textChunks, ['hello', 'world']);

      final https = decoded.answers[4];
      expect(https.type, DnsRecordType.https);
      final parsedHttps = https.https!;
      expect(parsedHttps.priority, 1);
      expect(parsedHttps.target, '.');
      expect(parsedHttps.alpn, ['h3', 'h2']);
      expect(parsedHttps.noDefaultAlpn, isTrue);
      expect(parsedHttps.port, 8443);
      expect(parsedHttps.ipv4Hints.map((a) => a.address),
          ['93.184.216.34', '1.1.1.1']);
      expect(parsedHttps.ipv6Hints.single.address,
          '1:203:405:607:809:a0b:c0d:e0f');
      expect(parsedHttps.ech, [0xaa, 0xbb, 0xcc]);
      expect(decoded.minAnswerTtl, 60);
      expect(decoded.recordsOfType(DnsRecordType.a), hasLength(1));
      expect(a.toJson()['address'], '203.0.113.10');
    });

    test('decodes compressed names and rejects malformed messages', () {
      // Header + question www.example.com A IN + two answers using pointers.
      final bytes = <int>[
        ..._u16(0x0102), ..._u16(0x8180), ..._u16(1), ..._u16(2),
        ..._u16(0), ..._u16(0),
        // question at offset 12
        3, ...utf8.encode('www'),
        7, ...utf8.encode('example'),
        3, ...utf8.encode('com'),
        0,
        ..._u16(1), ..._u16(1),
        // answer 1: name pointer to offset 12
        0xc0, 0x0c,
        ..._u16(5), ..._u16(1), ..._u32(60),
        ..._u16(6), // rdata: 3 cdn + pointer to "example.com" at offset 16
        3, ...utf8.encode('cdn'), 0xc0, 0x10,
        // answer 2: name pointer to offset 12, A 192.0.2.9
        0xc0, 0x0c,
        ..._u16(1), ..._u16(1), ..._u32(45),
        ..._u16(4), 192, 0, 2, 9,
      ];
      final decoded = DnsMessage.decode(bytes);
      expect(decoded.id, 0x0102);
      expect(decoded.answers, hasLength(2));
      expect(decoded.answers[0].name, 'www.example.com');
      expect(decoded.answers[0].domainName, 'cdn.example.com');
      expect(decoded.answers[1].address?.address, '192.0.2.9');
      expect(decoded.answers[1].ttl, 45);

      // Self-referential pointer loop in the question name.
      final loop = <int>[
        ..._u16(1), ..._u16(0x0100), ..._u16(1), ..._u16(0),
        ..._u16(0), ..._u16(0),
        0xc0, 0x0c, ..._u16(1), ..._u16(1),
      ];
      expect(() => DnsMessage.decode(loop), throwsFormatException);

      expect(() => DnsMessage.decode(const [1, 2, 3]), throwsFormatException);
      expect(
        () => DnsMessage.decode([..._u16(1), ..._u16(0), ..._u16(5),
          ..._u16(0), ..._u16(0), ..._u16(0)]),
        throwsFormatException,
      );
      // Truncated answer / invalid A length.
      expect(
        () => DnsMessage.decode(bytes.sublist(0, bytes.length - 1)),
        throwsFormatException,
      );
      final badA = DnsMessage.response(
        DnsMessage.query('a.test'),
        answers: [DnsRecord.raw('a.test', DnsRecordType.a, const [1, 2, 3])],
      );
      expect(() => DnsMessage.decode(badA.encode()), throwsFormatException);
    });

    test('DnsCache respects TTL, LRU eviction and response codes', () {
      var now = DateTime.utc(2026, 1, 1);
      final cache = DnsCache(maxEntries: 2, clock: () => now);
      final q1 = DnsQuestion('a.test');
      final q2 = DnsQuestion('b.test');
      final q3 = DnsQuestion('c.test');
      final messageFor = (DnsQuestion q, int ttl) => DnsMessage.response(
            DnsMessage.query(q.name, type: q.type),
            answers: [DnsRecord.a(q.name, '192.0.2.1', ttl: ttl)],
          );

      cache.putForQuestion(q1, messageFor(q1, 10));
      cache.putForQuestion(q2, messageFor(q2, 20));
      expect(cache.length, 2);
      expect(cache.getForQuestion(q1), isNotNull);
      // q2 is now LRU and should be evicted when q3 is inserted.
      cache.putForQuestion(q3, messageFor(q3, 30));
      expect(cache.getForQuestion(q2), isNull);
      expect(cache.getForQuestion(q1), isNotNull);

      now = now.add(const Duration(seconds: 11));
      expect(cache.getForQuestion(q1), isNull);
      expect(cache.getForQuestion(q3), isNotNull);
      cache.clear();
      expect(cache.length, 0);

      // Error responses and answerless messages are not cached.
      final nx = DnsMessage.response(
        DnsMessage.query('nx.test'),
        rcode: DnsResponseCode.nameError,
      );
      cache.putForQuestion(DnsQuestion('nx.test'), nx);
      expect(cache.length, 0);
    });
  });

  group('DNS-over-HTTPS client over loopback HTTP', () {
    late HttpServer server;
    late Uri endpoint;
    late List<Map<String, Object?>> requests;
    late Future<void> Function(HttpRequest request, DnsMessage query)
        handler;

    setUp(() async {
      requests = [];
      handler = (request, query) async {
        final response = DnsMessage.response(
          query,
          answers: [
            DnsRecord.a(query.questions.first.name, '203.0.113.7', ttl: 60),
          ],
        );
        request.response.headers.contentType =
            ContentType('application', 'dns-message');
        request.response.add(response.encode());
        await request.response.close();
      };
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      endpoint = Uri.parse('http://127.0.0.1:${server.port}/dns-query');
      server.listen((request) async {
        try {
          final List<int> wire;
          if (request.method == 'POST') {
            final builder = BytesBuilder(copy: false);
            await for (final chunk in request) {
              builder.add(chunk);
            }
            wire = builder.takeBytes();
          } else {
            final encoded = request.uri.queryParameters['dns'] ?? '';
            wire = _base64UrlDecodeNoPad(encoded);
          }
          final query = DnsMessage.decode(wire);
          requests.add({
            'method': request.method,
            'path': request.uri.path,
            'query': request.uri.query,
            'contentType': request.headers.contentType?.mimeType,
            'accept': request.headers.value(HttpHeaders.acceptHeader),
            'id': query.id,
          });
          await handler(request, query);
        } catch (e) {
          try {
            request.response.statusCode = HttpStatus.badRequest;
            request.response.write('bad request: $e');
            await request.response.close();
          } catch (_) {}
        }
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('POST sends application/dns-message and parses response', () async {
      final client = DohClient(endpoint: endpoint);
      addTearDown(client.close);
      final message = await client.query(DnsQuestion('example.test'));
      expect(DnsCache.addressesFromMessage(message).single.address,
          '203.0.113.7');
      expect(requests, hasLength(1));
      expect(requests.single['method'], 'POST');
      expect(requests.single['path'], '/dns-query');
      expect(requests.single['contentType'], 'application/dns-message');
      expect(requests.single['accept'], 'application/dns-message');
      expect(requests.single['id'], 0);
    });

    test('GET encodes base64url dns parameter without padding', () async {
      final client = DohClient(
        endpoint: Uri.parse('http://127.0.0.1:${server.port}/dns-query?x=1'),
        preferGet: true,
      );
      addTearDown(client.close);
      final message = await client.lookupMessage('get.example');
      expect(DnsCache.addressesFromMessage(message).single.address,
          '203.0.113.7');
      expect(requests, hasLength(1));
      expect(requests.single['method'], 'GET');
      final rawQuery = requests.single['query']! as String;
      expect(rawQuery, contains('x=1'));
      final dnsParam = Uri(query: rawQuery).queryParameters['dns']!;
      expect(dnsParam, isNot(contains('=')));
      expect(dnsParam, isNot(contains('+')));
      expect(dnsParam, isNot(contains('/')));
    });

    test('caches answers by TTL and refreshes after expiry', () async {
      var now = DateTime.utc(2026, 2, 2, 12);
      final cache = DnsCache(clock: () => now);
      final client = DohClient(endpoint: endpoint, cache: cache);
      addTearDown(client.close);
      final question = DnsQuestion('cache.example');
      await client.query(question);
      await client.query(question);
      expect(requests, hasLength(1));

      now = now.add(const Duration(seconds: 59));
      await client.query(question);
      expect(requests, hasLength(1));

      now = now.add(const Duration(seconds: 2));
      await client.query(question);
      expect(requests, hasLength(2));

      // Different record type uses a distinct cache entry.
      await client.query(DnsQuestion('cache.example', type: DnsRecordType.aaaa),
          throwOnRcode: false);
      expect(requests, hasLength(3));
    });

    test('lookup queries A and AAAA and returns addresses', () async {
      handler = (request, query) async {
        final type = query.questions.first.type;
        final records = <DnsRecord>[];
        if (type == DnsRecordType.a) {
          records.add(DnsRecord.a(query.questions.first.name, '198.51.100.4'));
        } else if (type == DnsRecordType.aaaa) {
          records.add(
              DnsRecord.aaaa(query.questions.first.name, '2001:db8::4'));
        }
        final response = DnsMessage.response(query, answers: records);
        request.response.headers.contentType =
            ContentType('application', 'dns-message');
        request.response.add(response.encode());
        await request.response.close();
      };
      final client = DohClient(endpoint: endpoint);
      addTearDown(client.close);
      final addresses = await client.lookup('dual.example');
      expect(addresses.map((a) => a.address), ['198.51.100.4', '2001:db8::4']);
      expect(requests, hasLength(2));
      final literal = await client.lookup('192.0.2.7');
      expect(literal.single.address, '192.0.2.7');
      expect(requests, hasLength(2));
    });

    test('surfaces HTTP status, content-type, timeout and size errors',
        () async {
      final client = DohClient(endpoint: endpoint, timeout: const Duration(milliseconds: 80));
      addTearDown(client.close);

      handler = (request, query) async {
        request.response.statusCode = 503;
        request.response.write('overloaded');
        await request.response.close();
      };
      await expectLater(
        client.query(DnsQuestion('status.example')),
        throwsA(isA<DohException>()
            .having((e) => e.httpStatus, 'httpStatus', 503)
            .having((e) => e.message, 'message', contains('503'))),
      );

      handler = (request, query) async {
        request.response.headers.contentType = ContentType.text;
        request.response.write('not dns');
        await request.response.close();
      };
      await expectLater(
        client.query(DnsQuestion('ctype.example')),
        throwsA(isA<DohException>()
            .having((e) => e.message, 'message', contains('content-type'))),
      );

      handler = (request, query) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        try {
          request.response.headers.contentType =
              ContentType('application', 'dns-message');
          request.response.add(DnsMessage.response(query).encode());
          await request.response.close();
        } catch (_) {}
      };
      await expectLater(
        client.query(DnsQuestion('slow.example')),
        throwsA(isA<DohException>()
            .having((e) => e.message, 'message', contains('timed out'))),
      );

      final tinyClient =
          DohClient(endpoint: endpoint, maxResponseBytes: 20, timeout: const Duration(seconds: 1));
      addTearDown(tinyClient.close);
      handler = (request, query) async {
        request.response.headers.contentType =
            ContentType('application', 'dns-message');
        request.response.add(List<int>.filled(100, 0));
        await request.response.close();
      };
      await expectLater(
        tinyClient.query(DnsQuestion('big.example')),
        throwsA(isA<DohException>()
            .having((e) => e.message, 'message', contains('exceeds'))),
      );
    });

    test('handles NXDOMAIN, response id mismatch, question mismatch and bad wire',
        () async {
      final client = DohClient(endpoint: endpoint, timeout: const Duration(seconds: 1));
      addTearDown(client.close);

      handler = (request, query) async {
        final response = DnsMessage.response(
          query,
          rcode: DnsResponseCode.nameError,
        );
        request.response.headers.contentType =
            ContentType('application', 'dns-message');
        request.response.add(response.encode());
        await request.response.close();
      };
      await expectLater(
        client.query(DnsQuestion('nx.example')),
        throwsA(isA<DohException>()
            .having((e) => e.rcode, 'rcode', DnsResponseCode.nameError)),
      );
      final nx = await client.query(
        DnsQuestion('nx.example'),
        throwOnRcode: false,
      );
      expect(nx.rcode, DnsResponseCode.nameError);
      expect(nx.answers, isEmpty);

      handler = (request, query) async {
        final response = DnsMessage(
          id: 0x7777,
          isResponse: true,
          questions: query.questions,
          answers: [DnsRecord.a(query.questions.first.name, '192.0.2.1')],
        );
        request.response.headers.contentType =
            ContentType('application', 'dns-message');
        request.response.add(response.encode());
        await request.response.close();
      };
      await expectLater(
        client.query(DnsQuestion('id.example')),
        throwsA(isA<DohException>()
            .having((e) => e.message, 'message', contains('id'))),
      );

      handler = (request, query) async {
        final response = DnsMessage(
          id: query.id,
          isResponse: true,
          questions: [DnsQuestion('other.example')],
          answers: const [],
        );
        request.response.headers.contentType =
            ContentType('application', 'dns-message');
        request.response.add(response.encode());
        await request.response.close();
      };
      await expectLater(
        client.query(DnsQuestion('mismatch.example')),
        throwsA(isA<DohException>()
            .having((e) => e.message, 'message', contains('mismatch'))),
      );

      handler = (request, query) async {
        request.response.headers.contentType =
            ContentType('application', 'dns-message');
        request.response.add(const [1, 2, 3, 4]);
        await request.response.close();
      };
      await expectLater(
        client.query(DnsQuestion('badwire.example')),
        throwsA(isA<DohException>()
            .having((e) => e.message, 'message', contains('Invalid'))),
      );
    });
  });

  group('DNS-over-TLS client', () {
    test('exchanges length-prefixed DNS messages over in-memory transport',
        () async {
      final pair = _dotPair();
      addTearDown(() async {
        await pair.client.close();
        await pair.server.close();
      });
      final received = <DnsQuestion>[];
      final serverBuffer = <int>[];
      var serverFrames = 0;
      pair.server.stream.listen((chunk) {
        serverBuffer.addAll(chunk);
        while (serverBuffer.length >= 2) {
          final len = (serverBuffer[0] << 8) | serverBuffer[1];
          if (serverBuffer.length < 2 + len) break;
          final payload = serverBuffer.sublist(2, 2 + len);
          serverBuffer.removeRange(0, 2 + len);
          final query = DnsMessage.decode(payload);
          received.add(query.questions.first);
          serverFrames++;
          final response = DnsMessage.response(
            query,
            answers: [
              DnsRecord.a(
                query.questions.first.name,
                '192.0.2.${serverFrames}',
                ttl: 120,
              ),
            ],
          );
          final responseWire = response.encode();
          final framed = [..._u16(responseWire.length), ...responseWire];
          // Deliver the frame split across several chunks.
          pair.server.add(framed.sublist(0, 1));
          pair.server.add(framed.sublist(1, 3));
          pair.server.add(framed.sublist(3, framed.length - 2));
          pair.server.add(framed.sublist(framed.length - 2));
        }
      });

      var connectorCalls = 0;
      final client = DotClient(
        host: 'dot.example',
        port: 8853,
        connector: (host, port, timeout, badCert) async {
          connectorCalls++;
          expect(host, 'dot.example');
          expect(port, 8853);
          return pair.client;
        },
      );

      final message = await client.query(DnsQuestion('dot.example'));
      expect(message.answers.single.address?.address, '192.0.2.1');
      expect(message.id, isNot(0));
      expect(received.single.name, 'dot.example');
      expect(connectorCalls, 1);

      // Cached second query opens no new connection.
      final again = await client.query(DnsQuestion('dot.example'));
      expect(again.answers.single.address?.address, '192.0.2.1');
      expect(connectorCalls, 1);
    });

    test('respects cache TTL with injected clock', () async {
      var now = DateTime.utc(2026, 3, 3);
      final cache = DnsCache(clock: () => now);
      final pair = _dotPair();
      addTearDown(() async {
        await pair.client.close();
        await pair.server.close();
      });
      pair.server.stream.listen((chunk) {
        if (chunk.length < 2) return;
        final len = (chunk[0] << 8) | chunk[1];
        if (chunk.length < 2 + len) return;
        final query = DnsMessage.decode(chunk.sublist(2, 2 + len));
        final response = DnsMessage.response(
          query,
          answers: [
            DnsRecord.a(query.questions.first.name, '192.0.2.50', ttl: 30),
          ],
        );
        final wire = response.encode();
        pair.server.add([..._u16(wire.length), ...wire]);
      });
      var connections = 0;
      final client = DotClient(
        host: 'dot.example',
        cache: cache,
        connector: (host, port, timeout, badCert) async {
          connections++;
          return pair.client;
        },
      );
      final q = DnsQuestion('ttl.dot.example');
      await client.query(q);
      now = now.add(const Duration(seconds: 29));
      await client.query(q);
      expect(connections, 1);
      now = now.add(const Duration(seconds: 2));
      // The cached entry expired; a new connection must be made. The peer's
      // previous close happened when the first query completed, so replace it.
      final pair2 = _dotPair();
      addTearDown(() async {
        await pair2.client.close();
        await pair2.server.close();
      });
      pair2.server.stream.listen((chunk) {
        if (chunk.length < 2) return;
        final len = (chunk[0] << 8) | chunk[1];
        if (chunk.length < 2 + len) return;
        final query = DnsMessage.decode(chunk.sublist(2, 2 + len));
        final response = DnsMessage.response(
          query,
          answers: [
            DnsRecord.a(query.questions.first.name, '192.0.2.51', ttl: 30),
          ],
        );
        final wire = response.encode();
        pair2.server.add([..._u16(wire.length), ...wire]);
      });
      final client2Peer = pair2.client;
      final client2 = DotClient(
        host: 'dot.example',
        cache: cache,
        connector: (host, port, timeout, badCert) async {
          connections++;
          return client2Peer;
        },
      );
      // New client with the same cache still sees cached value at 29s? It was
      // queried above at 29s; advance again past 30s and use original client.
      // Original pair was closed; force expiry by querying client2 after clock.
      now = now.add(const Duration(seconds: 1));
      final fresh = await client2.query(q);
      expect(fresh.answers.single.address?.address, '192.0.2.51');
      expect(connections, 2);
    });

    test('propagates timeout, premature close and invalid frame errors',
        () async {
      final timeoutPair = _dotPair();
      addTearDown(() async {
        await timeoutPair.client.close();
        await timeoutPair.server.close();
      });
      timeoutPair.server.stream.listen((_) {
        // Never respond.
      });
      final timeoutClient = DotClient(
        host: 'dot.example',
        timeout: const Duration(milliseconds: 80),
        connector: (host, port, timeout, badCert) async => timeoutPair.client,
      );
      await expectLater(
        timeoutClient.query(DnsQuestion('timeout.example')),
        throwsA(isA<DotException>()
            .having((e) => e.message, 'message', contains('timed out'))),
      );

      final closePair = _dotPair();
      addTearDown(() async {
        await closePair.client.close();
        await closePair.server.close();
      });
      closePair.server.stream.listen((_) {
        closePair.server.close();
      });
      final closeClient = DotClient(
        host: 'dot.example',
        timeout: const Duration(seconds: 1),
        connector: (host, port, timeout, badCert) async => closePair.client,
      );
      await expectLater(
        closeClient.query(DnsQuestion('close.example')),
        throwsA(isA<DotException>()
            .having((e) => e.message, 'message', contains('closed'))),
      );

      final badPair = _dotPair();
      addTearDown(() async {
        await badPair.client.close();
        await badPair.server.close();
      });
      badPair.server.stream.listen((_) {
        badPair.server.add(const [0, 5, 1, 2, 3, 4, 5]);
      });
      final badClient = DotClient(
        host: 'dot.example',
        timeout: const Duration(seconds: 1),
        connector: (host, port, timeout, badCert) async => badPair.client,
      );
      await expectLater(
        badClient.query(DnsQuestion('badframe.example')),
        throwsA(isA<DotException>()),
      );
    });

    test('default connector completes a loopback TLS query', () async {
      if (!_opensslAvailable()) {
        markTestSkipped('openssl CLI unavailable');
        return;
      }
      final dir = await Directory.systemTemp.createTemp('rb_dot_tls_');
      addTearDown(() async {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      });
      final certPath = '${dir.path}/cert.pem';
      final keyPath = '${dir.path}/key.pem';
      final openssl = await Process.run('openssl', [
        'req',
        '-x509',
        '-newkey',
        'rsa:2048',
        '-keyout',
        keyPath,
        '-out',
        certPath,
        '-days',
        '1',
        '-nodes',
        '-subj',
        '/CN=127.0.0.1',
        '-addext',
        'subjectAltName=IP:127.0.0.1',
      ]);
      expect(openssl.exitCode, 0, reason: '${openssl.stderr}');
      final context = SecurityContext()
        ..useCertificateChain(certPath)
        ..usePrivateKey(keyPath);
      final server = await SecureServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        context,
      );
      addTearDown(() => server.close());
      server.listen((socket) {
        final buffer = <int>[];
        socket.listen((chunk) {
          buffer.addAll(chunk);
          if (buffer.length < 2) return;
          final len = (buffer[0] << 8) | buffer[1];
          if (buffer.length < 2 + len) return;
          final query = DnsMessage.decode(buffer.sublist(2, 2 + len));
          final response = DnsMessage.response(
            query,
            answers: [
              DnsRecord.a(query.questions.first.name, '192.0.2.99', ttl: 60),
            ],
          );
          final wire = response.encode();
          socket.add([..._u16(wire.length), ...wire]);
          socket.close().catchError((_) {});
        }, onError: (_) {});
      });
      final client = DotClient(
        host: '127.0.0.1',
        port: server.port,
        timeout: const Duration(seconds: 5),
        onBadCertificate: (_) => true,
      );
      final message =
          await client.query(DnsQuestion('loopback.dot.example'));
      expect(message.answers.single.address?.address, '192.0.2.99');
    });
  });

  group('secure DNS config and PageLoader hooks', () {
    tearDown(() {
      PageLoader.dnsResolver = null;
      PageLoader.secureDnsOverride = null;
    });

    test('parses environment variables and validates endpoints', () {
      final cfg = SecureDnsConfig.fromEnvironment(environment: {
        'DOH_URL': 'https://dns.example/dns-query',
        'DOH_PREFER_GET': 'true',
        'SECURE_DNS_TIMEOUT_MS': '1500',
      });
      expect(cfg.dohEndpoint, Uri.parse('https://dns.example/dns-query'));
      expect(cfg.dohPreferGet, isTrue);
      expect(cfg.timeout, const Duration(milliseconds: 1500));
      expect(cfg.isConfigured, isTrue);
      expect(cfg.dotHost, isNull);

      final dotCfg = SecureDnsConfig.fromEnvironment(environment: {
        'dot_host': 'dot.example',
        'dot_port': '8853',
      });
      expect(dotCfg.dohEndpoint, isNull);
      expect(dotCfg.dotHost, 'dot.example');
      expect(dotCfg.dotPort, 8853);
      expect(dotCfg.isConfigured, isTrue);

      final disabled = SecureDnsConfig.fromEnvironment(environment: const {});
      expect(disabled.isConfigured, isFalse);
      final invalid = SecureDnsConfig.fromEnvironment(environment: {
        'DOH_URL': 'ftp://bad.example/x',
        'DOT_PORT': '99999',
      });
      expect(invalid.dohEndpoint, isNull);
      expect(invalid.dotPort, 853);

      expect(
        () => DohClient(endpoint: Uri.parse('http://dns.example/dns-query')),
        throwsArgumentError,
      );
      expect(
        DohClient(endpoint: Uri.parse('https://dns.example/dns-query')),
        isA<DohClient>(),
      );
      expect(
        () => DotClient(host: 'dot.example', port: 0),
        throwsArgumentError,
      );
    });

    test('PageLoader.resolveDns uses injected resolver hook', () async {
      final pair = _dotPair();
      addTearDown(() async {
        await pair.client.close();
        await pair.server.close();
      });
      pair.server.stream.listen((chunk) {
        if (chunk.length < 2) return;
        final len = (chunk[0] << 8) | chunk[1];
        if (chunk.length < 2 + len) return;
        final query = DnsMessage.decode(chunk.sublist(2, 2 + len));
        final type = query.questions.first.type;
        final records = <DnsRecord>[
          if (type == DnsRecordType.a)
            DnsRecord.a(query.questions.first.name, '192.0.2.77'),
        ];
        final response = DnsMessage.response(query, answers: records);
        final wire = response.encode();
        pair.server.add([..._u16(wire.length), ...wire]);
      });
      final resolver = DotClient(
        host: 'dot.example',
        connector: (host, port, timeout, badCert) async => pair.client,
      );
      PageLoader.dnsResolver = resolver;
      expect(PageLoader.configuredDnsResolver, same(resolver));
      final addresses = await PageLoader.resolveDns('hook.example');
      expect(addresses.single.address, '192.0.2.77');

      // Literal IP works without networking through the resolver.
      final literal = await PageLoader.resolveDns('203.0.113.5');
      expect(literal.single.address, '203.0.113.5');
    });

    test('createSecureDnsResolver chooses DoH, DoT or null', () {
      final doh = createSecureDnsResolver(SecureDnsConfig(
        dohEndpoint: Uri.parse('https://dns.example/dns-query'),
      ));
      expect(doh, isA<DohClient>());
      doh?.close();
      final dot = createSecureDnsResolver(const SecureDnsConfig(
        dotHost: 'dot.example',
      ));
      expect(dot, isA<DotClient>());
      dot?.close();
      expect(createSecureDnsResolver(SecureDnsConfig.disabled), isNull);
    });
  });
}
