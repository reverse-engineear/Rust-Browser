// Automated accessibility audit for rendered Rust-engine scenes.
//
// Usage (from app/):
//   WEBENGINE_LIB=/path/to/libwebengine.so dart run tool/a11y_audit.dart [file.html ...]
//
// With no file arguments the tool loads built-in synthetic HTML fixtures
// covering headings, links, form controls, images, Arabic RTL and Bengali
// text. It computes WCAG contrast, accessible-name, heading-hierarchy,
// touch-target, focus-order and duplicate-id/label checks via the same pure
// analyzer used by the in-app "Accessibility audit" sheet.
//
// Environment:
//   WEBENGINE_LIB=path   Rust engine library (defaults to engineLibrary()).
//   A11Y_STRICT=1        treat warnings as failures (exit non-zero).
//
// Exit status is non-zero when a critical (error) check fails, or when
// A11Y_STRICT=1 and any warning is present.
import 'dart:io';

import '../lib/engine/engine.dart';
import '../lib/ui/a11y.dart';

class AuditFixture {
  final String name;
  final String html;

  const AuditFixture(this.name, this.html);
}

const String semanticFixtureHtml = '''
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Accessibility audit fixture</title>
  <style>
    html, body { margin: 0; padding: 0; background-color: #ffffff; color: #111111; }
    body { padding: 16px; font-size: 16px; }
    h1 { font-size: 32px; color: #111111; margin: 0 0 12px 0; }
    h2 { font-size: 24px; color: #111111; margin: 16px 0 8px 0; }
    p { font-size: 16px; color: #111111; margin: 0 0 10px 0; }
    a { color: #0645ad; text-decoration: underline; }
  </style>
</head>
<body>
  <h1>Accessibility audit fixture</h1>
  <p>This page exercises headings, links, form controls, images and RTL/Bengali text.</p>
  <h2>Documentation</h2>
  <nav aria-label="Primary">Primary navigation</nav>
  <p><a href="/docs">Read the documentation</a></p>
  <img src="logo.png" alt="Rust Browser logo" width="120" height="80">
  <h2>Contact form</h2>
  <form action="/submit" method="post">
    <label for="email" id="email-label">Email address</label>
    <input id="email" type="email" aria-labelledby="email-label" style="height:48px;width:280px;background-color:#ffffff;color:#111111;border:1px solid #4a5568">
    <label for="message">Message</label>
    <textarea id="message" rows="2" style="height:96px;width:280px;background-color:#ffffff;color:#111111;border:1px solid #4a5568"></textarea>
    <button type="submit" aria-label="Send message" style="height:48px;width:180px;background-color:#0b57d0;color:#ffffff;border:0">Send message</button>
  </form>
  <h2>Internationalization</h2>
  <p dir="rtl" lang="ar" style="direction:rtl;unicode-bidi:embed;text-align:right">مرحبا بالعالم</p>
  <p lang="bn">বাংলা লেখা</p>
  <div role="dialog" aria-label="Cookie notice">Cookie notice content</div>
  <p aria-hidden="true">Decorative hidden copy</p>
</body>
</html>
''';

List<AuditFixture> builtInFixtures() => const [
      AuditFixture('semantic-page', semanticFixtureHtml),
    ];

bool _envFlag(String name) {
  final raw = (Platform.environment[name] ?? '').trim().toLowerCase();
  return raw == '1' || raw == 'true' || raw == 'yes';
}

void _printReport(
  String name,
  A11yAuditReport report, {
  required bool strict,
}) {
  final verdict = report.verdict(strict: strict);
  stdout.writeln(
    '$verdict $name: errors=${report.errorCount} '
    'warnings=${report.warningCount} info=${report.infoCount} '
    'boxes=${report.nodes.length}',
  );
  stdout.writeln(
    '  headings=${report.headingCount} '
    'links=${report.linkCount} (without text=${report.linksWithoutText}) '
    'buttons=${report.buttonCount} (without name=${report.buttonsWithoutLabel}) '
    'formFields=${report.formFieldCount} '
    '(without label=${report.formFieldsWithoutLabel}) '
    'images=${report.imageCount} (without alt=${report.imagesWithoutAlt})',
  );
  stdout.writeln(
    '  contrastChecked=${report.contrastChecked} '
    'contrastWarnings=${report.contrastWarnings} '
    'touchTargetWarnings=${report.touchTargetWarnings} '
    'focusable=${report.focusableCount} '
    'landmarks=${report.landmarkCount} '
    'dialogs=${report.dialogCount} '
    'ariaHidden=${report.ariaHiddenCount} '
    'ariaLabelled=${report.ariaLabelledCount} '
    'ariaHiddenFocusable=${report.ariaHiddenFocusableCount} '
    'invalidHeadingLevels=${report.invalidHeadingLevelCount} '
    'duplicateDomIds=${report.duplicateDomIdCount} '
    'duplicateAriaIds=${report.duplicateAriaIdCount} '
    'duplicateLabels=${report.duplicateLabelGroupCount}',
  );
  for (final issue in report.sortedIssues()) {
    stdout.writeln('  $issue');
  }
}

void main(List<String> args) {
  final strict = _envFlag('A11Y_STRICT');
  final engine = BrowserEngine.open();
  final sw = Stopwatch()..start();
  final fixtures = <AuditFixture>[];
  if (args.isEmpty) {
    fixtures.addAll(builtInFixtures());
  } else {
    for (final path in args) {
      final file = File(path);
      if (!file.existsSync()) {
        stderr.writeln('FAIL $path: file not found');
        exitCode = 2;
        continue;
      }
      fixtures.add(AuditFixture(path, file.readAsStringSync()));
    }
  }
  if (fixtures.isEmpty) {
    engine.dispose();
    exitCode = 2;
    return;
  }

  var passed = 0;
  var warned = 0;
  var failed = 0;
  var totalErrors = 0;
  var totalWarnings = 0;
  var totalInfos = 0;

  try {
    engine.setViewport(800, 1200);
    for (final fixture in fixtures) {
      try {
        engine.setUrl('https://a11y.test/${fixture.name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')}');
        final scene = engine.loadHtml(fixture.html);
        final report = analyzeSceneAccessibility(scene)
            .withAdditionalIssues(auditHtmlAriaSource(fixture.html));
        _printReport(fixture.name, report, strict: strict);
        totalErrors += report.errorCount;
        totalWarnings += report.warningCount;
        totalInfos += report.infoCount;
        if (report.errorCount > 0 || (strict && report.warningCount > 0)) {
          failed++;
        } else if (report.warningCount > 0) {
          warned++;
        } else {
          passed++;
        }
      } catch (e) {
        failed++;
        stdout.writeln('FAIL ${fixture.name}: audit error: $e');
      }
    }
  } finally {
    engine.dispose();
  }

  stdout.writeln(
    'A11Y SUMMARY ${failed > 0 ? 'FAIL' : (warned > 0 ? 'WARN' : 'PASS')} '
    'passed=$passed warned=$warned failed=$failed '
    'errors=$totalErrors warnings=$totalWarnings info=$totalInfos '
    'strict=${strict ? 'on' : 'off'} ms=${sw.elapsedMilliseconds}',
  );
  exitCode = failed > 0 || exitCode != 0 ? 1 : 0;
}
