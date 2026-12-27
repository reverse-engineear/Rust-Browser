// Accessibility helpers shared by the Flutter shell and the automated audit.
//
// This file intentionally has no Flutter imports so it can be used from both
// widget code (`home_page.dart`, `a11y_sheet.dart`) and the standalone Dart
// tool (`tool/a11y_audit.dart`).

import 'dart:math' as math;

import '../engine/engine.dart';

/// ARIA-like role inferred for a scene box.
///
/// The Rust layout currently emits only `kind` plus a handful of fields. When
/// the scene JSON carries optional `ariaRole`/`role`/`ariaLabel`/`ariaHidden`
/// fields (see [SceneBox]) those override the heuristics here. Until then the
/// mapping is best-effort from box kind, input type, href, alt and typography.
enum A11yRole {
  heading,
  link,
  button,
  textField,
  searchBox,
  passwordField,
  checkbox,
  radio,
  comboBox,
  image,
  text,
  video,
  frame,
  canvas,
  list,
  listItem,
  table,
  row,
  columnHeader,
  cell,
  landmark,
  dialog,
  block,
  presentation,
}

class A11yNode {
  final SceneBox box;
  final A11yRole role;

  /// Heading level (1..6) for [A11yRole.heading], otherwise null.
  final int? headingLevel;

  /// Resolved accessible name (aria-label, visible text, alt, or label fallback
  /// that the engine stored in `placeholder`).
  final String label;

  /// Optional hint, e.g. a placeholder when a persistent label exists.
  final String? hint;

  /// Optional value (select option label, text field value). Password values
  /// are never exposed.
  final String? value;

  final bool hidden;
  final bool disabled;
  final bool checked;
  final bool mixed;
  final bool interactive;
  final bool focusable;
  final bool liveRegion;

  /// Landmark token (`navigation`, `main`, `banner`, `contentinfo`,
  /// `complementary`, `region`, `form`, `search`, `article`) when the node
  /// carries a landmark ARIA role, otherwise null.
  final String? landmarkRole;

  /// Decorative boxes are visual-only: omit from the semantics tree, but do
  /// not treat them as explicitly `aria-hidden` for audit purposes.
  final bool decorative;

  final String? linkTarget;

  const A11yNode({
    required this.box,
    required this.role,
    this.headingLevel,
    required this.label,
    this.hint,
    this.value,
    this.hidden = false,
    this.disabled = false,
    this.checked = false,
    this.mixed = false,
    this.interactive = false,
    this.focusable = false,
    this.liveRegion = false,
    this.landmarkRole,
    this.decorative = false,
    this.linkTarget,
  });

  bool get isHeading => role == A11yRole.heading;
  bool get hasAccessibleName => label.trim().isNotEmpty;

  bool get isFormField =>
      role == A11yRole.textField ||
      role == A11yRole.searchBox ||
      role == A11yRole.passwordField ||
      role == A11yRole.checkbox ||
      role == A11yRole.radio ||
      role == A11yRole.comboBox;

  bool get isControl =>
      role == A11yRole.button ||
      role == A11yRole.textField ||
      role == A11yRole.searchBox ||
      role == A11yRole.passwordField ||
      role == A11yRole.checkbox ||
      role == A11yRole.radio ||
      role == A11yRole.comboBox;

  /// True when the node should be exposed to Flutter semantics.
  bool get inSemanticsTree => !hidden && !decorative;

  @override
  String toString() =>
      'A11yNode(role: ${role.name}, label: "$label", box: ${box.id})';
}

// ---------------------------------------------------------------------------
// Role / accessible-name mapping
// ---------------------------------------------------------------------------

String? _explicitRoleToken(SceneBox box) {
  final raw = (box.ariaRole ?? box.role)?.trim().toLowerCase();
  if (raw == null || raw.isEmpty) return null;
  final first = raw.split(RegExp(r'\s+')).first;
  return first.isEmpty ? null : first;
}

const Set<String> _landmarkTokenSet = {
  'navigation',
  'main',
  'banner',
  'contentinfo',
  'complementary',
  'region',
  'form',
  'search',
  'article',
};

String? _landmarkFromToken(String? token) =>
    token != null && _landmarkTokenSet.contains(token) ? token : null;

