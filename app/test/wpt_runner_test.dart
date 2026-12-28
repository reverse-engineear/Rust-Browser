import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../tool/wpt_runner.dart' as wpt;

Future<Map<String, Object?>> _httpGet(
  HttpClient client,
  String url, {
  bool followRedirects = true,
}) async {
  final request = await client.getUrl(Uri.parse(url));
  request.followRedirects = followRedirects;
  final response = await request.close();
  final body = await utf8.decoder.bind(response).join();
  return <String, Object?>{
    'status': response.statusCode,
    'contentType': response.headers.value(HttpHeaders.contentTypeHeader),
    'location': response.headers.value(HttpHeaders.locationHeader),
    'body': body,
  };
}

Directory _makeTempDir(String prefix) =>
    Directory.systemTemp.createTempSync('wpt_runner_${prefix}_');

void _writeFile(Directory root, String relative, String contents) {
  final file = File('${root.path}/$relative');
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(contents);
}

String? _engineSkipReason() {
  if ((Platform.environment['WEBENGINE_LIB'] ?? '').isNotEmpty) return null;
  final candidates = <String>[
    '../engine/target/release/libwebengine.so',
    'engine/target/release/libwebengine.so',
    '/root/rust_browser/engine/target/release/libwebengine.so',
  ];
  for (final candidate in candidates) {
    if (File(candidate).existsSync()) return null;
  }
  return 'libwebengine.so not available (set WEBENGINE_LIB)';
}

String? _fixtureSkipReason() {
  final candidates = <String>[
    '../testdata/wpt_adapter',
    'testdata/wpt_adapter',
    '/root/rust_browser/testdata/wpt_adapter',
  ];
  for (final candidate in candidates) {
    if (Directory(candidate).existsSync()) return null;
  }
  return 'testdata/wpt_adapter fixtures not available';
}

Directory _fixtureDir() {
  for (final candidate in <String>[
    '../testdata/wpt_adapter',
    'testdata/wpt_adapter',
    '/root/rust_browser/testdata/wpt_adapter',
  ]) {
    final dir = Directory(candidate);
    if (dir.existsSync()) return dir.absolute;
  }
  throw StateError('testdata/wpt_adapter not found');
}

