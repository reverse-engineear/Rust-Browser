// Local WPT-compatible test runner for the Rust browser engine.
//
// Serves a WPT adapter directory (or an upstream WPT checkout containing
// `resources/testharness.js`) over a loopback HTTP server, loads each selected
// HTML test through `PageLoader.fetch` + `BrowserEngine.loadHtml`, pumps
// fetch/XHR, timers and dynamic assets, and waits for testharness completion
// via `window.__wpt_results` (or an injected completion bridge appended to
// upstream `testharness.js`).
//
// Usage (from app/):
//   WEBENGINE_LIB=../engine/target/release/libwebengine.so \
//     dart run tool/wpt_runner.dart [options]
//
// Options:
//   --wpt-dir <dir>      WPT directory (default: $WPT_DIR or ../testdata/wpt_adapter)
//   --subset <pattern>   Filter files (alias: --filter; repeat/comma-join)
//   --timeout <seconds>  Per-file timeout (default: 10)
//   --json               Print JSON report to stdout
//   --out <file>         Write JSON report to file
//   --baseline <file>    Compare against a previous JSON report
//   --list               List matched HTML files without running them
//   --allow-failures     Exit 0 even when tests fail
//   --help               Show help
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../lib/engine/engine.dart';
import '../lib/net/dynamic_asset_loader.dart';
import '../lib/net/page_loader.dart';

const String wptRunnerDefaultDir = '../testdata/wpt_adapter';
const double wptRunnerDefaultTimeoutSeconds = 10.0;

// ---------------------------------------------------------------------------
// CLI options
// ---------------------------------------------------------------------------

class WptOptions {
  final String wptDir;
  final List<String> filters;
  final Duration timeout;
  final bool json;
  final String? outPath;
  final String? baselinePath;
  final bool list;
  final bool allowFailures;
  final bool help;

  const WptOptions({
    required this.wptDir,
    this.filters = const [],
    this.timeout = const Duration(seconds: 10),
    this.json = false,
    this.outPath,
    this.baselinePath,
    this.list = false,
    this.allowFailures = false,
    this.help = false,
  });
}

const String wptRunnerUsage = '''
Usage: dart run tool/wpt_runner.dart [options]
  --wpt-dir <dir>       WPT directory (default: \$WPT_DIR or ../testdata/wpt_adapter)
  --subset <pattern>    Run files whose relative path matches pattern
                        (alias: --filter; repeatable/comma-joined; supports *)
  --timeout <seconds>   Per-file completion timeout in seconds (default: 10)
  --json                Print the JSON report to stdout
  --out <file>          Write the JSON report to <file>
  --baseline <file>     Compare results with a baseline JSON report
  --list                List matched HTML files without opening the engine
  --allow-failures      Exit 0 even when failures occur
  --help                Show this help

Environment:
  WPT_DIR               Default WPT directory when --wpt-dir is omitted
  WEBENGINE_LIB         Path to libwebengine.so used by BrowserEngine.open()
''';

List<String> _splitPatterns(String value) => value
    .split(',')
    .map((part) => part.trim())
    .where((part) => part.isNotEmpty)
    .toList(growable: false);

WptOptions parseWptArgs(
  List<String> args, {
  Map<String, String>? env,
}) {
  final environment = env ?? Platform.environment;
  final envDir = (environment['WPT_DIR'] ?? '').trim();
  var wptDir = envDir.isNotEmpty ? envDir : wptRunnerDefaultDir;
  final filters = <String>[];
  var timeoutSeconds = wptRunnerDefaultTimeoutSeconds;
  var json = false;
  String? outPath;
  String? baselinePath;
  var list = false;
  var allowFailures = false;
  var help = false;

  String requireValue(int index, String option) {
    if (index + 1 >= args.length) {
      throw FormatException('$option requires a value');
    }
    return args[index + 1];
  }

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--help' || arg == '-h') {
      help = true;
    } else if (arg == '--json') {
      json = true;
    } else if (arg == '--list') {
      list = true;
    } else if (arg == '--allow-failures') {
      allowFailures = true;
    } else if (arg == '--wpt-dir') {
      wptDir = requireValue(i, '--wpt-dir');
      i++;
    } else if (arg.startsWith('--wpt-dir=')) {
      wptDir = arg.substring('--wpt-dir='.length);
    } else if (arg == '--subset' || arg == '--filter') {
      final value = requireValue(i, arg);
      filters.addAll(_splitPatterns(value));
      i++;
    } else if (arg.startsWith('--subset=') || arg.startsWith('--filter=')) {
      final eq = arg.indexOf('=');
      filters.addAll(_splitPatterns(arg.substring(eq + 1)));
    } else if (arg == '--timeout') {
      final raw = requireValue(i, '--timeout');
      i++;
      final parsed = double.tryParse(raw);
      if (parsed == null || parsed.isNaN || parsed.isInfinite || parsed <= 0) {
        throw FormatException('--timeout must be a positive number of seconds');
      }
      timeoutSeconds = parsed;
    } else if (arg.startsWith('--timeout=')) {
      final raw = arg.substring('--timeout='.length);
      final parsed = double.tryParse(raw);
      if (parsed == null || parsed.isNaN || parsed.isInfinite || parsed <= 0) {
        throw FormatException('--timeout must be a positive number of seconds');
      }
      timeoutSeconds = parsed;
    } else if (arg == '--out') {
      outPath = requireValue(i, '--out');
      i++;
    } else if (arg.startsWith('--out=')) {
      outPath = arg.substring('--out='.length);
    } else if (arg == '--baseline') {
      baselinePath = requireValue(i, '--baseline');
      i++;
    } else if (arg.startsWith('--baseline=')) {
      baselinePath = arg.substring('--baseline='.length);
    } else {
      throw FormatException('Unknown option: $arg');
    }
  }

  if (wptDir.trim().isEmpty) {
    throw const FormatException('--wpt-dir must not be empty');
  }
  if (outPath != null && outPath.trim().isEmpty) {
    throw const FormatException('--out must not be empty');
  }
  if (baselinePath != null && baselinePath.trim().isEmpty) {
    throw const FormatException('--baseline must not be empty');
  }

  return WptOptions(
    wptDir: wptDir.trim(),
    filters: List.unmodifiable(filters),
    timeout: Duration(microseconds: (timeoutSeconds * 1000000).round()),
    json: json,
    outPath: outPath,
    baselinePath: baselinePath,
    list: list,
    allowFailures: allowFailures,
    help: help,
  );
}

String resolveWptDir(
  String requested, {
  Map<String, String>? env,
  Directory? cwd,
}) {
  final base = cwd ?? Directory.current;
  final candidates = <String>[];
  void addCandidate(String value) {
    if (value.trim().isEmpty) return;
    final normalized = File(value).isAbsolute
        ? value
        : '${base.path}${Platform.pathSeparator}$value';
    if (!candidates.contains(normalized)) candidates.add(normalized);
  }

  addCandidate(requested);
  final environment = env ?? Platform.environment;
  final envDir = (environment['WPT_DIR'] ?? '').trim();
  if (envDir.isNotEmpty) addCandidate(envDir);
  if (requested == wptRunnerDefaultDir) {
    addCandidate('testdata/wpt_adapter');
    addCandidate('app/../testdata/wpt_adapter');
  }
  if ((environment['WPT_DIR'] ?? '').trim().isEmpty) {
    addCandidate(wptRunnerDefaultDir);
  }

  for (final candidate in candidates) {
    final dir = Directory(candidate);
    if (dir.existsSync()) return dir.absolute.path;
  }
  throw StateError(
    'Could not locate WPT directory (tried: ${candidates.join(', ')})',
  );
}