A11yRole? _roleFromAria(String? token) {
  switch (token) {
    case 'heading':
      return A11yRole.heading;
    case 'link':
      return A11yRole.link;
    case 'button':
    case 'menuitem':
    case 'menuitemcheckbox':
    case 'menuitemradio':
    case 'tab':
      return A11yRole.button;
    case 'checkbox':
    case 'switch':
      return A11yRole.checkbox;
    case 'radio':
      return A11yRole.radio;
    case 'textbox':
      return A11yRole.textField;
    case 'searchbox':
      return A11yRole.searchBox;
    case 'combobox':
    case 'listbox':
      return A11yRole.comboBox;
    case 'spinbutton':
    case 'slider':
      return A11yRole.textField;
    case 'img':
      return A11yRole.image;
    case 'list':
    case 'menu':
      return A11yRole.list;
    case 'listitem':
    case 'option':
      return A11yRole.listItem;
    case 'table':
    case 'grid':
      return A11yRole.table;
    case 'row':
      return A11yRole.row;
    case 'columnheader':
    case 'rowheader':
      return A11yRole.columnHeader;
    case 'cell':
    case 'gridcell':
      return A11yRole.cell;
    case 'navigation':
    case 'main':
    case 'banner':
    case 'contentinfo':
    case 'complementary':
    case 'region':
    case 'form':
    case 'search':
    case 'article':
      return A11yRole.landmark;
    case 'dialog':
    case 'alertdialog':
      return A11yRole.dialog;
    case 'label':
    case 'tooltip':
      return A11yRole.text;
    case 'group':
    case 'separator':
      return A11yRole.block;
    case 'video':
      return A11yRole.video;
    case 'canvas':
      return A11yRole.canvas;
    case 'presentation':
    case 'none':
      return A11yRole.presentation;
    case 'alert':
    case 'status':
    case 'log':
    case 'marquee':
    case 'timer':
      return A11yRole.text;
    default:
      return null;
  }
}

A11yRole _inferRole(SceneBox box, String? explicitToken) {
  final explicit = _roleFromAria(explicitToken);
  if (explicit != null) return explicit;
  switch (box.kind) {
    case 'text':
      if (box.href != null) return A11yRole.link;
      if (_looksLikeHeading(box)) return A11yRole.heading;
      return A11yRole.text;
    case 'button':
      return A11yRole.button;
    case 'input':
      switch (box.inputType) {
        case 'checkbox':
          return A11yRole.checkbox;
        case 'radio':
          return A11yRole.radio;
        case 'search':
          return A11yRole.searchBox;
        case 'password':
          return A11yRole.passwordField;
        case 'file':
          // The shell renders file inputs as a button that opens a picker.
          return A11yRole.button;
        default:
          return A11yRole.textField;
      }
    case 'select':
      return A11yRole.comboBox;
    case 'image':
      return A11yRole.image;
    case 'video':
      return A11yRole.video;
    case 'frame':
      return A11yRole.frame;
    case 'canvas':
      return A11yRole.canvas;
    case 'block':
      return A11yRole.block;
    case 'svg':
      return A11yRole.block;
    default:
      return A11yRole.text;
  }
}

bool _looksLikeHeading(SceneBox box) {
  if (box.kind != 'text') return false;
  if ((box.text ?? '').trim().isEmpty) return false;
  return box.fontSize >= 20 || (box.bold && box.fontSize >= 17);
}

int? _headingLevel(SceneBox box, String? explicitToken) {
  final explicitIsHeading = explicitToken == 'heading';
  if (!explicitIsHeading && !_looksLikeHeading(box)) return null;
  final level = box.ariaLevel;
  if (level != null && level >= 1 && level <= 6) return level;
  final size = box.fontSize;
  if (size >= 30) return 1;
  if (size >= 24) return 2;
  if (size >= 18) return 3;
  if (size >= 17) return 4;
  if (size >= 16) return 4;
  if (size >= 14) return 5;
  if (size > 0) return 6;
  // ARIA's default heading level when no level can be derived is 2.
  return explicitIsHeading ? 2 : null;
}

String _accessibleLabel(SceneBox box) {
  final aria = (box.ariaLabel ?? '').trim();
  if (aria.isNotEmpty) return aria;
  switch (box.kind) {
    case 'text':
    case 'button':
      return (box.text ?? '').trim();
    case 'input':
      final text = (box.text ?? '').trim();
      if (text.isNotEmpty) return text;
      return box.placeholder.trim();
    case 'select':
      final text = (box.text ?? '').trim();
      if (text.isNotEmpty) return text;
      return box.placeholder.trim();
    case 'image':
      return (box.alt ?? '').trim();
    case 'video':
      final alt = (box.alt ?? '').trim();
      if (alt.isNotEmpty) return alt;
      final src = (box.src ?? '').trim();
      if (src.isNotEmpty) return 'Video $src';
      return 'Video';
    case 'frame':
      final src = (box.src ?? '').trim();
      return src.isNotEmpty ? 'Frame $src' : 'Frame';
    default:
      return (box.text ?? '').trim();
  }
}

String? _nodeHint(SceneBox box, String label) {
  if (box.kind != 'input') return null;
  final placeholder = box.placeholder.trim();
  if (placeholder.isEmpty || placeholder == label) return null;
  if (box.inputType == 'checkbox' || box.inputType == 'radio') return null;
  return placeholder;
}

