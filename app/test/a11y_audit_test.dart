import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/ui/a11y.dart';
import 'package:rust_browser/ui/a11y_sheet.dart';

import '../tool/a11y_audit.dart' as tool;

SceneBox _text(
  int id,
  String text, {
  double x = 16,
  double y = 16,
  double w = 300,
  double h = 24,
  double fontSize = 16,
  bool bold = false,
  String? color = '#111111',
  String? bg,
  String? href,
  int domId = 0,
  String? ariaRole,
  String? ariaLabel,
  bool ariaHidden = false,
  int? ariaLevel,
  String? role,
  String? ariaLive,
}) =>
    SceneBox(
      id: id,
      domId: domId == 0 ? id : domId,
      kind: 'text',
      x: x,
      y: y,
      w: w,
      h: h,
      text: text,
      fontSize: fontSize,
      bold: bold,
      color: color,
      bg: bg,
      href: href,
      ariaRole: ariaRole,
      ariaLabel: ariaLabel,
      ariaHidden: ariaHidden,
      ariaLevel: ariaLevel,
      role: role,
      ariaLive: ariaLive,
    );

SceneBox _button(
  int id,
  String label, {
  double x = 16,
  double y = 120,
  double w = 160,
  double h = 48,
  String? color = '#ffffff',
  String? bg = '#0b57d0',
  bool disabled = false,
  int domId = 0,
  String? ariaLabel,
  bool ariaHidden = false,
  String? role,
}) =>
    SceneBox(
      id: id,
      domId: domId == 0 ? id : domId,
      kind: 'button',
      x: x,
      y: y,
      w: w,
      h: h,
      text: label,
      color: color,
      bg: bg,
      disabled: disabled,
      ariaLabel: ariaLabel,
      ariaHidden: ariaHidden,
      role: role,
    );

SceneBox _input(
  int id, {
  String inputType = 'text',
  String placeholder = 'Email',
  String value = '',
  String text = '',
  double x = 16,
  double y = 180,
  double w = 280,
  double h = 48,
  String? color = '#111111',
  String? bg = '#ffffff',
  bool checked = false,
  bool disabled = false,
  int domId = 0,
  String? ariaLabel,
  bool ariaHidden = false,
  String? ariaRole,
  int? ariaLevel,
}) =>
    SceneBox(
      id: id,
      domId: domId == 0 ? id : domId,
      kind: 'input',
      x: x,
      y: y,
      w: w,
      h: h,
      text: text,
      inputType: inputType,
      placeholder: placeholder,
      value: value,
      checked: checked,
      disabled: disabled,
      color: color,
      bg: bg,
      ariaLabel: ariaLabel,
      ariaHidden: ariaHidden,
      ariaRole: ariaRole,
      ariaLevel: ariaLevel,
    );

SceneBox _image(
  int id,
  String alt, {
  double x = 16,
  double y = 60,
  double w = 120,
  double h = 80,
  int domId = 0,
  String? ariaLabel,
  bool ariaHidden = false,
}) =>
    SceneBox(
      id: id,
      domId: domId == 0 ? id : domId,
      kind: 'image',
      x: x,
      y: y,
      w: w,
      h: h,
      src: 'logo.png',
      alt: alt,
      ariaLabel: ariaLabel,
      ariaHidden: ariaHidden,
    );

SceneBox _select(
  int id, {
  String value = 'a',
  List<SceneOption> options = const [
    SceneOption(value: 'a', label: 'Apple'),
    SceneOption(value: 'b', label: 'Banana'),
  ],
  double x = 16,
  double y = 240,
  double w = 200,
  double h = 48,
  int domId = 0,
  String? ariaLabel,
}) =>
    SceneBox(
      id: id,
      domId: domId == 0 ? id : domId,
      kind: 'select',
      x: x,
      y: y,
      w: w,
      h: h,
      value: value,
      options: options,
      ariaLabel: ariaLabel,
    );

EngineScene _scene(List<SceneBox> boxes, {String background = '#ffffff'}) =>
    EngineScene(width: 800, height: 1200, background: background, boxes: boxes);