String _normalizeRelPath(String path) {
  var normalized = path.replaceAll('\\', '/');
  while (normalized.startsWith('./')) {
    normalized = normalized.substring(2);
  }
  while (normalized.startsWith('/')) {
    normalized = normalized.substring(1);
  }
  return normalized;
}

List<String> discoverWptFiles(
  Directory wptDir, {
  List<String> filters = const [],
}) {
  final root = wptDir.absolute;
  final results = <String>[];
  final regexes = <RegExp>[];

  for (final pattern in filters) {
    for (final raw in _splitPatterns(pattern)) {
      if (raw.contains('*') || raw.contains('?')) {
        final escaped = RegExp.escape(raw)
            .replaceAll(r'\*', '.*')
            .replaceAll(r'\?', '.');
        regexes.add(RegExp('^$escaped\$', caseSensitive: false));
      } else {
        regexes.add(RegExp(RegExp.escape(raw), caseSensitive: false));
      }
    }
  }

  void visit(Directory dir) {
    List<FileSystemEntity> entities;
    try {
      entities = dir.listSync(followLinks: false);
    } catch (_) {
      return;
    }
    entities.sort((a, b) => a.path.compareTo(b.path));
    for (final entity in entities) {
      final parts = entity.path.replaceAll('\\', '/').split('/');
      final name = parts.isEmpty ? entity.path : parts.last;
      if (entity is Directory) {
        if (name.startsWith('.') ||
            name == 'resources' ||
            name == 'tools' ||
            name == 'node_modules') {
          continue;
        }
        visit(entity);
      } else if (entity is File) {
        final lower = name.toLowerCase();
        if (!lower.endsWith('.html') && !lower.endsWith('.htm')) continue;
        final relative = _normalizeRelPath(
          entity.absolute.path.substring(root.path.length),
        );
        if (regexes.isNotEmpty &&
            !regexes.any((regex) => regex.hasMatch(relative))) {
          continue;
        }
        results.add(relative);
      }
    }
  }

  visit(root);
  results.sort();
  return results;
}

// ---------------------------------------------------------------------------
// Expectations / baseline helpers
// ---------------------------------------------------------------------------

class WptExpectations {
  final Map<String, String> expectedFailures;

  const WptExpectations({this.expectedFailures = const {}});

  static WptExpectations load(Directory wptDir) {
    final file = File('${wptDir.path}/expectations.json');
    if (!file.existsSync()) return const WptExpectations();
    try {
      return WptExpectations.parseJson(file.readAsStringSync());
    } catch (_) {
      return const WptExpectations();
    }
  }

  static WptExpectations parseJson(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const WptExpectations();
    final rawExpected = decoded['expectedFailures'];
    if (rawExpected is! Map) return const WptExpectations();
    final failures = <String, String>{};
    rawExpected.forEach((key, value) {
      final path = _normalizeRelPath('$key');
      failures[path] = value == null ? '' : '$value';
    });
    return WptExpectations(expectedFailures: Map.unmodifiable(failures));
  }

  String? reasonFor(String relativePath) =>
      expectedFailures[_normalizeRelPath(relativePath)];

  bool isExpectedFailure(String relativePath) =>
      expectedFailures.containsKey(_normalizeRelPath(relativePath));
}

Map<String, dynamic> compareWptBaseline(
  Map<String, dynamic> baseline,
  List<WptFileResult> current,
) {
  final baselineStatuses = <String, String>{};
  final rawFiles = baseline['files'];
  if (rawFiles is List) {
    for (final entry in rawFiles) {
      if (entry is! Map) continue;
      final path = _normalizeRelPath('${entry['path'] ?? ''}');
      if (path.isEmpty) continue;
      baselineStatuses[path] = '${entry['status'] ?? 'unknown'}'.toLowerCase();
    }
  } else if (rawFiles is Map) {
    rawFiles.forEach((key, value) {
      final path = _normalizeRelPath('$key');
      if (value is Map) {
        baselineStatuses[path] = '${value['status'] ?? 'unknown'}'.toLowerCase();
      } else {
        baselineStatuses[path] = '$value'.toLowerCase();
      }
    });
  }

  final currentStatuses = <String, String>{
    for (final result in current) _normalizeRelPath(result.path): result.status,
  };
  final regressions = <Map<String, dynamic>>[];
  final fixed = <Map<String, dynamic>>[];
  final changed = <Map<String, dynamic>>[];
  for (final entry in baselineStatuses.entries) {
    final currentStatus = currentStatuses[entry.key];
    if (currentStatus == null) continue;
    if (entry.value != currentStatus) {
      changed.add({
        'path': entry.key,
        'from': entry.value,
        'to': currentStatus,
      });
      if (entry.value == 'passed' && currentStatus != 'passed') {
        regressions.add({
          'path': entry.key,
          'from': entry.value,
          'to': currentStatus,
        });
      } else if (entry.value != 'passed' && currentStatus == 'passed') {
        fixed.add({
          'path': entry.key,
          'from': entry.value,
          'to': currentStatus,
        });
      }
    }
  }
  final added = currentStatuses.keys
      .where((path) => !baselineStatuses.containsKey(path))
      .toList()
    ..sort();
  final removed = baselineStatuses.keys
      .where((path) => !currentStatuses.containsKey(path))
      .toList()
    ..sort();

  return {
    'baselineFiles': baselineStatuses.length,
    'currentFiles': currentStatuses.length,
    'regressionCount': regressions.length,
    'fixedCount': fixed.length,
    'regressions': regressions,
    'fixed': fixed,
    'changed': changed,
    'added': added,
    'removed': removed,
  };
}

int baselineRegressionCount(Map<String, dynamic>? comparison) {
  if (comparison == null) return 0;
  final value = comparison['regressionCount'];
  return value is num ? value.toInt() : 0;
}

// ---------------------------------------------------------------------------
// Harness result model / parsing
// ---------------------------------------------------------------------------

const String wptStatusPass = 'PASS';
const String wptStatusFail = 'FAIL';
const String wptStatusTimeout = 'TIMEOUT';
const String wptStatusNotRun = 'NOTRUN';
const String wptStatusPreconditionFailed = 'PRECONDITION_FAILED';
const String wptStatusError = 'ERROR';
const String wptStatusUnknown = 'UNKNOWN';

String normalizeStatus(dynamic value) {
  if (value is num) {
    switch (value.toInt()) {
      case 0:
        return wptStatusPass;
      case 1:
        return wptStatusFail;
      case 2:
        return wptStatusTimeout;
      case 3:
        return wptStatusNotRun;
      case 4:
        return wptStatusPreconditionFailed;
      default:
        return wptStatusFail;
    }
  }
  if (value == null) return wptStatusFail;
  final text = '$value'.trim().toUpperCase();
  switch (text) {
    case '0':
    case 'PASS':
    case 'PASSED':
    case 'OK':
      return wptStatusPass;
    case '1':
    case 'FAIL':
    case 'FAILED':
    case 'ERROR':
      return wptStatusFail;
    case '2':
    case 'TIMEOUT':
      return wptStatusTimeout;
    case '3':
    case 'NOTRUN':
      return wptStatusNotRun;
    case '4':
    case 'PRECONDITION_FAILED':
      return wptStatusPreconditionFailed;
    default:
      return text.isEmpty ? wptStatusFail : wptStatusUnknown;
  }
}

