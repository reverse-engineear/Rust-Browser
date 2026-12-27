import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';

// ---------------------------------------------------------------------------
// Minimal synthetic binary builder (format v1, docs/scene_protocol.md)
// ---------------------------------------------------------------------------

class _SynthStrings {
  final List<String> values = [];
  final Map<String, int> indices = {};
  int intern(String value) {
    final existing = indices[value];
    if (existing != null) return existing;
    final idx = values.length;
    values.add(value);
    indices[value] = idx;
    return idx;
  }
}

void _u8(List<int> out, int v) => out.add(v & 0xff);

void _u16(List<int> out, int v) {
  out.add(v & 0xff);
  out.add((v >> 8) & 0xff);
}

void _u32(List<int> out, int v) {
  out.add(v & 0xff);
  out.add((v >> 8) & 0xff);
  out.add((v >> 16) & 0xff);
  out.add((v >> 24) & 0xff);
}

void _i32(List<int> out, int v) => _u32(out, v & 0xffffffff);

void _f32(List<int> out, double v) {
  final data = ByteData(4)..setFloat32(0, v, Endian.little);
  out.addAll(data.buffer.asUint8List());
}

void _ref(List<int> out, _SynthStrings strings, String value) {
  _u32(out, strings.intern(value));
}

Uint8List _buildSyntheticScene() {
  final strings = _SynthStrings();
  final backgroundRef = strings.intern('#abc');
  final titleRef = strings.intern('Synth title');
  final urlRef = strings.intern('https://synth.test/page');

  final body = <int>[];
  // One text box with every box/meta/text flag set except unused shape flags.
  const boxFlags = 0x7FFFF;
  _u32(body, boxFlags);
  _u32(body, 42);
  _u32(body, 77);
  _f32(body, 1.5);
  _f32(body, 2.25);
  _f32(body, 100.5);
  _f32(body, 40.0);
  _f32(body, 0.25); // opacity
  // fixed, sticky -> no data for fixed; sticky data below
  _f32(body, 4.5); // stickyTop
  _f32(body, 2.5); // stickyBottom
  _f32(body, 1.25); // tf a
  _f32(body, 0.0); // tf b
  _f32(body, 0.0); // tf c
  _f32(body, 1.0); // tf d
  _i32(body, -3); // zIndex
  _ref(body, strings, 'rtl');
  _ref(body, strings, 'isolate');
  _ref(body, strings, 'https://synth.test/bg.png');
  _ref(body, strings, 'cover');
  _ref(body, strings, 'center');
  _ref(body, strings, 'no-repeat');
  _ref(body, strings, 'multiply');
  _ref(body, strings, 'screen');
  _f32(body, 1.0);
  _f32(body, 2.0);
  _f32(body, 3.0);
  _f32(body, 4.0); // radiusCorners
  _ref(body, strings, '{"duration":100.0,"frames":[{"at":0.0}]}');
  _ref(body, strings, 'blur(2px)');
  _ref(body, strings, 'inset(1px)');
  _ref(body, strings, 'linear-gradient(black, transparent)');
  _ref(
      body,
      strings,
      '{"properties":["opacity"],"duration":300.0,"delay":50.0,"timing":"ease-in"}');

  const metaFlags = 0x1FFFFFFF;
  _u32(body, metaFlags);
  // clip
  _f32(body, 1.0);
  _f32(body, 2.0);
  _f32(body, 3.0);
  _f32(body, 4.0);
  // clipCorners
  _f32(body, 4.0);
  _f32(body, 8.0);
  _f32(body, 12.0);
  _f32(body, 16.0);
  _ref(body, strings, 'auto');
  _ref(body, strings, 'scroll');
  _f32(body, 12.5);
  _f32(body, 34.5);
  _f32(body, 2.0);
  _f32(body, 5.0);
  // stickyTopSet, stickyBottomSet -> no data
  _f32(body, 0.0);
  _f32(body, 0.0);
  _f32(body, 300.0);
  _f32(body, 400.0); // stickyCB
  _u32(body, 42); // stickyScroll
  _u32(body, 43); // stickyOwner
  _ref(body, strings, 'cover');
  _ref(body, strings, '10% 20%');
  _ref(body, strings, 'blur(4px)');
  _ref(body, strings, 'x mandatory');
  _ref(body, strings, 'start center');
  // scrollSnapStop, pseudoHost, pseudoSlot, ariaHidden
  _u32(body, 77); // pseudoHost
  _u8(body, 2); // pseudoSlot
  _ref(body, strings, 'button');
  _ref(body, strings, 'Close dialog');
  _ref(body, strings, 'dialog');
  _ref(body, strings, 'polite');
  _i32(body, 2); // ariaLevel

  // Text kind with all text flags.
  _u8(body, 0);
  _u32(body, 0x3FFF);
  _ref(body, strings, 'Hello & <world>');
  _f32(body, 18.5);
  _ref(body, strings, '#112233');
  _ref(body, strings, 'center');
  _ref(body, strings, '#fefefe'); // bg
  _f32(body, 7.0); // radius
  _ref(body, strings, 'https://example.test/link');
  _ref(body, strings, 'pre-wrap');
  _u32(body, 3); // maxLines
  _f32(body, 0.5); // letterSpacing
  _f32(body, 1.25); // wordSpacing
  _ref(body, strings, 'Inter');

  final out = <int>[];
  out.addAll(ascii.encode('RBSB'));
  _u16(out, 1);
  _u16(out, 0);
  final stringsLen = strings.values.fold<int>(
      0, (sum, s) => sum + 4 + utf8.encode(s).length);
  _u32(out, 40 + stringsLen + body.length);
  _f32(out, 321.5);
  _f32(out, 654.25);
  _u32(out, strings.values.length);
  _u32(out, 1);
  _u32(out, backgroundRef);
  _u32(out, titleRef);
  _u32(out, urlRef);
  for (final s in strings.values) {
    final bytes = utf8.encode(s);
    _u32(out, bytes.length);
    out.addAll(bytes);
  }
  out.addAll(body);
  return Uint8List.fromList(out);
}