String? _nodeValue(SceneBox box, A11yRole role) {
  if (box.kind == 'select') {
    final values = box.options.map((o) => o.value).toList(growable: false);
    final current =
        values.contains(box.value) ? box.value : (values.isEmpty ? '' : values.first);
    for (final o in box.options) {
      if (o.value == current) return o.label;
    }
    return current.isEmpty ? null : current;
  }
  if (box.kind == 'input') {
    if (box.inputType == 'password') return null;
    final v = box.value.trim();
    return v.isEmpty ? null : v;
  }
  return null;
}

bool _hasLiveRole(String? token) =>
    token == 'alert' || token == 'status' || token == 'log' || token == 'marquee' || token == 'timer';

bool _isLiveRegion(SceneBox box, String? token) {
  final live = box.ariaLive?.trim().toLowerCase();
  if (live != null && live.isNotEmpty && live != 'off') return true;
  return _hasLiveRole(token);
}

A11yNode a11yNodeForBox(SceneBox box) {
  final explicitToken = _explicitRoleToken(box);
  final role = _inferRole(box, explicitToken);
  final label = _accessibleLabel(box);
  final hidden = box.ariaHidden || role == A11yRole.presentation;
  final headingLevel =
      role == A11yRole.heading ? _headingLevel(box, explicitToken) : null;
  final isInteractive = role == A11yRole.link ||
      role == A11yRole.button ||
      role == A11yRole.textField ||
      role == A11yRole.searchBox ||
      role == A11yRole.passwordField ||
      role == A11yRole.checkbox ||
      role == A11yRole.radio ||
      role == A11yRole.comboBox ||
      role == A11yRole.video;
  final disabled = box.disabled;
  final decorative = role == A11yRole.block ||
      role == A11yRole.frame ||
      role == A11yRole.canvas ||
      (role == A11yRole.image && label.isEmpty) ||
      (box.kind == 'svg' && box.ariaLabel == null && explicitToken != 'img');
  final checked = role == A11yRole.checkbox || role == A11yRole.radio
      ? box.checked
      : false;
  return A11yNode(
    box: box,
    role: role,
    headingLevel: headingLevel,
    label: label,
    hint: _nodeHint(box, label),
    value: _nodeValue(box, role),
    hidden: hidden,
    disabled: disabled,
    checked: checked,
    mixed: false,
    interactive: isInteractive && !hidden,
    focusable: isInteractive && !disabled && !hidden,
    liveRegion: _isLiveRegion(box, explicitToken),
    landmarkRole: _landmarkFromToken(explicitToken),
    decorative: decorative,
    linkTarget: role == A11yRole.link ? box.href : null,
  );
}

/// Builds one [A11yNode] per scene box, preserving scene order. Hidden nodes
/// are included with `hidden == true` so callers can decide whether to skip
/// them or report their properties.
List<A11yNode> buildA11yNodes(EngineScene scene) {
  return [for (final box in scene.boxes) a11yNodeForBox(box)];
}

// ---------------------------------------------------------------------------
// Color contrast (WCAG 2.x relative luminance / contrast ratio)
// ---------------------------------------------------------------------------

class A11yColor {
  final int r;
  final int g;
  final int b;
  final int a;

  const A11yColor(this.r, this.g, this.b, [this.a = 255]);

  double get _luminance {
    double channel(int value) {
      final c = value.clamp(0, 255) / 255.0;
      return c <= 0.03928
          ? c / 12.92
          : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
    }

    return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b);
  }

  /// Composites this (possibly translucent) color over an opaque-ish backdrop.
  A11yColor compositeOver(A11yColor bg) {
    if (a >= 255) return this;
    final sa = a / 255.0;
    final ba = bg.a / 255.0;
    final outA = sa + ba * (1.0 - sa);
    if (outA <= 0) return const A11yColor(0, 0, 0, 0);
    int mix(int fg, int back) =>
        ((fg * sa + back * ba * (1.0 - sa)) / outA).round().clamp(0, 255);
    return A11yColor(
      mix(r, bg.r),
      mix(g, bg.g),
      mix(b, bg.b),
      (outA * 255).round().clamp(0, 255),
    );
  }

  String toHex() =>
      '#${r.toRadixString(16).padLeft(2, '0')}'
      '${g.toRadixString(16).padLeft(2, '0')}'
      '${b.toRadixString(16).padLeft(2, '0')}';
}