String _normalizeHarnessStatus(dynamic value) {
  if (value == null) return 'OK';
  if (value is num) {
    switch (value.toInt()) {
      case 0:
        return 'OK';
      case 1:
        return 'ERROR';
      case 2:
        return 'TIMEOUT';
      case 3:
        return 'PRECONDITION_FAILED';
      default:
        return 'ERROR';
    }
  }
  final text = '$value'.trim().toUpperCase();
  if (text == 'PASS' || text == 'PASSED') return 'OK';
  if (text == 'OK' ||
      text == 'ERROR' ||
      text == 'TIMEOUT' ||
      text == 'PRECONDITION_FAILED') {
    return text;
  }
  if (text == 'FAIL' || text == 'FAILED') return 'ERROR';
  return 'OK';
}

class WptSubtest {
  final String name;
  final String status;
  final String message;
  final List<WptSubtest> subtests;

  const WptSubtest({
    required this.name,
    required this.status,
    required this.message,
    this.subtests = const [],
  });

  bool get passed => status == wptStatusPass;

  Map<String, dynamic> toJson() => {
        'name': name,
        'status': status,
        'message': message,
        if (subtests.isNotEmpty)
          'subtests': subtests.map((subtest) => subtest.toJson()).toList(),
      };
}

class WptTestResult {
  final String name;
  final String status;
  final String message;
  final List<WptSubtest> subtests;

  const WptTestResult({
    required this.name,
    required this.status,
    required this.message,
    this.subtests = const [],
  });

  bool get passed => status == wptStatusPass;

  Map<String, dynamic> toJson() => {
        'name': name,
        'status': status,
        'message': message,
        'subtests': subtests.map((subtest) => subtest.toJson()).toList(),
      };
}

class WptHarnessOutput {
  final String status;
  final String message;
  final bool complete;
  final List<WptTestResult> tests;

  const WptHarnessOutput({
    required this.status,
    required this.message,
    required this.complete,
    required this.tests,
  });
}

List<WptSubtest> _parseSubtests(dynamic raw) {
  if (raw is! List) return const [];
  final out = <WptSubtest>[];
  for (final item in raw) {
    if (item is! Map) continue;
    final map = item.map((key, value) => MapEntry('$key', value));
    out.add(WptSubtest(
      name: '${map['name'] ?? ''}',
      status: normalizeStatus(map['status']),
      message: '${map['message'] ?? ''}',
      subtests: _parseSubtests(map['subtests']),
    ));
  }
  return List.unmodifiable(out);
}

WptTestResult _parseTestEntry(dynamic raw) {
  if (raw is! Map) {
    throw const FormatException('Test result entry is not an object');
  }
  final map = raw.map((key, value) => MapEntry('$key', value));
  return WptTestResult(
    name: '${map['name'] ?? ''}',
    status: normalizeStatus(map['status']),
    message: '${map['message'] ?? ''}',
    subtests: _parseSubtests(map['subtests']),
  );
}

WptHarnessOutput parseHarnessMap(
  Map<String, dynamic> map, {
  bool? defaultComplete,
}) {
  final rawTests = map['tests'];
  final List<WptTestResult> tests;
  if (rawTests == null) {
    throw const FormatException('Harness result is missing tests array');
  } else if (rawTests is List) {
    tests = List.unmodifiable(rawTests.map(_parseTestEntry));
  } else {
    throw const FormatException('Harness tests field is not an array');
  }
  final complete = map.containsKey('complete')
      ? map['complete'] == true
      : (defaultComplete ?? true);
  return WptHarnessOutput(
    status: _normalizeHarnessStatus(map['status']),
    message: map['message'] == null ? '' : '${map['message']}',
    complete: complete,
    tests: tests,
  );
}

WptHarnessOutput parseHarnessResults(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    throw const FormatException('Empty harness result JSON');
  }
  dynamic decoded;
  try {
    decoded = jsonDecode(trimmed);
  } catch (e) {
    throw FormatException('Malformed harness result JSON: $e');
  }
  if (decoded is List) {
    return WptHarnessOutput(
      status: 'OK',
      message: '',
      complete: true,
      tests: List.unmodifiable(decoded.map(_parseTestEntry)),
    );
  }
  if (decoded is Map) {
    return parseHarnessMap(
      decoded.map((key, value) => MapEntry('$key', value)),
    );
  }
  throw const FormatException('Harness result must be a JSON object');
}

class WptFileResult {
  final String path;
  final String status;
  final bool expectedFailure;
  final String? expectedReason;
  final String harnessStatus;
  final String harnessMessage;
  final String? error;
  final String? skipReason;
  final int elapsedMs;
  final List<WptTestResult> tests;

  const WptFileResult({
    required this.path,
    required this.status,
    this.expectedFailure = false,
    this.expectedReason,
    this.harnessStatus = '',
    this.harnessMessage = '',
    this.error,
    this.skipReason,
    this.elapsedMs = 0,
    this.tests = const [],
  });

  bool get passed => status == 'passed';
  bool get hasFailure => status == 'failed' || status == 'timeout';
  bool get effectiveFailure => hasFailure && !expectedFailure;

  int get passedTestCount =>
      tests.where((test) => test.status == wptStatusPass).length;
  int get failedTestCount => tests.where((test) {
        final status = test.status;
        return status != wptStatusPass &&
            status != wptStatusTimeout &&
            status != wptStatusNotRun;
      }).length;
  int get timeoutTestCount =>
      tests.where((test) => test.status == wptStatusTimeout).length;
  int get notRunTestCount =>
      tests.where((test) => test.status == wptStatusNotRun).length;

  Map<String, dynamic> toJson() => {
        'path': path,
        'status': status,
        'expectedFailure': expectedFailure,
        if (expectedReason != null) 'expectedReason': expectedReason,
        'harnessStatus': harnessStatus,
        'harnessMessage': harnessMessage,
        if (error != null) 'error': error,
        if (skipReason != null) 'skipReason': skipReason,
        'elapsedMs': elapsedMs,
        'tests': tests.map((test) => test.toJson()).toList(),
      };
}

class WptSummary {
  final int filesTotal;
  final int filesPassed;
  final int filesFailed;
  final int filesTimeout;
  final int filesUnsupported;
  final int filesWithUnexpectedFailures;
  final int expectedFailuresMatched;
  final int expectedFailuresUnexpectedPass;
  final int testsTotal;
  final int testsPassed;
  final int testsFailed;
  final int testsTimeout;
  final int testsNotRun;

  const WptSummary({
    required this.filesTotal,
    required this.filesPassed,
    required this.filesFailed,
    required this.filesTimeout,
    required this.filesUnsupported,
    required this.filesWithUnexpectedFailures,
    required this.expectedFailuresMatched,
    required this.expectedFailuresUnexpectedPass,
    required this.testsTotal,
    required this.testsPassed,
    required this.testsFailed,
    required this.testsTimeout,
    required this.testsNotRun,
  });

  bool get hasUnexpectedFailures => filesWithUnexpectedFailures > 0;

