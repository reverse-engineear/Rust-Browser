// FFI bridge to the embedded Rust engine (`libwebengine.so`).
//
// Rust owns: HTML parsing -> DOM -> layout -> scene JSON, extension rules /
// content-script registry, and the FFmpeg-backed media player.
// Flutter owns: painting the scene, the custom player UI, and the shell.

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

// ---------------------------------------------------------------------------
// Scene model (mirrors engine/src/scene.rs)
// ---------------------------------------------------------------------------

class SceneOption {
  final String value;
  final String label;

  const SceneOption({required this.value, required this.label});
}

class SceneBox {
  final int id;
  final int domId;
  final String kind;
  final double x;
  final double y;
  final double w;
  final double h;
  final String? text;
  final double fontSize;
  final bool bold;
  final String? color;
  final String? bg;
  final String align;
  final double radius;
  final double opacity;
  final bool fixed;
  final int zIndex;
  final List<String>? gradient;
  final String? border;
  final double borderWidth;
  final bool shadow;
  final String? src;
  final String? srcdoc;
  final String? sandbox;
  final String? alt;
  final String? href;
  final bool nowrap;
  final String whiteSpace;
  final int? maxLines;
  final bool ellipsis;
  final double? letterSpacing;
  final double? wordSpacing;
  final bool italic;
  final bool underline;
  final bool strike;
  final String inputType;
  final String value;
  final String placeholder;
  final bool checked;
  final bool disabled;
  final String buttonType;
  final List<SceneOption> options;
  final List<double> viewBox;
  final List<Map<String, dynamic>> svgShapes;
  final List<double>? tf;
  final bool sticky;
  final double stickyTop;
  final double stickyBottom;
  final Map<String, dynamic>? animation;
  final List<Map<String, dynamic>> canvasCommands;
  final String? filter;
  final String? clipPath;
  final String? maskImage;
  final Map<String, dynamic>? transition;
  final String? direction;
  final String unicodeBidi;
  final String? fontFamily;
  final String? bgImage;
  final String bgSize;
  final String bgPosition;
  final String bgRepeat;
  final String blendMode;
  final String bgBlendMode;
  final List<double>? radiusCorners;

  // Optional layout metadata from engine/src/scene.rs BoxMeta.
  final bool stackingContext;
  final List<double>? clip;
  final List<double>? clipCorners;
  final String overflowX;
  final String overflowY;
  final bool scrollContainer;
  final double scrollX;
  final double scrollY;
  final double stickyLeft;
  final double stickyRight;
  final bool stickyTopSet;
  final bool stickyBottomSet;
  final List<double>? stickyCB;
  final int stickyScroll;
  final int stickyOwner;

  // Optional ARIA / role hints. The Rust layout currently does not emit these
  // (see docs/accessibility.md), but parsing them here lets the Flutter shell
  // consume them as soon as the scene JSON grows ARIA fields.
  final String? ariaRole;
  final String? ariaLabel;
  final bool ariaHidden;
  final String? role;
  final String? ariaLive;
  final int? ariaLevel;

  SceneBox({
    required this.id,
    this.domId = 0,
    required this.kind,
    required this.x,
    required this.y,
    required this.w,
    required this.h,
    this.text,
    this.fontSize = 16.0,
    this.bold = false,
    this.color,
    this.bg,
    this.align = 'left',
    this.radius = 0.0,
    this.opacity = 1.0,
    this.fixed = false,
    this.zIndex = 0,
    this.gradient,
    this.border,
    this.borderWidth = 0.0,
    this.shadow = false,
    this.src,
    this.srcdoc,
    this.sandbox,
    this.alt,
    this.href,
    this.nowrap = false,
    this.whiteSpace = 'normal',
    this.maxLines,
    this.ellipsis = false,
    this.letterSpacing,
    this.wordSpacing,
    this.italic = false,
    this.underline = false,
    this.strike = false,
    this.inputType = 'text',
    this.value = '',
    this.placeholder = '',
    this.checked = false,
    this.disabled = false,
    this.buttonType = 'submit',
    this.options = const [],
    this.viewBox = const [0, 0, 16, 16],
    this.svgShapes = const [],
    this.tf,
    this.sticky = false,
    this.stickyTop = 0.0,
    this.stickyBottom = 0.0,
    this.animation,
    this.canvasCommands = const [],
    this.filter,
    this.clipPath,
    this.maskImage,
    this.transition,
    this.direction,
    this.unicodeBidi = 'normal',
    this.fontFamily,
    this.bgImage,
    this.bgSize = 'auto',
    this.bgPosition = '0% 0%',
    this.bgRepeat = 'repeat',
    this.blendMode = 'normal',
    this.bgBlendMode = 'normal',
    this.radiusCorners,
    this.stackingContext = false,
    this.clip,
    this.clipCorners,
    this.overflowX = 'visible',
    this.overflowY = 'visible',
    this.scrollContainer = false,
    this.scrollX = 0.0,
    this.scrollY = 0.0,
    this.stickyLeft = 0.0,
    this.stickyRight = 0.0,
    this.stickyTopSet = false,
    this.stickyBottomSet = false,
    this.stickyCB,
    this.stickyScroll = 0,
    this.stickyOwner = 0,
    this.ariaRole,
    this.ariaLabel,
    this.ariaHidden = false,
    this.role,
    this.ariaLive,
    this.ariaLevel,
  });

  /// Returns a copy with resolved transition/animation presentation overrides.
  SceneBox copyWith({
    double? x,
    double? y,
    double? opacity,
    List<double>? tf,
    String? bg,
    String? color,
    bool? stackingContext,
    List<double>? clip,
    List<double>? clipCorners,
    String? overflowX,
    String? overflowY,
    bool? scrollContainer,
    double? scrollX,
    double? scrollY,
    double? stickyLeft,
    double? stickyRight,
    bool? stickyTopSet,
    bool? stickyBottomSet,
    List<double>? stickyCB,
    int? stickyScroll,
    int? stickyOwner,
  }) =>
      SceneBox(
        id: id,
        domId: domId,
        kind: kind,
        x: x ?? this.x,
        y: y ?? this.y,
        w: w,
        h: h,
        text: text,
        fontSize: fontSize,
        bold: bold,
        color: color ?? this.color,
        bg: bg ?? this.bg,
        align: align,
        radius: radius,
        opacity: opacity ?? this.opacity,
        fixed: fixed,
        zIndex: zIndex,
        gradient: gradient,
        border: border,
        borderWidth: borderWidth,
        shadow: shadow,
        src: src,
        srcdoc: srcdoc,
        sandbox: sandbox,
        alt: alt,
        href: href,
        nowrap: nowrap,
        whiteSpace: whiteSpace,
        maxLines: maxLines,
        ellipsis: ellipsis,
        letterSpacing: letterSpacing,
        wordSpacing: wordSpacing,
        italic: italic,
        underline: underline,
        strike: strike,
        inputType: inputType,
        value: value,
        placeholder: placeholder,
        checked: checked,
        disabled: disabled,
        buttonType: buttonType,
        options: options,
        viewBox: viewBox,
        svgShapes: svgShapes,
        tf: tf ?? this.tf,
        sticky: sticky,
        stickyTop: stickyTop,
        stickyBottom: stickyBottom,
        animation: animation,
        canvasCommands: canvasCommands,
        filter: filter,
        clipPath: clipPath,
        maskImage: maskImage,
        transition: transition,
        direction: direction,
        unicodeBidi: unicodeBidi,
        fontFamily: fontFamily,
        bgImage: bgImage,
        bgSize: bgSize,
        bgPosition: bgPosition,
        bgRepeat: bgRepeat,
        blendMode: blendMode,
        bgBlendMode: bgBlendMode,
        radiusCorners: radiusCorners,
        stackingContext: stackingContext ?? this.stackingContext,
        clip: clip ?? this.clip,
        clipCorners: clipCorners ?? this.clipCorners,
        overflowX: overflowX ?? this.overflowX,
        overflowY: overflowY ?? this.overflowY,
        scrollContainer: scrollContainer ?? this.scrollContainer,
        scrollX: scrollX ?? this.scrollX,
        scrollY: scrollY ?? this.scrollY,
        stickyLeft: stickyLeft ?? this.stickyLeft,
        stickyRight: stickyRight ?? this.stickyRight,
        stickyTopSet: stickyTopSet ?? this.stickyTopSet,
        stickyBottomSet: stickyBottomSet ?? this.stickyBottomSet,
        stickyCB: stickyCB ?? this.stickyCB,
        stickyScroll: stickyScroll ?? this.stickyScroll,
        stickyOwner: stickyOwner ?? this.stickyOwner,
        ariaRole: ariaRole,
        ariaLabel: ariaLabel,
        ariaHidden: ariaHidden,
        role: role,
        ariaLive: ariaLive,
        ariaLevel: ariaLevel,
      );

  factory SceneBox.fromJson(Map<String, dynamic> j) => SceneBox(
        id: (j['id'] as num).toInt(),
        domId: (j['domId'] as num?)?.toInt() ?? 0,
        kind: j['kind'] as String,
        x: (j['x'] as num).toDouble(),
        y: (j['y'] as num).toDouble(),
        w: (j['w'] as num).toDouble(),
        h: (j['h'] as num).toDouble(),
        text: j['text'] as String? ?? j['label'] as String?,
        fontSize: (j['fontSize'] as num?)?.toDouble() ?? 16.0,
        bold: j['bold'] as bool? ?? false,
        color: j['color'] as String?,
        bg: j['bg'] as String?,
        align: j['align'] as String? ?? 'left',
        radius: (j['radius'] as num?)?.toDouble() ?? 0.0,
        opacity: (j['opacity'] as num?)?.toDouble() ?? 1.0,
        fixed: j['fixed'] as bool? ?? false,
        zIndex: (j['z'] as num?)?.toInt() ?? 0,
        gradient: (j['gradient'] as List?)
            ?.map((c) => '$c')
            .toList(growable: false),
        border: j['border'] as String?,
        borderWidth: (j['borderWidth'] as num?)?.toDouble() ?? 0.0,
        shadow: j['shadow'] as bool? ?? false,
        src: j['src'] as String?,
        srcdoc: j['srcdoc'] as String?,
        sandbox: j['sandbox'] as String?,
        alt: j['alt'] as String?,
        href: j['href'] as String?,
        nowrap: j['nowrap'] as bool? ?? false,
        whiteSpace: j['whiteSpace'] as String? ?? 'normal',
        maxLines: (j['maxLines'] as num?)?.toInt(),
        ellipsis: j['ellipsis'] as bool? ?? false,
        letterSpacing: (j['letterSpacing'] as num?)?.toDouble(),
        wordSpacing: (j['wordSpacing'] as num?)?.toDouble(),
        italic: j['italic'] as bool? ?? false,
        underline: j['underline'] as bool? ?? false,
        strike: j['strike'] as bool? ?? false,
        inputType: j['inputType'] as String? ?? 'text',
        value: j['value'] as String? ?? '',
        placeholder: j['placeholder'] as String? ?? '',
        checked: j['checked'] as bool? ?? false,
        disabled: j['disabled'] as bool? ?? false,
        buttonType: j['buttonType'] as String? ?? 'submit',
        options: ((j['options'] as List?) ?? const [])
            .map((o) => SceneOption(
                  value: '${o['value'] ?? ''}',
                  label: '${o['label'] ?? ''}',
                ))
            .toList(growable: false),
        viewBox: ((j['viewBox'] as List?) ?? const [0, 0, 16, 16])
            .map((e) => (e as num).toDouble())
            .toList(growable: false),
        svgShapes: ((j['shapes'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList(growable: false),
        tf: (j['tf'] as List?)
            ?.whereType<num>()
            .map((e) => e.toDouble())
            .toList(growable: false),
        sticky: j['sticky'] as bool? ?? false,
        stickyTop: (j['stickyTop'] as num?)?.toDouble() ?? 0.0,
        stickyBottom: (j['stickyBottom'] as num?)?.toDouble() ?? 0.0,
        animation: j['animation'] is Map
            ? Map<String, dynamic>.from(j['animation'] as Map)
            : null,
        canvasCommands: ((j['commands'] as List?) ?? const [])
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList(growable: false),
        filter: j['filter'] as String?,
        clipPath: j['clipPath'] as String?,
        maskImage: j['maskImage'] as String?,
        transition: j['transition'] is Map
            ? Map<String, dynamic>.from(j['transition'] as Map)
            : null,
        direction: j['direction'] as String?,
        unicodeBidi: j['unicodeBidi'] as String? ?? 'normal',
        fontFamily: j['fontFamily'] as String?,
        bgImage: j['bgImage'] as String?,
        bgSize: j['bgSize'] as String? ?? 'auto',
        bgPosition: j['bgPosition'] as String? ?? '0% 0%',
        bgRepeat: j['bgRepeat'] as String? ?? 'repeat',
        blendMode: j['blendMode'] as String? ?? 'normal',
        bgBlendMode: j['bgBlendMode'] as String? ?? 'normal',
        radiusCorners: (j['radiusCorners'] as List?)
            ?.whereType<num>()
            .map((e) => e.toDouble())
            .toList(growable: false),
        stackingContext:
            _sceneBool(j['stackingContext'] ?? j['stacking_context']),
        clip: _sceneRect4(j['clip']),
        clipCorners: _sceneRect4(j['clipCorners'] ?? j['clip_corners']),
        overflowX:
            _sceneString(j['overflowX'] ?? j['overflow_x']) ?? 'visible',
        overflowY:
            _sceneString(j['overflowY'] ?? j['overflow_y']) ?? 'visible',
        scrollContainer:
            _sceneBool(j['scrollContainer'] ?? j['scroll_container']),
        scrollX: _sceneDouble(j['scrollX'] ?? j['scroll_x']),
        scrollY: _sceneDouble(j['scrollY'] ?? j['scroll_y']),
        stickyLeft: _sceneDouble(j['stickyLeft'] ?? j['sticky_left']),
        stickyRight: _sceneDouble(j['stickyRight'] ?? j['sticky_right']),
        stickyTopSet: _sceneBool(j['stickyTopSet'] ?? j['sticky_top_set']),
        stickyBottomSet:
            _sceneBool(j['stickyBottomSet'] ?? j['sticky_bottom_set']),
        stickyCB: _sceneRect4(j['stickyCB'] ?? j['sticky_cb']),
        stickyScroll: _sceneInt(j['stickyScroll'] ?? j['sticky_scroll']) ?? 0,
        stickyOwner: _sceneInt(j['stickyOwner'] ?? j['sticky_owner']) ?? 0,
        ariaRole: _sceneString(j['ariaRole'] ?? j['aria_role']),
        ariaLabel: _sceneString(j['ariaLabel'] ?? j['aria_label']),
        ariaHidden: _sceneBool(j['ariaHidden'] ?? j['aria_hidden']),
        role: _sceneString(j['role']),
        ariaLive: _sceneString(j['ariaLive'] ?? j['aria_live']),
        ariaLevel: _sceneInt(j['ariaLevel'] ?? j['aria_level']),
      );
}

String? _sceneString(dynamic value) {
  if (value is String) {
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
  return null;
}

bool _sceneBool(dynamic value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final v = value.trim().toLowerCase();
    return v == 'true' || v == '1' || v == 'yes';
  }
  return false;
}

int? _sceneInt(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim());
  return null;
}

double _sceneDouble(dynamic value) {
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value.trim()) ?? 0.0;
  return 0.0;
}

/// Parses a 4-element numeric rect `[x, y, w, h]` (or `[tl, tr, br, bl]` for
/// corner radii) from scene JSON. Returns null when absent or malformed.
List<double>? _sceneRect4(dynamic value) {
  if (value is! List || value.length < 4) return null;
  final out = <double>[];
  for (var i = 0; i < 4; i++) {
    final e = value[i];
    if (e is num) {
      final d = e.toDouble();
      if (!d.isFinite) return null;
      out.add(d);
    } else {
      final parsed = double.tryParse('$e'.trim());
      if (parsed == null || !parsed.isFinite) return null;
      out.add(parsed);
    }
  }
  return List<double>.unmodifiable(out);
}

class EngineScene {
  static int _nextRevision = 0;

  /// Monotonically increasing identity for this immutable scene snapshot.
  /// Used by the renderer's layer/tile cache keys to invalidate on scene
  /// changes (DOM/JS/style/layout updates produce a new snapshot).
  final int revision;
  final double width;
  final double height;
  final String background;
  /// Document metadata carried by the binary scene format (empty for JSON
  /// scenes, which do not serialize metadata).
  final String title;
  final String url;
  final List<SceneBox> boxes;

  EngineScene({
    required this.width,
    required this.height,
    required this.background,
    this.title = '',
    this.url = '',
    required this.boxes,
    int? revision,
  }) : revision = revision ?? ++_nextRevision;

