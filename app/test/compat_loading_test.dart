import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../tool/compat_suite.dart' as compat;

Future<Map<String, Object?>> _httpGet(
  HttpClient client,
  String url, {
  bool followRedirects = true,
  Map<String, String> headers = const {},
}) async {
  final request = await client.getUrl(Uri.parse(url));
  request.followRedirects = followRedirects;
  headers.forEach(request.headers.set);
  final response = await request.close();
  final body = await utf8.decoder.bind(response).join();
  return <String, Object?>{
    'status': response.statusCode,
    'contentType': response.headers.value(HttpHeaders.contentTypeHeader),
    'location': response.headers.value(HttpHeaders.locationHeader),
    'setCookie': response.headers.value(HttpHeaders.setCookieHeader),
    'body': body,
    'headers': response.headers,
  };
}

void main() {
  group('compat tool CLI option parser', () {
    test('parses defaults and all documented flags', () {
      final defaults = compat.parseCompatArgs(const []);
      expect(defaults.onlyPatterns, isEmpty);
      expect(defaults.verbose, isFalse);
      expect(defaults.list, isFalse);
      expect(defaults.requireAll, isFalse);
      expect(defaults.allowPending, isFalse);
      expect(defaults.fixturesDir, isNull);
      expect(defaults.help, isFalse);

      final parsed = compat.parseCompatArgs(const [
        '--only',
        'dynamic',
        '--only=webapi/fetch',
        '--verbose',
        '--list',
        '--require-all',
        '--allow-pending',
        '--fixtures',
        '/tmp/compat',
      ]);
      expect(parsed.onlyPatterns, ['dynamic', 'webapi/fetch']);
      expect(parsed.verbose, isTrue);
      expect(parsed.list, isTrue);
      expect(parsed.requireAll, isTrue);
      expect(parsed.allowPending, isTrue);
      expect(parsed.fixturesDir, '/tmp/compat');

      expect(compat.parseCompatArgs(const ['-v', '-h']).verbose, isTrue);
      expect(compat.parseCompatArgs(const ['-h']).help, isTrue);
      expect(
        compat.parseCompatArgs(const ['--fixtures=/x/y']).fixturesDir,
        '/x/y',
      );
    });

    test('rejects missing values and unknown switches', () {
      expect(
        () => compat.parseCompatArgs(const ['--only']),
        throwsFormatException,
      );
      expect(
        () => compat.parseCompatArgs(const ['--fixtures']),
        throwsFormatException,
      );
      expect(
        () => compat.parseCompatArgs(const ['--bogus']),
        throwsFormatException,
      );
    });

    test('usage text mentions every supported option', () {
      for (final flag in [
        '--only',
        '--verbose',
        '--list',
        '--require-all',
        '--allow-pending',
        '--fixtures',
        '--help',
      ]) {
        expect(compat.compatUsage, contains(flag));
      }
    });
  });

  group('case selection and fixture metadata', () {
    final cases = compat.buildCompatCases();

    test('cases, ids and fixture files are well formed', () {
      expect(cases, isNotEmpty);
      final names = <String>{};
      final ids = <String>{};
      for (final testCase in cases) {
        expect(testCase.checks, isNotEmpty, reason: testCase.fullName);
        expect(ids.add(testCase.fullName), isTrue,
            reason: 'duplicate case ${testCase.fullName}');
        for (final check in testCase.checks) {
          expect(check.name, isNotEmpty);
          expect(check.description, isNotEmpty);
          expect(names.add('${testCase.group}/${check.name}'), isTrue,
              reason: 'duplicate check name ${testCase.group}/${check.name}');
          if (check.tier == compat.CheckTier.pending) {
            expect(check.pendingReason, isNotNull);
            expect(check.pendingReason!.trim(), isNotEmpty);
          }
        }
        if (testCase.pathOverride == null) {
          final file = File(
            '${compat.resolveFixturesDir()}/${testCase.fixture}',
          );
          expect(file.existsSync(), isTrue,
              reason: 'missing fixture ${file.path}');
        }
      }
    });

    test('--only matches group, id, title, fixture and check names', () {
      final dynamicCases =
          compat.filterCompatCases(cases, const ['dynamic']);
      expect(dynamicCases, isNotEmpty);
      expect(dynamicCases.every((c) => c.group == 'dynamic'), isTrue);

      final byCheck =
          compat.filterCompatCases(cases, const ['fetch-json-promise']);
      expect(byCheck.map((c) => c.fullName), ['webapi/fetch-xhr']);

      final byComma =
          compat.filterCompatCases(cases, const ['importmap, observers']);
      expect(
        byComma.map((c) => c.id).toSet(),
        containsAll(<String>['importmap', 'observers']),
      );

      final none = compat.filterCompatCases(cases, const ['zzz-no-match']);
      expect(none, isEmpty);

      expect(compat.matchesCompatPatterns(cases.first, const []), isTrue);
    });
  });

  group('CompatServer endpoints', () {
    late compat.CompatServer server;
    late Directory fixturesDir;
    late HttpClient client;

    setUp(() async {
      fixturesDir = Directory(compat.resolveFixturesDir());
      server = await compat.CompatServer.start(fixturesDir: fixturesDir);
      client = HttpClient();
    });

    tearDown(() async {
      client.close(force: true);
      await server.close();
    });

    test('serves static fixtures with no-store and MIME types', () async {
      final html = await _httpGet(
        client,
        '${server.baseUrl}/a-classic-order.html',
      );
      expect(html['status'], 200);
      expect('${html['contentType']}', contains('text/html'));
      expect('${html['body']}', contains('<!doctype html>'));

      final js = await _httpGet(
        client,
        '${server.baseUrl}/js/order-external.js',
      );
      expect(js['status'], 200);
      expect('${js['contentType']}', contains('javascript'));
      expect('${js['body']}', contains("order.push('external')"));

      final css = await _httpGet(client, '${server.baseUrl}/css/base.css');
      expect(css['status'], 200);
      expect('${css['contentType']}', contains('text/css'));

      final missing = await _httpGet(
        client,
        '${server.baseUrl}/does-not-exist.html',
      );
      expect(missing['status'], 404);
      expect('${missing['body']}', contains('Not Found'));
      expect('${missing['body']}', contains('does-not-exist.html'));
    });

    test('serves JSON, text, echo, cookies and import map endpoints', () async {
      final data = await _httpGet(client, '${server.baseUrl}/api/data.json');
      expect(data['status'], 200);
      expect('${data['contentType']}', contains('application/json'));
      final decoded = jsonDecode('${data['body']}') as Map<String, dynamic>;
      expect(decoded['message'], 'compat-ok');
      expect(decoded['answer'], 42);

      final text = await _httpGet(client, '${server.baseUrl}/api/text');
      expect(text['status'], 200);
      expect(text['body'], 'hello-compat');

      final cookieSet = await _httpGet(
        client,
        '${server.baseUrl}/api/cookies/set',
      );
      expect('${cookieSet['setCookie']}', contains('server_cookie=1'));
      final cookieEcho = await _httpGet(
        client,
        '${server.baseUrl}/api/cookies/echo',
        headers: const {'Cookie': 'server_cookie=1; js_cookie=1'},
      );
      final echoJson =
          jsonDecode('${cookieEcho['body']}') as Map<String, dynamic>;
      expect('${echoJson['cookie']}', contains('server_cookie=1'));

      final importMap =
          await _httpGet(client, '${server.baseUrl}/importmap.json');
      final mapJson =
          jsonDecode('${importMap['body']}') as Map<String, dynamic>;
      expect((mapJson['imports'] as Map<String, dynamic>)['fmt/'], '/js/fmt/');
    });

    test('echo endpoint reflects method, query, headers and JSON body',
        () async {
      final request =
          await client.postUrl(Uri.parse('${server.baseUrl}/api/echo?x=1'));
      request.headers.contentType =
          ContentType('application', 'json', charset: 'utf-8');
      request.headers.set('X-Compat', 'yes');
      request.write(jsonEncode({'hello': 'server'}));
      final response = await request.close();
      final body = await utf8.decoder.bind(response).join();
      final echo = jsonDecode(body) as Map<String, dynamic>;
      expect(echo['method'], 'POST');
      expect(echo['query'], 'x=1');
      expect((echo['json'] as Map<String, dynamic>)['hello'], 'server');
      expect((echo['headers'] as Map<String, dynamic>)['x-compat'], 'yes');
    });

    test('redirects expose Location and status codes', () async {
      final redirect = await _httpGet(
        client,
        '${server.baseUrl}/redirect?to=%2Fapi%2Ftext&code=302',
        followRedirects: false,
      );
      expect(redirect['status'], 302);
      expect(redirect['location'], '/api/text');

      final redirect307 = await _httpGet(
        client,
        '${server.baseUrl}/redirect?to=%2Fapi%2Ftext&code=307',
        followRedirects: false,
      );
      expect(redirect307['status'], 307);

      final status = await _httpGet(client, '${server.baseUrl}/status/418');
      expect(status['status'], 418);
      expect('${status['body']}', contains('Status 418'));

      final apiMissing =
          await _httpGet(client, '${server.baseUrl}/api/missing.json');
      expect(apiMissing['status'], 404);
      expect(jsonDecode('${apiMissing['body']}'), {'error': 'not-found'});
    });

    test('delayed static response honours ?delay=', () async {
      final sw = Stopwatch()..start();
      final delayed = await _httpGet(
        client,
        '${server.baseUrl}/js/order-external.js?delay=40',
      );
      expect(delayed['status'], 200);
      expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(30));
    });

    test('custom route registration overrides and records requests', () async {
      server.route('/custom/endpoint', (req, srv) async {
        req.response.statusCode = 201;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'custom': true, 'path': req.uri.path}));
        await req.response.close();
      });
      server.clearRequests();
      final custom =
          await _httpGet(client, '${server.baseUrl}/custom/endpoint?q=1');
      expect(custom['status'], 201);
      expect(jsonDecode('${custom['body']}'),
          {'custom': true, 'path': '/custom/endpoint'});
      expect(server.requests, hasLength(1));
      expect(server.requests.first.method, 'GET');
      expect(server.requests.first.path, '/custom/endpoint');
      expect(server.requests.first.query, 'q=1');
    });

    test('fixture path traversal is rejected', () async {
      final traversal = await _httpGet(
        client,
        '${server.baseUrl}/%2e%2e/%2e%2e/pubspec.yaml',
      );
      expect([400, 404], contains(traversal['status']));
      expect('${traversal['body']}', isNot(contains('name: rust_browser')));
    });
  });

  test(
    'compat suite passes all baseline checks against the current engine',
    () async {
      final summary = await compat.runCompatSuite(printOutput: false);
      final baselineFailures = summary.results
          .where((r) => r.baselineFailed)
          .map((r) => '${r.fullName}: ${r.detail}')
          .toList();
      expect(
        summary.loadErrors,
        isEmpty,
        reason: 'fixture load errors: ${summary.loadErrors}',
      );
      expect(
        baselineFailures,
        isEmpty,
        reason: 'baseline compat checks failed:\n${baselineFailures.join('\n')}',
      );
      expect(summary.caseCount, compat.buildCompatCases().length);
      expect(summary.results, isNotEmpty);
      expect(summary.baselineFailedCount, 0);
      expect(summary.handledRequestCount, greaterThan(0));

      final passedNames = summary.results
          .where((r) => r.passed)
          .map((r) => r.fullName)
          .toSet();
      for (final required in const [
        'scripts/classic-order',
        'scripts/module-graph-imports',
        'scripts/importmap-bare-specifier',
        'scripts/defer-after-parse',
        'webapi/fetch-json-promise',
        'webapi/xhr-basic',
        'webapi/fetch-follows-redirect',
        'webapi/url-parsing',
        'webapi/dom-matches-closest-contains',
        'webapi/formdata-from-form',
        'webapi/mutation-observer-delivery',
        'webapi/resize-observer-initial',
        'webapi/intersection-observer-initial',
        'css/css-is-where',
        'css/css-flex-row-gap-grow',
        'css/css-grid-columns-span',
        'intl/rtl-direction-and-align',
        'a11y/a11y-dom-attributes',
        'server/server-redirect-follow',
        'server/server-404-rendered',
      ]) {
        expect(passedNames, contains(required), reason: 'missing/regressed $required');
      }

      // Dynamic script/stylesheet loading is still tracked as pending feature
      // checks so the full test suite stays green before that integration lands.
      final pendingNames = summary.results
          .where((r) => r.isPending)
          .map((r) => r.fullName)
          .toSet();
      expect(
        pendingNames,
        containsAll(<String>[
          'dynamic/dynamic-inline-script',
          'dynamic/dynamic-external-onload',
          'dynamic/dynamic-external-onerror',
          'dynamic/dynamic-stylesheet-applied',
          'dynamic/document-write-script-executes',
        ]),
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