/// Parses CSS hex (`#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`), `rgb()/rgba()` and
/// a few common color names. Returns null when the value cannot be interpreted.
A11yColor? parseA11yColor(String? raw) {
  if (raw == null) return null;
  var s = raw.trim().toLowerCase();
  if (s.isEmpty) return null;
  if (s == 'transparent') return const A11yColor(0, 0, 0, 0);
  switch (s) {
    case 'white':
      return const A11yColor(255, 255, 255);
    case 'black':
      return const A11yColor(0, 0, 0);
    case 'gray':
    case 'grey':
      return const A11yColor(128, 128, 128);
  }
  final fn = RegExp(r'^rgba?\(([^)]+)\)$').firstMatch(s);
  if (fn != null) {
    final parts = fn
        .group(1)!
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (parts.length < 3) return null;
    int? channel(String p) {
      final pct = p.endsWith('%');
      final val = double.tryParse(pct ? p.substring(0, p.length - 1) : p);
      if (val == null) return null;
      final scaled = pct ? val * 2.55 : val;
      return scaled.round().clamp(0, 255);
    }

    final r = channel(parts[0]);
    final g = channel(parts[1]);
    final b = channel(parts[2]);
    if (r == null || g == null || b == null) return null;
    var alpha = 255;
    if (parts.length >= 4) {
      final p = parts[3];
      final pct = p.endsWith('%');
      final val = double.tryParse(pct ? p.substring(0, p.length - 1) : p);
      if (val == null) return null;
      alpha = pct
          ? (val * 2.55).round().clamp(0, 255)
          : (val > 1 ? val.round() : (val * 255).round()).clamp(0, 255);
    }
    return A11yColor(r, g, b, alpha);
  }
  if (s.startsWith('#')) s = s.substring(1);
  if (RegExp(r'^[0-9a-f]+$').hasMatch(s)) {
    String expand(String h) => h.split('').map((c) => '$c$c').join();
    if (s.length == 3) s = expand(s);
    if (s.length == 4) s = expand(s);
    if (s.length == 6) s = '${s}ff';
    if (s.length == 8) {
      final value = int.tryParse(s, radix: 16);
      if (value == null) return null;
      return A11yColor(
        (value >> 24) & 0xFF,
        (value >> 16) & 0xFF,
        (value >> 8) & 0xFF,
        value & 0xFF,
      );
    }
  }
  return null;
}

/// WCAG 2.x contrast ratio between two opaque/semi-opaque colors.
double wcagContrastRatio(A11yColor foreground, A11yColor background) {
  final bg = background.a >= 255
      ? background
      : background.compositeOver(const A11yColor(255, 255, 255));
  final fg = foreground.a >= 255 ? foreground : foreground.compositeOver(bg);
  final l1 = fg._luminance;
  final l2 = bg._luminance;
  final hi = math.max(l1, l2);
  final lo = math.min(l1, l2);
  return (hi + 0.05) / (lo + 0.05);
}

A11yColor _sceneBackgroundColor(EngineScene scene) =>
    parseA11yColor(scene.background) ?? const A11yColor(255, 255, 255);

bool _coversPoint(SceneBox outer, SceneBox inner) {
  if (outer.w <= 0 || outer.h <= 0) return false;
  final cx = inner.x + inner.w / 2.0;
  final cy = inner.y + inner.h / 2.0;
  return cx >= outer.x - 0.5 &&
      cx <= outer.x + outer.w + 0.5 &&
      cy >= outer.y - 0.5 &&
      cy <= outer.y + outer.h + 0.5;
}

A11yColor? _boxPaintColor(SceneBox box) {
  final own = parseA11yColor(box.bg);
  if (own != null && own.a > 0) return own;
  final gradient = box.gradient;
  if (gradient != null && gradient.isNotEmpty) {
    final first = parseA11yColor(gradient.first);
    if (first != null && first.a > 0) return first;
  }
  return null;
}

/// Approximates the effective background behind [box]: its own background,
/// then the last painted containing block before it in scene order, then the
/// scene background. Gradients/overlays/opacity are approximated.
A11yColor effectiveBackgroundFor(
  EngineScene scene,
  SceneBox box,
  int boxIndex,
) {
  final base = _sceneBackgroundColor(scene);
  final own = _boxPaintColor(box);
  if (own != null) return own.a >= 255 ? own : own.compositeOver(base);
  A11yColor? found;
  final limit = math.min(boxIndex, scene.boxes.length);
  for (var i = 0; i < limit; i++) {
    final other = scene.boxes[i];
    if (other.kind != 'block' && other.kind != 'frame') continue;
    if (!_coversPoint(other, box)) continue;
    final color = _boxPaintColor(other);
    if (color == null) continue;
    found = color.a >= 255 ? color : color.compositeOver(base);
  }
  if (found != null) return found.a >= 255 ? found : found.compositeOver(base);
  return base;
}

// ---------------------------------------------------------------------------
// Audit report
// ---------------------------------------------------------------------------

enum A11ySeverity { error, warning, info }

class A11yIssue {
  final String code;
  final A11ySeverity severity;
  final String message;
  final int? boxId;
  final int? domId;
  final A11yRole? role;
  final double? ratio;

  const A11yIssue({
    required this.code,
    required this.severity,
    required this.message,
    this.boxId,
    this.domId,
    this.role,
    this.ratio,
  });

  String get severityLabel => severity.name.toUpperCase();

  @override
  String toString() {
    final loc = boxId == null ? '' : ' (box $boxId${domId == null ? '' : ', dom $domId'})';
    return '[$severityLabel] $code: $message$loc';
  }
}

class A11yAuditReport {
  final List<A11yNode> nodes;
  final List<A11yIssue> issues;
  final List<String> duplicateLabels;
  final int contrastChecked;
  final int focusableCount;

