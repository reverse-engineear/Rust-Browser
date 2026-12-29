import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../engine/engine.dart';
import '../devtools/mcp_server.dart';
import '../devtools/mcp_tools.dart';
import '../devtools/png_encoder.dart';
import '../media/player_controller.dart';
import '../net/dynamic_asset_loader.dart';
import '../net/page_loader.dart';
import '../net/realtime_bridge.dart';
import '../net/translator.dart';
import '../security/sandbox_ui_controller.dart';
import '../sync/sync_manager.dart';
import 'a11y.dart';
import 'a11y_sheet.dart';
import 'canvas_painter.dart';
import 'sync_sheet.dart';
import 'drm_sheet.dart';
import 'engine_event_loop.dart';
import 'file_picker_dialog.dart';
import 'home_screen.dart';
import 'pdf_export.dart';
import 'permissions.dart';
import 'permissions_sheet.dart';
import 'player_ui.dart';
import 'scene_compositor.dart';
import 'text_direction.dart';
import 'webfont_loader.dart';

const String demoPageHtml = '''
<!doctype html>
<html><head><title>Rust Engine Demo</title></head>
<body style="background-color: #0d1117; color: #c9d4e3">
  <h1>Rust Engine Demo</h1>
  <p>Flutter shell · Rust engine core · FFmpeg video pipeline</p>
  <video src="demo.mp4" width="360" height="202"></video>
  <p>The video frame is decoded by the Rust media backend via FFmpeg and painted by Flutter as a texture inside the same scene graph as the page. Scroll this page — the video stays glued to its layout box, because there is no native video overlay.</p>
  <div style="height: 96px; background-color: #1b2430; border-radius: 16px"></div>
  <h2>Extensions live in the engine</h2>
  <p>Network rules (block by URL pattern and resource kind) and content scripts (match pattern + run-at stage) are registered in the Rust engine, before any request leaves the browser. Open the menu to inspect the active rules and matched scripts.</p>
  <div style="height: 72px; background-color: #24201a; border-radius: 16px"></div>
  <h2>UC-style custom player</h2>
  <p>Tap the video: play/pause, scrub, speed, floating window, fullscreen. All of them rebind the same player instance — no reopen, no re-buffer, no position jump.</p>
  <p style="color: #8b98a9; font-size: 12.5px">Engine pipeline: HTML → DOM → layout → scene JSON → Flutter paint. Media: FFmpeg → RGBA frames → texture. Extensions: rules + content scripts in engine memory.</p>
  <div style="height: 220px"></div>
</body></html>
''';

Color parseHexColor(String? hex, {Color fallback = const Color(0xFF000000)}) {
  if (hex == null) return fallback;
  var h = hex.trim();
  if (h.startsWith('#')) h = h.substring(1);
  if (h.length == 3) {
    h = h.split('').map((c) => '$c$c').join();
  }
  if (h.length == 6) h = 'ff$h';
  if (h.length == 8) {
    final value = int.tryParse(h, radix: 16);
    if (value != null) return Color(value);
  }
  return fallback;
}

/// Maps CSS `mix-blend-mode` / `background-blend-mode` keywords to Flutter's
/// [BlendMode]. Returns null for unknown keywords and [BlendMode.srcOver] for
/// `normal`.
BlendMode? parseCssBlendMode(String? mode) {
  switch ((mode ?? '').trim().toLowerCase()) {
    case '':
    case 'normal':
      return BlendMode.srcOver;
    case 'multiply':
      return BlendMode.multiply;
    case 'screen':
      return BlendMode.screen;
    case 'overlay':
      return BlendMode.overlay;
    case 'darken':
      return BlendMode.darken;
    case 'lighten':
      return BlendMode.lighten;
    case 'color-dodge':
      return BlendMode.colorDodge;
    case 'color-burn':
      return BlendMode.colorBurn;
    case 'hard-light':
      return BlendMode.hardLight;
    case 'soft-light':
      return BlendMode.softLight;
    case 'difference':
      return BlendMode.difference;
    case 'exclusion':
      return BlendMode.exclusion;
    case 'hue':
      return BlendMode.hue;
    case 'saturation':
      return BlendMode.saturation;
    case 'color':
      return BlendMode.color;
    case 'luminosity':
      return BlendMode.luminosity;
    case 'plus-lighter':
      return BlendMode.plus;
    default:
      return null;
  }
}

/// Resolves a CSS `font-family` primary name to a Flutter `fontFamily`.
/// Generic CSS families are mapped to platform defaults (or `monospace`) so
/// custom web fonts can be registered under their exact `@font-face` name.
String? resolveFontFamily(String? family) {
  final f = (family ?? '').trim().replaceAll('"', '').replaceAll("'", '');
  if (f.isEmpty) return null;
  switch (f.toLowerCase()) {
    case 'serif':
    case 'sans-serif':
    case 'system-ui':
    case 'ui-serif':
    case 'ui-sans-serif':
    case 'cursive':
    case 'fantasy':
    case '-apple-system':
    case 'blinkmacsystemfont':
    case 'inherit':
    case 'initial':
    case 'unset':
      return null;
    case 'monospace':
    case 'ui-monospace':
      return 'monospace';
    default:
      return f;
  }
}

/// Resolves the base text direction for a scene box. An explicit CSS
/// `direction` (`ltr`/`rtl`) overrides the strong-character auto detection;
/// `unicode-bidi: plaintext` always derives direction from the text itself.
TextDirection resolveBoxDirection(SceneBox b, String text) {
  final bidi = b.unicodeBidi.trim().toLowerCase();
  if (bidi == 'plaintext') return detectTextDirection(text);
  final d = b.direction?.trim().toLowerCase();
  if (d == 'rtl') return TextDirection.rtl;
  if (d == 'ltr') return TextDirection.ltr;
  return detectTextDirection(text, align: b.align);
}

/// Wraps [text] in Unicode bidi control characters matching CSS
/// `unicode-bidi` (`embed`, `isolate`, `bidi-override`, `plaintext`).
String applyUnicodeBidi(String text, String? bidi, String? direction) {
  final b = (bidi ?? 'normal').trim().toLowerCase();
  final rtl = (direction ?? '').trim().toLowerCase() == 'rtl';
  switch (b) {
    case 'bidi-override':
      return '${rtl ? '\u202E' : '\u202D'}$text\u202C';
    case 'isolate-override':
      return '${rtl ? '\u2067' : '\u2066'}${rtl ? '\u202E' : '\u202D'}$text\u202C\u2069';
    case 'embed':
      return '${rtl ? '\u202B' : '\u202A'}$text\u202C';
    case 'isolate':
      return '${rtl ? '\u2067' : '\u2066'}$text\u2069';
    case 'plaintext':
      return '\u2068$text\u2069';
    default:
      return text;
  }
}

double? _parseBgLength(String token, double basis) {
  final t = token.trim().toLowerCase();
  if (t.isEmpty || t == 'auto') return null;
  if (t.endsWith('%')) {
    final n = double.tryParse(t.substring(0, t.length - 1).trim());
    return n == null ? null : basis * n / 100.0;
  }
  if (t.endsWith('px')) {
    return double.tryParse(t.substring(0, t.length - 2).trim());
  }
  return double.tryParse(t);
}

double _bgPositionOffset(String token, double boxDim, double drawDim) {
  final t = token.trim().toLowerCase();
  switch (t) {
    case 'left':
    case 'top':
      return 0.0;
    case 'center':
      return (boxDim - drawDim) / 2.0;
    case 'right':
    case 'bottom':
      return boxDim - drawDim;
  }
  if (t.endsWith('%')) {
    final n = double.tryParse(t.substring(0, t.length - 1).trim());
    if (n != null) return (boxDim - drawDim) * n / 100.0;
  }
  final px = _parseBgLength(t, boxDim);
  return px ?? 0.0;
}

/// Computes the destination tile rectangles for a CSS background image
/// inside [box], honoring `background-size` (cover/contain/auto/lengths),
/// `background-position`, and `background-repeat`.
List<Rect> backgroundImageRects({
  required Rect box,
  required double imageW,
  required double imageH,
  String bgSize = 'auto',
  String bgPosition = '0% 0%',
  String bgRepeat = 'repeat',
}) {
  if (imageW <= 0 || imageH <= 0 || box.width <= 0 || box.height <= 0) {
    return const [];
  }
  var drawW = imageW;
  var drawH = imageH;
  final sizeToks = bgSize
      .trim()
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((t) => t.isNotEmpty)
      .toList(growable: false);
  if (sizeToks.contains('cover') || sizeToks.contains('contain')) {
    final scale = sizeToks.contains('cover')
        ? math.max(box.width / imageW, box.height / imageH)
        : math.min(box.width / imageW, box.height / imageH);
    drawW = imageW * scale;
    drawH = imageH * scale;
  } else if (sizeToks.isNotEmpty) {
    final wTok = sizeToks[0];
    final hTok = sizeToks.length > 1 ? sizeToks[1] : 'auto';
    final wAuto = wTok == 'auto';
    final hAuto = hTok == 'auto';
    if (!wAuto && hAuto) {
      final w = _parseBgLength(wTok, box.width);
      if (w != null && w > 0) {
        drawW = w;
        drawH = imageH * (w / imageW);
      }
    } else if (wAuto && !hAuto) {
      final h = _parseBgLength(hTok, box.height);
      if (h != null && h > 0) {
        drawH = h;
        drawW = imageW * (h / imageH);
      }
    } else if (!wAuto && !hAuto) {
      final w = _parseBgLength(wTok, box.width);
      final h = _parseBgLength(hTok, box.height);
      if (w != null && w > 0) drawW = w;
      if (h != null && h > 0) drawH = h;
    }
  }
  if (drawW <= 0 || drawH <= 0) return const [];

  final posToks = bgPosition
      .trim()
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((t) => t.isNotEmpty)
      .toList(growable: false);
  var xTok = '0%';
  var yTok = '0%';
  if (posToks.length == 1) {
    final t = posToks[0];
    if (t == 'top' || t == 'bottom') {
      yTok = t;
      xTok = 'center';
    } else {
      xTok = t;
      yTok = 'center';
    }
  } else if (posToks.length >= 2) {
    xTok = posToks[0];
    yTok = posToks[1];
  }
  final baseLeft = box.left + _bgPositionOffset(xTok, box.width, drawW);
  final baseTop = box.top + _bgPositionOffset(yTok, box.height, drawH);

  final rep = bgRepeat.trim().toLowerCase();
  final repeatX = rep != 'no-repeat' && rep != 'repeat-y';
  final repeatY = rep != 'no-repeat' && rep != 'repeat-x';

  final xs = <double>[];
  if (!repeatX) {
    xs.add(baseLeft);
  } else {
    final first = baseLeft + ((box.left - baseLeft) / drawW).floor() * drawW;
    var x = first;
    var guard = 0;
    while (x < box.right && guard < 256) {
      xs.add(x);
      x += drawW;
      guard++;
    }
    if (xs.isEmpty) xs.add(baseLeft);
  }
  final ys = <double>[];
  if (!repeatY) {
    ys.add(baseTop);
  } else {
    final first = baseTop + ((box.top - baseTop) / drawH).floor() * drawH;
    var y = first;
    var guard = 0;
    while (y < box.bottom && guard < 256) {
      ys.add(y);
      y += drawH;
      guard++;
    }
    if (ys.isEmpty) ys.add(baseTop);
  }
  final out = <Rect>[];
  for (final y in ys) {
    for (final x in xs) {
      out.add(Rect.fromLTWH(x, y, drawW, drawH));
    }
  }
  return out;
}

/// Per-corner RRect for a scene box (uses `radiusCorners` when present,
/// otherwise the uniform `radius`).
RRect boxRRect(SceneBox b, Rect rect) {
  final rc = b.radiusCorners;
  double clampR(double r) {
    final m = math.min(rect.width, rect.height) / 2.0;
    return r.clamp(0.0, m < 0 ? 0.0 : m).toDouble();
  }

  if (rc != null && rc.length == 4) {
    return RRect.fromRectAndCorners(
      rect,
      topLeft: Radius.circular(clampR(rc[0])),
      topRight: Radius.circular(clampR(rc[1])),
      bottomRight: Radius.circular(clampR(rc[2])),
      bottomLeft: Radius.circular(clampR(rc[3])),
    );
  }
  return RRect.fromRectAndRadius(rect, Radius.circular(clampR(b.radius)));
}

BorderRadius boxBorderRadius(SceneBox b, {double fallback = 0.0}) {
  final rc = b.radiusCorners;
  if (rc != null && rc.length == 4) {
    return BorderRadius.only(
      topLeft: Radius.circular(rc[0]),
      topRight: Radius.circular(rc[1]),
      bottomRight: Radius.circular(rc[2]),
      bottomLeft: Radius.circular(rc[3]),
    );
  }
  final r = b.radius > 0 ? b.radius : fallback;
  return BorderRadius.circular(r);
}

Rect sceneRectToRect(SceneRect r) =>
    Rect.fromLTWH(r.left, r.top, r.width, r.height);

RRect sceneClipRRect(SceneClip clip) {
  final rect = sceneRectToRect(clip.rect);
  final c = clip.corners;
  if (c.length < 4) return RRect.fromRectAndRadius(rect, Radius.zero);
  return RRect.fromRectAndCorners(
    rect,
    topLeft: Radius.circular(c[0]),
    topRight: Radius.circular(c[1]),
    bottomRight: Radius.circular(c[2]),
    bottomLeft: Radius.circular(c[3]),
  );
}

/// Stable cache for constructed interactive/overlay box widgets.
///
/// The composited page rebuilds its layer lists when the scene changes or a
/// nested scroll container scrolls. Caching each constructed layer widget by
/// box id + style fingerprint + paint transform means unchanged boxes reuse
/// the exact widget instance, so Flutter skips rebuilding their elements and
/// repainting their subtrees. Entries not touched during a pass are swept.
class BoxLayerCache {
  final CompositorMetrics metrics;
  final Map<String, Widget> _widgets = {};
  final Set<String> _used = {};

  int _builds = 0;
  int _hits = 0;
  int _evictions = 0;

  BoxLayerCache({CompositorMetrics? metrics})
      : metrics = metrics ?? compositorMetrics;

  int get buildCount => _builds;
  int get hitCount => _hits;
  int get evictionCount => _evictions;
  int get length => _widgets.length;

  Widget getOrBuild(String key, Widget Function() create) {
    _used.add(key);
    final existing = _widgets[key];
    if (existing != null) {
      _hits++;
      metrics.boxLayerCacheHits++;
      return existing;
    }
    final created = create();
    _widgets[key] = created;
    _builds++;
    metrics.boxLayerBuilds++;
    metrics.layerRebuilds++;
    return created;
  }

  /// Drops entries that were not requested since the previous sweep.
  void sweep() {
    if (_used.isEmpty) return;
    final before = _widgets.length;
    _widgets.removeWhere((key, _) => !_used.contains(key));
    _used.clear();
    _evictions += before - _widgets.length;
  }

  void clear() {
    _widgets.clear();
    _used.clear();
    _builds = 0;
    _hits = 0;
    _evictions = 0;
  }

  Map<String, int> stats() => {
        'builds': _builds,
        'hits': _hits,
        'evictions': _evictions,
        'entries': _widgets.length,
      };
}

final Expando<A11yNode> _a11yNodeCache = Expando<A11yNode>('a11yNodeForBox');

A11yNode _cachedA11yNode(SceneBox box) {
  final cached = _a11yNodeCache[box];
  if (cached != null) return cached;
  final node = a11yNodeForBox(box);
  _a11yNodeCache[box] = node;
  return node;
}

String _boxLayerKey(
  String scope,
  String role,
  SceneBox box,
  SceneBoxPaintTransform? transform,
) =>
    '$scope|$role|${box.id}|${sceneBoxFingerprint(box)}|'
    '${sceneBoxPaintTransformKey(transform)}';

/// Positions an interactive/selection box layer for the scene, applying the
/// same scroll translation and ancestor clip as [ScenePainter] so hit targets
/// and overlays stay aligned with painted content.
Widget positionedSceneBoxLayer(
  SceneBox b,
  Widget child, {
  Key? key,
  Map<int, SceneBoxPaintTransform> transforms = const {},
  double? left,
  double? top,
  double? width,
  double? height,
}) {
  final t = transforms[b.id];
  final baseLeft = left ?? b.x;
  final baseTop = top ?? b.y;
  final boxWidth = width ?? b.w;
  final boxHeight = height ?? b.h;
  final drawLeft = baseLeft + (t?.translateX ?? 0.0);
  final drawTop = baseTop + (t?.translateY ?? 0.0);
  final clip = sceneClipForBox(
    b,
    dx: t?.clipTranslateX ?? 0.0,
    dy: t?.clipTranslateY ?? 0.0,
  );
  if (clip == null) {
    return Positioned(
      key: key,
      left: drawLeft,
      top: drawTop,
      width: boxWidth,
      height: boxHeight,
      child: child,
    );
  }
  final clipRect = sceneRectToRect(clip.rect);
  if (clipRect.width <= 0 || clipRect.height <= 0) {
    return Positioned(
      left: clipRect.left,
      top: clipRect.top,
      width: 0.0,
      height: 0.0,
      child: const SizedBox.shrink(),
    );
  }
  final inner = Positioned(
    left: drawLeft - clipRect.left,
    top: drawTop - clipRect.top,
    width: boxWidth,
    height: boxHeight,
    child: child,
  );
  final stack = Stack(
    clipBehavior: Clip.none,
    children: [inner],
  );
  return Positioned(
    key: key,
    left: clipRect.left,
    top: clipRect.top,
    width: clipRect.width,
    height: clipRect.height,
    child: clip.hasRoundedCorners
        ? ClipRRect(
            clipBehavior: Clip.hardEdge,
            borderRadius: BorderRadius.only(
              topLeft: Radius.circular(clip.corners[0]),
              topRight: Radius.circular(clip.corners[1]),
              bottomRight: Radius.circular(clip.corners[2]),
              bottomLeft: Radius.circular(clip.corners[3]),
            ),
            child: stack,
          )
        : ClipRect(
            clipBehavior: Clip.hardEdge,
            child: stack,
          ),
  );
}

Uint8List? decodeDataUrlBytes(String url) {
  if (!url.toLowerCase().startsWith('data:')) return null;
  final comma = url.indexOf(',');
  if (comma < 0) return null;
  final meta = url.substring(0, comma).toLowerCase();
  final payload = url.substring(comma + 1);
  try {
    if (meta.contains(';base64')) return base64Decode(payload);
    return Uint8List.fromList(Uri.decodeComponent(payload).codeUnits);
  } catch (_) {
    return null;
  }
}

class _PageEntry {
  final String url;
  final String title;
  final String html;
  final String css;
  final String baseUrl;
  final String? error;
  final String? postBody;
  final String? postContentType;
  final List<Map<String, String>>? postMultipartFields;
  final List<Map<String, String>>? postMultipartFiles;
  final Map<String, String> modules;
  final EngineScene? sandboxScene;
  final String? sandboxFallbackReason;

  const _PageEntry({
    required this.url,
    required this.title,
    required this.html,
    this.css = '',
    required this.baseUrl,
    this.error,
    this.postBody,
    this.postContentType,
    this.postMultipartFields,
    this.postMultipartFiles,
    this.modules = const {},
    this.sandboxScene,
    this.sandboxFallbackReason,
  });
}

List<Map<String, String>> _formStringMapList(dynamic raw) {
  final out = <Map<String, String>>[];
  if (raw is! List) return out;
  for (final item in raw) {
    if (item is! Map) continue;
    final map = <String, String>{};
    item.forEach((key, value) {
      if (value != null) map['$key'] = '$value';
    });
    out.add(map);
  }
  return out;
}

_PageEntry _demoEntry() => const _PageEntry(
      url: 'engine://demo',
      title: 'Rust Engine Demo',
      html: demoPageHtml,
      baseUrl: '',
    );

_PageEntry _homeEntry() => const _PageEntry(
      url: 'engine://home',
      title: 'New Tab',
      html: '',
      baseUrl: '',
    );

bool _isInternalUrl(String url) =>
    url == 'engine://home' || url == 'engine://demo';

class _Tab {
  bool incognito;
  final List<_PageEntry> history;
  int index;
  String? restoreUrl;

  _Tab({this.incognito = false, required this.history, this.restoreUrl})
      : index = 0;

  _PageEntry get page => history[index];
}

class _BrowserEngineEventLoopBridge implements EngineEventLoopBridge {
  final BrowserEngine _engine;

  const _BrowserEngineEventLoopBridge(this._engine);

  @override
  double jsNextTimerMs() => _engine.jsNextTimerMs();

  @override
  int jsRunTimers() => _engine.jsRunTimers();
}

class BrowserHome extends StatefulWidget {
  final String? initialUrl;

  /// Optional injected sandbox controller (tests / custom hosts). When null
  /// the shell creates its own lazily-probing controller.
  final SandboxUiController? sandboxController;

  const BrowserHome({
    super.key,
    this.initialUrl,
    this.sandboxController,
  });

  @override
  State<BrowserHome> createState() => _BrowserHomeState();
}

/// Opt-in "Secure renderer sandbox" status/settings sheet. Probe is lazy:
/// opening this sheet runs [SandboxUiController.probe] once; closing it does
/// not spawn anything when Secure Mode stays off.
class SecureRendererSettingsSheet extends StatefulWidget {
  final SandboxUiController controller;
  final bool enabled;
  final bool requireIsolation;
  final Future<void> Function(bool enabled, bool requireIsolation)? onChanged;

  const SecureRendererSettingsSheet({
    super.key,
    required this.controller,
    required this.enabled,
    required this.requireIsolation,
    this.onChanged,
  });

  @override
  State<SecureRendererSettingsSheet> createState() =>
      _SecureRendererSettingsSheetState();
}

class _SecureRendererSettingsSheetState
    extends State<SecureRendererSettingsSheet> {
  late bool _enabled;
  late bool _requireIsolation;
  SandboxUiStatus? _status;
  bool _probing = false;
  String? _probeError;

  @override
  void initState() {
    super.initState();
    _enabled = widget.enabled;
    _requireIsolation = widget.requireIsolation;
    _status = widget.controller.status;
    _probe();
  }

  Future<void> _probe({bool force = false}) async {
    if (_probing) return;
    setState(() {
      _probing = true;
      _probeError = null;
    });
    try {
      final status =
          await widget.controller.probe(forceRefresh: force);
      if (!mounted) return;
      setState(() {
        _status = status;
        _probing = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _probeError = '$error';
        _probing = false;
      });
    }
  }

  void _notifyChanged() {
    final callback = widget.onChanged;
    if (callback != null) {
      unawaited(callback(_enabled, _requireIsolation).catchError((_) {}));
    }
  }

  String _isolationSummary(Map<String, dynamic> isolation) {
    if (isolation.isEmpty) return 'No active sandbox session';
    try {
      return const JsonEncoder.withIndent('  ').convert(isolation);
    } catch (_) {
      return isolation.toString();
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = _status ?? widget.controller.currentStatus;
    final available = status.available;
    final enforced = status.enforced;
    final fallback = status.fallback;
    final headline = _probing && !status.probed
        ? 'Checking sandbox capabilities…'
        : enforced
            ? 'Enforced'
            : available
                ? 'Available'
                : fallback
                    ? 'Unavailable — using in-process renderer'
                    : 'Not probed';
    final reason = _probeError ?? status.reason ?? status.error;

    return SafeArea(
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 18),
        children: [
          Center(
            child: Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.white24,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 12, 10, 4),
            child: Row(
              children: [
                const Icon(Icons.shield_outlined, color: kAccent, size: 20),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text('Secure renderer sandbox',
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w700)),
                ),
                IconButton(
                  tooltip: 'Re-probe sandbox capabilities',
                  icon: const Icon(Icons.refresh_rounded,
                      size: 19, color: Colors.white70),
                  onPressed: _probing ? null : () => _probe(force: true),
                ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(10, 0, 10, 8),
            child: Text(
              'Opt-in: render pages in the isolated OS sandbox worker '
              'instead of the in-process engine. Off by default.',
              style: TextStyle(color: Color(0xFF8B98A9), fontSize: 11.5),
            ),
          ),
          SwitchListTile(
            key: const ValueKey('sandbox-enabled-switch'),
            dense: true,
            value: _enabled,
            activeColor: kAccent,
            title: const Text('Enable Secure renderer sandbox',
                style: TextStyle(color: Colors.white, fontSize: 13.5)),
            subtitle: const Text(
                'Read-only sandbox scene; script-heavy pages fall back safely',
                style: TextStyle(color: Color(0xFF8B98A9), fontSize: 11)),
            onChanged: (value) {
              setState(() => _enabled = value);
              _notifyChanged();
            },
          ),
          SwitchListTile(
            key: const ValueKey('sandbox-require-isolation-switch'),
            dense: true,
            value: _requireIsolation,
            activeColor: kAccent,
            title: const Text('Require full isolation',
                style: TextStyle(color: Colors.white, fontSize: 13.5)),
            subtitle: const Text(
                'Fail closed if namespaces, seccomp or --require-isolation '
                'cannot be applied',
                style: TextStyle(color: Color(0xFF8B98A9), fontSize: 11)),
            onChanged: (value) {
              setState(() => _requireIsolation = value);
              _notifyChanged();
            },
          ),
          const Divider(color: Colors.white12, height: 18),
          _row('Status', headline),
          _row('Available', available ? 'yes' : 'no'),
          _row('Enforced', enforced ? 'yes' : 'no'),
          _row('Fallback', fallback ? 'yes' : 'no'),
          _row('Helper', status.helperPath ?? 'not found'),
          _row('Renderer', status.rendererPath ?? 'not found'),
          if (reason != null && reason.trim().isNotEmpty)
            _row('Reason', reason),
          const SizedBox(height: 6),
          const Padding(
            padding: EdgeInsets.fromLTRB(10, 4, 10, 4),
            child: Text('Applied isolation',
                style: TextStyle(
                    color: Color(0xFF8B98A9),
                    fontSize: 11,
                    fontWeight: FontWeight.w600)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 4),
            child: Text(
              _isolationSummary(status.appliedIsolation),
              style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 10.5,
                  fontFamily: 'monospace'),
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(10, 8, 10, 0),
            child: Text(
              'Limited read-only mode: the sandbox worker does not yet expose '
              'page fetch/timer/storage/navigation host bridges. Pages with '
              'those scripts automatically use the normal in-process engine.',
              style: TextStyle(color: Color(0xFF8B98A9), fontSize: 10.5),
            ),
          ),
        ],
      ),
    );
  }

  Widget _row(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 82,
            child: Text(label,
                style: const TextStyle(
                    color: Color(0xFF8B98A9), fontSize: 11.5)),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 11.5,
                  fontFamily: 'monospace'),
            ),
          ),
        ],
      ),
    );
  }
}

class _BrowserHomeState extends State<BrowserHome>
    with WidgetsBindingObserver {
  late final BrowserEngine _engine;
  late final EngineEventLoop _eventLoop;
  bool _appActive = true;
  final TextEditingController _urlController = TextEditingController();
  final TextEditingController _homeSearchController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  PlayerController? _player;
  String? _playerError;
  String? _playerSrc;
  EngineScene? _scene;
  _PageEntry? _loadedEntry;
  double _loadedWidth = 0;
  double _lastViewportWidth = -1.0;
  double _lastViewportHeight = -1.0;
  RealtimeBridge? _realtime;
  DynamicAssetLoader? _dynamicAssets;
  final _ScrollBridge _scrollBridge = _ScrollBridge();
  bool _drainingScrollRequests = false;

  final List<_Tab> _tabs = [];
  int _activeTab = 0;
  bool _loading = false;
  bool _readerMode = false;
  String? _translationText;
  String? _translationTargetName;
  String? _translationTargetCode;
  double _zoom = 1.0;
  final FocusNode _urlFocus = FocusNode();
  final GlobalKey _pageCaptureKey = GlobalKey();
  List<Map<String, String>> _bookmarks = [];
  List<Map<String, dynamic>> _historyLog = [];
  String _searchEngine = 'duckduckgo';
  List<Map<String, String>> _savedTabs = [];
  List<Map<String, String>> _passwords = [];
  List<Map<String, dynamic>> _extensions = [];
  List<SitePermission> _permissions = [];
  String _userAgent = '';
  String _homePageUrl = '';
  final Map<String, Future<Uint8List?>> _resourceCache = {};
  final Map<String, Future<LoadedPage?>> _frameCache = {};
  final Map<String, ui.Image> _bgImages = {};
  final Set<String> _bgImageLoading = {};
  final Set<String> _bgImageAttempted = {};
  final Set<String> _loadedWebFonts = {};
  String? _webFontEntryKey;
  int _fontEpoch = 0;
  int _bgImageEpoch = 0;
  bool _assetCheckScheduled = false;
  final List<Map<String, dynamic>> _networkLog = [];
  BrowserMcpHttpServer? _mcpServer;
  bool _mcpAllowEval = false;
  bool _mcpAllowNavigation = false;
  bool _mcpAllowInteraction = false;
  int? _highlightBoxId;
  _PageEntry? _autofilledEntry;
  int _savedActiveTab = 0;
  bool _secureRendererEnabled = false;
  bool _secureRendererRequireIsolation = false;
  late final SandboxUiController _sandbox;
  late final File _dataFile;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _engine = BrowserEngine.open();
    _eventLoop = EngineEventLoop(
      bridge: _BrowserEngineEventLoopBridge(_engine),
      pumpRequests: _pumpEngineRequestsTask,
      onTimersRan: _onEngineTimersRan,
      onError: _onEngineEventLoopError,
    );
    try {
      _player = PlayerController(resolveDemoVideo());
      _playerSrc = resolveDemoVideo();
    } catch (e) {
      _playerError = '$e';
    }
    final dataPath = Platform.environment['BROWSER_DATA'] ??
        '${Directory.current.path}/browser_data.json';
    _dataFile = File(dataPath);
    _loadData();
    _sandbox = widget.sandboxController ??
        SandboxUiController(
          requireIsolation: _secureRendererRequireIsolation,
          reuseRenderers: true,
        );
    _sandbox.setRequireIsolation(_secureRendererRequireIsolation);
    _registerExtensions();
    final defaultHome = _resolvedHomePageUrl();
    final defaultRestore = defaultHome == 'engine://home' ? null : defaultHome;
    if (_savedTabs.isNotEmpty) {
      for (final t in _savedTabs) {
        final url = (t['url'] ?? '').trim();
        final restore = (url.isEmpty || url == 'engine://home')
            ? defaultRestore
            : (_isInternalUrl(url) ? null : url);
        _tabs.add(_Tab(history: [_homeEntry()], restoreUrl: restore));
      }
      _activeTab = _savedActiveTab.clamp(0, _tabs.length - 1);
    } else {
      _tabs.add(_Tab(history: [_homeEntry()], restoreUrl: defaultRestore));
    }
    final startUrl = widget.initialUrl?.trim();
    if (startUrl != null && startUrl.isNotEmpty && !_isInternalUrl(startUrl)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _navigate(startUrl);
      });
    } else {
      final restore = _tab.restoreUrl;
      if (restore != null) {
        _tab.restoreUrl = null;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _navigate(restore);
        });
      }
    }
    if (_engine.supportsRealtimeApis) {
      _realtime = RealtimeBridge(
        scriptLoader: (url) async {
          final bytes = await PageLoader.fetchResource(
            _engine,
            url,
            kind: 'script',
            referer: _isInternalUrl(_entry.url) ? null : _entry.url,
            headers: _headersWithUserAgent(const {}),
          );
          if (bytes == null) return null;
          return utf8.decode(bytes, allowMalformed: true);
        },
        onLog: (message) {
          if (Platform.environment['BROWSER_DEBUG'] == '1') {
            stderr.writeln('[realtime] $message');
          }
        },
      );
      final entry = _entry;
      _realtime!.start(
        _engine,
        baseUrl: _isInternalUrl(entry.url)
            ? ''
            : (entry.baseUrl.isNotEmpty ? entry.baseUrl : entry.url),
        pageUrl: _isInternalUrl(entry.url) ? '' : entry.url,
      );
    }
    HardwareKeyboard.instance.addHandler(_onKeyEvent);
    _syncEventLoopActive();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    _appActive = state == AppLifecycleState.resumed;
    _syncEventLoopActive();
  }

  /// Keeps the cooperative engine loop paused when the app is backgrounded or
  /// when the active tab is an internal page with no live JS realm.
  void _syncEventLoopActive() {
    if (_eventLoop.isDisposed) return;
    if (_appActive) {
      _eventLoop.resume('lifecycle');
    } else {
      _eventLoop.pause('lifecycle');
    }
    if (_isHome || _sandboxSceneActive) {
      _eventLoop.pause('inactive');
      _eventLoop.cancelEngineTimer();
    } else {
      _eventLoop.resume('inactive');
    }
  }

  void _onEngineEventLoopError(Object error, StackTrace stack, String? label) {
    if (Platform.environment['BROWSER_DEBUG'] == '1') {
      stderr.writeln('[event-loop] ${label ?? 'task'} failed: $error');
    }
  }

  void _syncRealtimeContext({bool forceReset = false}) {
    final realtime = _realtime;
    if (realtime == null) return;
    final entry = _entry;
    if (_isInternalUrl(entry.url)) {
      realtime.updatePageContext(
          baseUrl: '', pageUrl: '', forceReset: forceReset);
      return;
    }
    final base = entry.baseUrl.isNotEmpty ? entry.baseUrl : entry.url;
    realtime.updatePageContext(
        baseUrl: base, pageUrl: entry.url, forceReset: forceReset);
  }

  void _disposeDynamicAssets() {
    _eventLoop.clearDynamicAssetPump();
    _dynamicAssets?.dispose();
    _dynamicAssets = null;
  }

  void _setupDynamicAssets(_PageEntry entry) {
    _disposeDynamicAssets();
    if (entry.error != null || _isInternalUrl(entry.url)) return;
    if (!_engine.supportsDynamicAssets) return;
    const pollInterval = Duration(milliseconds: 100);
    final loader = DynamicAssetLoader(
      engine: _engine,
      pageUrl: entry.baseUrl.isNotEmpty ? entry.baseUrl : entry.url,
      headers: _headersWithUserAgent(const {}),
      pollInterval: pollInterval,
      onLog: (message) {
        if (Platform.environment['BROWSER_DEBUG'] == '1') {
          stderr.writeln('[dynamic-asset] $message');
        }
      },
      onAssetResolved: _onDynamicAssetResolved,
    );
    _dynamicAssets = loader;
    // The event loop drives the periodic poll as a user-visible scheduler
    // task; the loader's own wall-clock Timer is disabled.
    loader.start(timer: false);
    _eventLoop.setDynamicAssetPump(
      _pumpDynamicAssetsTask,
      interval: pollInterval,
    );
  }

  void _pumpDynamicAssets() {
    _eventLoop.requestDynamicAssetPump();
  }

  Future<int> _pumpDynamicAssetsTask() async {
    final loader = _dynamicAssets;
    if (loader == null || loader.isDisposed) return 0;
    final before = loader.resolved;
    await loader.pump();
    if (!mounted) return 0;
    final delta = loader.resolved - before;
    return delta > 0 ? delta : 0;
  }

  void _onDynamicAssetResolved() {
    if (!mounted || _sandboxSceneActive) return;
    final scene = _engine.sceneJson();
    setState(() => _scene = scene);
    _drainEngineScrollRequests();
    _flushEngineNavigations();
    _pumpEngineRequests();
    _pumpDynamicAssets();
    _scheduleEngineTimer();
    unawaited(_realtime?.pumpOnce() ?? Future.value());
  }

  bool _onKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (!mounted) return false;
    // Do not hijack keys while a modal sheet/dialog route is on top; let that
    // route handle Escape and traversal on its own.
    if (ModalRoute.of(context)?.isCurrent == false) return false;
    final hw = HardwareKeyboard.instance;
    final ctrl = hw.isControlPressed || hw.isMetaPressed;
    final alt = hw.isAltPressed;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      var handled = false;
      if (_urlFocus.hasFocus) {
        _urlFocus.unfocus();
        handled = true;
      } else if (FocusManager.instance.primaryFocus != null) {
        FocusManager.instance.primaryFocus!.unfocus();
        handled = true;
      }
      if (_highlightBoxId != null) {
        setState(() => _highlightBoxId = null);
        handled = true;
      }
      return handled;
    }
    if (ctrl && key == LogicalKeyboardKey.keyF) {
      _showFindSheet();
      return true;
    }
    if (ctrl && key == LogicalKeyboardKey.keyD) {
      _bookmarkCurrent();
      return true;
    }
    if (ctrl && key == LogicalKeyboardKey.keyP) {
      _printToPdf();
      return true;
    }
    if (ctrl &&
        (key == LogicalKeyboardKey.equal ||
            key == LogicalKeyboardKey.add ||
            key == LogicalKeyboardKey.numpadAdd)) {
      _setZoom(_zoom + 0.1);
      return true;
    }
    if (ctrl &&
        (key == LogicalKeyboardKey.minus ||
            key == LogicalKeyboardKey.numpadSubtract)) {
      _setZoom(_zoom - 0.1);
      return true;
    }
    if (ctrl &&
        (key == LogicalKeyboardKey.digit0 ||
            key == LogicalKeyboardKey.numpad0)) {
      _setZoom(1.0);
      return true;
    }
    if (ctrl && key == LogicalKeyboardKey.keyL) {
      _urlFocus.requestFocus();
      _urlController.selection = TextSelection(
          baseOffset: 0, extentOffset: _urlController.text.length);
      return true;
    }
    if ((ctrl && key == LogicalKeyboardKey.keyR) ||
        key == LogicalKeyboardKey.f5) {
      _reload();
      return true;
    }
    if (ctrl && key == LogicalKeyboardKey.keyT) {
      _newTab();
      return true;
    }
    if (ctrl && key == LogicalKeyboardKey.keyW) {
      _closeTab(_activeTab);
      return true;
    }
    if (alt && key == LogicalKeyboardKey.arrowLeft) {
      _goBack();
      return true;
    }
    if (alt && key == LogicalKeyboardKey.arrowRight) {
      _goForward();
      return true;
    }
    return false;
  }

  void _setZoom(double z) {
    final next = (z.clamp(0.5, 2.0) * 100).round() / 100;
    if ((next - _zoom).abs() < 0.001) return;
    setState(() => _zoom = next);
    _saveData();
    _snack('Zoom ${(next * 100).round()}%');
  }

  void _loadData() {
    try {
      if (!_dataFile.existsSync()) return;
      final data =
          jsonDecode(_dataFile.readAsStringSync()) as Map<String, dynamic>;
      _bookmarks = ((data['bookmarks'] as List?) ?? const [])
          .map((e) =>
              Map<String, String>.from((e as Map).cast<String, dynamic>()))
          .toList();
      _historyLog = ((data['history'] as List?) ?? const [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      _searchEngine = (data['searchEngine'] as String?) ?? 'duckduckgo';
      _zoom = ((data['zoom'] as num?)?.toDouble() ?? 1.0).clamp(0.5, 2.0);
      _savedTabs = ((data['tabs'] as List?) ?? const [])
          .map((e) =>
              Map<String, String>.from((e as Map).cast<String, dynamic>()))
          .toList();
      _savedActiveTab = (data['activeTab'] as num?)?.toInt() ?? 0;
      _passwords = ((data['passwords'] as List?) ?? const [])
          .map((e) =>
              Map<String, String>.from((e as Map).cast<String, dynamic>()))
          .toList();
      if (data.containsKey('extensions')) {
        _extensions = ((data['extensions'] as List?) ?? const [])
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
      } else {
        _extensions = _defaultInstalledExtensions();
      }
      _permissions = sitePermissionsFromJson(data['permissions']);
      _userAgent = (data['userAgent'] as String?)?.trim() ?? '';
      _homePageUrl = (data['homePageUrl'] as String?)?.trim() ?? '';
      _secureRendererEnabled = data['secureRendererEnabled'] == true;
      _secureRendererRequireIsolation =
          data['secureRendererRequireIsolation'] == true;
      final cookies = ((data['cookies'] as List?) ?? const []);
      for (final line in cookies) {
        _engine.loadCookieLine('$line');
      }
    } catch (_) {}
  }

  void _saveData() {
    try {
      final cookies = _engine
          .cookieLines()
          .split('\n')
          .where((l) => l.trim().isNotEmpty)
          .toList();
      final savedTabs = <Map<String, String>>[];
      var activeSaved = 0;
      for (var i = 0; i < _tabs.length; i++) {
        final t = _tabs[i];
        if (t.incognito) continue;
        final url = (t.page.url == 'engine://home' && t.restoreUrl != null)
            ? t.restoreUrl!
            : t.page.url;
        if (identical(t, _tab)) activeSaved = savedTabs.length;
        savedTabs.add({
          'url': url,
          'title': t.page.title,
        });
      }
      _dataFile.writeAsStringSync(jsonEncode({
        'bookmarks': _bookmarks,
        'history': _historyLog,
        'cookies': cookies,
        'searchEngine': _searchEngine,
        'zoom': _zoom,
        'tabs': savedTabs,
        'activeTab': activeSaved,
        'passwords': _passwords,
        'extensions': _extensions,
        'permissions': sitePermissionsToJson(_permissions),
        'userAgent': _userAgent,
        'homePageUrl': _homePageUrl,
        'secureRendererEnabled': _secureRendererEnabled,
        'secureRendererRequireIsolation': _secureRendererRequireIsolation,
      }));
    } catch (_) {}
  }

  _Tab get _tab => _tabs[_activeTab];
  _PageEntry get _entry => _tab.page;
  bool get _isHome => _entry.url == 'engine://home';
  bool get _sandboxSceneActive =>
      _loadedEntry != null &&
      identical(_loadedEntry, _entry) &&
      _loadedEntry!.sandboxScene != null;

  String _urlFieldText(_PageEntry entry) =>
      entry.url == 'engine://home' ? '' : entry.url;

  /// Custom headers merged into every page/frame/resource request. An empty
  /// [_userAgent] leaves PageLoader's built-in User-Agent in place.
  Map<String, String> _headersWithUserAgent(Map<String, String> headers) {
    if (_userAgent.isEmpty) return headers;
    final hasUserAgent =
        headers.keys.any((k) => k.toLowerCase() == 'user-agent');
    if (hasUserAgent) return headers;
    return {...headers, 'User-Agent': _userAgent};
  }

  /// Resolves the configured home page. Empty means the built-in New Tab page.
  String _resolvedHomePageUrl() {
    final raw = _homePageUrl.trim();
    if (raw.isEmpty) return 'engine://home';
    final lower = raw.toLowerCase();
    if (lower == 'engine://home' || lower == 'engine://demo') return lower;
    if (lower.startsWith('http://') || lower.startsWith('https://')) return raw;
    return 'https://$raw';
  }

  /// Returns a normalized home page URL, or `null` when [raw] is invalid.
  /// Empty input means the default `engine://home`.
  String? _normalizeHomePageInput(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return '';
    final lower = s.toLowerCase();
    if (lower == 'engine://home' || lower == 'engine://demo') return lower;
    final candidate =
        (lower.startsWith('http://') || lower.startsWith('https://'))
            ? s
            : 'https://$s';
    final uri = Uri.tryParse(candidate);
    if (uri == null ||
        uri.host.isEmpty ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      return null;
    }
    return candidate;
  }

  void _goHome() {
    _navigate(_resolvedHomePageUrl());
  }

  /// Origin used by Settings → "Test permission prompt".
  String _permissionPromptOrigin() {
    final entryUrl = _entry.url;
    if (!_isInternalUrl(entryUrl)) {
      final origin = normalizePermissionOrigin(entryUrl);
      if (origin.isNotEmpty) return origin;
    }
    return 'https://example.com';
  }

  /// Opens any in-page `<video src>` through the same Rust/FFmpeg player.
  /// Local demo clips and remote HTTP(S) media both go through this path;
  /// switching sources replaces the single shared player instance.
  Future<Uint8List?> _loadResource(String url, String kind) {
    if (_resourceCache.length > 160) _resourceCache.clear();
    final key = '$kind|$url';
    return _resourceCache.putIfAbsent(
        key,
        () => PageLoader.fetchResource(
              _engine,
              url,
              kind: kind,
              referer: _entry.url,
              headers: _headersWithUserAgent(const {}),
            ));
  }

  Future<LoadedPage?> _loadFrame(String url, {bool isolated = false}) {
    if (isolated) return _loadIsolatedFrame(url);
    if (_frameCache.length > 24) _frameCache.clear();
    return _frameCache.putIfAbsent(url, () async {
      try {
        return await PageLoader.fetch(
          _engine,
          url,
          headers: _headersWithUserAgent(const {}),
        );
      } catch (_) {
        return null;
      }
    });
  }

  /// Loads a sandboxed frame that lacks `allow-same-origin` using a throwaway
  /// engine/cookie jar so it behaves as an opaque origin and shares neither
  /// cookies nor the parent frame cache.
  Future<LoadedPage?> _loadIsolatedFrame(String url) async {
    final headers = _headersWithUserAgent(const {});
    BrowserEngine? temp;
    try {
      temp = BrowserEngine.open();
      return await PageLoader.fetch(temp, url, headers: headers);
    } catch (_) {
      return null;
    } finally {
      temp?.dispose();
    }
  }

  void _logNetwork({
    required String url,
    required String method,
    required int status,
    required int ms,
    required int size,
    required String type,
    String? error,
  }) {
    if (!mounted) return;
    setState(() {
      _networkLog.insert(0, {
        'url': url,
        'method': method,
        'status': status,
        'ms': ms,
        'size': size,
        'type': type,
        'time': DateTime.now().toIso8601String(),
        if (error != null) 'error': error,
      });
      if (_networkLog.length > 120) {
        _networkLog.removeRange(120, _networkLog.length);
      }
    });
  }

  void _openVideo(String baseUrl, String src, {required bool isDemo}) {
    final source = _resolveMediaSource(baseUrl, src, isDemo: isDemo);
    if (source == null) {
      setState(() {
        _player?.dispose();
        _player = null;
        _playerSrc = src;
        _playerError = 'Unsupported video source: $src';
      });
      return;
    }
    if (_player != null && _playerSrc == source) return;
    _player?.dispose();
    _player = null;
    try {
      _player = PlayerController(source);
      _playerError = null;
    } catch (e) {
      _playerError = '$e';
    }
    _playerSrc = source;
    setState(() {});
  }

  /// Drains JS-originated scroll requests (`scrollTop`/`scrollLeft` setters,
  /// `scrollTo`/`scrollBy`, `scrollIntoView`) into the active composited page.
  /// Re-entrant invocations while a request handler triggers another scroll
  /// are ignored; loops are bounded per call.
  void _drainEngineScrollRequests() {
    if (_drainingScrollRequests || !mounted || _isHome) return;
    _drainingScrollRequests = true;
    try {
      for (var round = 0; round < 8; round++) {
        if (!_scrollBridge.drain()) break;
      }
    } finally {
      _drainingScrollRequests = false;
    }
  }

  /// Re-reads the scene after a JS/input interaction without re-running the
  /// page scripts, then follows any navigation the interaction requested.
  void _refreshEngineScene() {
    if (!mounted || _sandboxSceneActive) return;
    final scene = _engine.sceneJson();
    setState(() => _scene = scene);
    _drainEngineScrollRequests();
    _flushEngineNavigations();
    _pumpEngineRequests();
    _pumpDynamicAssets();
    _scheduleEngineTimer();
    unawaited(_realtime?.pumpOnce() ?? Future.value());
  }

  void _scheduleEngineNavigationCheck() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncEventLoopActive();
      if (_sandboxSceneActive) return;
      _drainEngineScrollRequests();
      _flushEngineNavigations();
      _maybeAutofill();
      _pumpEngineRequests();
      _pumpDynamicAssets();
      _scheduleEngineTimer();
      unawaited(_realtime?.pumpOnce() ?? Future.value());
    });
  }

  /// Synchronizes the scheduler-driven timer poll with the earliest pending
  /// engine `setTimeout` / `setInterval` callback.
  void _scheduleEngineTimer() {
    if (!mounted || _isHome || _sandboxSceneActive) {
      _eventLoop.cancelEngineTimer();
      return;
    }
    _eventLoop.scheduleEngineTimer();
  }

  void _onEngineTimersRan(int ran) {
    if (!mounted || _isHome || _sandboxSceneActive) return;
    if (ran > 0) {
      final scene = _engine.sceneJson();
      setState(() => _scene = scene);
      _drainEngineScrollRequests();
      _flushEngineNavigations();
    }
  }

  /// Queues a coalesced user-blocking fetch/XHR pump on the event loop.
  void _pumpEngineRequests() {
    _eventLoop.requestRequestPump();
  }

  /// Performs pending `fetch()`/`XMLHttpRequest` requests queued by page
  /// scripts through the shell's HTTP stack, feeds the responses back into the
  /// JS realm and repaints the scene. Loops for chained requests. Returns the
  /// number of requests handled for event-loop metrics.
  Future<int> _pumpEngineRequestsTask() async {
    if (!mounted || _sandboxSceneActive) return 0;
    var handled = 0;
    for (var round = 0; round < 16; round++) {
      if (!mounted || _isHome) break;
      final raw = _engine.jsDrainRequests();
      if (raw.isEmpty) break;
      List<dynamic> reqs;
      try {
        reqs = jsonDecode(raw) as List<dynamic>;
      } catch (_) {
        break;
      }
      if (reqs.isEmpty) break;
      final entry = _entry;
      final base = entry.baseUrl.isNotEmpty ? entry.baseUrl : entry.url;
      for (final item in reqs) {
        if (item is! Map) continue;
        handled++;
        final id = (item['id'] as num?)?.toInt() ?? 0;
        final rawUrl = '${item['url'] ?? ''}'.trim();
        final method = '${item['method'] ?? 'GET'}'.toUpperCase();
        final body = '${item['body'] ?? ''}';
        final resolved = _resolveUrl(base, rawUrl);
        if (resolved == null || _engine.shouldBlock(resolved, 'xhr')) {
          _engine.jsResolveRequest(id, 0, '',
              error: 'Blocked by extension rule or invalid URL');
          _logNetwork(
            url: rawUrl,
            method: method,
            status: 0,
            ms: 0,
            size: 0,
            type: 'fetch',
            error: 'blocked',
          );
          continue;
        }
        final reqSw = Stopwatch()..start();
        try {
          final headers = <String, String>{};
          final h = item['headers'];
          if (h is Map) {
            h.forEach((k, v) => headers['$k'] = '$v');
          }
          final requestHeaders = _headersWithUserAgent(headers);
          final res = await PageLoader.send(
            _engine,
            resolved,
            method: method,
            body: method == 'GET' ? null : body,
            headers: requestHeaders,
          );
          _engine.jsResolveRequest(id, res.status, res.body);
          _logNetwork(
            url: res.url,
            method: method,
            status: res.status,
            ms: reqSw.elapsedMilliseconds,
            size: res.body.length,
            type: 'fetch',
          );
        } catch (e) {
          _engine.jsResolveRequest(id, 0, '', error: '$e');
          _logNetwork(
            url: resolved,
            method: method,
            status: 0,
            ms: reqSw.elapsedMilliseconds,
            size: 0,
            type: 'fetch',
            error: '$e',
          );
        }
      }
      if (!mounted) return handled;
      setState(() => _scene = _engine.sceneJson());
      _drainEngineScrollRequests();
    }
    if (!mounted) return handled;
    _drainEngineScrollRequests();
    _flushEngineNavigations();
    _eventLoop.scheduleBackground(() {
      if (mounted) _saveData();
    }, label: 'engine.save');
    return handled;
  }

  void _flushEngineNavigations() {
    if (!mounted || _isHome) return;
    final raw = _engine.jsDrainNavigations();
    final rawSubs = _engine.jsDrainSubmissions();
    final entry = _entry;
    final base = entry.baseUrl.isNotEmpty ? entry.baseUrl : entry.url;
    // A queued POST submission takes precedence over GET navigations.
    String? postTarget;
    String? postBody;
    String? postType;
    List<Map<String, String>>? postMultipartFields;
    List<Map<String, String>>? postMultipartFiles;
    if (rawSubs.isNotEmpty) {
      try {
        final subs = jsonDecode(rawSubs) as List<dynamic>;
        for (final item in subs) {
          if (item is! Map) continue;
          final rawUrl = '${item['url'] ?? ''}'.trim();
          if (rawUrl.isEmpty) continue;
          final resolved = _resolveUrl(base, rawUrl);
          if (resolved == null) continue;
          final enctype =
              '${item['enctype'] ?? 'application/x-www-form-urlencoded'}';
          final lower = enctype.toLowerCase();
          final isMultipart =
              lower.startsWith('multipart/form-data') || item['files'] is List;
          postTarget = resolved;
          if (isMultipart) {
            postBody = null;
            postType = 'multipart/form-data';
            postMultipartFields = _formStringMapList(item['fields']);
            postMultipartFiles = _formStringMapList(item['files']);
          } else {
            postBody = '${item['body'] ?? ''}';
            postType = enctype;
            postMultipartFields = null;
            postMultipartFiles = null;
          }
        }
      } catch (_) {}
    }
    if (postTarget != null) {
      _navigate(
        postTarget,
        postBody: postBody,
        postContentType: postType,
        multipartFields: postMultipartFields,
        multipartFiles: postMultipartFiles,
      );
      return;
    }
    if (raw.isEmpty) return;
    List<dynamic> list;
    try {
      list = jsonDecode(raw) as List<dynamic>;
    } catch (_) {
      return;
    }
    String? target;
    for (final item in list) {
      final nav = '$item'.trim();
      if (nav.isEmpty || nav.startsWith('#') || nav.startsWith('javascript:'))
        continue;
      final resolved = _resolveUrl(base, nav);
      if (resolved != null) target = resolved;
    }
    if (target != null && target != entry.url) {
      _navigate(target);
    }
  }

  String _siteHost() {
    final u = Uri.tryParse(_entry.url);
    return u?.host ?? '';
  }

  (SceneBox?, SceneBox?) _credentialFields() {
    final boxes = _scene?.boxes ?? const <SceneBox>[];
    final pass = boxes
        .where((b) => b.kind == 'input' && b.inputType == 'password')
        .toList();
    if (pass.isEmpty) return (null, null);
    final p = pass.first;
    SceneBox? user;
    for (final b in boxes) {
      if (b.kind != 'input' || b.domId == p.domId) continue;
      if (b.inputType == 'text' ||
          b.inputType == 'email' ||
          b.inputType == 'tel' ||
          b.inputType == 'search' ||
          b.inputType == 'number') {
        // Prefer the closest preceding text/email field before the password.
        if (b.y <= p.y + 4 && (user == null || b.y > user.y)) {
          user = b;
        } else if (user == null) {
          user = b;
        }
      }
    }
    return (user, p);
  }

  void _maybeAutofill() {
    if (_isHome ||
        _scene == null ||
        identical(_autofilledEntry, _loadedEntry)) {
      return;
    }
    _autofilledEntry = _loadedEntry;
    final host = _siteHost();
    if (host.isEmpty) return;
    final (userBox, passBox) = _credentialFields();
    if (passBox == null) return;
    Map<String, String>? cred;
    for (final c in _passwords) {
      if (c['host'] == host) {
        cred = c;
        break;
      }
    }
    if (cred == null) return;
    var changed = false;
    if (userBox != null &&
        userBox.value.isEmpty &&
        (cred['username'] ?? '').isNotEmpty) {
      _engine.jsSetValue(userBox.domId, cred['username']!);
      changed = true;
    }
    if (passBox.value.isEmpty && (cred['password'] ?? '').isNotEmpty) {
      _engine.jsSetValue(passBox.domId, cred['password']!);
      changed = true;
    }
    if (changed) {
      final scene = _engine.sceneJson();
      if (mounted) setState(() => _scene = scene);
      _snack('Autofilled saved password for $host');
    }
  }

  void _maybeSaveCredentials() {
    if (_isHome || _scene == null) return;
    final host = _siteHost();
    if (host.isEmpty) return;
    final (userBox, passBox) = _credentialFields();
    final pass = passBox?.value ?? '';
    if (pass.isEmpty) return;
    final username = userBox?.value ?? '';
    final existing = _passwords.indexWhere(
        (c) => c['host'] == host && (c['username'] ?? '') == username);
    setState(() {
      if (existing >= 0) {
        _passwords[existing]['password'] = pass;
      } else {
        _passwords.insert(0, {
          'host': host,
          'username': username,
          'password': pass,
        });
        if (_passwords.length > 100)
          _passwords.removeRange(100, _passwords.length);
      }
    });
    _saveData();
    _snack('Password saved for $host');
  }

  void _exportBookmarks() {
    try {
      final dir = Directory.current;
      final jsonFile = File('${dir.path}/bookmarks_export.json');
      final htmlFile = File('${dir.path}/bookmarks_export.html');
      jsonFile.writeAsStringSync(jsonEncode(_bookmarks));
      final buf =
          StringBuffer('<!doctype html><html><head><meta charset="utf-8">'
              '<title>Rust Browser bookmarks</title></head><body>\n');
      for (final b in _bookmarks) {
        final url = (b['url'] ?? '').replaceAll('"', '&quot;');
        final title = (b['title'] ?? url)
            .replaceAll('&', '&amp;')
            .replaceAll('<', '&lt;')
            .replaceAll('>', '&gt;');
        buf.writeln('<a href="$url">$title</a><br>');
      }
      buf.writeln('</body></html>');
      htmlFile.writeAsStringSync(buf.toString());
      _snack(
          'Exported ${_bookmarks.length} bookmarks → ${htmlFile.path} / ${jsonFile.path}');
    } catch (e) {
      _snack('Bookmark export failed: $e');
    }
  }

  Future<void> _importBookmarks() async {
    final controller = TextEditingController(
        text: '${Directory.current.path}/bookmarks_export.html');
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: const Color(0xFF11161D),
          title: const Text('Import bookmarks',
              style: TextStyle(color: Colors.white, fontSize: 16)),
          content: TextField(
            controller: controller,
            style: const TextStyle(color: Colors.white, fontSize: 12.5),
            decoration: const InputDecoration(
              labelText: 'File path (.html or .json)',
              labelStyle: TextStyle(color: Color(0xFF8B98A9), fontSize: 12),
              hintText: '/path/to/bookmarks.html or bookmarks_export.json',
              hintStyle: TextStyle(color: Colors.white38, fontSize: 11),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () async {
                final path = controller.text.trim();
                Navigator.pop(ctx);
                await _importBookmarksFromPath(path);
              },
              child: const Text('Import'),
            ),
          ],
        );
      },
    );
    controller.dispose();
  }

  Future<void> _importBookmarksFromPath(String path) async {
    if (path.isEmpty) {
      _snack('Enter a bookmark file path');
      return;
    }
    try {
      final file = File(path);
      if (!file.existsSync()) {
        _snack('File not found: $path');
        return;
      }
      final text = file.readAsStringSync();
      final parsed = <Map<String, String>>[];
      final trimmed = text.trimLeft();
      if (trimmed.startsWith('[')) {
        final list = jsonDecode(text) as List<dynamic>;
        for (final e in list) {
          if (e is Map && (e['url'] ?? '').toString().trim().isNotEmpty) {
            parsed.add({
              'url': '${e['url']}'.trim(),
              'title': '${e['title'] ?? e['url']}'.trim(),
            });
          }
        }
      } else {
        final re = RegExp(
            r'''<a\b[^>]*href\s*=\s*["']([^"']+)["'][^>]*>([\s\S]*?)</a>''',
            caseSensitive: false);
        for (final m in re.allMatches(text)) {
          final url = m.group(1)!.trim();
          var title = m.group(2)!.replaceAll(RegExp(r'<[^>]+>'), '').trim();
          if (title.isEmpty) title = url;
          if (url.startsWith('javascript:') || url.startsWith('#')) continue;
          parsed.add({'url': url, 'title': _decodeHtmlEntities(title)});
        }
      }
      var added = 0;
      setState(() {
        for (final b in parsed) {
          if (_bookmarks.any((old) => old['url'] == b['url'])) continue;
          _bookmarks.add(b);
          added++;
        }
      });
      _saveData();
      _snack('Imported $added bookmarks (${parsed.length} found)');
    } catch (e) {
      _snack('Bookmark import failed: $e');
    }
  }

  String _decodeHtmlEntities(String input) => input
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'");

  Future<void> _showPasswordsSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return StatefulBuilder(builder: (ctx, setSheetState) {
          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.55,
            minChildSize: 0.3,
            maxChildSize: 0.9,
            builder: (_, controller) {
              return ListView(
                controller: controller,
                padding: const EdgeInsets.only(bottom: 18),
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      margin: const EdgeInsets.only(top: 10, bottom: 10),
                      decoration: BoxDecoration(
                          color: Colors.white24,
                          borderRadius: BorderRadius.circular(2)),
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 4, 16, 2),
                    child: Text('Saved passwords',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.w700)),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 2, 16, 8),
                    child: Text(
                        'Stored locally in browser_data.json (not encrypted)',
                        style: TextStyle(
                            color: Color(0xFF8B98A9), fontSize: 11.5)),
                  ),
                  if (_passwords.isEmpty)
                    const Padding(
                      padding: EdgeInsets.fromLTRB(16, 12, 16, 12),
                      child: Text(
                          'No saved passwords yet. Submit a login form to save one.',
                          style: TextStyle(
                              color: Color(0xFF8B98A9), fontSize: 12.5)),
                    )
                  else
                    for (var i = 0; i < _passwords.length; i++)
                      ListTile(
                        dense: true,
                        leading: const Icon(Icons.key_rounded,
                            color: Colors.white70, size: 20),
                        title: Text(
                            '${_passwords[i]['host']} · ${_passwords[i]['username'] ?? ''}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 13)),
                        subtitle: const Text('••••••••',
                            style: TextStyle(
                                color: Color(0xFF8B98A9), fontSize: 11)),
                        trailing: IconButton(
                          icon: const Icon(Icons.delete_outline_rounded,
                              color: Colors.white54, size: 18),
                          onPressed: () {
                            setState(() => _passwords.removeAt(i));
                            _saveData();
                            setSheetState(() {});
                          },
                        ),
                      ),
                ],
              );
            },
          );
        });
      },
    );
  }

  void _onEngineClick(int domId) {
    if (_sandboxSceneActive) return;
    _maybeSaveCredentials();
    _engine.jsClick(domId);
    _refreshEngineScene();
  }

  void _onEngineValue(int domId, String value) {
    if (_sandboxSceneActive) return;
    _engine.jsSetValue(domId, value);
    _refreshEngineScene();
  }

  void _onEngineSubmitForm(int domId) {
    if (_sandboxSceneActive) return;
    _maybeSaveCredentials();
    _engine.jsSubmitForm(domId);
    _flushEngineNavigations();
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKeyEvent);
    WidgetsBinding.instance.removeObserver(this);
    _disposeDynamicAssets();
    _realtime?.dispose();
    _realtime = null;
    _eventLoop.dispose();
    if (Platform.environment['BROWSER_DEBUG'] == '1') {
      try {
        stderr.writeln(
            '[event-loop] ${jsonEncode(_eventLoop.metrics.toJson())}');
      } catch (_) {}
    }
    _urlFocus.dispose();
    _player?.dispose();
    _scrollBridge.clear();
    _scrollController.dispose();
    _urlController.dispose();
    _homeSearchController.dispose();
    final mcp = _mcpServer;
    _mcpServer = null;
    if (mcp != null) {
      unawaited(mcp.stop().whenComplete(mcp.server.session.close));
    }
    unawaited(_sandbox.dispose());
    _engine.dispose();
    super.dispose();
  }

  void _snack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    messenger.showSnackBar(SnackBar(
      content: Semantics(
        liveRegion: true,
        label: message,
        excludeSemantics: true,
        child: Text(message,
            style: const TextStyle(color: Colors.white, fontSize: 12.5)),
      ),
      backgroundColor: const Color(0xFF1B2430),
      behavior: SnackBarBehavior.floating,
      duration: const Duration(seconds: 3),
    ));
  }

  void _onSubmit(String raw) {
    final input = raw.trim();
    if (input.isEmpty) return;
    _navigate(input);
  }

  void _onHomeSearch(String raw) {
    final input = raw.trim();
    if (input.isEmpty) return;
    _homeSearchController.clear();
    _navigate(input);
  }

  String _normalizeUrl(String input) {
    final s = input.trim();
    if (_isInternalUrl(s) ||
        s.startsWith('http://') ||
        s.startsWith('https://')) {
      return s;
    }
    if (s.contains(' ') || !s.contains('.')) {
      final q = Uri.encodeQueryComponent(s);
      switch (_searchEngine) {
        case 'google':
          return 'https://www.google.com/search?q=$q';
        case 'bing':
          return 'https://www.bing.com/search?q=$q';
        case 'brave':
          return 'https://search.brave.com/search?q=$q';
        case 'duckduckgo':
        default:
          return 'https://html.duckduckgo.com/html/?q=$q';
      }
    }
    return 'https://$s';
  }

  Future<void> _navigate(
    String raw, {
    bool replace = false,
    String? postBody,
    String? postContentType,
    List<Map<String, String>>? multipartFields,
    List<Map<String, String>>? multipartFiles,
  }) async {
    final isPost =
        postBody != null || multipartFields != null || multipartFiles != null;
    final effectivePostType = isPost
        ? (postContentType ??
            ((multipartFields != null || multipartFiles != null)
                ? 'multipart/form-data'
                : null))
        : null;
    final tab = _tab;
    final url = _normalizeUrl(raw);
    tab.restoreUrl = null;
    if (_readerMode) _readerMode = false;
    if (_translationText != null) _translationText = null;
    if (_isInternalUrl(url)) {
      if (!replace && tab.page.url == url) {
        _afterEntryChange(tab);
        return;
      }
      final internal = url == 'engine://home' ? _homeEntry() : _demoEntry();
      if (replace && tab.history.isNotEmpty) {
        tab.history[tab.index] = internal;
      } else {
        if (tab.history.length > tab.index + 1) {
          tab.history.removeRange(tab.index + 1, tab.history.length);
        }
        tab.history.add(internal);
        tab.index = tab.history.length - 1;
      }
      if (url == 'engine://home') _homeSearchController.clear();
      _afterEntryChange(tab);
      return;
    }
    if (_engine.shouldBlock(url, 'document')) {
      _snack('Blocked by engine extension rule: $url');
      _urlController.text = _urlFieldText(tab.page);
      return;
    }
    _sandbox.cancel();
    setState(() => _loading = true);
    _PageEntry entry;
    String? sandboxFallbackReason;
    final navSw = Stopwatch()..start();
    final debug = Platform.environment['BROWSER_DEBUG'] == '1';
    if (debug) stderr.writeln('[nav] start $url');
    try {
      final loaded = await PageLoader.fetch(
        _engine,
        url,
        method: isPost ? 'POST' : 'GET',
        body: isPost ? postBody : null,
        contentType: isPost ? effectivePostType : null,
        multipartFields: multipartFields,
        multipartFiles: multipartFiles,
        headers: _headersWithUserAgent(const {}),
      );
      EngineScene? sandboxScene;
      if (_secureRendererEnabled) {
        if (SandboxUiController.htmlRequiresHostBridge(loaded.html)) {
          sandboxFallbackReason = 'page requires JS host bridge';
        } else {
          final size = mounted ? MediaQuery.maybeSizeOf(context) : null;
          final logicalWidth = (size?.width ?? 800) / _zoom;
          final logicalHeight = (size?.height ?? 844) / _zoom;
          final rendered = await _sandbox.renderToScene(
            loaded.html,
            url: loaded.finalUrl,
            width: logicalWidth.isFinite && logicalWidth > 0
                ? logicalWidth
                : 800,
            viewportHeight: logicalHeight.isFinite && logicalHeight > 0
                ? logicalHeight
                : 844,
            css: loaded.css,
          );
          if (rendered.ok && rendered.scene != null) {
            sandboxScene = rendered.scene;
          } else {
            sandboxFallbackReason = rendered.error ?? 'Sandbox unavailable';
          }
        }
      }
      entry = _PageEntry(
        url: loaded.finalUrl,
        title: loaded.title,
        html: loaded.html,
        css: loaded.css,
        baseUrl: loaded.baseUrl.isNotEmpty ? loaded.baseUrl : loaded.finalUrl,
        postBody: postBody,
        postContentType: effectivePostType,
        postMultipartFields: multipartFields,
        postMultipartFiles: multipartFiles,
        modules: loaded.modules,
        sandboxScene: sandboxScene,
        sandboxFallbackReason: sandboxFallbackReason,
      );
      if (debug)
        stderr.writeln(
            '[nav] loaded title="${entry.title}" html=${entry.html.length} css=${entry.css.length}');
      _logNetwork(
        url: loaded.finalUrl,
        method: isPost ? 'POST' : 'GET',
        status: loaded.statusCode,
        ms: navSw.elapsedMilliseconds,
        size: loaded.html.length + loaded.css.length,
        type: 'document',
      );
      _recordHistory(entry, tab);
    } catch (e) {
      entry = _PageEntry(
        url: url,
        title: 'Load failed',
        html: '',
        baseUrl: url,
        error: '$e',
        postBody: postBody,
        postContentType: effectivePostType,
        postMultipartFields: multipartFields,
        postMultipartFiles: multipartFiles,
      );
      _logNetwork(
        url: url,
        method: isPost ? 'POST' : 'GET',
        status: 0,
        ms: navSw.elapsedMilliseconds,
        size: 0,
        type: 'document',
        error: '$e',
      );
      _snack('Load failed: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
    if (replace && tab.history.isNotEmpty) {
      tab.history[tab.index] = entry;
    } else {
      if (tab.history.length > tab.index + 1) {
        tab.history.removeRange(tab.index + 1, tab.history.length);
      }
      tab.history.add(entry);
      tab.index = tab.history.length - 1;
    }
    _afterEntryChange(tab);
    if (sandboxFallbackReason != null &&
        _secureRendererEnabled &&
        mounted &&
        identical(tab, _tab)) {
      _snack('Sandbox unavailable — using in-process renderer');
    }
  }

  void _loadEntryWebFonts(_PageEntry entry) {
    final key = '${entry.url}|${entry.baseUrl}|${entry.css.length}:${entry.css.hashCode}';
    if (_webFontEntryKey == key) return;
    _webFontEntryKey = key;
    if (entry.url == 'engine://home' || entry.url == 'engine://demo') return;
    final css = '${entry.css}\n${inlineStyleCssFromHtml(entry.html)}';
    if (!css.toLowerCase().contains('@font-face')) return;
    final faces = parseFontFaces(css, entry.baseUrl);
    if (faces.isEmpty) return;
    unawaited(loadWebFonts(
      faces: faces,
      fetch: (url, kind) => _loadResource(url, kind),
      loadedKeys: _loadedWebFonts,
      onLoaded: () {
        if (mounted) {
          setState(() {
            _fontEpoch++;
          });
        }
      },
    ));
  }

  bool _sceneHasRemoteAssets(EngineScene scene) {
    for (final b in scene.boxes) {
      if (b.bgImage != null && b.bgImage!.trim().isNotEmpty) return true;
      if (b.canvasCommands.isNotEmpty &&
          collectCanvasImageUrls(b.canvasCommands).isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  void _scheduleSceneAssets(_PageEntry entry, EngineScene scene) {
    if (!_sceneHasRemoteAssets(scene) || _assetCheckScheduled) return;
    _assetCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _assetCheckScheduled = false;
      if (!mounted) return;
      _loadSceneBackgroundImages(entry, scene);
    });
  }

  void _loadSceneBackgroundImages(_PageEntry entry, EngineScene scene) {
    void requestLoad(String raw) {
      if (raw.isEmpty) return;
      final String url;
      if (raw.toLowerCase().startsWith('data:')) {
        url = raw;
      } else {
        url = _resolveUrl(entry.baseUrl, raw) ?? raw;
      }
      if (url.isEmpty) return;
      if (_bgImages.containsKey(url) ||
          _bgImageLoading.contains(url) ||
          _bgImageAttempted.contains(url)) {
        return;
      }
      if (_bgImages.length + _bgImageLoading.length >= 64) return;
      _bgImageLoading.add(url);
      unawaited(_loadBgImage(url, raw));
    }

    for (final b in scene.boxes) {
      final raw = b.bgImage?.trim() ?? '';
      if (raw.isNotEmpty) requestLoad(raw);
      if (b.canvasCommands.isNotEmpty) {
        for (final src in collectCanvasImageUrls(b.canvasCommands)) {
          requestLoad(src.trim());
        }
      }
    }
  }

  Future<void> _loadBgImage(String url, String raw) async {
    try {
      Uint8List? bytes;
      if (raw.toLowerCase().startsWith('data:')) {
        bytes = decodeDataUrlBytes(raw);
      } else {
        bytes = await _loadResource(url, 'image');
      }
      if (bytes != null && bytes.isNotEmpty) {
        final codec = await ui.instantiateImageCodec(bytes);
        final frame = await codec.getNextFrame();
        final img = frame.image;
        if (!mounted || !_bgImageLoading.contains(url)) {
          img.dispose();
        } else {
          setState(() {
            _bgImages[url] = img;
            _bgImageEpoch++;
          });
        }
      }
    } catch (_) {
      // Failed decode: keep background color fallback.
    } finally {
      _bgImageLoading.remove(url);
      _bgImageAttempted.add(url);
    }
  }

  void _clearSceneAssets() {
    _bgImages.clear();
    _bgImageLoading.clear();
    _bgImageAttempted.clear();
    _webFontEntryKey = null;
    _bgImageEpoch++;
  }

  void _afterEntryChange(_Tab tab) {
    _disposeDynamicAssets();
    _resourceCache.clear();
    _frameCache.clear();
    _clearSceneAssets();
    if (!identical(tab, _tab)) {
      setState(() {});
      _syncEventLoopActive();
      return;
    }
    _syncRealtimeContext(forceReset: true);
    _loadEntryWebFonts(tab.page);
    _urlController.text = _urlFieldText(tab.page);
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
    _saveData();
    setState(() {});
    _syncEventLoopActive();
  }

  void _recordHistory(_PageEntry entry, _Tab tab) {
    if (tab.incognito || _isInternalUrl(entry.url)) return;
    _historyLog.removeWhere((h) => h['url'] == entry.url);
    _historyLog.insert(0, {
      'url': entry.url,
      'title': entry.title,
      'time': DateTime.now().toIso8601String(),
    });
    if (_historyLog.length > 200)
      _historyLog.removeRange(200, _historyLog.length);
    _saveData();
  }

  void _goBack() {
    final tab = _tab;
    if (tab.index <= 0) return;
    tab.index--;
    _afterEntryChange(tab);
  }

  void _goForward() {
    final tab = _tab;
    if (tab.index >= tab.history.length - 1) return;
    tab.index++;
    _afterEntryChange(tab);
  }

  void _reload() {
    final entry = _entry;
    if (_isInternalUrl(entry.url)) {
      if (_scrollController.hasClients) _scrollController.jumpTo(0);
      setState(() {});
      return;
    }
    _navigate(
      entry.url,
      replace: true,
      postBody: entry.postBody,
      postContentType: entry.postContentType,
      multipartFields: entry.postMultipartFields,
      multipartFiles: entry.postMultipartFiles,
    );
  }

  void _newTab({bool incognito = false}) {
    _sandbox.cancel();
    _disposeDynamicAssets();
    final home = _resolvedHomePageUrl();
    final customHome = home != 'engine://home';
    setState(() {
      _tabs.add(_Tab(
        incognito: incognito,
        history: [_homeEntry()],
        restoreUrl: customHome ? home : null,
      ));
      _activeTab = _tabs.length - 1;
      _urlController.text = '';
      _homeSearchController.clear();
    });
    _syncRealtimeContext(forceReset: true);
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
    _saveData();
    _syncEventLoopActive();
    if (customHome) _navigate(home);
  }

  void _selectTab(int index) {
    if (index < 0 || index >= _tabs.length) return;
    _sandbox.cancel();
    _disposeDynamicAssets();
    final restore = _tabs[index].restoreUrl;
    _clearSceneAssets();
    setState(() {
      _activeTab = index;
      _urlController.text = _urlFieldText(_tabs[index].page);
    });
    _loadEntryWebFonts(_tabs[index].page);
    _syncRealtimeContext(forceReset: true);
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
    _saveData();
    _syncEventLoopActive();
    if (restore != null && !_isInternalUrl(restore)) {
      _tabs[index].restoreUrl = null;
      _navigate(restore);
    }
  }

  void _closeTab(int index) {
    if (index < 0 || index >= _tabs.length) return;
    if (index == _activeTab) _sandbox.cancel();
    if (index == _activeTab) _disposeDynamicAssets();
    setState(() {
      _tabs.removeAt(index);
      if (_tabs.isEmpty) {
        _tabs.add(_Tab(history: [_homeEntry()]));
      }
      if (_activeTab >= _tabs.length) _activeTab = _tabs.length - 1;
      if (_activeTab > index) _activeTab--;
      _urlController.text = _urlFieldText(_tabs[_activeTab].page);
    });
    _syncRealtimeContext(forceReset: true);
    _saveData();
    _syncEventLoopActive();
  }

  // ---------------------------------------------------------------------------
  // Sheets: menu, tabs, history, bookmarks, extensions, DRM
  // ---------------------------------------------------------------------------

  Future<void> _showDrmSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => const DrmSheet(),
    );
  }

  Future<void> _showSandboxSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => SecureRendererSettingsSheet(
        controller: _sandbox,
        enabled: _secureRendererEnabled,
        requireIsolation: _secureRendererRequireIsolation,
        onChanged: (enabled, requireIsolation) async {
          _sandbox.setRequireIsolation(requireIsolation);
          if (!mounted) return;
          setState(() {
            _secureRendererEnabled = enabled;
            _secureRendererRequireIsolation = requireIsolation;
          });
          _saveData();
        },
      ),
    );
  }

  Future<void> _showTabsSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    const Text('Tabs',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w700)),
                    const Spacer(),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.pop(ctx);
                        _newTab();
                      },
                      icon: const Icon(Icons.add_rounded,
                          size: 18, color: kAccent),
                      label: const Text('New tab',
                          style: TextStyle(color: kAccent)),
                    ),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.pop(ctx);
                        _newTab(incognito: true);
                      },
                      icon: const Icon(Icons.privacy_tip_outlined,
                          size: 18, color: kAccent),
                      label: const Text('Incognito',
                          style: TextStyle(color: kAccent)),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 380),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: _tabs.length,
                    itemBuilder: (_, i) {
                      final t = _tabs[i];
                      final active = i == _activeTab;
                      return ListTile(
                        dense: true,
                        selected: active,
                        leading: Icon(
                          t.incognito
                              ? Icons.privacy_tip_outlined
                              : (t.page.url == 'engine://home'
                                  ? Icons.home_rounded
                                  : Icons.tab_rounded),
                          color: t.incognito
                              ? kPlayerAccent
                              : (active ? kAccent : Colors.white54),
                          size: 20,
                        ),
                        title: Text(
                          t.page.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              color: active ? Colors.white : Colors.white70,
                              fontSize: 13),
                        ),
                        subtitle: Text(
                          t.incognito
                              ? 'Incognito · ${t.page.url == 'engine://home' ? 'Start page' : t.page.url}'
                              : (t.page.url == 'engine://home'
                                  ? 'Start page'
                                  : t.page.url),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white38, fontSize: 10.5),
                        ),
                        onTap: () {
                          Navigator.pop(ctx);
                          _selectTab(i);
                        },
                        trailing: IconButton(
                          icon: const Icon(Icons.close_rounded,
                              size: 18, color: Colors.white54),
                          onPressed: () {
                            Navigator.pop(ctx);
                            _closeTab(i);
                          },
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _showHistorySheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    const Icon(Icons.history_rounded, color: kAccent, size: 20),
                    const SizedBox(width: 8),
                    const Text('History',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w700)),
                    const Spacer(),
                    if (_historyLog.isNotEmpty)
                      TextButton(
                        onPressed: () {
                          setState(() => _historyLog.clear());
                          _saveData();
                          Navigator.pop(ctx);
                        },
                        child: const Text('Clear',
                            style: TextStyle(color: kPlayerAccent)),
                      ),
                  ],
                ),
                if (_historyLog.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(20),
                    child: Text('No history yet',
                        style: TextStyle(color: Colors.white38)),
                  )
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 420),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: _historyLog.length,
                      itemBuilder: (_, i) {
                        final h = _historyLog[i];
                        return ListTile(
                          dense: true,
                          leading: const Icon(Icons.public_rounded,
                              color: Colors.white38, size: 18),
                          title: Text('${h['title'] ?? h['url']}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white70, fontSize: 12.5)),
                          subtitle: Text('${h['url']}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white38, fontSize: 10.5)),
                          onTap: () {
                            Navigator.pop(ctx);
                            _navigate('${h['url']}');
                          },
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _showBookmarksSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Row(
                  children: [
                    Icon(Icons.bookmark_rounded, color: kAccent, size: 20),
                    SizedBox(width: 8),
                    Text('Bookmarks',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w700)),
                  ],
                ),
                if (_bookmarks.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(20),
                    child: Text('No bookmarks yet — use the menu on a page',
                        style: TextStyle(color: Colors.white38, fontSize: 12)),
                  )
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 420),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: _bookmarks.length,
                      itemBuilder: (_, i) {
                        final b = _bookmarks[i];
                        return ListTile(
                          dense: true,
                          leading: const Icon(Icons.bookmark_border_rounded,
                              color: Colors.white54, size: 18),
                          title: Text('${b['title'] ?? b['url']}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white70, fontSize: 12.5)),
                          subtitle: Text('${b['url']}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white38, fontSize: 10.5)),
                          onTap: () {
                            Navigator.pop(ctx);
                            _navigate('${b['url']}');
                          },
                          trailing: IconButton(
                            icon: const Icon(Icons.delete_outline_rounded,
                                size: 18, color: Colors.white38),
                            onPressed: () {
                              setState(() => _bookmarks.removeAt(i));
                              _saveData();
                              Navigator.pop(ctx);
                              _showBookmarksSheet();
                            },
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _bookmarkCurrent() {
    final entry = _entry;
    if (_tab.incognito) {
      _snack('Incognito tab: bookmarks and history are disabled');
      return;
    }
    if (_isInternalUrl(entry.url)) {
      _snack('Nothing to bookmark on an internal page');
      return;
    }
    final existing = _bookmarks.indexWhere((b) => b['url'] == entry.url);
    if (existing >= 0) {
      _snack('Already bookmarked: ${entry.title}');
      return;
    }
    setState(() {
      _bookmarks.insert(0, {'url': entry.url, 'title': entry.title});
    });
    _saveData();
    _snack('Bookmarked: ${entry.title}');
  }

  Future<void> _showMenu() async {
    final incognito = _tab.incognito;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        Widget item(IconData icon, String label, VoidCallback onTap) {
          return ListTile(
            dense: true,
            leading: Icon(icon, color: Colors.white70, size: 20),
            title: Text(label,
                style: const TextStyle(color: Colors.white, fontSize: 13.5)),
            onTap: () {
              Navigator.pop(ctx);
              onTap();
            },
          );
        }

        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 8),
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2)),
                ),
              ),
              item(Icons.add_rounded, 'New tab', () => _newTab()),
              item(Icons.home_rounded, 'Home screen', _goHome),
              item(Icons.memory_rounded, 'Engine demo page',
                  () => _navigate('engine://demo')),
              item(Icons.privacy_tip_outlined, 'New incognito tab',
                  () => _newTab(incognito: true)),
              item(Icons.bookmark_add_outlined, 'Bookmark this page',
                  _bookmarkCurrent),
              item(Icons.bookmark_rounded, 'Bookmarks', _showBookmarksSheet),
              item(Icons.history_rounded, 'History', _showHistorySheet),
              item(Icons.download_rounded, 'Downloads', _showDownloadsSheet),
              item(Icons.find_in_page_rounded, 'Find in page', _showFindSheet),
              item(Icons.text_fields_rounded, 'Select / copy text',
                  _showSelectTextSheet),
              item(Icons.picture_as_pdf_rounded, 'Print to PDF', _printToPdf),
              item(Icons.translate_rounded, 'Translate page',
                  _showTranslateSheet),
              item(
                  _readerMode
                      ? Icons.chrome_reader_mode_rounded
                      : Icons.chrome_reader_mode_outlined,
                  _readerMode ? 'Exit reader mode' : 'Reader mode',
                  _toggleReaderMode),
              item(Icons.zoom_in_rounded, 'Zoom in',
                  () => _setZoom(_zoom + 0.1)),
              item(Icons.zoom_out_rounded, 'Zoom out',
                  () => _setZoom(_zoom - 0.1)),
              item(
                  Icons.restart_alt_rounded,
                  'Reset zoom (${(_zoom * 100).round()}%)',
                  () => _setZoom(1.0)),
              item(Icons.settings_rounded, 'Settings', _showSettingsSheet),
              item(Icons.shield_outlined, 'Secure renderer sandbox',
                  _showSandboxSheet),
              item(Icons.verified_user_outlined, 'Site permissions',
                  _showPermissionsSheet),
              item(Icons.storefront_rounded, 'Extensions & store',
                  _showExtensionsSheet),
              item(Icons.sync_rounded, 'Sync across devices', _showSyncSheet),
              item(Icons.bug_report_outlined, 'DevTools inspector',
                  _showDevToolsSheet),
              item(Icons.hub_outlined, 'MCP bridge (AI agents)', _showMcpSheet),
              item(Icons.accessibility_new_rounded, 'Accessibility audit',
                  _showAccessibilityAuditSheet),
              item(Icons.extension_rounded, 'Extensions & engine',
                  _showEngineSheet),
              item(Icons.info_outline_rounded,
                  incognito ? 'Incognito tab active' : 'Engine info', () {
                if (incognito) {
                  _snack('Incognito: this tab records no history or bookmarks');
                } else {
                  _showEngineSheet();
                }
              }),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }

  Future<void> _showAccessibilityAuditSheet() async {
    if (_isHome || _scene == null || _entry.error != null) {
      _snack('Open a page first to run the accessibility audit');
      return;
    }
    await showAccessibilityAuditSheet(
      context,
      scene: _scene!,
      pageTitle: _entry.title,
      pageUrl: _entry.url,
    );
  }

  Future<void> _showStorageSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return StatefulBuilder(builder: (ctx, setSheetState) {
          final cookieLines = _engine
              .cookieLines()
              .split('\n')
              .where((l) => l.trim().isNotEmpty)
              .toList();
          final storage = <Map<String, String>>[];
          try {
            final raw = _engine.storageJson();
            final list = jsonDecode(raw) as List<dynamic>;
            for (final e in list) {
              if (e is Map) {
                storage.add({
                  'key': '${e['key'] ?? ''}',
                  'value': '${e['value'] ?? ''}'
                });
              }
            }
          } catch (_) {}

          Widget sectionTitle(String text) => Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
                child: Text(text,
                    style: const TextStyle(
                        color: Color(0xFFC9D4E3),
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700)),
              );
          Widget emptyNote(String text) => Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Text(text,
                    style: const TextStyle(
                        color: Color(0xFF8B98A9), fontSize: 12)),
              );

          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.66,
            minChildSize: 0.35,
            maxChildSize: 0.92,
            builder: (_, controller) {
              return ListView(
                controller: controller,
                padding: const EdgeInsets.only(bottom: 20),
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      margin: const EdgeInsets.only(top: 10, bottom: 10),
                      decoration: BoxDecoration(
                          color: Colors.white24,
                          borderRadius: BorderRadius.circular(2)),
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 4, 16, 4),
                    child: Text('Cookies & site data',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.w700)),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        OutlinedButton.icon(
                          onPressed: cookieLines.isEmpty
                              ? null
                              : () {
                                  _engine.clearCookies();
                                  _saveData();
                                  setSheetState(() {});
                                  _snack('Cookies cleared');
                                },
                          icon: const Icon(Icons.delete_outline_rounded,
                              size: 16),
                          label: const Text('Clear cookies',
                              style: TextStyle(fontSize: 12)),
                        ),
                        OutlinedButton.icon(
                          onPressed: () {
                            _engine.storageClear();
                            _saveData();
                            setSheetState(() {});
                            _snack('localStorage cleared');
                          },
                          icon:
                              const Icon(Icons.delete_sweep_outlined, size: 16),
                          label: const Text('Clear localStorage',
                              style: TextStyle(fontSize: 12)),
                        ),
                      ],
                    ),
                  ),
                  sectionTitle('Cookies (${cookieLines.length})'),
                  if (cookieLines.isEmpty)
                    emptyNote('No cookies stored')
                  else
                    for (final line in cookieLines)
                      Builder(builder: (_) {
                        final cols = line.split('\t');
                        final name = cols.isNotEmpty ? cols[0] : '';
                        final value = cols.length > 1 ? cols[1] : '';
                        final domain = cols.length > 2 ? cols[2] : '';
                        final path = cols.length > 3 ? cols[3] : '/';
                        final secure = cols.length > 4 && cols[4] == '1';
                        return ListTile(
                          dense: true,
                          title: Text('$name=$value',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 13)),
                          subtitle: Text(
                              '$domain$path${secure ? ' · secure' : ''}',
                              style: const TextStyle(
                                  color: Color(0xFF8B98A9), fontSize: 11)),
                          trailing: IconButton(
                            icon: const Icon(Icons.close_rounded,
                                color: Colors.white54, size: 18),
                            onPressed: () {
                              _engine.removeCookie(name);
                              _saveData();
                              setSheetState(() {});
                            },
                          ),
                        );
                      }),
                  sectionTitle('localStorage (${storage.length})'),
                  if (storage.isEmpty)
                    emptyNote('No localStorage entries')
                  else
                    for (final e in storage)
                      ListTile(
                        dense: true,
                        title: Text('${e['key']} = ${e['value']}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 13)),
                        trailing: IconButton(
                          icon: const Icon(Icons.close_rounded,
                              color: Colors.white54, size: 18),
                          onPressed: () {
                            _engine.storageRemove(e['key']!);
                            _saveData();
                            setSheetState(() {});
                          },
                        ),
                      ),
                ],
              );
            },
          );
        });
      },
    );
  }

  void _toggleReaderMode() {
    if (!_readerMode && (_isHome || _scene == null)) {
      _snack('Open a page first to use reader mode');
      return;
    }
    setState(() => _readerMode = !_readerMode);
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
  }

  Future<void> _showTranslateSheet() async {
    if (_isHome || _scene == null) {
      _snack('Open a page first to translate');
      return;
    }
    final text = _extractPageText();
    if (text.trim().isEmpty) {
      _snack('No text found on this page to translate');
      return;
    }
    final selected = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.only(top: 10, bottom: 16),
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2)),
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text('Translate page to',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700)),
              ),
              for (final entry in translationLanguages.entries)
                ListTile(
                  dense: true,
                  leading: Icon(
                    entry.value == _translationTargetCode
                        ? Icons.check_circle_rounded
                        : Icons.translate_rounded,
                    color: entry.value == _translationTargetCode
                        ? const Color(0xFF4F8CFF)
                        : Colors.white54,
                    size: 20,
                  ),
                  title: Text(entry.key,
                      style:
                          const TextStyle(color: Colors.white, fontSize: 13.5)),
                  subtitle: Text(entry.value,
                      style: const TextStyle(
                          color: Color(0xFF8B98A9), fontSize: 11)),
                  onTap: () => Navigator.pop(ctx, entry.value),
                ),
            ],
          ),
        );
      },
    );
    if (selected == null || !mounted) return;
    final langName =
        translationLanguages.entries.firstWhere((e) => e.value == selected).key;
    _snack('Translating to $langName…');
    try {
      final translated = await translatePageText(text, selected);
      if (!mounted) return;
      setState(() {
        _translationText = translated;
        _translationTargetName = langName;
        _translationTargetCode = selected;
        _readerMode = false;
      });
      if (_scrollController.hasClients) _scrollController.jumpTo(0);
      _snack('Translated to $langName');
    } catch (e) {
      if (mounted) _snack('Translation failed: $e');
    }
  }

  Future<void> _printToPdf() async {
    if (_isHome || _scene == null) {
      _snack('Open a page first to print to PDF');
      return;
    }
    try {
      final captured = await captureBoundaryPixels(_pageCaptureKey);
      if (captured == null) {
        _snack('Could not capture page for PDF');
        return;
      }
      final pdf = buildImagePdf(captured, title: _entry.title);
      Directory dir;
      try {
        dir = Directory('${Directory.current.path}/downloads');
        if (!dir.existsSync()) dir.createSync(recursive: true);
      } catch (_) {
        dir = Directory('${Directory.systemTemp.path}/rust_browser_downloads');
        if (!dir.existsSync()) dir.createSync(recursive: true);
      }
      var slug = _entry.title
          .toLowerCase()
          .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
          .replaceAll(RegExp(r'^-+|-+$'), '');
      if (slug.isEmpty) slug = 'page';
      if (slug.length > 50) slug = slug.substring(0, 50);
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final file = File('${dir.path}/$slug-$stamp.pdf');
      file.writeAsBytesSync(pdf, flush: true);
      _snack(
          'PDF saved → ${file.path} (${(pdf.length / 1024).toStringAsFixed(0)} KB)');
    } catch (e) {
      _snack('Print to PDF failed: $e');
    }
  }

  String _extractPageText() {
    final boxes = _scene?.boxes ?? const <SceneBox>[];
    final buf = StringBuffer();
    String? prev;
    for (final b in boxes) {
      if (b.kind != 'text') continue;
      final t = (b.text ?? '').trim();
      if (t.isEmpty || t == prev) continue;
      prev = t;
      buf.writeln(t);
    }
    return buf.toString().trim();
  }

  Future<void> _showSelectTextSheet() async {
    if (_isHome || _scene == null) {
      _snack('Open a page first to select text');
      return;
    }
    final allText = _extractPageText();
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.65,
          minChildSize: 0.35,
          maxChildSize: 0.92,
          builder: (_, controller) {
            return ListView(
              controller: controller,
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 12),
                    decoration: BoxDecoration(
                        color: Colors.white24,
                        borderRadius: BorderRadius.circular(2)),
                  ),
                ),
                Row(
                  children: [
                    const Icon(Icons.text_fields_rounded,
                        color: Colors.white70, size: 20),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text('Select text',
                          style: TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.w700)),
                    ),
                    TextButton.icon(
                      onPressed: allText.isEmpty
                          ? null
                          : () async {
                              await Clipboard.setData(
                                  ClipboardData(text: allText));
                              if (ctx.mounted) Navigator.pop(ctx);
                              _snack(
                                  'Page text copied (${allText.length} chars)');
                            },
                      icon: const Icon(Icons.copy_rounded, size: 16),
                      label: const Text('Copy all',
                          style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: Text(
                    'Long-press rendered text to select a block, or select below and copy.',
                    style: TextStyle(color: Color(0xFF8B98A9), fontSize: 11.5),
                  ),
                ),
                const Divider(color: Color(0x22FFFFFF), height: 14),
                if (allText.isEmpty)
                  const Text('No text found on this page.',
                      style: TextStyle(color: Color(0xFF8B98A9), fontSize: 13))
                else
                  SelectableText(
                    allText,
                    textDirection: detectTextDirection(allText),
                    textAlign: TextAlign.start,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13.5,
                        height: 1.5,
                        fontFamilyFallback: fontFamilyFallback),
                  ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _showFindSheet() async {
    if (_isHome || _scene == null) {
      _snack('Open a page first to find text in page');
      return;
    }
    final queryController = TextEditingController();
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return StatefulBuilder(builder: (ctx, setSheetState) {
          final q = queryController.text.trim().toLowerCase();
          final matches = (q.isEmpty || _scene == null)
              ? <SceneBox>[]
              : _scene!.boxes
                  .where((b) =>
                      b.kind == 'text' &&
                      (b.text ?? '').toLowerCase().contains(q) &&
                      b.h > 0)
                  .toList(growable: false);
          return Padding(
            padding:
                EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
            child: SafeArea(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 460),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 40,
                      height: 4,
                      margin: const EdgeInsets.only(top: 10, bottom: 10),
                      decoration: BoxDecoration(
                          color: Colors.white24,
                          borderRadius: BorderRadius.circular(2)),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                      child: TextField(
                        controller: queryController,
                        autofocus: true,
                        textDirection:
                            detectTextDirection(queryController.text),
                        textAlign: TextAlign.start,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontFamilyFallback: fontFamilyFallback),
                        decoration: InputDecoration(
                          prefixIcon: const Icon(Icons.search_rounded,
                              color: Colors.white54, size: 20),
                          hintText: 'Find in page',
                          hintStyle: const TextStyle(
                              color: Colors.white38,
                              fontSize: 14,
                              fontFamilyFallback: fontFamilyFallback),
                          filled: true,
                          fillColor: const Color(0xFF1B2430),
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide.none,
                          ),
                        ),
                        onChanged: (_) => setSheetState(() {}),
                        onSubmitted: (_) {
                          if (matches.isNotEmpty) {
                            final m = matches.first;
                            final target = (m.y - 140).clamp(
                                0.0,
                                _scrollController.hasClients
                                    ? _scrollController.position.maxScrollExtent
                                    : 0.0);
                            if (_scrollController.hasClients) {
                              _scrollController.animateTo(target,
                                  duration: const Duration(milliseconds: 180),
                                  curve: Curves.easeOut);
                            }
                            Navigator.pop(ctx);
                          }
                        },
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Semantics(
                          liveRegion: true,
                          child: Text(
                            q.isEmpty
                                ? 'Type text to search this page'
                                : '${matches.length} match${matches.length == 1 ? '' : 'es'}',
                            style: const TextStyle(
                                color: Color(0xFF8B98A9), fontSize: 12),
                          ),
                        ),
                      ),
                    ),
                    if (matches.isNotEmpty)
                      Flexible(
                        child: ListView.builder(
                          shrinkWrap: true,
                          padding: const EdgeInsets.only(bottom: 12),
                          itemCount: matches.length > 60 ? 60 : matches.length,
                          itemBuilder: (_, i) {
                            final m = matches[i];
                            final text = (m.text ?? '').replaceAll('\n', ' ');
                            final snippet = text.length > 90
                                ? '${text.substring(0, 90)}…'
                                : text;
                            return ListTile(
                              dense: true,
                              leading: const Icon(Icons.notes_rounded,
                                  color: Colors.white54, size: 18),
                              title: Text(snippet,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  textDirection: detectTextDirection(snippet),
                                  textAlign: TextAlign.start,
                                  style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 12.5,
                                      fontFamilyFallback: fontFamilyFallback)),
                              subtitle: Text('y ${m.y.toStringAsFixed(0)}',
                                  style: const TextStyle(
                                      color: Color(0xFF8B98A9),
                                      fontSize: 10.5)),
                              onTap: () {
                                final target = (m.y - 140).clamp(
                                    0.0,
                                    _scrollController.hasClients
                                        ? _scrollController
                                            .position.maxScrollExtent
                                        : 0.0);
                                if (_scrollController.hasClients) {
                                  _scrollController.animateTo(target,
                                      duration:
                                          const Duration(milliseconds: 180),
                                      curve: Curves.easeOut);
                                }
                                Navigator.pop(ctx);
                              },
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
            ),
          );
        });
      },
    );
    queryController.dispose();
  }

  Future<void> _showDownloadsSheet() async {
    List<File> scanDownloads() {
      final dirs = <String>{
        '${Directory.current.path}/downloads',
        '/root/rust_browser/app/downloads',
        '/root/rust_browser/downloads',
      };
      final out = <File>[];
      for (final d in dirs) {
        final dir = Directory(d);
        if (!dir.existsSync()) continue;
        for (final ent in dir.listSync()) {
          if (ent is File && !ent.path.split('/').last.startsWith('.')) {
            out.add(ent);
          }
        }
      }
      out.sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
      return out;
    }

    String humanSize(int bytes) {
      if (bytes >= 1024 * 1024)
        return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
      if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
      return '$bytes B';
    }

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return StatefulBuilder(builder: (ctx, setSheetState) {
          final files = scanDownloads();
          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.6,
            minChildSize: 0.3,
            maxChildSize: 0.92,
            builder: (_, controller) {
              return ListView(
                controller: controller,
                padding: const EdgeInsets.only(bottom: 20),
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      margin: const EdgeInsets.only(top: 10, bottom: 10),
                      decoration: BoxDecoration(
                          color: Colors.white24,
                          borderRadius: BorderRadius.circular(2)),
                    ),
                  ),
                  Row(
                    children: [
                      const Expanded(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(16, 4, 8, 4),
                          child: Text('Downloads',
                              style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700)),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.refresh_rounded,
                            color: Colors.white70, size: 20),
                        onPressed: () => setSheetState(() {}),
                      ),
                    ],
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text('Saved media / DRM downloads',
                        style:
                            TextStyle(color: Color(0xFF8B98A9), fontSize: 12)),
                  ),
                  if (files.isEmpty)
                    const Padding(
                      padding: EdgeInsets.fromLTRB(16, 12, 16, 12),
                      child: Text(
                          'No downloads yet. Use the DRM downloader to save media.',
                          style: TextStyle(
                              color: Color(0xFF8B98A9), fontSize: 12.5)),
                    )
                  else
                    for (final f in files)
                      ListTile(
                        dense: true,
                        leading: const Icon(Icons.movie_outlined,
                            color: Colors.white70, size: 20),
                        title: Text(f.path.split('/').last,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 13)),
                        subtitle: Text(
                            '${humanSize(f.lengthSync())} · ${f.lastModifiedSync().toLocal().toString().substring(0, 16)} · ${f.path}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Color(0xFF8B98A9), fontSize: 11)),
                        onTap: () => _snack('File: ${f.path}'),
                      ),
                ],
              );
            },
          );
        });
      },
    );
  }

  Future<void> _showPermissionsSheet() async {
    final rawOrigin = _isInternalUrl(_entry.url)
        ? null
        : normalizePermissionOrigin(_entry.url);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => SitePermissionsSheet(
        initialPermissions: _permissions,
        currentOrigin: (rawOrigin ?? '').isEmpty ? null : rawOrigin,
        onChanged: (next) {
          if (!mounted) return;
          setState(() => _permissions = next);
          _saveData();
        },
        onRequestPermission: (origin, permission) =>
            _requestPermission(origin, permission),
      ),
    );
  }

  /// Checks the saved state for `(origin, permission)` and, when it is Ask,
  /// shows a Material prompt. Allow/Block decisions are persisted to
  /// `browser_data.json`. Returns `allow`, `block`, or `cancel`.
  Future<String> _requestPermission(String origin, String permission) async {
    final normalizedOrigin = normalizePermissionOrigin(origin);
    final normalizedPermission = permission.trim().toLowerCase();
    if (normalizedOrigin.isEmpty || normalizedPermission.isEmpty) {
      return kPermissionDecisionCancel;
    }
    final saved = querySitePermission(
        _permissions, normalizedOrigin, normalizedPermission);
    if (saved == PermissionState.allow) return kPermissionDecisionAllow;
    if (saved == PermissionState.block) return kPermissionDecisionBlock;
    if (!mounted) return kPermissionDecisionCancel;
    final label = permissionLabel(normalizedPermission);
    final decision = await showDialog<String>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: const Color(0xFF11161D),
          title: Row(
            children: [
              const Icon(Icons.verified_user_outlined,
                  color: kAccent, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text('Allow $label?',
                    style: const TextStyle(color: Colors.white, fontSize: 16)),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                normalizedOrigin,
                style: const TextStyle(
                    color: kAccent, fontSize: 12, fontFamily: 'monospace'),
              ),
              const SizedBox(height: 8),
              Text(
                permissionDescription(normalizedPermission),
                style: const TextStyle(
                    color: Colors.white70, fontSize: 13, height: 1.4),
              ),
              const SizedBox(height: 8),
              const Text(
                'Your choice is saved in Site permissions and can be changed at any time.',
                style: TextStyle(
                    color: Color(0xFF8B98A9), fontSize: 11.5, height: 1.35),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, kPermissionDecisionCancel),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, kPermissionDecisionBlock),
              style: TextButton.styleFrom(
                  foregroundColor: const Color(0xFFFF8A80)),
              child: const Text('Block'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, kPermissionDecisionAllow),
              child: const Text('Allow'),
            ),
          ],
        );
      },
    );
    final result = decision ?? kPermissionDecisionCancel;
    if (result == kPermissionDecisionAllow ||
        result == kPermissionDecisionBlock) {
      final state = result == kPermissionDecisionAllow
          ? PermissionState.allow
          : PermissionState.block;
      if (mounted) {
        setState(() {
          _permissions = setSitePermission(
              _permissions, normalizedOrigin, normalizedPermission, state);
        });
      } else {
        _permissions = setSitePermission(
            _permissions, normalizedOrigin, normalizedPermission, state);
      }
      _saveData();
      _snack(
          '$label ${result == kPermissionDecisionAllow ? 'allowed' : 'blocked'} for $normalizedOrigin');
    }
    return result;
  }

  Future<void> _showUserAgentDialog() async {
    final controller = TextEditingController(text: _userAgent);
    final saved = await showDialog<String>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: const Color(0xFF11161D),
          title: const Text('User-Agent',
              style: TextStyle(color: Colors.white, fontSize: 16)),
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Leave empty to use the built-in User-Agent. A custom value is sent with page loads, frames, resources and fetch() requests.',
                  style: TextStyle(
                      color: Color(0xFF8B98A9), fontSize: 11.5, height: 1.35),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: controller,
                  maxLines: 3,
                  style: const TextStyle(color: Colors.white, fontSize: 12),
                  decoration: const InputDecoration(
                    labelText: 'Custom User-Agent',
                    labelStyle:
                        TextStyle(color: Color(0xFF8B98A9), fontSize: 12),
                    hintText: kBrowserUserAgent,
                    hintStyle: TextStyle(color: Colors.white38, fontSize: 10.5),
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, ''),
              child: const Text('Use default'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, controller.text),
              child: const Text('Save'),
            ),
          ],
        );
      },
    );
    controller.dispose();
    if (saved == null || !mounted) return;
    setState(() => _userAgent = saved.trim());
    _resourceCache.clear();
    _frameCache.clear();
    _saveData();
    _snack(_userAgent.isEmpty
        ? 'User-Agent reset to built-in default'
        : 'Custom User-Agent saved');
  }

  Future<void> _showHomePageDialog() async {
    final controller = TextEditingController(text: _homePageUrl);
    final saved = await showDialog<String>(
      context: context,
      builder: (ctx) {
        String? error;
        return StatefulBuilder(builder: (ctx, setDialogState) {
          void save() {
            final normalized = _normalizeHomePageInput(controller.text);
            if (normalized == null) {
              setDialogState(
                  () => error = 'Enter a valid http(s) URL or engine://home');
              return;
            }
            Navigator.pop(ctx, normalized);
          }

          return AlertDialog(
            backgroundColor: const Color(0xFF11161D),
            title: const Text('Home page',
                style: TextStyle(color: Colors.white, fontSize: 16)),
            content: SizedBox(
              width: 460,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Leave empty for engine://home (New Tab). A custom URL is opened by New tab and the Home button.',
                    style: TextStyle(
                        color: Color(0xFF8B98A9), fontSize: 11.5, height: 1.35),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: controller,
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                    onChanged: (_) {
                      if (error != null) setDialogState(() => error = null);
                    },
                    onSubmitted: (_) => save(),
                    decoration: InputDecoration(
                      labelText: 'Home page URL',
                      labelStyle: const TextStyle(
                          color: Color(0xFF8B98A9), fontSize: 12),
                      hintText: 'engine://home or https://example.com',
                      hintStyle: const TextStyle(
                          color: Colors.white38, fontSize: 10.5),
                      errorText: error,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, ''),
                child: const Text('Use default'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: save,
                child: const Text('Save'),
              ),
            ],
          );
        });
      },
    );
    controller.dispose();
    if (saved == null || !mounted) return;
    setState(() => _homePageUrl = saved.trim());
    _saveData();
    _snack(_homePageUrl.isEmpty
        ? 'Home page reset to engine://home'
        : 'Home page set to ${_resolvedHomePageUrl()}');
  }

  Future<void> _showSettingsSheet() async {
    const engines = [
      ('duckduckgo', 'DuckDuckGo (HTML)'),
      ('google', 'Google'),
      ('bing', 'Bing'),
      ('brave', 'Brave Search'),
    ];
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        void refresh() {
          if (mounted) setState(() {});
        }

        return SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 18),
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2)),
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(10, 12, 10, 6),
                child: Text('Settings',
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700)),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(10, 6, 10, 4),
                child: Text('Search engine (for address bar search)',
                    style: TextStyle(color: Color(0xFF8B98A9), fontSize: 12)),
              ),
              for (final e in engines)
                ListTile(
                  dense: true,
                  leading: Icon(
                    _searchEngine == e.$1
                        ? Icons.radio_button_checked_rounded
                        : Icons.radio_button_off_rounded,
                    color: _searchEngine == e.$1 ? kAccent : Colors.white54,
                    size: 20,
                  ),
                  title: Text(e.$2,
                      style:
                          const TextStyle(color: Colors.white, fontSize: 13.5)),
                  onTap: () {
                    _searchEngine = e.$1;
                    _saveData();
                    refresh();
                    Navigator.pop(ctx);
                    _snack('Search engine: ${e.$2}');
                  },
                ),
              const Divider(color: Colors.white12, height: 18),
              ListTile(
                dense: true,
                leading: const Icon(Icons.badge_outlined,
                    color: Colors.white70, size: 20),
                title: const Text('User-Agent',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                subtitle: Text(
                    _userAgent.isEmpty ? 'Built-in default' : _userAgent,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: Color(0xFF8B98A9), fontSize: 11)),
                onTap: () {
                  Navigator.pop(ctx);
                  Future<void>.microtask(_showUserAgentDialog);
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.home_outlined,
                    color: Colors.white70, size: 20),
                title: const Text('Home page',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                subtitle: Text(
                    _homePageUrl.isEmpty
                        ? 'engine://home (New Tab)'
                        : _resolvedHomePageUrl(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: Color(0xFF8B98A9), fontSize: 11)),
                onTap: () {
                  Navigator.pop(ctx);
                  Future<void>.microtask(_showHomePageDialog);
                },
              ),
              const Divider(color: Colors.white12, height: 18),
              ListTile(
                dense: true,
                leading: const Icon(Icons.shield_outlined,
                    color: Colors.white70, size: 20),
                title: const Text('Secure renderer sandbox',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                subtitle: Text(
                    _secureRendererEnabled
                        ? 'On${_secureRendererRequireIsolation ? ' · require isolation' : ''} · read-only sandbox scene'
                        : 'Off · in-process renderer',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: Color(0xFF8B98A9), fontSize: 11)),
                onTap: () {
                  Navigator.pop(ctx);
                  Future<void>.microtask(_showSandboxSheet);
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.verified_user_outlined,
                    color: Colors.white70, size: 20),
                title: const Text('Site permissions',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                subtitle: Text(
                    '${_permissions.length} saved · Allow / Block / Ask',
                    style: const TextStyle(
                        color: Color(0xFF8B98A9), fontSize: 11)),
                onTap: () {
                  Navigator.pop(ctx);
                  Future<void>.microtask(_showPermissionsSheet);
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.notifications_active_outlined,
                    color: Colors.white70, size: 20),
                title: const Text('Test permission prompt',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                subtitle: Text(
                    'Request notifications for ${_permissionPromptOrigin()}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: Color(0xFF8B98A9), fontSize: 11)),
                onTap: () {
                  Navigator.pop(ctx);
                  Future<void>.microtask(() async {
                    final decision = await _requestPermission(
                        _permissionPromptOrigin(), 'notifications');
                    if (decision == kPermissionDecisionCancel) {
                      _snack('Permission request dismissed');
                    }
                  });
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.layers_clear_outlined,
                    color: Colors.white70, size: 20),
                title: const Text('Clear permissions',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                subtitle: Text(
                    '${_permissions.length} site permission${_permissions.length == 1 ? '' : 's'}',
                    style: const TextStyle(
                        color: Color(0xFF8B98A9), fontSize: 11)),
                onTap: () {
                  setState(() => _permissions = clearAllPermissions());
                  _saveData();
                  Navigator.pop(ctx);
                  _snack('Site permissions cleared');
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.accessibility_new_rounded,
                    color: Colors.white70, size: 20),
                title: const Text('Accessibility audit',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                subtitle: const Text(
                    'headings, labels, contrast and touch targets on this page',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        color: Color(0xFF8B98A9), fontSize: 11)),
                onTap: () {
                  Navigator.pop(ctx);
                  Future<void>.microtask(_showAccessibilityAuditSheet);
                },
              ),
              const Divider(color: Colors.white12, height: 18),
              ListTile(
                dense: true,
                leading: const Icon(Icons.cookie_outlined,
                    color: Colors.white70, size: 20),
                title: const Text('Cookies & site data',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                subtitle: const Text('view / delete cookies and localStorage',
                    style: TextStyle(color: Color(0xFF8B98A9), fontSize: 11)),
                onTap: () {
                  Navigator.pop(ctx);
                  Future<void>.microtask(_showStorageSheet);
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.file_upload_outlined,
                    color: Colors.white70, size: 20),
                title: const Text('Export bookmarks (HTML + JSON)',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                subtitle: const Text(
                    'writes bookmarks_export.html/.json in current folder',
                    style: TextStyle(color: Color(0xFF8B98A9), fontSize: 11)),
                onTap: () {
                  Navigator.pop(ctx);
                  _exportBookmarks();
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.file_download_outlined,
                    color: Colors.white70, size: 20),
                title: const Text('Import bookmarks',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                onTap: () {
                  Navigator.pop(ctx);
                  Future<void>.microtask(_importBookmarks);
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.key_rounded,
                    color: Colors.white70, size: 20),
                title: const Text('Saved passwords',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                subtitle: Text('${_passwords.length} saved',
                    style: const TextStyle(
                        color: Color(0xFF8B98A9), fontSize: 11)),
                onTap: () {
                  Navigator.pop(ctx);
                  Future<void>.microtask(_showPasswordsSheet);
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.history_toggle_off_rounded,
                    color: Colors.white70, size: 20),
                title: const Text('Clear history',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                onTap: () {
                  _historyLog.clear();
                  _saveData();
                  Navigator.pop(ctx);
                  if (mounted) setState(() {});
                  _snack('History cleared');
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.bookmark_remove_outlined,
                    color: Colors.white70, size: 20),
                title: const Text('Clear bookmarks',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                onTap: () {
                  _bookmarks.clear();
                  _saveData();
                  Navigator.pop(ctx);
                  if (mounted) setState(() {});
                  _snack('Bookmarks cleared');
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.cookie_outlined,
                    color: Colors.white70, size: 20),
                title: const Text('Clear cookies',
                    style: TextStyle(color: Colors.white, fontSize: 13.5)),
                onTap: () {
                  _engine.clearCookies();
                  _saveData();
                  Navigator.pop(ctx);
                  _snack('Cookies cleared');
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.delete_sweep_outlined,
                    color: Color(0xFFFF6B6B), size: 20),
                title: const Text('Clear all browsing data',
                    style: TextStyle(color: Color(0xFFFF8A80), fontSize: 13.5)),
                subtitle: const Text(
                    'history, bookmarks, cookies, localStorage',
                    style: TextStyle(color: Color(0xFF8B98A9), fontSize: 11)),
                onTap: () {
                  _historyLog.clear();
                  _bookmarks.clear();
                  _engine.clearCookies();
                  _engine.jsEval('try { localStorage.clear(); } catch (e) {}');
                  _saveData();
                  Navigator.pop(ctx);
                  if (mounted) setState(() {});
                  _snack('Browsing data cleared');
                },
              ),
            ],
          ),
        );
      },
    );
  }

  List<Map<String, dynamic>> _defaultInstalledExtensions() {
    return [
      {
        'id': 'core-shield',
        'name': 'Core Shield',
        'version': '0.1',
        'description':
            'Blocks known ad/tracker endpoints and installs the base engine marker on every page.',
        'enabled': true,
        'permissions': ['network', 'contentScripts'],
        'matches': ['*://*/*'],
        'rules': [
          {
            'pattern': '*doubleclick.net/*',
            'kinds': 'script,image,xhr,stylesheet',
            'action': 'block'
          },
          {
            'pattern': '*ads.example.com/*',
            'kinds': 'script,image,xhr,subdocument,stylesheet',
            'action': 'block'
          },
          {
            'pattern': '*tracker.example/*',
            'kinds': 'xhr,ping',
            'action': 'block'
          },
        ],
        'scripts': [
          {
            'pattern': '*',
            'runAt': 'document_start',
            'js': 'window.__rbExt = { id: "core", version: "0.1" };'
          },
        ],
      },
      {
        'id': 'example-dark',
        'name': 'Example Dark Mode',
        'version': '0.1',
        'description':
            'Adds the rb-dark class to example.com pages when content scripts run.',
        'enabled': true,
        'permissions': ['contentScripts'],
        'matches': ['*://*.example.com/*'],
        'rules': <Map<String, dynamic>>[],
        'scripts': [
          {
            'pattern': '*://*.example.com/*',
            'runAt': 'document_idle',
            'js': 'document.documentElement.classList.add("rb-dark");'
          },
        ],
      },
      {
        'id': 'video-hooks',
        'name': 'Video Site Hooks',
        'version': '0.1',
        'description': 'Exposes a player hook early on video-site.test pages.',
        'enabled': true,
        'permissions': ['contentScripts'],
        'matches': ['*://*.video-site.test/*'],
        'rules': <Map<String, dynamic>>[],
        'scripts': [
          {
            'pattern': '*://*.video-site.test/*',
            'runAt': 'document_start',
            'js': 'window.__rbPlayerHook = true;'
          },
        ],
      },
    ];
  }

  List<Map<String, dynamic>> _storeCatalog() {
    return [
      {
        'id': 'ad-network-lite',
        'name': 'Ad Network Blocker Lite',
        'version': '1.0',
        'description':
            'Declarative network rule extension: blocks requests to ads.example.net.',
        'enabled': true,
        'permissions': ['network'],
        'matches': ['*://ads.example.net/*'],
        'rules': [
          {
            'pattern': '*://ads.example.net/*',
            'kinds': 'script,image,xhr,stylesheet,subdocument',
            'action': 'block'
          },
        ],
        'scripts': <Map<String, dynamic>>[],
      },
      {
        'id': 'reading-tint',
        'name': 'Warm Reading Tint',
        'version': '1.0',
        'description':
            'Content-script starter extension that marks pages for warm reading mode.',
        'enabled': true,
        'permissions': ['contentScripts'],
        'matches': ['*://*/*'],
        'rules': <Map<String, dynamic>>[],
        'scripts': [
          {
            'pattern': '*://*/*',
            'runAt': 'document_idle',
            'js': 'window.__rbWarmReading = true;'
          },
        ],
      },
    ];
  }

  void _registerExtensions() {
    _engine.clearExtensions();
    for (final ext in _extensions) {
      if (ext['enabled'] == false) continue;
      final rules = (ext['rules'] as List?) ?? const [];
      for (final r in rules) {
        if (r is! Map) continue;
        final pattern = '${r['pattern'] ?? ''}'.trim();
        if (pattern.isEmpty) continue;
        _engine.addRule(
            pattern, '${r['kinds'] ?? ''}', '${r['action'] ?? 'block'}');
      }
      final scripts = (ext['scripts'] as List?) ?? const [];
      for (final sc in scripts) {
        if (sc is! Map) continue;
        final pattern = '${sc['pattern'] ?? ''}'.trim();
        final js = '${sc['js'] ?? ''}';
        if (pattern.isEmpty || js.isEmpty) continue;
        _engine.addScript(
            pattern, '${sc['runAt'] ?? sc['run_at'] ?? 'document_idle'}', js);
      }
    }
  }

  void _setExtensionEnabled(String id, bool enabled) {
    final idx = _extensions.indexWhere((e) => e['id'] == id);
    if (idx < 0) return;
    setState(() => _extensions[idx]['enabled'] = enabled);
    _saveData();
    _registerExtensions();
  }

  void _removeExtension(String id) {
    setState(() => _extensions.removeWhere((e) => e['id'] == id));
    _saveData();
    _registerExtensions();
  }

  bool _installExtension(Map<String, dynamic> ext) {
    final id = '${ext['id'] ?? ''}'.trim();
    final name = '${ext['name'] ?? ''}'.trim();
    if (id.isEmpty || name.isEmpty) return false;
    final normalized = <String, dynamic>{
      'id': id,
      'name': name,
      'version': '${ext['version'] ?? '1.0'}',
      'description': '${ext['description'] ?? ''}',
      'enabled': ext['enabled'] != false,
      'permissions': [
        for (final p in (ext['permissions'] as List? ?? const []))
          if ('$p'.trim().isNotEmpty) '$p'.trim()
      ],
      'matches': [
        for (final m in (ext['matches'] as List? ?? const []))
          if ('$m'.trim().isNotEmpty) '$m'.trim()
      ],
      'rules': [
        for (final r in (ext['rules'] as List? ?? const []))
          if (r is Map) Map<String, dynamic>.from(r)
      ],
      'scripts': [
        for (final sc in (ext['scripts'] as List? ?? const []))
          if (sc is Map) Map<String, dynamic>.from(sc)
      ],
    };
    final idx = _extensions.indexWhere((e) => e['id'] == id);
    setState(() {
      if (idx >= 0) {
        _extensions[idx] = normalized;
      } else {
        _extensions.add(normalized);
      }
    });
    _saveData();
    _registerExtensions();
    return true;
  }

  Future<void> _showInstallExtensionDialog() async {
    final template = const JsonEncoder.withIndent('  ').convert({
      'id': 'my-extension',
      'name': 'My Extension',
      'version': '1.0',
      'description': 'Short description of what this extension does.',
      'enabled': true,
      'permissions': ['contentScripts'],
      'matches': ['*://*.example.com/*'],
      'rules': <Map<String, dynamic>>[],
      'scripts': [
        {
          'pattern': '*://*.example.com/*',
          'runAt': 'document_idle',
          'js': 'document.documentElement.classList.add("my-ext");'
        }
      ],
    });
    final controller = TextEditingController(text: template);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF11161D),
        title: const Text('Install extension from manifest JSON',
            style: TextStyle(color: Colors.white, fontSize: 15)),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: controller,
            maxLines: 14,
            style: const TextStyle(
                color: Colors.white, fontSize: 11.5, fontFamily: 'monospace'),
            decoration: const InputDecoration(
              filled: true,
              fillColor: Color(0xFF0B0E13),
              border: OutlineInputBorder(),
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () {
              try {
                final decoded = jsonDecode(controller.text);
                if (decoded is! Map)
                  throw const FormatException('manifest must be a JSON object');
                final ext = Map<String, dynamic>.from(decoded);
                // Capture messenger before pop; State context stays valid.
                Navigator.pop(ctx);
                if (_installExtension(ext)) {
                  _snack('Installed ${ext['name']}');
                } else {
                  _snack('Manifest needs non-empty id and name');
                }
              } catch (e) {
                _snack('Invalid manifest JSON: $e');
              }
            },
            child: const Text('Install'),
          ),
        ],
      ),
    );
    controller.dispose();
  }

  Future<void> _showExtensionPage(Map<String, dynamic> ext) async {
    final id = '${ext['id']}';
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return StatefulBuilder(builder: (ctx, setSheetState) {
          final current =
              _extensions.firstWhere((e) => e['id'] == id, orElse: () => ext);
          final enabled = current['enabled'] != false;
          final perms = (current['permissions'] as List?) ?? const [];
          final matches = (current['matches'] as List?) ?? const [];
          final rules = (current['rules'] as List?) ?? const [];
          final scripts = (current['scripts'] as List?) ?? const [];
          return SafeArea(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 620),
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(18, 12, 18, 24),
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: 14),
                      decoration: BoxDecoration(
                          color: Colors.white24,
                          borderRadius: BorderRadius.circular(2)),
                    ),
                  ),
                  Row(
                    children: [
                      Container(
                        width: 42,
                        height: 42,
                        decoration: BoxDecoration(
                          color: const Color(0xFF1B2430),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: const Icon(Icons.extension_rounded,
                            color: kAccent, size: 22),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('${current['name']}',
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700)),
                            Text('v${current['version'] ?? '1.0'} · $id',
                                style: const TextStyle(
                                    color: Color(0xFF8B98A9), fontSize: 11)),
                          ],
                        ),
                      ),
                      Switch(
                        value: enabled,
                        onChanged: (v) {
                          _setExtensionEnabled(id, v);
                          setSheetState(() {});
                          setState(() {});
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text('${current['description'] ?? ''}',
                      style: const TextStyle(
                          color: Color(0xFFB8C4D6),
                          fontSize: 12.5,
                          height: 1.4)),
                  const SizedBox(height: 14),
                  _label('Permissions'),
                  if (perms.isEmpty)
                    const Text('No permissions requested',
                        style:
                            TextStyle(color: Color(0xFF8B98A9), fontSize: 12))
                  else
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final p in perms)
                          Chip(
                            label: Text('$p',
                                style: const TextStyle(
                                    color: Colors.white, fontSize: 11)),
                            backgroundColor: const Color(0xFF1B2430),
                            side: const BorderSide(color: Color(0x22FFFFFF)),
                            visualDensity: VisualDensity.compact,
                          ),
                      ],
                    ),
                  const SizedBox(height: 12),
                  _label('Host matches'),
                  Text(
                      matches.isEmpty
                          ? 'None'
                          : matches.map((m) => '$m').join('\n'),
                      style: const TextStyle(
                          color: Color(0xFFB8C4D6),
                          fontSize: 11.5,
                          fontFamily: 'monospace')),
                  const SizedBox(height: 12),
                  _label('Network rules (${rules.length})'),
                  Text(
                      rules.isEmpty
                          ? 'None'
                          : rules
                              .map((r) => r is Map
                                  ? '${r['action'] ?? 'block'} ${r['pattern']} [${r['kinds'] ?? ''}]'
                                  : '$r')
                              .join('\n'),
                      style: const TextStyle(
                          color: Color(0xFFB8C4D6),
                          fontSize: 11.5,
                          fontFamily: 'monospace')),
                  const SizedBox(height: 12),
                  _label('Content scripts (${scripts.length})'),
                  Text(
                      scripts.isEmpty
                          ? 'None'
                          : scripts
                              .map((sc) => sc is Map
                                  ? '${sc['runAt'] ?? sc['run_at'] ?? 'document_idle'} ${sc['pattern']}'
                                  : '$sc')
                              .join('\n'),
                      style: const TextStyle(
                          color: Color(0xFFB8C4D6),
                          fontSize: 11.5,
                          fontFamily: 'monospace')),
                  const SizedBox(height: 18),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () {
                            Navigator.pop(ctx);
                            _showInstallExtensionDialog();
                          },
                          icon: const Icon(Icons.edit_rounded, size: 16),
                          label: const Text('Install JSON…'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(
                              backgroundColor: const Color(0xFFB3261E)),
                          onPressed: () {
                            Navigator.pop(ctx);
                            _removeExtension(id);
                            _snack('Removed ${current['name']}');
                          },
                          icon: const Icon(Icons.delete_outline_rounded,
                              size: 16),
                          label: const Text('Remove'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        });
      },
    );
  }

  Future<void> _showExtensionsSheet() async {
    final catalog = _storeCatalog();
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return StatefulBuilder(builder: (ctx, setSheetState) {
          void refresh(VoidCallback fn) {
            setState(fn);
            setSheetState(() {});
          }

          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.72,
            minChildSize: 0.4,
            maxChildSize: 0.94,
            builder: (_, controller) {
              return ListView(
                controller: controller,
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: 12),
                      decoration: BoxDecoration(
                          color: Colors.white24,
                          borderRadius: BorderRadius.circular(2)),
                    ),
                  ),
                  Row(
                    children: [
                      const Icon(Icons.extension_rounded,
                          color: kAccent, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                            'Extensions · ${_extensions.length} installed',
                            style: const TextStyle(
                                color: Colors.white,
                                fontSize: 16,
                                fontWeight: FontWeight.w700)),
                      ),
                      TextButton.icon(
                        onPressed: () {
                          Navigator.pop(ctx);
                          _showInstallExtensionDialog();
                        },
                        icon: const Icon(Icons.add_rounded, size: 16),
                        label:
                            const Text('JSON', style: TextStyle(fontSize: 12)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Installed extensions register rules and content scripts with the Rust engine immediately; permissions are shown on each extension page.',
                    style: TextStyle(color: Color(0xFF8B98A9), fontSize: 11.5),
                  ),
                  const SizedBox(height: 12),
                  _label('Installed (${_extensions.length})'),
                  if (_extensions.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 10),
                      child: Text('No extensions installed.',
                          style: TextStyle(
                              color: Color(0xFF8B98A9), fontSize: 12.5)),
                    )
                  else
                    for (final ext
                        in List<Map<String, dynamic>>.from(_extensions))
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        leading: const Icon(Icons.extension_rounded,
                            color: Colors.white70, size: 20),
                        title: Text(
                            '${ext['name']} · v${ext['version'] ?? '1.0'}',
                            style: const TextStyle(
                                color: Colors.white, fontSize: 13)),
                        subtitle: Text('${ext['description'] ?? ''}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Color(0xFF8B98A9), fontSize: 11)),
                        onTap: () {
                          Navigator.pop(ctx);
                          _showExtensionPage(ext);
                        },
                        trailing: Switch(
                          value: ext['enabled'] != false,
                          onChanged: (v) {
                            refresh(() => _extensions[_extensions.indexWhere(
                                (e) => e['id'] == ext['id'])]['enabled'] = v);
                            _saveData();
                            _registerExtensions();
                          },
                        ),
                      ),
                  const SizedBox(height: 10),
                  _label('Store'),
                  for (final item in catalog)
                    Builder(builder: (context) {
                      final installed =
                          _extensions.any((e) => e['id'] == item['id']);
                      return ListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        leading: const Icon(Icons.storefront_rounded,
                            color: Color(0xFF8B98A9), size: 20),
                        title: Text('${item['name']} · v${item['version']}',
                            style: const TextStyle(
                                color: Colors.white, fontSize: 13)),
                        subtitle: Text(
                            '${item['description']} · permissions: ${((item['permissions'] as List?) ?? const []).join(', ')}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Color(0xFF8B98A9), fontSize: 11)),
                        trailing: installed
                            ? const Icon(Icons.check_rounded,
                                color: Color(0xFF4F8CFF), size: 20)
                            : TextButton(
                                onPressed: () {
                                  refresh(() {
                                    _installExtension(
                                        Map<String, dynamic>.from(item));
                                  });
                                  _snack('Installed ${item['name']}');
                                },
                                child: const Text('Install',
                                    style: TextStyle(fontSize: 12)),
                              ),
                      );
                    }),
                ],
              );
            },
          );
        });
      },
    );
  }

  Future<void> _showSyncSheet() async {
    await showSyncSheet(
      context,
      localData: {
        'bookmarks': _bookmarks,
        'history': _historyLog,
        'passwords': _passwords,
        'searchEngine': _searchEngine,
        'zoom': _zoom,
        'extensions': _extensions,
      },
      onApply: (SyncSnapshot merged) async {
        if (!mounted) return;
        setState(() {
          _bookmarks = List<Map<String, String>>.from(merged.bookmarks);
          _historyLog = List<Map<String, dynamic>>.from(merged.history);
          _passwords = List<Map<String, String>>.from(merged.savedPasswords);
          _searchEngine = merged.searchEngine;
          _zoom = merged.zoom.clamp(0.5, 2.0).toDouble();
          _extensions = List<Map<String, dynamic>>.from(merged.extensions);
        });
        _saveData();
        _registerExtensions();
        _snack(
            'Synced: ${_bookmarks.length} bookmarks, ${_historyLog.length} history, ${_passwords.length} passwords');
      },
    );
  }

  McpPermissionPolicy get _mcpPolicy => McpPermissionPolicy(
        allowRead: true,
        allowEval: _mcpAllowEval,
        allowNavigation: _mcpAllowNavigation,
        allowInteraction: _mcpAllowInteraction,
      );

  void _updateMcpPolicy({
    bool? allowEval,
    bool? allowNavigation,
    bool? allowInteraction,
  }) {
    if (!mounted) return;
    setState(() {
      if (allowEval != null) _mcpAllowEval = allowEval;
      if (allowNavigation != null) _mcpAllowNavigation = allowNavigation;
      if (allowInteraction != null) _mcpAllowInteraction = allowInteraction;
    });
    _mcpServer?.server.tools.updatePolicy(_mcpPolicy);
  }

  CallbackMcpSession _buildMcpSession() {
    void requirePage() {
      if (_isHome) {
        throw const McpToolException(
            'No page loaded: the home screen is active.');
      }
    }

    return CallbackMcpSession(
      adapterNameValue: 'flutter-shell',
      onNavigate: (url) async {
        await _navigate(url);
        if (!mounted) {
          throw const McpToolException('Browser view is closed');
        }
        return <String, dynamic>{
          'ok': true,
          'url': _entry.url,
          'title': _entry.title,
          if (_entry.error != null) 'error': _entry.error,
        };
      },
      onBack: () async {
        final before = _entry.url;
        _goBack();
        return <String, dynamic>{
          'ok': true,
          'changed': _entry.url != before,
          'url': _entry.url,
          'title': _entry.title,
        };
      },
      onForward: () async {
        final before = _entry.url;
        _goForward();
        return <String, dynamic>{
          'ok': true,
          'changed': _entry.url != before,
          'url': _entry.url,
          'title': _entry.title,
        };
      },
      onReload: () async {
        final entry = _entry;
        if (_isInternalUrl(entry.url)) {
          _reload();
        } else {
          await _navigate(
            entry.url,
            replace: true,
            postBody: entry.postBody,
            postContentType: entry.postContentType,
            multipartFields: entry.postMultipartFields,
            multipartFiles: entry.postMultipartFiles,
          );
        }
        return <String, dynamic>{
          'ok': true,
          'url': _entry.url,
          'title': _entry.title,
          if (_entry.error != null) 'error': _entry.error,
        };
      },
      onEvaluate: (script) async {
        requirePage();
        final data = evaluateOnEngine(_engine, script);
        if (mounted) _refreshEngineScene();
        return data;
      },
      onSnapshot: ({required int maxChars, required int maxBoxes}) async {
        final scene = _isHome ? null : (_scene ?? _engine.sceneJson());
        final scrollY =
            _scrollController.hasClients ? _scrollController.offset : 0.0;
        return buildBrowserSnapshot(
          title: _entry.title,
          url: _entry.url,
          html: _isHome ? '' : _entry.html,
          scene: scene,
          maxChars: maxChars,
          maxBoxes: maxBoxes,
          scrollY: scrollY,
        );
      },
      onGetScene: ({required int maxBoxes}) async {
        final scene = _isHome
            ? EngineScene(width: 0, height: 0, background: '#000000', boxes: const [])
            : (_scene ?? _engine.sceneJson());
        return sceneToJson(scene, maxBoxes: maxBoxes);
      },
      onClick: ({String? selector, double? x, double? y}) async {
        requirePage();
        if (selector != null) {
          final res = clickSelectorWithEngine(_engine, selector);
          if (res['clicked'] != true) {
            throw McpToolException(
                '${res['error'] ?? 'Click failed for selector: $selector'}');
          }
          _refreshEngineScene();
          return <String, dynamic>{
            'clicked': true,
            'selector': selector,
            'url': _entry.url,
            'title': _entry.title,
          };
        }
        if (x == null || y == null) {
          throw const McpToolException(
              'Click requires selector or both x and y');
        }
        final scene = _scene ?? _engine.sceneJson();
        final scrollY =
            _scrollController.hasClients ? _scrollController.offset : 0.0;
        final box = findSceneBoxAtPoint(scene, x, y + scrollY);
        if (box == null) {
          throw McpToolException(
              'No interactive scene box at ${x.toStringAsFixed(1)},${y.toStringAsFixed(1)}');
        }
        _onEngineClick(box.domId);
        return <String, dynamic>{
          'clicked': true,
          'domId': box.domId,
          'kind': box.kind,
          'point': <String, dynamic>{'x': x, 'y': y},
          'url': _entry.url,
          'title': _entry.title,
        };
      },
      onType: ({
        String? selector,
        required String text,
        bool submit = false,
      }) async {
        requirePage();
        final res = typeIntoEngine(_engine,
            selector: selector, text: text, submit: submit);
        if (res['ok'] != true) {
          throw McpToolException('${res['error'] ?? 'Typing failed'}');
        }
        _refreshEngineScene();
        return <String, dynamic>{
          ...res,
          'url': _entry.url,
          'title': _entry.title,
        };
      },
      onSetValue: ({
        required String selector,
        required String value,
      }) async {
        requirePage();
        final res = typeIntoEngine(_engine,
            selector: selector, text: value, submit: false);
        if (res['ok'] != true) {
          throw McpToolException('${res['error'] ?? 'set_value failed'}');
        }
        _refreshEngineScene();
        return <String, dynamic>{
          ...res,
          'url': _entry.url,
          'title': _entry.title,
        };
      },
      onScroll: ({required double dx, required double dy}) async {
        requirePage();
        var scrollY =
            _scrollController.hasClients ? _scrollController.offset : 0.0;
        if (_scrollController.hasClients) {
          final max = _scrollController.position.maxScrollExtent;
          final target = (scrollY + dy).clamp(0.0, max).toDouble();
          _scrollController.jumpTo(target);
          scrollY = _scrollController.offset;
          if (mounted) setState(() {});
        }
        return <String, dynamic>{
          'ok': true,
          'dx': dx,
          'dy': dy,
          'scrollX': 0,
          'scrollY': scrollY,
        };
      },
      onScreenshot: ({required String format}) async {
        requirePage();
        if (!mounted) {
          throw const McpToolException('Browser view is closed');
        }
        final captured = await captureBoundaryPixels(_pageCaptureKey);
        if (captured == null) {
          throw const McpToolException(
              'Screenshot unavailable: page capture failed.');
        }
        final png =
            encodeRgbPng(captured.width, captured.height, captured.rgb);
        return <String, dynamic>{
          'mimeType': 'image/png',
          'width': captured.width,
          'height': captured.height,
          'base64': base64Encode(png),
        };
      },
      onConsoleLogs: ({required int limit}) async {
        final all = decodeJsLogs(_engine.jsLogs());
        final slice =
            all.length > limit ? all.sublist(all.length - limit) : all;
        final lastError = _engine.jsLastError().trim();
        return <String, dynamic>{
          'logs': slice,
          'count': all.length,
          if (lastError.isNotEmpty) 'lastError': lastError,
        };
      },
      onNetworkLog: ({required int limit}) async {
        final slice = _networkLog
            .take(limit)
            .map((e) => Map<String, dynamic>.from(e))
            .toList(growable: false);
        return <String, dynamic>{
          'entries': slice,
          'count': _networkLog.length,
        };
      },
      onTabsList: () async => <String, dynamic>{
        'tabs': <Map<String, dynamic>>[
          for (var i = 0; i < _tabs.length; i++)
            <String, dynamic>{
              'index': i,
              'title': _tabs[i].page.title,
              'url': _tabs[i].page.url,
              'incognito': _tabs[i].incognito,
              'active': i == _activeTab,
            },
        ],
        'activeIndex': _activeTab,
      },
      onSelectTab: ({required int index}) async {
        if (index < 0 || index >= _tabs.length) {
          throw McpToolException(
              'Tab index $index out of range (0..${_tabs.length - 1})');
        }
        _selectTab(index);
        return <String, dynamic>{
          'ok': true,
          'selected': index,
          'activeIndex': _activeTab,
          'url': _entry.url,
          'title': _entry.title,
        };
      },
    );
  }

  Future<void> _startMcpBridge() async {
    if (_mcpServer?.isRunning == true) return;
    final session = _buildMcpSession();
    final rpc = BrowserMcpServer(
      session: session,
      policy: _mcpPolicy,
      onAudit: (entry) {
        if (mounted) setState(() {});
      },
    );
    final server = BrowserMcpHttpServer(
      server: rpc,
      requestedPort: 0,
      onLog: (message) {
        if (Platform.environment['BROWSER_DEBUG'] == '1') {
          stderr.writeln('[mcp] $message');
        }
      },
    );
    await server.start();
    if (!mounted) {
      await server.stop();
      await session.close();
      return;
    }
    setState(() => _mcpServer = server);
  }

  Future<void> _stopMcpBridge() async {
    final server = _mcpServer;
    _mcpServer = null;
    if (server != null) {
      await server.server.session.close();
      await server.stop();
    }
    if (mounted) setState(() {});
  }

  Future<void> _showMcpSheet() async {
    var busy = false;
    Timer? refreshTimer;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return StatefulBuilder(builder: (ctx, setSheetState) {
          refreshTimer ??=
              Timer.periodic(const Duration(milliseconds: 500), (_) {
            if (ctx.mounted) setSheetState(() {});
          });
          final server = _mcpServer;
          final active =
              (server != null && server.isRunning) ? server : null;
          final entries = active == null
              ? const <McpAuditEntry>[]
              : active.server.tools.audit
                  .snapshot(limit: 30)
                  .reversed
                  .toList(growable: false);
          const mono = TextStyle(
              color: Color(0xFFC9D4E3),
              fontSize: 11.5,
              fontFamily: 'monospace');
          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.78,
            minChildSize: 0.4,
            maxChildSize: 0.95,
            builder: (_, controller) {
              return Padding(
                padding: EdgeInsets.only(
                    bottom: MediaQuery.of(ctx).viewInsets.bottom),
                child: ListView(
                  controller: controller,
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
                  children: [
                    Center(
                      child: Container(
                        width: 40,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                            color: Colors.white24,
                            borderRadius: BorderRadius.circular(2)),
                      ),
                    ),
                    Row(
                      children: [
                        const Icon(Icons.hub_outlined,
                            color: kAccent, size: 20),
                        const SizedBox(width: 8),
                        const Expanded(
                          child: Text('MCP bridge',
                              style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700)),
                        ),
                        IconButton(
                          tooltip: 'Refresh',
                          onPressed: () => setSheetState(() {}),
                          icon: const Icon(Icons.refresh_rounded,
                              color: Colors.white54, size: 20),
                        ),
                        IconButton(
                          tooltip: 'Close',
                          onPressed: () => Navigator.pop(ctx),
                          icon: const Icon(Icons.close_rounded,
                              color: Colors.white54, size: 20),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'Opt-in loopback MCP server for external agents (desktop AI clients, IDEs, scripts). '
                      'Off by default, binds 127.0.0.1 only, and requires the bearer token below. '
                      'Only browser tools are exposed — no filesystem or shell tools.',
                      style: TextStyle(
                          color: Color(0xFF8B98A9), fontSize: 12),
                    ),
                    const SizedBox(height: 8),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      secondary: const Icon(Icons.hub_outlined,
                          color: kAccent, size: 20),
                      title: const Text('Enable MCP bridge',
                          style: TextStyle(
                              color: Colors.white, fontSize: 13.5)),
                      subtitle: Text(
                        active != null
                            ? 'Listening on ${active.bindAddress}:${active.port}'
                            : 'Stopped — no background server',
                        style: const TextStyle(
                            color: Color(0xFF8B98A9), fontSize: 11),
                      ),
                      value: active != null,
                      onChanged: busy
                          ? null
                          : (value) async {
                              setSheetState(() => busy = true);
                              try {
                                if (value) {
                                  await _startMcpBridge();
                                } else {
                                  await _stopMcpBridge();
                                }
                              } catch (e) {
                                _snack('MCP bridge: $e');
                              } finally {
                                if (ctx.mounted) {
                                  setSheetState(() => busy = false);
                                }
                              }
                            },
                    ),
                    if (active != null) ...[
                      const SizedBox(height: 6),
                      _label('HTTP endpoint (loopback only)'),
                      SelectableText(active.endpoint, style: mono),
                      const SizedBox(height: 10),
                      _label('Bearer token (random per start)'),
                      Row(
                        children: [
                          Expanded(
                            child: SelectableText(active.token, style: mono),
                          ),
                          IconButton(
                            tooltip: 'Copy token',
                            onPressed: () {
                              Clipboard.setData(
                                  ClipboardData(text: active.token));
                              _snack('MCP token copied');
                            },
                            icon: const Icon(Icons.copy_rounded,
                                color: Colors.white54, size: 18),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      _label('Permissions (read access is always on)'),
                      SwitchListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Allow navigation',
                            style: TextStyle(
                                color: Colors.white, fontSize: 13)),
                        subtitle: const Text(
                            'browser_navigate / back / forward / reload / tabs_select',
                            style: TextStyle(
                                color: Color(0xFF8B98A9), fontSize: 11)),
                        value: _mcpAllowNavigation,
                        onChanged: (v) {
                          _updateMcpPolicy(allowNavigation: v);
                          setSheetState(() {});
                        },
                      ),
                      SwitchListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Allow JS eval',
                            style: TextStyle(
                                color: Colors.white, fontSize: 13)),
                        subtitle: const Text(
                            'browser_eval_js and expression waits',
                            style: TextStyle(
                                color: Color(0xFF8B98A9), fontSize: 11)),
                        value: _mcpAllowEval,
                        onChanged: (v) {
                          _updateMcpPolicy(allowEval: v);
                          setSheetState(() {});
                        },
                      ),
                      SwitchListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Allow input & scroll',
                            style: TextStyle(
                                color: Colors.white, fontSize: 13)),
                        subtitle: const Text(
                            'browser_click / type / set_value / scroll',
                            style: TextStyle(
                                color: Color(0xFF8B98A9), fontSize: 11)),
                        value: _mcpAllowInteraction,
                        onChanged: (v) {
                          _updateMcpPolicy(allowInteraction: v);
                          setSheetState(() {});
                        },
                      ),
                      const SizedBox(height: 8),
                      _label('Client config example'),
                      _codeBlock(jsonEncode(<String, dynamic>{
                        'mcpServers': <String, dynamic>{
                          'rust-browser': <String, dynamic>{
                            'type': 'http',
                            'url': active.endpoint,
                            'headers': <String, dynamic>{
                              'Authorization': 'Bearer ${active.token}',
                            },
                          },
                        },
                      })),
                      const SizedBox(height: 10),
                      _label('Recent tool calls (${entries.length})'),
                      if (entries.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 16),
                          child: Text('No tool calls yet.',
                              style: TextStyle(
                                  color: Color(0xFF8B98A9), fontSize: 12)),
                        )
                      else
                        for (final entry in entries)
                          Container(
                            margin: const EdgeInsets.only(bottom: 5),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 9, vertical: 7),
                            decoration: BoxDecoration(
                              color: const Color(0xFF0B0E13),
                              borderRadius: BorderRadius.circular(8),
                              border:
                                  Border.all(color: const Color(0x14FFFFFF)),
                            ),
                            child: SelectableText(
                              entry.summary(),
                              style: TextStyle(
                                color: entry.ok
                                    ? const Color(0xFF7EE787)
                                    : const Color(0xFFFF8A80),
                                fontSize: 11,
                                fontFamily: 'monospace',
                              ),
                            ),
                          ),
                    ] else ...[
                      const SizedBox(height: 8),
                      const Text(
                        'Enable the switch above to start a temporary server on a random loopback port. '
                        'Permissions start in read-only mode; enable navigation, eval, or input only when needed.',
                        style: TextStyle(
                            color: Color(0xFF8B98A9), fontSize: 12),
                      ),
                      const SizedBox(height: 12),
                      _label('Standalone CLI equivalent'),
                      _codeBlock(
                          'dart run tool/browser_mcp_server.dart --stdio --allow-navigation --allow-eval --allow-interaction'),
                      const SizedBox(height: 8),
                      const Text(
                        'Stdio mode keeps stdout for JSON-RPC frames and logs to stderr. HTTP mode prints the endpoint and token on start.',
                        style: TextStyle(
                            color: Color(0xFF8B98A9), fontSize: 12),
                      ),
                    ],
                  ],
                ),
              );
            },
          );
        });
      },
    );
    refreshTimer?.cancel();
  }

  Future<void> _showDevToolsSheet() async {
    var tab = 0;
    String evalOut = '';
    final evalController = TextEditingController();
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return StatefulBuilder(builder: (ctx, setSheetState) {
          final boxes = _scene?.boxes ?? const <SceneBox>[];
          final logs = _engine.jsLogs();
          final err = _engine.jsLastError();
          Widget tabButton(String label, int index, IconData icon) {
            final active = tab == index;
            return Expanded(
              child: TextButton.icon(
                onPressed: () => setSheetState(() => tab = index),
                style: TextButton.styleFrom(
                  backgroundColor: active
                      ? const Color(0xFF1D3557)
                      : const Color(0xFF171E27),
                  foregroundColor:
                      active ? Colors.white : const Color(0xFF8B98A9),
                  padding: const EdgeInsets.symmetric(vertical: 8),
                ),
                icon: Icon(icon, size: 15),
                label: Text(label, style: const TextStyle(fontSize: 12)),
              ),
            );
          }

          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.78,
            minChildSize: 0.4,
            maxChildSize: 0.95,
            builder: (_, controller) {
              return Padding(
                padding: EdgeInsets.only(
                    bottom: MediaQuery.of(ctx).viewInsets.bottom),
                child: ListView(
                  controller: controller,
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
                  children: [
                    Center(
                      child: Container(
                        width: 40,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                            color: Colors.white24,
                            borderRadius: BorderRadius.circular(2)),
                      ),
                    ),
                    Row(
                      children: [
                        const Icon(Icons.bug_report_outlined,
                            color: kAccent, size: 20),
                        const SizedBox(width: 8),
                        const Expanded(
                          child: Text('DevTools inspector',
                              style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700)),
                        ),
                        IconButton(
                          tooltip: 'Refresh',
                          onPressed: () => setSheetState(() {}),
                          icon: const Icon(Icons.refresh_rounded,
                              color: Colors.white54, size: 20),
                        ),
                        IconButton(
                          tooltip: 'Close',
                          onPressed: () => Navigator.pop(ctx),
                          icon: const Icon(Icons.close_rounded,
                              color: Colors.white54, size: 20),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        tabButton('Console', 0, Icons.terminal_rounded),
                        const SizedBox(width: 6),
                        tabButton('Network', 1, Icons.travel_explore_rounded),
                        const SizedBox(width: 6),
                        tabButton('Elements', 2, Icons.widgets_outlined),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (tab == 0) ...[
                      if (err.isNotEmpty)
                        Container(
                          width: double.infinity,
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: const Color(0xFF2A1414),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: const Color(0x55FF5252)),
                          ),
                          child: SelectableText('ERROR: $err',
                              style: const TextStyle(
                                  color: Color(0xFFFF8A80),
                                  fontSize: 11.5,
                                  fontFamily: 'monospace')),
                        ),
                      _label('Console output'),
                      _codeBlock(logs.isEmpty ? '[]' : logs),
                      const SizedBox(height: 12),
                      _label('Evaluate JavaScript in page realm'),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: evalController,
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontFamily: 'monospace'),
                              decoration: InputDecoration(
                                isDense: true,
                                filled: true,
                                fillColor: const Color(0xFF0B0E13),
                                hintText: 'document.title',
                                hintStyle: const TextStyle(
                                    color: Colors.white38, fontSize: 11.5),
                                border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(10),
                                    borderSide: BorderSide.none),
                              ),
                              onSubmitted: (_) {
                                try {
                                  final out =
                                      _engine.jsEval(evalController.text);
                                  setSheetState(() => evalOut = '=> $out');
                                } catch (e) {
                                  setSheetState(() => evalOut = 'Error: $e');
                                }
                                if (mounted) {
                                  setState(() => _scene = _engine.sceneJson());
                                }
                                _drainEngineScrollRequests();
                              },
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            onPressed: () {
                              try {
                                final out = _engine.jsEval(evalController.text);
                                setSheetState(() => evalOut = '=> $out');
                              } catch (e) {
                                setSheetState(() => evalOut = 'Error: $e');
                              }
                              if (mounted) {
                                setState(() => _scene = _engine.sceneJson());
                              }
                              _drainEngineScrollRequests();
                            },
                            child: const Text('Run'),
                          ),
                        ],
                      ),
                      if (evalOut.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: SelectableText(evalOut,
                              style: const TextStyle(
                                  color: Color(0xFF7EE787),
                                  fontSize: 12,
                                  fontFamily: 'monospace')),
                        ),
                    ],
                    if (tab == 1) ...[
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                                '${_networkLog.length} requests (newest first)',
                                style: const TextStyle(
                                    color: Color(0xFF8B98A9), fontSize: 11.5)),
                          ),
                          TextButton(
                            onPressed: () {
                              setState(() => _networkLog.clear());
                              setSheetState(() {});
                            },
                            child: const Text('Clear',
                                style: TextStyle(fontSize: 12)),
                          ),
                        ],
                      ),
                      if (_networkLog.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 20),
                          child: Text('No network activity recorded yet.',
                              style: TextStyle(
                                  color: Color(0xFF8B98A9), fontSize: 12.5)),
                        )
                      else
                        for (final n
                            in List<Map<String, dynamic>>.from(_networkLog))
                          Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: const Color(0xFF0B0E13),
                              borderRadius: BorderRadius.circular(10),
                              border:
                                  Border.all(color: const Color(0x14FFFFFF)),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Text('${n["method"]}',
                                        style: const TextStyle(
                                            color: Color(0xFF7EE787),
                                            fontSize: 11,
                                            fontWeight: FontWeight.w700,
                                            fontFamily: 'monospace')),
                                    const SizedBox(width: 8),
                                    Text('${n["status"]}',
                                        style: TextStyle(
                                            color:
                                                (n["status"] as int?) == 200 ||
                                                        n["status"] == 304
                                                    ? const Color(0xFF7EE787)
                                                    : const Color(0xFFFF8A80),
                                            fontSize: 11,
                                            fontFamily: 'monospace')),
                                    const SizedBox(width: 8),
                                    Text('${n["type"]}',
                                        style: const TextStyle(
                                            color: Color(0xFF8B98A9),
                                            fontSize: 10.5)),
                                    const Spacer(),
                                    Text(
                                        '${n["ms"]} ms · ${_formatBytes((n["size"] as num?)?.toInt() ?? 0)}',
                                        style: const TextStyle(
                                            color: Color(0xFF8B98A9),
                                            fontSize: 10.5)),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                SelectableText('${n["url"]}',
                                    style: const TextStyle(
                                        color: Color(0xFFC9D4E3),
                                        fontSize: 11,
                                        fontFamily: 'monospace')),
                                if (n['error'] != null)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 3),
                                    child: Text('${n["error"]}',
                                        style: const TextStyle(
                                            color: Color(0xFFFF8A80),
                                            fontSize: 10.5)),
                                  ),
                              ],
                            ),
                          ),
                    ],
                    if (tab == 2) ...[
                      Row(
                        children: [
                          Expanded(
                            child: Text('${boxes.length} scene boxes',
                                style: const TextStyle(
                                    color: Color(0xFF8B98A9), fontSize: 11.5)),
                          ),
                          if (_highlightBoxId != null)
                            TextButton(
                              onPressed: () {
                                setState(() => _highlightBoxId = null);
                                setSheetState(() {});
                              },
                              child: const Text('Clear highlight',
                                  style: TextStyle(fontSize: 12)),
                            ),
                        ],
                      ),
                      const Text(
                        'Tap a box to highlight it on the page. Scene boxes are read-only layout output.',
                        style:
                            TextStyle(color: Color(0xFF8B98A9), fontSize: 11),
                      ),
                      const SizedBox(height: 8),
                      if (boxes.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 20),
                          child: Text('No scene boxes (open a page first).',
                              style: TextStyle(
                                  color: Color(0xFF8B98A9), fontSize: 12.5)),
                        )
                      else
                        for (final b in boxes.take(160))
                          InkWell(
                            onTap: () {
                              Navigator.pop(ctx);
                              setState(() => _highlightBoxId = b.id);
                              _snack(
                                  'Highlighted ${b.kind} #${b.id} at ${b.x.toStringAsFixed(0)},${b.y.toStringAsFixed(0)} ${b.w.toStringAsFixed(0)}×${b.h.toStringAsFixed(0)}');
                            },
                            child: Container(
                              margin: const EdgeInsets.only(bottom: 5),
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 9, vertical: 7),
                              decoration: BoxDecoration(
                                color: _highlightBoxId == b.id
                                    ? const Color(0xFF1D3557)
                                    : const Color(0xFF0B0E13),
                                borderRadius: BorderRadius.circular(8),
                                border:
                                    Border.all(color: const Color(0x14FFFFFF)),
                              ),
                              child: Row(
                                children: [
                                  SizedBox(
                                    width: 54,
                                    child: Text(b.kind,
                                        style: const TextStyle(
                                            color: Color(0xFF7EE787),
                                            fontSize: 10.5,
                                            fontFamily: 'monospace')),
                                  ),
                                  Expanded(
                                    child: Text(
                                      _boxSummary(b),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                          color: Color(0xFFC9D4E3),
                                          fontSize: 11),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                      '${b.x.toStringAsFixed(0)},${b.y.toStringAsFixed(0)} ${b.w.toStringAsFixed(0)}×${b.h.toStringAsFixed(0)}',
                                      style: const TextStyle(
                                          color: Color(0xFF8B98A9),
                                          fontSize: 9.5,
                                          fontFamily: 'monospace')),
                                ],
                              ),
                            ),
                          ),
                    ],
                  ],
                ),
              );
            },
          );
        });
      },
    );
    evalController.dispose();
  }

  String _boxSummary(SceneBox b) {
    if (b.kind == 'text') {
      final t = (b.text ?? '').replaceAll('\n', ' ');
      return t.length > 90 ? '${t.substring(0, 90)}…' : t;
    }
    if (b.href != null) return 'href=${b.href}';
    if (b.src != null) return 'src=${b.src}';
    if (b.kind == 'input' || b.kind == 'button') {
      return '${b.inputType} ${b.placeholder.isNotEmpty ? b.placeholder : (b.text ?? '')}'
          .trim();
    }
    if (b.bg != null) return 'bg=${b.bg}';
    return b.animation != null ? 'animated' : '';
  }

  String _formatBytes(int n) {
    if (n < 1024) return '$n B';
    if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(1)} KB';
    return '${(n / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  Future<void> _showEngineSheet() async {
    final rules = _engine.rulesJson();
    final scripts = _engine.scriptsJson('https://news.example.com/article');
    final jsLogs = _engine.jsLogs();
    final jsError = _engine.jsLastError();
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF11161D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.66,
          minChildSize: 0.35,
          maxChildSize: 0.92,
          builder: (_, controller) {
            return ListView(
              controller: controller,
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 24),
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                        color: Colors.white24,
                        borderRadius: BorderRadius.circular(2)),
                  ),
                ),
                const SizedBox(height: 14),
                const Row(
                  children: [
                    Icon(Icons.extension_rounded, color: kAccent, size: 20),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Extension runtime · inside the Rust engine',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                const Text(
                  'Network rules block document, stylesheet and media requests before '
                  'they leave the browser; content scripts are matched per URL and stage.',
                  style: TextStyle(color: Color(0xFF8B98A9), fontSize: 12),
                ),
                const SizedBox(height: 16),
                _label('Network rules'),
                _codeBlock(rules),
                const SizedBox(height: 14),
                _label(
                    'Content scripts matched for https://news.example.com/article'),
                _codeBlock(scripts),
                const SizedBox(height: 14),
                _label('Page JavaScript console'),
                _codeBlock(
                    jsError.isEmpty ? jsLogs : 'ERROR: $jsError\n$jsLogs'),
                const SizedBox(height: 14),
                _label('Try it from the address bar'),
                const Text(
                  'Enter https://ads.example.com/banner.js — engine_should_block() blocks it '
                  'before any fetch happens. Real pages load via HTTP, inline and external '
                  'scripts run in the Rust runtime, and links / inline video are clickable.',
                  style: TextStyle(color: Color(0xFF8B98A9), fontSize: 12),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _label(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text(
        text,
        style: const TextStyle(
            color: Color(0xFFC9D4E3),
            fontSize: 12.5,
            fontWeight: FontWeight.w600),
      ),
    );
  }

  Widget _codeBlock(String raw) {
    String pretty = raw;
    try {
      pretty = const JsonEncoder.withIndent('  ').convert(jsonDecode(raw));
    } catch (_) {}
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF0B0E13),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0x14FFFFFF)),
      ),
      child: SelectableText(
        pretty,
        style: const TextStyle(
          color: Color(0xFFB8C4D6),
          fontSize: 11.5,
          fontFamily: 'monospace',
          height: 1.35,
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Chrome
  // ---------------------------------------------------------------------------

  Widget _topIcon(IconData icon, VoidCallback? onTap,
      {String? tooltip, Color? color}) {
    return IconButton(
      icon: Icon(icon, size: 19, color: color ?? Colors.white70),
      padding: const EdgeInsets.all(4),
      constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
      onPressed: onTap,
      tooltip: tooltip,
    );
  }

  Widget _buildTopBar() {
    final tab = _tab;
    return Container(
      padding: const EdgeInsets.fromLTRB(2, 5, 2, 5),
      decoration: const BoxDecoration(
        color: Color(0xFF0B0E13),
        border: Border(bottom: BorderSide(color: Color(0x14FFFFFF))),
      ),
      child: Row(
        children: [
          _topIcon(
              Icons.arrow_back_ios_new_rounded, tab.index > 0 ? _goBack : null,
              tooltip: 'Back',
              color: tab.index > 0 ? Colors.white70 : Colors.white24),
          _topIcon(Icons.arrow_forward_ios_rounded,
              tab.index < tab.history.length - 1 ? _goForward : null,
              tooltip: 'Forward',
              color: tab.index < tab.history.length - 1
                  ? Colors.white70
                  : Colors.white24),
          _topIcon(Icons.home_rounded, _goHome, tooltip: 'Home'),
          Expanded(
            child: Container(
              height: 36,
              padding: const EdgeInsets.only(left: 10, right: 2),
              decoration: BoxDecoration(
                color: const Color(0xFF161B22),
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: const Color(0x22FFFFFF)),
              ),
              child: Row(
                children: [
                  Icon(
                    tab.incognito
                        ? Icons.privacy_tip_outlined
                        : (tab.page.url == 'engine://home'
                            ? Icons.home_rounded
                            : (tab.page.url.startsWith('https')
                                ? Icons.lock_outline_rounded
                                : Icons.language_rounded)),
                    size: 14,
                    color: tab.incognito ? kPlayerAccent : kAccent,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: TextField(
                      controller: _urlController,
                      focusNode: _urlFocus,
                      style:
                          const TextStyle(color: Colors.white, fontSize: 12.5),
                      cursorColor: kAccent,
                      textInputAction: TextInputAction.go,
                      onSubmitted: _onSubmit,
                      decoration: const InputDecoration(
                        isDense: true,
                        border: InputBorder.none,
                        hintText: 'Search or type URL',
                        hintStyle:
                            TextStyle(color: Colors.white38, fontSize: 12.5),
                      ),
                    ),
                  ),
                  GestureDetector(
                    onTap: _reload,
                    child: const Padding(
                      padding: EdgeInsets.all(7),
                      child: Icon(Icons.refresh_rounded,
                          size: 17, color: Colors.white54),
                    ),
                  ),
                ],
              ),
            ),
          ),
          _topIcon(Icons.download_rounded, _showDrmSheet,
              tooltip: 'DRM downloader (Widevine L3)'),
          _topIcon(Icons.more_vert_rounded, _showMenu, tooltip: 'Menu'),
        ],
      ),
    );
  }

  Widget _pill(IconData icon, String text, {VoidCallback? onTap}) {
    final child = Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
      decoration: BoxDecoration(
        color: const Color(0xFF151B23),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0x12FFFFFF)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 11, color: kAccent),
          const SizedBox(width: 4),
          Text(text,
              style: const TextStyle(color: Color(0xFFAAB7C8), fontSize: 10.5)),
        ],
      ),
    );
    if (onTap == null) return child;
    return GestureDetector(
        behavior: HitTestBehavior.opaque, onTap: onTap, child: child);
  }

  Widget _buildStatusBar() {
    final tab = _tab;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 6, 12, 6),
      decoration: const BoxDecoration(
        color: Color(0xFF0B0E13),
        border: Border(top: BorderSide(color: Color(0x14FFFFFF))),
      ),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _pill(
                      tab.incognito
                          ? Icons.privacy_tip_outlined
                          : Icons.tab_rounded,
                      '${_tabs.length} tab${_tabs.length == 1 ? '' : 's'}',
                      onTap: _showTabsSheet),
                  const SizedBox(width: 5),
                  _pill(Icons.memory_rounded, 'Rust engine'),
                  const SizedBox(width: 5),
                  _pill(Icons.movie_filter_outlined, 'FFmpeg'),
                  const SizedBox(width: 5),
                  _pill(Icons.extension_outlined, 'Ext'),
                ],
              ),
            ),
          ),
          const SizedBox(width: 6),
          Text(
            _entry.url.length > 28
                ? '${_entry.url.substring(0, 28)}…'
                : _entry.url,
            style: const TextStyle(
                color: Color(0xFF7D8A9C),
                fontSize: 10.5,
                fontFamily: 'monospace'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = _player;
    final entry = _entry;
    return Scaffold(
      backgroundColor: const Color(0xFF07090C),
      body: FocusTraversalGroup(
        policy: ReadingOrderTraversalPolicy(),
        child: Stack(
          children: [
            SafeArea(
              child: Column(
                children: [
                  _buildTopBar(),
                  if (_loading)
                    const SizedBox(
                      height: 2,
                      child: LinearProgressIndicator(
                          minHeight: 2,
                          color: kAccent,
                          backgroundColor: Color(0xFF151B23)),
                    ),
                  Expanded(
                    child: entry.url == 'engine://home'
                        ? HomeScreen(
                            searchController: _homeSearchController,
                            onSearch: _onHomeSearch,
                            onOpenUrl: (url) => _navigate(url),
                            onOpenBookmarks: _showBookmarksSheet,
                            onOpenHistory: _showHistorySheet,
                            onOpenTabs: _showTabsSheet,
                            onOpenDrm: _showDrmSheet,
                            bookmarks: _bookmarks,
                            history: _historyLog,
                            incognito: _tab.incognito,
                          )
                        : entry.error != null
                            ? _ErrorPage(url: entry.url, message: entry.error!)
                            : LayoutBuilder(
                                builder: (context, constraints) {
                                  final logicalW = constraints.maxWidth / _zoom;
                                  final logicalH =
                                      constraints.maxHeight / _zoom;
                                  if ((_lastViewportWidth - logicalW).abs() >
                                          0.01 ||
                                      (_lastViewportHeight - logicalH).abs() >
                                          0.01) {
                                    _lastViewportWidth = logicalW;
                                    _lastViewportHeight = logicalH;
                                    _engine.setViewport(logicalW, logicalH);
                                    compositorMetrics.viewportUpdates++;
                                  }
                                  final sameEntry =
                                      identical(entry, _loadedEntry);
                                  if (!sameEntry) {
                                    _engine.clearStylesheets();
                                    if (entry.css.isNotEmpty)
                                      _engine.addStylesheet(entry.css);
                                    _engine.clearModules();
                                    for (final mod in entry.modules.entries) {
                                      _engine.addModule(mod.key, mod.value);
                                    }
                                    _engine.setUrl(entry.url);
                                    if (entry.sandboxScene != null) {
                                      // Read-only sandbox scene: clear the
                                      // in-process JS realm so no stale
                                      // page timers/host callbacks run for
                                      // this tab while the sandbox scene is
                                      // painted.
                                      _engine.loadHtml('');
                                      _scene = entry.sandboxScene;
                                      _loadedEntry = entry;
                                      _loadedWidth = logicalW;
                                      _disposeDynamicAssets();
                                      _syncEventLoopActive();
                                    } else {
                                      if (Platform
                                              .environment['BROWSER_DEBUG'] ==
                                          '1')
                                        stderr.writeln(
                                            '[nav] loadHtml ${entry.html.length} chars css ${entry.css.length}');
                                      _scene = _engine.loadHtml(
                                          withFrameHostBridge(entry.html));
                                      if (Platform
                                              .environment['BROWSER_DEBUG'] ==
                                          '1')
                                        stderr.writeln(
                                            '[nav] loadHtml done boxes=${_scene?.boxes.length}');
                                      _loadedEntry = entry;
                                      _loadedWidth = logicalW;
                                      _setupDynamicAssets(entry);
                                      _syncEventLoopActive();
                                      _scheduleEngineNavigationCheck();
                                    }
                                  } else if ((_loadedWidth - logicalW).abs() >
                                      0.5) {
                                    if (!_sandboxSceneActive) {
                                      _scene = _engine.sceneJson();
                                    }
                                    _loadedWidth = logicalW;
                                  }
                                  final scene = _scene ??
                                      EngineScene.fromJsonString(
                                        '{"width":0,"height":0,"background":"#0d1117","boxes":[]}',
                                      );
                                  if (!_sandboxSceneActive) {
                                    _scheduleSceneAssets(entry, scene);
                                  }
                                  if (_translationText != null) {
                                    return _TranslationView(
                                      text: _translationText!,
                                      language: _translationTargetName ?? '',
                                      title: entry.title,
                                      onExit: () => setState(() {
                                        _translationText = null;
                                        _translationTargetName = null;
                                        _translationTargetCode = null;
                                      }),
                                      onRetranslate: _showTranslateSheet,
                                    );
                                  }
                                  if (_readerMode) {
                                    return _ReaderView(
                                      scene: scene,
                                      title: entry.title,
                                      onExit: () =>
                                          setState(() => _readerMode = false),
                                    );
                                  }
                                  final pageView = _PageView(
                                    key: ObjectKey(entry),
                                    scene: scene,
                                    controller: player,
                                    playerSrc: _playerSrc,
                                    playerError: _playerError,
                                    scrollController: _scrollController,
                                    baseUrl: entry.baseUrl,
                                    isDemo: entry.url == 'engine://demo',
                                    onNavigate: (url) => _navigate(url),
                                    onPlayVideo: (src) => _openVideo(
                                        entry.baseUrl, src,
                                        isDemo: entry.url == 'engine://demo'),
                                    onEngineClick: _onEngineClick,
                                    onEngineValue: _onEngineValue,
                                    onEngineSubmitForm: _onEngineSubmitForm,
                                    resourceLoader: _loadResource,
                                    frameLoader: _loadFrame,
                                    engine: _engine,
                                    highlightBoxId: _highlightBoxId,
                                    captureKey: _pageCaptureKey,
                                    bgImages: _bgImages,
                                    fontEpoch: _fontEpoch,
                                    bgImageEpoch: _bgImageEpoch,
                                    scrollBridge: _scrollBridge,
                                  );
                                  if ((_zoom - 1.0).abs() > 0.001) {
                                    return Transform.scale(
                                      scale: _zoom,
                                      alignment: Alignment.topLeft,
                                      child: SizedBox(
                                        width: logicalW,
                                        height: logicalH,
                                        child: pageView,
                                      ),
                                    );
                                  }
                                  return pageView;
                                },
                              ),
                  ),
                  if (!_isHome) _buildStatusBar(),
                ],
              ),
            ),
            if (player != null)
              AnimatedBuilder(
                animation: player,
                builder: (context, _) {
                  if (!player.pip || player.fullscreen)
                    return const SizedBox.shrink();
                  return Positioned(
                      right: 12,
                      bottom: 84,
                      child: FloatingPiP(controller: player));
                },
              ),
            if (player != null)
              AnimatedBuilder(
                animation: player,
                builder: (context, _) {
                  if (!player.fullscreen) return const SizedBox.shrink();
                  return Positioned.fill(
                      child: FullscreenPlayer(controller: player));
                },
              ),
          ],
        ),
      ),
    );
  }
}

class _ErrorPage extends StatelessWidget {
  final String url;
  final String message;

  const _ErrorPage({required this.url, required this.message});

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: const Color(0xFF0D1117),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cloud_off_rounded,
                  color: Color(0xFFFF8A80), size: 42),
              const SizedBox(height: 12),
              const Text('Page failed to load',
                  style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w700)),
              const SizedBox(height: 6),
              Text(url,
                  textAlign: TextAlign.center,
                  style:
                      const TextStyle(color: Color(0xFF8B98A9), fontSize: 12)),
              const SizedBox(height: 8),
              Text(message,
                  textAlign: TextAlign.center,
                  style:
                      const TextStyle(color: Color(0xFFFF8A80), fontSize: 12)),
            ],
          ),
        ),
      ),
    );
  }
}

/// Resolves a `<video src>` to a local file path or an HTTP(S) URL that the
/// Rust/FFmpeg player can open. Demo pages map to the bundled demo clip.
String? _resolveMediaSource(String baseUrl, String src,
    {required bool isDemo}) {
  final s = src.trim();
  if (s.isEmpty ||
      (isDemo && !s.contains('://')) ||
      (isDemo && s.endsWith('/demo.mp4'))) {
    return resolveDemoVideo();
  }
  if (s.startsWith('/') && File(s).existsSync()) return s;
  if (s.startsWith('file://')) {
    final p = Uri.tryParse(s)?.toFilePath();
    if (p != null && File(p).existsSync()) return p;
  }
  if (isDemo && s == 'demo.mp4') return resolveDemoVideo();
  return _resolveUrl(baseUrl, s);
}

String? _resolveUrl(String baseUrl, String src) {
  final s = src.trim();
  if (s.isEmpty) return null;
  final u = Uri.tryParse(s);
  if (u != null && u.hasScheme) {
    if (u.scheme == 'http' || u.scheme == 'https') return u.toString();
    return null;
  }
  if (baseUrl.isEmpty) return null;
  try {
    final resolved = Uri.parse(baseUrl).resolve(s);
    if (resolved.scheme == 'http' || resolved.scheme == 'https')
      return resolved.toString();
  } catch (_) {}
  return null;
}


/// Sandbox tokens recognised on `<iframe sandbox="...">`.
const Set<String> kIframeSandboxTokens = {
  'allow-scripts',
  'allow-same-origin',
  'allow-forms',
  'allow-popups',
  'allow-top-navigation',
  'allow-modals',
  'allow-pointer-lock',
  'allow-presentation',
  'allow-downloads',
};

/// Parsed iframe sandbox attribute. An absent attribute allows everything
/// ([present] is false); an empty `sandbox` attribute is present with an empty
/// token set (maximum restrictions).
class IframeSandbox {
  static const IframeSandbox unrestricted =
      IframeSandbox._(false, <String>{});

  final bool present;
  final Set<String> tokens;

  const IframeSandbox._(this.present, this.tokens);

  factory IframeSandbox.parse(String? attribute) {
    if (attribute == null) return unrestricted;
    final parsed = <String>{};
    for (final raw in attribute.toLowerCase().split(RegExp(r'\s+'))) {
      if (kIframeSandboxTokens.contains(raw)) parsed.add(raw);
    }
    return IframeSandbox._(true, Set<String>.unmodifiable(parsed));
  }

  bool allows(String token) =>
      !present || tokens.contains(token.toLowerCase());

  bool get allowsScripts => allows('allow-scripts');
  bool get allowsSameOrigin => allows('allow-same-origin');
  bool get allowsForms => allows('allow-forms');
  bool get allowsPopups => allows('allow-popups');
  bool get allowsTopNavigation => allows('allow-top-navigation');
  bool get allowsModals => allows('allow-modals');
  bool get allowsDownloads => allows('allow-downloads');
  bool get isOpaqueOrigin => present && !allowsSameOrigin;

  String toAttribute() {
    final sorted = tokens.toList()..sort();
    return sorted.join(' ');
  }
}

/// Returns the sandbox tokens present in [attribute] (unknown tokens ignored).
Set<String> parseSandboxTokens(String? attribute) =>
    IframeSandbox.parse(attribute).tokens;

/// Computes the effective sandbox for a nested frame: a parent's sandbox
/// restrictions always propagate to its descendants, intersected with the
/// child's own attribute.
String? combineIframeSandbox(String? parent, String? child) {
  if (parent == null) return child;
  final parentSandbox = IframeSandbox.parse(parent);
  final childSandbox =
      child == null ? parentSandbox : IframeSandbox.parse(child);
  final merged = parentSandbox.tokens.intersection(childSandbox.tokens).toList()
    ..sort();
  return merged.join(' ');
}

/// Serializes an origin for `postMessage` target-origin checks. Sandboxed
/// frames without `allow-same-origin` use the opaque `"null"` origin.
String frameOriginOf(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !uri.hasScheme) return '';
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'http' || scheme == 'https') {
    if (uri.host.isEmpty) return '';
    try {
      return uri.origin;
    } catch (_) {
      return '';
    }
  }
  return 'null';
}

String _decodeUrlEntities(String input) {
  var out = input;
  for (var pass = 0; pass < 3; pass++) {
    final before = out;
    out = out.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);?'), (m) {
      final code = int.tryParse(m.group(1)!, radix: 16);
      return code == null ? m.group(0)! : String.fromCharCode(code);
    });
    out = out.replaceAllMapped(RegExp(r'&#([0-9]+);?'), (m) {
      final code = int.tryParse(m.group(1)!);
      return code == null ? m.group(0)! : String.fromCharCode(code);
    });
    out = out
        .replaceAll('&colon;', ':')
        .replaceAll('&tab;', '\t')
        .replaceAll('&newline;', '\n')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"');
    if (out == before) break;
  }
  return out;
}

final RegExp _htmlTagRe = RegExp(r'<[a-zA-Z][^>]*>');
final RegExp _eventAttrRe = RegExp(
  r'''[\s/]+on[a-zA-Z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)''',
  caseSensitive: false,
);
final RegExp _urlAttrRe = RegExp(
  r'''([\s/]+(?:href|src|action|formaction|xlink:href|poster|background|data)\s*=\s*)("[^"]*"|'[^']*'|[^\s>]+)''',
  caseSensitive: false,
);

/// Removes script tags, inline `on*` event attributes and `javascript:` /
/// `vbscript:` URLs. Used for sandboxed frames without `allow-scripts` since
/// the Rust engine executes `<script>` elements during `loadHtml`.
String stripFrameScripts(String html) {
  if (html.isEmpty) return html;
  var out = html.replaceAll(
    RegExp(r'<script\b[^>]*>[\s\S]*?</script\s*>', caseSensitive: false),
    '',
  );
  out = out.replaceAll(
    RegExp(r'<script\b[^>]*/>', caseSensitive: false),
    '',
  );
  // Unclosed script consumes the remainder of the document in HTML parsing.
  out = out.replaceAll(
    RegExp(r'<script\b[^>]*>[\s\S]*$', caseSensitive: false),
    '',
  );
  out = out.replaceAllMapped(_htmlTagRe, (m) {
    var tag = m.group(0)!;
    tag = tag.replaceAll(_eventAttrRe, '');
    tag = tag.replaceAllMapped(_urlAttrRe, (mm) {
      final attr = mm.group(1)!;
      var value = mm.group(2)!;
      if (value.length >= 2 &&
          ((value.startsWith('"') && value.endsWith('"')) ||
              (value.startsWith("'") && value.endsWith("'")))) {
        value = value.substring(1, value.length - 1);
      }
      final compact = _decodeUrlEntities(value)
          .replaceAll(RegExp(r'[\x00-\x20\x7f]+'), '')
          .toLowerCase();
      if (compact.startsWith('javascript:') ||
          compact.startsWith('vbscript:')) {
        return '$attr""';
      }
      return mm.group(0)!;
    });
    return tag;
  });
  out = out.replaceAll(
    RegExp(
      r'''url\s*\(\s*["']?\s*(?:javascript|vbscript):[^)]*\)''',
      caseSensitive: false,
    ),
    'none',
  );
  return out;
}

String _stripScripts(String html) => stripFrameScripts(html);

/// Disables form submission inside frames when `allow-forms` is missing:
/// unwraps `<form>`, removes `formaction`, and marks form controls disabled.
String disableFrameForms(String html) {
  if (html.isEmpty) return html;
  var out = html.replaceAll(
    RegExp(r'</?form\b[^>]*>', caseSensitive: false),
    '',
  );
  out = out.replaceAll(
    RegExp(
      r'''[\s/]+formaction\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)''',
      caseSensitive: false,
    ),
    '',
  );
  out = out.replaceAllMapped(
    RegExp(r'<(input|button|select|textarea)\b([^>]*)>',
        caseSensitive: false), (m) {
      final tag = m.group(1)!;
      final attrs = m.group(2)!;
      if (RegExp(r'\bdisabled\b', caseSensitive: false).hasMatch(attrs)) {
        return m.group(0)!;
      }
      return '<$tag$attrs disabled>';
    },
  );
  return out;
}

String _disableForms(String html) => disableFrameForms(html);

String _resolveSrcdocBase(String html, String baseUrl) {
  final baseTag =
      RegExp(r'<base\b([^>]*)>', caseSensitive: false).firstMatch(html);
  if (baseTag == null) return baseUrl;
  final hrefMatch = RegExp(
    r'''href\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))''',
    caseSensitive: false,
  ).firstMatch(baseTag.group(1)!);
  var raw = hrefMatch?.group(1) ??
      hrefMatch?.group(2) ??
      hrefMatch?.group(3) ??
      '';
  raw = raw.trim();
  if (raw.isEmpty || baseUrl.isEmpty) return baseUrl;
  try {
    return Uri.parse(baseUrl).resolve(raw).toString();
  } catch (_) {
    return baseUrl;
  }
}

// Minimal contentWindow / postMessage bridge injected into frame HTML via
// Flutter (the Rust JS/FFI layer has no iframe window plumbing). The parent
// side queues `iframe.contentWindow.postMessage(...)` calls; the child side
// exposes `window.parent.postMessage(...)` and dispatches `message` events.
// Dart pumps both queues with BrowserEngine.jsEval and enforces target origins.
const String _frameHostBridgeJs = r'''
// rb-frame-bridge (modern realm marker: `)
(function(){
  if (window.__rbHostBridge) return;
  window.__rbHostBridge = true;
  window.__rbFrameOutbox = [];
  try {
    Object.defineProperty(Element.prototype, 'contentWindow', {
      configurable: true,
      get: function() {
        var fid = this && this.__id ? Number(this.__id) : 0;
        return {
          closed: false,
          postMessage: function(data, targetOrigin) {
            if (!fid) return;
            var payload;
            try { payload = JSON.stringify({ d: data === undefined ? null : data }); }
            catch (e) { payload = JSON.stringify({ d: String(data) }); }
            var t = (targetOrigin === undefined || targetOrigin === null) ? '*' : String(targetOrigin);
            window.__rbFrameOutbox.push({ fid: fid, p: payload, t: t });
          }
        };
      }
    });
  } catch (e) {}
  window.__rbDrainFrameOutbox = function() {
    var q = window.__rbFrameOutbox || [];
    window.__rbFrameOutbox = [];
    return JSON.stringify(q);
  };
  window.__rbDeliverFrameMessage = function(fid, payloadJson, origin) {
    var msg;
    try { msg = JSON.parse(String(payloadJson)); } catch (e) { msg = { d: null }; }
    var ev = new MessageEvent('message', {
      data: msg && msg.d !== undefined ? msg.d : null,
      origin: origin ? String(origin) : ''
    });
    try { window.dispatchEvent(ev); } catch (e) {}
    try {
      if (typeof window.onmessage === 'function') window.onmessage.call(window, ev);
    } catch (e) {}
  };
})();
''';

const String _frameChildBridgeJs = r'''
// rb-frame-bridge (modern realm marker: `)
(function(){
  if (window.__rbChildBridge) return;
  window.__rbChildBridge = true;
  window.__rbParentOutbox = [];
  var parentProxy = {
    postMessage: function(data, targetOrigin) {
      var payload;
      try { payload = JSON.stringify({ d: data === undefined ? null : data }); }
      catch (e) { payload = JSON.stringify({ d: String(data) }); }
      var t = (targetOrigin === undefined || targetOrigin === null) ? '*' : String(targetOrigin);
      window.__rbParentOutbox.push({ p: payload, t: t });
    }
  };
  try { window.parent = parentProxy; } catch (e) {}
  try { window.top = parentProxy; } catch (e) {}
  window.__rbDrainParentOutbox = function() {
    var q = window.__rbParentOutbox || [];
    window.__rbParentOutbox = [];
    return JSON.stringify(q);
  };
  window.__rbDeliverParentMessage = function(payloadJson, origin) {
    var msg;
    try { msg = JSON.parse(String(payloadJson)); } catch (e) { msg = { d: null }; }
    var ev = new MessageEvent('message', {
      data: msg && msg.d !== undefined ? msg.d : null,
      origin: origin ? String(origin) : ''
    });
    try { window.dispatchEvent(ev); } catch (e) {}
    try {
      if (typeof window.onmessage === 'function') window.onmessage.call(window, ev);
    } catch (e) {}
  };
})();
''';

String _injectFrameBridgeScript(
  String html, {
  required bool child,
  required bool host,
}) {
  if (!child && !host) return html;
  final script = StringBuffer('<script>');
  if (host) script.write(_frameHostBridgeJs);
  if (child) script.write(_frameChildBridgeJs);
  script.write('</script>');
  final tag = script.toString();
  final head =
      RegExp(r'<head\b[^>]*>', caseSensitive: false).firstMatch(html);
  if (head != null) return html.replaceRange(head.end, head.end, tag);
  return '$tag$html';
}

/// Injects the parent-side iframe bridge into a top-level document that hosts
/// frames. Documents without `<iframe>` are left untouched.
String withFrameHostBridge(String html) {
  if (!RegExp(r'<iframe\b', caseSensitive: false).hasMatch(html)) return html;
  return _injectFrameBridgeScript(html, child: false, host: true);
}

String _prepareFrameHtml(String html, IframeSandbox sandbox) {
  var out = html;
  if (!sandbox.allowsScripts) out = _stripScripts(out);
  if (!sandbox.allowsForms) out = _disableForms(out);
  if (sandbox.allowsScripts) {
    final hasNested = RegExp(r'<iframe\b', caseSensitive: false).hasMatch(out);
    out = _injectFrameBridgeScript(out, child: true, host: hasNested);
  }
  return out;
}

/// Public helper used by tests: applies sandbox HTML restrictions/bridges.
String prepareSandboxedFrameHtml(String html, String? sandboxAttribute) =>
    _prepareFrameHtml(html, IframeSandbox.parse(sandboxAttribute));

final Map<String, _InlineFrameState> _inlineFrameRegistry = {};

String _inlineFrameKey(BrowserEngine engine, int domId) =>
    '${identityHashCode(engine)}:$domId';

String _drainJsJson(BrowserEngine engine, String expression) {
  try {
    return engine.jsEval(expression);
  } catch (_) {
    return '[]';
  }
}

void _pumpFrameHostOutbox(BrowserEngine? engine) {
  if (engine == null) return;
  final raw = _drainJsJson(
    engine,
    'window.__rbDrainFrameOutbox ? window.__rbDrainFrameOutbox() : "[]"',
  );
  if (raw.isEmpty || raw.startsWith('Error:')) return;
  List<dynamic> items;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return;
    items = decoded;
  } catch (_) {
    return;
  }
  for (final item in items) {
    if (item is! Map) continue;
    final fidRaw = item['fid'];
    final fid = fidRaw is num ? fidRaw.toInt() : int.tryParse('$fidRaw');
    if (fid == null) continue;
    final payload = item['p'];
    if (payload is! String) continue;
    final target = '${item['t'] ?? '*'}';
    final child = _inlineFrameRegistry[_inlineFrameKey(engine, fid)];
    if (child == null) continue;
    child._deliverFromParent(payload, child.widget.parentOrigin, target);
  }
}

typedef _FrameLoader = Future<LoadedPage?> Function(String url,
    {bool isolated});

class _InlineFrame extends StatefulWidget {
  final String src;
  final String? srcdoc;
  final String? sandbox;
  final String baseUrl;
  final double width;
  final double height;
  final _FrameLoader? loader;
  final int depth;
  final int domId;
  final BrowserEngine? parentEngine;
  final String parentOrigin;

  const _InlineFrame({
    required this.src,
    this.srcdoc,
    this.sandbox,
    required this.baseUrl,
    required this.width,
    required this.height,
    this.loader,
    this.depth = 0,
    this.domId = 0,
    this.parentEngine,
    this.parentOrigin = '',
  });

  @override
  State<_InlineFrame> createState() => _InlineFrameState();
}

class _InlineFrameState extends State<_InlineFrame> {
  BrowserEngine? _engine;
  LoadedPage? _page;
  EngineScene? _scene;
  String? _error;
  bool _loading = true;
  bool _ready = false;
  String _effectiveOrigin = '';
  final List<(String, String, String)> _pendingParentMessages = [];
  Timer? _bridgeTimer;

  IframeSandbox get _sandbox => IframeSandbox.parse(widget.sandbox);

  @override
  void initState() {
    super.initState();
    _engine = BrowserEngine.open();
    _registerFrame();
    final sandbox = _sandbox;
    final useSrcdoc = widget.srcdoc != null &&
        (widget.src.trim().isEmpty || widget.srcdoc!.isNotEmpty);
    if (useSrcdoc) {
      try {
        final base = _resolveSrcdocBase(widget.srcdoc!, widget.baseUrl);
        final rawPage = LoadedPage(
          finalUrl: base,
          html: widget.srcdoc!,
          css: '',
          title: 'srcdoc',
          baseUrl: base,
        );
        _renderPage(_prepareFramePage(rawPage, sandbox), sandbox);
        _loading = false;
      } catch (e) {
        _error = '$e';
        _loading = false;
      }
    } else {
      final target = _resolveUrl(widget.baseUrl, widget.src);
      if (target == null) {
        _error = 'Unsupported iframe URL';
        _loading = false;
      } else {
        _load(target);
      }
    }
    _startBridgeTimer();
  }

  @override
  void dispose() {
    _bridgeTimer?.cancel();
    _bridgeTimer = null;
    _unregisterFrame();
    _engine?.dispose();
    super.dispose();
  }

  void _registerFrame() {
    final parent = widget.parentEngine;
    if (parent == null || widget.domId <= 0) return;
    _inlineFrameRegistry[_inlineFrameKey(parent, widget.domId)] = this;
  }

  void _unregisterFrame() {
    final parent = widget.parentEngine;
    if (parent == null || widget.domId <= 0) return;
    final key = _inlineFrameKey(parent, widget.domId);
    if (identical(_inlineFrameRegistry[key], this)) {
      _inlineFrameRegistry.remove(key);
    }
  }

  void _startBridgeTimer() {
    _bridgeTimer ??= Timer.periodic(
      const Duration(milliseconds: 40),
      (_) => _pumpBridge(),
    );
  }

  void _pumpBridge() {
    if (!mounted) return;
    if (_ready) {
      _drainParentOutbox();
      _pumpFrameHostOutbox(_engine);
    }
    _pumpFrameHostOutbox(widget.parentEngine);
  }

  void _drainParentOutbox() {
    final engine = _engine;
    final parentEngine = widget.parentEngine;
    if (engine == null || parentEngine == null) return;
    final raw = _drainJsJson(
      engine,
      'window.__rbDrainParentOutbox ? window.__rbDrainParentOutbox() : "[]"',
    );
    if (raw.isEmpty || raw.startsWith('Error:')) return;
    List<dynamic> items;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      items = decoded;
    } catch (_) {
      return;
    }
    for (final item in items) {
      if (item is! Map) continue;
      final payload = item['p'];
      if (payload is! String) continue;
      final target = '${item['t'] ?? '*'}';
      if (target != '*' && target != widget.parentOrigin) continue;
      parentEngine.jsEval(
        'window.__rbDeliverFrameMessage ? '
        'window.__rbDeliverFrameMessage(${widget.domId}, '
        '${jsonEncode(payload)}, ${jsonEncode(_effectiveOrigin)}) : null',
      );
    }
  }

  void _deliverFromParent(String payload, String parentOrigin,
      [String target = '*']) {
    if (!_sandbox.allowsScripts) return;
    if (_error != null) return;
    if (_scene == null || !_ready) {
      _pendingParentMessages.add((payload, parentOrigin, target));
      return;
    }
    if (target != '*' && target != _effectiveOrigin) return;
    _engine?.jsEval(
      'window.__rbDeliverParentMessage ? '
      'window.__rbDeliverParentMessage(${jsonEncode(payload)}, '
      '${jsonEncode(parentOrigin)}) : null',
    );
  }

  void _flushPendingParentMessages() {
    if (_pendingParentMessages.isEmpty) return;
    final pending = List<(String, String, String)>.of(_pendingParentMessages);
    _pendingParentMessages.clear();
    for (final (payload, origin, target) in pending) {
      if (target != '*' && target != _effectiveOrigin) continue;
      _engine?.jsEval(
        'window.__rbDeliverParentMessage ? '
        'window.__rbDeliverParentMessage(${jsonEncode(payload)}, '
        '${jsonEncode(origin)}) : null',
      );
    }
  }

  LoadedPage _prepareFramePage(LoadedPage page, IframeSandbox sandbox) {
    final html = _prepareFrameHtml(page.html, sandbox);
    return LoadedPage(
      finalUrl: page.finalUrl,
      html: html,
      css: page.css,
      title: page.title,
      baseUrl: page.baseUrl,
      statusCode: page.statusCode,
      modules: sandbox.allowsScripts ? page.modules : const {},
    );
  }

  void _renderPage(LoadedPage page, IframeSandbox sandbox) {
    final eng = _engine!;
    eng.setViewport(widget.width, widget.height);
    eng.clearStylesheets();
    if (page.css.isNotEmpty) eng.addStylesheet(page.css);
    eng.clearModules();
    if (sandbox.allowsScripts) {
      for (final mod in page.modules.entries) {
        eng.addModule(mod.key, mod.value);
      }
    }
    eng.setUrl(page.finalUrl);
    final scene = eng.loadHtml(page.html);
    _page = page;
    _scene = scene;
    _effectiveOrigin =
        sandbox.isOpaqueOrigin ? 'null' : frameOriginOf(page.finalUrl);
    _ready = true;
    _flushPendingParentMessages();
  }

  Future<void> _load(String url) async {
    if (!mounted) return;
    _ready = false;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final sandbox = _sandbox;
      final isolated = sandbox.isOpaqueOrigin;
      final LoadedPage? loaded = widget.loader != null
          ? await widget.loader!(url, isolated: isolated)
          : await PageLoader.fetch(_engine!, url);
      if (!mounted) return;
      if (loaded == null) throw StateError('Failed to load frame');
      final page = _prepareFramePage(loaded, sandbox);
      _renderPage(page, sandbox);
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget shell(Widget child) => Container(
          width: widget.width,
          height: widget.height,
          decoration: BoxDecoration(
            color: const Color(0xFFF2F4F7),
            border: Border.all(color: const Color(0x22000000)),
          ),
          clipBehavior: Clip.hardEdge,
          child: child,
        );
    if (_loading) {
      return shell(const Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(
              strokeWidth: 2, color: Color(0xFF5A6878)),
        ),
      ));
    }
    final page = _page;
    final scene = _scene;
    if (_error != null || page == null || scene == null) {
      return shell(Center(
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.web_asset_off_rounded,
                  color: Color(0xFF8B98A9), size: 22),
              const SizedBox(height: 4),
              Text(
                _error ?? 'Frame unavailable',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style:
                    const TextStyle(color: Color(0xFF5A6878), fontSize: 10.5),
              ),
            ],
          ),
        ),
      ));
    }
    final base = page.baseUrl.isNotEmpty ? page.baseUrl : page.finalUrl;
    final flow = scene.boxes.where((b) => !b.fixed).toList(growable: false);
    return shell(Stack(
      children: [
        Positioned.fill(
          child: CustomPaint(painter: ScenePainter(scene, boxes: flow)),
        ),
        for (final b in flow.where((b) => b.kind == 'text' && b.href != null))
          positionedSceneBoxLayer(
            b,
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {
                // Sandboxed frames navigate themselves by default (top-level
                // navigation is not exposed from the frame scene graph).
                final target = _resolveUrl(base, b.href!);
                if (target != null) _load(target);
              },
            ),
          ),
        if (widget.depth < 2)
          for (final f in flow.where((b) => b.kind == 'frame'))
            positionedSceneBoxLayer(
              f,
              _InlineFrame(
                src: f.src ?? '',
                srcdoc: f.srcdoc,
                sandbox: combineIframeSandbox(widget.sandbox, f.sandbox),
                baseUrl: base,
                width: f.w,
                height: f.h,
                loader: widget.loader,
                depth: widget.depth + 1,
                domId: f.domId,
                parentEngine: _engine,
                parentOrigin: _effectiveOrigin,
              ),
            ),
      ],
    ));
  }
}

class _PageImage extends StatefulWidget {
  final String src;
  final String alt;
  final String baseUrl;
  final Future<Uint8List?> Function(String url, String kind)? loader;
  final A11yNode? a11y;

  const _PageImage({
    required this.src,
    required this.alt,
    required this.baseUrl,
    this.loader,
    this.a11y,
  });

  @override
  State<_PageImage> createState() => _PageImageState();
}

class _PageImageState extends State<_PageImage> {
  Future<Uint8List?>? _imageFuture;
  String? _imageFutureKey;

  Future<Uint8List?> _futureFor(String url) {
    final key = '${widget.baseUrl}|$url';
    if (_imageFutureKey != key || _imageFuture == null) {
      _imageFutureKey = key;
      _imageFuture = widget.loader!(url, 'image');
    }
    return _imageFuture!;
  }

  @override
  Widget build(BuildContext context) {
    final src = widget.src;
    final alt = widget.alt;
    final url = _resolveUrl(widget.baseUrl, src);
    Widget placeholder({bool loading = false}) => Container(
          color: const Color(0xFF151B23),
          alignment: Alignment.center,
          padding: const EdgeInsets.all(6),
          child: loading
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Color(0xFF5A6878)),
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.image_outlined,
                        color: Color(0xFF5A6878), size: 26),
                    if (alt.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(alt,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                                color: Color(0xFF7D8A9C), fontSize: 10.5)),
                      ),
                  ],
                ),
        );
    Widget content;
    if (url == null) {
      content = ClipRRect(
          borderRadius: BorderRadius.circular(10), child: placeholder());
    } else if (widget.loader != null) {
      content = ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: FutureBuilder<Uint8List?>(
          future: _futureFor(url),
          builder: (context, snap) {
            if (snap.hasData && snap.data != null) {
              return Image.memory(
                snap.data!,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                filterQuality: FilterQuality.medium,
                errorBuilder: (_, __, ___) => placeholder(),
              );
            }
            if (snap.connectionState != ConnectionState.done) {
              return placeholder(loading: true);
            }
            return placeholder();
          },
        ),
      );
    } else {
      content = ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Image.network(
          url,
          fit: BoxFit.cover,
          filterQuality: FilterQuality.medium,
          errorBuilder: (_, __, ___) => placeholder(),
          loadingBuilder: (context, child, progress) => progress == null
              ? child
              : Container(color: const Color(0xFF151B23)),
        ),
      );
    }
    final node = widget.a11y;
    if (node != null && !node.inSemanticsTree) {
      return ExcludeSemantics(child: content);
    }
    final nodeLabel = node?.label.trim() ?? '';
    final altLabel = alt.trim();
    final effectiveLabel = node != null
        ? (nodeLabel.isNotEmpty ? nodeLabel : (altLabel.isNotEmpty ? altLabel : 'Image'))
        : (altLabel.isNotEmpty ? altLabel : 'Image');
    if (node != null && nodeLabel.isEmpty && altLabel.isEmpty) {
      // Scene boxes cannot distinguish alt="" from a missing alt attribute, so
      // keep empty-alt images out of the semantics tree (decorative) and let
      // the audit flag the missing alt text.
      return ExcludeSemantics(child: content);
    }
    return Semantics(
      image: true,
      label: effectiveLabel,
      hint: node?.hint,
      liveRegion: node?.liveRegion ?? false,
      textDirection: detectTextDirection(effectiveLabel),
      child: content,
    );
  }
}

class _PageView extends StatelessWidget {
  final EngineScene scene;
  final PlayerController? controller;
  final String? playerSrc;
  final String? playerError;
  final ScrollController scrollController;
  final String baseUrl;
  final bool isDemo;
  final void Function(String url) onNavigate;
  final void Function(String src) onPlayVideo;
  final void Function(int domId) onEngineClick;
  final void Function(int domId, String value) onEngineValue;
  final void Function(int domId) onEngineSubmitForm;
  final GlobalKey? captureKey;
  final Future<Uint8List?> Function(String url, String kind)? resourceLoader;
  final _FrameLoader? frameLoader;
  final BrowserEngine? engine;
  final int? highlightBoxId;
  final Map<String, ui.Image> bgImages;
  final int fontEpoch;
  final int bgImageEpoch;
  final _ScrollBridge? scrollBridge;

  const _PageView({
    super.key,
    required this.scene,
    required this.controller,
    required this.playerSrc,
    required this.playerError,
    required this.scrollController,
    required this.baseUrl,
    required this.isDemo,
    required this.onNavigate,
    required this.onPlayVideo,
    required this.onEngineClick,
    required this.onEngineValue,
    required this.onEngineSubmitForm,
    this.captureKey,
    this.resourceLoader,
    this.frameLoader,
    this.engine,
    this.highlightBoxId,
    this.bgImages = const {},
    this.fontEpoch = 0,
    this.bgImageEpoch = 0,
    this.scrollBridge,
  });

  Widget _tfed(SceneBox b, Widget child) {
    Widget out = child;
    if (hasBoxTf(b)) {
      out = Transform(
        transform: boxTfMatrix(b),
        alignment: Alignment.center,
        child: out,
      );
    }
    final maskRaw = b.maskImage;
    if (maskRaw != null &&
        maskRaw.trim().isNotEmpty &&
        maskRaw.trim().toLowerCase() != 'none') {
      // Capture the inner widget before reassigning `out`; otherwise the
      // LayoutBuilder closure would return the LayoutBuilder itself and recurse
      // until stack overflow (for example on pages with mask-image icons).
      final inner = out;
      out = LayoutBuilder(
        builder: (context, constraints) {
          final w = constraints.hasBoundedWidth ? constraints.maxWidth : b.w;
          final h = constraints.hasBoundedHeight ? constraints.maxHeight : b.h;
          final paint = _buildMaskPaint(maskRaw, Rect.fromLTWH(0, 0, w, h));
          final shader = paint?.shader;
          if (shader == null) return inner;
          return ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (_) => shader,
            child: inner,
          );
        },
      );
    }
    return out;
  }

  Future<void> _showTextBlock(BuildContext context, String text,
      {SceneBox? box}) async {
    final direction =
        box != null ? resolveBoxDirection(box, text) : detectTextDirection(text);
    final displayText = box != null
        ? applyUnicodeBidi(text, box.unicodeBidi, box.direction)
        : text;
    final align = resolveTextAlign(box?.align ?? 'start', direction);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF11161D),
        title: const Text('Select text',
            style: TextStyle(color: Colors.white, fontSize: 15)),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 260, maxWidth: 420),
          child: SingleChildScrollView(
            child: SelectableText(
              displayText,
              textDirection: direction,
              textAlign: align,
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 13.5,
                  height: 1.5,
                  fontFamily: resolveFontFamily(box?.fontFamily),
                  fontFamilyFallback: fontFamilyFallback),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
          FilledButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: text));
              if (ctx.mounted) Navigator.pop(ctx);
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text('Copied ${text.length} characters'),
                    duration: const Duration(seconds: 2),
                    behavior: SnackBarBehavior.floating,
                  ),
                );
              }
            },
            icon: const Icon(Icons.copy_rounded, size: 15),
            label: const Text('Copy'),
          ),
        ],
      ),
    );
  }

  List<Widget> _boxLayers(
    BuildContext context,
    List<SceneBox> boxes, {
    Map<int, SceneBoxPaintTransform> transforms = const {},
    BoxLayerCache? cache,
    String cacheScope = '',
  }) {
    final layers = <Widget>[];
    Widget cachedLayer(
      String role,
      SceneBox b,
      Widget Function() create,
    ) {
      if (cache == null) return create();
      return cache.getOrBuild(
        _boxLayerKey(cacheScope, role, b, transforms[b.id]),
        create,
      );
    }

    Widget positioned(
      SceneBox b,
      Widget child, {
      Key? key,
      double? left,
      double? top,
      double? width,
      double? height,
    }) =>
        positionedSceneBoxLayer(
          b,
          child,
          key: key,
          transforms: transforms,
          left: left,
          top: top,
          width: width,
          height: height,
        );

    // Emit visual/interactive layers in scene paint order, which Rust already
    // sorts by CSS stacking context / z-index rules. Reordering by kind here
    // would let later-positioned boxes paint/hit beneath earlier ones.
    for (final b in boxes) {
      switch (b.kind) {
        case 'text':
          final raw = (b.text ?? '').trim();
          if (raw.isNotEmpty && b.h >= 8) {
            layers.add(cachedLayer(
              'text-longpress',
              b,
              () => positioned(
                b,
                _tfed(
                  b,
                  ExcludeSemantics(
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onLongPress: () => _showTextBlock(context, raw, box: b),
                    ),
                  ),
                ),
                key: ValueKey('text-longpress-${b.id}'),
              ),
            ));
          }
          if (b.href != null) {
            final target = _resolveUrl(baseUrl, b.href!);
            if (target != null) {
              layers.add(cachedLayer(
                'text-link',
                b,
                () => positioned(
                  b,
                  _tfed(
                    b,
                    ExcludeSemantics(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => onNavigate(target),
                      ),
                    ),
                  ),
                  key: ValueKey('text-link-${b.id}'),
                ),
              ));
            }
          }
          break;
        case 'image':
          layers.add(cachedLayer(
            'image',
            b,
            () => positioned(
              b,
              _tfed(
                b,
                Opacity(
                  opacity: b.opacity.clamp(0.0, 1.0),
                  child: _PageImage(
                    src: b.src ?? '',
                    alt: b.alt ?? '',
                    baseUrl: baseUrl,
                    loader: resourceLoader,
                    a11y: _cachedA11yNode(b),
                  ),
                ),
              ),
              key: ValueKey('box-image-${b.id}'),
            ),
          ));
          break;
        case 'input':
          final fitW =
              math.min(b.w, math.max(40.0, scene.width - b.x - 6.0));
          layers.add(cachedLayer(
            'input',
            b,
            () => positioned(
              b,
              _tfed(
                b,
                Opacity(
                  opacity: b.opacity.clamp(0.0, 1.0),
                  child: _PageInput(
                    box: b,
                    onChanged: (v) => onEngineValue(b.domId, v),
                    onSubmit: () => onEngineSubmitForm(b.domId),
                  ),
                ),
              ),
              key: ValueKey('form-input-${b.domId}'),
              width: fitW,
            ),
          ));
          break;
        case 'button':
          final fitW = math.min(b.w, math.max(30.0, scene.width - 8.0));
          var left = b.x;
          if (left + fitW > scene.width - 4.0) {
            left = math.max(4.0, scene.width - fitW - 4.0);
          }
          layers.add(cachedLayer(
            'button',
            b,
            () => positioned(
              b,
              _tfed(
                b,
                Opacity(
                  opacity: b.opacity.clamp(0.0, 1.0),
                  child: _PageButton(
                    box: b,
                    onTap: () => onEngineClick(b.domId),
                  ),
                ),
              ),
              key: ValueKey('form-button-${b.domId}'),
              left: left,
              width: fitW,
            ),
          ));
          break;
        case 'select':
          final fitW =
              math.min(b.w, math.max(40.0, scene.width - b.x - 6.0));
          layers.add(cachedLayer(
            'select',
            b,
            () => positioned(
              b,
              _tfed(
                b,
                Opacity(
                  opacity: b.opacity.clamp(0.0, 1.0),
                  child: _PageSelect(
                    box: b,
                    onChanged: (v) => onEngineValue(b.domId, v),
                  ),
                ),
              ),
              key: ValueKey('form-select-${b.domId}'),
              width: fitW,
            ),
          ));
          break;
        case 'frame':
          layers.add(cachedLayer(
            'frame',
            b,
            () => positioned(
              b,
              _tfed(
                b,
                _InlineFrame(
                  src: b.src ?? '',
                  srcdoc: b.srcdoc,
                  sandbox: b.sandbox,
                  baseUrl: baseUrl,
                  width: b.w,
                  height: b.h,
                  loader: frameLoader,
                  domId: b.domId,
                  parentEngine: engine,
                  parentOrigin: frameOriginOf(baseUrl),
                ),
              ),
              key: ValueKey('box-frame-${b.id}'),
            ),
          ));
          break;
        case 'video':
          layers.add(cachedLayer(
            'video',
            b,
            () => positioned(
              b,
              _tfed(b, () {
                final src = b.src ?? 'video';
                final key =
                    _resolveMediaSource(baseUrl, src, isDemo: isDemo) ?? src;
                final active = controller != null && playerSrc == key;
                if (active) return InlineVideoCard(controller: controller!);
                if (playerSrc == key && playerError != null) {
                  return _PlayerErrorBox(message: playerError!);
                }
                return _VideoPlaceholder(
                  label: src,
                  ready:
                      isDemo || key.startsWith('/') || key.startsWith('http'),
                  onTap: () => onPlayVideo(src),
                );
              }()),
              key: ValueKey('box-video-${b.id}'),
            ),
          ));
          break;
      }
    }
    for (final b in boxes.where((b) =>
        b.kind == 'text' &&
        ((b.text ?? '').trim().isNotEmpty ||
            (b.ariaLabel ?? '').trim().isNotEmpty) &&
        b.h >= 8)) {
      final node = _cachedA11yNode(b);
      if (!node.inSemanticsTree) continue;
      final raw = (b.text ?? '').trim();
      final label = node.label.trim().isNotEmpty ? node.label.trim() : raw;
      final target =
          b.href != null ? _resolveUrl(baseUrl, b.href!) : null;
      final isLink = node.role == A11yRole.link;
      final isButton = node.role == A11yRole.button;
      final headingLevel =
          node.role == A11yRole.heading ? node.headingLevel : null;
      layers.add(cachedLayer(
        'semantics',
        b,
        () {
          compositorMetrics.semanticsLayerBuilds++;
          return positioned(
            b,
            Semantics(
              container: true,
              label: label,
              hint: node.hint,
              value: node.value,
              header: headingLevel != null,
              headingLevel: headingLevel,
              link: isLink,
              linkUrl:
                  isLink && target != null ? Uri.tryParse(target) : null,
              button: isButton,
              enabled: node.interactive ? !node.disabled : null,
              liveRegion: node.liveRegion ? true : null,
              textDirection: resolveBoxDirection(b, label),
              onTap: target != null && (isLink || isButton)
                  ? () => onNavigate(target)
                  : null,
              child: const SizedBox.expand(),
            ),
            key: ValueKey('semantics-${b.id}'),
          );
        },
      ));
    }
    cache?.sweep();
    return layers;
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (reduceMotion) {
      return _CompositedPage(
        page: this,
        scene: scene,
        resolvedBoxes: scene.boxes,
        timeMs: 0,
        scrollBridge: scrollBridge,
      );
    }
    final active = scene.boxes.any((b) => b.animation != null);
    return _TransitionClock(
      scene: scene,
      animated: active,
      builder: (context, timeMs, resolvedBoxes, timeListenable) =>
          _CompositedPage(
        page: this,
        scene: scene,
        resolvedBoxes: resolvedBoxes,
        timeMs: timeMs,
        timeListenable: timeListenable,
        scrollBridge: scrollBridge,
      ),
    );
  }
}

/// Public pointer/touch drag detector used by the composited page surface.
///
/// It wraps [child] in a raw [Listener] (never claiming the gesture arena, so
/// taps on links/forms still work), applies a small touch slop before starting
/// a drag, reports scroll-offset deltas (positive scrolls content down/right)
/// and derives fling velocity from recent pointer samples via
/// [computeScrollVelocity].
class SceneScrollDragDetector extends StatefulWidget {
  final Widget child;
  final double dragSlop;
  final void Function(Offset localPosition, PointerDeviceKind kind)?
      onDragStart;
  final void Function(double scrollDx, double scrollDy, Offset localPosition)?
      onDragUpdate;
  final void Function(double velocityX, double velocityY)? onDragEnd;
  final VoidCallback? onDragCancel;
  final void Function(PointerScrollEvent event, Offset localPosition)?
      onPointerSignal;

  const SceneScrollDragDetector({
    super.key,
    required this.child,
    this.dragSlop = 4.0,
    this.onDragStart,
    this.onDragUpdate,
    this.onDragEnd,
    this.onDragCancel,
    this.onPointerSignal,
  });

  @override
  State<SceneScrollDragDetector> createState() =>
      _SceneScrollDragDetectorState();
}

class _SceneScrollDragDetectorState extends State<SceneScrollDragDetector> {
  int? _pointer;
  Offset _last = Offset.zero;
  Offset _pending = Offset.zero;
  bool _active = false;
  PointerDeviceKind _kind = PointerDeviceKind.touch;
  final List<SceneDragSample> _samples = [];

  void _reset() {
    _pointer = null;
    _active = false;
    _pending = Offset.zero;
    _samples.clear();
  }

  void _addSample(Offset local, Duration timeStamp) {
    final ms = timeStamp.inMicroseconds / 1000.0;
    _samples.add(SceneDragSample(ms, local.dx, local.dy));
    if (_samples.length > 12) _samples.removeAt(0);
  }

  void _onPointerDown(PointerDownEvent event) {
    if (_pointer != null) return;
    if (event.kind == PointerDeviceKind.mouse &&
        (event.buttons & kPrimaryButton) == 0) {
      return;
    }
    _pointer = event.pointer;
    _kind = event.kind;
    _last = event.localPosition;
    _pending = Offset.zero;
    _active = false;
    _samples.clear();
    _addSample(event.localPosition, event.timeStamp);
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (event.pointer != _pointer) return;
    final local = event.localPosition;
    _addSample(local, event.timeStamp);
    if (!_active) {
      _pending += event.delta;
      if (_pending.distance >= widget.dragSlop) {
        _active = true;
        widget.onDragStart?.call(local, _kind);
        if (_pending.dx.abs() > 1e-6 || _pending.dy.abs() > 1e-6) {
          widget.onDragUpdate?.call(-_pending.dx, -_pending.dy, local);
        }
      }
    } else {
      final delta = local - _last;
      if (delta.dx.abs() > 1e-6 || delta.dy.abs() > 1e-6) {
        widget.onDragUpdate?.call(-delta.dx, -delta.dy, local);
      }
    }
    _last = local;
  }

  void _onPointerUp(PointerUpEvent event) {
    if (event.pointer != _pointer) return;
    if (_active) {
      _addSample(event.localPosition, event.timeStamp);
      final velocity = computeScrollVelocity(_samples);
      widget.onDragEnd?.call(-velocity.dx, -velocity.dy);
    }
    _reset();
  }

  void _onPointerCancel(PointerCancelEvent event) {
    if (event.pointer != _pointer) return;
    if (_active) widget.onDragCancel?.call();
    _reset();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _onPointerDown,
      onPointerMove: _onPointerMove,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      onPointerSignal: (event) {
        if (event is PointerScrollEvent) {
          widget.onPointerSignal?.call(event, event.localPosition);
        }
      },
      child: widget.child,
    );
  }
}

class _ScrollBridge {
  _CompositedPageState? _state;

  void attach(_CompositedPageState state) {
    _state = state;
  }

  void detach(_CompositedPageState state) {
    if (identical(_state, state)) _state = null;
  }

  void clear() {
    _state = null;
  }

  bool drain() {
    final state = _state;
    if (state == null || !state.mounted) return false;
    return state.applyPendingScrollRequests();
  }
}

/// Browser scroll behavior with desktop-friendly drag devices and the same
/// bouncing/physics feel as the mobile shell.
class _BrowserScrollBehavior extends MaterialScrollBehavior {
  const _BrowserScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.stylus,
        PointerDeviceKind.invertedStylus,
        PointerDeviceKind.trackpad,
      };

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) =>
      const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics());
}

/// Stateful GPU-layer compositor for one page.
///
/// Static flow boxes are split into ~512px tiled [RepaintBoundary] layers with
/// time-independent cache keys. Animated/transition boxes live in a separate
/// dynamic [RepaintBoundary] so an animation tick only repaints the dynamic
/// layer; the static tiles, fixed layers, interactive form/media widgets and
/// sticky overlay are reused unchanged. Flutter/Impeller promotes each
/// boundary to a cached GPU layer.
class _ScrollbarOverlayPainter extends CustomPainter {
  final SceneScrollState scrollState;
  final double rootScrollX;
  final double rootScrollY;
  final double rootMaxScrollX;
  final double rootMaxScrollY;
  final double viewportWidth;
  final double viewportHeight;

  const _ScrollbarOverlayPainter({
    required this.scrollState,
    required this.rootScrollX,
    required this.rootScrollY,
    required this.rootMaxScrollX,
    required this.rootMaxScrollY,
    required this.viewportWidth,
    required this.viewportHeight,
  });

  static const Color _trackColor = Color(0x18000000);
  static const Color _thumbColor = Color(0x66000000);

  void _paintMetrics(Canvas canvas, SceneScrollbarMetrics metrics) {
    final trackPaint = Paint()..color = _trackColor;
    final thumbPaint = Paint()..color = _thumbColor;
    if (metrics.hasVertical) {
      final track = sceneRectToRect(metrics.verticalTrack!);
      final thumb = sceneRectToRect(metrics.verticalThumb!);
      final radius = Radius.circular(track.width / 2.0);
      canvas.drawRRect(RRect.fromRectAndRadius(track, radius), trackPaint);
      canvas.drawRRect(RRect.fromRectAndRadius(thumb, radius), thumbPaint);
    }
    if (metrics.hasHorizontal) {
      final track = sceneRectToRect(metrics.horizontalTrack!);
      final thumb = sceneRectToRect(metrics.horizontalThumb!);
      final radius = Radius.circular(track.height / 2.0);
      canvas.drawRRect(RRect.fromRectAndRadius(track, radius), trackPaint);
      canvas.drawRRect(RRect.fromRectAndRadius(thumb, radius), thumbPaint);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (viewportWidth <= 0.0 || viewportHeight <= 0.0) return;
    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0, 0, viewportWidth, viewportHeight));
    _paintMetrics(
      canvas,
      computeScrollbarMetrics(
        viewport: SceneRect(0, 0, viewportWidth, viewportHeight),
        scrollX: rootScrollX,
        scrollY: rootScrollY,
        maxScrollX: rootMaxScrollX,
        maxScrollY: rootMaxScrollY,
      ),
    );
    for (final c in scrollState.containers.values) {
      final anc = scrollState.ancestorScrollForContainer(c.boxId);
      final vp = SceneRect(
        c.viewport.left - rootScrollX - anc.dx,
        c.viewport.top - rootScrollY - anc.dy,
        c.viewport.width,
        c.viewport.height,
      );
      if (vp.width <= 0.0 || vp.height <= 0.0) continue;
      // Skip containers completely outside the viewport.
      if (vp.right <= 0.0 ||
          vp.left >= viewportWidth ||
          vp.bottom <= 0.0 ||
          vp.top >= viewportHeight) {
        continue;
      }
      _paintMetrics(
        canvas,
        computeScrollbarMetrics(
          viewport: vp,
          scrollX: c.scrollX,
          scrollY: c.scrollY,
          maxScrollX: c.maxScrollX,
          maxScrollY: c.maxScrollY,
          thickness: 5.0,
          margin: 2.0,
          minThumbExtent: 20.0,
        ),
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _ScrollbarOverlayPainter oldDelegate) =>
      !identical(oldDelegate.scrollState, scrollState) ||
      (oldDelegate.rootScrollX - rootScrollX).abs() > 1e-6 ||
      (oldDelegate.rootScrollY - rootScrollY).abs() > 1e-6 ||
      (oldDelegate.rootMaxScrollX - rootMaxScrollX).abs() > 1e-6 ||
      (oldDelegate.rootMaxScrollY - rootMaxScrollY).abs() > 1e-6 ||
      (oldDelegate.viewportWidth - viewportWidth).abs() > 1e-6 ||
      (oldDelegate.viewportHeight - viewportHeight).abs() > 1e-6;
}

class _SmoothScrollTarget {
  final int domId;
  final double fromX;
  final double fromY;
  final double toX;
  final double toY;

  const _SmoothScrollTarget({
    required this.domId,
    required this.fromX,
    required this.fromY,
    required this.toX,
    required this.toY,
  });
}

class _CompositedPage extends StatefulWidget {
  final _PageView page;
  final EngineScene scene;
  final List<SceneBox> resolvedBoxes;
  final double timeMs;
  final ValueListenable<double>? timeListenable;
  final _ScrollBridge? scrollBridge;

  const _CompositedPage({
    required this.page,
    required this.scene,
    required this.resolvedBoxes,
    required this.timeMs,
    this.timeListenable,
    this.scrollBridge,
  });

  @override
  State<_CompositedPage> createState() => _CompositedPageState();
}

class _CompositedPageState extends State<_CompositedPage>
    with TickerProviderStateMixin {
  static const SceneCompositor _compositor = SceneCompositor();
  static const double _dragSlop = 4.0;
  static const double _smoothScrollDurationMs = 280.0;

  ScenePlan? _plan;
  SceneDamage? _damage;
  Object? _planScene;
  List<SceneBox>? _planResolved;
  int _planFontEpoch = -1;
  int _planBgImageEpoch = -1;
  double _planDpr = -1;
  String? _planBaseUrl;
  Map<String, ui.Image>? _planBgImages;
  int? _planHighlight;
  double _lastTimeMs = 0.0;

  final SceneCompositorCache _planCache =
      SceneCompositorCache(compositor: _compositor);
  final BoxLayerCache _flowLayerCache = BoxLayerCache();
  final BoxLayerCache _fixedLayerCache = BoxLayerCache();
  Map<int, SceneBoxPaintTransform> _scrollTransformsCache = const {};
  Object? _scrollTransformsScene;
  SceneScrollState? _scrollTransformsState;
  List<SceneBox>? _flowSigBoxes;
  String _flowContentSignature = '';
  List<SceneBox>? _fixedSigBoxes;
  String _fixedContentSignature = '';
  Map<int, SceneBoxPaintTransform>? _lastTransformSigMap;
  String _lastTransformSig = '0';

  final Map<String, Widget> _tileWidgets = {};
  Widget? _dynamicFlowWidget;
  String _dynamicFlowKey = '';
  Widget? _fixedStaticWidget;
  String _fixedStaticKey = '';
  Widget? _fixedDynamicWidget;
  String _fixedDynamicKey = '';
  List<Widget> _flowLayers = const [];
  String _flowLayersKey = '';
  List<Widget> _fixedLayers = const [];
  String _fixedLayersKey = '';

  SceneScrollState _scrollState = SceneScrollState.empty;
  Object? _scrollStateScene;
  final Map<int, SceneOffset> _scrollOverrides = {};

  late final Ticker _inertiaTicker;
  late final Ticker _smoothScrollTicker;
  final ScrollInertiaTracker _inertia = ScrollInertiaTracker();
  double _lastInertiaElapsedMs = 0.0;
  List<int>? _dragChain;
  List<int>? _inertiaChain;
  final ScrollController _rootScrollXController = ScrollController();
  final Map<int, _SmoothScrollTarget> _smoothScrollTargets = {};

  bool _pushScheduled = false;
  bool _drainScheduled = false;
  bool _applyingScrollRequests = false;
  String? _lastPushedScrollPayload;
  double _fallbackRootMaxScrollY = 0.0;
  double _fallbackRootMaxScrollX = 0.0;
  double _fallbackRootContentWidth = 0.0;
  double _viewportWidth = 0.0;
  double _viewportHeight = 0.0;

  @override
  void initState() {
    super.initState();
    _inertiaTicker = createTicker(_onInertiaTick);
    _smoothScrollTicker = createTicker(_onSmoothScrollTick);
    widget.page.scrollController.addListener(_onRootScrollChanged);
    _rootScrollXController.addListener(_onRootScrollChanged);
    widget.scrollBridge?.attach(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _pushScrollOffsetsToEngine();
    });
  }

  @override
  void didUpdateWidget(covariant _CompositedPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.page.scrollController,
        widget.page.scrollController)) {
      oldWidget.page.scrollController.removeListener(_onRootScrollChanged);
      widget.page.scrollController.addListener(_onRootScrollChanged);
    }
    if (!identical(oldWidget.scrollBridge, widget.scrollBridge)) {
      oldWidget.scrollBridge?.detach(this);
      widget.scrollBridge?.attach(this);
    }
    if (!identical(oldWidget.scene, widget.scene)) {
      _stopInertia();
      _dragChain = null;
    }
    if (oldWidget.page.baseUrl != widget.page.baseUrl) {
      _stopSmoothScroll();
      if (_rootScrollXController.hasClients) _rootScrollXController.jumpTo(0);
    }
  }

  @override
  void dispose() {
    _stopInertia();
    _stopSmoothScroll();
    _inertiaTicker.dispose();
    _smoothScrollTicker.dispose();
    widget.page.scrollController.removeListener(_onRootScrollChanged);
    _rootScrollXController.removeListener(_onRootScrollChanged);
    _rootScrollXController.dispose();
    widget.scrollBridge?.detach(this);
    _scrollOverrides.clear();
    super.dispose();
  }

  double get _rootScrollY {
    final controller = widget.page.scrollController;
    if (controller.hasClients) {
      try {
        return controller.offset;
      } catch (_) {}
    }
    return 0.0;
  }

  double get _rootScrollX {
    if (_rootScrollXController.hasClients) {
      try {
        return _rootScrollXController.offset;
      } catch (_) {}
    }
    return 0.0;
  }

  double get _rootMaxScrollY {
    final controller = widget.page.scrollController;
    if (controller.hasClients) {
      try {
        final max = controller.position.maxScrollExtent;
        if (max.isFinite) return math.max(0.0, max);
      } catch (_) {
        // The scroll position may be attached before content dimensions are
        // available during the first layout frame; fall back to scene bounds.
      }
    }
    return math.max(0.0, _fallbackRootMaxScrollY);
  }

  double get _rootMaxScrollX {
    if (_rootScrollXController.hasClients) {
      try {
        final max = _rootScrollXController.position.maxScrollExtent;
        if (max.isFinite) return math.max(0.0, max);
      } catch (_) {}
    }
    return math.max(0.0, _fallbackRootMaxScrollX);
  }

  void _onRootScrollChanged() {
    _scheduleScrollOffsetsPush();
  }

  void _scheduleScrollOffsetsPush() {
    if (_pushScheduled || !mounted) return;
    _pushScheduled = true;
    scheduleMicrotask(() {
      _pushScheduled = false;
      if (!mounted) return;
      _pushScrollOffsetsToEngine();
    });
  }

  void _schedulePendingScrollDrain() {
    if (_drainScheduled || !mounted) return;
    _drainScheduled = true;
    scheduleMicrotask(() {
      _drainScheduled = false;
      if (!mounted) return;
      applyPendingScrollRequests();
    });
  }

  void _pushScrollOffsetsToEngine({
    bool force = false,
    bool scheduleDrain = true,
  }) {
    final engine = widget.page.engine;
    if (engine == null || !engine.supportsScrollSync) return;
    final contentWidth = math.max(
      widget.scene.width,
      _fallbackRootContentWidth,
    );
    final payload = buildScrollOffsetPayload(
      _scrollState,
      rootX: clampScrollOffset(_rootScrollX, _rootMaxScrollX),
      rootY: clampScrollOffset(_rootScrollY, _rootMaxScrollY),
      rootScrollWidth: _viewportWidth > 0 ? contentWidth : null,
      rootScrollHeight: _viewportWidth > 0 ? widget.scene.height : null,
      clientWidth: _viewportWidth > 0 ? _viewportWidth : null,
      clientHeight: _viewportHeight > 0 ? _viewportHeight : null,
    );
    final encoded = jsonEncode(payload);
    if (!force && encoded == _lastPushedScrollPayload) return;
    _lastPushedScrollPayload = encoded;
    final code = engine.applyScrollOffsets(encoded);
    if (code == 0 && scheduleDrain) _schedulePendingScrollDrain();
  }

  bool applyPendingScrollRequests({int maxRounds = 4}) {
    if (_applyingScrollRequests) return false;
    final engine = widget.page.engine;
    if (engine == null || !engine.supportsScrollSync) return false;
    _applyingScrollRequests = true;
    var handledAny = false;
    try {
      for (var round = 0; round < maxRounds; round++) {
        final raw = engine.jsDrainScrollRequestsJson();
        final requests = parseSceneScrollRequests(raw);
        if (requests.isEmpty) break;
        handledAny = true;
        final rootX = _rootScrollX;
        final rootY = _rootScrollY;
        final immediate = <SceneScrollRequest>[];
        final smooth = <SceneScrollRequest>[];
        for (final req in requests) {
          if (req.isSmooth) {
            smooth.add(req);
          } else {
            immediate.add(req);
          }
        }
        final result = applySceneScrollRequests(
          state: _scrollState,
          rootScrollX: rootX,
          rootScrollY: rootY,
          rootMaxScrollX: _rootMaxScrollX,
          rootMaxScrollY: _rootMaxScrollY,
          requests: immediate,
        );
        final stateChanged = !identical(result.state, _scrollState);
        if (stateChanged) {
          for (final c in result.state.containers.values) {
            _scrollOverrides[c.key] = SceneOffset(c.scrollX, c.scrollY);
          }
          if (mounted) {
            setState(() {
              _scrollState = result.state;
            });
          } else {
            _scrollState = result.state;
          }
        }
        if ((result.rootScrollX - rootX).abs() > 1e-6 &&
            _rootScrollXController.hasClients) {
          final target = clampScrollOffset(result.rootScrollX, _rootMaxScrollX);
          if ((_rootScrollXController.offset - target).abs() > 1e-6) {
            _rootScrollXController.jumpTo(target);
          }
        }
        if ((result.rootScrollY - rootY).abs() > 1e-6) {
          final controller = widget.page.scrollController;
          if (controller.hasClients) {
            final target = clampScrollOffset(result.rootScrollY, _rootMaxScrollY);
            if ((controller.offset - target).abs() > 1e-6) {
              controller.jumpTo(target);
            }
          }
        }
        if (smooth.isNotEmpty) _startSmoothScrollRequests(smooth);
        // Push the clamped shell state back so JS getters match actual render.
        _pushScrollOffsetsToEngine(force: true, scheduleDrain: false);
      }
    } finally {
      _applyingScrollRequests = false;
    }
    return handledAny;
  }

  void _stopSmoothScroll() {
    _smoothScrollTargets.clear();
    if (_smoothScrollTicker.isActive) _smoothScrollTicker.stop();
  }

  void _startSmoothScrollRequests(List<SceneScrollRequest> requests) {
    _stopInertia();
    for (final req in requests) {
      if (req.domId == 0) {
        final fromX = clampScrollOffset(_rootScrollX, _rootMaxScrollX);
        final fromY = clampScrollOffset(_rootScrollY, _rootMaxScrollY);
        final toX = clampScrollOffset(req.x, _rootMaxScrollX);
        final toY = clampScrollOffset(req.y, _rootMaxScrollY);
        if ((toX - fromX).abs() <= 1e-6 && (toY - fromY).abs() <= 1e-6) {
          continue;
        }
        _smoothScrollTargets[0] = _SmoothScrollTarget(
          domId: 0,
          fromX: fromX,
          fromY: fromY,
          toX: toX,
          toY: toY,
        );
      } else {
        final c = _scrollState.containerForDomId(req.domId) ??
            _scrollState.containerForKey(req.domId);
        if (c == null) continue;
        final fromX = c.scrollX;
        final fromY = c.scrollY;
        final toX = clampScrollOffset(req.x, c.maxScrollX);
        final toY = clampScrollOffset(req.y, c.maxScrollY);
        if ((toX - fromX).abs() <= 1e-6 && (toY - fromY).abs() <= 1e-6) {
          continue;
        }
        _smoothScrollTargets[c.domId] = _SmoothScrollTarget(
          domId: c.domId,
          fromX: fromX,
          fromY: fromY,
          toX: toX,
          toY: toY,
        );
      }
    }
    if (_smoothScrollTargets.isEmpty) return;
    // Restart the ticker so retargeting mid-animation starts a fresh 280ms
    // curve from the current offsets instead of jumping near the end.
    if (_smoothScrollTicker.isActive) _smoothScrollTicker.stop();
    _smoothScrollTicker.start();
  }

  void _onSmoothScrollTick(Duration elapsed) {
    if (!mounted || _smoothScrollTargets.isEmpty) {
      _stopSmoothScroll();
      return;
    }
    final elapsedMs = elapsed.inMicroseconds / 1000.0;
    final t = (elapsedMs / _smoothScrollDurationMs).clamp(0.0, 1.0).toDouble();
    final done = t >= 1.0;
    var nextState = _scrollState;
    var containersChanged = false;
    var rootX = clampScrollOffset(_rootScrollX, _rootMaxScrollX);
    var rootY = clampScrollOffset(_rootScrollY, _rootMaxScrollY);
    final targets = _smoothScrollTargets.values.toList(growable: false);
    for (final target in targets) {
      final nx = smoothScrollOffset(target.fromX, target.toX, t);
      final ny = smoothScrollOffset(target.fromY, target.toY, t);
      if (target.domId == 0) {
        rootX = clampScrollOffset(nx, _rootMaxScrollX);
        rootY = clampScrollOffset(ny, _rootMaxScrollY);
      } else {
        final c = nextState.containerForDomId(target.domId) ??
            nextState.containerForKey(target.domId);
        if (c == null) continue;
        final updated = nextState.withContainerOffset(c.key, nx, ny);
        if (!identical(updated, nextState)) {
          nextState = updated;
          containersChanged = true;
        }
      }
    }
    if (containersChanged) {
      for (final c in nextState.containers.values) {
        _scrollOverrides[c.key] = SceneOffset(c.scrollX, c.scrollY);
      }
      if (mounted) {
        setState(() {
          _scrollState = nextState;
        });
      } else {
        _scrollState = nextState;
      }
    }
    _setRootScroll(rootX, rootY);
    if (done) {
      _smoothScrollTargets.clear();
      _stopSmoothScroll();
      _scheduleScrollOffsetsPush();
    } else {
      _pushScrollOffsetsToEngine(force: false, scheduleDrain: false);
    }
  }

  SceneScrollState _ensureScrollState(EngineScene scene) {
    if (!identical(_scrollStateScene, scene)) {
      _scrollStateScene = scene;
      final fresh = SceneScrollState.fromScene(
        scene,
        overrides: _scrollOverrides,
      );
      final liveKeys = {
        for (final c in fresh.containers.values) c.key,
      };
      _scrollOverrides.removeWhere((key, _) => !liveKeys.contains(key));
      for (final c in fresh.containers.values) {
        _scrollOverrides[c.key] = SceneOffset(c.scrollX, c.scrollY);
      }
      _scrollState = fresh;
      _scheduleScrollOffsetsPush();
    }
    return _scrollState;
  }

  Map<int, SceneBoxPaintTransform> _scrollTransformsFor(
    EngineScene scene,
    SceneScrollState state,
  ) {
    if (identical(_scrollTransformsScene, scene) &&
        identical(_scrollTransformsState, state)) {
      compositorMetrics.scrollTransformReuses++;
      return _scrollTransformsCache;
    }
    _scrollTransformsCache = scrollTransformsForScene(scene, state);
    _scrollTransformsScene = scene;
    _scrollTransformsState = state;
    return _scrollTransformsCache;
  }

  void _setRootScroll(double x, double y) {
    final controller = widget.page.scrollController;
    if (controller.hasClients) {
      final targetY = clampScrollOffset(y, _rootMaxScrollY);
      if ((controller.offset - targetY).abs() > 1e-6) {
        controller.jumpTo(targetY);
      }
    }
    if (_rootScrollXController.hasClients) {
      final targetX = clampScrollOffset(x, _rootMaxScrollX);
      if ((_rootScrollXController.offset - targetX).abs() > 1e-6) {
        _rootScrollXController.jumpTo(targetX);
      }
    }
  }

  void _applyScrollResult(SceneScrollDragResult result) {
    final stateChanged = !identical(result.state, _scrollState);
    if (stateChanged) {
      for (final key in result.changedContainerKeys) {
        final c = result.state.containerForKey(key);
        if (c != null) {
          _scrollOverrides[key] = SceneOffset(c.scrollX, c.scrollY);
        }
      }
      if (mounted) {
        setState(() {
          _scrollState = result.state;
        });
      } else {
        _scrollState = result.state;
      }
    }
    if (result.rootChanged) _setRootScroll(result.rootScrollX, result.rootScrollY);
    if (stateChanged || result.rootChanged) _scheduleScrollOffsetsPush();
  }

  void _onDragStart(Offset local, PointerDeviceKind kind) {
    _stopInertia();
    final chain = _scrollState.scrollContainerChainAtViewportPoint(
      local.dx,
      local.dy,
      rootScrollY: _rootScrollY,
    );
    _dragChain = [for (final c in chain) c.key];
  }

  void _onDragUpdate(double scrollDx, double scrollDy, Offset local) {
    final result = applySceneScrollDrag(
      state: _scrollState,
      rootScrollX: 0.0,
      rootScrollY: _rootScrollY,
      rootMaxScrollX: 0.0,
      rootMaxScrollY: _rootMaxScrollY,
      pointerX: local.dx,
      pointerY: local.dy,
      dx: scrollDx,
      dy: scrollDy,
      chainKeys: _dragChain,
    );
    _applyScrollResult(result);
  }

  void _onDragEnd(double velocityX, double velocityY) {
    _inertiaChain = _dragChain;
    _dragChain = null;
    if (!_inertia.start(velocityX, velocityY)) return;
    _lastInertiaElapsedMs = 0.0;
    if (!_inertiaTicker.isActive) _inertiaTicker.start();
  }

  void _onDragCancel() {
    _dragChain = null;
  }

  void _stopInertia() {
    _inertia.stop();
    if (_inertiaTicker.isActive) _inertiaTicker.stop();
    _inertiaChain = null;
    _lastInertiaElapsedMs = 0.0;
  }

  void _onInertiaTick(Duration elapsed) {
    if (!mounted) {
      _stopInertia();
      return;
    }
    final ms = elapsed.inMicroseconds / 1000.0;
    final dt = (ms - _lastInertiaElapsedMs) / 1000.0;
    _lastInertiaElapsedMs = ms;
    if (dt <= 0.0) return;
    final step = _inertia.advance(dt);
    if (step.dx.abs() > 1e-6 || step.dy.abs() > 1e-6) {
      final result = applySceneScrollDrag(
        state: _scrollState,
        rootScrollX: _rootScrollX,
        rootScrollY: _rootScrollY,
        rootMaxScrollX: _rootMaxScrollX,
        rootMaxScrollY: _rootMaxScrollY,
        dx: step.dx,
        dy: step.dy,
        chainKeys: _inertiaChain,
      );
      _applyScrollResult(result);
      if (result.consumedX.abs() <= 1e-6 &&
          result.consumedY.abs() <= 1e-6) {
        _stopInertia();
        return;
      }
    }
    if (!_inertia.isActive) {
      _inertiaTicker.stop();
      _inertiaChain = null;
      _lastInertiaElapsedMs = 0.0;
    }
  }

  void _onPointerSignal(PointerScrollEvent event) {
    final local = event.localPosition;
    final delta = event.scrollDelta;
    if (delta.dx.abs() <= 1e-6 && delta.dy.abs() <= 1e-6) return;
    final rootY = _rootScrollY;
    final chain = _scrollState.scrollContainerChainAtViewportPoint(
      local.dx,
      local.dy,
      rootScrollY: rootY,
    );
    final chainKeys = [for (final c in chain) c.key];
    final preview = applySceneScrollDrag(
      state: _scrollState,
      rootScrollX: _rootScrollX,
      rootScrollY: rootY,
      rootMaxScrollX: _rootMaxScrollX,
      rootMaxScrollY: _rootMaxScrollY,
      dx: delta.dx,
      dy: delta.dy,
      chainKeys: chainKeys,
    );
    if (!preview.changed) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      if (!mounted) return;
      _stopInertia();
      final result = applySceneScrollDrag(
        state: _scrollState,
        rootScrollX: _rootScrollX,
        rootScrollY: _rootScrollY,
        rootMaxScrollX: _rootMaxScrollX,
        rootMaxScrollY: _rootMaxScrollY,
        dx: delta.dx,
        dy: delta.dy,
        chainKeys: chainKeys,
      );
      _applyScrollResult(result);
    });
  }

  String _boxListTransformSignature(
    Iterable<SceneBox> boxes,
    Map<int, SceneBoxPaintTransform> transforms,
  ) {
    if (transforms.isEmpty) return '0';
    StringBuffer? buf;
    for (final b in boxes) {
      final t = transforms[b.id];
      if (t == null) continue;
      final key = sceneBoxPaintTransformKey(t);
      if (key == '0') continue;
      buf ??= StringBuffer('1');
      buf
        ..write(b.id)
        ..write(':')
        ..write(key)
        ..write(';');
    }
    return buf?.toString() ?? '0';
  }

  String _tileCacheKey(
    SceneTilePlan tile,
    Map<int, SceneBoxPaintTransform> transforms,
  ) =>
      '${tile.cacheKey}|t=${_boxListTransformSignature(tile.boxes, transforms)}';

  String _transformsSignature(
    Map<int, SceneBoxPaintTransform> transforms,
  ) {
    if (identical(_lastTransformSigMap, transforms)) {
      return _lastTransformSig;
    }
    final buf = StringBuffer();
    if (transforms.isNotEmpty) {
      buf.write('1');
      for (final entry in transforms.entries) {
        buf
          ..write(entry.key)
          ..write(':')
          ..write(sceneBoxPaintTransformKey(entry.value))
          ..write(';');
      }
    }
    final sig = buf.isEmpty ? '0' : buf.toString();
    _lastTransformSigMap = transforms;
    _lastTransformSig = sig;
    return sig;
  }

  String _flowContentSig(ScenePlan plan) {
    if (identical(_flowSigBoxes, plan.flowBoxes)) return _flowContentSignature;
    final buf = StringBuffer();
    for (final b in plan.flowBoxes) {
      buf
        ..write(b.id)
        ..write(':')
        ..write(sceneBoxFingerprint(b))
        ..write(';');
    }
    _flowSigBoxes = plan.flowBoxes;
    _flowContentSignature = stableHash(buf.toString());
    return _flowContentSignature;
  }

  String _fixedContentSig(ScenePlan plan) {
    if (identical(_fixedSigBoxes, plan.fixedBoxes)) {
      return _fixedContentSignature;
    }
    final buf = StringBuffer();
    for (final b in plan.fixedBoxes) {
      buf
        ..write(b.id)
        ..write(':')
        ..write(sceneBoxFingerprint(b))
        ..write(';');
    }
    _fixedSigBoxes = plan.fixedBoxes;
    _fixedContentSignature = stableHash(buf.toString());
    return _fixedContentSignature;
  }

  ScenePlan _updatePlan(
    BuildContext context,
    Map<int, SceneBoxPaintTransform> transforms,
  ) {
    final page = widget.page;
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    final reusable = _plan != null &&
        identical(_planScene, widget.scene) &&
        identical(_planResolved, widget.resolvedBoxes) &&
        _planFontEpoch == page.fontEpoch &&
        _planBgImageEpoch == page.bgImageEpoch &&
        _planDpr == dpr &&
        _planBaseUrl == page.baseUrl &&
        identical(_planBgImages, page.bgImages) &&
        _planHighlight == page.highlightBoxId;
    if (reusable) {
      final plan = _plan!;
      final liveTileKeys = <String>{
        for (final t in plan.tiles)
          if (t.hasContent) _tileCacheKey(t, transforms),
      };
      _tileWidgets.removeWhere((key, _) => !liveTileKeys.contains(key));
      _damage = _planCache.diff(
        plan,
        plan,
        previousTimeMs: _lastTimeMs,
        nextTimeMs: widget.timeMs,
      );
      _lastTimeMs = widget.timeMs;
      return plan;
    }
    final previous = _plan;
    final previousTime = _lastTimeMs;
    final next = _planCache.plan(
      widget.scene,
      resolvedBoxes: widget.resolvedBoxes,
      fontEpoch: page.fontEpoch,
      bgImageEpoch: page.bgImageEpoch,
      pixelRatio: dpr,
      highlightBoxId: page.highlightBoxId,
    );
    _damage = previous == null
        ? _planCache.initialDamage(next)
        : _planCache.diff(
            previous,
            next,
            previousTimeMs: previousTime,
            nextTimeMs: widget.timeMs,
          );
    _plan = next;
    _planScene = widget.scene;
    _planResolved = widget.resolvedBoxes;
    _planFontEpoch = page.fontEpoch;
    _planBgImageEpoch = page.bgImageEpoch;
    _planDpr = dpr;
    _planBaseUrl = page.baseUrl;
    _planBgImages = page.bgImages;
    _planHighlight = page.highlightBoxId;
    _lastTimeMs = widget.timeMs;
    final liveTileKeys = <String>{
      for (final t in next.tiles)
        if (t.hasContent) _tileCacheKey(t, transforms),
    };
    _tileWidgets.removeWhere((key, _) => !liveTileKeys.contains(key));
    return next;
  }

  Widget _tileWidget(
    SceneTilePlan tile,
    Map<int, SceneBoxPaintTransform> transforms,
  ) {
    final cacheKey = _tileCacheKey(tile, transforms);
    final cached = _tileWidgets[cacheKey];
    if (cached != null) {
      compositorMetrics.tileLayerCacheHits++;
      return cached;
    }
    final page = widget.page;
    final painter = ScenePainter(
      widget.scene,
      boxes: tile.boxes,
      paintBackground: false,
      timeMs: 0.0,
      bgImages: page.bgImages,
      baseUrl: page.baseUrl,
      originY: tile.rect.top,
      clipToBounds: true,
      transforms: transforms,
      assetEpoch: page.fontEpoch + page.bgImageEpoch,
    );
    final layer = Positioned(
      key: ValueKey('scene-tile-${tile.index}-$cacheKey'),
      left: tile.rect.left,
      top: tile.rect.top,
      width: tile.rect.width,
      height: tile.rect.height,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: painter,
          isComplex: true,
          willChange: false,
        ),
      ),
    );
    _tileWidgets[cacheKey] = layer;
    compositorMetrics.tileLayerBuilds++;
    compositorMetrics.layerRebuilds++;
    return layer;
  }

  Widget? _dynamicFlowLayer(
    ScenePlan plan,
    SceneDamage damage,
    Map<int, SceneBoxPaintTransform> transforms,
  ) {
    if (plan.dynamicFlowBoxes.isEmpty) {
      _dynamicFlowWidget = null;
      _dynamicFlowKey = '';
      return null;
    }
    final page = widget.page;
    final transformSig =
        _boxListTransformSignature(plan.dynamicFlowBoxes, transforms);
    final hasAnimated = plan.dynamicFlowBoxes.any((b) => b.animation != null);
    final timeListenable = widget.timeListenable;
    final usesNotifier = timeListenable != null && hasAnimated;
    final key = '${plan.dynamicCacheKey}|'
        '${page.fontEpoch}:${page.bgImageEpoch}|${page.baseUrl}|'
        't=$transformSig';
    if (_dynamicFlowWidget != null &&
        _dynamicFlowKey == key &&
        (usesNotifier || !damage.dynamicDirty)) {
      return _dynamicFlowWidget;
    }
    final bounds = plan.layerFor(SceneLayerRole.dynamicFlow)?.bounds ??
        SceneRect(0, 0, plan.sceneWidth, plan.sceneHeight);
    final originX = bounds.width > 0 ? bounds.left : 0.0;
    final originY = bounds.height > 0 ? bounds.top : 0.0;
    ScenePainter buildPainter(double timeMs) => ScenePainter(
          widget.scene,
          boxes: plan.dynamicFlowBoxes,
          paintBackground: false,
          timeMs: timeMs,
          bgImages: page.bgImages,
          baseUrl: page.baseUrl,
          originX: originX,
          originY: originY,
          clipToBounds: false,
          transforms: transforms,
          assetEpoch: page.fontEpoch + page.bgImageEpoch,
          layerRole: SceneLayerRole.dynamicFlow,
        );
    Widget paint;
    if (usesNotifier) {
      paint = ValueListenableBuilder<double>(
        valueListenable: timeListenable,
        builder: (context, timeMs, _) => CustomPaint(
          painter: buildPainter(timeMs),
          isComplex: true,
          willChange: true,
        ),
      );
    } else {
      paint = CustomPaint(
        painter: buildPainter(widget.timeMs),
        isComplex: true,
        willChange: true,
      );
    }
    final layer = Positioned(
      key: ValueKey('scene-dynamic-${plan.dynamicCacheKey}-$transformSig'),
      left: originX,
      top: originY,
      width: math.max(1.0, bounds.width),
      height: math.max(1.0, bounds.height),
      child: RepaintBoundary(child: paint),
    );
    _dynamicFlowWidget = layer;
    _dynamicFlowKey = key;
    compositorMetrics.dynamicLayerBuilds++;
    compositorMetrics.layerRebuilds++;
    return layer;
  }

  Widget? _fixedStaticLayer(ScenePlan plan) {
    if (plan.fixedStaticBoxes.isEmpty) {
      _fixedStaticWidget = null;
      _fixedStaticKey = '';
      return null;
    }
    if (_fixedStaticWidget != null &&
        _fixedStaticKey == plan.fixedStaticCacheKey) {
      return _fixedStaticWidget;
    }
    final page = widget.page;
    final painter = ScenePainter(
      widget.scene,
      boxes: plan.fixedStaticBoxes,
      paintBackground: false,
      timeMs: 0.0,
      bgImages: page.bgImages,
      baseUrl: page.baseUrl,
      assetEpoch: page.fontEpoch + page.bgImageEpoch,
      layerRole: SceneLayerRole.fixedStatic,
    );
    final layer = Positioned.fill(
      key: const ValueKey('scene-fixed-static'),
      child: IgnorePointer(
        child: RepaintBoundary(
          child: CustomPaint(
            painter: painter,
            isComplex: true,
            willChange: false,
          ),
        ),
      ),
    );
    _fixedStaticWidget = layer;
    _fixedStaticKey = plan.fixedStaticCacheKey;
    compositorMetrics.fixedLayerBuilds++;
    compositorMetrics.layerRebuilds++;
    return layer;
  }

  Widget? _fixedDynamicLayer(ScenePlan plan, SceneDamage damage) {
    if (plan.fixedDynamicBoxes.isEmpty) {
      _fixedDynamicWidget = null;
      _fixedDynamicKey = '';
      return null;
    }
    final page = widget.page;
    final hasAnimated =
        plan.fixedDynamicBoxes.any((b) => b.animation != null);
    final timeListenable = widget.timeListenable;
    final usesNotifier = timeListenable != null && hasAnimated;
    final key = '${plan.fixedDynamicCacheKey}|'
        '${page.fontEpoch}:${page.bgImageEpoch}|${page.baseUrl}';
    if (_fixedDynamicWidget != null &&
        _fixedDynamicKey == key &&
        (usesNotifier || !damage.fixedDynamicDirty)) {
      return _fixedDynamicWidget;
    }
    ScenePainter buildPainter(double timeMs) => ScenePainter(
          widget.scene,
          boxes: plan.fixedDynamicBoxes,
          paintBackground: false,
          timeMs: timeMs,
          bgImages: page.bgImages,
          baseUrl: page.baseUrl,
          assetEpoch: page.fontEpoch + page.bgImageEpoch,
          layerRole: SceneLayerRole.fixedDynamic,
        );
    Widget paint;
    if (usesNotifier) {
      paint = ValueListenableBuilder<double>(
        valueListenable: timeListenable,
        builder: (context, timeMs, _) => CustomPaint(
          painter: buildPainter(timeMs),
          isComplex: true,
          willChange: true,
        ),
      );
    } else {
      paint = CustomPaint(
        painter: buildPainter(widget.timeMs),
        isComplex: true,
        willChange: true,
      );
    }
    final layer = Positioned.fill(
      key: const ValueKey('scene-fixed-dynamic'),
      child: IgnorePointer(
        child: RepaintBoundary(child: paint),
      ),
    );
    _fixedDynamicWidget = layer;
    _fixedDynamicKey = key;
    compositorMetrics.fixedLayerBuilds++;
    compositorMetrics.layerRebuilds++;
    return layer;
  }

  String _playerCacheKey(_PageView page) =>
      '${page.baseUrl}|${page.playerSrc}|${page.playerError}|'
      '${identityHashCode(page.controller)}|${page.isDemo}';

  String _layerScope(_PageView page) =>
      '${page.baseUrl}|${page.isDemo ? 1 : 0}|${_playerCacheKey(page)}|'
      '${page.fontEpoch}:${page.bgImageEpoch}|${page.scene.width}';

  List<Widget> _flowWidgetLayers(
    ScenePlan plan,
    Map<int, SceneBoxPaintTransform> transforms,
  ) {
    final page = widget.page;
    final key = '${_flowContentSig(plan)}|${_transformsSignature(transforms)}|'
        '${_layerScope(page)}';
    if (_flowLayersKey == key) return _flowLayers;
    _flowLayersKey = key;
    _flowLayers = page._boxLayers(
      context,
      plan.flowBoxes,
      transforms: transforms,
      cache: _flowLayerCache,
      cacheScope: _layerScope(page),
    );
    return _flowLayers;
  }

  List<Widget> _fixedWidgetLayers(ScenePlan plan) {
    final page = widget.page;
    final key = '${_fixedContentSig(plan)}|${_layerScope(page)}';
    if (_fixedLayersKey == key) return _fixedLayers;
    _fixedLayersKey = key;
    _fixedLayers = page._boxLayers(
      context,
      plan.fixedBoxes,
      cache: _fixedLayerCache,
      cacheScope: _layerScope(page),
    );
    return _fixedLayers;
  }

  List<Widget> _highlightLayers(
    List<SceneBox> boxes,
    int? highlightBoxId, {
    Map<int, SceneBoxPaintTransform> transforms = const {},
  }) {
    if (highlightBoxId == null) return const [];
    return [
      for (final hb in boxes.where((b) => b.id == highlightBoxId))
        positionedSceneBoxLayer(
          hb,
          IgnorePointer(
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0x2200A8FF),
                border: Border.all(color: const Color(0xFFFFB300), width: 2),
              ),
            ),
          ),
          transforms: transforms,
        ),
    ];
  }

  Widget _scrollbarOverlay(double viewportWidth, double viewportHeight) {
    return Positioned.fill(
      child: IgnorePointer(
        child: AnimatedBuilder(
          animation: Listenable.merge([
            widget.page.scrollController,
            _rootScrollXController,
          ]),
          builder: (context, _) {
            final rootX = clampScrollOffset(_rootScrollX, _rootMaxScrollX);
            final rootY = clampScrollOffset(_rootScrollY, _rootMaxScrollY);
            return CustomPaint(
              painter: _ScrollbarOverlayPainter(
                scrollState: _scrollState,
                rootScrollX: rootX,
                rootScrollY: rootY,
                rootMaxScrollX: _rootMaxScrollX,
                rootMaxScrollY: _rootMaxScrollY,
                viewportWidth: viewportWidth,
                viewportHeight: viewportHeight,
              ),
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    compositorMetrics.pageBuilds++;
    final page = widget.page;
    final scene = widget.scene;
    final scrollState = _ensureScrollState(scene);
    final scrollTransforms = _scrollTransformsFor(scene, scrollState);
    final plan = _updatePlan(context, scrollTransforms);
    final damage = _damage ?? _planCache.initialDamage(plan);
    final pageColor =
        parseHexColor(scene.background, fallback: const Color(0xFF0D1117));
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: 'Page content',
      child: ColoredBox(
        color: pageColor,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final viewportWidth = constraints.hasBoundedWidth
                ? constraints.maxWidth
                : scene.width;
            final viewportHeight = constraints.hasBoundedHeight
                ? constraints.maxHeight
                : scene.height;
            _viewportWidth = viewportWidth;
            _viewportHeight = viewportHeight;
            final contentHeight = math.max(scene.height, 0.0);
            final totalHeight =
                math.max(contentHeight + 120.0, viewportHeight);
            _fallbackRootMaxScrollY =
                math.max(0.0, totalHeight - viewportHeight);
            var contentWidth = math.max(scene.width, viewportWidth);
            for (final b in scene.boxes) {
              if (b.fixed || !b.w.isFinite || !b.x.isFinite) continue;
              final right = b.x + b.w;
              if (right.isFinite && right > contentWidth) contentWidth = right;
            }
            _fallbackRootContentWidth = contentWidth;
            _fallbackRootMaxScrollX =
                math.max(0.0, contentWidth - viewportWidth);
            final tiles = <Widget>[
              for (final tile in plan.tiles)
                if (tile.hasContent) _tileWidget(tile, scrollTransforms),
            ];
            final dynamicLayer =
                _dynamicFlowLayer(plan, damage, scrollTransforms);
            final flowLayers = _flowWidgetLayers(plan, scrollTransforms);
            final highlightFlow = _highlightLayers(
              plan.flowBoxes,
              page.highlightBoxId,
              transforms: scrollTransforms,
            );
            final verticalScroll = SingleChildScrollView(
              controller: page.scrollController,
              // Pointer drag/wheel/fling is driven by SceneScrollDragDetector
              // so nested scroll containers and root chaining share one path.
              physics: const NeverScrollableScrollPhysics(),
              child: RepaintBoundary(
                key: page.captureKey,
                child: SizedBox(
                  width: contentWidth,
                  height: totalHeight,
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    child: Stack(
                      children: [
                        Positioned.fill(child: ColoredBox(color: pageColor)),
                        ...tiles,
                        if (dynamicLayer != null) dynamicLayer,
                        ...flowLayers,
                        ...highlightFlow,
                      ],
                    ),
                  ),
                ),
              ),
            );
            final scroll = SingleChildScrollView(
              controller: _rootScrollXController,
              scrollDirection: Axis.horizontal,
              physics: const NeverScrollableScrollPhysics(),
              child: SizedBox(
                width: contentWidth,
                height: viewportHeight,
                child: verticalScroll,
              ),
            );
            final configuredScroll = ScrollConfiguration(
              behavior: const _BrowserScrollBehavior(),
              child: scroll,
            );
            final scrollbar =
                _scrollbarOverlay(viewportWidth, viewportHeight);
            Widget pageStack;
            if (plan.fixedBoxes.isEmpty && plan.stickyBoxes.isEmpty) {
              pageStack = Stack(
                children: [
                  Positioned.fill(child: configuredScroll),
                  scrollbar,
                ],
              );
            } else {
              final fixedChildren = <Widget>[];
              final fixedStatic = _fixedStaticLayer(plan);
              if (fixedStatic != null) fixedChildren.add(fixedStatic);
              final fixedDynamic = _fixedDynamicLayer(plan, damage);
              if (fixedDynamic != null) fixedChildren.add(fixedDynamic);
              fixedChildren.addAll(_fixedWidgetLayers(plan));
              fixedChildren.addAll(
                  _highlightLayers(plan.fixedBoxes, page.highlightBoxId));
              pageStack = Stack(
                children: [
                  Positioned.fill(child: configuredScroll),
                  if (plan.stickyBoxes.isNotEmpty)
                    Positioned.fill(
                      child: RepaintBoundary(
                        child: StickySceneLayer(
                          scene: scene,
                          boxes: plan.stickyBoxes,
                          scrollController: page.scrollController,
                          viewportWidth: viewportWidth,
                          viewportHeight: viewportHeight,
                          scrollState: scrollState,
                          baseUrl: page.baseUrl,
                          onNavigate: page.onNavigate,
                          timeMs: widget.timeMs,
                          timeListenable: widget.timeListenable,
                          bgImages: page.bgImages,
                          assetEpoch: page.fontEpoch + page.bgImageEpoch,
                        ),
                      ),
                    ),
                  if (plan.fixedBoxes.isNotEmpty)
                    Positioned.fill(
                      child: RepaintBoundary(
                        child: Stack(children: fixedChildren),
                      ),
                    ),
                  scrollbar,
                ],
              );
            }
            return SceneScrollDragDetector(
              dragSlop: _dragSlop,
              onPointerSignal: (event, _) => _onPointerSignal(event),
              onDragStart: _onDragStart,
              onDragUpdate: _onDragUpdate,
              onDragEnd: _onDragEnd,
              onDragCancel: _onDragCancel,
              child: pageStack,
            );
          },
        ),
      ),
    );
  }
}

class _TransitionClock extends StatefulWidget {
  final EngineScene scene;
  final bool animated;
  final Widget Function(
    BuildContext,
    double,
    List<SceneBox>,
    ValueListenable<double>?,
  ) builder;

  const _TransitionClock({
    required this.scene,
    required this.animated,
    required this.builder,
  });

  @override
  State<_TransitionClock> createState() => _TransitionClockState();
}

class _TransitionClockState extends State<_TransitionClock>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  final ValueNotifier<double> _time = ValueNotifier<double>(0.0);
  double _ms = 0.0;
  final Map<String, _TransitionTrack> _tracks = {};

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    _syncTicker();
  }

  bool get _active => widget.animated || _tracks.isNotEmpty;

  void _syncTicker() {
    if (_active) {
      if (!_ticker.isActive) _ticker.start();
    } else {
      if (_ticker.isActive) _ticker.stop();
      _ms = 0.0;
      if (_time.value != 0.0) _time.value = 0.0;
    }
  }

  void _onTick(Duration elapsed) {
    if (!mounted) return;
    final ms = elapsed.inMilliseconds.toDouble();
    final hadTracks = _tracks.isNotEmpty;
    _tracks.removeWhere((_, t) => t.isComplete(ms));
    if (!widget.animated && _tracks.isEmpty) {
      _ticker.stop();
      _ms = 0.0;
      if (_time.value != 0.0) _time.value = 0.0;
      if (hadTracks) setState(() {});
      return;
    }
    _ms = ms;
    if (_tracks.isEmpty) {
      // Pure CSS-animation path: only dynamic/sticky layers listen to the
      // time notifier; the page tree, static tiles and interactive layers do
      // not rebuild per frame.
      _time.value = ms;
      if (hadTracks) setState(() {});
    } else {
      // Transition frames change resolved box geometry, so the page needs the
      // new resolved list; the scene plan/damage cache keeps tiles cached.
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(covariant _TransitionClock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.scene, oldWidget.scene)) {
      final oldResolved =
          _resolveTransitionBoxes(oldWidget.scene.boxes, _ms, _tracks);
      _buildTransitions(
        oldBoxes: oldResolved,
        newBoxes: widget.scene.boxes,
        nowMs: _ms,
        tracks: _tracks,
      );
    }
    _syncTicker();
  }

  @override
  void dispose() {
    _ticker.dispose();
    _time.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final resolved = _resolveTransitionBoxes(widget.scene.boxes, _ms, _tracks);
    final listenable = _tracks.isEmpty ? _time : null;
    return widget.builder(context, _ms, resolved, listenable);
  }
}

class StickySceneLayer extends StatefulWidget {
  final EngineScene scene;
  final List<SceneBox> boxes;
  final ScrollController scrollController;
  final double viewportHeight;
  final double viewportWidth;
  final SceneScrollState? scrollState;
  final String baseUrl;
  final void Function(String url) onNavigate;
  final double timeMs;
  final Map<String, ui.Image> bgImages;
  final int assetEpoch;
  final ValueListenable<double>? timeListenable;

  const StickySceneLayer({
    super.key,
    required this.scene,
    required this.boxes,
    required this.scrollController,
    required this.viewportHeight,
    this.viewportWidth = 0.0,
    this.scrollState,
    required this.baseUrl,
    required this.onNavigate,
    this.timeMs = 0.0,
    this.bgImages = const {},
    this.assetEpoch = 0,
    this.timeListenable,
  });

  @override
  State<StickySceneLayer> createState() => _StickySceneLayerState();
}

class _StickySceneLayerState extends State<StickySceneLayer> {
  final SceneStickyTransformMemo _transformMemo = SceneStickyTransformMemo();
  final BoxLayerCache _overlayCache = BoxLayerCache();
  Listenable? _repaintListenable;

  @override
  void initState() {
    super.initState();
    _updateListenable();
  }

  @override
  void didUpdateWidget(covariant StickySceneLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.boxes, widget.boxes) ||
        !identical(oldWidget.scrollState, widget.scrollState) ||
        !identical(oldWidget.scrollController, widget.scrollController) ||
        !identical(oldWidget.timeListenable, widget.timeListenable)) {
      _updateListenable();
    }
  }

  void _updateListenable() {
    final listenables = <Listenable>[widget.scrollController];
    if (widget.timeListenable != null &&
        widget.boxes.any((b) => b.animation != null)) {
      listenables.add(widget.timeListenable!);
    }
    _repaintListenable =
        listenables.length == 1 ? listenables.first : Listenable.merge(listenables);
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _repaintListenable ?? widget.scrollController,
      builder: (context, _) {
        final offset = widget.scrollController.hasClients
            ? widget.scrollController.offset
            : 0.0;
        final hasAnimatedBoxes = widget.boxes.any((b) => b.animation != null);
        final time = widget.timeListenable != null && hasAnimatedBoxes
            ? widget.timeListenable!.value
            : widget.timeMs;
        final transforms = _transformMemo.transformsFor(
          boxes: widget.boxes,
          viewportWidth: widget.viewportWidth,
          viewportHeight: widget.viewportHeight,
          scrollY: offset,
          scrollState: widget.scrollState,
        );
        compositorMetrics.stickyLayerBuilds++;
        final scope = '${widget.baseUrl}|${widget.viewportWidth.toStringAsFixed(2)}|'
            '${widget.viewportHeight.toStringAsFixed(2)}';
        Widget cached(String role, SceneBox b, Widget Function() create) =>
            _overlayCache.getOrBuild(
              _boxLayerKey(scope, 'sticky-$role', b, transforms[b.id]),
              create,
            );
        final layers = <Widget>[
          Positioned.fill(
            child: IgnorePointer(
              child: CustomPaint(
                painter: ScenePainter(
                  widget.scene,
                  boxes: widget.boxes,
                  paintBackground: false,
                  transforms: transforms,
                  timeMs: time,
                  bgImages: widget.bgImages,
                  baseUrl: widget.baseUrl,
                  assetEpoch: widget.assetEpoch,
                ),
                isComplex: true,
                willChange: true,
              ),
            ),
          ),
        ];
        for (final b in widget.boxes.where(
            (b) => b.kind == 'text' && b.href != null && b.h >= 8)) {
          layers.add(cached(
            'link',
            b,
            () => positionedSceneBoxLayer(
              b,
              ExcludeSemantics(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    final target = _resolveUrl(widget.baseUrl, b.href!);
                    if (target != null) widget.onNavigate(target);
                  },
                ),
              ),
              key: ValueKey('sticky-link-${b.id}'),
              transforms: transforms,
            ),
          ));
        }
        for (final b in widget.boxes.where((b) =>
            b.kind == 'text' &&
            ((b.text ?? '').trim().isNotEmpty ||
                (b.ariaLabel ?? '').trim().isNotEmpty) &&
            b.h >= 8)) {
          final node = _cachedA11yNode(b);
          if (!node.inSemanticsTree) continue;
          layers.add(cached(
            'semantics',
            b,
            () {
              compositorMetrics.semanticsLayerBuilds++;
              final raw = (b.text ?? '').trim();
              final label =
                  node.label.trim().isNotEmpty ? node.label.trim() : raw;
              final target =
                  b.href != null ? _resolveUrl(widget.baseUrl, b.href!) : null;
              final isLink = node.role == A11yRole.link;
              final isButton = node.role == A11yRole.button;
              final headingLevel =
                  node.role == A11yRole.heading ? node.headingLevel : null;
              return positionedSceneBoxLayer(
                b,
                Semantics(
                  container: true,
                  label: label,
                  hint: node.hint,
                  value: node.value,
                  header: headingLevel != null,
                  headingLevel: headingLevel,
                  link: isLink,
                  linkUrl:
                      isLink && target != null ? Uri.tryParse(target) : null,
                  button: isButton,
                  enabled: node.interactive ? !node.disabled : null,
                  liveRegion: node.liveRegion ? true : null,
                  textDirection: resolveBoxDirection(b, label),
                  onTap: target != null && (isLink || isButton)
                      ? () => widget.onNavigate(target)
                      : null,
                  child: const SizedBox.expand(),
                ),
                key: ValueKey('sticky-semantics-${b.id}'),
                transforms: transforms,
              );
            },
          ));
        }
        _overlayCache.sweep();
        return Stack(children: layers);
      },
    );
  }
}

class _PageInput extends StatefulWidget {
  final SceneBox box;
  final ValueChanged<String> onChanged;
  final VoidCallback onSubmit;

  const _PageInput({
    required this.box,
    required this.onChanged,
    required this.onSubmit,
  });

  @override
  State<_PageInput> createState() => _PageInputState();
}

class _PageInputState extends State<_PageInput> {
  late final TextEditingController _controller;
  final FocusNode _focus = FocusNode();
  TextDirection _inputDirection = TextDirection.ltr;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.box.value);
    _inputDirection = detectTextDirection(_controller.text);
    _controller.addListener(_onControllerChanged);
    _focus.addListener(_onFocusChanged);
  }

  void _onControllerChanged() {
    final next = detectTextDirection(_controller.text);
    if (next != _inputDirection && mounted) {
      setState(() => _inputDirection = next);
    }
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  String _fileName(String path) {
    final parts =
        path.split(RegExp(r'[\\/]')).where((p) => p.isNotEmpty).toList();
    return parts.isEmpty ? path : parts.last;
  }

  Future<void> _chooseFile() async {
    if (widget.box.disabled) return;
    final selected = await showFilePickerDialog(
      context,
      initialPath: widget.box.value,
    );
    if (!mounted || selected == null || selected.isEmpty) return;
    widget.onChanged(selected);
  }

  @override
  void didUpdateWidget(covariant _PageInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_focus.hasFocus && _controller.text != widget.box.value) {
      _controller.text = widget.box.value;
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    _focus.removeListener(_onFocusChanged);
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  String _semanticLabel(SceneBox box) {
    if (box.placeholder.trim().isNotEmpty) return box.placeholder.trim();
    if ((box.text ?? '').trim().isNotEmpty) return box.text!.trim();
    if (box.inputType == 'checkbox' || box.inputType == 'radio') {
      return box.inputType == 'radio' ? 'Radio option' : 'Checkbox';
    }
    if (box.inputType == 'password') return 'Password';
    if (box.inputType == 'search') return 'Search';
    return 'Text input';
  }

  @override
  Widget build(BuildContext context) {
    final box = widget.box;
    final a11y = a11yNodeForBox(box);
    final focused = _focus.hasFocus;
    final fallbackLabel = _semanticLabel(box);
    final label = a11y.label.trim().isNotEmpty ? a11y.label.trim() : fallbackLabel;
    final compact = box.inputType == 'checkbox' || box.inputType == 'radio';
    if (compact) {
      final visual = Align(
        alignment: Alignment.centerLeft,
        child: SizedBox(
          width: box.h,
          height: box.h,
          child: Container(
            decoration: focused
                ? BoxDecoration(
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: kAccent, width: 2),
                  )
                : null,
            child: Checkbox(
              focusNode: _focus,
              value: box.checked,
              activeColor: kAccent,
              checkColor: Colors.black,
              side: const BorderSide(color: Colors.white38, width: 1.4),
              onChanged: box.disabled
                  ? null
                  : (v) => widget.onChanged(v == true ? 'true' : 'false'),
            ),
          ),
        ),
      );
      if (!a11y.inSemanticsTree) return ExcludeSemantics(child: visual);
      return Semantics(
        label: label,
        hint: a11y.hint,
        textDirection: resolveBoxDirection(box, label),
        checked: box.inputType == 'checkbox' || box.inputType == 'radio'
            ? box.checked
            : null,
        mixed: a11y.mixed ? true : null,
        inMutuallyExclusiveGroup: box.inputType == 'radio',
        enabled: !box.disabled,
        liveRegion: a11y.liveRegion ? true : null,
        child: visual,
      );
    }
    final isArea = box.inputType == 'textarea';
    final obscure = box.inputType == 'password';
    final styled = box.bg != null || box.border != null || box.radius > 0;
    final bg = styled
        ? (box.bg != null
            ? parseHexColor(box.bg, fallback: const Color(0x00000000))
            : const Color(0x00000000))
        : const Color(0xFF141A22);
    final fg = box.color != null
        ? parseHexColor(box.color, fallback: Colors.white)
        : Colors.white;
    final borderColor = box.border != null
        ? parseHexColor(box.border, fallback: const Color(0x33FFFFFF))
        : const Color(0x33FFFFFF);
    final radius = box.radius > 0 ? box.radius : 8.0;
    if (box.inputType == 'file') {
      final path = box.value.trim();
      final hasFile = path.isNotEmpty;
      final fileName = hasFile ? _fileName(path) : '';
      final display = hasFile
          ? fileName
          : (box.placeholder.isNotEmpty ? box.placeholder : 'Choose file');
      final fileLabel = label == 'Text input' ? 'File input' : label;
      final result = Semantics(
        label: fileLabel,
        hint: a11y.hint,
        value: hasFile ? fileName : null,
        button: true,
        enabled: !box.disabled,
        liveRegion: a11y.liveRegion ? true : null,
        textDirection: resolveBoxDirection(box, display),
        child: Opacity(
          opacity: box.disabled ? 0.45 : 1.0,
          child: Material(
            color: bg,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(radius),
              side: BorderSide(color: borderColor),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(radius),
              onTap: box.disabled ? null : _chooseFile,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 9),
                child: Row(
                  children: [
                    Icon(
                      hasFile
                          ? Icons.attach_file_rounded
                          : Icons.upload_file_rounded,
                      size: 17,
                      color: hasFile ? kAccent : fg.withValues(alpha: 0.7),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Tooltip(
                        message: hasFile ? path : display,
                        child: Text(
                          display,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textDirection: resolveBoxDirection(box, display),
                          style: TextStyle(
                            color: hasFile ? fg : fg.withValues(alpha: 0.75),
                            fontSize: 13,
                            fontWeight:
                                hasFile ? FontWeight.w500 : FontWeight.w400,
                            fontFamilyFallback: fontFamilyFallback,
                          ),
                        ),
                      ),
                    ),
                    if (hasFile && !box.disabled)
                      Semantics(
                        button: true,
                        label: 'Clear file',
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => widget.onChanged(''),
                          child: Padding(
                            padding: const EdgeInsets.all(4),
                            child: Icon(
                              Icons.close_rounded,
                              size: 16,
                              color: fg.withValues(alpha: 0.6),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      return a11y.inSemanticsTree ? result : ExcludeSemantics(child: result);
    }
    final explicitDir = box.direction?.trim().toLowerCase();
    final autoDirection = _controller.text.isNotEmpty
        ? _inputDirection
        : detectTextDirection(
            box.placeholder.isNotEmpty ? box.placeholder : label);
    final fieldDirection = explicitDir == 'rtl'
        ? TextDirection.rtl
        : (explicitDir == 'ltr' ? TextDirection.ltr : autoDirection);
    final inputAlign = resolveTextAlign(
        box.align == 'left' && explicitDir != null ? 'start' : box.align,
        fieldDirection);
    final inputRadius = boxBorderRadius(box, fallback: 8.0);
    final result = Semantics(
      label: label,
      hint: a11y.hint,
      textDirection: resolveBoxDirection(box, label),
      enabled: !box.disabled,
      textField: true,
      obscured: obscure ? true : null,
      multiline: isArea ? true : null,
      readOnly: box.disabled,
      liveRegion: a11y.liveRegion ? true : null,
      child: Container(
        decoration: BoxDecoration(
          color: bg,
          borderRadius: inputRadius,
          border: focused
              ? Border.all(color: kAccent, width: 2)
              : (styled && box.border == null
                  ? null
                  : Border.all(color: borderColor)),
        ),
        padding: EdgeInsets.symmetric(horizontal: 10, vertical: isArea ? 6 : 0),
        alignment: isArea
            ? (fieldDirection == TextDirection.rtl
                ? Alignment.topRight
                : Alignment.topLeft)
            : (fieldDirection == TextDirection.rtl
                ? Alignment.centerRight
                : Alignment.centerLeft),
        child: TextField(
          controller: _controller,
          focusNode: _focus,
          enabled: !box.disabled,
          obscureText: obscure,
          textDirection: fieldDirection,
          textAlign: inputAlign,
          maxLines: isArea ? math.max(2, (box.h / 21).floor()) : 1,
          minLines: isArea ? 1 : 1,
          style: TextStyle(
              color: fg,
              fontSize: 13.5,
              fontFamily: resolveFontFamily(box.fontFamily),
              fontFamilyFallback: fontFamilyFallback),
          cursorColor: kAccent,
          keyboardType: switch (box.inputType) {
            'email' => TextInputType.emailAddress,
            'number' => TextInputType.number,
            'tel' => TextInputType.phone,
            'url' => TextInputType.url,
            _ => TextInputType.text,
          },
          textInputAction:
              isArea ? TextInputAction.newline : TextInputAction.go,
          onChanged: widget.onChanged,
          onSubmitted: (_) => widget.onSubmit(),
          decoration: InputDecoration(
            isDense: true,
            border: InputBorder.none,
            contentPadding: EdgeInsets.symmetric(vertical: isArea ? 4 : 9),
            hintText: box.placeholder.isNotEmpty
                ? box.placeholder
                : (box.inputType == 'search' ? 'Search' : ''),
            hintStyle: TextStyle(
              color: box.placeholder == 'Enter your email'
                  ? const Color(0xFF58635B)
                  : fg.withValues(alpha: 0.45),
              fontSize: 13,
              fontFamilyFallback: fontFamilyFallback,
            ),
          ),
        ),
      ),
    );
    return a11y.inSemanticsTree ? result : ExcludeSemantics(child: result);
  }
}

class _PageButton extends StatefulWidget {
  final SceneBox box;
  final VoidCallback onTap;

  const _PageButton({required this.box, required this.onTap});

  @override
  State<_PageButton> createState() => _PageButtonState();
}

class _PageButtonState extends State<_PageButton> {
  final FocusNode _focus = FocusNode();
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocusChanged);
  }

  void _onFocusChanged() {
    if (_focused == _focus.hasFocus || !mounted) return;
    setState(() => _focused = _focus.hasFocus);
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocusChanged);
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final box = widget.box;
    final primary = box.buttonType == 'submit' || box.buttonType.isEmpty;
    final defaultBg = primary ? kAccent : const Color(0xFF2B3442);
    final defaultFg = primary ? Colors.black : Colors.white;
    final styled = box.bg != null || box.border != null || box.radius > 0;
    final bg = styled
        ? (box.bg != null
            ? parseHexColor(box.bg, fallback: defaultBg)
            : const Color(0x00000000))
        : defaultBg;
    final fg = box.color != null
        ? parseHexColor(box.color, fallback: defaultFg)
        : (styled ? Colors.black : defaultFg);
    final btnRadius = boxBorderRadius(box, fallback: 8.0);
    final a11y = a11yNodeForBox(box);
    final label = a11y.label.trim().isNotEmpty
        ? a11y.label.trim()
        : ((box.text ?? '').trim().isNotEmpty
            ? box.text!.trim()
            : 'Submit');
    final labelDirection = resolveBoxDirection(box, label);
    final labelAlign = resolveTextAlign(box.align, labelDirection);
    final borderSide = _focused
        ? const BorderSide(color: kAccent, width: 2)
        : (box.border != null
            ? BorderSide(
                color: parseHexColor(box.border,
                    fallback: const Color(0x33FFFFFF)),
                width: 1,
              )
            : BorderSide.none);
    final result = Semantics(
      button: true,
      enabled: !box.disabled,
      label: label,
      hint: a11y.hint,
      liveRegion: a11y.liveRegion ? true : null,
      textDirection: labelDirection,
      child: Opacity(
        opacity: box.disabled ? 0.45 : 1.0,
        child: Material(
          color: bg,
          shape: RoundedRectangleBorder(
            borderRadius: btnRadius,
            side: borderSide,
          ),
          child: InkWell(
            focusNode: _focus,
            canRequestFocus: !box.disabled,
            borderRadius: btnRadius,
            onTap: box.disabled
                ? null
                : () {
                    _focus.requestFocus();
                    widget.onTap();
                  },
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(
                  box.text ?? 'Submit',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textDirection: labelDirection,
                  textAlign: labelAlign,
                  style: TextStyle(
                    color: fg,
                    fontSize: 13.5,
                    fontWeight: box.bold ? FontWeight.w700 : FontWeight.w600,
                    fontFamily: resolveFontFamily(box.fontFamily),
                    fontFamilyFallback: fontFamilyFallback,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    return a11y.inSemanticsTree ? result : ExcludeSemantics(child: result);
  }
}

class _PageSelect extends StatefulWidget {
  final SceneBox box;
  final ValueChanged<String> onChanged;

  const _PageSelect({required this.box, required this.onChanged});

  @override
  State<_PageSelect> createState() => _PageSelectState();
}

class _PageSelectState extends State<_PageSelect> {
  final FocusNode _focus = FocusNode();
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocusChanged);
  }

  void _onFocusChanged() {
    if (_focused == _focus.hasFocus || !mounted) return;
    setState(() => _focused = _focus.hasFocus);
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocusChanged);
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final box = widget.box;
    final values = box.options.map((o) => o.value).toList(growable: false);
    final current = values.contains(box.value)
        ? box.value
        : (values.isNotEmpty ? values.first : '');
    var currentLabel = current;
    for (final o in box.options) {
      if (o.value == current) {
        currentLabel = o.label;
        break;
      }
    }
    final a11y = a11yNodeForBox(box);
    final label = a11y.label.trim().isNotEmpty
        ? a11y.label.trim()
        : 'Select option';
    final boxDirection = resolveBoxDirection(
        box, currentLabel.isNotEmpty ? currentLabel : label);
    final result = Semantics(
      label: label,
      hint: a11y.hint,
      value: currentLabel.isEmpty ? null : currentLabel,
      textDirection: boxDirection,
      enabled: !box.disabled,
      liveRegion: a11y.liveRegion ? true : null,
      child: Opacity(
        opacity: box.disabled ? 0.45 : 1.0,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: const Color(0xFF141A22),
            borderRadius: BorderRadius.circular(8),
            border: _focused
                ? Border.all(color: kAccent, width: 2)
                : Border.all(color: const Color(0x33FFFFFF)),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              focusNode: _focus,
              value: current.isEmpty ? null : current,
              isExpanded: true,
              dropdownColor: const Color(0xFF1B2230),
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 13.5,
                  fontFamily: resolveFontFamily(box.fontFamily),
                  fontFamilyFallback: fontFamilyFallback),
              icon: const Icon(Icons.expand_more_rounded,
                  color: Colors.white54, size: 20),
              items: [
                for (final o in box.options)
                  DropdownMenuItem<String>(
                    value: o.value,
                    child: Text(
                      o.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textDirection: resolveBoxDirection(box, o.label),
                      textAlign: resolveTextAlign(box.align, boxDirection),
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: 13.5,
                          fontFamily: resolveFontFamily(box.fontFamily),
                          fontFamilyFallback: fontFamilyFallback),
                    ),
                  ),
              ],
              onChanged: box.disabled
                  ? null
                  : (v) {
                      if (v != null) widget.onChanged(v);
                    },
            ),
          ),
        ),
      ),
    );
    return a11y.inSemanticsTree ? result : ExcludeSemantics(child: result);
  }
}

/// Shown for an in-page `<video>` before the user starts playback. Tapping
/// opens the source through the shared Rust/FFmpeg player (local demo file or
/// remote HTTP(S) URL resolved against the page base URL).
class _VideoPlaceholder extends StatelessWidget {
  final String label;
  final bool ready;
  final VoidCallback onTap;

  const _VideoPlaceholder(
      {required this.label, required this.ready, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final semanticsLabel =
        label.trim().isEmpty ? 'Play video' : 'Play video $label';
    return Semantics(
      button: true,
      enabled: ready,
      label: semanticsLabel,
      hint: ready ? 'Opens the built-in video player' : 'Video source not ready',
      textDirection: detectTextDirection(semanticsLabel),
      child: GestureDetector(
        key: ValueKey('video-placeholder-$label'),
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            color: const Color(0xFF05070A),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0x22FFFFFF)),
          ),
          alignment: Alignment.center,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: const BoxDecoration(
                  color: Color(0xAA1F2937),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  ready ? Icons.play_arrow_rounded : Icons.smart_display_outlined,
                  color: Colors.white,
                  size: 28,
                ),
              ),
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style:
                      const TextStyle(color: Color(0xFF7D8A9C), fontSize: 10.5),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PlayerErrorBox extends StatelessWidget {
  final String message;

  const _PlayerErrorBox({required this.message});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF05070A),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0x33FF453A)),
      ),
      padding: const EdgeInsets.all(12),
      child: Center(
        child: Text(
          'Media backend error\n$message',
          textAlign: TextAlign.center,
          style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 11),
        ),
      ),
    );
  }
}

bool hasBoxTf(SceneBox b) {
  final tf = b.tf;
  if (tf == null || tf.length < 4) return false;
  return (tf[0] - 1.0).abs() > 1e-4 ||
      tf[1].abs() > 1e-4 ||
      tf[2].abs() > 1e-4 ||
      (tf[3] - 1.0).abs() > 1e-4;
}

Matrix4 boxTfMatrix(SceneBox b) {
  final tf = b.tf;
  final m = Matrix4.identity();
  if (tf == null || tf.length < 4) return m;
  m.setEntry(0, 0, tf[0]);
  m.setEntry(1, 0, tf[1]);
  m.setEntry(0, 1, tf[2]);
  m.setEntry(1, 1, tf[3]);
  return m;
}

bool hasBoxTfValue(List<double>? tf) {
  if (tf == null || tf.length < 4) return false;
  return (tf[0] - 1.0).abs() > 1e-4 ||
      tf[1].abs() > 1e-4 ||
      tf[2].abs() > 1e-4 ||
      (tf[3] - 1.0).abs() > 1e-4;
}

class _AnimState {
  final double? opacity;
  final double dx;
  final double dy;
  final List<double>? tf;
  final String? bg;
  final String? color;

  const _AnimState({
    this.opacity,
    this.dx = 0.0,
    this.dy = 0.0,
    this.tf,
    this.bg,
    this.color,
  });
}

double _cubicCoord(double t, double p1, double p2) {
  final u = 1.0 - t;
  return 3.0 * u * u * t * p1 + 3.0 * u * t * t * p2 + t * t * t;
}

double _cubicBezierY(double x, double x1, double y1, double x2, double y2) {
  if (x <= 0) return 0;
  if (x >= 1) return 1;
  var lo = 0.0, hi = 1.0, t = x;
  for (var i = 0; i < 24; i++) {
    t = (lo + hi) / 2;
    final cx = _cubicCoord(t, x1, x2);
    if (cx < x) {
      lo = t;
    } else {
      hi = t;
    }
  }
  return _cubicCoord(t, y1, y2).clamp(0.0, 1.0);
}

double _applyTimingFunction(String raw, double x) {
  final t = raw.trim().toLowerCase();
  if (t.isEmpty || t == 'linear' || t.startsWith('linear(')) return x;
  if (t == 'ease') return _cubicBezierY(x, 0.25, 0.1, 0.25, 1.0);
  if (t == 'ease-in') return _cubicBezierY(x, 0.42, 0.0, 1.0, 1.0);
  if (t == 'ease-out') return _cubicBezierY(x, 0.0, 0.0, 0.58, 1.0);
  if (t == 'ease-in-out') return _cubicBezierY(x, 0.42, 0.0, 0.58, 1.0);
  if (t == 'step-start') return x <= 0 ? 0.0 : 1.0;
  if (t == 'step-end') return x >= 1 ? 1.0 : 0.0;
  final bez = RegExp(r'cubic-bezier\(([^)]+)\)').firstMatch(t);
  if (bez != null) {
    final nums = bez
        .group(1)!
        .split(',')
        .map((v) => double.tryParse(v.trim()) ?? 0.0)
        .toList();
    if (nums.length >= 4) {
      return _cubicBezierY(x, nums[0], nums[1], nums[2], nums[3]);
    }
  }
  final steps = RegExp(r'steps\(([^)]+)\)').firstMatch(t);
  if (steps != null) {
    final parts = steps.group(1)!.split(',');
    final n = int.tryParse(parts.first.trim()) ?? 1;
    if (n > 0) {
      final jump = parts.length > 1 ? parts[1].trim().toLowerCase() : 'end';
      if (jump.startsWith('start') || jump.startsWith('jump-start')) {
        return ((x * n).floor() + 1).clamp(0, n) / n;
      }
      return (x * n).floor().clamp(0, n) / n;
    }
  }
  return x;
}

_AnimState? _evalBoxAnimation(SceneBox b, double timeMs) {
  final anim = b.animation;
  if (anim == null) return null;
  final framesRaw = anim['frames'];
  if (framesRaw is! List || framesRaw.isEmpty) return null;
  final duration = (anim['duration'] as num?)?.toDouble() ?? 0.0;
  if (duration <= 0) return null;
  final delay = (anim['delay'] as num?)?.toDouble() ?? 0.0;
  final iterations = (anim['iterations'] as num?)?.toDouble() ?? 1.0;
  final direction = (anim['direction'] as String?) ?? 'normal';
  final timing = (anim['timing'] as String?) ?? 'ease';
  var rawT = (timeMs - delay) / duration;
  if (rawT < 0) rawT = 0;
  if (iterations > 0 && rawT >= iterations) {
    rawT = iterations - 1e-6;
  }
  final cycle = rawT.floorToDouble();
  var local = rawT - cycle;
  if (local < 0) local = 0;
  if (local > 1) local = 1;
  var reversed = direction == 'reverse' ||
      (direction == 'alternate' && cycle % 2 == 1) ||
      (direction == 'alternate-reverse' && cycle % 2 == 0);
  if (reversed) local = 1.0 - local;
  final eased = _applyTimingFunction(timing, local);
  final t = eased.clamp(0.0, 1.0);
  final frames = framesRaw
      .whereType<Map>()
      .map((m) => Map<String, dynamic>.from(m))
      .toList(growable: false);
  if (frames.isEmpty) return null;
  var idx = 0;
  while (idx < frames.length - 1 &&
      ((frames[idx + 1]['at'] as num?)?.toDouble() ?? 1.0) <= t) {
    idx++;
  }
  final f0 = frames[idx];
  final f1 = idx + 1 < frames.length ? frames[idx + 1] : f0;
  final at0 = (f0['at'] as num?)?.toDouble() ?? 0.0;
  final at1 = (f1['at'] as num?)?.toDouble() ?? 1.0;
  final frac =
      at1 > at0 + 1e-6 ? ((t - at0) / (at1 - at0)).clamp(0.0, 1.0) : 0.0;

  double? numVal(String key) {
    final a = (f0[key] as num?)?.toDouble();
    final c = (f1[key] as num?)?.toDouble();
    if (a != null && c != null) return a + (c - a) * frac;
    return c ?? a;
  }

  List<double>? tfVal() {
    final a = f0['tf'];
    final c = f1['tf'];
    if (a is List && c is List && a.length >= 4 && c.length >= 4) {
      return [
        for (var i = 0; i < 4; i++)
          ((a[i] as num).toDouble()) +
              ((c[i] as num).toDouble() - (a[i] as num).toDouble()) * frac,
      ];
    }
    if (a is List && a.length >= 4) {
      return [for (var i = 0; i < 4; i++) (a[i] as num).toDouble()];
    }
    if (c is List && c.length >= 4) {
      return [for (var i = 0; i < 4; i++) (c[i] as num).toDouble()];
    }
    return null;
  }

  String? colorVal(String key) {
    final a = f0[key] as String?;
    final c = f1[key] as String?;
    if (a != null && c != null) return frac < 0.5 ? a : c;
    return c ?? a;
  }

  return _AnimState(
    opacity: numVal('opacity'),
    dx: numVal('tx') ?? 0.0,
    dy: numVal('ty') ?? 0.0,
    tf: tfVal(),
    bg: colorVal('bg'),
    color: colorVal('color'),
  );
}

List<double> _mulColorMatrix(List<double> a, List<double> b) {
  final out = List<double>.filled(20, 0.0);
  for (var row = 0; row < 4; row++) {
    for (var col = 0; col < 5; col++) {
      var v = 0.0;
      for (var k = 0; k < 4; k++) {
        v += a[row * 5 + k] * b[k * 5 + col];
      }
      if (col == 4) v += a[row * 5 + 4];
      out[row * 5 + col] = v;
    }
  }
  return out;
}

double _filterAmount(String raw) {
  final t = raw.trim();
  if (t.endsWith('%')) {
    return (double.tryParse(t.substring(0, t.length - 1)) ?? 100.0) / 100.0;
  }
  return double.tryParse(t) ?? 1.0;
}

Paint? _buildFilterPaint(String filter) {
  final identity = <double>[
    1,
    0,
    0,
    0,
    0,
    0,
    1,
    0,
    0,
    0,
    0,
    0,
    1,
    0,
    0,
    0,
    0,
    0,
    1,
    0,
  ];
  var matrix = List<double>.from(identity);
  var changed = false;
  var colorChanged = false;
  ui.ImageFilter? imageFilter;
  final re = RegExp(r'([a-zA-Z-]+)\(([^)]*)\)');
  for (final m in re.allMatches(filter)) {
    final name = m.group(1)!.toLowerCase();
    final argRaw = m.group(2)!.trim();
    final arg = argRaw.split(RegExp(r'\s+')).first;
    final amount = _filterAmount(arg);
    if (name == 'blur') {
      final sigma = double.tryParse(arg.replaceAll('px', '')) ?? 0.0;
      if (sigma > 0) {
        imageFilter = ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma);
        changed = true;
      }
      continue;
    }
    List<double>? effect;
    if (name == 'grayscale' || name == 'saturate') {
      final a = worldClamp(amount, 0.0, 1.0);
      final lr = 0.2126, lg = 0.7152, lb = 0.0722;
      if (name == 'grayscale') {
        final inv = 1.0 - a;
        final r = lr + inv * (1.0 - lr);
        final g = lg - inv * lg;
        final b = lb - inv * lb;
        effect = [
          r,
          g,
          b,
          0,
          0,
          r,
          g,
          b,
          0,
          0,
          r,
          g,
          b,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
        ];
      } else {
        final s = amount;
        effect = [
          lr + (1 - lr) * s,
          lg - lg * s,
          lb - lb * s,
          0,
          0,
          lr - lr * s,
          lg + (1 - lg) * s,
          lb - lb * s,
          0,
          0,
          lr - lr * s,
          lg - lg * s,
          lb + (1 - lb) * s,
          0,
          0,
          0,
          0,
          0,
          1,
          0,
        ];
      }
    } else if (name == 'brightness') {
      effect = [
        amount,
        0,
        0,
        0,
        0,
        0,
        amount,
        0,
        0,
        0,
        0,
        0,
        amount,
        0,
        0,
        0,
        0,
        0,
        1,
        0,
      ];
    } else if (name == 'contrast') {
      final c = amount;
      final t = 127.5 * (1.0 - c);
      effect = [
        c,
        0,
        0,
        0,
        t,
        0,
        c,
        0,
        0,
        t,
        0,
        0,
        c,
        0,
        t,
        0,
        0,
        0,
        1,
        0,
      ];
    } else if (name == 'invert') {
      final a = worldClamp(amount, 0.0, 1.0);
      final c = 1.0 - 2.0 * a;
      final t = 255.0 * a;
      effect = [
        c,
        0,
        0,
        0,
        t,
        0,
        c,
        0,
        0,
        t,
        0,
        0,
        c,
        0,
        t,
        0,
        0,
        0,
        1,
        0,
      ];
    } else if (name == 'opacity') {
      final a = worldClamp(amount, 0.0, 1.0);
      effect = [
        1,
        0,
        0,
        0,
        0,
        0,
        1,
        0,
        0,
        0,
        0,
        0,
        1,
        0,
        0,
        0,
        0,
        0,
        a,
        0,
      ];
    } else if (name == 'sepia') {
      final a = worldClamp(amount, 0.0, 1.0);
      effect = [
        0.393 + 0.607 * (1 - a),
        0.769 - 0.769 * (1 - a),
        0.189 - 0.189 * (1 - a),
        0,
        0,
        0.349 - 0.349 * (1 - a),
        0.686 + 0.314 * (1 - a),
        0.168 - 0.168 * (1 - a),
        0,
        0,
        0.272 - 0.272 * (1 - a),
        0.534 - 0.534 * (1 - a),
        0.131 + 0.869 * (1 - a),
        0,
        0,
        0,
        0,
        0,
        1,
        0,
      ];
    }
    if (effect != null) {
      matrix = _mulColorMatrix(effect, matrix);
      changed = true;
      colorChanged = true;
    }
  }
  if (!changed) return null;
  final paint = Paint();
  if (colorChanged) {
    paint.colorFilter = ColorFilter.matrix(matrix);
  }
  if (imageFilter != null) paint.imageFilter = imageFilter;
  return paint;
}

double worldClamp(double v, double lo, double hi) =>
    v < lo ? lo : (v > hi ? hi : v);

// ---------------------------------------------------------------------------
// CSS mask-image gradient parsing + drawing
// ---------------------------------------------------------------------------

List<String> _splitTopLevelCommas(String value) {
  final out = <String>[];
  final cur = StringBuffer();
  var depth = 0;
  for (final ch in value.split('')) {
    if (ch == '(') {
      depth++;
      cur.write(ch);
    } else if (ch == ')') {
      depth--;
      cur.write(ch);
    } else if (ch == ',' && depth <= 0) {
      final t = cur.toString().trim();
      if (t.isNotEmpty) out.add(t);
      cur.clear();
    } else {
      cur.write(ch);
    }
  }
  final t = cur.toString().trim();
  if (t.isNotEmpty) out.add(t);
  return out;
}

Color? _parseCssColorValue(String? raw) {
  if (raw == null) return null;
  final t = raw.trim().toLowerCase();
  if (t.isEmpty || t == 'none') return null;
  const named = <String, int>{
    'transparent': 0x00000000,
    'black': 0xFF000000,
    'white': 0xFFFFFFFF,
    'red': 0xFFFF0000,
    'green': 0xFF008000,
    'blue': 0xFF0000FF,
    'gray': 0xFF808080,
    'grey': 0xFF808080,
    'orange': 0xFFFFA500,
    'yellow': 0xFFFFFF00,
    'purple': 0xFF800080,
    'cyan': 0xFF00FFFF,
    'aqua': 0xFF00FFFF,
    'lime': 0xFF00FF00,
    'magenta': 0xFFFF00FF,
    'fuchsia': 0xFFFF00FF,
    'navy': 0xFF000080,
    'teal': 0xFF008080,
    'silver': 0xFFC0C0C0,
    'maroon': 0xFF800000,
    'olive': 0xFF808000,
  };
  if (named.containsKey(t)) return Color(named[t]!);
  if (t.startsWith('#')) {
    final h = t.substring(1);
    if (!RegExp(r'^[0-9a-f]+$').hasMatch(h)) return null;
    int hx(String s) => int.parse(s, radix: 16);
    if (h.length == 3) {
      return Color.fromARGB(255, hx(h[0]) * 17, hx(h[1]) * 17, hx(h[2]) * 17);
    }
    if (h.length == 4) {
      return Color.fromARGB(
          hx(h[3]) * 17, hx(h[0]) * 17, hx(h[1]) * 17, hx(h[2]) * 17);
    }
    if (h.length == 6) return Color(0xFF000000 | hx(h));
    if (h.length == 8) return Color(hx(h));
    return null;
  }
  final lp = t.indexOf('(');
  if (lp > 0 && t.endsWith(')')) {
    final prefix = t.substring(0, lp);
    final inner = t.substring(lp + 1, t.length - 1);
    if (prefix == 'rgb' || prefix == 'rgba') {
      final cleaned = inner.replaceAll(',', ' ').replaceAll('/', ' ');
      final parts =
          cleaned.split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
      if (parts.length < 3) return null;
      double comp(String s) {
        if (s.endsWith('%')) {
          return ((double.tryParse(s.substring(0, s.length - 1)) ?? 0) /
                  100.0) *
              255.0;
        }
        return double.tryParse(s) ?? 0.0;
      }

      int ch(double v) => v.round().clamp(0, 255);
      var alpha = 1.0;
      if (parts.length >= 4) {
        final a = parts[3];
        if (a.endsWith('%')) {
          alpha =
              (double.tryParse(a.substring(0, a.length - 1)) ?? 100) / 100.0;
        } else {
          alpha = double.tryParse(a) ?? 1.0;
        }
      }
      return Color.fromARGB(
        (alpha.clamp(0.0, 1.0) * 255).round(),
        ch(comp(parts[0])),
        ch(comp(parts[1])),
        ch(comp(parts[2])),
      );
    }
  }
  return null;
}

String _colorToCssHex(Color c) {
  int ch(double v) => (v * 255).round().clamp(0, 255);
  String h2(int v) => v.toRadixString(16).padLeft(2, '0');
  final a = ch(c.a);
  final r = ch(c.r);
  final g = ch(c.g);
  final b = ch(c.b);
  if (a >= 255) return '#${h2(r)}${h2(g)}${h2(b)}';
  return '#${h2(a)}${h2(r)}${h2(g)}${h2(b)}';
}

double? _parseCssAngleDeg(String raw) {
  final t = raw.trim().toLowerCase();
  if (t.endsWith('grad')) {
    final v = double.tryParse(t.substring(0, t.length - 4));
    return v == null ? null : v * 0.9;
  }
  if (t.endsWith('deg')) return double.tryParse(t.substring(0, t.length - 3));
  if (t.endsWith('turn')) {
    final v = double.tryParse(t.substring(0, t.length - 4));
    return v == null ? null : v * 360.0;
  }
  if (t.endsWith('rad')) {
    final v = double.tryParse(t.substring(0, t.length - 3));
    return v == null ? null : v * 180.0 / math.pi;
  }
  return null;
}

double _linearDirectionDeg(String raw) {
  final h = raw.trim().toLowerCase();
  if (h.startsWith('to ')) {
    final dirs = h.substring(3).trim().split(RegExp(r'\s+')).toSet();
    final right = dirs.contains('right');
    final left = dirs.contains('left');
    final bottom = dirs.contains('bottom');
    final top = dirs.contains('top');
    if (right && bottom) return 135.0;
    if (left && bottom) return 225.0;
    if (right && top) return 45.0;
    if (left && top) return 315.0;
    if (right) return 90.0;
    if (left) return 270.0;
    if (top) return 0.0;
    if (bottom) return 180.0;
    return 180.0;
  }
  return _parseCssAngleDeg(h) ?? 180.0;
}

class _MaskStop {
  final Color color;
  final double? position;
  const _MaskStop(this.color, this.position);
}

_MaskStop? _parseMaskStop(String part, double span) {
  final trimmed = part.trim();
  if (trimmed.isEmpty) return null;
  final m = RegExp(
    r'^(rgba?\([^)]*\)|hsla?\([^)]*\)|#[0-9a-fA-F]{3,8}|[a-zA-Z]+)',
  ).firstMatch(trimmed);
  if (m == null) return null;
  final colorToken = m.group(1)!;
  final color = _parseCssColorValue(colorToken);
  if (color == null) return null;
  final rest = trimmed.substring(m.end).trim();
  double? pos;
  if (rest.isNotEmpty) {
    final tok = rest.split(RegExp(r'\s+')).first;
    if (tok.endsWith('%')) {
      pos = (double.tryParse(tok.substring(0, tok.length - 1)) ?? 0.0) / 100.0;
    } else if (tok.endsWith('px')) {
      final px = double.tryParse(tok.substring(0, tok.length - 2)) ?? 0.0;
      if (span > 0) pos = px / span;
    }
  }
  return _MaskStop(color, pos);
}

Paint? _buildMaskPaint(String raw, Rect rect) {
  final v = raw.trim();
  if (v.isEmpty || v.toLowerCase() == 'none') return null;
  final lv = v.toLowerCase();
  final linearIdx = lv.indexOf('linear-gradient(');
  final radialIdx = lv.indexOf('radial-gradient(');
  late final bool radial;
  late final int start;
  if (linearIdx >= 0 && (radialIdx < 0 || linearIdx < radialIdx)) {
    radial = false;
    start = linearIdx;
  } else if (radialIdx >= 0) {
    radial = true;
    start = radialIdx;
  } else {
    return null;
  }
  final open = v.indexOf('(', start);
  if (open < 0) return null;
  var depth = 0;
  var close = -1;
  for (var i = open; i < v.length; i++) {
    final c = v.codeUnitAt(i);
    if (c == 40) {
      depth++;
    } else if (c == 41) {
      depth--;
      if (depth == 0) {
        close = i;
        break;
      }
    }
  }
  if (close < 0) return null;
  final inner = v.substring(open + 1, close);
  final parts = _splitTopLevelCommas(inner);
  if (parts.length < 2) return null;
  var firstStop = 0;
  var angleDeg = 180.0;
  var cx = 0.5;
  var cy = 0.5;
  if (!radial) {
    final head = parts[0].trim();
    final hl = head.toLowerCase();
    if (hl.startsWith('to ') || _parseCssAngleDeg(hl) != null) {
      angleDeg = _linearDirectionDeg(head);
      firstStop = 1;
    }
  } else {
    final head = parts[0].trim().toLowerCase();
    if (_parseMaskStop(parts[0], 1.0) == null) {
      firstStop = 1;
      final at = head.indexOf(' at ');
      final posText = at >= 0 ? head.substring(at + 4).trim() : '';
      if (posText.isNotEmpty) {
        final pts =
            posText.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
        double posVal(String s, double fallback) {
          if (s == 'left' || s == 'top') return 0.0;
          if (s == 'right' || s == 'bottom') return 1.0;
          if (s == 'center') return 0.5;
          if (s.endsWith('%')) {
            return (double.tryParse(s.substring(0, s.length - 1)) ?? 50) /
                100.0;
          }
          if (s.endsWith('px')) {
            return (double.tryParse(s.substring(0, s.length - 2)) ?? 0) /
                (rect.width > 0 ? rect.width : 1.0);
          }
          return fallback;
        }

        if (pts.isNotEmpty) cx = posVal(pts[0], 0.5).clamp(0.0, 1.0);
        if (pts.length > 1) cy = posVal(pts[1], 0.5).clamp(0.0, 1.0);
      }
    }
  }
  final span = math.max(rect.width, rect.height);
  final colors = <Color>[];
  final positions = <double?>[];
  for (var i = firstStop; i < parts.length; i++) {
    final stop = _parseMaskStop(parts[i], span);
    if (stop == null) continue;
    colors.add(stop.color);
    positions.add(stop.position);
  }
  if (colors.isEmpty) return null;
  if (colors.length == 1) {
    colors.add(colors.first.withValues(alpha: 0.0));
    positions.add(1.0);
  }
  final n = colors.length;
  final stops = List<double>.filled(n, double.nan);
  for (var i = 0; i < n; i++) {
    final p = positions[i];
    if (p != null) stops[i] = p.clamp(0.0, 1.0);
  }
  if (stops[0].isNaN) stops[0] = 0.0;
  if (stops[n - 1].isNaN) stops[n - 1] = 1.0;
  var prev = 0;
  for (var i = 1; i < n; i++) {
    if (!stops[i].isNaN) {
      final from = stops[prev];
      final to = stops[i];
      for (var k = prev + 1; k < i; k++) {
        stops[k] = from + (to - from) * ((k - prev) / (i - prev));
      }
      prev = i;
    }
  }
  for (var i = 1; i < n; i++) {
    if (stops[i] < stops[i - 1]) stops[i] = stops[i - 1];
  }
  late final Shader shader;
  if (radial) {
    final center =
        Offset(rect.left + rect.width * cx, rect.top + rect.height * cy);
    var radius = 0.0;
    for (final corner in [
      rect.topLeft,
      rect.topRight,
      rect.bottomLeft,
      rect.bottomRight,
    ]) {
      final d = (corner - center).distance;
      if (d > radius) radius = d;
    }
    if (radius <= 0) radius = math.max(rect.width, rect.height) / 2;
    shader = ui.Gradient.radial(center, radius, colors, stops);
  } else {
    final rad = angleDeg * math.pi / 180.0;
    final dx = math.sin(rad);
    final dy = -math.cos(rad);
    final center = rect.center;
    final half = (rect.width * dx.abs() + rect.height * dy.abs()) / 2.0;
    final begin = Offset(center.dx - dx * half, center.dy - dy * half);
    final end = Offset(center.dx + dx * half, center.dy + dy * half);
    shader = ui.Gradient.linear(begin, end, colors, stops);
  }
  return Paint()
    ..blendMode = BlendMode.dstIn
    ..shader = shader;
}

// ---------------------------------------------------------------------------
// CSS transition resolution
// ---------------------------------------------------------------------------

class _TransitionSpec {
  final List<String> properties;
  final double duration;
  final double delay;
  final String timing;
  const _TransitionSpec(
      this.properties, this.duration, this.delay, this.timing);
}

_TransitionSpec? _parseTransitionSpec(SceneBox b) {
  final raw = b.transition;
  if (raw == null) return null;
  final propsRaw = raw['properties'];
  final props = <String>[];
  if (propsRaw is List) {
    for (final p in propsRaw) {
      final s = '$p'.trim().toLowerCase();
      if (s.isNotEmpty) props.add(s);
    }
  }
  final duration = (raw['duration'] as num?)?.toDouble() ?? 0.0;
  final delay = (raw['delay'] as num?)?.toDouble() ?? 0.0;
  final timing = raw['timing'] is String ? raw['timing'] as String : 'ease';
  if (duration <= 0.0 || props.isEmpty) return null;
  return _TransitionSpec(props, duration, delay, timing);
}

String _transitionKey(SceneBox b) =>
    b.domId != 0 ? 'd${b.domId}:${b.kind}' : 'i${b.id}:${b.kind}';

List<double> _normalizeBoxTf(List<double>? tf) {
  if (tf != null && tf.length >= 4) {
    return [
      tf[0],
      tf[1],
      tf[2],
      tf[3],
      tf.length > 4 ? tf[4] : 0.0,
      tf.length > 5 ? tf[5] : 0.0,
    ];
  }
  return const [1.0, 0.0, 0.0, 1.0, 0.0, 0.0];
}

bool _tfDiffers(List<double> a, List<double> b) {
  for (var i = 0; i < 6; i++) {
    if ((a[i] - b[i]).abs() > 1e-4) return true;
  }
  return false;
}

class _TransitionTrack {
  final double startMs;
  final double duration;
  final double delay;
  final String timing;
  bool animOpacity = false;
  bool animTf = false;
  bool animPos = false;
  bool animBg = false;
  bool animColor = false;
  double? fromOpacity;
  double? fromX;
  double? fromY;
  List<double>? fromTf;
  String? fromBg;
  String? fromColor;

  _TransitionTrack({
    required this.startMs,
    required this.duration,
    required this.delay,
    required this.timing,
  });

  bool isComplete(double timeMs) => timeMs >= startMs + delay + duration;
}

SceneBox _resolveTransitionBox(SceneBox b, double timeMs, _TransitionTrack? t) {
  if (t == null) return b;
  final elapsed = timeMs - t.startMs - t.delay;
  if (elapsed >= t.duration) return b;
  double p;
  if (elapsed <= 0) {
    p = 0.0;
  } else {
    p = _applyTimingFunction(t.timing, elapsed / t.duration).clamp(0.0, 1.0);
  }
  double? x;
  double? y;
  double? opacity;
  List<double>? tf;
  String? bg;
  String? color;
  if (t.animOpacity && t.fromOpacity != null) {
    opacity = t.fromOpacity! + (b.opacity - t.fromOpacity!) * p;
  }
  if (t.animTf && t.fromTf != null) {
    final to = _normalizeBoxTf(b.tf);
    tf = [
      for (var i = 0; i < 6; i++) t.fromTf![i] + (to[i] - t.fromTf![i]) * p,
    ];
  }
  if (t.animPos && t.fromX != null && t.fromY != null) {
    x = t.fromX! + (b.x - t.fromX!) * p;
    y = t.fromY! + (b.y - t.fromY!) * p;
  }
  if (t.animBg) {
    final from = _parseCssColorValue(t.fromBg) ?? const Color(0x00000000);
    final to = _parseCssColorValue(b.bg) ?? const Color(0x00000000);
    bg = _colorToCssHex(Color.lerp(from, to, p)!);
  }
  if (t.animColor) {
    final from = _parseCssColorValue(t.fromColor) ?? const Color(0x00000000);
    final to = _parseCssColorValue(b.color) ?? const Color(0x00000000);
    color = _colorToCssHex(Color.lerp(from, to, p)!);
  }
  if (x == null &&
      y == null &&
      opacity == null &&
      tf == null &&
      bg == null &&
      color == null) {
    return b;
  }
  return b.copyWith(
    x: x,
    y: y,
    opacity: opacity,
    tf: tf,
    bg: bg,
    color: color,
  );
}

List<SceneBox> _resolveTransitionBoxes(
    List<SceneBox> boxes, double timeMs, Map<String, _TransitionTrack> tracks) {
  if (tracks.isEmpty) return boxes;
  return [
    for (final b in boxes)
      _resolveTransitionBox(b, timeMs, tracks[_transitionKey(b)]),
  ];
}

void _buildTransitions({
  required List<SceneBox> oldBoxes,
  required List<SceneBox> newBoxes,
  required double nowMs,
  required Map<String, _TransitionTrack> tracks,
}) {
  tracks.clear();
  final oldByKey = <String, SceneBox>{};
  for (final b in oldBoxes) {
    oldByKey[_transitionKey(b)] = b;
  }
  for (final nb in newBoxes) {
    final spec = _parseTransitionSpec(nb);
    if (spec == null) continue;
    final key = _transitionKey(nb);
    final ob = oldByKey[key];
    if (ob == null || ob.kind != nb.kind) continue;
    bool wants(String name) =>
        spec.properties.contains(name) || spec.properties.contains('all');
    final track = _TransitionTrack(
      startMs: nowMs,
      duration: spec.duration,
      delay: spec.delay,
      timing: spec.timing,
    );
    var any = false;
    if (wants('opacity') && (ob.opacity - nb.opacity).abs() > 1e-4) {
      track.animOpacity = true;
      track.fromOpacity = ob.opacity;
      any = true;
    }
    if (wants('transform')) {
      final oldTf = _normalizeBoxTf(ob.tf);
      final newTf = _normalizeBoxTf(nb.tf);
      if (_tfDiffers(oldTf, newTf)) {
        track.animTf = true;
        track.fromTf = oldTf;
        any = true;
      }
      if ((ob.x - nb.x).abs() > 1e-3 || (ob.y - nb.y).abs() > 1e-3) {
        track.animPos = true;
        track.fromX = ob.x;
        track.fromY = ob.y;
        any = true;
      }
    }
    if ((wants('background-color') || wants('background')) && ob.bg != nb.bg) {
      final from = _parseCssColorValue(ob.bg) ?? const Color(0x00000000);
      final to = _parseCssColorValue(nb.bg) ?? const Color(0x00000000);
      if (from != to) {
        track.animBg = true;
        track.fromBg = ob.bg ?? '#00000000';
        any = true;
      }
    }
    if (wants('color') && ob.color != nb.color) {
      final from = _parseCssColorValue(ob.color) ?? const Color(0x00000000);
      final to = _parseCssColorValue(nb.color) ?? const Color(0x00000000);
      if (from != to) {
        track.animColor = true;
        track.fromColor = ob.color ?? '#00000000';
        any = true;
      }
    }
    if (any) tracks[key] = track;
  }
}

void _applyClipPath(Canvas canvas, Rect rect, String raw) {
  final v = raw.trim();
  final lv = v.toLowerCase();
  final open = lv.indexOf('(');
  if (open < 0) return;
  final close = lv.lastIndexOf(')');
  final inner = v.substring(open + 1, close > open ? close : v.length).trim();
  if (lv.startsWith('inset')) {
    final parts =
        inner.split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    double val(String s, double base) {
      if (s.endsWith('%')) {
        return base *
            ((double.tryParse(s.substring(0, s.length - 1)) ?? 0) / 100.0);
      }
      return double.tryParse(s.replaceAll('px', '')) ?? 0.0;
    }

    double top = 0, right = 0, bottom = 0, left = 0;
    if (parts.length == 1) {
      top = bottom = left = right = val(parts[0], rect.width);
    } else if (parts.length == 2) {
      top = bottom = val(parts[0], rect.height);
      left = right = val(parts[1], rect.width);
    } else if (parts.length == 3) {
      top = val(parts[0], rect.height);
      left = right = val(parts[1], rect.width);
      bottom = val(parts[2], rect.height);
    } else if (parts.length >= 4) {
      top = val(parts[0], rect.height);
      right = val(parts[1], rect.width);
      bottom = val(parts[2], rect.height);
      left = val(parts[3], rect.width);
    }
    final clipped = Rect.fromLTRB(rect.left + left, rect.top + top,
        rect.right - right, rect.bottom - bottom);
    if (clipped.width > 0 && clipped.height > 0) canvas.clipRect(clipped);
    return;
  }
  if (lv.startsWith('circle') || lv.startsWith('ellipse')) {
    final atIdx = inner.toLowerCase().indexOf(' at ');
    final radiusPart = atIdx >= 0 ? inner.substring(0, atIdx).trim() : inner;
    final posPart = atIdx >= 0 ? inner.substring(atIdx + 4).trim() : '';
    final rTokens =
        radiusPart.split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    double radius;
    final rt = rTokens.isEmpty ? '' : rTokens.first;
    if (rt.endsWith('%')) {
      radius = math.min(rect.width, rect.height) *
          ((double.tryParse(rt.substring(0, rt.length - 1)) ?? 50) / 100.0);
    } else {
      radius = double.tryParse(rt.replaceAll('px', '')) ??
          math.min(rect.width, rect.height) / 2;
    }
    double cx = rect.center.dx, cy = rect.center.dy;
    if (posPart.isNotEmpty) {
      final pts =
          posPart.split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
      double pos(String s, double base) => s.endsWith('%')
          ? base *
              ((double.tryParse(s.substring(0, s.length - 1)) ?? 50) / 100.0)
          : (double.tryParse(s.replaceAll('px', '')) ?? base / 2);
      if (pts.isNotEmpty) cx = rect.left + pos(pts[0], rect.width);
      if (pts.length > 1) cy = rect.top + pos(pts[1], rect.height);
    }
    if (radius > 0) {
      canvas.clipPath(Path()
        ..addOval(Rect.fromCircle(center: Offset(cx, cy), radius: radius)));
    }
    return;
  }
  if (lv.startsWith('polygon')) {
    final path = Path();
    final points = inner.split(',').where((p) => p.trim().isNotEmpty).toList();
    for (var i = 0; i < points.length; i++) {
      final parts = points[i].trim().split(RegExp(r'\s+'));
      if (parts.length < 2) continue;
      double coord(String s, double base) => s.endsWith('%')
          ? base *
              ((double.tryParse(s.substring(0, s.length - 1)) ?? 0) / 100.0)
          : (double.tryParse(s.replaceAll('px', '')) ?? 0);
      final x = rect.left + coord(parts[0], rect.width);
      final y = rect.top + coord(parts[1], rect.height);
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    path.close();
    canvas.clipPath(path);
  }
}

class ScenePainter extends CustomPainter {
  final EngineScene scene;
  final List<SceneBox>? boxes;
  final bool paintBackground;
  final Map<int, double>? yShifts;
  final Map<int, SceneBoxPaintTransform>? transforms;
  final SceneScrollState? scrollState;
  final double timeMs;
  final Map<String, ui.Image> bgImages;
  final String baseUrl;
  final double originX;
  final double originY;
  final bool clipToBounds;
  final int assetEpoch;
  final SceneLayerRole? layerRole;
  final bool _timeMatters;

  ScenePainter(this.scene,
      {this.boxes,
      this.paintBackground = true,
      this.yShifts,
      this.transforms,
      this.scrollState,
      this.timeMs = 0.0,
      this.bgImages = const {},
      this.baseUrl = '',
      this.originX = 0.0,
      this.originY = 0.0,
      this.clipToBounds = false,
      this.assetEpoch = 0,
      this.layerRole})
      : _timeMatters = (boxes ?? scene.boxes).any((b) => b.animation != null);

  @override
  void paint(Canvas canvas, Size size) {
    compositorMetrics.paintCalls++;
    compositorMetrics.paintBoxes += (boxes ?? scene.boxes).length;
    if (paintBackground) {
      canvas.drawRect(
        Offset.zero & size,
        Paint()
          ..color = parseHexColor(scene.background,
              fallback: const Color(0xFF0D1117)),
      );
    }

    final clipped = clipToBounds;
    final shifted = originX != 0.0 || originY != 0.0;
    final saved = clipped || shifted;
    if (saved) {
      canvas.save();
      if (clipped) {
        canvas.clipRect(Rect.fromLTWH(0, 0, size.width, size.height));
      }
      if (shifted) {
        canvas.translate(-originX, -originY);
      }
    }

    final effectiveTransforms = transforms ??
        scrollTransformsForScene(
          scene,
          scrollState ?? SceneScrollState.fromScene(scene),
        );
    for (final b in boxes ?? scene.boxes) {
      final rect = Rect.fromLTWH(b.x, b.y, b.w, b.h);
      final anim = _evalBoxAnimation(b, timeMs);
      final op = (anim?.opacity ?? b.opacity).clamp(0.0, 1.0);
      Color fade(Color c) => op >= 0.999 ? c : c.withValues(alpha: c.a * op);
      final effBg = anim?.bg ?? b.bg;
      final effColor = anim?.color ?? b.color;
      final animTf = anim?.tf;
      final tfList = animTf ?? b.tf;
      final hasTf = hasBoxTfValue(tfList);
      final paintTransform = effectiveTransforms[b.id];
      final metaClip = sceneClipForBox(
        b,
        dx: paintTransform?.clipTranslateX ?? 0.0,
        dy: paintTransform?.clipTranslateY ?? 0.0,
      );
      if (metaClip != null && metaClip.isEmpty) continue;
      final yShift = yShifts?[b.id] ?? 0.0;
      final dxShift =
          (paintTransform?.translateX ?? 0.0) + (anim?.dx ?? 0.0);
      final dyShift = (paintTransform?.translateY ?? 0.0) +
          yShift +
          (anim?.dy ?? 0.0);
      final filterPaint =
          b.filter != null ? _buildFilterPaint(b.filter!) : null;
      final hasClip = b.clipPath != null &&
          b.clipPath!.trim().isNotEmpty &&
          b.clipPath!.trim().toLowerCase() != 'none';
      final hasMaskRaw = b.maskImage != null &&
          b.maskImage!.trim().isNotEmpty &&
          b.maskImage!.trim().toLowerCase() != 'none';
      final maskPaint = hasMaskRaw ? _buildMaskPaint(b.maskImage!, rect) : null;
      final hasMask = maskPaint != null;
      final mixBlend = parseCssBlendMode(b.blendMode);
      final hasMixBlend = mixBlend != null && mixBlend != BlendMode.srcOver;
      final bgBlendRaw = parseCssBlendMode(b.bgBlendMode);
      final bgBlend = (bgBlendRaw != null && bgBlendRaw != BlendMode.srcOver)
          ? bgBlendRaw
          : null;
      final needsSave = hasTf ||
          dxShift.abs() > 0.001 ||
          dyShift.abs() > 0.001 ||
          filterPaint != null ||
          hasClip ||
          hasMask ||
          hasMixBlend ||
          metaClip != null;
      var layerSaved = false;
      var maskLayerSaved = false;
      var blendLayerSaved = false;
      if (needsSave) {
        canvas.save();
        if (metaClip != null) {
          if (metaClip.hasRoundedCorners) {
            canvas.clipRRect(sceneClipRRect(metaClip));
          } else {
            canvas.clipRect(sceneRectToRect(metaClip.rect));
          }
        }
        if (dxShift.abs() > 0.001 || dyShift.abs() > 0.001) {
          canvas.translate(dxShift, dyShift);
        }
        if (hasMixBlend) {
          canvas.saveLayer(rect.inflate(48), Paint()..blendMode = mixBlend);
          blendLayerSaved = true;
        }
        if (filterPaint != null) {
          canvas.saveLayer(rect.inflate(48), filterPaint);
          layerSaved = true;
        }
        if (hasMask) {
          canvas.saveLayer(rect, Paint());
          maskLayerSaved = true;
        }
        if (hasClip) {
          _applyClipPath(canvas, rect, b.clipPath!);
        }
        if (hasTf) {
          final tf = tfList!;
          final cx = b.x + b.w / 2;
          final cy = b.y + b.h / 2;
          canvas.translate(cx, cy);
          canvas.transform(Float64List.fromList([
            tf[0],
            tf[1],
            0,
            0,
            tf[2],
            tf[3],
            0,
            0,
            0,
            0,
            1,
            0,
            0,
            0,
            0,
            1,
          ]));
          canvas.translate(-cx, -cy);
        }
      }
      switch (b.kind) {
        case 'block':
          final rr = boxRRect(b, rect);
          if (b.shadow) {
            canvas.drawShadow(
              Path()..addRRect(rr),
              const Color(0xAA000000),
              8.0,
              false,
            );
          }
          if (b.gradient != null && b.gradient!.length >= 2) {
            final from = fade(parseHexColor(b.gradient![0],
                fallback: const Color(0xFF1B2430)));
            final to = fade(parseHexColor(b.gradient![1], fallback: from));
            final shader = LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [from, to],
            ).createShader(rect);
            final p = Paint()..shader = shader;
            if (bgBlend != null) p.blendMode = bgBlend;
            canvas.drawRRect(rr, p);
          } else if (effBg != null) {
            final p = Paint()..color = fade(parseHexColor(effBg));
            if (bgBlend != null) p.blendMode = bgBlend;
            canvas.drawRRect(rr, p);
          }
          _drawBackgroundImage(canvas, b, rect, rr, fade, op, bgBlend);
          if (b.border != null) {
            final bw = math.max(1.0, b.borderWidth);
            canvas.drawRRect(
              rr.deflate(bw / 2),
              Paint()
                ..style = PaintingStyle.stroke
                ..strokeWidth = bw
                ..color = fade(
                    parseHexColor(b.border, fallback: const Color(0xFF2B3442))),
            );
          } else if (effBg != null) {
            canvas.drawRRect(
              rr.deflate(0.5),
              Paint()
                ..style = PaintingStyle.stroke
                ..strokeWidth = 1
                ..color = fade(const Color(0x22FFFFFF)),
            );
          }
          break;
        case 'text':
          final textRr = b.radiusCorners != null
              ? boxRRect(b, rect)
              : RRect.fromRectAndRadius(rect, const Radius.circular(10));
          if (effBg != null) {
            final p = Paint()..color = fade(parseHexColor(effBg));
            if (bgBlend != null) p.blendMode = bgBlend;
            canvas.drawRRect(textRr, p);
          }
          _drawBackgroundImage(canvas, b, rect, textRr, fade, op, bgBlend);
          final text = b.text ?? '';
          final direction = resolveBoxDirection(b, text);
          final paintText = applyUnicodeBidi(text, b.unicodeBidi, b.direction);
          final align = resolveTextAlign(b.align, direction);
          final ws = b.whiteSpace;
          final noWrap = b.nowrap || ws == 'nowrap' || ws == 'pre';
          final maxLines = b.maxLines ?? (noWrap ? 1 : null);
          final useEllipsis = b.ellipsis || b.maxLines != null;
          final paintMaxLines = useEllipsis ? (maxLines ?? 1) : maxLines;
          final tp = TextPainter(
            text: TextSpan(
              text: paintText,
              style: TextStyle(
                color: fade(
                    parseHexColor(effColor, fallback: const Color(0xFF1F2328))),
                fontSize: b.fontSize,
                fontWeight: b.bold ? FontWeight.w700 : FontWeight.w400,
                fontStyle: b.italic ? FontStyle.italic : FontStyle.normal,
                fontFamily: resolveFontFamily(b.fontFamily),
                fontFamilyFallback: fontFamilyFallback,
                letterSpacing: b.letterSpacing,
                wordSpacing: b.wordSpacing,
                decoration: b.underline || b.strike
                    ? TextDecoration.combine([
                        if (b.underline) TextDecoration.underline,
                        if (b.strike) TextDecoration.lineThrough,
                      ])
                    : TextDecoration.none,
                height: 1.30,
              ),
            ),
            textDirection: direction,
            textAlign: align,
            maxLines: paintMaxLines,
            ellipsis: useEllipsis ? '…' : null,
          );
          final layoutWidth = ws == 'pre' && !useEllipsis
              ? double.infinity
              : math.max(10.0, b.w - 4.0);
          tp.layout(maxWidth: layoutWidth);
          if (!useEllipsis && noWrap) {
            canvas.save();
            canvas.clipRect(rect);
            tp.paint(canvas, Offset(b.x, b.y));
            canvas.restore();
          } else {
            tp.paint(canvas, Offset(b.x, b.y));
          }
          break;
        case 'svg':
          _paintSvgBox(canvas, b, fade);
          break;
        case 'video':
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect, const Radius.circular(14)),
            Paint()..color = fade(const Color(0xFF05070A)),
          );
          break;
        case 'image':
          canvas.drawRRect(
            RRect.fromRectAndRadius(rect, const Radius.circular(10)),
            Paint()..color = fade(const Color(0xFF151B23)),
          );
          break;
        case 'canvas':
          _paintCanvasBox(canvas, b, fade);
          break;
        default:
          break;
      }
      if (maskLayerSaved) {
        canvas.drawRect(rect, maskPaint!);
        canvas.restore();
      }
      if (layerSaved) canvas.restore();
      if (blendLayerSaved) canvas.restore();
      if (needsSave) canvas.restore();
    }
    if (saved) canvas.restore();
  }

  void _drawBackgroundImage(
    Canvas canvas,
    SceneBox b,
    Rect rect,
    RRect clip,
    Color Function(Color) fade,
    double op,
    BlendMode? bgBlend,
  ) {
    final raw = b.bgImage?.trim() ?? '';
    if (raw.isEmpty || b.bgImage!.trim().toLowerCase() == 'none') return;
    final resolved = _resolveUrl(baseUrl, raw) ?? raw;
    final img = bgImages[resolved] ?? bgImages[raw];
    if (img == null) return;
    final tiles = backgroundImageRects(
      box: rect,
      imageW: img.width.toDouble(),
      imageH: img.height.toDouble(),
      bgSize: b.bgSize,
      bgPosition: b.bgPosition,
      bgRepeat: b.bgRepeat,
    );
    if (tiles.isEmpty) return;
    canvas.save();
    canvas.clipRRect(clip);
    final paint = Paint()..filterQuality = FilterQuality.medium;
    if (bgBlend != null) paint.blendMode = bgBlend;
    if (op < 0.999) {
      paint.colorFilter = ColorFilter.mode(
        Color.fromRGBO(255, 255, 255, op.clamp(0.0, 1.0)),
        BlendMode.modulate,
      );
    }
    final src = Rect.fromLTWH(
        0, 0, img.width.toDouble(), img.height.toDouble());
    for (final tile in tiles) {
      canvas.drawImageRect(img, src, tile, paint);
    }
    canvas.restore();
  }

  void _paintCanvasBox(Canvas canvas, SceneBox b, Color Function(Color) fade) {
    if (b.canvasCommands.isEmpty) return;
    paintCanvasCommands(
      canvas,
      Rect.fromLTWH(b.x, b.y, b.w, b.h),
      b.canvasCommands,
      opacity: b.opacity.clamp(0.0, 1.0),
      images: bgImages,
      baseUrl: baseUrl,
      resolveUrl: (raw) => _resolveUrl(baseUrl, raw) ?? raw,
    );
  }

  void _paintSvgBox(Canvas canvas, SceneBox b, Color Function(Color) fade) {
    if (b.viewBox.length < 4 || b.svgShapes.isEmpty) return;
    final vw = b.viewBox[2] <= 0 ? 16.0 : b.viewBox[2];
    final vh = b.viewBox[3] <= 0 ? 16.0 : b.viewBox[3];
    var drawables = _svgDrawableCache[b];
    if (drawables == null) {
      final list = <_SvgDrawable>[];
      for (final sh in b.svgShapes) {
        final path = _svgShapePath(sh);
        if (path == null) continue;
        final sw = (sh['sw'] as num?)?.toDouble() ?? 1.0;
        final fill = sh['fill'] as String?;
        final stroke = sh['stroke'] as String?;
        Paint? fillPaint;
        Paint? strokePaint;
        if (fill != null && fill != 'none') {
          fillPaint = Paint()
            ..style = PaintingStyle.fill
            ..color =
                fade(parseHexColor(fill, fallback: const Color(0xFF000000)));
        }
        if (stroke != null && stroke != 'none') {
          strokePaint = Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = sw
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..color =
                fade(parseHexColor(stroke, fallback: const Color(0xFF000000)));
        }
        final tf = (sh['tf'] as List?)
            ?.map((e) => (e as num).toDouble())
            .toList(growable: false);
        if (fillPaint != null || strokePaint != null) {
          list.add(_SvgDrawable(path, fillPaint, strokePaint, tf));
        }
      }
      drawables = list;
      _svgDrawableCache[b] = list;
    }
    canvas.save();
    canvas.translate(b.x, b.y);
    canvas.scale(b.w / vw, b.h / vh);
    canvas.translate(-b.viewBox[0], -b.viewBox[1]);
    for (final d in drawables) {
      if (d.tf != null && d.tf!.length == 6) {
        final t = d.tf!;
        canvas.save();
        // Rust SVG shapes carry a 2D affine [a,b,c,d,e,f]; Canvas.transform
        // requires a 4x4 matrix in column-major order.
        canvas.transform(Float64List.fromList([
          t[0], t[1], 0, 0,
          t[2], t[3], 0, 0,
          0, 0, 1, 0,
          t[4], t[5], 0, 1,
        ]));
        if (d.fill != null) canvas.drawPath(d.path, d.fill!);
        if (d.stroke != null) canvas.drawPath(d.path, d.stroke!);
        canvas.restore();
      } else {
        if (d.fill != null) canvas.drawPath(d.path, d.fill!);
        if (d.stroke != null) canvas.drawPath(d.path, d.stroke!);
      }
    }
    canvas.restore();
  }

  Path? _svgShapePath(Map<String, dynamic> sh) {
    final t = '${sh['t'] ?? ''}';
    if (t == 'path') return _parseSvgPath('${sh['d'] ?? ''}');
    if (t == 'rect') {
      final x = (sh['x'] as num?)?.toDouble() ?? 0;
      final y = (sh['y'] as num?)?.toDouble() ?? 0;
      final w = (sh['w'] as num?)?.toDouble() ?? 0;
      final h = (sh['h'] as num?)?.toDouble() ?? 0;
      final rx = (sh['rx'] as num?)?.toDouble() ?? 0;
      final p = Path();
      if (rx > 0) {
        p.addRRect(RRect.fromRectAndRadius(
            Rect.fromLTWH(x, y, w, h), Radius.circular(rx)));
      } else {
        p.addRect(Rect.fromLTWH(x, y, w, h));
      }
      return p;
    }
    if (t == 'circle') {
      final cx = (sh['cx'] as num?)?.toDouble() ?? 0;
      final cy = (sh['cy'] as num?)?.toDouble() ?? 0;
      final r = (sh['r'] as num?)?.toDouble() ?? 0;
      return Path()
        ..addOval(Rect.fromCircle(center: Offset(cx, cy), radius: r));
    }
    if (t == 'line') {
      return Path()
        ..moveTo((sh['x1'] as num?)?.toDouble() ?? 0,
            (sh['y1'] as num?)?.toDouble() ?? 0)
        ..lineTo((sh['x2'] as num?)?.toDouble() ?? 0,
            (sh['y2'] as num?)?.toDouble() ?? 0);
    }
    return null;
  }

  @override
  bool shouldRepaint(covariant ScenePainter oldDelegate) {
    final timeMatters = _timeMatters;
    return oldDelegate.scene != scene ||
        !identical(oldDelegate.boxes, boxes) ||
        (oldDelegate.timeMs != timeMs && timeMatters) ||
        !_yShiftsEqual(oldDelegate.yShifts, yShifts) ||
        !_paintTransformsEqual(oldDelegate.transforms, transforms) ||
        oldDelegate.scrollState != scrollState ||
        oldDelegate.paintBackground != paintBackground ||
        !identical(oldDelegate.bgImages, bgImages) ||
        oldDelegate.baseUrl != baseUrl ||
        oldDelegate.originX != originX ||
        oldDelegate.originY != originY ||
        oldDelegate.clipToBounds != clipToBounds ||
        oldDelegate.assetEpoch != assetEpoch;
  }
}

bool _yShiftsEqual(Map<int, double>? a, Map<int, double>? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null || a.length != b.length) return false;
  for (final entry in a.entries) {
    final other = b[entry.key];
    if (other == null || (other - entry.value).abs() > 1e-6) return false;
  }
  return true;
}

bool _paintTransformsEqual(
  Map<int, SceneBoxPaintTransform>? a,
  Map<int, SceneBoxPaintTransform>? b,
) {
  if (identical(a, b)) return true;
  if (a == null || b == null || a.length != b.length) return false;
  for (final entry in a.entries) {
    final other = b[entry.key];
    if (other == null || other != entry.value) return false;
  }
  return true;
}

/// Minimal SVG path-data parser (`M/L/H/V/C/S/Q/T/A/Z`) for inline SVG icons.
Path _parseSvgPath(String d) {
  final path = Path();
  final tokens = RegExp(
          r'[MmZzLlHhVvCcSsQqTtAa]|[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?')
      .allMatches(d)
      .map((m) => m.group(0)!)
      .toList(growable: false);
  var i = 0;
  var cmd = '';
  double x = 0, y = 0, sx = 0, sy = 0;
  double? cx, cy, qx, qy;
  bool hasNum() => i < tokens.length && num.tryParse(tokens[i]) != null;
  double nextNum() => double.parse(tokens[i++]);
  bool isCmd(String s) => RegExp(r'^[A-Za-z]$').hasMatch(s);
  while (i < tokens.length) {
    if (isCmd(tokens[i])) {
      cmd = tokens[i++];
    } else if (cmd.isEmpty) {
      i++;
      continue;
    }
    final rel = cmd == cmd.toLowerCase();
    final upper = cmd.toUpperCase();
    if (upper == 'Z') {
      path.close();
      x = sx;
      y = sy;
      cx = null;
      qx = null;
      cmd = '';
      continue;
    }
    if (!hasNum()) {
      if (i < tokens.length) {
        i++;
      }
      continue;
    }
    switch (upper) {
      case 'M':
        {
          final nx = nextNum() + (rel ? x : 0);
          final ny = nextNum() + (rel ? y : 0);
          path.moveTo(nx, ny);
          x = sx = nx;
          y = sy = ny;
          cmd = rel ? 'l' : 'L';
          cx = null;
          qx = null;
          break;
        }
      case 'L':
        {
          final nx = nextNum() + (rel ? x : 0);
          final ny = nextNum() + (rel ? y : 0);
          path.lineTo(nx, ny);
          x = nx;
          y = ny;
          cx = null;
          qx = null;
          break;
        }
      case 'H':
        {
          final nx = nextNum() + (rel ? x : 0);
          path.lineTo(nx, y);
          x = nx;
          cx = null;
          qx = null;
          break;
        }
      case 'V':
        {
          final ny = nextNum() + (rel ? y : 0);
          path.lineTo(x, ny);
          y = ny;
          cx = null;
          qx = null;
          break;
        }
      case 'C':
        {
          final x1 = nextNum() + (rel ? x : 0);
          final y1 = nextNum() + (rel ? y : 0);
          final x2 = nextNum() + (rel ? x : 0);
          final y2 = nextNum() + (rel ? y : 0);
          final nx = nextNum() + (rel ? x : 0);
          final ny = nextNum() + (rel ? y : 0);
          path.cubicTo(x1, y1, x2, y2, nx, ny);
          cx = x2;
          cy = y2;
          x = nx;
          y = ny;
          qx = null;
          break;
        }
      case 'S':
        {
          final x1 = (cx != null && cy != null) ? 2 * x - cx : x;
          final y1 = (cx != null && cy != null) ? 2 * y - cy : y;
          final x2 = nextNum() + (rel ? x : 0);
          final y2 = nextNum() + (rel ? y : 0);
          final nx = nextNum() + (rel ? x : 0);
          final ny = nextNum() + (rel ? y : 0);
          path.cubicTo(x1, y1, x2, y2, nx, ny);
          cx = x2;
          cy = y2;
          x = nx;
          y = ny;
          qx = null;
          break;
        }
      case 'Q':
        {
          final q1x = nextNum() + (rel ? x : 0);
          final q1y = nextNum() + (rel ? y : 0);
          final nx = nextNum() + (rel ? x : 0);
          final ny = nextNum() + (rel ? y : 0);
          path.quadraticBezierTo(q1x, q1y, nx, ny);
          qx = q1x;
          qy = q1y;
          cx = null;
          x = nx;
          y = ny;
          break;
        }
      case 'T':
        {
          final q1x = (qx != null && qy != null) ? 2 * x - qx : x;
          final q1y = (qx != null && qy != null) ? 2 * y - qy : y;
          final nx = nextNum() + (rel ? x : 0);
          final ny = nextNum() + (rel ? y : 0);
          path.quadraticBezierTo(q1x, q1y, nx, ny);
          qx = q1x;
          qy = q1y;
          cx = null;
          x = nx;
          y = ny;
          break;
        }
      case 'A':
        {
          final rx = nextNum().abs();
          final ry = nextNum().abs();
          final rot = nextNum();
          final large = nextNum() != 0;
          final sweep = nextNum() != 0;
          final nx = nextNum() + (rel ? x : 0);
          final ny = nextNum() + (rel ? y : 0);
          _arcTo(path, x, y, rx, ry, rot, large, sweep, nx, ny);
          x = nx;
          y = ny;
          cx = null;
          qx = null;
          break;
        }
      default:
        i++;
    }
  }
  return path;
}

void _arcTo(Path path, double x1, double y1, double rx, double ry,
    double rotDeg, bool largeArc, bool sweep, double x2, double y2) {
  if (rx == 0 || ry == 0) {
    path.lineTo(x2, y2);
    return;
  }
  final phi = rotDeg * math.pi / 180.0;
  final cosPhi = math.cos(phi);
  final sinPhi = math.sin(phi);
  final dx = (x1 - x2) / 2.0;
  final dy = (y1 - y2) / 2.0;
  final x1p = cosPhi * dx + sinPhi * dy;
  final y1p = -sinPhi * dx + cosPhi * dy;
  var rxs = rx * rx;
  var rys = ry * ry;
  final x1ps = x1p * x1p;
  final y1ps = y1p * y1p;
  final lambda = x1ps / rxs + y1ps / rys;
  if (lambda > 1) {
    final s = math.sqrt(lambda);
    rxs *= s;
    rys *= s;
  }
  final sign = (largeArc == sweep) ? -1.0 : 1.0;
  var num = rxs * rys - rxs * y1ps - rys * x1ps;
  if (num < 0) num = 0;
  final den = rxs * y1ps + rys * x1ps;
  final coef = den == 0 ? 0.0 : sign * math.sqrt(num / den);
  final cxp = coef * (rxs * y1p / rys);
  final cyp = coef * -(rys * x1p / rxs);
  final cx = cosPhi * cxp - sinPhi * cyp + (x1 + x2) / 2.0;
  final cy = sinPhi * cxp + cosPhi * cyp + (y1 + y2) / 2.0;
  double angle(double ux, double uy, double vx, double vy) {
    final dot = ux * vx + uy * vy;
    final len = math.sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy));
    var a = len == 0 ? 0.0 : math.acos((dot / len).clamp(-1.0, 1.0));
    if (ux * vy - uy * vx < 0) a = -a;
    return a;
  }

  final ux = (x1p - cxp) / rx;
  final uy = (y1p - cyp) / ry;
  final vx = (-x1p - cxp) / rx;
  final vy = (-y1p - cyp) / ry;
  final theta = angle(1, 0, ux, uy);
  var delta = angle(ux, uy, vx, vy);
  if (!sweep && delta > 0) delta -= 2 * math.pi;
  if (sweep && delta < 0) delta += 2 * math.pi;
  final steps = math.max(4, (delta.abs() * 12 / math.pi).ceil());
  for (var s = 1; s <= steps; s++) {
    final t = theta + delta * s / steps;
    final px = cosPhi * rx * math.cos(t) - sinPhi * ry * math.sin(t) + cx;
    final py = sinPhi * rx * math.cos(t) + cosPhi * ry * math.sin(t) + cy;
    path.lineTo(px, py);
  }
}

class _SvgDrawable {
  final Path path;
  final Paint? fill;
  final Paint? stroke;
  final List<double>? tf;
  const _SvgDrawable(this.path, this.fill, this.stroke, this.tf);
}

final Expando<List<_SvgDrawable>> _svgDrawableCache =
    Expando<List<_SvgDrawable>>('svgDrawables');

class _ReaderView extends StatelessWidget {
  final EngineScene scene;
  final String title;
  final VoidCallback onExit;

  const _ReaderView(
      {required this.scene, required this.title, required this.onExit});

  @override
  Widget build(BuildContext context) {
    final seen = <String>{};
    final blocks = <Widget>[];
    for (final b in scene.boxes) {
      if (b.kind != 'text') continue;
      final t = (b.text ?? '').trim();
      if (t.isEmpty || !seen.add(t)) continue;
      if (t.length > 6000) continue;
      final size = b.fontSize >= 24 ? 26.0 : (b.fontSize >= 18 ? 20.0 : 15.5);
      final weight =
          b.bold || b.fontSize >= 18 ? FontWeight.w700 : FontWeight.w400;
      blocks.add(Padding(
        padding: EdgeInsets.only(bottom: size >= 20 ? 14 : 9),
        child: SelectableText(
          t,
          textDirection: detectTextDirection(t),
          textAlign: TextAlign.start,
          style: TextStyle(
            color: const Color(0xFF1F2328),
            fontSize: size,
            fontWeight: weight,
            height: 1.55,
            fontFamilyFallback: fontFamilyFallback,
          ),
        ),
      ));
    }
    return Container(
      color: const Color(0xFFFAF9F5),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 40),
        children: [
          Row(
            children: [
              const Icon(Icons.chrome_reader_mode_rounded,
                  color: Color(0xFF0969DA), size: 20),
              const SizedBox(width: 8),
              const Expanded(
                child: Text('Reader mode',
                    style: TextStyle(
                        color: Color(0xFF1F2328),
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        fontFamilyFallback: fontFamilyFallback)),
              ),
              TextButton.icon(
                onPressed: onExit,
                icon: const Icon(Icons.close_rounded, size: 16),
                label: const Text('Exit', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          const Divider(color: Color(0x22000000), height: 22),
          if (title.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: Text(title,
                  textDirection: detectTextDirection(title),
                  textAlign: TextAlign.start,
                  style: const TextStyle(
                      color: Color(0xFF111827),
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                      height: 1.25,
                      fontFamilyFallback: fontFamilyFallback)),
            ),
          if (blocks.isEmpty)
            const Text('No readable text found on this page.',
                style: TextStyle(
                    color: Color(0xFF6B7280),
                    fontSize: 14,
                    fontFamilyFallback: fontFamilyFallback))
          else
            ...blocks,
          const SizedBox(height: 20),
          const Text(
              'Reader mode shows extracted page text; tap Exit to return.',
              style: TextStyle(
                  color: Color(0xFF8B98A9),
                  fontSize: 11.5,
                  fontFamilyFallback: fontFamilyFallback)),
        ],
      ),
    );
  }
}

class _TranslationView extends StatelessWidget {
  final String text;
  final String language;
  final String title;
  final VoidCallback onExit;
  final VoidCallback onRetranslate;

  const _TranslationView({
    required this.text,
    required this.language,
    required this.title,
    required this.onExit,
    required this.onRetranslate,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xFFFAF9F5),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 40),
        children: [
          Row(
            children: [
              const Icon(Icons.translate_rounded,
                  color: Color(0xFF0969DA), size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text('Translated to $language',
                    style: const TextStyle(
                        color: Color(0xFF1F2328),
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        fontFamilyFallback: fontFamilyFallback)),
              ),
              IconButton(
                tooltip: 'Choose another language',
                onPressed: onRetranslate,
                icon: const Icon(Icons.language_rounded, size: 18),
                color: const Color(0xFF0969DA),
              ),
              TextButton.icon(
                onPressed: onExit,
                icon: const Icon(Icons.close_rounded, size: 16),
                label: const Text('Exit', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          const Divider(color: Color(0x22000000), height: 22),
          if (title.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: Text(title,
                  textDirection: detectTextDirection(title),
                  textAlign: TextAlign.start,
                  style: const TextStyle(
                      color: Color(0xFF111827),
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                      height: 1.25,
                      fontFamilyFallback: fontFamilyFallback)),
            ),
          SelectableText(
            text,
            textDirection: detectTextDirection(text),
            textAlign: TextAlign.start,
            style: const TextStyle(
                color: Color(0xFF1F2328),
                fontSize: 15.5,
                height: 1.6,
                fontFamilyFallback: fontFamilyFallback),
          ),
          const SizedBox(height: 22),
          const Text(
              'Machine translation via Google Translate endpoint; formatting is simplified.',
              style: TextStyle(
                  color: Color(0xFF8B98A9),
                  fontSize: 11.5,
                  fontFamilyFallback: fontFamilyFallback)),
        ],
      ),
    );
  }
}