  factory EngineScene.fromJsonString(String source) {
    final map = jsonDecode(source) as Map<String, dynamic>;
    final boxes = (map['boxes'] as List)
        .cast<Map<String, dynamic>>()
        .map(SceneBox.fromJson)
        .toList(growable: false);
    return EngineScene(
      width: (map['width'] as num).toDouble(),
      height: (map['height'] as num).toDouble(),
      background: map['background'] as String,
      boxes: boxes,
    );
  }

  /// Decodes the compact versioned binary scene format produced by
  /// `engine_scene_binary` (documented in `docs/scene_protocol.md`).
  ///
  /// Throws [FormatException] for truncated, malformed, or unsupported
  /// payloads. Callers on the hot path use [BrowserEngine.sceneBinary], which
  /// falls back to JSON when the FFI symbol is unavailable.
  factory EngineScene.fromBinary(Uint8List bytes) => _decodeSceneBinary(bytes);

  SceneBox? get videoBox {
    for (final b in boxes) {
      if (b.kind == 'video') return b;
    }
    return null;
  }
}

// ---------------------------------------------------------------------------
// Binary scene decoder (mirrors engine/src/scene.rs encoder, format v1)
// ---------------------------------------------------------------------------

const int _sceneBinaryHeaderLen = 40;
const int _sceneBinaryVersion = 1;

class _SceneBinaryReader {
  final Uint8List bytes;
  final ByteData _data;
  int pos;

  _SceneBinaryReader(this.bytes)
      : _data = ByteData.sublistView(bytes),
        pos = 0;

  int get remaining => bytes.length - pos;

  void _need(int n) {
    if (n < 0 || pos + n > bytes.length) {
      throw FormatException('Truncated scene binary at offset $pos');
    }
  }

  int readU8() {
    _need(1);
    final v = _data.getUint8(pos);
    pos += 1;
    return v;
  }

  int readU16() {
    _need(2);
    final v = _data.getUint16(pos, Endian.little);
    pos += 2;
    return v;
  }

  int readU32() {
    _need(4);
    final v = _data.getUint32(pos, Endian.little);
    pos += 4;
    return v;
  }

  int readI32() {
    _need(4);
    final v = _data.getInt32(pos, Endian.little);
    pos += 4;
    return v;
  }

  double readF32() {
    _need(4);
    final v = _data.getFloat32(pos, Endian.little);
    pos += 4;
    return v;
  }