  const A11yAuditReport({
    required this.nodes,
    required this.issues,
    required this.duplicateLabels,
    required this.contrastChecked,
    required this.focusableCount,
  });

  Iterable<A11yIssue> get errors =>
      issues.where((i) => i.severity == A11ySeverity.error);
  Iterable<A11yIssue> get warnings =>
      issues.where((i) => i.severity == A11ySeverity.warning);
  Iterable<A11yIssue> get infos =>
      issues.where((i) => i.severity == A11ySeverity.info);

  int get errorCount => errors.length;
  int get warningCount => warnings.length;
  int get infoCount => infos.length;

  /// Warnings fail only when [strict] is true.
  bool hasFailures({bool strict = false}) =>
      errorCount > 0 || (strict && warningCount > 0);

  String verdict({bool strict = false}) {
    if (errorCount > 0) return 'FAIL';
    if (warningCount > 0) return strict ? 'FAIL' : 'WARN';
    return 'PASS';
  }

  Iterable<A11yNode> get _visible => nodes.where((n) => !n.hidden);

  int _countRole(A11yRole role) =>
      _visible.where((n) => n.role == role).length;

  int get headingCount => _countRole(A11yRole.heading);
  int get linkCount => _countRole(A11yRole.link);
  int get buttonCount => _countRole(A11yRole.button);
  int get imageCount => _countRole(A11yRole.image);
  int get formFieldCount => _visible.where((n) => n.isFormField).length;
  int get landmarkCount => _countRole(A11yRole.landmark);
  int get dialogCount => _countRole(A11yRole.dialog);
  int get ariaHiddenCount => nodes.where((n) => n.box.ariaHidden).length;
  int get ariaLabelledCount =>
      _visible.where((n) => (n.box.ariaLabel ?? '').trim().isNotEmpty).length;

  int get linksWithText =>
      _visible.where((n) => n.role == A11yRole.link && n.hasAccessibleName).length;
  int get linksWithoutText => linkCount - linksWithText;

  int get buttonsWithLabel =>
      _visible.where((n) => n.role == A11yRole.button && n.hasAccessibleName).length;
  int get buttonsWithoutLabel => buttonCount - buttonsWithLabel;

  int get formFieldsWithLabel =>
      _visible.where((n) => n.isFormField && n.hasAccessibleName).length;
  int get formFieldsWithoutLabel => formFieldCount - formFieldsWithLabel;

  int get imagesWithAlt =>
      _visible.where((n) => n.role == A11yRole.image && n.hasAccessibleName).length;
  int get imagesWithoutAlt => imageCount - imagesWithAlt;

  int get contrastWarnings => issues.where((i) => i.code == 'low-contrast').length;
  int get touchTargetWarnings =>
      issues.where((i) => i.code == 'small-touch-target').length;
  int get duplicateDomIdCount =>
      issues.where((i) => i.code == 'duplicate-dom-id').length;
  int get duplicateAriaIdCount =>
      issues.where((i) =>
          i.code == 'duplicate-aria-id' || i.code == 'duplicate-dom-id').length;
  int get ariaHiddenFocusableCount =>
      issues.where((i) => i.code == 'aria-hidden-focusable').length;
  int get invalidHeadingLevelCount =>
      issues.where((i) => i.code == 'invalid-heading-level').length;
  int get ariaLabelledbyMissingCount =>
      issues.where((i) => i.code == 'aria-labelledby-missing-target').length;
  int get duplicateLabelGroupCount => duplicateLabels.length;

  /// Returns a copy with additional audit issues (for example source-level
  /// HTML/ARIA diagnostics from the CLI tool).
  A11yAuditReport withAdditionalIssues(List<A11yIssue> extra) {
    if (extra.isEmpty) return this;
    return A11yAuditReport(
      nodes: nodes,
      issues: [...issues, ...extra],
      duplicateLabels: duplicateLabels,
      contrastChecked: contrastChecked,
      focusableCount: focusableCount,
    );
  }

  List<A11yIssue> sortedIssues() {
    final copy = List<A11yIssue>.from(issues);
    copy.sort((a, b) {
      final severity = a.severity.index.compareTo(b.severity.index);
      if (severity != 0) return severity;
      final boxCmp = (a.boxId ?? 0).compareTo(b.boxId ?? 0);
      if (boxCmp != 0) return boxCmp;
      return a.code.compareTo(b.code);
    });
    return copy;
  }
}

String _snippet(String text, [int max = 40]) {
  final oneLine = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (oneLine.length <= max) return oneLine;
  return '${oneLine.substring(0, max - 1)}…';
}

bool _hasLetterOrDigit(String text) {
  // Covers Latin, Arabic, Bengali and most other letter/digit ranges without
  // relying on regex Unicode property support in older Dart runtimes.
  return RegExp(
    r'[A-Za-z0-9\u00C0-\u024F\u0370-\u1FFF\u2C00-\uD7FF]',
  ).hasMatch(text);
}