  Map<String, dynamic> toJson() => {
        'filesTotal': filesTotal,
        'filesPassed': filesPassed,
        'filesFailed': filesFailed,
        'filesTimeout': filesTimeout,
        'filesUnsupported': filesUnsupported,
        'filesWithUnexpectedFailures': filesWithUnexpectedFailures,
        'expectedFailuresMatched': expectedFailuresMatched,
        'expectedFailuresUnexpectedPass': expectedFailuresUnexpectedPass,
        'testsTotal': testsTotal,
        'testsPassed': testsPassed,
        'testsFailed': testsFailed,
        'testsTimeout': testsTimeout,
        'testsNotRun': testsNotRun,
      };
}

WptSummary summarizeWptResults(List<WptFileResult> results) {
  var filesPassed = 0;
  var filesFailed = 0;
  var filesTimeout = 0;
  var filesUnsupported = 0;
  var filesWithUnexpectedFailures = 0;
  var expectedFailuresMatched = 0;
  var expectedFailuresUnexpectedPass = 0;
  var testsTotal = 0;
  var testsPassed = 0;
  var testsFailed = 0;
  var testsTimeout = 0;
  var testsNotRun = 0;

  for (final result in results) {
    switch (result.status) {
      case 'passed':
        filesPassed++;
        break;
      case 'failed':
        filesFailed++;
        break;
      case 'timeout':
        filesTimeout++;
        break;
      case 'unsupported':
        filesUnsupported++;
        break;
      default:
        filesFailed++;
        break;
    }
    if (result.expectedFailure) {
      if (result.hasFailure) {
        expectedFailuresMatched++;
      } else if (result.passed) {
        expectedFailuresUnexpectedPass++;
      }
    }
    if (result.effectiveFailure) filesWithUnexpectedFailures++;

    for (final test in result.tests) {
      testsTotal++;
      switch (test.status) {
        case wptStatusPass:
          testsPassed++;
          break;
        case wptStatusTimeout:
          testsTimeout++;
          break;
        case wptStatusNotRun:
          testsNotRun++;
          break;
        default:
          testsFailed++;
          break;
      }
    }
  }

  return WptSummary(
    filesTotal: results.length,
    filesPassed: filesPassed,
    filesFailed: filesFailed,
    filesTimeout: filesTimeout,
    filesUnsupported: filesUnsupported,
    filesWithUnexpectedFailures: filesWithUnexpectedFailures,
    expectedFailuresMatched: expectedFailuresMatched,
    expectedFailuresUnexpectedPass: expectedFailuresUnexpectedPass,
    testsTotal: testsTotal,
    testsPassed: testsPassed,
    testsFailed: testsFailed,
    testsTimeout: testsTimeout,
    testsNotRun: testsNotRun,
  );
}

class WptRunReport {
  final String wptDir;
  final DateTime generatedAt;
  final List<WptFileResult> files;
  final WptSummary summary;
  final List<String> filters;
  final int timeoutMs;

  const WptRunReport({
    required this.wptDir,
    required this.generatedAt,
    required this.files,
    required this.summary,
    this.filters = const [],
    this.timeoutMs = 0,
  });

  Map<String, dynamic> toJson() => {
        'schema': 'wpt-runner/v1',
        'wptDir': wptDir,
        'generatedAt': generatedAt.toUtc().toIso8601String(),
        'filters': filters,
        'timeoutMs': timeoutMs,
        'summary': summary.toJson(),
        'files': files.map((file) => file.toJson()).toList(),
      };
}

// ---------------------------------------------------------------------------
// Local HTTP server
// ---------------------------------------------------------------------------

String mimeTypeForPath(String path) {
  final lower = path.toLowerCase();
  if (lower.endsWith('.html') || lower.endsWith('.htm')) {
    return 'text/html; charset=utf-8';
  }
  if (lower.endsWith('.css')) return 'text/css; charset=utf-8';
  if (lower.endsWith('.js') || lower.endsWith('.mjs')) {
    return 'text/javascript; charset=utf-8';
  }
  if (lower.endsWith('.json')) return 'application/json; charset=utf-8';
  if (lower.endsWith('.svg')) return 'image/svg+xml; charset=utf-8';
  if (lower.endsWith('.txt') || lower.endsWith('.md')) {
    return 'text/plain; charset=utf-8';
  }
  if (lower.endsWith('.xml')) return 'application/xml; charset=utf-8';
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.gif')) return 'image/gif';
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.ico')) return 'image/x-icon';
  if (lower.endsWith('.woff')) return 'font/woff';
  if (lower.endsWith('.woff2')) return 'font/woff2';
  if (lower.endsWith('.ttf')) return 'font/ttf';
  if (lower.endsWith('.wasm')) return 'application/wasm';
  if (lower.endsWith('.mp4')) return 'video/mp4';
  if (lower.endsWith('.webm')) return 'video/webm';
  if (lower.endsWith('.mp3')) return 'audio/mpeg';
  if (lower.endsWith('.wav')) return 'audio/wav';
  return 'application/octet-stream';
}

const String wptHarnessBridgeJs = r'''
/* Injected by tool/wpt_runner.dart for upstream WPT testharness.js builds. */
(function () {
  'use strict';
  if (window.__wpt_bridge_installed) return;
  window.__wpt_bridge_installed = true;

  function statusName(value) {
    if (typeof value === 'number') {
      if (value === 0) return 'PASS';
      if (value === 1) return 'FAIL';
      if (value === 2) return 'TIMEOUT';
      if (value === 3) return 'NOTRUN';
      if (value === 4) return 'PRECONDITION_FAILED';
      return 'FAIL';
    }
    if (value === null || value === undefined) return 'FAIL';
    var text = String(value).trim().toUpperCase();
    if (text === '0' || text === 'PASS' || text === 'PASSED' || text === 'OK') return 'PASS';
    if (text === '1' || text === 'FAIL' || text === 'FAILED' || text === 'ERROR') return 'FAIL';
    if (text === '2' || text === 'TIMEOUT') return 'TIMEOUT';
    if (text === '3' || text === 'NOTRUN') return 'NOTRUN';
    if (text === '4' || text === 'PRECONDITION_FAILED') return 'PRECONDITION_FAILED';
    return text || 'FAIL';
  }

  function serializeSubtests(list) {
    var out = [];
    if (!list || !list.length) return out;
    for (var i = 0; i < list.length; i++) {
      var sub = list[i] || {};
      out.push({
        name: String(sub.name === undefined ? '' : sub.name),
        status: statusName(sub.status),
        message: String(sub.message === undefined ? '' : sub.message),
        subtests: serializeSubtests(sub.subtests)
      });
    }
    return out;
  }

  function serializeTest(test) {
    var item = test || {};
    return {
      name: String(item.name === undefined ? '' : item.name),
      status: statusName(item.status),
      message: String(item.message === undefined ? '' : item.message),
      subtests: serializeSubtests(item.subtests)
    };
  }

  function publish(tests, harnessStatus) {
    if (window.__wpt_results && window.__wpt_results.complete === true) return;
    var entries = [];
    var list = tests || [];
    for (var i = 0; i < list.length; i++) entries.push(serializeTest(list[i]));
    var raw = harnessStatus ? harnessStatus.status : 0;
    var status = 'OK';
    if (typeof raw === 'number') {
      if (raw === 1) status = 'ERROR';
      else if (raw === 2) status = 'TIMEOUT';
      else if (raw === 3) status = 'PRECONDITION_FAILED';
    } else if (raw !== undefined && raw !== null) {
      var text = String(raw).toUpperCase();
      if (text === 'ERROR' || text === 'TIMEOUT' || text === 'PRECONDITION_FAILED') status = text;
    }
    window.__wpt_results = {
      status: status,
      message: String(harnessStatus && harnessStatus.message ? harnessStatus.message : ''),
      complete: true,
      tests: entries
    };
    window.__wpt_done = true;
  }

  if (typeof add_completion_callback === 'function') {
    try {
      add_completion_callback(function (tests, harnessStatus) {
        try {
          publish(tests, harnessStatus);
        } catch (error) {
          window.__wpt_results = {
            status: 'ERROR',
            message: String(error),
            complete: true,
            tests: []
          };
          window.__wpt_done = true;
        }
      });
    } catch (error) {}
  }
})();
''';