void main() {
  group('WPT CLI parser', () {
    test('parses defaults and WPT_DIR environment', () {
      final defaults = wpt.parseWptArgs(const [], env: const {});
      expect(defaults.wptDir, wpt.wptRunnerDefaultDir);
      expect(defaults.filters, isEmpty);
      expect(defaults.timeout.inMilliseconds, 10000);
      expect(defaults.json, isFalse);
      expect(defaults.outPath, isNull);
      expect(defaults.baselinePath, isNull);
      expect(defaults.list, isFalse);
      expect(defaults.allowFailures, isFalse);
      expect(defaults.help, isFalse);

      final fromEnv = wpt.parseWptArgs(
        const [],
        env: const {'WPT_DIR': '/tmp/upstream-wpt'},
      );
      expect(fromEnv.wptDir, '/tmp/upstream-wpt');
    });

    test('parses all documented flags', () {
      final parsed = wpt.parseWptArgs(const [
        '--wpt-dir',
        '/tmp/wpt',
        '--subset',
        'dom',
        '--filter=events,async',
        '--timeout',
        '2.5',
        '--json',
        '--out',
        '/tmp/report.json',
        '--baseline=/tmp/base.json',
        '--list',
        '--allow-failures',
      ], env: const {});
      expect(parsed.wptDir, '/tmp/wpt');
      expect(parsed.filters, ['dom', 'events', 'async']);
      expect(parsed.timeout.inMilliseconds, 2500);
      expect(parsed.json, isTrue);
      expect(parsed.outPath, '/tmp/report.json');
      expect(parsed.baselinePath, '/tmp/base.json');
      expect(parsed.list, isTrue);
      expect(parsed.allowFailures, isTrue);

      expect(
        wpt.parseWptArgs(const ['--wpt-dir=/x', '--timeout=0.25'],
                env: const {})
            .timeout
            .inMilliseconds,
        250,
      );
      expect(wpt.parseWptArgs(const ['-h'], env: const {}).help, isTrue);
    });

    test('rejects missing values, bad timeout and unknown switches', () {
      for (final args in <List<String>>[
        ['--wpt-dir'],
        ['--subset'],
        ['--filter'],
        ['--timeout'],
        ['--timeout', '0'],
        ['--timeout', 'abc'],
        ['--out'],
        ['--baseline'],
        ['--bogus'],
      ]) {
        expect(
          () => wpt.parseWptArgs(args, env: const {}),
          throwsFormatException,
          reason: args.join(' '),
        );
      }
    });

    test('usage text mentions every supported option', () {
      for (final flag in [
        '--wpt-dir',
        '--subset',
        '--filter',
        '--timeout',
        '--json',
        '--out',
        '--baseline',
        '--list',
        '--allow-failures',
        '--help',
        'WPT_DIR',
        'WEBENGINE_LIB',
      ]) {
        expect(wpt.wptRunnerUsage, contains(flag));
      }
    });
  });

  group('file discovery / expectations', () {
    test('discovers HTML files, skips support dirs, applies filters', () {
      final root = _makeTempDir('discover');
      addTearDown(() => root.deleteSync(recursive: true));
      _writeFile(root, 'dom-basic.html', '<html></html>');
      _writeFile(root, 'events-async.html', '<html></html>');
      _writeFile(root, 'nested/selectors.html', '<html></html>');
      _writeFile(root, 'resources/testharness.js', '');
      _writeFile(root, 'resources/helper.html', '<html></html>');

      final all = wpt.discoverWptFiles(root);
      expect(all, ['dom-basic.html', 'events-async.html', 'nested/selectors.html']);
      expect(wpt.discoverWptFiles(root, filters: const ['events']), [
        'events-async.html',
      ]);
      expect(
        wpt.discoverWptFiles(root, filters: const ['nested/*.html']),
        ['nested/selectors.html'],
      );
    });

    test('parses expectations.json expected failures', () {
      final expectations = wpt.WptExpectations.parseJson(jsonEncode({
        'expectedFailures': {
          './fail-example.html': 'intentional negative fixture',
        },
      }));
      expect(expectations.isExpectedFailure('fail-example.html'), isTrue);
      expect(
        expectations.reasonFor('fail-example.html'),
        'intentional negative fixture',
      );
      expect(expectations.isExpectedFailure('dom-basic.html'), isFalse);
    });

    test('detects unsupported testdriver fixtures', () {
      expect(
        wpt.detectUnsupportedHtml(
          '<script src="/resources/testdriver.js"></script>'
          '<script>test_driver.click(el);</script>',
        ),
        isNotNull,
      );
      expect(
        wpt.detectUnsupportedHtml(
          '<script src="/resources/testharness.js"></script>'
          '<script>test(function(){ assert_true(true); });</script>',
        ),
        isNull,
      );
    });
  });

  group('local WPT HTTP server', () {
    late Directory root;
    late wpt.WptServer server;
    late HttpClient client;

    setUp(() async {
      root = _makeTempDir('server');
      _writeFile(root, 'index.html', '<!doctype html><title>root</title>');
      _writeFile(root, 'style.css', 'body { color: red; }');
      _writeFile(root, 'app.js', 'window.x = 1;');
      _writeFile(root, 'data.json', '{"ok":true}');
      _writeFile(root, 'sub/index.html', '<!doctype html><title>sub</title>');
      _writeFile(
        root,
        'resources/testharness.js',
        'window.__upstreamStub = true;',
      );
      server = await wpt.WptServer.start(rootDir: root);
      client = HttpClient();
    });

    tearDown(() async {
      client.close(force: true);
      await server.close();
      root.deleteSync(recursive: true);
    });

    test('mime types and static bodies', () async {
      expect(wpt.mimeTypeForPath('a.html'), contains('text/html'));
      expect(wpt.mimeTypeForPath('a.css'), contains('text/css'));
      expect(wpt.mimeTypeForPath('a.js'), contains('javascript'));
      expect(wpt.mimeTypeForPath('a.json'), contains('application/json'));
      expect(wpt.mimeTypeForPath('a.png'), 'image/png');

      final html = await _httpGet(client, '${server.baseUrl}/');
      expect(html['status'], 200);
      expect(html['contentType'], contains('text/html'));
      expect(html['body'], contains('root'));

      final css = await _httpGet(client, '${server.baseUrl}/style.css');
      expect(css['status'], 200);
      expect(css['contentType'], contains('text/css'));
      expect(css['body'], contains('color: red'));

      final js = await _httpGet(client, '${server.baseUrl}/app.js');
      expect(js['contentType'], contains('javascript'));

      final json = await _httpGet(client, '${server.baseUrl}/data.json');
      expect(json['contentType'], contains('application/json'));
      expect(jsonDecode('${json['body']}'), {'ok': true});
    });

    test('directory redirects, null redirect and 404', () async {
      final redirect = await _httpGet(
        client,
        '${server.baseUrl}/sub',
        followRedirects: false,
      );
      expect(redirect['status'], 301);
      expect(redirect['location'], '/sub/');

      final index = await _httpGet(client, '${server.baseUrl}/sub/');
      expect(index['status'], 200);
      expect(index['body'], contains('sub'));

      final missing = await _httpGet(client, '${server.baseUrl}/missing.html');
      expect(missing['status'], 404);

      final traversal = await _httpGet(
        client,
        '${server.baseUrl}/%2e%2e/secret.txt',
      );
      expect(traversal['status'], anyOf(400, 404));
    });

    test('injects completion bridge into upstream testharness.js', () async {
      final harness = await _httpGet(
        client,
        '${server.baseUrl}/resources/testharness.js',
      );
      expect(harness['status'], 200);
      expect(harness['body'], contains('__wpt_bridge_installed'));
      expect(harness['body'], contains('window.__wpt_results'));
    });
  });

  group('harness result parsing / aggregation', () {
    test('parses numeric and string statuses with subtests', () {
      expect(wpt.normalizeStatus(0), 'PASS');
      expect(wpt.normalizeStatus(1), 'FAIL');
      expect(wpt.normalizeStatus(2), 'TIMEOUT');
      expect(wpt.normalizeStatus(3), 'NOTRUN');
      expect(wpt.normalizeStatus(4), 'PRECONDITION_FAILED');
      expect(wpt.normalizeStatus('passed'), 'PASS');
      expect(wpt.normalizeStatus('ERROR'), 'FAIL');
      expect(wpt.normalizeStatus(99), 'FAIL');

      final output = wpt.parseHarnessResults(jsonEncode({
        'status': 'OK',
        'message': '',
        'complete': true,
        'tests': [
          {
            'name': 'passing',
            'status': 0,
            'message': '',
            'subtests': [
              {'name': 'sub', 'status': 'PASS', 'message': ''},
            ],
          },
          {
            'name': 'failing',
            'status': 1,
            'message': 'expected 2 got 3',
            'subtests': [],
          },
        ],
      }));
      expect(output.complete, isTrue);
      expect(output.status, 'OK');
      expect(output.tests, hasLength(2));
      expect(output.tests[0].status, 'PASS');
      expect(output.tests[0].subtests.single.name, 'sub');
      expect(output.tests[1].status, 'FAIL');
      expect(output.tests[1].message, 'expected 2 got 3');
    });

    test('handles partial results and rejects malformed JSON', () {
      final partial = wpt.parseHarnessResults(jsonEncode({
        'status': 'OK',
        'message': '',
        'complete': false,
        'tests': [
          {'name': 'pending', 'status': 2, 'message': 'pending', 'subtests': []},
        ],
      }));
      expect(partial.complete, isFalse);
      expect(partial.tests.single.status, 'TIMEOUT');

      expect(() => wpt.parseHarnessResults('not json'), throwsFormatException);
      expect(() => wpt.parseHarnessResults('{}'), throwsFormatException);
      expect(
        () => wpt.parseHarnessResults('{"tests":"nope"}'),
        throwsFormatException,
      );
    });

    test('aggregates files, tests, expected failures and unsupported', () {
      final results = <wpt.WptFileResult>[
        const wpt.WptFileResult(
          path: 'pass.html',
          status: 'passed',
          harnessStatus: 'OK',
          tests: [
            wpt.WptTestResult(name: 'a', status: 'PASS', message: ''),
            wpt.WptTestResult(name: 'b', status: 'PASS', message: ''),
          ],
        ),
        const wpt.WptFileResult(
          path: 'fail.html',
          status: 'failed',
          expectedFailure: true,
          expectedReason: 'negative fixture',
          tests: [
            wpt.WptTestResult(name: 'a', status: 'PASS', message: ''),
            wpt.WptTestResult(name: 'b', status: 'FAIL', message: 'boom'),
          ],
        ),
        const wpt.WptFileResult(
          path: 'hang.html',
          status: 'timeout',
          error: 'timed out',
          tests: [
            wpt.WptTestResult(name: 'a', status: 'TIMEOUT', message: 'stuck'),
          ],
        ),
        const wpt.WptFileResult(
          path: 'driver.html',
          status: 'unsupported',
          skipReason: 'requires WebDriver',
        ),
      ];
      final summary = wpt.summarizeWptResults(results);
      expect(summary.filesTotal, 4);
      expect(summary.filesPassed, 1);
      expect(summary.filesFailed, 1);
      expect(summary.filesTimeout, 1);
      expect(summary.filesUnsupported, 1);
      expect(summary.expectedFailuresMatched, 1);
      expect(summary.filesWithUnexpectedFailures, 1);
      expect(summary.testsTotal, 5);
      expect(summary.testsPassed, 3);
      expect(summary.testsFailed, 1);
      expect(summary.testsTimeout, 1);

      final report = wpt.WptRunReport(
        wptDir: '/tmp/wpt',
        generatedAt: DateTime.utc(2026, 1, 1),
        files: results,
        summary: summary,
      );
      final json = report.toJson();
      expect(json['schema'], 'wpt-runner/v1');
      expect((json['summary'] as Map)['filesUnsupported'], 1);
      expect((json['files'] as List), hasLength(4));
      expect(wpt.renderWptTable(report), contains('Summary: files=4'));
    });

    test('compares baseline regressions, fixes and set changes', () {
      final current = <wpt.WptFileResult>[
        const wpt.WptFileResult(path: 'a.html', status: 'failed'),
        const wpt.WptFileResult(path: 'b.html', status: 'passed'),
        const wpt.WptFileResult(path: 'new.html', status: 'passed'),
      ];
      final comparison = wpt.compareWptBaseline(
        {
          'files': [
            {'path': 'a.html', 'status': 'passed'},
            {'path': 'b.html', 'status': 'failed'},
            {'path': 'gone.html', 'status': 'passed'},
          ],
        },
        current,
      );
      expect(comparison['regressionCount'], 1);
      expect(comparison['fixedCount'], 1);
      expect(comparison['added'], ['new.html']);
      expect(comparison['removed'], ['gone.html']);
      expect(wpt.baselineRegressionCount(comparison), 1);
    });

    test('writes JSON report to nested output path', () {
      final root = _makeTempDir('out');
      addTearDown(() => root.deleteSync(recursive: true));
      final results = <wpt.WptFileResult>[
        const wpt.WptFileResult(
          path: 'a.html',
          status: 'passed',
          tests: [wpt.WptTestResult(name: 't', status: 'PASS', message: '')],
        ),
      ];
      final report = wpt.WptRunReport(
        wptDir: '/tmp/wpt',
        generatedAt: DateTime.utc(2026, 1, 1),
        files: results,
        summary: wpt.summarizeWptResults(results),
      );
      final outPath = '${root.path}/nested/report.json';
      wpt.writeWptJsonReport(outPath, report.toJson());
      final decoded = jsonDecode(File(outPath).readAsStringSync()) as Map;
      expect(decoded['schema'], 'wpt-runner/v1');
      expect((decoded['files'] as List).single['path'], 'a.html');
      expect((decoded['summary'] as Map)['testsPassed'], 1);
    });
  });

  group('real engine fixtures', () {
    final engineSkip = _engineSkipReason();
    final fixtureSkip = _fixtureSkipReason();
    final skipReason = engineSkip ?? fixtureSkip;

    test('runs local WPT adapter fixtures', () async {
      final fixtureDir = _fixtureDir();
      final report = await wpt.runWptSuite(
        wptDir: fixtureDir,
        timeout: const Duration(seconds: 8),
      );
      final byPath = {for (final file in report.files) file.path: file};
      expect(byPath.keys.toList()..sort(), [
        'assertions-sync.html',
        'css-selectors.html',
        'dom-basic.html',
        'events-async.html',
        'fail-example.html',
        'promise-fetch.html',
        'unsupported-testdriver.html',
      ]..sort());

      for (final path in [
        'assertions-sync.html',
        'css-selectors.html',
        'dom-basic.html',
        'events-async.html',
        'promise-fetch.html',
      ]) {
        expect(byPath[path]!.status, 'passed',
            reason: '$path: ${byPath[path]!.error}');
        expect(byPath[path]!.tests, hasLength(2), reason: path);
      }
      expect(byPath['fail-example.html']!.status, 'failed');
      expect(byPath['fail-example.html']!.expectedFailure, isTrue);
      expect(byPath['fail-example.html']!.passedTestCount, 1);
      expect(byPath['fail-example.html']!.failedTestCount, 1);
      expect(byPath['unsupported-testdriver.html']!.status, 'unsupported');
      expect(byPath['unsupported-testdriver.html']!.skipReason, isNotNull);

      final s = report.summary;
      expect(s.filesTotal, 7);
      expect(s.filesPassed, 5);
      expect(s.filesFailed, 1);
      expect(s.filesTimeout, 0);
      expect(s.filesUnsupported, 1);
      expect(s.expectedFailuresMatched, 1);
      expect(s.filesWithUnexpectedFailures, 0);
      expect(s.testsTotal, 12);
      expect(s.testsPassed, 11);
      expect(s.testsFailed, 1);
      expect(s.testsTimeout, 0);

      final json = report.toJson();
      expect(json['schema'], 'wpt-runner/v1');
      expect((json['summary'] as Map)['filesPassed'], 5);

      final temp = _makeTempDir('fixture_out');
      addTearDown(() => temp.deleteSync(recursive: true));
      final out = '${temp.path}/wpt.json';
      wpt.writeWptJsonReport(out, json);
      final saved = jsonDecode(File(out).readAsStringSync()) as Map;
      expect((saved['files'] as List), hasLength(7));
    }, skip: skipReason);

    test('reports timeout for a never-completing async test', () async {
      final fixtureDir = _fixtureDir();
      final temp = _makeTempDir('timeout');
      addTearDown(() => temp.deleteSync(recursive: true));
      final harness = File('${fixtureDir.path}/resources/testharness.js');
      _writeFile(
        temp,
        'resources/testharness.js',
        harness.readAsStringSync(),
      );
      _writeFile(
        temp,
        'hang.html',
        '<!doctype html><html><head>'
        '<script src="/resources/testharness.js"></script></head><body>'
        '<script>async_test(function (t) {}, "never completes");</script>'
        '</body></html>',
      );

      final report = await wpt.runWptSuite(
        wptDir: temp,
        timeout: const Duration(milliseconds: 500),
      );
      expect(report.files, hasLength(1));
      final file = report.files.single;
      expect(file.status, 'timeout');
      expect(file.error, isNotNull);
      expect(report.summary.filesTimeout, 1);
      expect(report.summary.filesWithUnexpectedFailures, 1);
      expect(report.summary.testsTimeout, greaterThanOrEqualTo(0));
    }, skip: skipReason);
  });
}