class _SynthBinaryBuilder {
  final List<String> strings = [];
  final Map<String, int> _idx = {};
  int intern(String s) {
    final e = _idx[s];
    if (e != null) return e;
    final i = strings.length;
    strings.add(s);
    _idx[s] = i;
    return i;
  }
}

Uint8List _syntheticEmptyScene() {
  final b = _SynthBinaryBuilder();
  final bg = b.intern('#000000');
  final title = b.intern('');
  final url = b.intern('');
  final out = <int>[];
  out.addAll(ascii.encode('RBSB'));
  _u16(out, 1);
  _u16(out, 0);
  final stringsLen = b.strings.fold<int>(
      0, (sum, s) => sum + 4 + utf8.encode(s).length);
  _u32(out, 40 + stringsLen);
  _f32(out, 200.0);
  _f32(out, 100.0);
  _u32(out, b.strings.length);
  _u32(out, 0);
  _u32(out, bg);
  _u32(out, title);
  _u32(out, url);
  for (final s in b.strings) {
    final bytes = utf8.encode(s);
    _u32(out, bytes.length);
    out.addAll(bytes);
  }
  return Uint8List.fromList(out);
}

// ---------------------------------------------------------------------------
// Field-by-field comparison (binary preserves f32; JSON rounds some values)
// ---------------------------------------------------------------------------

const double _tol = 0.06;

void _expectDouble(double? actual, double? expected, String name) {
  if (actual == null || expected == null) {
    expect(actual, expected, reason: name);
  } else {
    expect(actual, closeTo(expected, _tol), reason: name);
  }
}

void _expectList4(List<double>? actual, List<double>? expected, String name) {
  if (actual == null || expected == null) {
    expect(actual, expected, reason: name);
    return;
  }
  expect(actual.length, expected.length, reason: name);
  for (var i = 0; i < actual.length; i++) {
    expect(actual[i], closeTo(expected[i], _tol), reason: '$name[$i]');
  }
}