class WptServer {
  final HttpServer _server;
  final Directory rootDir;
  final List<String> requestedPaths = <String>[];

  WptServer._(this._server, this.rootDir) {
    _server.listen(_handle);
  }

  int get port => _server.port;
  String get baseUrl => 'http://127.0.0.1:$port';

  static Future<WptServer> start({required Directory rootDir}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return WptServer._(server, rootDir.absolute);
  }

  void clearRequests() => requestedPaths.clear();
  Future<void> close() => _server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    requestedPaths.add(req.uri.path);
    try {
      if (req.method != 'GET' && req.method != 'HEAD') {
        await _respondText(req, 'Method Not Allowed', status: 405);
        return;
      }
      final decodedPath = _safeDecodePath(req.uri.path);
      if (decodedPath.contains('\\') ||
          decodedPath.contains('\u0000') ||
          decodedPath.split('/').any((s) => s == '..' || s == '.')) {
        await _respondText(req, 'Bad path', status: 400);
        return;
      }
      final relative = decodedPath.startsWith('/')
          ? decodedPath.substring(1)
          : decodedPath;
      final rootPath = rootDir.path;
      final targetPath =
          relative.isEmpty ? rootPath : '$rootPath/$relative';
      final type = FileSystemEntity.typeSync(targetPath, followLinks: false);

      if (type == FileSystemEntityType.directory) {
        if (!req.uri.path.endsWith('/')) {
          final query = req.uri.query.isEmpty ? '' : '?${req.uri.query}';
          await _respondText(
            req,
            '',
            status: 301,
            headers: {'Location': '${req.uri.path}/$query'},
          );
          return;
        }
        final index = File('$targetPath/index.html');
        if (index.existsSync()) {
          await _serveFile(req, index);
        } else {
          await _serveDirectoryListing(req, Directory(targetPath), relative);
        }
        return;
      }

      if (type == FileSystemEntityType.file) {
        await _serveFile(req, File(targetPath));
        return;
      }

      await _respondText(
        req,
        '<!doctype html><html><head><title>404 Not Found</title></head>'
        '<body><h1>Not Found</h1><p>Missing: ${_escapeHtml(decodedPath)}</p></body></html>',
        status: 404,
        contentType: 'text/html; charset=utf-8',
      );
    } catch (error) {
      try {
        await _respondText(
          req,
          'WPT server error: $error',
          status: 500,
        );
      } catch (_) {
        // Response may already be closed.
      }
    }
  }

  String _safeDecodePath(String raw) {
    try {
      return Uri.decodeComponent(raw);
    } catch (_) {
      return raw;
    }
  }

  Future<void> _serveFile(HttpRequest req, File file) async {
    final mime = mimeTypeForPath(file.path);
    final res = req.response;
    res.statusCode = 200;
    res.headers.set(HttpHeaders.contentTypeHeader, mime);
    res.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    res.headers.set('Access-Control-Allow-Origin', '*');
    if (req.method == 'HEAD') {
      await res.close();
      return;
    }

    final bytes = await file.readAsBytes();
    if (file.path.replaceAll('\\', '/').endsWith('resources/testharness.js')) {
      final raw = utf8.decode(bytes, allowMalformed: true);
      if (!raw.contains('__wpt_results')) {
        final patched = '$raw\n$wptHarnessBridgeJs';
        res.add(utf8.encode(patched));
        await res.close();
        return;
      }
    }
    res.add(bytes);
    await res.close();
  }

  Future<void> _serveDirectoryListing(
    HttpRequest req,
    Directory directory,
    String relative,
  ) async {
    List<FileSystemEntity> entities;
    try {
      entities = directory.listSync(followLinks: false);
    } catch (_) {
      entities = const [];
    }
    entities.sort((a, b) => a.path.compareTo(b.path));
    final buf = StringBuffer()
      ..write('<!doctype html><html><head><title>Index of /')
      ..write(_escapeHtml(relative))
      ..write('</title></head><body><h1>Index of /')
      ..write(_escapeHtml(relative))
      ..write('</h1><ul>');
    for (final entity in entities) {
      final name = entity.path.split(Platform.pathSeparator).last;
      final isDir = entity is Directory;
      final href = Uri.encodeComponent(name) + (isDir ? '/' : '');
      buf
        ..write('<li><a href="')
        ..write(href)
        ..write('">')
        ..write(_escapeHtml(name + (isDir ? '/' : '')))
        ..write('</a></li>');
    }
    buf.write('</ul></body></html>');
    await _respondText(
      req,
      buf.toString(),
      contentType: 'text/html; charset=utf-8',
    );
  }

  Future<void> _respondText(
    HttpRequest req,
    String body, {
    int status = 200,
    String contentType = 'text/plain; charset=utf-8',
    Map<String, String> headers = const {},
  }) async {
    final res = req.response;
    res.statusCode = status;
    res.headers.set(HttpHeaders.contentTypeHeader, contentType);
    res.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    res.headers.set('Access-Control-Allow-Origin', '*');
    headers.forEach(res.headers.set);
    if (req.method != 'HEAD') res.write(body);
    await res.close();
  }

  String _escapeHtml(String input) => input
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');
}

// ---------------------------------------------------------------------------
// Runtime pumping and file execution
// ---------------------------------------------------------------------------

String? detectUnsupportedHtml(String html) {
  final lower = html.toLowerCase();
  final driverScript =
      RegExp(r'testdriver(?:-[\w-]+)?\.js', caseSensitive: false);
  final driverCall = RegExp(r'\btest_driver\s*\.', caseSensitive: false);
  if (driverScript.hasMatch(lower) || driverCall.hasMatch(html)) {
    return 'requires WebDriver testdriver.js (unsupported by headless runner)';
  }
  return null;
}

const String _harnessStateExpression = r'''
(function () {
  try {
    var out = {
      hasHarness: (typeof test === 'function' ||
                   typeof async_test === 'function' ||
                   typeof promise_test === 'function')
    };
    out.done = (typeof window.__wpt_done !== 'undefined') ? !!window.__wpt_done : false;
    if (window.__wpt_results && typeof window.__wpt_results === 'object') {
      out.results = window.__wpt_results;
    }
    if (window.__wpt_partial && typeof window.__wpt_partial === 'object') {
      out.partial = window.__wpt_partial;
    }
    if (window.__wpt_report && typeof window.__wpt_report === 'object') {
      out.report = window.__wpt_report;
    }
    return JSON.stringify(out);
  } catch (error) {
    return JSON.stringify({ error: String(error) });
  }
})()
''';

Map<String, dynamic>? _readHarnessState(BrowserEngine engine) {
  try {
    final raw = engine.jsEval(_harnessStateExpression);
    if (raw.trim().isEmpty) return null;
    final decoded = jsonDecode(raw);
    if (decoded is Map) {
      return decoded.map((key, value) => MapEntry('$key', value));
    }
  } catch (_) {
    // Ignore transient eval/parse failures while the page is settling.
  }
  return null;
}