const Set<String> _genericLinkLabels = {
  'click here',
  'click',
  'here',
  'link',
  'this link',
  'read more',
  'more',
  'more info',
  'learn more',
};

String _normalizeLabel(String label) =>
    label.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

/// Runs the pure scene-accessibility audit used by the tool and the in-app
/// sheet. This is an automated heuristic inspection of the rendered scene, not
/// a replacement for a real TalkBack/VoiceOver pass.
A11yAuditReport analyzeSceneAccessibility(
  EngineScene scene, {
  double minTouchTarget = 44.0,
  bool checkContrast = true,
  double normalTextContrast = 4.5,
  double largeTextContrast = 3.0,
}) {
  final nodes = buildA11yNodes(scene);
  final issues = <A11yIssue>[];
  final duplicateLabelCounts = <String, List<A11yNode>>{};
  var contrastChecked = 0;
  var focusableCount = 0;

  void addIssue(
    String code,
    A11ySeverity severity,
    String message, {
    A11yNode? node,
    double? ratio,
  }) {
    issues.add(A11yIssue(
      code: code,
      severity: severity,
      message: message,
      boxId: node?.box.id,
      domId: node?.box.domId == 0 ? null : node?.box.domId,
      role: node?.role,
      ratio: ratio,
    ));
  }

  bool _isFocusableRole(A11yRole role) =>
      role == A11yRole.link ||
      role == A11yRole.button ||
      role == A11yRole.textField ||
      role == A11yRole.searchBox ||
      role == A11yRole.passwordField ||
      role == A11yRole.checkbox ||
      role == A11yRole.radio ||
      role == A11yRole.comboBox;

  // 0. ARIA-hidden focusable controls still reachable by keyboard/screen
  // readers are an accessibility bug even though they are hidden visually.
  for (final node in nodes) {
    if (!node.box.ariaHidden || node.disabled) continue;
    if (_isFocusableRole(node.role)) {
      addIssue(
        'aria-hidden-focusable',
        A11ySeverity.warning,
        '${node.role.name} "${_snippet(node.label, 28)}" is aria-hidden but remains focusable/interactive',
        node: node,
      );
    }
  }

  // 1. Accessible names and label quality.
  for (final node in nodes) {
    if (node.hidden) continue;
    if (node.box.ariaLevel != null &&
        (node.box.ariaLevel! < 1 || node.box.ariaLevel! > 6)) {
      addIssue(
        'invalid-heading-level',
        A11ySeverity.warning,
        'aria-level ${node.box.ariaLevel} is outside the valid 1-6 range',
        node: node,
      );
    }
    final label = node.label.trim();
    switch (node.role) {
      case A11yRole.button:
        if (label.isEmpty) {
          addIssue(
            'missing-button-name',
            A11ySeverity.error,
            'Button has no accessible name',
            node: node,
          );
        } else if (!_hasLetterOrDigit(label)) {
          addIssue(
            'non-descriptive-label',
            A11ySeverity.warning,
            'Button label "$label" is symbol-only / non-descriptive',
            node: node,
          );
        }
        break;
      case A11yRole.link:
        if (label.isEmpty) {
          addIssue(
            'missing-link-name',
            A11ySeverity.error,
            'Link has no accessible text or aria-label',
            node: node,
          );
        } else {
          final normalized =
              _normalizeLabel(label).replaceAll(RegExp(r'[!.?]+$'), '');
          if (_genericLinkLabels.contains(normalized)) {
            addIssue(
              'generic-link-text',
              A11ySeverity.warning,
              'Link text "$label" is generic; describe the destination',
              node: node,
            );
          } else if (!_hasLetterOrDigit(label)) {
            addIssue(
              'non-descriptive-label',
              A11ySeverity.warning,
              'Link label "$label" is symbol-only / non-descriptive',
              node: node,
            );
          }
        }
        break;
      case A11yRole.textField:
      case A11yRole.searchBox:
      case A11yRole.passwordField:
      case A11yRole.checkbox:
      case A11yRole.radio:
        if (label.isEmpty) {
          addIssue(
            'missing-form-label',
            A11ySeverity.error,
            node.role == A11yRole.checkbox
                ? 'Checkbox has no accessible label'
                : (node.role == A11yRole.radio
                    ? 'Radio button has no accessible label'
                    : 'Form field has no accessible label or placeholder'),
            node: node,
          );
        }
        break;
      case A11yRole.comboBox:
        if (label.isEmpty) {
          addIssue(
            'missing-select-label',
            A11ySeverity.warning,
            'Select has no explicit label (scene select boxes do not carry label fields yet)',
            node: node,
          );
        }
        if (node.box.options.isEmpty) {
          addIssue(
            'empty-select-options',
            A11ySeverity.warning,
            'Select has no options',
            node: node,
          );
        }
        break;
      case A11yRole.image:
        if (label.isEmpty) {
          addIssue(
            'missing-image-alt',
            A11ySeverity.warning,
            'Image has no alt text or aria-label',
            node: node,
          );
        }
        break;
      case A11yRole.dialog:
        if (label.isEmpty) {
          addIssue(
            'missing-dialog-name',
            A11ySeverity.warning,
            'Dialog has no aria-label or aria-labelledby accessible name',
            node: node,
          );
        }
        break;
      default:
        break;
    }

    if (node.interactive && label.isNotEmpty) {
      final key = _normalizeLabel(label);
      duplicateLabelCounts.putIfAbsent(key, () => []).add(node);
    }
  }

  // 2. Heading structure and hierarchy.
  int? lastHeadingLevel;
  var firstHeading = true;
  var h1Count = 0;
  for (final node in nodes) {
    if (node.hidden || node.role != A11yRole.heading) continue;
    final label = node.label.trim();
    if (label.isEmpty) {
      addIssue(
        'missing-heading-text',
        A11ySeverity.warning,
        'Heading has no accessible text',
        node: node,
      );
      continue;
    }
    final level = (node.headingLevel ?? 2).clamp(1, 6);
    if (level == 1) h1Count++;
    if (firstHeading) {
      firstHeading = false;
      if (level > 1) {
        addIssue(
          'heading-skip',
          A11ySeverity.warning,
          'First heading is level $level (expected level 1): "${_snippet(label)}"',
          node: node,
        );
      }
    } else if (lastHeadingLevel != null && level > lastHeadingLevel + 1) {
      addIssue(
        'heading-skip',
        A11ySeverity.warning,
        'Heading level jumps from H$lastHeadingLevel to H$level: "${_snippet(label)}"',
        node: node,
      );
    }
    lastHeadingLevel = level;
  }
  if (h1Count > 1) {
    addIssue(
      'multiple-h1',
      A11ySeverity.info,
      'Page has $h1Count level-1 headings',
    );
  }

  // 3. Interactive boxes: size / hit area and focus order.
  final interactiveNodes = <A11yNode>[];
  for (final node in nodes) {
    if (node.hidden || !node.interactive) continue;
    interactiveNodes.add(node);
    if (node.box.w <= 0 || node.box.h <= 0) {
      addIssue(
        'zero-size-interactive',
        A11ySeverity.error,
        'Interactive ${node.role.name} "${_snippet(node.label, 24)}" has zero size',
        node: node,
      );
    }
    if (node.isControl && !node.disabled) {
      final tooSmall = node.box.w < minTouchTarget - 0.01 ||
          node.box.h < minTouchTarget - 0.01;
      if (tooSmall && node.box.w > 0 && node.box.h > 0) {
        final w = node.box.w.toStringAsFixed(node.box.w == node.box.w.roundToDouble() ? 0 : 1);
        final h = node.box.h.toStringAsFixed(node.box.h == node.box.h.roundToDouble() ? 0 : 1);
        final t = minTouchTarget == minTouchTarget.roundToDouble()
            ? minTouchTarget.toStringAsFixed(0)
            : minTouchTarget.toStringAsFixed(1);
        addIssue(
          'small-touch-target',
          A11ySeverity.warning,
          'Touch target ${w}x$h is below ${t}x$t for ${node.role.name} "${_snippet(node.label, 24)}"',
          node: node,
        );
      }
    }
  }

  final orderedFocusables = interactiveNodes
      .where((n) =>
          n.focusable &&
          !n.disabled &&
          !n.box.fixed &&
          n.box.w > 0 &&
          n.box.h > 0)
      .toList(growable: false);
  focusableCount = orderedFocusables.length;
  if (orderedFocusables.length > 1) {
    final visual = List<A11yNode>.from(orderedFocusables)
      ..sort((a, b) {
        final dy = a.box.y - b.box.y;
        if (dy.abs() > 0.5) return a.box.y.compareTo(b.box.y);
        final dx = a.box.x - b.box.x;
        if (dx.abs() > 0.5) return a.box.x.compareTo(b.box.x);
        return a.box.id.compareTo(b.box.id);
      });
    var mismatch = -1;
    for (var i = 0; i < orderedFocusables.length; i++) {
      if (!identical(orderedFocusables[i], visual[i])) {
        mismatch = i;
        break;
      }
    }
    if (mismatch >= 0) {
      addIssue(
        'focus-order',
        A11ySeverity.warning,
        'Focusable order differs from visual reading order starting at '
        '${orderedFocusables[mismatch].role.name} '
        '"${_snippet(orderedFocusables[mismatch].label, 24)}"',
        node: orderedFocusables[mismatch],
      );
    }
  }

  // 4. Color contrast approximation.
  if (checkContrast) {
    for (var i = 0; i < nodes.length; i++) {
      final node = nodes[i];
      if (node.hidden || node.decorative) continue;
      if (node.disabled) continue;
      if (node.label.trim().isEmpty) continue;
      final role = node.role;
      final checkableRole = role == A11yRole.text ||
          role == A11yRole.heading ||
          role == A11yRole.link ||
          role == A11yRole.button ||
          role == A11yRole.textField ||
          role == A11yRole.searchBox ||
          role == A11yRole.passwordField ||
          role == A11yRole.comboBox;
      if (!checkableRole) continue;
      final fg = parseA11yColor(node.box.color);
      if (fg == null || fg.a == 0) continue;
      final bg = effectiveBackgroundFor(scene, node.box, i);
      final ratio = wcagContrastRatio(fg, bg);
      contrastChecked++;
      final large = node.box.fontSize >= 24.0 ||
          (node.box.bold && node.box.fontSize >= 18.66);
      final threshold = large ? largeTextContrast : normalTextContrast;
      if (ratio + 0.005 < threshold) {
        addIssue(
          'low-contrast',
          A11ySeverity.warning,
          'Contrast ${ratio.toStringAsFixed(2)}:1 is below '
          '${threshold.toStringAsFixed(1)}:1 for ${role.name} '
          '"${_snippet(node.label, 28)}"',
          node: node,
          ratio: ratio,
        );
      }
    }
  }

  // 5. Duplicate DOM ids and duplicate control labels.
  final domGroups = <int, List<A11yNode>>{};
  for (final node in nodes) {
    if (node.hidden) continue;
    final domId = node.box.domId;
    if (domId == 0) continue;
    domGroups.putIfAbsent(domId, () => []).add(node);
  }
  for (final entry in domGroups.entries) {
    if (entry.value.length < 2) continue;
    final kinds = entry.value.map((n) => n.role.name).join(', ');
    addIssue(
      'duplicate-dom-id',
      A11ySeverity.warning,
      'DOM id ${entry.key} is used by ${entry.value.length} visible boxes ($kinds)',
      node: entry.value.first,
    );
  }

  final duplicateLabels = <String>[];
  for (final entry in duplicateLabelCounts.entries) {
    if (entry.value.length < 2) continue;
    final display = entry.value.first.label.trim();
    duplicateLabels.add(display);
    addIssue(
      'duplicate-control-label',
      A11ySeverity.info,
      '${entry.value.length} interactive controls share the label "$display"',
      node: entry.value.first,
    );
  }
  duplicateLabels.sort();

  return A11yAuditReport(
    nodes: nodes,
    issues: issues,
    duplicateLabels: duplicateLabels,
    contrastChecked: contrastChecked,
    focusableCount: focusableCount,
  );
}