  Uint8List readSlice(int n) {
    _need(n);
    final start = pos;
    pos += n;
    return Uint8List.sublistView(bytes, start, pos);
  }
}

String _sceneBinaryString(List<String> strings, int idx) {
  if (idx < 0 || idx >= strings.length) {
    throw FormatException('Scene binary string reference $idx out of range');
  }
  return strings[idx];
}

List<double> _sceneBinaryRect4(_SceneBinaryReader r) =>
    List<double>.unmodifiable(
        <double>[r.readF32(), r.readF32(), r.readF32(), r.readF32()]);

String? _sceneBinaryTrimmed(String? value) {
  if (value == null) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

Map<String, dynamic>? _sceneBinaryJsonObject(String raw) {
  if (raw.isEmpty) return null;
  try {
    final value = jsonDecode(raw);
    if (value is Map) return Map<String, dynamic>.from(value);
  } on FormatException {
    return null;
  }
  return null;
}

List<Map<String, dynamic>> _sceneBinaryCanvasCommands(String raw) {
  if (!raw.trimLeft().startsWith('[')) return const [];
  try {
    final value = jsonDecode(raw);
    if (value is List) {
      return value
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList(growable: false);
    }
  } on FormatException {
    return const [];
  }
  return const [];
}

class _SceneShapePaint {
  final String? fill;
  final String? stroke;
  final List<double>? tf;
  final double sw;

  const _SceneShapePaint(this.fill, this.stroke, this.tf, this.sw);
}

_SceneShapePaint _readSceneShapePaint(
    _SceneBinaryReader r, int flags, List<String> strings) {
  final fill = (flags & 0x1) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : null;
  final stroke = (flags & 0x2) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : null;
  final tf = (flags & 0x4) != 0
      ? List<double>.unmodifiable(<double>[
          r.readF32(),
          r.readF32(),
          r.readF32(),
          r.readF32(),
          r.readF32(),
          r.readF32(),
        ])
      : null;
  final sw = r.readF32();
  return _SceneShapePaint(fill, stroke, tf, sw);
}

void _putShapePaint(Map<String, dynamic> map, _SceneShapePaint paint,
    {required bool alwaysSw}) {
  if (paint.fill != null) map['fill'] = paint.fill;
  if (paint.stroke != null) map['stroke'] = paint.stroke;
  if (alwaysSw || paint.stroke != null || paint.sw > 0.0) {
    map['sw'] = paint.sw;
  }
  if (paint.tf != null) map['tf'] = paint.tf;
}

Map<String, dynamic> _decodeSceneSvgShape(
    _SceneBinaryReader r, List<String> strings) {
  final tag = r.readU8();
  final flags = r.readU32();
  if ((flags & ~0x7) != 0) {
    throw FormatException('Unknown svg shape flags $flags');
  }
  switch (tag) {
    case 0: // path
      final d = _sceneBinaryString(strings, r.readU32());
      final paint = _readSceneShapePaint(r, flags, strings);
      final map = <String, dynamic>{'t': 'path', 'd': d};
      _putShapePaint(map, paint, alwaysSw: false);
      return map;
    case 1: // rect
      final x = r.readF32();
      final y = r.readF32();
      final w = r.readF32();
      final h = r.readF32();
      final rx = r.readF32();
      final paint = _readSceneShapePaint(r, flags, strings);
      final map = <String, dynamic>{
        't': 'rect',
        'x': x,
        'y': y,
        'w': w,
        'h': h,
        'rx': rx,
      };
      _putShapePaint(map, paint, alwaysSw: false);
      return map;
    case 2: // circle
      final cx = r.readF32();
      final cy = r.readF32();
      final radius = r.readF32();
      final paint = _readSceneShapePaint(r, flags, strings);
      final map = <String, dynamic>{
        't': 'circle',
        'cx': cx,
        'cy': cy,
        'r': radius,
      };
      _putShapePaint(map, paint, alwaysSw: false);
      return map;
    case 3: // line
      final x1 = r.readF32();
      final y1 = r.readF32();
      final x2 = r.readF32();
      final y2 = r.readF32();
      final paint = _readSceneShapePaint(r, flags, strings);
      if (paint.fill != null) {
        throw const FormatException('Svg line shape cannot carry fill');
      }
      final map = <String, dynamic>{
        't': 'line',
        'x1': x1,
        'y1': y1,
        'x2': x2,
        'y2': y2,
      };
      if (paint.stroke != null) map['stroke'] = paint.stroke;
      map['sw'] = paint.sw;
      if (paint.tf != null) map['tf'] = paint.tf;
      return map;
    default:
      throw FormatException('Unknown svg shape tag $tag');
  }
}

EngineScene _decodeSceneBinary(Uint8List bytes) {
  if (bytes.length < _sceneBinaryHeaderLen) {
    throw FormatException(
        'Truncated scene binary header (${bytes.length} < $_sceneBinaryHeaderLen)');
  }
  if (bytes[0] != 0x52 ||
      bytes[1] != 0x42 ||
      bytes[2] != 0x53 ||
      bytes[3] != 0x42) {
    throw const FormatException('Invalid scene binary magic');
  }
  final r = _SceneBinaryReader(bytes)..pos = 4;
  final version = r.readU16();
  if (version != _sceneBinaryVersion) {
    throw FormatException('Unsupported scene binary version $version');
  }
  final flags = r.readU16();
  if (flags != 0) {
    throw FormatException('Unsupported scene binary flags $flags');
  }
  final totalLen = r.readU32();
  if (totalLen != bytes.length) {
    throw FormatException(
        'Scene binary length mismatch (header $totalLen != actual ${bytes.length})');
  }
  final width = r.readF32();
  final height = r.readF32();
  final stringCount = r.readU32();
  final boxCount = r.readU32();
  final backgroundIdx = r.readU32();
  final titleIdx = r.readU32();
  final urlIdx = r.readU32();
  if (r.pos != _sceneBinaryHeaderLen) {
    throw const FormatException('Malformed scene binary header');
  }

  if (stringCount > r.remaining ~/ 4) {
    throw const FormatException('Scene binary string count exceeds payload');
  }
  final strings = List<String>.filled(stringCount, '', growable: false);
  for (var i = 0; i < stringCount; i++) {
    final len = r.readU32();
    if (len > r.remaining) {
      throw const FormatException('Truncated scene binary string table');
    }
    final slice = r.readSlice(len);
    try {
      strings[i] = utf8.decode(slice);
    } on FormatException {
      throw const FormatException(
          'Scene binary string table is not valid UTF-8');
    }
  }
  final background = _sceneBinaryString(strings, backgroundIdx);
  final title = _sceneBinaryString(strings, titleIdx);
  final url = _sceneBinaryString(strings, urlIdx);

  if (boxCount > r.remaining ~/ 8) {
    throw const FormatException('Scene binary box count exceeds payload');
  }
  final boxes = <SceneBox>[];
  for (var i = 0; i < boxCount; i++) {
    boxes.add(_decodeSceneBox(r, strings));
  }
  if (r.remaining != 0) {
    throw FormatException(
        'Trailing bytes in scene binary (${r.remaining})');
  }
  return EngineScene(
    width: width,
    height: height,
    background: background,
    title: title,
    url: url,
    boxes: List<SceneBox>.unmodifiable(boxes),
  );
}

SceneBox _decodeSceneBox(_SceneBinaryReader r, List<String> strings) {
  final flags = r.readU32();
  if ((flags & ~0x7FFFF) != 0) {
    throw FormatException('Unknown box flags $flags');
  }
  final id = r.readU32();
  final domId = r.readU32();
  final x = r.readF32();
  final y = r.readF32();
  final w = r.readF32();
  final h = r.readF32();

  final opacity = (flags & 0x1) != 0 ? r.readF32() : 1.0;
  final fixed = (flags & 0x2) != 0;
  var sticky = false;
  var stickyTop = 0.0;
  var stickyBottom = 0.0;
  if ((flags & 0x4) != 0) {
    sticky = true;
    stickyTop = r.readF32();
    stickyBottom = r.readF32();
  }
  List<double>? tf;
  if ((flags & 0x8) != 0) {
    tf = List<double>.unmodifiable(<double>[
      r.readF32(),
      r.readF32(),
      r.readF32(),
      r.readF32(),
      0.0,
      0.0,
    ]);
  }
  final zIndex = (flags & 0x10) != 0 ? r.readI32() : 0;
  final direction = (flags & 0x20) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : null;
  final unicodeBidi = (flags & 0x40) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : 'normal';
  final bgImage = (flags & 0x80) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : null;
  final bgSize = (flags & 0x100) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : 'auto';
  final bgPosition = (flags & 0x200) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : '0% 0%';
  final bgRepeat = (flags & 0x400) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : 'repeat';
  final blendMode = (flags & 0x800) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : 'normal';
  final bgBlendMode = (flags & 0x1000) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : 'normal';
  final radiusCorners =
      (flags & 0x2000) != 0 ? _sceneBinaryRect4(r) : null;
  final animation = (flags & 0x4000) != 0
      ? _sceneBinaryJsonObject(_sceneBinaryString(strings, r.readU32()))
      : null;
  final filter = (flags & 0x8000) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : null;
  final clipPath = (flags & 0x10000) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : null;
  final maskImage = (flags & 0x20000) != 0
      ? _sceneBinaryString(strings, r.readU32())
      : null;
  final transition = (flags & 0x40000) != 0
      ? _sceneBinaryJsonObject(_sceneBinaryString(strings, r.readU32()))
      : null;

  final metaFlags = r.readU32();
  if ((metaFlags & ~0x1FFFFFFF) != 0) {
    throw FormatException('Unknown box meta flags $metaFlags');
  }
  final stackingContext = (metaFlags & 0x1) != 0;
  final clip = (metaFlags & 0x2) != 0 ? _sceneBinaryRect4(r) : null;
  final clipCorners =
      (metaFlags & 0x4) != 0 ? _sceneBinaryRect4(r) : null;
  final overflowX = (metaFlags & 0x8) != 0
      ? (_sceneBinaryTrimmed(
              _sceneBinaryString(strings, r.readU32())) ??
          'visible')
      : 'visible';
  final overflowY = (metaFlags & 0x10) != 0
      ? (_sceneBinaryTrimmed(
              _sceneBinaryString(strings, r.readU32())) ??
          'visible')
      : 'visible';
  final scrollContainer = (metaFlags & 0x20) != 0;
  final scrollX = (metaFlags & 0x40) != 0 ? r.readF32() : 0.0;
  final scrollY = (metaFlags & 0x80) != 0 ? r.readF32() : 0.0;
  final stickyLeft = (metaFlags & 0x100) != 0 ? r.readF32() : 0.0;
  final stickyRight = (metaFlags & 0x200) != 0 ? r.readF32() : 0.0;
  final stickyTopSet = (metaFlags & 0x400) != 0;
  final stickyBottomSet = (metaFlags & 0x800) != 0;
  final stickyCB =
      (metaFlags & 0x1000) != 0 ? _sceneBinaryRect4(r) : null;
  final stickyScroll = (metaFlags & 0x2000) != 0 ? r.readU32() : 0;
  final stickyOwner = (metaFlags & 0x4000) != 0 ? r.readU32() : 0;
  // object-fit/object-position/backdrop-filter/scroll-snap/pseudo fields are
  // carried by the format for forward compatibility; SceneBox does not model
  // them yet, so consume their payloads without allocating.
  if ((metaFlags & 0x8000) != 0) r.readU32();
  if ((metaFlags & 0x10000) != 0) r.readU32();
  if ((metaFlags & 0x20000) != 0) r.readU32();
  if ((metaFlags & 0x40000) != 0) r.readU32();
  if ((metaFlags & 0x80000) != 0) r.readU32();
  if ((metaFlags & 0x200000) != 0) r.readU32();
  if ((metaFlags & 0x400000) != 0) r.readU8();
  final ariaHidden = (metaFlags & 0x800000) != 0;
  final ariaRole = (metaFlags & 0x1000000) != 0
      ? _sceneBinaryTrimmed(_sceneBinaryString(strings, r.readU32()))
      : null;
  final ariaLabel = (metaFlags & 0x2000000) != 0
      ? _sceneBinaryTrimmed(_sceneBinaryString(strings, r.readU32()))
      : null;
  final role = (metaFlags & 0x4000000) != 0
      ? _sceneBinaryTrimmed(_sceneBinaryString(strings, r.readU32()))
      : null;
  final ariaLive = (metaFlags & 0x8000000) != 0
      ? _sceneBinaryTrimmed(_sceneBinaryString(strings, r.readU32()))
      : null;
  final ariaLevel = (metaFlags & 0x10000000) != 0 ? r.readI32() : null;

  var kind = '';
  String? text;
  var fontSize = 16.0;
  var bold = false;
  String? color;
  String? bg;
  var align = 'left';
  var radius = 0.0;
  List<String>? gradient;
  String? border;
  var borderWidth = 0.0;
  var shadow = false;
  String? src;
  String? srcdoc;
  String? sandbox;
  String? alt;
  String? href;
  var nowrap = false;
  var whiteSpace = 'normal';
  int? maxLines;
  var ellipsis = false;
  double? letterSpacing;
  double? wordSpacing;
  var italic = false;
  var underline = false;
  var strike = false;
  var inputType = 'text';
  var value = '';
  var placeholder = '';
  var checked = false;
  var disabled = false;
  var buttonType = 'submit';
  List<SceneOption> options = const [];
  List<double> viewBox = const [0, 0, 16, 16];
  List<Map<String, dynamic>> svgShapes = const [];
  List<Map<String, dynamic>> canvasCommands = const [];
  String? fontFamily;

  final kindTag = r.readU8();
  switch (kindTag) {
    case 0: // text
      final kf = r.readU32();
      if ((kf & ~0x3FFF) != 0) {
        throw FormatException('Unknown text box flags $kf');
      }
      kind = 'text';
      text = _sceneBinaryString(strings, r.readU32());
      fontSize = r.readF32();
      color = _sceneBinaryString(strings, r.readU32());
      align = _sceneBinaryString(strings, r.readU32());
      bold = (kf & 0x1) != 0;
      if ((kf & 0x2) != 0) bg = _sceneBinaryString(strings, r.readU32());
      if ((kf & 0x4) != 0) radius = r.readF32();
      if ((kf & 0x8) != 0) href = _sceneBinaryString(strings, r.readU32());
      nowrap = (kf & 0x10) != 0;
      if ((kf & 0x20) != 0) {
        whiteSpace = _sceneBinaryString(strings, r.readU32());
      }
      if ((kf & 0x40) != 0) maxLines = r.readU32();
      ellipsis = (kf & 0x80) != 0;
      if ((kf & 0x100) != 0) letterSpacing = r.readF32();
      if ((kf & 0x200) != 0) wordSpacing = r.readF32();
      italic = (kf & 0x400) != 0;
      underline = (kf & 0x800) != 0;
      strike = (kf & 0x1000) != 0;
      if ((kf & 0x2000) != 0) {
        fontFamily = _sceneBinaryString(strings, r.readU32());
      }
      break;
    case 1: // block
      final kf = r.readU32();
      if ((kf & ~0xF) != 0) {
        throw FormatException('Unknown block box flags $kf');
      }
      kind = 'block';
      radius = r.readF32();
      if ((kf & 0x1) != 0) bg = _sceneBinaryString(strings, r.readU32());
      if ((kf & 0x2) != 0) {
        gradient = List<String>.unmodifiable(<String>[
          _sceneBinaryString(strings, r.readU32()),
          _sceneBinaryString(strings, r.readU32()),
        ]);
      }
      if ((kf & 0x4) != 0) {
        border = _sceneBinaryString(strings, r.readU32());
        borderWidth = r.readF32();
      }
      shadow = (kf & 0x8) != 0;
      break;
    case 2: // video
      kind = 'video';
      src = _sceneBinaryString(strings, r.readU32());
      break;
    case 3: // frame
      final kf = r.readU32();
      if ((kf & ~0x3) != 0) {
        throw FormatException('Unknown frame box flags $kf');
      }
      kind = 'frame';
      src = _sceneBinaryString(strings, r.readU32());
      if ((kf & 0x1) != 0) {
        srcdoc = _sceneBinaryString(strings, r.readU32());
      }
      if ((kf & 0x2) != 0) {
        sandbox = _sceneBinaryString(strings, r.readU32());
      }
      break;
    case 4: // canvas
      kind = 'canvas';
      canvasCommands =
          _sceneBinaryCanvasCommands(_sceneBinaryString(strings, r.readU32()));
      break;
    case 5: // image
      kind = 'image';
      src = _sceneBinaryString(strings, r.readU32());
      alt = _sceneBinaryString(strings, r.readU32());
      break;
    case 6: // input
      final kf = r.readU32();
      if ((kf & ~0x3F) != 0) {
        throw FormatException('Unknown input box flags $kf');
      }
      kind = 'input';
      inputType = _sceneBinaryString(strings, r.readU32());
      value = _sceneBinaryString(strings, r.readU32());
      placeholder = _sceneBinaryString(strings, r.readU32());
      checked = (kf & 0x1) != 0;
      disabled = (kf & 0x2) != 0;
      if ((kf & 0x4) != 0) bg = _sceneBinaryString(strings, r.readU32());
      if ((kf & 0x8) != 0) color = _sceneBinaryString(strings, r.readU32());
      if ((kf & 0x10) != 0) {
        border = _sceneBinaryString(strings, r.readU32());
      }
      if ((kf & 0x20) != 0) radius = r.readF32();
      break;
    case 7: // button
      final kf = r.readU32();
      if ((kf & ~0x1F) != 0) {
        throw FormatException('Unknown button box flags $kf');
      }
      kind = 'button';
      text = _sceneBinaryString(strings, r.readU32());
      buttonType = _sceneBinaryString(strings, r.readU32());
      disabled = (kf & 0x1) != 0;
      if ((kf & 0x2) != 0) bg = _sceneBinaryString(strings, r.readU32());
      if ((kf & 0x4) != 0) color = _sceneBinaryString(strings, r.readU32());
      if ((kf & 0x8) != 0) {
        border = _sceneBinaryString(strings, r.readU32());
      }
      if ((kf & 0x10) != 0) radius = r.readF32();
      break;
    case 8: // select
      final kf = r.readU32();
      if ((kf & ~0x1) != 0) {
        throw FormatException('Unknown select box flags $kf');
      }
      kind = 'select';
      value = _sceneBinaryString(strings, r.readU32());
      disabled = (kf & 0x1) != 0;
      final count = r.readU32();
      if (count > r.remaining ~/ 8) {
        throw const FormatException(
            'Scene binary select option count exceeds payload');
      }
      final opts = <SceneOption>[];
      for (var i = 0; i < count; i++) {
        final v = _sceneBinaryString(strings, r.readU32());
        final label = _sceneBinaryString(strings, r.readU32());
        opts.add(SceneOption(value: v, label: label));
      }
      options = List<SceneOption>.unmodifiable(opts);
      break;
    case 9: // svg
      kind = 'svg';
      viewBox = List<double>.unmodifiable(<double>[
        r.readF32(),
        r.readF32(),
        r.readF32(),
        r.readF32(),
      ]);
      final count = r.readU32();
      if (count > r.remaining ~/ 8) {
        throw const FormatException(
            'Scene binary svg shape count exceeds payload');
      }
      final shapes = <Map<String, dynamic>>[];
      for (var i = 0; i < count; i++) {
        shapes.add(_decodeSceneSvgShape(r, strings));
      }
      svgShapes = List<Map<String, dynamic>>.unmodifiable(shapes);
      break;
    default:
      throw FormatException('Unknown box kind tag $kindTag');
  }

  return SceneBox(
    id: id,
    domId: domId,
    kind: kind,
    x: x,
    y: y,
    w: w,
    h: h,
    text: text,
    fontSize: fontSize,
    bold: bold,
    color: color,
    bg: bg,
    align: align,
    radius: radius,
    opacity: opacity,
    fixed: fixed,
    zIndex: zIndex,
    gradient: gradient,
    border: border,
    borderWidth: borderWidth,
    shadow: shadow,
    src: src,
    srcdoc: srcdoc,
    sandbox: sandbox,
    alt: alt,
    href: href,
    nowrap: nowrap,
    whiteSpace: whiteSpace,
    maxLines: maxLines,
    ellipsis: ellipsis,
    letterSpacing: letterSpacing,
    wordSpacing: wordSpacing,
    italic: italic,
    underline: underline,
    strike: strike,
    inputType: inputType,
    value: value,
    placeholder: placeholder,
    checked: checked,
    disabled: disabled,
    buttonType: buttonType,
    options: options,
    viewBox: viewBox,
    svgShapes: svgShapes,
    tf: tf,
    sticky: sticky,
    stickyTop: stickyTop,
    stickyBottom: stickyBottom,
    animation: animation,
    canvasCommands: canvasCommands,
    filter: filter,
    clipPath: clipPath,
    maskImage: maskImage,
    transition: transition,
    direction: direction,
    unicodeBidi: unicodeBidi,
    fontFamily: fontFamily,
    bgImage: bgImage,
    bgSize: bgSize,
    bgPosition: bgPosition,
    bgRepeat: bgRepeat,
    blendMode: blendMode,
    bgBlendMode: bgBlendMode,
    radiusCorners: radiusCorners,
    stackingContext: stackingContext,
    clip: clip,
    clipCorners: clipCorners,
    overflowX: overflowX,
    overflowY: overflowY,
    scrollContainer: scrollContainer,
    scrollX: scrollX,
    scrollY: scrollY,
    stickyLeft: stickyLeft,
    stickyRight: stickyRight,
    stickyTopSet: stickyTopSet,
    stickyBottomSet: stickyBottomSet,
    stickyCB: stickyCB,
    stickyScroll: stickyScroll,
    stickyOwner: stickyOwner,
    ariaRole: ariaRole,
    ariaLabel: ariaLabel,
    ariaHidden: ariaHidden,
    role: role,
    ariaLive: ariaLive,
    ariaLevel: ariaLevel,
  );
}

// ---------------------------------------------------------------------------
// Library loading + libc helpers
// ---------------------------------------------------------------------------

DynamicLibrary? _cachedLibrary;

DynamicLibrary engineLibrary() {
  final cached = _cachedLibrary;
  if (cached != null) return cached;
  final envPath = Platform.environment['WEBENGINE_LIB'];
  final candidates = <String>[
    if (envPath != null && envPath.isNotEmpty) envPath,
    if (Platform.isLinux) 'libwebengine.so',
    if (Platform.isAndroid) 'libwebengine.so',
    if (Platform.isMacOS) 'libwebengine.dylib',
    if (Platform.isWindows) 'webengine.dll',
    '/root/rust_browser/engine/target/release/libwebengine.so',
    '/root/rust_browser/engine/target/debug/libwebengine.so',
    'engine/target/release/webengine.dll',
    'engine/target/release/libwebengine.so',
  ];
  final errors = <String>[];
  for (final candidate in candidates) {
    try {
      final lib = DynamicLibrary.open(candidate);
      _cachedLibrary = lib;
      return lib;
    } catch (e) {
      errors.add('$candidate: $e');
    }
  }
  throw StateError('Could not load the Rust engine library.\n${errors.join('\n')}');
}

DynamicLibrary _openLibc() {
  if (Platform.isLinux) return DynamicLibrary.open('libc.so.6');
  if (Platform.isAndroid) {
    for (final name in ['libc.so', 'libc.so.6']) {
      try {
        return DynamicLibrary.open(name);
      } catch (_) {}
    }
    return DynamicLibrary.process();
  }
  if (Platform.isWindows) {
    for (final name in ['ucrtbase.dll', 'msvcrt.dll']) {
      try {
        return DynamicLibrary.open(name);
      } catch (_) {}
    }
    return DynamicLibrary.process();
  }
  return DynamicLibrary.process();
}

final DynamicLibrary _libc = _openLibc();

typedef _MallocC = Pointer<Uint8> Function(Int64);
typedef _MallocD = Pointer<Uint8> Function(int);
typedef _FreeC = Void Function(Pointer<Uint8>);
typedef _FreeD = void Function(Pointer<Uint8>);

final _MallocD _malloc = _libc.lookupFunction<_MallocC, _MallocD>('malloc');
final _FreeD _free = _libc.lookupFunction<_FreeC, _FreeD>('free');

String _readCString(Pointer<Uint8> ptr) {
  if (ptr == nullptr) return '';
  final bytes = <int>[];
  var i = 0;
  while (true) {
    final b = ptr[i];
    if (b == 0) break;
    bytes.add(b);
    i++;
  }
  return utf8.decode(bytes, allowMalformed: true);
}

T _withCString<T>(String value, T Function(Pointer<Uint8>) body) {
  final bytes = utf8.encode(value);
  final buf = _malloc(bytes.length + 1);
  final view = buf.asTypedList(bytes.length + 1);
  view.setAll(0, bytes);
  view[bytes.length] = 0;
  try {
    return body(buf);
  } finally {
    _free(buf);
  }
}

T _withByteBuffer<T>(String value, T Function(Pointer<Uint8>, int) body) {
  final bytes = utf8.encode(value);
  final buf = _malloc(bytes.isEmpty ? 1 : bytes.length);
  if (bytes.isNotEmpty) {
    buf.asTypedList(bytes.length).setAll(0, bytes);
  }
  try {
    return body(buf, bytes.length);
  } finally {
    _free(buf);
  }
}

_JsonFromHandleD? _lookupJsonFromHandle(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsonFromHandleC, _JsonFromHandleD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsWsEventD? _lookupWsEvent(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsWsEventC, _JsWsEventD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsWsIdD? _lookupWsId(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsWsIdC, _JsWsIdD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsSseEventD? _lookupSseEvent(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsSseEventC, _JsSseEventD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsSseEventBytesD? _lookupSseEventBytes(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsSseEventBytesC, _JsSseEventBytesD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsWorkerMessageD? _lookupWorkerMessage(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsWorkerMessageC, _JsWorkerMessageD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsWorkerMessageBytesD? _lookupWorkerMessageBytes(
    DynamicLibrary lib, String symbol) {
  try {
    return lib
        .lookupFunction<_JsWorkerMessageBytesC, _JsWorkerMessageBytesD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsWorkerScriptD? _lookupWorkerScript(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsWorkerScriptC, _JsWorkerScriptD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsResolveDynamicAssetD? _lookupResolveDynamicAsset(
    DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsResolveDynamicAssetC,
        _JsResolveDynamicAssetD>(symbol);
  } catch (_) {
    return null;
  }
}

_BytesOpD? _lookupBytesOp(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_BytesOpC, _BytesOpD>(symbol);
  } catch (_) {
    return null;
  }
}

_VoidHandleD? _lookupVoidHandle(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_VoidHandleC, _VoidHandleD>(symbol);
  } catch (_) {
    return null;
  }
}

_SwInterceptD? _lookupSwIntercept(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_SwInterceptC, _SwInterceptD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsMseEventD? _lookupMseEvent(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsMseEventC, _JsMseEventD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsMseEventBytesD? _lookupMseEventBytes(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsMseEventBytesC, _JsMseEventBytesD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsMseStateD? _lookupMseState(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsMseStateC, _JsMseStateD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsEmeLicenseD? _lookupEmeLicense(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsEmeLicenseC, _JsEmeLicenseD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsEmeErrorD? _lookupEmeError(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsEmeErrorC, _JsEmeErrorD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsEmeKeyStatusD? _lookupEmeKeyStatus(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsEmeKeyStatusC, _JsEmeKeyStatusD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsEmeMessageD? _lookupEmeMessage(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsEmeMessageC, _JsEmeMessageD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsEmeKeystoreChangeD? _lookupEmeKeystoreChange(
    DynamicLibrary lib, String symbol) {
  try {
    return lib
        .lookupFunction<_JsEmeKeystoreChangeC, _JsEmeKeystoreChangeD>(symbol);
  } catch (_) {
    return null;
  }
}

_JsEmeEncryptedD? _lookupEmeEncrypted(DynamicLibrary lib, String symbol) {
  try {
    return lib.lookupFunction<_JsEmeEncryptedC, _JsEmeEncryptedD>(symbol);
  } catch (_) {
    return null;
  }
}

String _bytesToHexString(List<int> bytes) {
  const digits = '0123456789abcdef';
  final out = StringBuffer();
  for (final b in bytes) {
    final v = b & 0xff;
    out.write(digits[v >> 4]);
    out.write(digits[v & 0x0f]);
  }
  return out.toString();
}

String _normalizeEmeHex(Object value) {
  if (value is String) {
    var s = value.trim();
    if (s.startsWith('0x') || s.startsWith('0X')) s = s.substring(2);
    return s.replaceAll(RegExp(r'\s+'), '').toLowerCase();
  }
  if (value is Uint8List) return _bytesToHexString(value);
  if (value is List<int>) return _bytesToHexString(value);
  if (value is List) {
    return _bytesToHexString(
        value.map((e) => e is num ? e.toInt() : int.tryParse('$e') ?? 0).toList(growable: false));
  }
  return value.toString();
}

// ---------------------------------------------------------------------------
// Engine handle
// ---------------------------------------------------------------------------

typedef _EngineNewC = Pointer<Void> Function();
typedef _EngineNewD = Pointer<Void> Function();
typedef _VoidHandleC = Void Function(Pointer<Void>);
typedef _VoidHandleD = void Function(Pointer<Void>);
typedef _SetViewportC = Void Function(Pointer<Void>, Float, Float);
typedef _SetViewportD = void Function(Pointer<Void>, double, double);
typedef _LoadHtmlC = Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint64);
typedef _LoadHtmlD = int Function(Pointer<Void>, Pointer<Uint8>, int);
typedef _AddStylesheetC = Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint64);
typedef _AddStylesheetD = int Function(Pointer<Void>, Pointer<Uint8>, int);
typedef _AddModuleC = Void Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Uint64);
typedef _AddModuleD = void Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, int);
typedef _ClearModulesC = Void Function(Pointer<Void>);
typedef _ClearModulesD = void Function(Pointer<Void>);
typedef _JsonFromHandleC = Pointer<Uint8> Function(Pointer<Void>);
typedef _JsonFromHandleD = Pointer<Uint8> Function(Pointer<Void>);
typedef _StringFreeC = Void Function(Pointer<Uint8>);
typedef _StringFreeD = void Function(Pointer<Uint8>);
typedef _SceneBinaryC = Pointer<Uint8> Function(Pointer<Void>, Pointer<Uint64>);
typedef _SceneBinaryD = Pointer<Uint8> Function(Pointer<Void>, Pointer<Uint64>);
typedef _SceneBinaryFreeC = Void Function(Pointer<Uint8>, Uint64);
typedef _SceneBinaryFreeD = void Function(Pointer<Uint8>, int);
typedef _AddRuleC = Void Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _AddRuleD = void Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _ShouldBlockC = Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>);
typedef _ShouldBlockD = int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>);
typedef _AddScriptC = Void Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>, Uint64);
typedef _AddScriptD = void Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>, int);
typedef _ScriptsJsonC = Pointer<Uint8> Function(Pointer<Void>, Pointer<Uint8>);
typedef _ScriptsJsonD = Pointer<Uint8> Function(Pointer<Void>, Pointer<Uint8>);
typedef _SetUrlC = Void Function(Pointer<Void>, Pointer<Uint8>);
typedef _SetUrlD = void Function(Pointer<Void>, Pointer<Uint8>);
typedef _JsEvalC = Pointer<Uint8> Function(Pointer<Void>, Pointer<Uint8>, Uint64);
typedef _JsEvalD = Pointer<Uint8> Function(Pointer<Void>, Pointer<Uint8>, int);
typedef _JsClickC = Int32 Function(Pointer<Void>, Uint32);
typedef _JsClickD = int Function(Pointer<Void>, int);
typedef _JsSetValueC = Int32 Function(Pointer<Void>, Uint32, Pointer<Uint8>);
typedef _JsSetValueD = int Function(Pointer<Void>, int, Pointer<Uint8>);
typedef _JsSubmitFormC = Int32 Function(Pointer<Void>, Uint32);
typedef _JsSubmitFormD = int Function(Pointer<Void>, int);
typedef _JsDrainSubmissionsC = Pointer<Uint8> Function(Pointer<Void>);
typedef _JsDrainSubmissionsD = Pointer<Uint8> Function(Pointer<Void>);
typedef _AddCookieC = Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>);
typedef _AddCookieD = int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>);
typedef _CookieHeaderC = Pointer<Uint8> Function(Pointer<Void>, Pointer<Uint8>);
typedef _CookieHeaderD = Pointer<Uint8> Function(Pointer<Void>, Pointer<Uint8>);
typedef _CookieHeaderCtxC = Pointer<Uint8> Function(
    Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Int32);
typedef _CookieHeaderCtxD = Pointer<Uint8> Function(
    Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, int);
typedef _CookieHeaderPartitionedC = Pointer<Uint8> Function(
    Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Int32, Pointer<Uint8>);
typedef _CookieHeaderPartitionedD = Pointer<Uint8> Function(
    Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, int, Pointer<Uint8>);
typedef _LoadCookieLineC = Int32 Function(Pointer<Void>, Pointer<Uint8>);
typedef _LoadCookieLineD = int Function(Pointer<Void>, Pointer<Uint8>);
typedef _ClearCookiesC = Void Function(Pointer<Void>);
typedef _ClearCookiesD = void Function(Pointer<Void>);
typedef _StorageJsonC = Pointer<Uint8> Function(Pointer<Void>);
typedef _StorageJsonD = Pointer<Uint8> Function(Pointer<Void>);
typedef _StorageKeyOpC = Int32 Function(Pointer<Void>, Pointer<Uint8>);
typedef _StorageKeyOpD = int Function(Pointer<Void>, Pointer<Uint8>);
typedef _StorageClearC = Void Function(Pointer<Void>);
typedef _StorageClearD = void Function(Pointer<Void>);
typedef _JsDrainRequestsC = Pointer<Uint8> Function(Pointer<Void>);
typedef _JsDrainRequestsD = Pointer<Uint8> Function(Pointer<Void>);
typedef _JsResolveRequestC = Int32 Function(
    Pointer<Void>, Uint32, Int32, Pointer<Uint8>, Uint64, Pointer<Uint8>);
typedef _JsResolveRequestD = int Function(
    Pointer<Void>, int, int, Pointer<Uint8>, int, Pointer<Uint8>);
typedef _JsResolveDynamicAssetC = Int32 Function(Pointer<Void>, Uint64, Int32,
    Pointer<Uint8>, Pointer<Uint8>, Uint64, Pointer<Uint8>);
typedef _JsResolveDynamicAssetD = int Function(Pointer<Void>, int, int,
    Pointer<Uint8>, Pointer<Uint8>, int, Pointer<Uint8>);
typedef _JsNextTimerMsC = Double Function(Pointer<Void>);
typedef _JsNextTimerMsD = double Function(Pointer<Void>);
typedef _JsRunTimersC = Int32 Function(Pointer<Void>);
typedef _JsRunTimersD = int Function(Pointer<Void>);
typedef _JsWsEventC = Int32 Function(
    Pointer<Void>, Uint32, Pointer<Uint8>, Pointer<Uint8>, Uint64);
typedef _JsWsEventD = int Function(
    Pointer<Void>, int, Pointer<Uint8>, Pointer<Uint8>, int);
typedef _JsWsIdC = Int32 Function(Pointer<Void>, Uint32);
typedef _JsWsIdD = int Function(Pointer<Void>, int);
typedef _JsSseEventC = Int32 Function(
    Pointer<Void>, Uint32, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _JsSseEventD = int Function(
    Pointer<Void>, int, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _JsSseEventBytesC = Int32 Function(
    Pointer<Void>, Uint32, Pointer<Uint8>, Pointer<Uint8>, Uint64, Pointer<Uint8>);
typedef _JsSseEventBytesD = int Function(
    Pointer<Void>, int, Pointer<Uint8>, Pointer<Uint8>, int, Pointer<Uint8>);
typedef _JsWorkerMessageC = Int32 Function(
    Pointer<Void>, Uint32, Pointer<Uint8>);
typedef _JsWorkerMessageD = int Function(Pointer<Void>, int, Pointer<Uint8>);
typedef _JsWorkerMessageBytesC = Int32 Function(
    Pointer<Void>, Uint32, Pointer<Uint8>, Uint64);
typedef _JsWorkerMessageBytesD = int Function(
    Pointer<Void>, int, Pointer<Uint8>, int);
typedef _JsWorkerScriptC = Int32 Function(
    Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Uint64);
typedef _JsWorkerScriptD = int Function(
    Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, int);
typedef _BytesOpC = Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint64);
typedef _BytesOpD = int Function(Pointer<Void>, Pointer<Uint8>, int);
typedef _SwInterceptC = Pointer<Uint8> Function(
    Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _SwInterceptD = Pointer<Uint8> Function(
    Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);

// MSE / EME host queue bindings.
typedef _JsMseEventC = Int32 Function(
    Pointer<Void>, Uint32, Uint32, Pointer<Uint8>, Pointer<Uint8>);
typedef _JsMseEventD = int Function(
    Pointer<Void>, int, int, Pointer<Uint8>, Pointer<Uint8>);
typedef _JsMseEventBytesC = Int32 Function(Pointer<Void>, Uint32, Uint32,
    Pointer<Uint8>, Pointer<Uint8>, Uint64);
typedef _JsMseEventBytesD = int Function(
    Pointer<Void>, int, int, Pointer<Uint8>, Pointer<Uint8>, int);
typedef _JsMseStateC = Pointer<Uint8> Function(Pointer<Void>, Uint32);
typedef _JsMseStateD = Pointer<Uint8> Function(Pointer<Void>, int);
typedef _JsEmeLicenseC = Int32 Function(
    Pointer<Void>, Uint32, Pointer<Uint8>);
typedef _JsEmeLicenseD = int Function(Pointer<Void>, int, Pointer<Uint8>);
typedef _JsEmeErrorC = Int32 Function(Pointer<Void>, Uint32, Pointer<Uint8>);
typedef _JsEmeErrorD = int Function(Pointer<Void>, int, Pointer<Uint8>);
typedef _JsEmeKeyStatusC = Int32 Function(Pointer<Void>, Pointer<Uint8>,
    Pointer<Uint8>, Pointer<Uint8>);
typedef _JsEmeKeyStatusD = int Function(
    Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _JsEmeMessageC = Int32 Function(Pointer<Void>, Pointer<Uint8>,
    Pointer<Uint8>, Pointer<Uint8>);
typedef _JsEmeMessageD = int Function(
    Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _JsEmeKeystoreChangeC = Int32 Function(Pointer<Void>, Pointer<Uint8>);
typedef _JsEmeKeystoreChangeD = int Function(Pointer<Void>, Pointer<Uint8>);
typedef _JsEmeEncryptedC = Int32 Function(
    Pointer<Void>, Uint32, Pointer<Uint8>, Pointer<Uint8>);
typedef _JsEmeEncryptedD = int Function(
    Pointer<Void>, int, Pointer<Uint8>, Pointer<Uint8>);

/// Parsed result of `engine_js_sw_intercept`.
///
/// Mirrors the Rust decision JSON:
/// `{"intercepted":true,"response":{"status","statusText","url","headers",
/// "body","bodyBase64"?}}` or `{"intercepted":false}`. Unknown or unsupported
/// engine libraries yield `null` from [BrowserEngine.swIntercept].
class SwInterceptResult {
  final bool intercepted;
  final int status;
  final String statusText;
  final String url;
  final Map<String, String> headers;
  final String body;
  final String? bodyBase64;
  final Uint8List bodyBytes;
  final bool pending;
  final String? error;
  final Map<String, dynamic> raw;

  const SwInterceptResult({
    required this.intercepted,
    required this.status,
    required this.statusText,
    required this.url,
    required this.headers,
    required this.body,
    required this.bodyBytes,
    this.bodyBase64,
    this.pending = false,
    this.error,
    this.raw = const {},
  });

  bool get hasBodyBase64 => bodyBase64 != null && bodyBase64!.isNotEmpty;
  String get bodyText => body;
  Map<String, dynamic> toJson() => raw;

  /// Nested response map when present (or the decision map itself).
  Map<String, dynamic> get response {
    final nested = raw['response'];
    if (nested is Map) return Map<String, dynamic>.from(nested);
    return raw;
  }

  factory SwInterceptResult.fromJson(Map<String, dynamic> json) {
    final responseRaw = json['response'];
    final response = responseRaw is Map
        ? Map<String, dynamic>.from(responseRaw)
        : json.containsKey('status')
            ? json
            : const <String, dynamic>{};
    final headers = <String, String>{};
    final rawHeaders = response['headers'];
    if (rawHeaders is Map) {
      rawHeaders.forEach((key, value) {
        if (value == null) return;
        headers[key.toString().toLowerCase()] = value.toString();
      });
    } else if (rawHeaders is List) {
      for (final item in rawHeaders) {
        if (item is Map) {
          final name = item['name'] ?? item['key'];
          final value = item['value'];
          if (name != null && value != null) {
            headers[name.toString().toLowerCase()] = value.toString();
          }
        } else if (item is String) {
          final idx = item.indexOf(':');
          if (idx > 0) {
            headers[item.substring(0, idx).trim().toLowerCase()] =
                item.substring(idx + 1).trim();
          }
        }
      }
    }
    final bodyText = response['body'];
    final body = bodyText == null ? '' : bodyText.toString();
    String? bodyBase64;
    final b64 = response['bodyBase64'] ?? response['body_base64'];
    if (b64 is String && b64.trim().isNotEmpty) {
      bodyBase64 = b64.trim();
    }
    Uint8List bytes;
    if (bodyBase64 != null) {
      try {
        bytes = Uint8List.fromList(base64Decode(bodyBase64));
      } catch (_) {
        bytes = Uint8List.fromList(utf8.encode(body));
      }
    } else {
      bytes = Uint8List.fromList(utf8.encode(body));
    }
    final statusRaw = response['status'];
    final status = statusRaw is num
        ? statusRaw.toInt()
        : int.tryParse('${statusRaw ?? ''}') ?? 200;
    final interceptedRaw = json['intercepted'];
    final intercepted = interceptedRaw is bool
        ? interceptedRaw
        : interceptedRaw != null
            ? interceptedRaw.toString() == 'true'
            : response.isNotEmpty;
    return SwInterceptResult(
      intercepted: intercepted,
      status: status,
      statusText: (response['statusText'] ?? response['status_text'] ?? '')
          .toString(),
      url: (response['url'] ?? json['url'] ?? '').toString(),
      headers: headers,
      body: body,
      bodyBase64: bodyBase64,
      bodyBytes: bytes,
      pending: json['pending'] == true,
      error: json['error']?.toString(),
      raw: Map<String, dynamic>.from(json),
    );
  }
}

/// The subset of engine JS host capabilities required by the shell's
/// realtime networking bridge (WebSocket, EventSource/SSE and Web Workers).
///
/// [BrowserEngine] implements this interface directly; tests can implement
/// it with a fake to exercise [RealtimeBridge] without loading the native
/// library.
/// Optional MSE/EME host-queue surface implemented by [BrowserEngine].
///
/// Rust queues page-side MediaSource/EME operations; the shell drains them and
/// feeds the native MSE backend / external key pipeline, then pushes host
/// events (license bytes, key statuses, MSE updateend, etc.) back into JS.
abstract class EmeMseEngine {
  bool get supportsEmeMseApis;

  String jsDrainMseRequests();
  String jsTakeMseChunks();
  int jsMseEvent(int mediaSourceId, int sourceBufferId, String kind,
      {String detail = ''});
  String jsMseState(int mediaSourceId);

  String jsDrainEmeRequests();
  int jsEmeLicense(int id, Object license);
  int jsEmeError(int id, String message);
  int jsEmeKeyStatus(String sessionId, Object keyIdHex, String status);
  int jsEmeMessage(String sessionId, String messageType, Object message);
  int jsEmeKeystorechange(String sessionId);
  int jsEmeEncrypted(int domId, String initDataType, Object initData);
}

abstract class RealtimeEngine {
  bool get supportsRealtimeApis;

  String jsDrainWsRequests();
  void jsWsEvent(int id, String kind, {String data = ''});
  String jsTakeWsSends();

  /// JSON array of remaining host WebSocket actions (typically `close`
  /// actions queued by page `ws.close()`): `[{id, kind, data, code}]`.
  String jsDrainWsOutgoing();

  void jsWsClose(int id);
  int jsWsState(int id);

  String jsDrainSseRequests();
  void jsSseEvent(int id, String event, {String data = '', String lastEventId = ''});
  String jsTakeSseCloses();

  String jsDrainWorkerRequests();
  String jsTakeWorkerPosts();
  void jsWorkerMessage(int workerId, String data);
  String jsTakeWorkerCloses();
  void jsWorkerScript(String url, String source);

  String cookieHeader(String url);
  bool shouldBlock(String url, String kind);
}

class BrowserEngine implements RealtimeEngine, EmeMseEngine {
  final DynamicLibrary _lib;
  late final _EngineNewD _new;
  late final _VoidHandleD _freeEngine;
  late final _SetViewportD _setViewport;
  late final _LoadHtmlD _loadHtml;
  late final _AddStylesheetD _addStylesheet;
  late final _VoidHandleD _clearStylesheets;
  late final _AddModuleD _addModule;
  late final _ClearModulesD _clearModules;
  late final _JsonFromHandleD _sceneJson;
  late final _StringFreeD _stringFree;
  _SceneBinaryD? _sceneBinaryFn;
  _SceneBinaryFreeD? _sceneBinaryFreeFn;
  late final _AddRuleD _addRule;
  late final _VoidHandleD _clearExtensions;
  late final _ShouldBlockD _shouldBlock;
  late final _AddScriptD _addScript;
  late final _ScriptsJsonD _scriptsJson;
  late final _JsonFromHandleD _rulesJson;
  late final _SetUrlD _setUrl;
  late final _JsonFromHandleD _jsLogs;
  late final _JsonFromHandleD _jsLastError;
  late final _JsonFromHandleD _jsAlerts;
  late final _JsonFromHandleD _jsDrainNavigations;
  late final _JsEvalD _jsEval;
  late final _JsClickD _jsClick;
  late final _JsSetValueD _jsSetValue;
  late final _JsSubmitFormD _jsSubmitForm;
  late final _JsDrainSubmissionsD _jsDrainSubmissions;
  late final _AddCookieD _addCookie;
  late final _CookieHeaderD _cookieHeader;
  _CookieHeaderCtxD? _cookieHeaderCtxFn;
  _CookieHeaderPartitionedD? _cookieHeaderPartitionedFn;
  _JsonFromHandleD? _cookieDetailsJsonFn;
  late final _JsonFromHandleD _cookieLines;
  late final _LoadCookieLineD _loadCookieLine;
  late final _ClearCookiesD _clearCookies;
  late final _StorageJsonD _storageJson;
  late final _StorageKeyOpD _storageRemove;
  late final _StorageClearD _storageClear;
  late final _StorageKeyOpD _removeCookie;
  late final _JsDrainRequestsD _jsDrainRequests;
  late final _JsResolveRequestD _jsResolveRequest;
  _BytesOpD? _applyScrollOffsetsFn;
  _JsonFromHandleD? _jsDrainScrollRequestsFn;
  _JsonFromHandleD? _jsDrainDynamicAssetsFn;
  _JsResolveDynamicAssetD? _jsResolveDynamicAssetFn;
  late final _JsNextTimerMsD _jsNextTimerMs;
  late final _JsRunTimersD _jsRunTimers;
  _JsonFromHandleD? _jsDrainWsRequestsFn;
  _JsWsEventD? _jsWsEventFn;
  _JsonFromHandleD? _jsTakeWsSendsFn;
  _JsonFromHandleD? _jsDrainWsOutgoingFn;
  _JsWsIdD? _jsWsCloseFn;
  _JsWsIdD? _jsWsStateFn;
  _JsonFromHandleD? _jsDrainSseRequestsFn;
  _JsSseEventD? _jsSseEventFn;
  _JsSseEventBytesD? _jsSseEventBytesFn;
  _JsonFromHandleD? _jsTakeSseClosesFn;
  _JsonFromHandleD? _jsDrainWorkerRequestsFn;
  _JsonFromHandleD? _jsTakeWorkerPostsFn;
  _JsWorkerMessageD? _jsWorkerMessageFn;
  _JsWorkerMessageBytesD? _jsWorkerMessageBytesFn;
  _JsonFromHandleD? _jsTakeWorkerClosesFn;
  _JsWorkerScriptD? _jsWorkerScriptFn;
  _JsonFromHandleD? _webStorageJsonFn;
  _BytesOpD? _loadWebStorageFn;
  _BytesOpD? _setImportMapFn;
  _VoidHandleD? _clearImportMapFn;
  _JsWorkerScriptD? _swScriptFn;
  _SwInterceptD? _swInterceptFn;
  _JsonFromHandleD? _jsDrainMseRequestsFn;
  _JsonFromHandleD? _jsTakeMseChunksFn;
  _JsMseEventD? _jsMseEventFn;
  _JsMseEventBytesD? _jsMseEventBytesFn;
  _JsMseStateD? _jsMseStateFn;
  _JsonFromHandleD? _jsDrainEmeRequestsFn;
  _JsEmeLicenseD? _jsEmeLicenseFn;
  _JsEmeErrorD? _jsEmeErrorFn;
  _JsEmeKeyStatusD? _jsEmeKeyStatusFn;
  _JsEmeMessageD? _jsEmeMessageFn;
  _JsEmeKeystoreChangeD? _jsEmeKeystoreChangeFn;
  _JsEmeEncryptedD? _jsEmeEncryptedFn;
  late final bool _supportsRealtimeApis;
  Pointer<Void> _handle = nullptr;
  String _currentUrl = '';

  /// Last URL passed to [setUrl] (empty when none was supplied).
  String get currentUrl => _currentUrl;

  /// When true (default), [currentScene] and [loadHtml] decode the compact
  /// binary scene payload. Set to false to force the JSON path, e.g. for
  /// debugging or tooling that expects JSON. [sceneJson] always uses JSON.
  bool useBinaryScene = true;

  /// Whether the loaded engine library exports the binary scene symbols
  /// (`engine_scene_binary` and `engine_scene_binary_free`).
  bool get supportsBinaryScene =>
      _sceneBinaryFn != null && _sceneBinaryFreeFn != null;

  /// Whether the loaded engine library exports the dynamic script/stylesheet
  /// queue symbols (`engine_js_drain_dynamic_assets` and
  /// `engine_js_resolve_dynamic_asset`).
  bool get supportsDynamicAssets =>
      _jsDrainDynamicAssetsFn != null && _jsResolveDynamicAssetFn != null;

  /// Whether the loaded engine library exports shell scroll synchronization
  /// symbols (`engine_apply_scroll_offsets` and
  /// `engine_js_drain_scroll_requests`).
  bool get supportsScrollSync =>
      _applyScrollOffsetsFn != null && _jsDrainScrollRequestsFn != null;

  @override
  bool get supportsRealtimeApis => _supportsRealtimeApis;

  /// Whether the loaded engine library exports web-storage snapshot symbols.
  bool get supportsWebStorage =>
      _webStorageJsonFn != null && _loadWebStorageFn != null;

  /// Whether the loaded engine library exports import-map symbols.
  bool get supportsImportMap =>
      _setImportMapFn != null && _clearImportMapFn != null;

  /// Whether the loaded engine library exports Service Worker FFI symbols.
  bool get supportsServiceWorker =>
      _swScriptFn != null && _swInterceptFn != null;

  /// Whether the loaded engine library exports the JS MSE/EME queue symbols.
  @override
  bool get supportsEmeMseApis =>
      _jsDrainMseRequestsFn != null &&
      _jsTakeMseChunksFn != null &&
      _jsMseEventFn != null &&
      _jsMseStateFn != null &&
      _jsDrainEmeRequestsFn != null &&
      _jsEmeLicenseFn != null &&
      _jsEmeErrorFn != null &&
      _jsEmeKeyStatusFn != null &&
      _jsEmeMessageFn != null &&
      _jsEmeKeystoreChangeFn != null &&
      _jsEmeEncryptedFn != null;

  BrowserEngine._(this._lib) {
    _new = _lib.lookupFunction<_EngineNewC, _EngineNewD>('engine_new');
    _freeEngine = _lib.lookupFunction<_VoidHandleC, _VoidHandleD>('engine_free');
    _setViewport = _lib.lookupFunction<_SetViewportC, _SetViewportD>('engine_set_viewport');
    _loadHtml = _lib.lookupFunction<_LoadHtmlC, _LoadHtmlD>('engine_load_html');
    _addStylesheet = _lib.lookupFunction<_AddStylesheetC, _AddStylesheetD>('engine_add_stylesheet');
    _clearStylesheets =
        _lib.lookupFunction<_VoidHandleC, _VoidHandleD>('engine_clear_stylesheets');
    _addModule = _lib.lookupFunction<_AddModuleC, _AddModuleD>('engine_add_module');
    _clearModules =
        _lib.lookupFunction<_ClearModulesC, _ClearModulesD>('engine_clear_modules');
    _sceneJson = _lib.lookupFunction<_JsonFromHandleC, _JsonFromHandleD>('engine_scene_json');
    _stringFree = _lib.lookupFunction<_StringFreeC, _StringFreeD>('engine_string_free');
    try {
      _sceneBinaryFn =
          _lib.lookupFunction<_SceneBinaryC, _SceneBinaryD>('engine_scene_binary');
    } catch (_) {
      _sceneBinaryFn = null;
    }
    try {
      _sceneBinaryFreeFn = _lib
          .lookupFunction<_SceneBinaryFreeC, _SceneBinaryFreeD>('engine_scene_binary_free');
    } catch (_) {
      _sceneBinaryFreeFn = null;
    }
    _addRule = _lib.lookupFunction<_AddRuleC, _AddRuleD>('engine_add_rule');
    _clearExtensions =
        _lib.lookupFunction<_VoidHandleC, _VoidHandleD>('engine_clear_extensions');
    _shouldBlock = _lib.lookupFunction<_ShouldBlockC, _ShouldBlockD>('engine_should_block');
    _addScript = _lib.lookupFunction<_AddScriptC, _AddScriptD>('engine_add_script');
    _scriptsJson = _lib.lookupFunction<_ScriptsJsonC, _ScriptsJsonD>('engine_scripts_json');
    _rulesJson = _lib.lookupFunction<_JsonFromHandleC, _JsonFromHandleD>('engine_rules_json');
    _setUrl = _lib.lookupFunction<_SetUrlC, _SetUrlD>('engine_set_url');
    _jsLogs = _lib.lookupFunction<_JsonFromHandleC, _JsonFromHandleD>('engine_js_logs');
    _jsLastError = _lib.lookupFunction<_JsonFromHandleC, _JsonFromHandleD>('engine_js_last_error');
    _jsAlerts = _lib.lookupFunction<_JsonFromHandleC, _JsonFromHandleD>('engine_js_alerts_json');
    _jsDrainNavigations =
        _lib.lookupFunction<_JsonFromHandleC, _JsonFromHandleD>('engine_js_drain_navigations');
    _jsEval = _lib.lookupFunction<_JsEvalC, _JsEvalD>('engine_js_eval');
    _jsClick = _lib.lookupFunction<_JsClickC, _JsClickD>('engine_js_click');
    _jsSetValue = _lib.lookupFunction<_JsSetValueC, _JsSetValueD>('engine_js_set_value');
    _jsSubmitForm = _lib.lookupFunction<_JsSubmitFormC, _JsSubmitFormD>('engine_js_submit_form');
    _jsDrainSubmissions = _lib
        .lookupFunction<_JsDrainSubmissionsC, _JsDrainSubmissionsD>('engine_js_drain_submissions');
    _addCookie = _lib.lookupFunction<_AddCookieC, _AddCookieD>('engine_add_cookie');
    _cookieHeader = _lib.lookupFunction<_CookieHeaderC, _CookieHeaderD>('engine_cookie_header');
    try {
      _cookieHeaderCtxFn = _lib
          .lookupFunction<_CookieHeaderCtxC, _CookieHeaderCtxD>('engine_cookie_header_ctx');
    } catch (_) {
      _cookieHeaderCtxFn = null;
    }
    try {
      _cookieHeaderPartitionedFn = _lib.lookupFunction<_CookieHeaderPartitionedC,
          _CookieHeaderPartitionedD>('engine_cookie_header_partitioned');
    } catch (_) {
      _cookieHeaderPartitionedFn = null;
    }
    try {
      _cookieDetailsJsonFn =
          _lib.lookupFunction<_JsonFromHandleC, _JsonFromHandleD>('engine_cookie_details_json');
    } catch (_) {
      _cookieDetailsJsonFn = null;
    }
    _cookieLines = _lib.lookupFunction<_JsonFromHandleC, _JsonFromHandleD>('engine_cookie_lines');
    _loadCookieLine =
        _lib.lookupFunction<_LoadCookieLineC, _LoadCookieLineD>('engine_load_cookie_line');
    _clearCookies = _lib.lookupFunction<_ClearCookiesC, _ClearCookiesD>('engine_clear_cookies');
    _storageJson = _lib.lookupFunction<_StorageJsonC, _StorageJsonD>('engine_storage_json');
    _storageRemove = _lib.lookupFunction<_StorageKeyOpC, _StorageKeyOpD>('engine_storage_remove');
    _storageClear = _lib.lookupFunction<_StorageClearC, _StorageClearD>('engine_storage_clear');
    _removeCookie = _lib.lookupFunction<_StorageKeyOpC, _StorageKeyOpD>('engine_remove_cookie');
    _jsDrainRequests =
        _lib.lookupFunction<_JsDrainRequestsC, _JsDrainRequestsD>('engine_js_drain_requests');
    _jsResolveRequest =
        _lib.lookupFunction<_JsResolveRequestC, _JsResolveRequestD>('engine_js_resolve_request');
    _applyScrollOffsetsFn = _lookupBytesOp(_lib, 'engine_apply_scroll_offsets');
    _jsDrainScrollRequestsFn =
        _lookupJsonFromHandle(_lib, 'engine_js_drain_scroll_requests');
    _jsDrainDynamicAssetsFn =
        _lookupJsonFromHandle(_lib, 'engine_js_drain_dynamic_assets');
    _jsResolveDynamicAssetFn =
        _lookupResolveDynamicAsset(_lib, 'engine_js_resolve_dynamic_asset');
    _jsNextTimerMs =
        _lib.lookupFunction<_JsNextTimerMsC, _JsNextTimerMsD>('engine_js_next_timer_ms');
    _jsRunTimers = _lib.lookupFunction<_JsRunTimersC, _JsRunTimersD>('engine_js_run_timers');
    _jsDrainWsRequestsFn =
        _lookupJsonFromHandle(_lib, 'engine_js_drain_ws_requests');
    _jsWsEventFn = _lookupWsEvent(_lib, 'engine_js_ws_event');
    _jsTakeWsSendsFn = _lookupJsonFromHandle(_lib, 'engine_js_take_ws_sends');
    _jsDrainWsOutgoingFn =
        _lookupJsonFromHandle(_lib, 'engine_js_drain_ws_outgoing');
    _jsWsCloseFn = _lookupWsId(_lib, 'engine_js_ws_close');
    _jsWsStateFn = _lookupWsId(_lib, 'engine_js_ws_state');
    _jsDrainSseRequestsFn =
        _lookupJsonFromHandle(_lib, 'engine_js_drain_sse_requests');
    _jsSseEventFn = _lookupSseEvent(_lib, 'engine_js_sse_event');
    _jsSseEventBytesFn = _lookupSseEventBytes(_lib, 'engine_js_sse_event_bytes');
    _jsTakeSseClosesFn =
        _lookupJsonFromHandle(_lib, 'engine_js_take_sse_closes');
    _jsDrainWorkerRequestsFn =
        _lookupJsonFromHandle(_lib, 'engine_js_drain_worker_requests');
    _jsTakeWorkerPostsFn =
        _lookupJsonFromHandle(_lib, 'engine_js_take_worker_posts');
    _jsWorkerMessageFn = _lookupWorkerMessage(_lib, 'engine_js_worker_message');
    _jsWorkerMessageBytesFn =
        _lookupWorkerMessageBytes(_lib, 'engine_js_worker_message_bytes');
    _jsTakeWorkerClosesFn =
        _lookupJsonFromHandle(_lib, 'engine_js_take_worker_closes');
    _jsWorkerScriptFn = _lookupWorkerScript(_lib, 'engine_js_worker_script');
    _webStorageJsonFn = _lookupJsonFromHandle(_lib, 'engine_web_storage_json');
    _loadWebStorageFn = _lookupBytesOp(_lib, 'engine_load_web_storage');
    _setImportMapFn = _lookupBytesOp(_lib, 'engine_set_import_map');
    _clearImportMapFn = _lookupVoidHandle(_lib, 'engine_clear_import_map');
    _swScriptFn = _lookupWorkerScript(_lib, 'engine_js_sw_script');
    _swInterceptFn = _lookupSwIntercept(_lib, 'engine_js_sw_intercept');
    _jsDrainMseRequestsFn =
        _lookupJsonFromHandle(_lib, 'engine_js_drain_mse_requests');
    _jsTakeMseChunksFn =
        _lookupJsonFromHandle(_lib, 'engine_js_take_mse_chunks');
    _jsMseEventFn = _lookupMseEvent(_lib, 'engine_js_mse_event');
    _jsMseEventBytesFn = _lookupMseEventBytes(_lib, 'engine_js_mse_event_bytes');
    _jsMseStateFn = _lookupMseState(_lib, 'engine_js_mse_state');
    _jsDrainEmeRequestsFn =
        _lookupJsonFromHandle(_lib, 'engine_js_drain_eme_requests');
    _jsEmeLicenseFn = _lookupEmeLicense(_lib, 'engine_js_eme_license');
    _jsEmeErrorFn = _lookupEmeError(_lib, 'engine_js_eme_error');
    _jsEmeKeyStatusFn = _lookupEmeKeyStatus(_lib, 'engine_js_eme_key_status');
    _jsEmeMessageFn = _lookupEmeMessage(_lib, 'engine_js_eme_message');
    _jsEmeKeystoreChangeFn =
        _lookupEmeKeystoreChange(_lib, 'engine_js_eme_keystorechange');
    _jsEmeEncryptedFn = _lookupEmeEncrypted(_lib, 'engine_js_eme_encrypted');
    _supportsRealtimeApis = _jsDrainWsRequestsFn != null &&
        _jsWsEventFn != null &&
        _jsTakeWsSendsFn != null &&
        _jsWsCloseFn != null &&
        _jsWsStateFn != null &&
        _jsDrainSseRequestsFn != null &&
        _jsSseEventFn != null &&
        _jsTakeSseClosesFn != null &&
        _jsDrainWorkerRequestsFn != null &&
        _jsTakeWorkerPostsFn != null &&
        _jsWorkerMessageFn != null &&
        _jsTakeWorkerClosesFn != null &&
        _jsWorkerScriptFn != null;
    _handle = _new();
  }

  factory BrowserEngine.open() => BrowserEngine._(engineLibrary());

  bool get isOpen => _handle != nullptr;

  void setViewport(double width, double height) {
    if (_handle == nullptr) return;
    _setViewport(_handle, width, height);
  }

  EngineScene loadHtml(String html) {
    final bytes = utf8.encode(html);
    final buf = _malloc(bytes.isEmpty ? 1 : bytes.length);
    if (bytes.isNotEmpty) {
      buf.asTypedList(bytes.length).setAll(0, bytes);
    }
    final int code;
    try {
      code = _loadHtml(_handle, buf, bytes.length);
    } finally {
      _free(buf);
    }
    if (code != 0) {
      throw StateError('engine_load_html failed with code $code');
    }
    return currentScene();
  }

  String _sceneJsonString() {
    if (_handle == nullptr) {
      return '{"width":0,"height":0,"background":"#000000","boxes":[]}';
    }
    final ptr = _sceneJson(_handle);
    final source = _readCString(ptr);
    if (ptr != nullptr) _stringFree(ptr);
    return source;
  }

  /// Re-reads the current scene JSON without reloading the document or
  /// re-running page scripts (used after JS/input mutations). Always uses the
  /// human-readable JSON form; prefer [currentScene] on the hot path.
  EngineScene sceneJson() {
    if (_handle == nullptr) return EngineScene.fromJsonString(
        '{"width":0,"height":0,"background":"#000000","boxes":[]}');
    return EngineScene.fromJsonString(_sceneJsonString());
  }

  /// Reads the current scene as compact binary bytes from `engine_scene_binary`
  /// and returns a copied [Uint8List] (the native buffer is freed before this
  /// method returns). Returns null if the handle is closed or the engine
  /// library does not export the binary scene symbols.
  Uint8List? sceneBinaryBytes() {
    final binaryFn = _sceneBinaryFn;
    final freeFn = _sceneBinaryFreeFn;
    if (_handle == nullptr || binaryFn == null || freeFn == null) return null;
    final lenPtr = _malloc(8).cast<Uint64>();
    lenPtr.value = 0;
    Pointer<Uint8> data = nullptr;
    try {
      data = binaryFn(_handle, lenPtr);
      final len = lenPtr.value;
      if (data == nullptr || len <= 0) return null;
      // Copy into Dart-owned memory before freeing the Rust allocation.
      return Uint8List.fromList(data.asTypedList(len));
    } finally {
      final len = lenPtr.value;
      if (data != nullptr && len > 0) {
        freeFn(data, len);
      }
      _free(lenPtr.cast<Uint8>());
    }
  }

  /// Raw FFI binding for the compact binary scene: returns a Dart-owned copy of
  /// the bytes from `engine_scene_binary` (the native buffer is freed before
  /// this method returns). Returns an empty [Uint8List] if the handle is closed
  /// or the engine library does not export the binary scene symbols.
  Uint8List sceneBinary() {
    return sceneBinaryBytes() ?? Uint8List(0);
  }

  /// Decodes the current scene from the compact binary FFI payload.
  ///
  /// Falls back to [sceneJson] when the engine library does not export the
  /// binary symbols or if the payload cannot be decoded (for example an older
  /// incompatible build).
  EngineScene sceneBinaryScene() {
    if (_handle == nullptr) return EngineScene.fromJsonString(
        '{"width":0,"height":0,"background":"#000000","boxes":[]}');
    if (!supportsBinaryScene) return sceneJson();
    final bytes = sceneBinaryBytes();
    if (bytes == null || bytes.isEmpty) return sceneJson();
    try {
      return EngineScene.fromBinary(bytes);
    } on FormatException {
      return sceneJson();
    }
  }

  /// Returns the current scene using the binary codec when
  /// [useBinaryScene] is true and the symbols are available, otherwise JSON.
  /// Shell/UI hot paths can call this instead of [sceneJson].
  EngineScene currentScene() {
    if (useBinaryScene && supportsBinaryScene) return sceneBinaryScene();
    return sceneJson();
  }

  /// Runs a small decode benchmark of [sceneJson] vs the binary payload and
  /// returns payload sizes plus aggregate decode timings in microseconds.
  /// Returns only JSON measurements (binaryBytes=0, binaryDecodeUs=0) when the
  /// binary symbols are unavailable or the engine handle is closed.
  Map<String, int> benchmarkSceneCodec({int iterations = 5}) {
    final rounds = iterations < 1 ? 1 : iterations;
    if (_handle == nullptr) {
      return const {
        'iterations': 0,
        'jsonBytes': 0,
        'binaryBytes': 0,
        'jsonDecodeUs': 0,
        'binaryDecodeUs': 0,
      };
    }
    final jsonSource = _sceneJsonString();
    final jsonWatch = Stopwatch()..start();
    for (var i = 0; i < rounds; i++) {
      EngineScene.fromJsonString(jsonSource);
    }
    jsonWatch.stop();
    final bytes = sceneBinaryBytes();
    var binaryDecodeUs = 0;
    final binaryBytes = bytes?.length ?? 0;
    if (bytes != null && bytes.isNotEmpty) {
      final binWatch = Stopwatch()..start();
      for (var i = 0; i < rounds; i++) {
        EngineScene.fromBinary(bytes);
      }
      binWatch.stop();
      binaryDecodeUs = binWatch.elapsedMicroseconds;
    }
    return {
      'iterations': rounds,
      'jsonBytes': utf8.encode(jsonSource).length,
      'binaryBytes': binaryBytes,
      'jsonDecodeUs': jsonWatch.elapsedMicroseconds,
      'binaryDecodeUs': binaryDecodeUs,
    };
  }

  /// Dispatches a click on a DOM node in the persistent page JS realm.
  void jsClick(int domId) {
    if (_handle == nullptr) return;
    _jsClick(_handle, domId);
  }

  /// Updates a form control value and fires input/change listeners.
  void jsSetValue(int domId, String value) {
    if (_handle == nullptr) return;
    _withCString(value, (v) => _jsSetValue(_handle, domId, v));
  }

  /// Submits the form containing `domId` (GET submission). Returns true if a
  /// navigation request was queued.
  bool jsSubmitForm(int domId) {
    if (_handle == nullptr) return false;
    return _jsSubmitForm(_handle, domId) == 0;
  }

  void clearStylesheets() {
    if (_handle != nullptr) _clearStylesheets(_handle);
  }

  void clearModules() {
    if (_handle != nullptr) _clearModules(_handle);
  }

  void addModule(String url, String source) {
    if (_handle == nullptr) return;
    final bytes = utf8.encode(source);
    final buf = _malloc(bytes.isEmpty ? 1 : bytes.length);
    if (bytes.isNotEmpty) {
      buf.asTypedList(bytes.length).setAll(0, bytes);
    }
    try {
      _withCString(url, (u) => _addModule(_handle, u, buf, bytes.length));
    } finally {
      _free(buf);
    }
  }

  void addStylesheet(String css) {
    final bytes = utf8.encode(css);
    final buf = _malloc(bytes.isEmpty ? 1 : bytes.length);
    if (bytes.isNotEmpty) {
      buf.asTypedList(bytes.length).setAll(0, bytes);
    }
    try {
      final code = _addStylesheet(_handle, buf, bytes.length);
      if (code != 0) {
        throw StateError('engine_add_stylesheet failed with code $code');
      }
    } finally {
      _free(buf);
    }
  }

  void addRule(String pattern, String kinds, String action) {
    _withCString(pattern, (p) {
      _withCString(kinds, (k) {
        _withCString(action, (a) {
          _addRule(_handle, p, k, a);
        });
      });
    });
  }

  void clearExtensions() {
    if (_handle != nullptr) _clearExtensions(_handle);
  }

  bool shouldBlock(String url, String kind) {
    return _withCString(url, (u) {
      return _withCString(kind, (k) => _shouldBlock(_handle, u, k) != 0);
    });
  }

  void addScript(String pattern, String runAt, String js) {
    final bytes = utf8.encode(js);
    final buf = _malloc(bytes.length + 1);
    final view = buf.asTypedList(bytes.length + 1);
    view.setAll(0, bytes);
    view[bytes.length] = 0;
    try {
      _withCString(pattern, (p) {
        _withCString(runAt, (r) {
          _addScript(_handle, p, r, buf, bytes.length);
        });
      });
    } finally {
      _free(buf);
    }
  }

  String scriptsJson(String url) {
    return _withCString(url, (u) {
      final ptr = _scriptsJson(_handle, u);
      final out = _readCString(ptr);
      if (ptr != nullptr) _stringFree(ptr);
      return out;
    });
  }

  String rulesJson() {
    final ptr = _rulesJson(_handle);
    final out = _readCString(ptr);
    if (ptr != nullptr) _stringFree(ptr);
    return out;
  }

  void setUrl(String url) {
    _currentUrl = url;
    if (_handle == nullptr) return;
    _withCString(url, (u) => _setUrl(_handle, u));
  }

  String _takeJson(_JsonFromHandleD fn) {
    if (_handle == nullptr) return '';
    final ptr = fn(_handle);
    final out = _readCString(ptr);
    if (ptr != nullptr) _stringFree(ptr);
    return out;
  }

  /// JSON array of console.log / warn / error lines from page scripts.
  String jsLogs() => _takeJson(_jsLogs);

  /// Last uncaught JS error (empty when none).
  String jsLastError() => _takeJson(_jsLastError);

  /// JSON array of alert()/confirm()/prompt() messages.
  String jsAlerts() => _takeJson(_jsAlerts);

  /// JSON array of navigation requests made by scripts (location.href = ...).
  String jsDrainNavigations() => _takeJson(_jsDrainNavigations);

  /// JSON array of queued POST form submissions
  /// (`{url, method, body, enctype}`).
  String jsDrainSubmissions() => _takeJson(_jsDrainSubmissions);

  /// Stores a `Set-Cookie`-style header in the engine's cookie jar.
  void addCookie(String url, String setCookieHeader) {
    if (_handle == nullptr) return;
    _withCString(url, (u) {
      _withCString(setCookieHeader, (h) {
        _addCookie(_handle, u, h);
      });
    });
  }

  /// `Cookie:` header value for a request URL (empty when no cookies match).
  String cookieHeader(String url) {
    if (_handle == nullptr) return '';
    return _withCString(url, (u) {
      final ptr = _cookieHeader(_handle, u);
      final out = _readCString(ptr);
      if (ptr != nullptr) _stringFree(ptr);
      return out;
    });
  }

  /// Context-aware `Cookie:` header value for [url].
  ///
  /// [site] is `'same-site'` or `'cross-site'`; [topLevel] is true for
  /// top-level navigations. Falls back to [cookieHeader] when the older engine
  /// library lacks the context-aware symbol.
  String cookieHeaderCtx(
    String url, {
    String site = 'same-site',
    bool topLevel = true,
  }) {
    if (_handle == nullptr) return '';
    final fn = _cookieHeaderCtxFn;
    if (fn == null) return cookieHeader(url);
    return _withCString(url, (u) {
      return _withCString(site, (s) {
        final ptr = fn(_handle, u, s, topLevel ? 1 : 0);
        final out = _readCString(ptr);
        if (ptr != nullptr) _stringFree(ptr);
        return out;
      });
    });
  }

  /// Context-aware `Cookie:` header including CHIPS `Partitioned` cookies
  /// matching [partitionKey]. Falls back to [cookieHeaderCtx] when the engine
  /// library lacks the partitioned symbol or no partition key is supplied.
  String cookieHeaderPartitioned(
    String url, {
    String site = 'same-site',
    bool topLevel = true,
    String? partitionKey,
  }) {
    if (_handle == nullptr) return '';
    final fn = _cookieHeaderPartitionedFn;
    if (fn == null) {
      return cookieHeaderCtx(url, site: site, topLevel: topLevel);
    }
    final key = partitionKey ?? '';
    return _withCString(url, (u) {
      return _withCString(site, (s) {
        return _withCString(key, (k) {
          final ptr = fn(_handle, u, s, topLevel ? 1 : 0, k);
          final out = _readCString(ptr);
          if (ptr != nullptr) _stringFree(ptr);
          return out;
        });
      });
    });
  }

  /// JSON array describing all live cookies and their attributes
  /// (`httpOnly`, `sameSite`, `partitioned`, `partitionKey`, ...).
  String cookieDetailsJson() {
    if (_handle == nullptr) return '[]';
    final fn = _cookieDetailsJsonFn;
    if (fn == null) return '[]';
    final ptr = fn(_handle);
    final out = _readCString(ptr);
    if (ptr != nullptr) _stringFree(ptr);
    return out;
  }

  /// Newline-separated serialized cookie jar entries for persistence.
  String cookieLines() => _takeJson(_cookieLines);

  void loadCookieLine(String line) {
    if (_handle == nullptr || line.isEmpty) return;
    _withCString(line, (l) => _loadCookieLine(_handle, l));
  }

  void clearCookies() {
    if (_handle != nullptr) _clearCookies(_handle);
  }

  void removeCookie(String name) {
    if (_handle == nullptr) return;
    _withCString(name, (n) => _removeCookie(_handle, n));
  }

  /// JSON array of localStorage entries (`{key, value}`).
  String storageJson() {
    if (_handle == nullptr) return '[]';
    final ptr = _storageJson(_handle);
    final out = _readCString(ptr);
    if (ptr != nullptr) _stringFree(ptr);
    return out;
  }

  void storageRemove(String key) {
    if (_handle == nullptr) return;
    _withCString(key, (k) => _storageRemove(_handle, k));
  }

  void storageClear() {
    if (_handle != nullptr) _storageClear(_handle);
  }

  /// Persisted IndexedDB + Cache API JSON snapshot (`engine_web_storage_json`).
  ///
  /// Returns an empty default snapshot when the symbol is unavailable.
  String webStorageJson() {
    const empty = '{"version":1,"indexedDB":{},"caches":{}}';
    if (_handle == nullptr) return empty;
    final fn = _webStorageJsonFn;
    if (fn == null) return empty;
    try {
      final ptr = fn(_handle);
      final out = _readCString(ptr);
      if (ptr != nullptr) _stringFree(ptr);
      return out.trim().isEmpty ? empty : out;
    } catch (_) {
      return empty;
    }
  }

  /// Restores a snapshot previously produced by [webStorageJson].
  /// Returns false when unsupported or the JSON was rejected.
  bool loadWebStorage(String json) {
    if (_handle == nullptr) return false;
    final fn = _loadWebStorageFn;
    if (fn == null) return false;
    try {
      return _withByteBuffer(json, (buf, len) => fn(_handle, buf, len)) == 0;
    } catch (_) {
      return false;
    }
  }

  /// Supplies an import map JSON document (`imports` + `scopes`).
  /// Returns false when unsupported or the JSON was rejected.
  bool setImportMap(String json) {
    if (_handle == nullptr) return false;
    if (json.trim().isEmpty) {
      clearImportMap();
      return _clearImportMapFn != null || _setImportMapFn != null;
    }
    final fn = _setImportMapFn;
    if (fn == null) return false;
    try {
      return _withByteBuffer(json, (buf, len) => fn(_handle, buf, len)) == 0;
    } catch (_) {
      return false;
    }
  }

  /// Clears any import map previously configured via [setImportMap].
  void clearImportMap() {
    if (_handle == nullptr) return;
    try {
      _clearImportMapFn?.call(_handle);
    } catch (_) {}
  }

  /// Registers Service Worker script [source] keyed by absolute [url].
  /// Returns false when unsupported or invalid.
  bool swScript(String url, String source) {
    if (_handle == nullptr) return false;
    final fn = _swScriptFn;
    if (fn == null) return false;
    try {
      return _withCString(url, (u) {
            return _withByteBuffer(source, (buf, len) => fn(_handle, u, buf, len));
          }) ==
          0;
    } catch (_) {
      return false;
    }
  }

  /// Runs the active Service Worker fetch handler for [url].
  ///
  /// Returns null when the library lacks `engine_js_sw_intercept` or the
  /// decision JSON cannot be parsed. A non-null result may still have
  /// [SwInterceptResult.intercepted] false.
  SwInterceptResult? swIntercept(
    String url, {
    String method = 'GET',
    String mode = 'navigate',
  }) {
    if (_handle == nullptr) return null;
    final fn = _swInterceptFn;
    if (fn == null) return null;
    try {
      final ptr = _withCString(url, (u) {
        return _withCString(method, (m) {
          return _withCString(mode, (mo) => fn(_handle, u, m, mo));
        });
      });
      final raw = _readCString(ptr);
      if (ptr != nullptr) _stringFree(ptr);
      if (raw.trim().isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return SwInterceptResult.fromJson(Map<String, dynamic>.from(decoded));
    } catch (_) {
      return null;
    }
  }

  /// Raw JSON decision from `engine_js_sw_intercept` (null when unsupported).
  String? swInterceptJson(
    String url, {
    String method = 'GET',
    String mode = 'navigate',
  }) {
    if (_handle == nullptr) return null;
    final fn = _swInterceptFn;
    if (fn == null) return null;
    try {
      final ptr = _withCString(url, (u) {
        return _withCString(method, (m) {
          return _withCString(mode, (mo) => fn(_handle, u, m, mo));
        });
      });
      final raw = _readCString(ptr);
      if (ptr != nullptr) _stringFree(ptr);
      return raw;
    } catch (_) {
      return null;
    }
  }

  /// JSON array of pending `fetch()`/`XMLHttpRequest` requests queued by page
  /// scripts (`{id, url, method, body, headers}`).
  String jsDrainRequests() => _takeJson(_jsDrainRequests);

  /// Pushes the shell's current scroll offsets and scroll metrics into the
  /// page realm (`engine_apply_scroll_offsets`). [payloadJson] is the JSON
  /// produced by `buildScrollOffsetPayload`:
  /// `{x, y, elements: {<domId>: {x, y, scrollWidth, scrollHeight,
  /// clientWidth, clientHeight}}}`.
  ///
  /// Returns `0` on success, negative on invalid input, or `-1` when the
  /// handle is closed/unsupported.
  int applyScrollOffsets(String payloadJson) {
    if (_handle == nullptr) return -1;
    final fn = _applyScrollOffsetsFn;
    if (fn == null) return -1;
    try {
      return _withByteBuffer(payloadJson, (buf, len) => fn(_handle, buf, len));
    } catch (_) {
      return -1;
    }
  }

  /// JSON array of scroll requests queued by page JavaScript
  /// (`engine_js_drain_scroll_requests`), each item
  /// `{domId, x, y}` with `domId == 0` meaning the root viewport. Returns
  /// `[]` when the symbol is unavailable.
  String jsDrainScrollRequestsJson() =>
      _takeOptionalJson(_jsDrainScrollRequestsFn, fallback: '[]');

  /// Raw JSON array of queued dynamic `<script>` / stylesheet loads
  /// (`{id, kind, url, module, async, defer, integrity?}`). Empty when the
  /// loaded engine library lacks the dynamic-asset symbols.
  String jsDrainDynamicAssetsJson() =>
      _takeOptionalJson(_jsDrainDynamicAssetsFn, fallback: '');

  /// Parsed dynamic asset requests queued by page scripts. Returns an empty
  /// list when unsupported or malformed.
  List<dynamic> jsDrainDynamicAssets() {
    final raw = jsDrainDynamicAssetsJson();
    if (raw.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) return decoded;
    } catch (_) {}
    return const [];
  }

  /// Delivers the shell's fetched body (or error) for a queued dynamic asset
  /// and runs the resulting script/callback in the page realm.
  ///
  /// [source] is passed to Rust as length-delimited UTF-8 bytes so NUL bytes
  /// and arbitrary Unicode survive intact. Returns the native status code, or
  /// -1 when the handle is closed or the engine library lacks the symbol.
  int jsResolveDynamicAsset({
    required int id,
    required bool ok,
    String? finalUrl,
    String? source,
    String? error,
  }) {
    if (_handle == nullptr) return -1;
    final fn = _jsResolveDynamicAssetFn;
    if (fn == null) return -1;
    final url = finalUrl ?? '';
    final body = source ?? '';
    final err = error?.trim() ?? '';
    return _withCString(url, (u) {
      return _withByteBuffer(body, (buf, len) {
        if (err.isEmpty) {
          return fn(_handle, id, ok ? 1 : 0, u, buf, len, nullptr);
        }
        return _withCString(err, (e) {
          return fn(_handle, id, ok ? 1 : 0, u, buf, len, e);
        });
      });
    });
  }

  /// Milliseconds until the next `setTimeout`/`setInterval` callback is due,
  /// or -1 when no timers are pending.
  double jsNextTimerMs() {
    if (_handle == nullptr) return -1.0;
    return _jsNextTimerMs(_handle);
  }

  /// Runs due timer callbacks in the page realm; returns how many ran.
  int jsRunTimers() {
    if (_handle == nullptr) return -1;
    return _jsRunTimers(_handle);
  }

  /// Delivers the shell's network response for a pending request and runs
  /// the script callbacks in the page realm.
  void jsResolveRequest(int id, int status, String body, {String? error}) {
    if (_handle == nullptr) return;
    final bytes = utf8.encode(body);
    final buf = _malloc(bytes.isEmpty ? 1 : bytes.length);
    if (bytes.isNotEmpty) {
      buf.asTypedList(bytes.length).setAll(0, bytes);
    }
    try {
      if (error == null || error.isEmpty) {
        _jsResolveRequest(_handle, id, status, buf, bytes.length, nullptr);
      } else {
        _withCString(error, (e) {
          _jsResolveRequest(_handle, id, status, buf, bytes.length, e);
        });
      }
    } finally {
      _free(buf);
    }
  }

  String _takeOptionalJson(_JsonFromHandleD? fn, {String fallback = '[]'}) {
    if (_handle == nullptr || fn == null) return fallback;
    final ptr = fn(_handle);
    final out = _readCString(ptr);
    if (ptr != nullptr) _stringFree(ptr);
    return out;
  }

  /// JSON array of queued WebSocket connect requests
  /// (`{id, url, protocols}`); empty when the library lacks the symbol.
  @override
  String jsDrainWsRequests() => _takeOptionalJson(_jsDrainWsRequestsFn);

  /// Delivers a host WebSocket event (`open`, `message`, `error`, `close`)
  /// to the page realm. For `close`, [data] is `"code|reason"`.
  @override
  void jsWsEvent(int id, String kind, {String data = ''}) {
    if (_handle == nullptr) return;
    final fn = _jsWsEventFn;
    if (fn == null) return;
    _withCString(kind, (k) {
      _withByteBuffer(data, (buf, len) => fn(_handle, id, k, buf, len));
    });
  }

  /// JSON array of queued page `WebSocket.send()` calls (`{id, data}`).
  @override
  String jsTakeWsSends() => _takeOptionalJson(_jsTakeWsSendsFn);

  /// JSON array of remaining WebSocket host actions, including close
  /// requests (`{id, kind, data, code}`).
  @override
  String jsDrainWsOutgoing() => _takeOptionalJson(_jsDrainWsOutgoingFn);

  /// Queues a default close action (code 1000) for a WebSocket id.
  @override
  void jsWsClose(int id) {
    if (_handle == nullptr) return;
    _jsWsCloseFn?.call(_handle, id);
  }

  /// JS WebSocket readyState (0..3) or -1 when unknown/unsupported.
  @override
  int jsWsState(int id) {
    if (_handle == nullptr) return -1;
    final fn = _jsWsStateFn;
    if (fn == null) return -1;
    return fn(_handle, id);
  }

  /// JSON array of queued EventSource connect requests
  /// (`{id, url, withCredentials, lastEventId}`).
  @override
  String jsDrainSseRequests() => _takeOptionalJson(_jsDrainSseRequestsFn);

  /// Delivers an SSE event (`open`, `message`, `close`, `error` or a custom
  /// event name) to the page's EventSource handlers.
  @override
  void jsSseEvent(int id, String event,
      {String data = '', String lastEventId = ''}) {
    if (_handle == nullptr) return;
    final bytesFn = _jsSseEventBytesFn;
    final rawFn = _jsSseEventFn;
    if (bytesFn == null && rawFn == null) return;
    _withCString(event, (ev) {
      _withCString(lastEventId, (last) {
        if (bytesFn != null) {
          _withByteBuffer(data,
              (buf, len) => bytesFn(_handle, id, ev, buf, len, last));
        } else {
          _withCString(data, (d) => rawFn!(_handle, id, ev, d, last));
        }
      });
    });
  }

  /// JSON array of queued EventSource `close()` ids (`{id}`).
  @override
  String jsTakeSseCloses() => _takeOptionalJson(_jsTakeSseClosesFn);

  /// JSON array of queued Worker requests (`{id, url, type}`).
  @override
  String jsDrainWorkerRequests() =>
      _takeOptionalJson(_jsDrainWorkerRequestsFn);

  /// JSON array of page `worker.postMessage(...)` calls
  /// (`{workerId, data}`).
  @override
  String jsTakeWorkerPosts() => _takeOptionalJson(_jsTakeWorkerPostsFn);

  /// Delivers a message from a Worker to the page-side Worker object.
  @override
  void jsWorkerMessage(int workerId, String data) {
    if (_handle == nullptr) return;
    final bytesFn = _jsWorkerMessageBytesFn;
    final rawFn = _jsWorkerMessageFn;
    if (bytesFn != null) {
      _withByteBuffer(
          data, (buf, len) => bytesFn(_handle, workerId, buf, len));
    } else if (rawFn != null) {
      _withCString(data, (d) => rawFn(_handle, workerId, d));
    }
  }

  /// JSON array of terminated Worker ids (`{id}`).
  @override
  String jsTakeWorkerCloses() => _takeOptionalJson(_jsTakeWorkerClosesFn);

  /// Registers a fetched worker script in the engine module map keyed by
  /// [url] so the in-realm Worker simulation can execute it locally.
  @override
  void jsWorkerScript(String url, String source) {
    if (_handle == nullptr) return;
    final fn = _jsWorkerScriptFn;
    if (fn == null) return;
    _withCString(url, (u) {
      _withByteBuffer(source, (buf, len) => fn(_handle, u, buf, len));
    });
  }

  /// Evaluate a script in the page's DOM and return its completion value.
  String jsEval(String code) {
    if (_handle == nullptr) return 'Error: engine closed';
    final bytes = utf8.encode(code);
    final buf = _malloc(bytes.isEmpty ? 1 : bytes.length);
    if (bytes.isNotEmpty) {
      buf.asTypedList(bytes.length).setAll(0, bytes);
    }
    final ptr = _jsEval(_handle, buf, bytes.length);
    _free(buf);
    final out = _readCString(ptr);
    if (ptr != nullptr) _stringFree(ptr);
    return out;
  }

  // ---- MSE / EME host queues -------------------------------------------

  /// JSON array of queued JS MediaSource control requests:
  /// `[{id,type,mediaSourceId,sourceBufferId,mime,start,end,detail}]`.
  @override
  String jsDrainMseRequests() => _takeOptionalJson(_jsDrainMseRequestsFn);

  /// JSON array of queued `SourceBuffer.appendBuffer` payloads with hex bytes:
  /// `[{id,mediaSourceId,sourceBufferId,mime,dataHex}]`.
  @override
  String jsTakeMseChunks() => _takeOptionalJson(_jsTakeMseChunksFn);

  /// Pushes a host MSE event (`sourceopen`, `updateend`, `sourceended`,
  /// `sourceclose`, `error`, ...) into the page realm. [detail] is optional
  /// JSON (e.g. `[[0,2.5]]` for buffered ranges). Returns 0 on success or a
  /// negative status when the symbol/engine is unavailable or rejected.
  @override
  int jsMseEvent(int mediaSourceId, int sourceBufferId, String kind,
      {String detail = ''}) {
    if (_handle == nullptr) return -1;
    final fn = _jsMseEventFn;
    final bytesFn = _jsMseEventBytesFn;
    if (fn == null && bytesFn == null) return -1;
    return _withCString(kind, (k) {
      if (detail.contains('\u0000') && bytesFn != null) {
        final raw = utf8.encode(detail);
        final buf = _malloc(raw.isEmpty ? 1 : raw.length);
        if (raw.isNotEmpty) {
          buf.asTypedList(raw.length).setAll(0, raw);
        }
        try {
          return bytesFn.call(_handle, mediaSourceId, sourceBufferId, k, buf,
              raw.length);
        } finally {
          _free(buf);
        }
      }
      if (fn != null) {
        return _withCString(
          detail,
          (d) => fn(_handle, mediaSourceId, sourceBufferId, k, d),
        );
      }
      final raw = utf8.encode(detail);
      final buf = _malloc(raw.isEmpty ? 1 : raw.length);
      if (raw.isNotEmpty) {
        buf.asTypedList(raw.length).setAll(0, raw);
      }
      try {
        return bytesFn!.call(
            _handle, mediaSourceId, sourceBufferId, k, buf, raw.length);
      } finally {
        _free(buf);
      }
    });
  }

  /// JSON state for a JS MediaSource or an empty string when unknown.
  @override
  String jsMseState(int mediaSourceId) {
    if (_handle == nullptr) return '';
    final fn = _jsMseStateFn;
    if (fn == null) return '';
    final ptr = fn(_handle, mediaSourceId);
    final out = _readCString(ptr);
    if (ptr != nullptr) _stringFree(ptr);
    return out;
  }

  /// JSON array of queued EME requests:
  /// `[{id,type,keySystem,sessionId,initDataType,initDataHex,sessionType,dataHex}]`.
  @override
  String jsDrainEmeRequests() => _takeOptionalJson(_jsDrainEmeRequestsFn);

  /// Supplies license/response bytes (hex string, `Uint8List`, or byte list) to
  /// resolve a queued EME license request.
  @override
  int jsEmeLicense(int id, Object license) {
    if (_handle == nullptr) return -1;
    final fn = _jsEmeLicenseFn;
    if (fn == null) return -1;
    return _withCString(
        _normalizeEmeHex(license), (p) => fn(_handle, id, p));
  }

  /// Rejects/errors a queued EME license request with [message].
  @override
  int jsEmeError(int id, String message) {
    if (_handle == nullptr) return -1;
    final fn = _jsEmeErrorFn;
    if (fn == null) return -1;
    return _withCString(message, (p) => fn(_handle, id, p));
  }

  /// Updates a key status in a MediaKeySession and fires `keystatuseschange`.
  @override
  int jsEmeKeyStatus(String sessionId, Object keyIdHex, String status) {
    if (_handle == nullptr) return -1;
    final fn = _jsEmeKeyStatusFn;
    if (fn == null) return -1;
    return _withCString(sessionId, (sid) {
      return _withCString(_normalizeEmeHex(keyIdHex), (kid) {
        return _withCString(status, (st) => fn(_handle, sid, kid, st));
      });
    });
  }

  /// Pushes a host EME message (`license-request`, `license-renewal`,
  /// `license-release`) with hex/byte payload to a session.
  @override
  int jsEmeMessage(String sessionId, String messageType, Object message) {
    if (_handle == nullptr) return -1;
    final fn = _jsEmeMessageFn;
    if (fn == null) return -1;
    return _withCString(sessionId, (sid) {
      return _withCString(messageType, (type) {
        return _withCString(
            _normalizeEmeHex(message), (data) => fn(_handle, sid, type, data));
      });
    });
  }

  /// Dispatches `keystorechange` to [sessionId] (or all sessions when empty).
  @override
  int jsEmeKeystorechange(String sessionId) {
    if (_handle == nullptr) return -1;
    final fn = _jsEmeKeystoreChangeFn;
    if (fn == null) return -1;
    return _withCString(sessionId, (sid) => fn(_handle, sid));
  }

  /// Dispatches an `encrypted` event on a media element by DOM node id.
  @override
  int jsEmeEncrypted(int domId, String initDataType, Object initData) {
    if (_handle == nullptr) return -1;
    final fn = _jsEmeEncryptedFn;
    if (fn == null) return -1;
    return _withCString(initDataType, (type) {
      return _withCString(_normalizeEmeHex(initData), (data) {
        return fn(_handle, domId, type, data);
      });
    });
  }

  void dispose() {
    if (_handle != nullptr) {
      _freeEngine(_handle);
      _handle = nullptr;
    }
  }
}

// ---------------------------------------------------------------------------
// Media player handle (FFmpeg backend inside Rust)
// ---------------------------------------------------------------------------

final class FrameInfoC extends Struct {
  external Pointer<Uint8> ptr;
  @Uint64()
  external int len;
  @Uint32()
  external int width;
  @Uint32()
  external int height;
  @Double()
  external double ptsMs;
  @Uint64()
  external int serial;
  @Double()
  external double durationMs;
}

typedef _PlayerOpenC = Pointer<Void> Function(Pointer<Uint8>, Uint32, Uint32);
typedef _PlayerOpenD = Pointer<Void> Function(Pointer<Uint8>, int, int);
typedef _PlayerVoidC = Void Function(Pointer<Void>);
typedef _PlayerVoidD = void Function(Pointer<Void>);
typedef _PlayerSeekC = Void Function(Pointer<Void>, Double);
typedef _PlayerSeekD = void Function(Pointer<Void>, double);
typedef _PlayerIsPlayingC = Int32 Function(Pointer<Void>);
typedef _PlayerIsPlayingD = int Function(Pointer<Void>);
typedef _PlayerDurationC = Double Function(Pointer<Void>);
typedef _PlayerDurationD = double Function(Pointer<Void>);
typedef _PlayerReadFrameC = Int32 Function(Pointer<Void>, Pointer<FrameInfoC>);
typedef _PlayerReadFrameD = int Function(Pointer<Void>, Pointer<FrameInfoC>);

class PlayerFrame {
  final int serial;
  final double ptsMs;
  final double durationMs;
  final int width;
  final int height;
  final Uint8List? bytes;

  const PlayerFrame({
    required this.serial,
    required this.ptsMs,
    required this.durationMs,
    required this.width,
    required this.height,
    required this.bytes,
  });
}

class EnginePlayer {
  final DynamicLibrary _lib;
  late final _PlayerVoidD _freePlayer;
  late final _PlayerVoidD _play;
  late final _PlayerVoidD _pause;
  late final _PlayerSeekD _seek;
  late final _PlayerSeekD _setRate;
  late final _PlayerSeekD _setVolume;
  late final _PlayerIsPlayingD _isPlaying;
  late final _PlayerDurationD _duration;
  late final _PlayerReadFrameD _readFrame;
  Pointer<Void> _handle = nullptr;
  Pointer<FrameInfoC> _infoBuf = nullptr;
  // Serial 0 is the blank initial frame produced by Rust; the first real
  // decoded frame arrives with serial >= 1.
  int _lastSerial = 0;
  double durationMs = 0.0;
  int width = 0;
  int height = 0;

  EnginePlayer._(this._lib, Pointer<Void> handle) : _handle = handle {
    _freePlayer = _lib.lookupFunction<_PlayerVoidC, _PlayerVoidD>('player_free');
    _play = _lib.lookupFunction<_PlayerVoidC, _PlayerVoidD>('player_play');
    _pause = _lib.lookupFunction<_PlayerVoidC, _PlayerVoidD>('player_pause');
    _seek = _lib.lookupFunction<_PlayerSeekC, _PlayerSeekD>('player_seek');
    _setRate = _lib.lookupFunction<_PlayerSeekC, _PlayerSeekD>('player_set_rate');
    _setVolume = _lib.lookupFunction<_PlayerSeekC, _PlayerSeekD>('player_set_volume');
    _isPlaying = _lib.lookupFunction<_PlayerIsPlayingC, _PlayerIsPlayingD>('player_is_playing');
    _duration = _lib.lookupFunction<_PlayerDurationC, _PlayerDurationD>('player_duration_ms');
    _readFrame = _lib.lookupFunction<_PlayerReadFrameC, _PlayerReadFrameD>('player_read_frame');
    _infoBuf = _malloc(sizeOf<FrameInfoC>()).cast<FrameInfoC>();
    durationMs = _duration(_handle);
  }

  factory EnginePlayer.open(String path, {int width = 480, int height = 270}) {
    final lib = engineLibrary();
    final open = lib.lookupFunction<_PlayerOpenC, _PlayerOpenD>('player_open');
    final handle = _withCString(path, (p) => open(p, width, height));
    if (handle == nullptr) {
      throw StateError('Could not open media source: $path');
    }
    return EnginePlayer._(lib, handle);
  }

  void play() {
    if (_handle != nullptr) _play(_handle);
  }

  void pause() {
    if (_handle != nullptr) _pause(_handle);
  }

  void seek(double ms) {
    if (_handle != nullptr) _seek(_handle, ms);
  }

  void setRate(double rate) {
    if (_handle != nullptr) _setRate(_handle, rate);
  }

  void setVolume(double volume) {
    if (_handle != nullptr) _setVolume(_handle, volume);
  }

  bool isPlaying() => _handle != nullptr && _isPlaying(_handle) != 0;

  PlayerFrame? pollFrame() {
    if (_handle == nullptr || _infoBuf == nullptr) return null;
    final ok = _readFrame(_handle, _infoBuf);
    if (ok == 0) return null;
    final info = _infoBuf.ref;
    durationMs = info.durationMs;
    width = info.width;
    height = info.height;
    if (info.serial == _lastSerial || info.len == 0 || info.ptr == nullptr) {
      return PlayerFrame(
        serial: info.serial,
        ptsMs: info.ptsMs,
        durationMs: info.durationMs,
        width: info.width,
        height: info.height,
        bytes: null,
      );
    }
    _lastSerial = info.serial;
    // Copy immediately: the Rust side keeps the buffer alive only until the
    // next pollFrame() call.
    final copy = Uint8List.fromList(info.ptr.asTypedList(info.len));
    return PlayerFrame(
      serial: info.serial,
      ptsMs: info.ptsMs,
      durationMs: info.durationMs,
      width: info.width,
      height: info.height,
      bytes: copy,
    );
  }

  void dispose() {
    if (_handle != nullptr) {
      _freePlayer(_handle);
      _handle = nullptr;
    }
    if (_infoBuf != nullptr) {
      _free(_infoBuf.cast<Uint8>());
      _infoBuf = nullptr;
    }
  }
}

// ---------------------------------------------------------------------------
// DRM (Widevine L3) FFI: WVD device -> signed challenge -> license -> keys ->
// FFmpeg CENC decryption.
// ---------------------------------------------------------------------------

typedef _DrmSessionNewC = Pointer<Void> Function(Pointer<Uint8>);
typedef _DrmSessionNewD = Pointer<Void> Function(Pointer<Uint8>);
typedef _DrmHandleVoidC = Void Function(Pointer<Void>);
typedef _DrmHandleVoidD = void Function(Pointer<Void>);
typedef _DrmHandleJsonC = Pointer<Uint8> Function(Pointer<Void>);
typedef _DrmHandleJsonD = Pointer<Uint8> Function(Pointer<Void>);
typedef _DrmChallengeC = Pointer<Uint8> Function(
    Pointer<Void>, Pointer<Uint8>, Uint64, Pointer<Uint8>, Pointer<Uint64>);
typedef _DrmChallengeD = Pointer<Uint8> Function(
    Pointer<Void>, Pointer<Uint8>, int, Pointer<Uint8>, Pointer<Uint64>);
typedef _DrmParseLicenseC = Pointer<Uint8> Function(Pointer<Void>, Pointer<Uint8>, Uint64);
typedef _DrmParseLicenseD = Pointer<Uint8> Function(Pointer<Void>, Pointer<Uint8>, int);
typedef _DrmBytesFreeC = Void Function(Pointer<Uint8>, Uint64);
typedef _DrmBytesFreeD = void Function(Pointer<Uint8>, int);
typedef _DrmExtractPsshC = Pointer<Uint8> Function(Pointer<Uint8>);
typedef _DrmExtractPsshD = Pointer<Uint8> Function(Pointer<Uint8>);
typedef _DrmDecryptFileC = Int32 Function(Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _DrmDecryptFileD = int Function(Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _DrmLastErrorC = Pointer<Uint8> Function();
typedef _DrmLastErrorD = Pointer<Uint8> Function();

String _drmLastError(DynamicLibrary lib) {
  final fn = lib.lookupFunction<_DrmLastErrorC, _DrmLastErrorD>('drm_last_error');
  final ptr = fn();
  final msg = _readCString(ptr);
  if (ptr != nullptr) {
    final free = lib.lookupFunction<_StringFreeC, _StringFreeD>('engine_string_free');
    free(ptr);
  }
  return msg;
}

class DrmKey {
  final String kid;
  final String key;
  final String type;

  const DrmKey({required this.kid, required this.key, required this.type});

  factory DrmKey.fromJson(Map<String, dynamic> j) =>
      DrmKey(kid: j['kid'] as String, key: j['key'] as String, type: j['type'] as String);

  @override
  String toString() => '$type kid=$kid key=$key';
}

class DrmSession {
  final DynamicLibrary _lib;
  late final _DrmHandleVoidD _freeSession;
  late final _DrmHandleJsonD _error;
  late final _DrmHandleJsonD _info;
  late final _DrmChallengeD _challenge;
  late final _DrmParseLicenseD _parseLicense;
  late final _DrmBytesFreeD _bytesFree;
  late final _StringFreeD _stringFree;
  Pointer<Void> _handle = nullptr;

  DrmSession._(this._lib, this._handle) {
    _freeSession = _lib.lookupFunction<_DrmHandleVoidC, _DrmHandleVoidD>('drm_session_free');
    _error = _lib.lookupFunction<_DrmHandleJsonC, _DrmHandleJsonD>('drm_session_error');
    _info = _lib.lookupFunction<_DrmHandleJsonC, _DrmHandleJsonD>('drm_session_info');
    _challenge =
        _lib.lookupFunction<_DrmChallengeC, _DrmChallengeD>('drm_session_challenge');
    _parseLicense =
        _lib.lookupFunction<_DrmParseLicenseC, _DrmParseLicenseD>('drm_session_parse_license');
    _bytesFree = _lib.lookupFunction<_DrmBytesFreeC, _DrmBytesFreeD>('drm_bytes_free');
    _stringFree = _lib.lookupFunction<_StringFreeC, _StringFreeD>('engine_string_free');
  }

  factory DrmSession.open(String wvdPath) {
    final lib = engineLibrary();
    final newFn = lib.lookupFunction<_DrmSessionNewC, _DrmSessionNewD>('drm_session_new');
    final handle = _withCString(wvdPath, (p) => newFn(p));
    if (handle == nullptr) {
      throw StateError('Could not open WVD device: ${_drmLastError(lib)}');
    }
    return DrmSession._(lib, handle);
  }

  String get lastError {
    if (_handle == nullptr) return '';
    final ptr = _error(_handle);
    final msg = _readCString(ptr);
    if (ptr != nullptr) _stringFree(ptr);
    return msg;
  }

  String get deviceInfoJson {
    if (_handle == nullptr) return '{}';
    final ptr = _info(_handle);
    final msg = _readCString(ptr);
    if (ptr != nullptr) _stringFree(ptr);
    return msg;
  }

  /// Build a signed Widevine LicenseRequest for [pssh] (full pssh box, raw
  /// WidevineCencHeader, or lenient init data).
  Uint8List challenge(Uint8List pssh, {String licenseType = 'STREAMING'}) {
    final psshBuf = _malloc(pssh.isEmpty ? 1 : pssh.length);
    if (pssh.isNotEmpty) {
      psshBuf.asTypedList(pssh.length).setAll(0, pssh);
    }
    final outLen = _malloc(8).cast<Uint64>();
    outLen.value = 0;
    try {
      final ptr = _withCString(
        licenseType,
        (lt) => _challenge(_handle, psshBuf, pssh.length, lt, outLen),
      );
      final len = outLen.value;
      if (ptr == nullptr || len == 0) {
        throw StateError('DRM challenge failed: $lastError');
      }
      try {
        return Uint8List.fromList(ptr.asTypedList(len));
      } finally {
        _bytesFree(ptr, len);
      }
    } finally {
      _free(psshBuf);
      _free(outLen.cast<Uint8>());
    }
  }

  /// Parse the license server response (SignedMessage LICENSE) and return the
  /// decrypted content keys.
  List<DrmKey> parseLicense(Uint8List licenseResponse) {
    final buf = _malloc(licenseResponse.isEmpty ? 1 : licenseResponse.length);
    if (licenseResponse.isNotEmpty) {
      buf.asTypedList(licenseResponse.length).setAll(0, licenseResponse);
    }
    try {
      final ptr = _parseLicense(_handle, buf, licenseResponse.length);
      final text = _readCString(ptr);
      if (ptr != nullptr) _stringFree(ptr);
      final decoded = jsonDecode(text) as Map<String, dynamic>;
      final err = decoded['error'];
      if (err != null) {
        throw StateError('DRM license parse failed: $err');
      }
      final list = (decoded['keys'] as List?) ?? const [];
      return list
          .map((e) => DrmKey.fromJson(e as Map<String, dynamic>))
          .toList(growable: false);
    } finally {
      _free(buf);
    }
  }

  void dispose() {
    if (_handle != nullptr) {
      _freeSession(_handle);
      _handle = nullptr;
    }
  }
}

/// Extract the first `pssh` box from an MP4 file, returned as base64.
String drmExtractPsshBase64(String mediaPath) {
  final lib = engineLibrary();
  final fn = lib.lookupFunction<_DrmExtractPsshC, _DrmExtractPsshD>('drm_extract_pssh_b64');
  final ptr = _withCString(mediaPath, (p) => fn(p));
  final text = _readCString(ptr);
  if (ptr != nullptr) {
    final free = lib.lookupFunction<_StringFreeC, _StringFreeD>('engine_string_free');
    free(ptr);
  }
  if (text.isEmpty) {
    throw StateError('No PSSH box found in file: ${_drmLastError(lib)}');
  }
  return text;
}

/// Decrypt a CENC-encrypted MP4 (normal or concatenated fMP4) with the content
/// key extracted from a Widevine license. Throws on failure.
void drmDecryptFile(String input, String output, String keyHex) {
  final lib = engineLibrary();
  final fn = lib.lookupFunction<_DrmDecryptFileC, _DrmDecryptFileD>('drm_decrypt_file');
  final code = _withCString(
    input,
    (i) => _withCString(
      output,
      (o) => _withCString(keyHex, (k) => fn(i, o, k)),
    ),
  );
  if (code != 0) {
    throw StateError('FFmpeg CENC decrypt failed: ${_drmLastError(lib)}');
  }
}

typedef _DrmMuxC = Int32 Function(Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _DrmMuxD = int Function(Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _DrmRemuxC = Int32 Function(Pointer<Uint8>, Pointer<Uint8>);
typedef _DrmRemuxD = int Function(Pointer<Uint8>, Pointer<Uint8>);
typedef _DrmAesDecryptC = Pointer<Uint8> Function(
    Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>, Uint64, Pointer<Uint64>);
typedef _DrmAesDecryptD = Pointer<Uint8> Function(
    Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>, int, Pointer<Uint64>);

/// AES-128-CBC decrypt with PKCS#7 unpadding (HLS `METHOD=AES-128` segments).
Uint8List aes128CbcDecrypt(String keyHex, String ivHex, Uint8List data) {
  final lib = engineLibrary();
  final fn = lib.lookupFunction<_DrmAesDecryptC, _DrmAesDecryptD>('drm_aes128_decrypt');
  final input = _malloc(data.isEmpty ? 1 : data.length);
  if (data.isNotEmpty) input.asTypedList(data.length).setAll(0, data);
  final outLen = _malloc(8).cast<Uint64>();
  outLen.value = 0;
  try {
    final ptr = _withCString(
      keyHex,
      (k) => _withCString(
        ivHex,
        (iv) => fn(k, iv, input, data.length, outLen),
      ),
    );
    final len = outLen.value;
    if (ptr == nullptr || len == 0) {
      throw StateError('AES-128 decrypt failed: ${_drmLastError(lib)}');
    }
    try {
      return Uint8List.fromList(ptr.asTypedList(len));
    } finally {
      final freeFn = lib.lookupFunction<_DrmBytesFreeC, _DrmBytesFreeD>('drm_bytes_free');
      freeFn(ptr, len);
    }
  } finally {
    _free(input);
    _free(outLen.cast<Uint8>());
  }
}

/// Run FFmpeg's native HLS demuxer on a playlist URL (MPEG-TS SAMPLE-AES).
/// Headers are passed as "Name: value" lines (User-Agent becomes -user_agent).
void drmFetchHls(String url, String output, String headersText) {
  final lib = engineLibrary();
  final fn = lib.lookupFunction<_DrmMuxC, _DrmMuxD>('drm_fetch_hls');
  final code = _withCString(
    url,
    (u) => _withCString(
      output,
      (o) => _withCString(headersText, (h) => fn(u, o, h)),
    ),
  );
  if (code != 0) {
    throw StateError('FFmpeg HLS fetch/decrypt failed: ${_drmLastError(lib)}');
  }
}

/// Remux a single assembled TS/fMP4 HLS stream into MP4.
void drmRemuxSingle(String input, String output) {
  final lib = engineLibrary();
  final fn = lib.lookupFunction<_DrmRemuxC, _DrmRemuxD>('drm_remux_single');
  final code = _withCString(
    input,
    (i) => _withCString(output, (o) => fn(i, o)),
  );
  if (code != 0) {
    throw StateError('FFmpeg remux failed: ${_drmLastError(lib)}');
  }
}

/// Decrypt with multiple KID->key pairs (key rotation / separate audio+video
/// keys). Rust builds FFmpeg's `-decryption_keys kid=key:...` dictionary and
/// falls back to per-key attempts.
void drmDecryptFileWithKeys(String input, String output, List<DrmKey> keys) {
  final lib = engineLibrary();
  final fn = lib.lookupFunction<_DrmDecryptFileC, _DrmDecryptFileD>('drm_decrypt_file_keys');
  final pairs = keys.map((k) => '${k.kid}:${k.key}').join('\n');
  final code = _withCString(
    input,
    (i) => _withCString(
      output,
      (o) => _withCString(pairs, (p) => fn(i, o, p)),
    ),
  );
  if (code != 0) {
    throw StateError('FFmpeg CENC decrypt (multi-key) failed: ${_drmLastError(lib)}');
  }
}

/// Mux a decrypted video file and audio file into one MP4 (`-c copy`).
void drmMuxAv(String video, String audio, String output) {
  final lib = engineLibrary();
  final fn = lib.lookupFunction<_DrmMuxC, _DrmMuxD>('drm_mux_av');
  final code = _withCString(
    video,
    (v) => _withCString(
      audio,
      (a) => _withCString(output, (o) => fn(v, a, o)),
    ),
  );
  if (code != 0) {
    throw StateError('FFmpeg mux failed: ${_drmLastError(lib)}');
  }
}