List<Map<String, dynamic>> _drainEngineRequests(BrowserEngine engine) {
  final raw = engine.jsDrainRequests();
  if (raw.trim().isEmpty) return const [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return decoded
          .whereType<Map>()
          .map((entry) => entry.map((key, value) => MapEntry('$key', value)))
          .toList();
    }
  } catch (_) {
    // Ignore malformed queue output.
  }
  return const [];
}

String _resolveRequestUrl(String baseUrl, String rawUrl) {
  try {
    return Uri.parse(baseUrl).resolve(rawUrl).toString();
  } catch (_) {
    return rawUrl;
  }
}

void _flushMicrotasks(BrowserEngine engine) {
  try {
    engine.jsEval('0');
  } catch (_) {
    // Classic-only realms may not be evaluable; harmless.
  }
}

class _PumpOutcome {
  final WptHarnessOutput? completed;
  final WptHarnessOutput? partial;
  final bool timedOut;
  final String? error;
  final int elapsedMs;
  final int pumpRounds;
  final int handledRequestCount;

  const _PumpOutcome({
    this.completed,
    this.partial,
    this.timedOut = false,
    this.error,
    required this.elapsedMs,
    required this.pumpRounds,
    required this.handledRequestCount,
  });
}

WptHarnessOutput? _tryParseHarness(dynamic raw) {
  if (raw is! Map) return null;
  try {
    return parseHarnessMap(
      raw.map((key, value) => MapEntry('$key', value)),
      defaultComplete: true,
    );
  } catch (_) {
    return null;
  }
}