void _expectDynamic(dynamic actual, dynamic expected, String name) {
  if (actual == null || expected == null) {
    expect(actual, expected, reason: name);
  } else if (actual is num && expected is num) {
    expect(actual.toDouble(), closeTo(expected.toDouble(), _tol),
        reason: name);
  } else if (actual is List && expected is List) {
    expect(actual.length, expected.length, reason: name);
    for (var i = 0; i < actual.length; i++) {
      _expectDynamic(actual[i], expected[i], '$name[$i]');
    }
  } else if (actual is Map && expected is Map) {
    expect(actual.keys.toSet(), expected.keys.toSet(), reason: name);
    for (final key in actual.keys) {
      _expectDynamic(actual[key], expected[key], '$name.$key');
    }
  } else {
    expect(actual, expected, reason: name);
  }
}

void _expectBoxEquivalent(SceneBox a, SceneBox b, int index) {
  final p = 'box[$index]';
  expect(a.id, b.id, reason: '$p.id');
  expect(a.domId, b.domId, reason: '$p.domId');
  expect(a.kind, b.kind, reason: '$p.kind');
  expect(a.x, closeTo(b.x, _tol), reason: '$p.x');
  expect(a.y, closeTo(b.y, _tol), reason: '$p.y');
  expect(a.w, closeTo(b.w, _tol), reason: '$p.w');
  expect(a.h, closeTo(b.h, _tol), reason: '$p.h');
  expect(a.text, b.text, reason: '$p.text');
  expect(a.fontSize, closeTo(b.fontSize, _tol), reason: '$p.fontSize');
  expect(a.bold, b.bold, reason: '$p.bold');
  expect(a.color, b.color, reason: '$p.color');
  expect(a.bg, b.bg, reason: '$p.bg');
  expect(a.align, b.align, reason: '$p.align');
  expect(a.radius, closeTo(b.radius, _tol), reason: '$p.radius');
  expect(a.opacity, closeTo(b.opacity, _tol), reason: '$p.opacity');
  expect(a.fixed, b.fixed, reason: '$p.fixed');
  expect(a.zIndex, b.zIndex, reason: '$p.zIndex');
  expect(a.gradient, b.gradient, reason: '$p.gradient');
  expect(a.border, b.border, reason: '$p.border');
  expect(a.borderWidth, closeTo(b.borderWidth, _tol), reason: '$p.borderWidth');
  expect(a.shadow, b.shadow, reason: '$p.shadow');
  expect(a.src, b.src, reason: '$p.src');
  expect(a.srcdoc, b.srcdoc, reason: '$p.srcdoc');
  expect(a.sandbox, b.sandbox, reason: '$p.sandbox');
  expect(a.alt, b.alt, reason: '$p.alt');
  expect(a.href, b.href, reason: '$p.href');
  expect(a.nowrap, b.nowrap, reason: '$p.nowrap');
  expect(a.whiteSpace, b.whiteSpace, reason: '$p.whiteSpace');
  expect(a.maxLines, b.maxLines, reason: '$p.maxLines');
  expect(a.ellipsis, b.ellipsis, reason: '$p.ellipsis');
  _expectDouble(a.letterSpacing, b.letterSpacing, '$p.letterSpacing');
  _expectDouble(a.wordSpacing, b.wordSpacing, '$p.wordSpacing');
  expect(a.italic, b.italic, reason: '$p.italic');
  expect(a.underline, b.underline, reason: '$p.underline');
  expect(a.strike, b.strike, reason: '$p.strike');
  expect(a.inputType, b.inputType, reason: '$p.inputType');
  expect(a.value, b.value, reason: '$p.value');
  expect(a.placeholder, b.placeholder, reason: '$p.placeholder');
  expect(a.checked, b.checked, reason: '$p.checked');
  expect(a.disabled, b.disabled, reason: '$p.disabled');
  expect(a.buttonType, b.buttonType, reason: '$p.buttonType');
  expect(a.options.length, b.options.length, reason: '$p.options.length');
  for (var i = 0; i < a.options.length; i++) {
    expect(a.options[i].value, b.options[i].value,
        reason: '$p.options[$i].value');
    expect(a.options[i].label, b.options[i].label,
        reason: '$p.options[$i].label');
  }
  _expectDynamic(a.viewBox, b.viewBox, '$p.viewBox');
  _expectDynamic(a.svgShapes, b.svgShapes, '$p.svgShapes');
  _expectList4(a.tf, b.tf, '$p.tf');
  expect(a.sticky, b.sticky, reason: '$p.sticky');
  expect(a.stickyTop, closeTo(b.stickyTop, _tol), reason: '$p.stickyTop');
  expect(a.stickyBottom, closeTo(b.stickyBottom, _tol),
      reason: '$p.stickyBottom');
  _expectDynamic(a.animation, b.animation, '$p.animation');
  _expectDynamic(a.canvasCommands, b.canvasCommands, '$p.canvasCommands');
  expect(a.filter, b.filter, reason: '$p.filter');
  expect(a.clipPath, b.clipPath, reason: '$p.clipPath');
  expect(a.maskImage, b.maskImage, reason: '$p.maskImage');
  _expectDynamic(a.transition, b.transition, '$p.transition');
  expect(a.direction, b.direction, reason: '$p.direction');
  expect(a.unicodeBidi, b.unicodeBidi, reason: '$p.unicodeBidi');
  expect(a.fontFamily, b.fontFamily, reason: '$p.fontFamily');
  expect(a.bgImage, b.bgImage, reason: '$p.bgImage');
  expect(a.bgSize, b.bgSize, reason: '$p.bgSize');
  expect(a.bgPosition, b.bgPosition, reason: '$p.bgPosition');
  expect(a.bgRepeat, b.bgRepeat, reason: '$p.bgRepeat');
  expect(a.blendMode, b.blendMode, reason: '$p.blendMode');
  expect(a.bgBlendMode, b.bgBlendMode, reason: '$p.bgBlendMode');
  _expectList4(a.radiusCorners, b.radiusCorners, '$p.radiusCorners');
  expect(a.stackingContext, b.stackingContext, reason: '$p.stackingContext');
  _expectList4(a.clip, b.clip, '$p.clip');
  _expectList4(a.clipCorners, b.clipCorners, '$p.clipCorners');
  expect(a.overflowX, b.overflowX, reason: '$p.overflowX');
  expect(a.overflowY, b.overflowY, reason: '$p.overflowY');
  expect(a.scrollContainer, b.scrollContainer, reason: '$p.scrollContainer');
  expect(a.scrollX, closeTo(b.scrollX, _tol), reason: '$p.scrollX');
  expect(a.scrollY, closeTo(b.scrollY, _tol), reason: '$p.scrollY');
  expect(a.stickyLeft, closeTo(b.stickyLeft, _tol), reason: '$p.stickyLeft');
  expect(a.stickyRight, closeTo(b.stickyRight, _tol), reason: '$p.stickyRight');
  expect(a.stickyTopSet, b.stickyTopSet, reason: '$p.stickyTopSet');
  expect(a.stickyBottomSet, b.stickyBottomSet, reason: '$p.stickyBottomSet');
  _expectList4(a.stickyCB, b.stickyCB, '$p.stickyCB');
  expect(a.stickyScroll, b.stickyScroll, reason: '$p.stickyScroll');
  expect(a.stickyOwner, b.stickyOwner, reason: '$p.stickyOwner');
  expect(a.ariaRole, b.ariaRole, reason: '$p.ariaRole');
  expect(a.ariaLabel, b.ariaLabel, reason: '$p.ariaLabel');
  expect(a.ariaHidden, b.ariaHidden, reason: '$p.ariaHidden');
  expect(a.role, b.role, reason: '$p.role');
  expect(a.ariaLive, b.ariaLive, reason: '$p.ariaLive');
  expect(a.ariaLevel, b.ariaLevel, reason: '$p.ariaLevel');
}

