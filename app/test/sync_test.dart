import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/sync/sync_manager.dart';

Map<String, dynamic> _remotePayload({
  List<Map<String, dynamic>> bookmarks = const [],
  List<Map<String, dynamic>> history = const [],
  List<Map<String, dynamic>> passwords = const [],
  String searchEngine = 'duckduckgo',
  double zoom = 1.0,
  DateTime? updatedAt,
}) {
  return {
    'version': 1,
    'updatedAt': (updatedAt ?? DateTime.utc(2026, 1, 1)).toIso8601String(),
    'bookmarks': bookmarks,
    'history': history,
    'passwords': passwords,
    'searchEngine': searchEngine,
    'zoom': zoom,
    'extensions': <Map<String, dynamic>>[],
  };
}

void main() {
  group('merge logic', () {
    test('bookmarks merge by url, newer wins, deduped newest first', () {
      final a = [
        {
          'url': 'https://old.example',
          'title': 'Old title local',
          'updatedAt': '2026-01-01T00:00:00.000Z',
        },
        {
          'url': 'https://only-local.example',
          'title': 'Local only',
          'updatedAt': '2026-01-03T00:00:00.000Z',
        },
      ];
      final b = [
        {
          'url': 'https://old.example',
          'title': 'New title remote',
          'updatedAt': '2026-01-02T00:00:00.000Z',
        },
        {
          'url': 'https://only-remote.example',
          'title': 'Remote only',
          'updatedAt': '2026-01-04T00:00:00.000Z',
        },
        {
          'url': 'https://only-remote.example',
          'title': 'Duplicate in same list',
          'updatedAt': '2026-01-05T00:00:00.000Z',
        },
      ];
      final merged = mergeBookmarks(a, b);
      expect(merged.length, 3);
      final byUrl = {for (final m in merged) m['url']: m};
      expect(byUrl['https://old.example']!['title'], 'New title remote');
      expect(byUrl['https://only-remote.example']!['title'],
          'Duplicate in same list');
      expect(byUrl['https://only-local.example']!['title'], 'Local only');
      // Newest first by updatedAt.
      expect(merged.map((m) => m['url']).toList(), [
        'https://only-remote.example',
        'https://only-local.example',
        'https://old.example',
      ]);
    });

    test('history merges by url keeping latest time and caps at 200', () {
      final a = <Map<String, dynamic>>[];
      final b = <Map<String, dynamic>>[];
      for (var i = 0; i < 150; i++) {
        a.add({
          'url': 'https://a.example/$i',
          'title': 'A $i',
          'time': DateTime.utc(2026, 1, 1)
              .add(Duration(minutes: i))
              .toIso8601String(),
        });
      }
      for (var i = 0; i < 100; i++) {
        b.add({
          'url': 'https://b.example/$i',
          'title': 'B $i',
          'time': DateTime.utc(2026, 2, 1)
              .add(Duration(minutes: i))
              .toIso8601String(),
        });
      }
      // Duplicate URL with older timestamp in b should not replace newer a.
      b.add({
        'url': 'https://a.example/149',
        'title': 'Stale duplicate',
        'time': DateTime.utc(2020, 1, 1).toIso8601String(),
      });
      // Duplicate URL in b with newer timestamp should replace.
      final newer = {
        'url': 'https://a.example/0',
        'title': 'Updated A 0',
        'time': DateTime.utc(2026, 3, 1).toIso8601String(),
      };
      b.removeWhere((e) => e['url'] == 'https://a.example/149');
      b.add(newer);

      final merged = mergeHistory(a, b);
      expect(merged.length, 200);
      expect(merged.first['url'], 'https://a.example/0');
      expect(merged.first['title'], 'Updated A 0');
      final urls = merged.map((e) => e['url']).toSet();
      expect(urls.length, merged.length, reason: 'deduped by url');
      expect(urls.contains('https://a.example/149'), isTrue);
      // Oldest entries (a 1..50) should have been dropped by the cap.
      expect(urls.contains('https://a.example/1'), isFalse);
      // Verify newest-first ordering.
      final times = merged
          .map((e) => DateTime.parse(e['time'] as String))
          .toList();
      for (var i = 1; i < times.length; i++) {
        expect(times[i - 1].isBefore(times[i]), isFalse);
      }
    });

    test('history duplicate with older time keeps the newer entry', () {
      final a = [
        {
          'url': 'https://x.example',
          'title': 'New',
          'time': '2026-05-01T00:00:00.000Z',
        },
      ];
      final b = [
        {
          'url': 'https://x.example',
          'title': 'Old',
          'time': '2025-05-01T00:00:00.000Z',
        },
      ];
      final merged = mergeHistory(a, b);
      expect(merged.length, 1);
      expect(merged.single['title'], 'New');
    });

    test('passwords merge by host+username keeping latest and cap at 100', () {
      final a = <Map<String, String>>[];
      final b = <Map<String, String>>[];
      for (var i = 0; i < 70; i++) {
        a.add({
          'host': 'a$i.example',
          'username': 'user$i',
          'password': 'pw-a-$i',
          'updatedAt': DateTime.utc(2026, 1, 1)
              .add(Duration(minutes: i))
              .toIso8601String(),
        });
      }
      for (var i = 0; i < 70; i++) {
        b.add({
          'host': 'b$i.example',
          'username': 'user$i',
          'password': 'pw-b-$i',
          'updatedAt': DateTime.utc(2026, 2, 1)
              .add(Duration(minutes: i))
              .toIso8601String(),
        });
      }
      // Same host+username as a[69] with newer password.
      b.add({
        'host': 'A69.example',
        'username': 'user69',
        'password': 'updated-pw',
        'updatedAt': '2026-12-01T00:00:00.000Z',
      });

      final merged = mergePasswords(a, b);
      expect(merged.length, 100);
      expect(merged.first['password'], 'updated-pw');
      expect(merged.first['host'], 'A69.example');
      final keys = merged.map((e) => '${e['host']!.toLowerCase()}|${e['username']}');
      expect(keys.toSet().length, merged.length);
      // Oldest a0..a39 dropped.
      expect(
          merged.any((e) =>
              e['host'] == 'a0.example' && e['username'] == 'user0'),
          isFalse);
    });

    test('extensions merge by id keeping latest', () {
      final a = [
        {'id': 'ext1', 'name': 'One', 'version': '1.0', 'updatedAt': '2026-01-01T00:00:00Z'},
        {'id': 'ext2', 'name': 'Two', 'version': '1.0', 'updatedAt': '2026-01-02T00:00:00Z'},
      ];
      final b = [
        {'id': 'ext1', 'name': 'One', 'version': '2.0', 'updatedAt': '2026-01-05T00:00:00Z'},
        {'id': 'ext3', 'name': 'Three', 'version': '1.0', 'updatedAt': '2026-01-03T00:00:00Z'},
      ];
      final merged = mergeExtensions(a, b);
      expect(merged.length, 3);
      final byId = {for (final e in merged) e['id']: e};
      expect(byId['ext1']!['version'], '2.0');
      expect(byId.containsKey('ext2'), isTrue);
      expect(byId.containsKey('ext3'), isTrue);
      expect(merged.first['id'], 'ext1');
    });
  });

  group('snapshot serialization', () {
    test('accepts missing keys with defaults and browser_data keys', () {
      final snap = SyncSnapshot.fromJson({
        'bookmarks': [
          {'url': 'https://a.example', 'title': 'A'},
        ],
        'passwords': [
          {'host': 'h.example', 'username': 'u', 'password': 'p'},
        ],
      });
      expect(snap.version, kSyncPayloadVersion);
      expect(snap.searchEngine, 'duckduckgo');
      expect(snap.zoom, 1.0);
      expect(snap.bookmarks.single['url'], 'https://a.example');
      expect(snap.savedPasswords.single['host'], 'h.example');
      expect(snap.history, isEmpty);
      expect(snap.extensions, isEmpty);

      final json = snap.toJson();
      expect(json.keys, containsAll([
        'version',
        'updatedAt',
        'bookmarks',
        'history',
        'passwords',
        'searchEngine',
        'zoom',
        'extensions',
      ]));
    });

    test('validates payload version when requested', () {
      expect(
        () => SyncSnapshot.fromPayload({'version': 99}, requireVersion: true),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => SyncSnapshot.fromPayload({'bookmarks': []}, requireVersion: true),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => SyncSnapshot.fromPayload([], requireVersion: true),
        throwsA(isA<FormatException>()),
      );
    });

    test('merges snapshots taking settings from newer snapshot', () {
      final local = SyncSnapshot(
        updatedAt: DateTime.utc(2026, 1, 1),
        bookmarks: const [
          {'url': 'https://local.example', 'title': 'Local'},
        ],
        searchEngine: 'google',
        zoom: 1.1,
      );
      final remote = SyncSnapshot(
        updatedAt: DateTime.utc(2026, 2, 1),
        bookmarks: const [
          {'url': 'https://remote.example', 'title': 'Remote'},
        ],
        searchEngine: 'bing',
        zoom: 1.4,
      );
      final merged = mergeSnapshots(local, remote);
      expect(merged.bookmarks.length, 2);
      expect(merged.searchEngine, 'bing');
      expect(merged.zoom, 1.4);
    });
  });

  group('file export/import', () {
    test('roundtrips snapshot via temp dir', () async {
      final dir = await Directory.systemTemp.createTemp('sync_test_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final path = '${dir.path}/nested/sync.json';
      final snapshot = SyncSnapshot(
        updatedAt: DateTime.utc(2026, 6, 1, 12, 30),
        bookmarks: const [
          {'url': 'https://a.example', 'title': 'A'},
        ],
        history: [
          {
            'url': 'https://a.example',
            'title': 'A',
            'time': '2026-06-01T12:00:00.000Z',
          }
        ],
        savedPasswords: const [
          {'host': 'a.example', 'username': 'u', 'password': 'secret'},
        ],
        searchEngine: 'google',
        zoom: 1.25,
        extensions: [
          {'id': 'ext1', 'name': 'Ext', 'enabled': true},
        ],
      );
      final manager = SyncManager();
      await manager.exportToFile(path, snapshot);
      expect(await File(path).exists(), isTrue);
      final raw = jsonDecode(await File(path).readAsString()) as Map;
      expect(raw['version'], kSyncPayloadVersion);
      expect(raw['passwords'], isA<List>());

      final imported = await manager.importFromFile(path);
      expect(imported.bookmarks, snapshot.bookmarks);
      expect(imported.history, snapshot.history);
      expect(imported.savedPasswords, snapshot.savedPasswords);
      expect(imported.searchEngine, 'google');
      expect(imported.zoom, 1.25);
      expect(imported.extensions, snapshot.extensions);
      expect(imported.updatedAt, snapshot.updatedAt);
    });

    test('reports missing and invalid files readably', () async {
      final dir = await Directory.systemTemp.createTemp('sync_test_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final manager = SyncManager();
      expect(
        () => manager.importFromFile('${dir.path}/missing.json'),
        throwsA(isA<SyncException>()),
      );
      final bad = File('${dir.path}/bad.json');
      await bad.writeAsString('{not json');
      await expectLater(
        manager.importFromFile(bad.path),
        throwsA(isA<SyncException>().having(
            (e) => e.message, 'message', contains('Invalid JSON'))),
      );
    });
  });

  group('remote sync', () {
    late HttpServer server;
    late List<Map<String, dynamic>> requests;
    late Future<void> Function(HttpRequest req, String body) handler;

    setUp(() async {
      requests = [];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        requests.add({
          'method': req.method,
          'path': req.uri.path,
          'auth': req.headers.value(HttpHeaders.authorizationHeader),
          'contentType': req.headers.value(HttpHeaders.contentTypeHeader),
          'body': body,
        });
        try {
          await handler(req, body);
        } catch (_) {
          try {
            req.response.statusCode = 500;
            await req.response.close();
          } catch (_) {}
        }
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    Uri endpoint() => Uri.parse('http://127.0.0.1:${server.port}/sync.json');

    test('merges local and remote, pushes merged with bearer auth', () async {
      final remoteBookmark = {
        'url': 'https://remote.example',
        'title': 'Remote',
        'updatedAt': '2026-01-01T00:00:00.000Z',
      };
      final localBookmark = {
        'url': 'https://local.example',
        'title': 'Local',
        'updatedAt': '2026-01-02T00:00:00.000Z',
      };
      Map<String, dynamic>? pushedBody;
      handler = (req, body) async {
        if (req.method == 'GET') {
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(_remotePayload(
            bookmarks: [remoteBookmark],
            updatedAt: DateTime.utc(2026, 1, 1),
          )));
        } else if (req.method == 'PUT') {
          pushedBody = jsonDecode(body) as Map<String, dynamic>;
          req.response.statusCode = 204;
        } else {
          req.response.statusCode = 405;
        }
        await req.response.close();
      };

      final local = SyncSnapshot(
        updatedAt: DateTime.utc(2026, 1, 2),
        bookmarks: [localBookmark],
      );
      final manager = SyncManager(timeout: const Duration(seconds: 5));
      final result = await manager.sync(endpoint(), local, token: 'tok-123');

      expect(result.snapshot.bookmarks.length, 2);
      final urls =
          result.snapshot.bookmarks.map((b) => b['url']).toSet();
      expect(urls, containsAll(['https://remote.example', 'https://local.example']));
      expect(result.pushed, isTrue);
      expect(result.remoteExisted, isTrue);
      expect(result.outcome, SyncOutcome.mergedAndUploaded);
      expect(result.bookmarks, 2);

      expect(requests.length, 2);
      expect(requests[0]['method'], 'GET');
      expect(requests[0]['auth'], 'Bearer tok-123');
      expect(requests[1]['method'], 'PUT');
      expect(requests[1]['auth'], 'Bearer tok-123');
      expect(requests[1]['contentType'], contains('application/json'));
      expect(pushedBody, isNotNull);
      expect(pushedBody!['version'], 1);
      expect((pushedBody!['bookmarks'] as List).length, 2);
      expect(pushedBody!['updatedAt'], isNotNull);
    });

    test('404 remote is treated as new and local is uploaded', () async {
      handler = (req, body) async {
        if (req.method == 'GET') {
          req.response.statusCode = 404;
        } else {
          req.response.statusCode = 200;
        }
        await req.response.close();
      };
      final local = SyncSnapshot(
        updatedAt: DateTime.utc(2026, 1, 2),
        bookmarks: const [
          {'url': 'https://local.example', 'title': 'Local'},
        ],
      );
      final manager = SyncManager();
      final result = await manager.sync(endpoint(), local);

      expect(result.remoteExisted, isFalse);
      expect(result.pushed, isTrue);
      expect(result.outcome, SyncOutcome.uploaded);
      expect(result.snapshot.bookmarks.length, 1);
      expect(requests.map((r) => r['method']).toList(), ['GET', 'PUT']);
      // No token supplied -> no Authorization header.
      expect(requests[0]['auth'], isNull);
    });

    test('empty 200 remote body is treated as new', () async {
      handler = (req, body) async {
        if (req.method == 'GET') {
          req.response.statusCode = 200;
        } else {
          req.response.statusCode = 204;
        }
        await req.response.close();
      };
      final local = SyncSnapshot(
        bookmarks: const [
          {'url': 'https://local.example', 'title': 'Local'},
        ],
      );
      final result = await SyncManager().sync(endpoint(), local);
      expect(result.remoteExisted, isFalse);
      expect(result.pushed, isTrue);
      expect(result.snapshot.bookmarks.length, 1);
    });

    test('up to date when local equals remote; no PUT sent', () async {
      final payload = _remotePayload(
        bookmarks: [
          {
            'url': 'https://same.example',
            'title': 'Same',
          }
        ],
        updatedAt: DateTime.utc(2026, 1, 1),
      );
      handler = (req, body) async {
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(payload));
        await req.response.close();
      };
      final local = SyncSnapshot.fromJson(payload);
      final result = await SyncManager().sync(endpoint(), local);
      expect(result.outcome, SyncOutcome.upToDate);
      expect(result.pushed, isFalse);
      expect(requests.map((r) => r['method']).toList(), ['GET']);
    });

    test('invalid JSON from server raises readable SyncException', () async {
      handler = (req, body) async {
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write('{not valid json');
        await req.response.close();
      };
      final local = SyncSnapshot(
        bookmarks: const [
          {'url': 'https://local.example', 'title': 'Local'},
        ],
      );
      await expectLater(
        SyncManager().sync(endpoint(), local),
        throwsA(isA<SyncException>()
            .having((e) => e.message, 'message', contains('invalid JSON'))),
      );
      // Local data untouched and nothing was pushed.
      expect(local.bookmarks.length, 1);
      expect(requests.length, 1);
    });

    test('unsupported payload version raises readable SyncException',
        () async {
      handler = (req, body) async {
        req.response.statusCode = 200;
        req.response.write(jsonEncode({'version': 42, 'bookmarks': []}));
        await req.response.close();
      };
      await expectLater(
        SyncManager().sync(endpoint(), SyncSnapshot()),
        throwsA(isA<SyncException>().having((e) => e.message, 'message',
            contains('Unsupported sync payload version 42'))),
      );
    });

    test('HTTP 401 surfaces readable error without leaking token', () async {
      handler = (req, body) async {
        req.response.statusCode = 401;
        await req.response.close();
      };
      await expectLater(
        SyncManager().sync(endpoint(), SyncSnapshot(), token: 'super-secret'),
        throwsA(isA<SyncException>()
            .having((e) => e.message, 'message', contains('401'))
            .having((e) => e.message, 'message', isNot(contains('super-secret')))),
      );
    });

    test('network failure preserves local snapshot', () async {
      // Pick a free port then close it so connections are refused.
      final temp = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = temp.port;
      await temp.close(force: true);
      final local = SyncSnapshot(
        bookmarks: const [
          {'url': 'https://local.example', 'title': 'Local'},
        ],
      );
      await expectLater(
        SyncManager(timeout: const Duration(seconds: 2))
            .sync(Uri.parse('http://127.0.0.1:$port/sync.json'), local),
        throwsA(isA<SyncException>()),
      );
      expect(local.bookmarks.single['url'], 'https://local.example');
    });

    test('pull validates remote and returns snapshot', () async {
      handler = (req, body) async {
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(_remotePayload(
          bookmarks: [
            {'url': 'https://pull.example', 'title': 'Pulled'},
          ],
        )));
        await req.response.close();
      };
      final snap = await SyncManager().pull(endpoint(), token: 't');
      expect(snap.bookmarks.single['url'], 'https://pull.example');
      expect(requests.single['auth'], 'Bearer t');
    });
  });
}