Future<_PumpOutcome> _pumpWptRuntime({
  required BrowserEngine engine,
  required DynamicAssetLoader? dynamicLoader,
  required String baseUrl,
  required Duration timeout,
}) async {
  final sw = Stopwatch()..start();
  var pumpRounds = 0;
  var handledRequests = 0;
  var idleRounds = 0;
  var timedOut = false;
  String? error;
  WptHarnessOutput? completed;
  WptHarnessOutput? partial;

  while (true) {
    if (sw.elapsedMilliseconds >= timeout.inMilliseconds) {
      timedOut = true;
      break;
    }
    pumpRounds++;
    var worked = false;

    if (dynamicLoader != null && !dynamicLoader.isDisposed) {
      final before = dynamicLoader.resolved + dynamicLoader.failed;
      try {
        await dynamicLoader.pump();
      } catch (_) {
        // Dynamic asset failures surface through page assertions.
      }
      if (dynamicLoader.resolved + dynamicLoader.failed > before) {
        worked = true;
      }
    }

    final requests = _drainEngineRequests(engine);
    if (requests.isNotEmpty) {
      worked = true;
      for (final request in requests) {
        final id = (request['id'] as num?)?.toInt() ?? 0;
        final rawUrl = '${request['url'] ?? ''}';
        final method = '${request['method'] ?? 'GET'}'.toUpperCase();
        final body = '${request['body'] ?? ''}';
        final headers = <String, String>{};
        final rawHeaders = request['headers'];
        if (rawHeaders is Map) {
          rawHeaders.forEach((key, value) => headers['$key'] = '$value');
        }
        final resolved = _resolveRequestUrl(baseUrl, rawUrl);
        handledRequests++;
        try {
          final response = await PageLoader.send(
            engine,
            resolved,
            method: method,
            body: (method == 'GET' || method == 'HEAD') ? null : body,
            headers: headers,
          ).timeout(const Duration(seconds: 4));
          engine.jsResolveRequest(id, response.status, response.body);
        } catch (e) {
          engine.jsResolveRequest(id, 0, '', error: '$e');
        }
      }
      _flushMicrotasks(engine);
    }

    var state = _readHarnessState(engine);
    bool? hasHarness;
    if (state != null) {
      hasHarness = state['hasHarness'] == true;
      final resultsRaw = state['results'];
      if (resultsRaw is Map) {
        try {
          final candidate = parseHarnessMap(
            resultsRaw.map((key, value) => MapEntry('$key', value)),
            defaultComplete: true,
          );
          if (candidate.complete) {
            completed = candidate;
            break;
          }
        } catch (parseError) {
          if (resultsRaw['complete'] == true) {
            error = 'Malformed harness results: $parseError';
            break;
          }
        }
      }
      final partialRaw = state['partial'];
      if (partialRaw is Map) {
        final candidate = _tryParseHarness(partialRaw);
        if (candidate != null) partial = candidate;
      }
      if (state['done'] == true && resultsRaw == null) {
        final report = state['report'];
        if (report is Map && report['complete'] == true) {
          error = 'Harness reported completion without test results';
          break;
        }
      }
    }

    var ranTimer = false;
    final nextMs = _nextTimerMs(engine);
    if (nextMs >= 0) {
      final waitMs = nextMs.ceil();
      if (waitMs <= 0) {
        ranTimer = _runTimers(engine);
      } else {
        final remaining = timeout.inMilliseconds - sw.elapsedMilliseconds;
        if (remaining <= 0) {
          timedOut = true;
          break;
        }
        final slice = waitMs < 50 ? waitMs : 50;
        await Future<void>.delayed(
          Duration(milliseconds: slice < remaining ? slice : remaining),
        );
        ranTimer = _runTimers(engine);
      }
      if (ranTimer) {
        worked = true;
        _flushMicrotasks(engine);
      }
    }

    state = _readHarnessState(engine);
    if (state != null) {
      hasHarness = state['hasHarness'] == true;
      final resultsRaw = state['results'];
      if (resultsRaw is Map) {
        try {
          final candidate = parseHarnessMap(
            resultsRaw.map((key, value) => MapEntry('$key', value)),
            defaultComplete: true,
          );
          if (candidate.complete) {
            completed = candidate;
            break;
          }
        } catch (parseError) {
          if (resultsRaw['complete'] == true) {
            error = 'Malformed harness results: $parseError';
            break;
          }
        }
      }
      final partialRaw = state['partial'];
      if (partialRaw is Map) {
        final candidate = _tryParseHarness(partialRaw);
        if (candidate != null) partial = candidate;
      }
    }

    if (!worked) {
      idleRounds++;
      if (idleRounds >= 20 && nextMs < 0) {
        if (hasHarness == true || partial != null) {
          timedOut = true;
          error = 'Harness did not complete; no pending timers or requests';
        } else {
          error = 'No WPT testharness results (testharness.js missing or page did not load)';
        }
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    } else {
      idleRounds = 0;
      await Future<void>.delayed(Duration.zero);
    }

    if (sw.elapsedMilliseconds >= timeout.inMilliseconds) {
      timedOut = true;
      break;
    }
  }

  if (completed == null) {
    final state = _readHarnessState(engine);
    if (state != null) {
      final resultsRaw = state['results'];
      if (resultsRaw is Map) {
        final candidate = _tryParseHarness(resultsRaw);
        if (candidate != null && candidate.complete) completed = candidate;
      }
      final partialRaw = state['partial'];
      if (partialRaw is Map) {
        final candidate = _tryParseHarness(partialRaw);
        if (candidate != null) partial = candidate;
      }
    }
  }

  return _PumpOutcome(
    completed: completed,
    partial: partial,
    timedOut: timedOut && completed == null,
    error: error,
    elapsedMs: sw.elapsedMilliseconds,
    pumpRounds: pumpRounds,
    handledRequestCount: handledRequests,
  );
}

int _nextTimerMs(BrowserEngine engine) {
  try {
    return engine.jsNextTimerMs().ceil();
  } catch (_) {
    return -1;
  }
}

bool _runTimers(BrowserEngine engine) {
  try {
    final ran = engine.jsRunTimers();
    if (ran > 0) {
      _flushMicrotasks(engine);
      return true;
    }
  } catch (_) {
    // Ignore timer bridge errors.
  }
  return false;
}

void _resetEngine(BrowserEngine engine) {
  engine.clearCookies();
  engine.storageClear();
  engine.clearStylesheets();
  engine.clearModules();
  engine.clearImportMap();
  engine.setViewport(1024, 768);
  engine.jsDrainRequests();
  engine.jsDrainNavigations();
}

Future<WptFileResult> runWptFile({
  required BrowserEngine engine,
  required WptServer server,
  required Directory wptDir,
  required String relativePath,
  required Duration timeout,
  required WptExpectations expectations,
}) async {
  final normalized = _normalizeRelPath(relativePath);
  final sw = Stopwatch()..start();
  final expected = expectations.isExpectedFailure(normalized);
  final expectedReason = expectations.reasonFor(normalized);
  final file = File('${wptDir.path}/$normalized');
  WptFileResult build({
    required String status,
    String harnessStatus = '',
    String harnessMessage = '',
    String? error,
    String? skipReason,
    List<WptTestResult> tests = const [],
  }) =>
      WptFileResult(
        path: normalized,
        status: status,
        expectedFailure: expected,
        expectedReason: expectedReason,
        harnessStatus: harnessStatus,
        harnessMessage: harnessMessage,
        error: error,
        skipReason: skipReason,
        elapsedMs: sw.elapsedMilliseconds,
        tests: List.unmodifiable(tests),
      );

  if (!file.existsSync()) {
    return build(status: 'failed', error: 'File not found: ${file.path}');
  }

  String html;
  try {
    html = file.readAsStringSync();
  } catch (e) {
    return build(status: 'failed', error: 'Could not read file: $e');
  }

  final unsupportedReason = detectUnsupportedHtml(html);
  if (unsupportedReason != null) {
    return build(status: 'unsupported', skipReason: unsupportedReason);
  }

  DynamicAssetLoader? dynamicLoader;
  try {
    _resetEngine(engine);
    server.clearRequests();
    final pageUrl =
        '${server.baseUrl}/${normalized.split('/').map(Uri.encodeComponent).join('/')}';
    final fetchTimeout = timeout < const Duration(seconds: 8)
        ? timeout
        : const Duration(seconds: 8);
    final page = await PageLoader.fetch(engine, pageUrl).timeout(
      fetchTimeout,
      onTimeout: () =>
          throw TimeoutException('PageLoader.fetch timeout for $pageUrl'),
    );
    engine.clearStylesheets();
    engine.clearModules();
    for (final entry in page.modules.entries) {
      engine.addModule(entry.key, entry.value);
    }
    var htmlToLoad = page.html;
    if (page.css.isNotEmpty) {
      engine.addStylesheet(page.css);
      // The engine's DOM getComputedStyle path only sees styles attached to
      // the parsed document, while PageLoader collects external <link> CSS
      // separately for layout. Inline the collected CSS into the document so
      // external stylesheet rules are visible to both layout and CSSOM.
      final safeCss = page.css.replaceAll(
        RegExp(r'</style', caseSensitive: false),
        r'<\/style',
      );
      final styleTag = '<style data-wpt-inlined-css>$safeCss</style>';
      final headMatch =
          RegExp(r'<head\b[^>]*>', caseSensitive: false).firstMatch(htmlToLoad);
      if (headMatch != null) {
        htmlToLoad = htmlToLoad.replaceRange(
          headMatch.end,
          headMatch.end,
          styleTag,
        );
      } else {
        final htmlMatch =
            RegExp(r'<html\b[^>]*>', caseSensitive: false).firstMatch(htmlToLoad);
        if (htmlMatch != null) {
          htmlToLoad = htmlToLoad.replaceRange(
            htmlMatch.end,
            htmlMatch.end,
            '<head>$styleTag</head>',
          );
        } else {
          htmlToLoad = '$styleTag$htmlToLoad';
        }
      }
    }
    engine.setUrl(page.finalUrl);
    engine.loadHtml(htmlToLoad);

    if (engine.supportsDynamicAssets) {
      dynamicLoader = DynamicAssetLoader(
        engine: engine,
        pageUrl: page.baseUrl.isNotEmpty ? page.baseUrl : page.finalUrl,
        pollInterval: const Duration(hours: 1),
      );
      dynamicLoader.start(timer: false);
    }

    final baseUrl = page.finalUrl.isNotEmpty ? page.finalUrl : pageUrl;
    final outcome = await _pumpWptRuntime(
      engine: engine,
      dynamicLoader: dynamicLoader,
      baseUrl: baseUrl,
      timeout: timeout,
    );

    if (outcome.completed != null) {
      final result = outcome.completed!;
      final harnessStatus = result.status;
      final harnessMessage = result.message;
      if (harnessStatus == 'TIMEOUT') {
        return build(
          status: 'timeout',
          harnessStatus: harnessStatus,
          harnessMessage: harnessMessage,
          error: harnessMessage.isNotEmpty
              ? harnessMessage
              : 'Harness reported a timeout',
          tests: result.tests,
        );
      }
      if (harnessStatus == 'ERROR' && result.tests.isEmpty) {
        return build(
          status: 'failed',
          harnessStatus: harnessStatus,
          harnessMessage: harnessMessage,
          error: harnessMessage.isNotEmpty
              ? harnessMessage
              : 'Harness reported an error without test results',
        );
      }
      if (result.tests.isEmpty) {
        return build(
          status: 'failed',
          harnessStatus: harnessStatus,
          harnessMessage: harnessMessage,
          error: 'Harness completed without reporting any tests',
        );
      }
      final failed =
          result.tests.any((test) => test.status != wptStatusPass);
      return build(
        status: failed ? 'failed' : 'passed',
        harnessStatus: harnessStatus,
        harnessMessage: harnessMessage,
        error: harnessStatus == 'ERROR' ? harnessMessage : null,
        tests: result.tests,
      );
    }

    if (outcome.error != null && !outcome.timedOut) {
      return build(
        status: 'failed',
        error: outcome.error,
        tests: outcome.partial?.tests ?? const [],
      );
    }

    final partialTests = outcome.partial?.tests ?? const <WptTestResult>[];
    final elapsed = sw.elapsedMilliseconds;
    final timeoutMessage = outcome.error ??
        'Timed out after ${timeout.inMilliseconds}ms waiting for testharness completion';
    return WptFileResult(
      path: normalized,
      status: 'timeout',
      expectedFailure: expected,
      expectedReason: expectedReason,
      harnessStatus: outcome.partial?.status ?? '',
      harnessMessage: outcome.partial?.message ?? '',
      error: timeoutMessage,
      elapsedMs: elapsed,
      tests: List.unmodifiable(partialTests),
    );
  } catch (e) {
    return build(status: 'failed', error: '$e');
  } finally {
    dynamicLoader?.dispose();
  }
}

Future<WptRunReport> runWptSuite({
  required Directory wptDir,
  List<String> filters = const [],
  Duration timeout = const Duration(seconds: 10),
  WptExpectations? expectations,
}) async {
  final root = wptDir.absolute;
  if (!File('${root.path}/resources/testharness.js').existsSync()) {
    throw StateError(
      'WPT directory is missing resources/testharness.js: ${root.path}',
    );
  }
  final resolvedExpectations = expectations ?? WptExpectations.load(root);
  final files = discoverWptFiles(root, filters: filters);
  final server = await WptServer.start(rootDir: root);
  final engine = BrowserEngine.open();
  final results = <WptFileResult>[];
  try {
    for (final relativePath in files) {
      results.add(await runWptFile(
        engine: engine,
        server: server,
        wptDir: root,
        relativePath: relativePath,
        timeout: timeout,
        expectations: resolvedExpectations,
      ));
    }
  } finally {
    try {
      PageLoader.closeHttpClients();
    } catch (_) {
      // Ignore cleanup errors.
    }
    try {
      engine.dispose();
    } catch (_) {
      // Ignore cleanup errors.
    }
    await server.close();
  }
  final summary = summarizeWptResults(results);
  return WptRunReport(
    wptDir: root.path,
    generatedAt: DateTime.now().toUtc(),
    files: List.unmodifiable(results),
    summary: summary,
    filters: List.unmodifiable(filters),
    timeoutMs: timeout.inMilliseconds,
  );
}

// ---------------------------------------------------------------------------
// Rendering / output
// ---------------------------------------------------------------------------

String renderWptTable(
  WptRunReport report, {
  Map<String, dynamic>? baselineComparison,
}) {
  final buf = StringBuffer();
  const statusWidth = 12;
  final pathWidth = report.files.fold<int>(
    24,
    (width, file) => file.path.length > width ? file.path.length : width,
  );
  String padRight(String value, int width) =>
      value.length >= width ? value : value.padRight(width);

  buf.writeln(
    '${padRight('FILE', pathWidth)}  ${padRight('STATUS', statusWidth)}  '
    'TESTS  PASS  FAIL  TMO  UNSUP   MS',
  );
  buf.writeln('-' * (pathWidth + statusWidth + 38));
  for (final file in report.files) {
    var statusLabel = file.status.toUpperCase();
    if (file.expectedFailure && file.hasFailure) statusLabel = 'FAIL*';
    final line = '${padRight(file.path, pathWidth)}  '
        '${padRight(statusLabel, statusWidth)}  '
        '${file.tests.length.toString().padLeft(5)}  '
        '${file.passedTestCount.toString().padLeft(4)}  '
        '${file.failedTestCount.toString().padLeft(4)}  '
        '${file.timeoutTestCount.toString().padLeft(3)}  '
        '${(file.status == 'unsupported' ? 1 : 0).toString().padLeft(5)}  '
        '${file.elapsedMs.toString().padLeft(4)}';
    buf.writeln(line);
  }

  for (final file in report.files) {
    if (file.status == 'passed') continue;
    if (file.expectedFailure && file.hasFailure) {
      buf.writeln(
        '  note: ${file.path} is an expected failure'
        '${file.expectedReason != null && file.expectedReason!.isNotEmpty ? ' (${file.expectedReason})' : ''}',
      );
    }
    if (file.skipReason != null) {
      buf.writeln('  skip: ${file.path}: ${file.skipReason}');
    }
    if (file.error != null && file.error!.isNotEmpty) {
      buf.writeln('  error: ${file.path}: ${file.error}');
    }
    for (final test in file.tests) {
      if (test.status == wptStatusPass) continue;
      final message = test.message.trim();
      buf.writeln(
        '  ${test.status} ${file.path}: ${test.name}'
        '${message.isEmpty ? '' : ': $message'}',
      );
    }
  }

  final s = report.summary;
  buf.writeln(
    'Summary: files=${s.filesTotal} passed=${s.filesPassed} '
    'failed=${s.filesFailed} timeouts=${s.filesTimeout} '
    'unsupported=${s.filesUnsupported} '
    'expected-failures=${s.expectedFailuresMatched} '
    'unexpected-failures=${s.filesWithUnexpectedFailures}',
  );
  buf.writeln(
    'Tests: total=${s.testsTotal} passed=${s.testsPassed} '
    'failed=${s.testsFailed} timeouts=${s.testsTimeout} '
    'notrun=${s.testsNotRun}',
  );
  if (s.expectedFailuresUnexpectedPass > 0) {
    buf.writeln(
      'Note: ${s.expectedFailuresUnexpectedPass} expected-failure file(s) passed.',
    );
  }

  if (baselineComparison != null) {
    final regressions = baselineRegressionCount(baselineComparison);
    buf.writeln(
      'Baseline: regressions=$regressions '
      'fixed=${baselineComparison['fixedCount'] ?? 0} '
      'added=${(baselineComparison['added'] as List?)?.length ?? 0} '
      'removed=${(baselineComparison['removed'] as List?)?.length ?? 0}',
    );
    for (final item in (baselineComparison['regressions'] as List?) ?? const []) {
      if (item is Map) {
        buf.writeln(
          '  regression: ${item['path']}: ${item['from']} -> ${item['to']}',
        );
      }
    }
  }
  return buf.toString().trimRight();
}

void writeWptJsonReport(String outPath, Map<String, dynamic> report) {
  final outFile = File(outPath);
  final parent = outFile.parent;
  if (!parent.existsSync()) parent.createSync(recursive: true);
  outFile.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(report)}\n',
  );
}