Set<String> _codes(A11yAuditReport report) =>
    report.issues.map((i) => i.code).toSet();

void main() {
  test('SceneBox.fromJson parses optional ARIA fields', () {
    final scene = EngineScene.fromJsonString('''
    {
      "width": 390,
      "height": 800,
      "background": "#ffffff",
      "boxes": [
        {
          "id": 1,
          "domId": 11,
          "kind": "text",
          "x": 10,
          "y": 20,
          "w": 100,
          "h": 24,
          "text": "Hello",
          "fontSize": 16,
          "color": "#111111",
          "ariaRole": "heading",
          "ariaLabel": "Welcome heading",
          "ariaHidden": true,
          "role": "banner",
          "ariaLive": "polite",
          "ariaLevel": 2
        }
      ]
    }
    ''');
    final box = scene.boxes.single;
    expect(box.ariaRole, 'heading');
    expect(box.ariaLabel, 'Welcome heading');
    expect(box.ariaHidden, isTrue);
    expect(box.role, 'banner');
    expect(box.ariaLive, 'polite');
    expect(box.ariaLevel, 2);

    final snake = SceneBox.fromJson({
      'id': 2,
      'kind': 'text',
      'x': 0,
      'y': 0,
      'w': 10,
      'h': 10,
      'text': 'x',
      'aria_role': 'button',
      'aria_label': 'Close',
      'aria_hidden': 'true',
      'aria_level': '3',
    });
    expect(snake.ariaRole, 'button');
    expect(snake.ariaLabel, 'Close');
    expect(snake.ariaHidden, isTrue);
    expect(snake.ariaLevel, 3);
  });

  test('ARIA-like role mapping and accessible names', () {
    final buttonNode = a11yNodeForBox(_text(
      1,
      'X',
      ariaRole: 'button',
      ariaLabel: 'Close dialog',
      href: 'https://example.test/close',
    ));
    expect(buttonNode.role, A11yRole.button);
    expect(buttonNode.label, 'Close dialog');
    expect(buttonNode.interactive, isTrue);
    expect(buttonNode.focusable, isTrue);

    final hiddenNode = a11yNodeForBox(_button(2, '', ariaHidden: true));
    expect(hiddenNode.hidden, isTrue);
    expect(hiddenNode.inSemanticsTree, isFalse);
    expect(hiddenNode.interactive, isFalse);

    final password = a11yNodeForBox(_input(
      3,
      inputType: 'password',
      placeholder: '',
      value: 'secret',
      ariaLabel: 'Password',
    ));
    expect(password.role, A11yRole.passwordField);
    expect(password.label, 'Password');
    expect(password.value, isNull);

    final search = a11yNodeForBox(_input(4, inputType: 'search', placeholder: 'Search docs'));
    expect(search.role, A11yRole.searchBox);
    expect(search.label, 'Search docs');

    final checkbox = a11yNodeForBox(_input(
      5,
      inputType: 'checkbox',
      placeholder: '',
      checked: true,
      ariaLabel: 'Remember me',
    ));
    expect(checkbox.role, A11yRole.checkbox);
    expect(checkbox.checked, isTrue);
    expect(checkbox.label, 'Remember me');

    final radio = a11yNodeForBox(_input(
      6,
      inputType: 'radio',
      placeholder: 'Option A',
      checked: false,
    ));
    expect(radio.role, A11yRole.radio);
    expect(radio.label, 'Option A');

    final select = a11yNodeForBox(_select(7, ariaLabel: 'Fruit'));
    expect(select.role, A11yRole.comboBox);
    expect(select.label, 'Fruit');
    expect(select.value, 'Apple');

    final h1 = a11yNodeForBox(_text(8, 'Title', fontSize: 32, bold: true));
    expect(h1.role, A11yRole.heading);
    expect(h1.headingLevel, 1);
    final h2 = a11yNodeForBox(_text(9, 'Section', fontSize: 24));
    expect(h2.headingLevel, 2);
    final explicitLevel = a11yNodeForBox(_text(
      10,
      'Small heading',
      fontSize: 16,
      ariaRole: 'heading',
      ariaLevel: 3,
    ));
    expect(explicitLevel.role, A11yRole.heading);
    expect(explicitLevel.headingLevel, 3);

    final presentation = a11yNodeForBox(_text(11, 'Decorative', ariaRole: 'none'));
    expect(presentation.role, A11yRole.presentation);
    expect(presentation.hidden, isTrue);

    final image = a11yNodeForBox(_image(12, 'Logo'));
    expect(image.role, A11yRole.image);
    expect(image.label, 'Logo');
    final decorativeImage = a11yNodeForBox(_image(13, ''));
    expect(decorativeImage.role, A11yRole.image);
    expect(decorativeImage.decorative, isTrue);
    expect(decorativeImage.inSemanticsTree, isFalse);
    expect(decorativeImage.hidden, isFalse);

    final live = a11yNodeForBox(_text(14, 'Saved', ariaRole: 'status'));
    expect(live.liveRegion, isTrue);
  });

  test('clean synthetic scene passes all checks', () {
    final report = analyzeSceneAccessibility(_scene([
      _text(1, 'Page title', y: 16, h: 40, fontSize: 32, bold: true),
      _text(2, 'Section', y: 64, h: 30, fontSize: 24, bold: true),
      _text(3, 'Home', y: 104, h: 20, href: '/home', color: '#0645ad'),
      _image(4, 'Company logo', y: 130, h: 60, w: 100),
      _button(5, 'Send message', y: 220, h: 48, w: 160),
      _input(6, placeholder: 'Email', y: 280, h: 48, w: 280),
    ]));

    expect(report.errorCount, 0, reason: report.issues.join('\n'));
    expect(report.warningCount, 0, reason: report.issues.join('\n'));
    expect(report.infoCount, 0, reason: report.issues.join('\n'));
    expect(report.verdict(), 'PASS');
    expect(report.hasFailures(), isFalse);
    expect(report.headingCount, 2);
    expect(report.linkCount, 1);
    expect(report.buttonCount, 1);
    expect(report.formFieldCount, 1);
    expect(report.imageCount, 1);
    expect(report.buttonsWithoutLabel, 0);
    expect(report.linksWithoutText, 0);
    expect(report.formFieldsWithoutLabel, 0);
    expect(report.imagesWithoutAlt, 0);
    expect(report.contrastChecked, greaterThanOrEqualTo(5));
    expect(report.focusableCount, 3);
  });

  test('missing names/labels are critical errors; select/image issues warn', () {
    final report = analyzeSceneAccessibility(_scene([
      _text(1, 'Title', y: 16, fontSize: 32, bold: true),
      _button(2, '', y: 64, h: 48, w: 120),
      _text(3, '', y: 120, h: 20, href: '/empty', color: '#0645ad'),
      _input(4, placeholder: '', value: 'only-value', y: 160, h: 48, w: 200),
      _input(5, inputType: 'checkbox', placeholder: '', y: 220, h: 48, w: 48),
      _select(6, y: 280, h: 48, w: 200),
      _image(7, '', y: 340),
    ]));

    expect(report.verdict(), 'FAIL');
    expect(report.hasFailures(), isTrue);
    expect(_codes(report), containsAll({
      'missing-button-name',
      'missing-link-name',
      'missing-form-label',
      'missing-select-label',
      'missing-image-alt',
    }));
    expect(report.errorCount, 4); // button, link, value-only input, checkbox
    expect(report.buttonsWithoutLabel, 1);
    expect(report.linksWithoutText, 1);
    expect(report.imagesWithoutAlt, 1);
    expect(report.formFieldsWithoutLabel, 3); // input, checkbox, select
  });

  test('generic/symbol link and button labels warn', () {
    final report = analyzeSceneAccessibility(_scene([
      _text(1, 'Click here', y: 16, h: 20, href: '/a', color: '#0645ad'),
      _text(2, '→', y: 44, h: 20, href: '/b', color: '#0645ad'),
      _button(3, '☰', y: 80, h: 48, w: 48),
    ]));
    final generic = report.issues.where((i) => i.code == 'generic-link-text');
    final nonDescriptive =
        report.issues.where((i) => i.code == 'non-descriptive-label');
    expect(generic.length, 1);
    expect(nonDescriptive.length, 2);
    expect(report.errorCount, 0);
    expect(report.warningCount, 3);
    expect(report.verdict(strict: true), 'FAIL');
  });

  test('heading hierarchy catches skipped levels and multiple H1 info', () {
    final skipped = analyzeSceneAccessibility(_scene([
      _text(1, 'Section starts at H2', y: 16, fontSize: 24, bold: true),
      _text(2, 'Deep H4', y: 50, fontSize: 17, bold: true),
      _text(3, 'Another H1', y: 80, fontSize: 32, bold: true),
      _text(4, 'Second H1', y: 120, fontSize: 32, bold: true),
    ]));
    final skips = skipped.issues.where((i) => i.code == 'heading-skip');
    expect(skips.length, 2);
    expect(skipped.issues.where((i) => i.code == 'multiple-h1').length, 1);
    expect(skipped.errorCount, 0);
  });

  test('WCAG color parsing, contrast thresholds and background resolution', () {
    expect(parseA11yColor('#000'), isNotNull);
    expect(parseA11yColor('rgb(1, 2, 3)')!.r, 1);
    expect(parseA11yColor('rgba(255, 0, 0, 0.5)')!.a, inInclusiveRange(127, 128));
    expect(parseA11yColor('transparent')!.a, 0);
    expect(
      wcagContrastRatio(
        parseA11yColor('#000000')!,
        parseA11yColor('#ffffff')!,
      ),
      closeTo(21.0, 0.01),
    );

    final scene = _scene(
      [
        // Containing dark block changes the effective bg of the next text box.
        SceneBox(
          id: 1,
          kind: 'block',
          x: 0,
          y: 0,
          w: 400,
          h: 200,
          bg: '#000000',
        ),
        _text(2, 'Dim on dark', y: 20, x: 20, color: '#333333'),
        _text(3, 'Low contrast normal', y: 220, color: '#777777'),
        _text(4, 'Low contrast large passes', y: 260, color: '#777777', fontSize: 28),
        _text(5, 'Good contrast', y: 300, color: '#000000'),
      ],
      background: '#ffffff',
    );
    expect(effectiveBackgroundFor(scene, scene.boxes[1], 1).toHex(), '#000000');

    final report = analyzeSceneAccessibility(scene);
    final low = report.issues.where((i) => i.code == 'low-contrast').toList();
    expect(low.length, 2);
    expect(low.every((i) => i.ratio != null && i.ratio! < 4.5), isTrue);
    expect(report.contrastChecked, 4);
    expect(report.contrastWarnings, 2);
    expect(report.errorCount, 0);
  });

  test('touch targets, zero-size controls and focus order', () {
    final report = analyzeSceneAccessibility(_scene([
      _text(1, 'Title', y: 8, fontSize: 32, bold: true),
      _button(2, 'Small', y: 100, w: 40, h: 40),
      _button(3, 'Good', y: 150, w: 48, h: 48),
      _input(4, placeholder: 'Email', y: 210, w: 30, h: 48),
      _text(5, 'Small link', y: 270, w: 30, h: 12, href: '/x', color: '#0645ad'),
      _button(6, 'Zero', y: 300, w: 0, h: 0),
    ]));
    expect(report.issues.where((i) => i.code == 'small-touch-target').length, 2);
    expect(report.issues.where((i) => i.code == 'zero-size-interactive').length, 1);
    expect(report.errorCount, 1);
    expect(report.touchTargetWarnings, 2);

    final order = analyzeSceneAccessibility(_scene([
      _text(1, 'Title', y: 8, fontSize: 32, bold: true),
      _button(2, 'Second visually', y: 220, w: 100, h: 48),
      _button(3, 'First visually', y: 100, w: 100, h: 48),
    ]));
    expect(order.issues.where((i) => i.code == 'focus-order').length, 1);
    expect(order.errorCount, 0);
    expect(order.focusableCount, 2);
  });

  test('duplicate DOM ids warn and duplicate labels are informational', () {
    final report = analyzeSceneAccessibility(_scene([
      _text(1, 'Title', y: 8, fontSize: 32, bold: true),
      _button(2, 'Save', y: 80, w: 100, h: 48, domId: 77),
      _button(3, 'Save', y: 140, w: 100, h: 48, domId: 77),
    ]));
    expect(_codes(report), contains('duplicate-dom-id'));
    expect(_codes(report), contains('duplicate-control-label'));
    expect(report.duplicateDomIdCount, 1);
    expect(report.duplicateLabelGroupCount, 1);
    expect(report.duplicateLabels, ['Save']);
    expect(report.errorCount, 0);
    expect(report.warningCount, 1);
    final dupLabel =
        report.issues.firstWhere((i) => i.code == 'duplicate-control-label');
    expect(dupLabel.severity, A11ySeverity.info);
  });

  test('aria-hidden controls and decorative images are skipped appropriately', () {
    final scene = _scene([
      _text(1, 'Visible heading', y: 8, fontSize: 32, bold: true),
      _button(2, '', y: 80, w: 100, h: 48, ariaHidden: true),
      _text(3, 'Hidden link', y: 140, h: 20, href: '/x', ariaHidden: true),
      _image(4, '', y: 180, ariaHidden: true),
      _text(5, 'Presentational', y: 260, ariaRole: 'presentation', fontSize: 32, bold: true),
    ]);
    final nodes = buildA11yNodes(scene);
    expect(nodes[1].hidden, isTrue);
    expect(nodes[1].inSemanticsTree, isFalse);
    expect(nodes[2].inSemanticsTree, isFalse);
    expect(nodes[3].inSemanticsTree, isFalse);
    expect(nodes[4].inSemanticsTree, isFalse);

    final report = analyzeSceneAccessibility(scene);
    expect(report.errorCount, 0, reason: report.issues.join('\n'));
    // The hidden button and link are skipped by name/size/contrast checks, but
    // aria-hidden on remaining focusable controls is flagged.
    expect(_codes(report), contains('aria-hidden-focusable'));
    expect(report.ariaHiddenFocusableCount, 2);
    expect(report.warningCount, 2, reason: report.issues.join('\n'));
    expect(report.linkCount, 0);
    expect(report.buttonCount, 0);
    expect(report.imageCount, 0);
    expect(report.headingCount, 1);
    expect(report.ariaHiddenCount, 3);
  });

  test('ARIA landmark/dialog roles, labels and live regions are analyzed', () {
    final nav = a11yNodeForBox(_text(
      1,
      'Primary',
      ariaRole: 'navigation',
      ariaLabel: 'Primary',
    ));
    expect(nav.role, A11yRole.landmark);
    expect(nav.landmarkRole, 'navigation');
    expect(nav.label, 'Primary');

    final dialog = a11yNodeForBox(_text(
      2,
      'Cookie notice content',
      ariaRole: 'dialog',
      ariaLabel: 'Cookie notice',
    ));
    expect(dialog.role, A11yRole.dialog);
    expect(dialog.label, 'Cookie notice');

    final live = a11yNodeForBox(_text(
      3,
      'Saved',
      ariaLive: 'polite',
      ariaRole: 'status',
    ));
    expect(live.liveRegion, isTrue);

    final report = analyzeSceneAccessibility(_scene([
      _text(1, 'Title', y: 8, fontSize: 32, bold: true),
      _text(2, 'Primary navigation', y: 60, ariaRole: 'navigation', ariaLabel: 'Primary'),
      _text(3, 'Cookie notice content', y: 100, ariaRole: 'dialog', ariaLabel: 'Cookie notice'),
      _text(4, '', y: 140, ariaRole: 'dialog'),
    ]));
    expect(report.landmarkCount, 1);
    expect(report.dialogCount, 2);
    expect(report.ariaLabelledCount, greaterThanOrEqualTo(2));
    expect(_codes(report), contains('missing-dialog-name'));
    expect(report.errorCount, 0);
  });

  test('invalid heading levels and explicit identity role labels are checked', () {
    final report = analyzeSceneAccessibility(_scene([
      _text(1, 'Title', y: 8, fontSize: 32, bold: true),
      _text(2, 'Bad heading', y: 50, fontSize: 24, ariaRole: 'heading', ariaLevel: 9),
      _text(3, 'Zero heading', y: 90, fontSize: 24, ariaRole: 'heading', ariaLevel: 0),
      _button(4, 'Hidden action', y: 140, ariaHidden: true),
      _text(5, 'Hidden note', y: 200, ariaHidden: true),
    ]));
    expect(
      report.issues.where((i) => i.code == 'invalid-heading-level').length,
      2,
    );
    expect(report.invalidHeadingLevelCount, 2);
    expect(_codes(report), contains('aria-hidden-focusable'));
    expect(report.ariaHiddenFocusableCount, 1);
    // The hidden non-focusable note must not trigger aria-hidden-focusable.
    expect(
      report.issues.where((i) =>
          i.code == 'aria-hidden-focusable' && i.boxId == 4).length,
      1,
    );
  });

  test('source-level ARIA id checks catch duplicate ids and dangling labelledby', () {
    final issues = auditHtmlAriaSource('''
      <div id="dup">A</div>
      <span id="dup" aria-labelledby="missing ghost">B</span>
      <p aria-labelledby="dup">C</p>
    ''');
    expect(
      issues.where((i) => i.code == 'duplicate-aria-id').length,
      1,
    );
    expect(
      issues
          .where((i) => i.code == 'aria-labelledby-missing-target')
          .map((i) => i.message)
          .join('\n'),
      allOf(contains('missing'), contains('ghost')),
    );
    final report = analyzeSceneAccessibility(_scene([
      _text(1, 'Title', y: 8, fontSize: 32, bold: true),
    ])).withAdditionalIssues(issues);
    expect(report.duplicateAriaIdCount, 1);
    expect(report.ariaLabelledbyMissingCount, 2);
    expect(report.warningCount, 3);
  });

  test('outputs ARIA names for images and fields through the Rust fixture', () {
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    engine.setViewport(800, 1200);
    engine.setUrl('https://a11y.test/fixture');
    final scene = engine.loadHtml(tool.semanticFixtureHtml);
    final report = analyzeSceneAccessibility(scene);
    expect(report.nodes.any((n) => n.label.contains('مرحبا')), isTrue);
    expect(report.nodes.any((n) => n.label.contains('বাংলা')), isTrue);
    expect(report.nodes.any((n) =>
        n.role == A11yRole.landmark && n.landmarkRole == 'navigation'), isTrue);
    expect(report.nodes.any((n) =>
        n.role == A11yRole.dialog && n.label == 'Cookie notice'), isTrue);
    expect(report.nodes.any((n) =>
        n.role == A11yRole.textField && n.label == 'Email address'), isTrue);
    expect(report.nodes.any((n) => n.hidden && n.box.ariaHidden), isTrue);
    expect(report.errorCount, 0, reason: report.issues.join('\n'));
    expect(report.warningCount, 0, reason: report.issues.join('\n'));
    expect(report.headingCount, 4);
    expect(report.linkCount, 1);
    expect(report.buttonCount, 1);
    expect(report.formFieldCount, 2);
    expect(report.imageCount, 1);
    expect(report.landmarkCount, 1);
    expect(report.dialogCount, 1);
    expect(report.ariaHiddenCount, greaterThanOrEqualTo(1));
  });

  testWidgets('AccessibilityAuditSheet renders summary and issue details',
      (tester) async {
    final scene = _scene([
      _text(1, 'Title', y: 8, fontSize: 32, bold: true),
      _button(2, '', y: 80, w: 100, h: 48),
      _image(3, '', y: 150),
    ]);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: AccessibilityAuditSheet(
          scene: scene,
          pageTitle: 'Audit test page',
          pageUrl: 'https://a11y.test/page',
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Accessibility audit'), findsOneWidget);
    expect(find.text('Audit test page · https://a11y.test/page'), findsOneWidget);
    expect(find.textContaining('critical issue'), findsWidgets);
    expect(find.text('Buttons'), findsOneWidget);
    expect(find.textContaining('without name'), findsOneWidget);
    expect(find.textContaining('missing-button-name'), findsOneWidget);
    expect(find.textContaining('missing-image-alt'), findsOneWidget);
  });
}