void _expectSceneEquivalent(EngineScene actual, EngineScene expected) {
  expect(actual.width, closeTo(expected.width, _tol));
  expect(actual.height, closeTo(expected.height, _tol));
  expect(actual.background, expected.background);
  expect(actual.boxes.length, expected.boxes.length);
  for (var i = 0; i < actual.boxes.length; i++) {
    _expectBoxEquivalent(actual.boxes[i], expected.boxes[i], i);
  }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  test('decodes a synthetic binary scene with all box/meta/text fields', () {
    final bytes = _buildSyntheticScene();
    final scene = EngineScene.fromBinary(bytes);
    expect(scene.width, 321.5);
    expect(scene.height, 654.25);
    expect(scene.background, '#abc');
    expect(scene.title, 'Synth title');
    expect(scene.url, 'https://synth.test/page');
    expect(scene.boxes, hasLength(1));
    final box = scene.boxes.single;
    expect(box.id, 42);
    expect(box.domId, 77);
    expect(box.kind, 'text');
    expect(box.x, 1.5);
    expect(box.y, 2.25);
    expect(box.w, 100.5);
    expect(box.h, 40.0);
    expect(box.opacity, 0.25);
    expect(box.fixed, isTrue);
    expect(box.sticky, isTrue);
    expect(box.stickyTop, 4.5);
    expect(box.stickyBottom, 2.5);
    expect(box.tf, [1.25, 0.0, 0.0, 1.0, 0.0, 0.0]);
    expect(box.zIndex, -3);
    expect(box.direction, 'rtl');
    expect(box.unicodeBidi, 'isolate');
    expect(box.bgImage, 'https://synth.test/bg.png');
    expect(box.bgSize, 'cover');
    expect(box.bgPosition, 'center');
    expect(box.bgRepeat, 'no-repeat');
    expect(box.blendMode, 'multiply');
    expect(box.bgBlendMode, 'screen');
    expect(box.radiusCorners, [1.0, 2.0, 3.0, 4.0]);
    expect(box.animation, isNotNull);
    expect(box.animation!['duration'], 100.0);
    expect(box.filter, 'blur(2px)');
    expect(box.clipPath, 'inset(1px)');
    expect(box.maskImage, 'linear-gradient(black, transparent)');
    expect(box.transition, isNotNull);
    expect(box.transition!['properties'], ['opacity']);
    expect(box.transition!['duration'], 300.0);
    expect(box.transition!['delay'], 50.0);
    expect(box.transition!['timing'], 'ease-in');
    expect(box.stackingContext, isTrue);
    expect(box.clip, [1.0, 2.0, 3.0, 4.0]);
    expect(box.clipCorners, [4.0, 8.0, 12.0, 16.0]);
    expect(box.overflowX, 'auto');
    expect(box.overflowY, 'scroll');
    expect(box.scrollContainer, isTrue);
    expect(box.scrollX, 12.5);
    expect(box.scrollY, 34.5);
    expect(box.stickyLeft, 2.0);
    expect(box.stickyRight, 5.0);
    expect(box.stickyTopSet, isTrue);
    expect(box.stickyBottomSet, isTrue);
    expect(box.stickyCB, [0.0, 0.0, 300.0, 400.0]);
    expect(box.stickyScroll, 42);
    expect(box.stickyOwner, 43);
    expect(box.ariaRole, 'button');
    expect(box.ariaLabel, 'Close dialog');
    expect(box.ariaHidden, isTrue);
    expect(box.role, 'dialog');
    expect(box.ariaLive, 'polite');
    expect(box.ariaLevel, 2);
    expect(box.text, 'Hello & <world>');
    expect(box.fontSize, 18.5);
    expect(box.bold, isTrue);
    expect(box.color, '#112233');
    expect(box.bg, '#fefefe');
    expect(box.align, 'center');
    expect(box.radius, 7.0);
    expect(box.href, 'https://example.test/link');
    expect(box.nowrap, isTrue);
    expect(box.whiteSpace, 'pre-wrap');
    expect(box.maxLines, 3);
    expect(box.ellipsis, isTrue);
    expect(box.letterSpacing, 0.5);
    expect(box.wordSpacing, 1.25);
    expect(box.italic, isTrue);
    expect(box.underline, isTrue);
    expect(box.strike, isTrue);
    expect(box.fontFamily, 'Inter');
  });

  test('rejects truncated and malformed binary payloads', () {
    final bytes = _buildSyntheticScene();
    for (final cut in [0, 1, 4, 20, 39, 40, 64, bytes.length - 1]) {
      expect(() => EngineScene.fromBinary(bytes.sublist(0, cut)),
          throwsFormatException,
          reason: 'prefix $cut');
    }

    Uint8List mutate(void Function(Uint8List b) fn) {
      final copy = Uint8List.fromList(bytes);
      fn(copy);
      return copy;
    }

    expect(() => EngineScene.fromBinary(mutate((b) => b[0] = 0x58)),
        throwsFormatException);
    expect(() => EngineScene.fromBinary(mutate((b) => b[4] = 2)),
        throwsFormatException);
    expect(() => EngineScene.fromBinary(mutate((b) => b[6] = 1)),
        throwsFormatException);
    expect(
        () => EngineScene.fromBinary(mutate((b) {
              final wrong = (bytes.length - 1) & 0xffffffff;
              b[8] = wrong & 0xff;
              b[9] = (wrong >> 8) & 0xff;
              b[10] = (wrong >> 16) & 0xff;
              b[11] = (wrong >> 24) & 0xff;
            })),
        throwsFormatException);
    expect(
        () => EngineScene.fromBinary(
            Uint8List.fromList([...bytes, 0])),
        throwsFormatException);
    expect(
        () => EngineScene.fromBinary(mutate((b) {
              b[28] = 0xff;
              b[29] = 0xff;
              b[30] = 0xff;
              b[31] = 0xff;
            })),
        throwsFormatException);
    expect(
        () => EngineScene.fromBinary(mutate((b) {
              // background ref out of range
              b[28] = 99;
              b[29] = 0;
              b[30] = 0;
              b[31] = 0;
            })),
        throwsFormatException);
    expect(
        () => EngineScene.fromBinary(mutate((b) {
              // huge box count
              b[24] = 0xff;
              b[25] = 0xff;
              b[26] = 0xff;
              b[27] = 0x7f;
            })),
        throwsFormatException);
    expect(
        () => EngineScene.fromBinary(mutate((b) {
              // huge string count
              b[20] = 0xff;
              b[21] = 0xff;
              b[22] = 0xff;
              b[23] = 0x7f;
            })),
        throwsFormatException);

    final empty = EngineScene.fromBinary(_syntheticEmptyScene());
    expect(empty.boxes, isEmpty);
    expect(empty.width, 200.0);
    expect(empty.height, 100.0);
    expect(empty.background, '#000000');
    expect(empty.title, '');
    expect(empty.url, '');
  });

  test('real engine binary scene matches sceneJson field for field', () {
    final engine = BrowserEngine.open();
    addTearDown(engine.dispose);
    expect(engine.supportsBinaryScene, isTrue,
        reason: 'engine library is missing engine_scene_binary symbols');
    expect(engine.useBinaryScene, isTrue);
    engine.setViewport(420, 800);
    engine.setUrl('https://binary.test/rich');
    final html = r'''<!doctype html>
<html><head><title>Binary Scene Test</title>
<style>
  body { background-color: #f5f5f5; }
  .card {
    background: linear-gradient(#112233, #445566);
    border: 2px solid #00ff00;
    border-radius: 10px 20px 30px 40px;
    box-shadow: 0 2px 4px #000000;
    padding: 8px;
    opacity: 0.5;
    transform: rotate(0.02rad);
    height: 80px;
  }
  .clip { overflow: hidden; border-radius: 8px; height: 40px; }
  .scroll { overflow: auto; width: 120px; height: 60px; }
  .sticky { position: sticky; top: 4px; left: 2px; }
  .txt {
    font-size: 18px;
    font-weight: bold;
    font-style: italic;
    text-decoration: underline line-through;
    letter-spacing: 1px;
    word-spacing: 2px;
    color: #ff0000;
    background: #ffeeaa;
    white-space: pre-wrap;
    font-family: monospace;
    max-lines: 2;
  }
  .anim { animation: spin 1s linear infinite; transition: opacity 300ms ease; }
  @keyframes spin { from { transform: rotate(0deg); } to { transform: rotate(360deg); } }
</style></head>
<body>
  <div class="card clip" role="dialog" aria-label="Panel" aria-hidden="true" aria-live="polite">
    <h1 aria-level="2">Rich binary scene</h1>
  </div>
  <p class="txt"><a href="https://binary.test/next">Link text</a></p>
  <div class="scroll" role="region" aria-label="Scroller">
    <div style="width:300px;height:200px;background:#abcdef"></div>
  </div>
  <div class="sticky">Sticky box</div>
  <img src="https://binary.test/image.png" alt="Picture" width="120" height="60">
  <video src="https://binary.test/video.mp4" width="260" height="140"></video>
  <iframe src="https://binary.test/frame" srcdoc="<p>frame</p>" sandbox="allow-scripts"></iframe>
  <canvas width="100" height="50"></canvas>
  <form>
    <input type="checkbox" value="on" placeholder="Pick" checked disabled>
    <button type="submit" disabled>Go</button>
    <select><option value="a">Alpha</option><option value="b" selected>Beta</option></select>
  </form>
  <svg viewBox="0 0 24 24" width="24" height="24">
    <path d="M0 0 L10 10 Z" fill="#f00" stroke="#00f" stroke-width="1.5"></path>
    <rect x="1" y="2" width="3" height="4" rx="0.5" fill="#0f0"></rect>
    <circle cx="5" cy="6" r="7" stroke="#fff" stroke-width="2"></circle>
    <line x1="0" y1="1" x2="2" y2="3" stroke="#333" stroke-width="0.75"></line>
  </svg>
  <div class="anim" style="z-index:5;position:relative">Animated</div>
</body></html>''';

    final loaded = engine.loadHtml(html);
    expect(loaded.title, 'Binary Scene Test');
    expect(loaded.url, 'https://binary.test/rich');
    final jsonScene = engine.sceneJson();
    final binaryBytes = engine.sceneBinary();
    expect(binaryBytes.length, greaterThan(40));
    expect(binaryBytes[0], 0x52);
    expect(binaryBytes[1], 0x42);
    expect(binaryBytes[2], 0x53);
    expect(binaryBytes[3], 0x42);
    final binaryScene = EngineScene.fromBinary(binaryBytes);
    final decodedScene = engine.sceneBinaryScene();
    final current = engine.currentScene();

    // Compare the binary decode against both decode paths and the JSON codec.
    _expectSceneEquivalent(binaryScene, jsonScene);
    _expectSceneEquivalent(decodedScene, jsonScene);
    _expectSceneEquivalent(current, jsonScene);

    // Make sure the fixture actually exercised the important box kinds.
    final kinds = jsonScene.boxes.map((b) => b.kind).toSet();
    for (final kind in [
      'text',
      'block',
      'image',
      'video',
      'frame',
      'canvas',
      'input',
      'button',
      'select',
      'svg'
    ]) {
      expect(kinds, contains(kind), reason: 'fixture missing kind $kind');
    }
    expect(jsonScene.boxes.any((b) => b.sticky), isTrue);
    expect(jsonScene.boxes.any((b) => b.tf != null), isTrue);
    expect(jsonScene.boxes.any((b) => b.clip != null), isTrue);
    expect(jsonScene.boxes.any((b) => b.scrollContainer), isTrue);
    expect(jsonScene.boxes.any((b) => b.ariaLabel != null), isTrue);
    expect(jsonScene.boxes.any((b) => b.svgShapes.isNotEmpty), isTrue);

    // Benchmark helper reports payload sizes and decode timings.
    final bench = engine.benchmarkSceneCodec(iterations: 20);
    // ignore: avoid_print
    print('scene codec: json=${bench['jsonBytes']}B binary=${bench['binaryBytes']}B '
        'jsonDecode=${bench['jsonDecodeUs']}us binaryDecode=${bench['binaryDecodeUs']}us '
        '(${bench['iterations']} iters)');
    expect(bench['binaryBytes'], greaterThan(0));
    expect(bench['binaryBytes']!, lessThan(bench['jsonBytes']!));
    expect(bench['jsonDecodeUs'], greaterThan(0));
    expect(bench['binaryDecodeUs'], greaterThan(0));
  });
}