// ---------------------------------------------------------------------------
// CLI entry point
// ---------------------------------------------------------------------------

Future<void> main(List<String> args) async {
  try {
    final options = parseWptArgs(args);
    if (options.help) {
      stdout.writeln(wptRunnerUsage);
      return;
    }
    final root = Directory(resolveWptDir(options.wptDir));
    if (options.list) {
      final files = discoverWptFiles(root, filters: options.filters);
      for (final file in files) {
        stdout.writeln(file);
      }
      stdout.writeln('${files.length} file(s)');
      return;
    }

    final report = await runWptSuite(
      wptDir: root,
      filters: options.filters,
      timeout: options.timeout,
    );
    Map<String, dynamic> jsonReport = report.toJson();
    Map<String, dynamic>? comparison;
    if (options.baselinePath != null) {
      final baselineFile = File(options.baselinePath!);
      if (!baselineFile.existsSync()) {
        throw StateError('Baseline file not found: ${options.baselinePath}');
      }
      final decoded = jsonDecode(baselineFile.readAsStringSync());
      if (decoded is! Map) {
        throw const FormatException('Baseline report must be a JSON object');
      }
      comparison = compareWptBaseline(
        decoded.map((key, value) => MapEntry('$key', value)),
        report.files,
      );
      jsonReport['baseline'] = comparison;
    }

    if (options.outPath != null) {
      writeWptJsonReport(options.outPath!, jsonReport);
    }
    if (options.json) {
      stdout.writeln(const JsonEncoder.withIndent('  ').convert(jsonReport));
    } else {
      stdout.writeln(renderWptTable(report, baselineComparison: comparison));
    }

    final failed = report.summary.hasUnexpectedFailures ||
        baselineRegressionCount(comparison) > 0;
    if (failed && !options.allowFailures) exitCode = 1;
  } on FormatException catch (error) {
    stderr.writeln('Error: ${error.message}');
    stderr.writeln(wptRunnerUsage);
    exitCode = 64;
  } catch (error) {
    stderr.writeln('Error: $error');
    exitCode = 1;
  }
}