final RegExp _htmlIdAttr = RegExp(
  r'''\bid\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))''',
  caseSensitive: false,
);
final RegExp _ariaLabelledbyAttr = RegExp(
  r'''\baria-labelledby\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))''',
  caseSensitive: false,
);

/// Source-level ARIA checks for raw HTML fixtures (used by the CLI audit
/// tool). Detects duplicate `id` attributes and dangling `aria-labelledby`
/// tokens before they are resolved into scene labels.
List<A11yIssue> auditHtmlAriaSource(String html) {
  final issues = <A11yIssue>[];
  final cleaned = html
      .replaceAll(RegExp(r'<!--[\s\S]*?-->'), ' ')
      .replaceAll(
        RegExp(r'<script\b[^>]*>[\s\S]*?</script>', caseSensitive: false),
        ' ',
      )
      .replaceAll(
        RegExp(r'<style\b[^>]*>[\s\S]*?</style>', caseSensitive: false),
        ' ',
      );
  final ids = <String>{};
  final idCounts = <String, int>{};
  for (final match in _htmlIdAttr.allMatches(cleaned)) {
    final id = (match.group(1) ?? match.group(2) ?? match.group(3) ?? '').trim();
    if (id.isEmpty) continue;
    ids.add(id);
    idCounts[id] = (idCounts[id] ?? 0) + 1;
  }
  for (final entry in idCounts.entries) {
    if (entry.value > 1) {
      issues.add(A11yIssue(
        code: 'duplicate-aria-id',
        severity: A11ySeverity.warning,
        message:
            'HTML id "${entry.key}" is defined ${entry.value} times (ARIA idrefs are ambiguous)',
      ));
    }
  }
  final tagPattern = RegExp(r'<[a-zA-Z][^>]*>');
  final reported = <String>{};
  for (final tag in tagPattern.allMatches(cleaned)) {
    final source = tag.group(0)!;
    for (final match in _ariaLabelledbyAttr.allMatches(source)) {
      final raw = (match.group(1) ?? match.group(2) ?? match.group(3) ?? '').trim();
      for (final token in raw.split(RegExp(r'\s+')).where((t) => t.isNotEmpty)) {
        if (!ids.contains(token) && reported.add('$raw::$token')) {
          issues.add(A11yIssue(
            code: 'aria-labelledby-missing-target',
            severity: A11ySeverity.warning,
            message:
                'aria-labelledby token "$token" has no matching id in the document',
          ));
        }
      }
    }
  }
  return issues;
}
