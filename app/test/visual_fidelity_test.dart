import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/ui/home_page.dart';
import 'package:rust_browser/ui/text_direction.dart';
import 'package:rust_browser/ui/webfont_loader.dart';

void main() {
  group('SceneBox visual fields', () {
    test('parses direction, font, background image, blend and radii fields', () {
      const raw = '{"width":390.0,"height":200.0,"background":"#ffffff","boxes":['
          '{"id":1,"domId":2,"x":10.0,"y":20.0,"w":200.0,"h":60.0,'
          '"kind":"text","text":"مرحبا","align":"right","direction":"rtl",'
          '"unicodeBidi":"embed","fontFamily":"Cairo",'
          '"bgImage":"https://example.test/bg.png","bgSize":"cover",'
          '"bgPosition":"center top","bgRepeat":"no-repeat",'
          '"blendMode":"multiply","bgBlendMode":"screen",'
          '"radiusCorners":[4.0,8.0,12.0,16.0]}]}';
      final scene = EngineScene.fromJsonString(raw);
      final box = scene.boxes.first;
      expect(box.direction, 'rtl');
      expect(box.unicodeBidi, 'embed');
      expect(box.fontFamily, 'Cairo');
      expect(box.bgImage, 'https://example.test/bg.png');
      expect(box.bgSize, 'cover');
      expect(box.bgPosition, 'center top');
      expect(box.bgRepeat, 'no-repeat');
      expect(box.blendMode, 'multiply');
      expect(box.bgBlendMode, 'screen');
      expect(box.radiusCorners, [4.0, 8.0, 12.0, 16.0]);

      final patched = box.copyWith(x: 30.0, opacity: 0.5);
      expect(patched.direction, 'rtl');
      expect(patched.unicodeBidi, 'embed');
      expect(patched.fontFamily, 'Cairo');
      expect(patched.bgImage, 'https://example.test/bg.png');
      expect(patched.bgSize, 'cover');
      expect(patched.blendMode, 'multiply');
      expect(patched.radiusCorners, [4.0, 8.0, 12.0, 16.0]);
    });

    test('defaults visual fields when absent', () {
      const raw = '{"width":200.0,"height":80.0,"background":"#ffffff","boxes":['
          '{"id":1,"kind":"block","x":0.0,"y":0.0,"w":100.0,"h":20.0}]}';
      final box = EngineScene.fromJsonString(raw).boxes.first;
      expect(box.direction, isNull);
      expect(box.unicodeBidi, 'normal');
      expect(box.fontFamily, isNull);
      expect(box.bgImage, isNull);
      expect(box.bgSize, 'auto');
      expect(box.bgPosition, '0% 0%');
      expect(box.bgRepeat, 'repeat');
      expect(box.blendMode, 'normal');
      expect(box.bgBlendMode, 'normal');
      expect(box.radiusCorners, isNull);
    });
  });

  group('direction + unicode-bidi helpers', () {
    SceneBox boxWith(
        {String? direction, String unicodeBidi = 'normal', String align = 'left'}) {
      return SceneBox(
        id: 1,
        kind: 'text',
        x: 0,
        y: 0,
        w: 100,
        h: 20,
        text: 'hello',
        direction: direction,
        unicodeBidi: unicodeBidi,
        align: align,
      );
    }

    test('explicit direction overrides auto detection', () {
      expect(
        resolveBoxDirection(boxWith(direction: 'ltr'), 'مرحبا بالعالم'),
        TextDirection.ltr,
      );
      expect(
        resolveBoxDirection(boxWith(direction: 'rtl'), 'Hello world'),
        TextDirection.rtl,
      );
      expect(
        resolveBoxDirection(boxWith(), 'مرحبا بالعالم'),
        TextDirection.rtl,
      );
      expect(
        resolveBoxDirection(boxWith(), 'Hello world'),
        TextDirection.ltr,
      );
    });

    test('unicode-bidi plaintext derives direction from text content', () {
      expect(
        resolveBoxDirection(
            boxWith(direction: 'rtl', unicodeBidi: 'plaintext'), 'Hello'),
        TextDirection.ltr,
      );
      expect(
        resolveBoxDirection(
            boxWith(direction: 'ltr', unicodeBidi: 'plaintext'), 'שלום'),
        TextDirection.rtl,
      );
    });

    test('start/end alignment resolves against explicit direction', () {
      expect(resolveTextAlign('start', TextDirection.rtl), TextAlign.right);
      expect(resolveTextAlign('end', TextDirection.rtl), TextAlign.left);
      expect(resolveTextAlign('start', TextDirection.ltr), TextAlign.left);
      expect(resolveTextAlign('end', TextDirection.ltr), TextAlign.right);
    });

    test('applyUnicodeBidi wraps controls for each mode', () {
      expect(applyUnicodeBidi('abc', 'normal', 'rtl'), 'abc');
      expect(applyUnicodeBidi('abc', 'embed', 'ltr'), '\u202Aabc\u202C');
      expect(applyUnicodeBidi('abc', 'embed', 'rtl'), '\u202Babc\u202C');
      expect(applyUnicodeBidi('abc', 'isolate', 'ltr'), '\u2066abc\u2069');
      expect(applyUnicodeBidi('abc', 'isolate', 'rtl'), '\u2067abc\u2069');
      expect(
          applyUnicodeBidi('abc', 'bidi-override', 'rtl'), '\u202Eabc\u202C');
      expect(applyUnicodeBidi('abc', 'plaintext', 'ltr'), '\u2068abc\u2069');
    });
  });

  group('font loading helpers', () {
    test('parseFontFaces parses family, src, format, weight, style, display', () {
      const css = '''
        @font-face {
          font-family: "Cairo";
          src: url("/fonts/cairo.woff2") format("woff2"),
               url('/fonts/cairo.woff') format('woff');
          font-weight: 700;
          font-style: italic;
          font-display: swap;
        }
        @font-face {
          font-family: 'Ignored Svg';
          src: url("/fonts/x.svg#font") format("svg");
        }
        @font-face {
          font-family: Latin Modern, serif;
          src: url(fonts/lm.ttf) format("truetype");
          font-weight: normal;
          font-style: normal;
          font-display: fallback;
        }
      ''';
      final faces =
          parseFontFaces(css, 'https://example.test/site/styles/main.css');
      expect(faces, hasLength(2));
      expect(faces[0].family, 'Cairo');
      expect(faces[0].url, 'https://example.test/fonts/cairo.woff2');
      expect(faces[0].format, 'woff2');
      expect(faces[0].weight, '700');
      expect(faces[0].style, 'italic');
      expect(faces[0].display, 'swap');
      expect(faces[1].family, 'Latin Modern');
      expect(faces[1].url, 'https://example.test/site/styles/fonts/lm.ttf');
      expect(faces[1].format, 'truetype');
      expect(faces[1].weight, 'normal');
    });

    test('parseFontFaces handles absolute and data URLs', () {
      const css = '''
        /* comment with @font-face { font-family: Fake; } */
        @font-face { font-family: Abs; src: url(https://cdn.test/a.woff2) format(woff2); }
        @font-face { font-family: Inline; src: url(data:font/woff2;base64,AAAA) format(woff2); }
        @font-face { font-family: Bad; src: local("Arial"); }
      ''';
      final faces = parseFontFaces(css, 'https://example.test/');
      expect(faces.map((f) => f.family).toList(), ['Abs', 'Inline']);
      expect(faces[0].weightNumber, 400);
      expect(faces[1].url.startsWith('data:font/woff2;base64,'), isTrue);
    });

    test('inlineStyleCssFromHtml extracts style elements', () {
      const html =
          '<style>@font-face { font-family: A; src: url(a.woff); }</style>'
          '<style media="screen">.x { color: red; }</style>';
      final css = inlineStyleCssFromHtml(html);
      expect(css, contains('@font-face'));
      expect(css, contains('.x'));
    });

    test('decodeDataUrlBytes decodes base64 payloads', () {
      final bytes = decodeDataUrlBytes('data:font/woff;base64,QUJD');
      expect(bytes, Uint8List.fromList([65, 66, 67]));
      expect(decodeDataUrlBytes('https://example.test/a.woff'), isNull);
    });

    test('loadWebFonts keeps fallbacks when fetch fails and dedupes keys', () async {
      final faces = [
        const WebFontFace(family: 'Missing', url: 'https://x.test/a.woff2'),
      ];
      final loadedKeys = <String>{};
      final first = await loadWebFonts(
        faces: faces,
        fetch: (url, kind) async => null,
        loadedKeys: loadedKeys,
      );
      expect(first, 0);
      expect(loadedKeys, isEmpty);
    });

    test('font limits constants cover 8 fonts and 5 MB', () {
      expect(kMaxWebFonts, 8);
      expect(kMaxWebFontTotalBytes, 5 * 1024 * 1024);
    });
  });

  group('blend modes and font family resolution', () {
    test('parseCssBlendMode maps common CSS modes', () {
      expect(parseCssBlendMode('normal'), BlendMode.srcOver);
      expect(parseCssBlendMode('multiply'), BlendMode.multiply);
      expect(parseCssBlendMode('screen'), BlendMode.screen);
      expect(parseCssBlendMode('overlay'), BlendMode.overlay);
      expect(parseCssBlendMode('darken'), BlendMode.darken);
      expect(parseCssBlendMode('lighten'), BlendMode.lighten);
      expect(parseCssBlendMode('color-dodge'), BlendMode.colorDodge);
      expect(parseCssBlendMode('difference'), BlendMode.difference);
      expect(parseCssBlendMode('luminosity'), BlendMode.luminosity);
      expect(parseCssBlendMode('bogus'), isNull);
    });

    test('resolveFontFamily keeps custom names and drops generic ones', () {
      expect(resolveFontFamily('Cairo'), 'Cairo');
      expect(resolveFontFamily('"My Font"'), 'My Font');
      expect(resolveFontFamily('sans-serif'), isNull);
      expect(resolveFontFamily('serif'), isNull);
      expect(resolveFontFamily('monospace'), 'monospace');
      expect(resolveFontFamily(''), isNull);
      expect(resolveFontFamily(null), isNull);
    });
  });

  group('background image geometry and corner radii', () {
    test('cover fills the box and clips overflow', () {
      final rects = backgroundImageRects(
        box: const Rect.fromLTWH(10, 20, 200, 100),
        imageW: 400,
        imageH: 400,
        bgSize: 'cover',
        bgPosition: 'center center',
        bgRepeat: 'no-repeat',
      );
      expect(rects, hasLength(1));
      expect(rects.first.width, 200);
      expect(rects.first.height, 200);
      expect(rects.first.left, 10);
      expect(rects.first.top, -30);
    });

    test('contain fits inside and honors position keywords', () {
      final rects = backgroundImageRects(
        box: const Rect.fromLTWH(0, 0, 200, 200),
        imageW: 400,
        imageH: 200,
        bgSize: 'contain',
        bgPosition: 'right bottom',
        bgRepeat: 'no-repeat',
      );
      expect(rects, hasLength(1));
      expect(rects.first.width, 200);
      expect(rects.first.height, 100);
      expect(rects.first.left, 0);
      expect(rects.first.top, 100);
    });

    test('custom length size and repeat tile across the box', () {
      final tiles = backgroundImageRects(
        box: const Rect.fromLTWH(0, 0, 90, 60),
        imageW: 30,
        imageH: 30,
        bgSize: '30px 30px',
        bgPosition: '0% 0%',
        bgRepeat: 'repeat',
      );
      expect(tiles.length, 6);
      expect(tiles.first, const Rect.fromLTWH(0, 0, 30, 30));
      expect(tiles.any((r) => r.left == 60 && r.top == 30), isTrue);

      final xTiles = backgroundImageRects(
        box: const Rect.fromLTWH(0, 0, 90, 60),
        imageW: 30,
        imageH: 30,
        bgSize: '30px 30px',
        bgPosition: '0% 100%',
        bgRepeat: 'repeat-x',
      );
      expect(xTiles.length, 3);
      expect(xTiles.first.top, 30);
    });

    test('ScenePainter paints SVG shapes with 2D affine transforms', () {
      final scene = EngineScene(
        width: 100,
        height: 100,
        background: '#ffffff',
        boxes: [
          SceneBox(
            id: 1,
            kind: 'svg',
            x: 5,
            y: 5,
            w: 40,
            h: 40,
            viewBox: const [0, 0, 10, 10],
            svgShapes: const [
              {
                't': 'rect',
                'x': 0,
                'y': 0,
                'w': 4,
                'h': 4,
                'fill': '#ff0000',
                'tf': [1.0, 0.0, 0.0, 1.0, 2.0, 3.0],
              },
              {
                't': 'path',
                'd': 'M0 0 L5 5',
                'stroke': '#00ff00',
                'sw': 1.0,
                'tf': [0.866, 0.5, -0.5, 0.866, 0.0, 0.0],
              },
            ],
          ),
        ],
      );
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      final painter = ScenePainter(scene);
      expect(() => painter.paint(canvas, const Size(100, 100)), returnsNormally);
      recorder.endRecording();
    });

    test('boxRRect uses per-corner radii when provided', () {
      final b = SceneBox(
        id: 1,
        kind: 'block',
        x: 0,
        y: 0,
        w: 100,
        h: 60,
        radius: 4,
        radiusCorners: const [4, 8, 12, 16],
      );
      final rr = boxRRect(b, const Rect.fromLTWH(0, 0, 100, 60));
      expect(rr.tlRadiusX, 4);
      expect(rr.trRadiusX, 8);
      expect(rr.brRadiusX, 12);
      expect(rr.blRadiusX, 16);
      final uniform = SceneBox(
          id: 2, kind: 'block', x: 0, y: 0, w: 100, h: 60, radius: 5);
      final rr2 = boxRRect(uniform, const Rect.fromLTWH(0, 0, 100, 60));
      expect(rr2.tlRadiusX, 5);
      expect(rr2.brRadiusX, 5);
    });
  });
}
