import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/canvas/canvas_color.dart';
import 'package:rust_browser/canvas/pixel_buffer.dart';
import 'package:rust_browser/canvas/software_canvas_controller.dart';
import 'package:rust_browser/canvas/software_rasterizer.dart';
import 'package:rust_browser/canvas/software_webgl.dart';
import 'package:rust_browser/canvas/software_webgpu.dart';
import 'package:rust_browser/canvas/wgsl_interpreter.dart';
import 'package:rust_browser/ui/canvas_painter.dart';

PixelBuffer _render(
  int w,
  int h,
  List<Map<String, dynamic>> commands, {
  double opacity = 1.0,
  Map<String, PixelBuffer>? images,
  SoftwareTextRasterizer? textRasterizer,
  String baseUrl = '',
  String Function(String raw)? resolveUrl,
}) {
  return rasterizeCanvasCommandsSoftware(
    w,
    h,
    commands,
    opacity: opacity,
    pixelImages: images,
    textRasterizer: textRasterizer,
    baseUrl: baseUrl,
    resolveUrl: resolveUrl,
  );
}

int _ch(PixelBuffer b, int x, int y, int channel) =>
    b.data[(y * b.width + x) * 4 + channel];

int _alpha(PixelBuffer b, int x, int y) => _ch(b, x, y, 3);

int _compile(SoftwareWebGLContext gl, int type, String source) {
  final s = gl.createShader(type);
  gl.shaderSource(s, source);
  gl.compileShader(s);
  expect(gl.getShaderParameter(s, SoftwareWebGLContext.compileStatus), isTrue,
      reason: gl.getShaderInfoLog(s));
  return s;
}

int _link(SoftwareWebGLContext gl, String vs, String fs) {
  final v = _compile(gl, SoftwareWebGLContext.vertexShader, vs);
  final f = _compile(gl, SoftwareWebGLContext.fragmentShader, fs);
  final p = gl.createProgram();
  gl.attachShader(p, v);
  gl.attachShader(p, f);
  gl.linkProgram(p);
  expect(gl.getProgramParameter(p, SoftwareWebGLContext.linkStatus), isTrue,
      reason: gl.getProgramInfoLog(p));
  return p;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Software canvas basics', () {
    test('transparent buffer, colored rect and alpha blending', () {
      final empty = _render(8, 8, []);
      expect(empty.data.every((v) => v == 0), isTrue);

      final b = _render(10, 10, [
        {
          'op': 'fillRect',
          'x': 2,
          'y': 3,
          'w': 4,
          'h': 5,
          'fill': '#ff0000',
        },
      ]);
      expect(_ch(b, 2, 3, 0), 255);
      expect(_ch(b, 5, 7, 0), 255);
      expect(_ch(b, 2, 3, 3), 255);
      expect(_alpha(b, 1, 1), 0);
      expect(_alpha(b, 6, 3), 0);

      final blended = _render(10, 10, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 10,
          'h': 10,
          'fill': '#ffffff',
        },
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 10,
          'h': 10,
          'fill': '#ff0000',
          'alpha': 0.5,
        },
      ]);
      expect(_ch(blended, 5, 5, 0), greaterThan(240));
      expect(_ch(blended, 5, 5, 1), inInclusiveRange(120, 135));
      expect(_ch(blended, 5, 5, 2), inInclusiveRange(120, 135));
      expect(_ch(blended, 5, 5, 3), 255);

      final cleared = _render(10, 10, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 10,
          'h': 10,
          'fill': '#00ff00',
        },
        {'op': 'clear', 'x': 2, 'y': 2, 'w': 4, 'h': 4},
      ]);
      expect(_alpha(cleared, 3, 3), 0);
      expect(_ch(cleared, 8, 8, 1), 255);
    });

    test('composite modes multiply/screen/overlay/darken/lighten/dst-out', () {
      final screen = _render(8, 8, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 8,
          'h': 8,
          'fill': '#ff0000',
        },
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 8,
          'h': 8,
          'fill': '#00ff00',
          'composite': 'screen',
        },
      ]);
      expect(_ch(screen, 2, 2, 0), 255);
      expect(_ch(screen, 2, 2, 1), 255);
      expect(_ch(screen, 2, 2, 2), 0);

      final multiply = _render(4, 4, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 4,
          'h': 4,
          'fill': '#808080',
        },
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 4,
          'h': 4,
          'fill': '#808080',
          'composite': 'multiply',
        },
      ]);
      // 128/255 squared ~= 64
      expect(_ch(multiply, 1, 1, 0), inInclusiveRange(56, 72));

      final darken = _render(4, 4, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 4,
          'h': 4,
          'fill': '#808080',
        },
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 4,
          'h': 4,
          'fill': '#404040',
          'composite': 'darken',
        },
      ]);
      expect(_ch(darken, 1, 1, 0), inInclusiveRange(60, 68));

      final lighten = _render(4, 4, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 4,
          'h': 4,
          'fill': '#808080',
        },
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 4,
          'h': 4,
          'fill': '#404040',
          'composite': 'lighten',
        },
      ]);
      expect(_ch(lighten, 1, 1, 0), inInclusiveRange(124, 132));

      final overlay = _render(4, 4, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 4,
          'h': 4,
          'fill': '#808080',
        },
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 4,
          'h': 4,
          'fill': '#404040',
          'composite': 'overlay',
        },
      ]);
      expect(_ch(overlay, 1, 1, 0), inInclusiveRange(55, 75));

      final erased = _render(8, 8, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 8,
          'h': 8,
          'fill': '#ff0000',
        },
        {
          'op': 'fillRect',
          'x': 2,
          'y': 2,
          'w': 4,
          'h': 4,
          'fill': '#000000',
          'composite': 'destination-out',
        },
      ]);
      expect(_alpha(erased, 3, 3), 0);
      expect(_ch(erased, 0, 0, 0), 255);
    });
  });

  group('Path fill and strokes', () {
    test('path fill triangle, antialias edges, even-odd and curves/arcs', () {
      final tri = _render(20, 20, [
        {
          'op': 'fillPath',
          'path': [
            ['M', 2, 2],
            ['L', 18, 2],
            ['L', 10, 18],
            ['Z'],
          ],
          'fill': '#00ff00',
        },
      ]);
      expect(_ch(tri, 10, 6, 1), 255);
      expect(_alpha(tri, 1, 18), 0);
      expect(_alpha(tri, 10, 19), 0);

      final fractional = _render(12, 8, [
        {
          'op': 'fillRect',
          'x': 2.5,
          'y': 0,
          'w': 5,
          'h': 8,
          'fill': '#ff0000',
        },
      ]);
      expect(_alpha(fractional, 2, 4), inInclusiveRange(100, 155));
      expect(_alpha(fractional, 4, 4), 255);
      expect(_alpha(fractional, 7, 4), inInclusiveRange(100, 155));
      expect(_alpha(fractional, 1, 4), 0);

      // Two same-winding squares: nonzero fills the inner hole, even-odd does not.
      final loops = [
        ['M', 2, 2],
        ['L', 22, 2],
        ['L', 22, 22],
        ['L', 2, 22],
        ['Z'],
        ['M', 8, 8],
        ['L', 16, 8],
        ['L', 16, 16],
        ['L', 8, 16],
        ['Z'],
      ];
      final nonzero = _render(24, 24, [
        {'op': 'fillPath', 'path': loops, 'fill': '#ff0000'},
      ]);
      expect(_ch(nonzero, 12, 12, 0), 255);
      final evenOdd = _render(24, 24, [
        {
          'op': 'fillPath',
          'path': loops,
          'fill': '#ff0000',
          'rule': 'evenodd',
        },
      ]);
      expect(_alpha(evenOdd, 12, 12), 0);
      expect(_ch(evenOdd, 5, 5, 0), 255);

      final curve = _render(32, 24, [
        {
          'op': 'fillPath',
          'path': [
            ['M', 2, 20],
            ['Q', 16, 0, 30, 20],
            ['Z'],
          ],
          'fill': '#0000ff',
        },
      ]);
      expect(_ch(curve, 16, 14, 2), 255);
      expect(_alpha(curve, 3, 2), 0);

      final circle = _render(32, 32, [
        {
          'op': 'fillPath',
          'path': [
            ['M', 16, 16],
            ['A', 16, 16, 10, 0, 6.283185307179586, 0],
            ['Z'],
          ],
          'fill': '#ffffff',
        },
      ]);
      expect(_alpha(circle, 16, 16), 255);
      expect(_alpha(circle, 16, 7), greaterThan(200));
      expect(_alpha(circle, 2, 2), 0);
    });

    test('stroke width, caps, joins, dashes and transformed stroke', () {
      final line = _render(40, 40, [
        {
          'op': 'strokePath',
          'path': [
            ['M', 4, 20],
            ['L', 36, 20],
          ],
          'stroke': '#0000ff',
          'sw': 4,
        },
      ]);
      expect(_ch(line, 20, 20, 2), 255);
      expect(_alpha(line, 20, 20), 255);
      expect(_alpha(line, 20, 15), 0);

      final round = _render(40, 40, [
        {
          'op': 'strokePath',
          'path': [
            ['M', 10, 20],
            ['L', 30, 20],
          ],
          'stroke': '#ff0000',
          'sw': 8,
          'lineCap': 'round',
        },
      ]);
      expect(_alpha(round, 7, 20), greaterThan(100));

      final butt = _render(40, 40, [
        {
          'op': 'strokePath',
          'path': [
            ['M', 10, 20],
            ['L', 30, 20],
          ],
          'stroke': '#ff0000',
          'sw': 8,
          'lineCap': 'butt',
        },
      ]);
      expect(_alpha(butt, 5, 20), 0);
      expect(_alpha(butt, 20, 20), 255);

      final corner = _render(40, 40, [
        {
          'op': 'strokePath',
          'path': [
            ['M', 8, 30],
            ['L', 8, 8],
            ['L', 30, 8],
          ],
          'stroke': '#00ff00',
          'sw': 6,
          'lineJoin': 'miter',
        },
      ]);
      expect(_alpha(corner, 8, 10), 255);
      expect(_alpha(corner, 20, 8), 255);
      expect(_alpha(corner, 25, 25), 0);

      final dashed = _render(40, 10, [
        {
          'op': 'strokePath',
          'path': [
            ['M', 2, 5],
            ['L', 38, 5],
          ],
          'stroke': '#000000',
          'sw': 2,
          'lineDash': [4, 4],
        },
      ]);
      expect(_alpha(dashed, 3, 5), 255);
      expect(_alpha(dashed, 8, 5), 0);
      expect(_alpha(dashed, 11, 5), 255);
      expect(_alpha(dashed, 16, 5), 0);

      final strokedRect = _render(20, 20, [
        {
          'op': 'strokeRect',
          'x': 4,
          'y': 4,
          'w': 12,
          'h': 12,
          'stroke': '#ff00ff',
          'sw': 2,
        },
      ]);
      expect(_ch(strokedRect, 10, 4, 0), 255);
      expect(_alpha(strokedRect, 10, 10), 0);

      final transformed = _render(40, 40, [
        {'op': 'translate', 'x': 10, 'y': 10},
        {'op': 'scale', 'x': 2, 'y': 2},
        {
          'op': 'strokePath',
          'path': [
            ['M', 0, 5],
            ['L', 10, 5],
          ],
          'stroke': '#ff8800',
          'sw': 2,
        },
      ]);
      expect(_alpha(transformed, 20, 20), 255);
      expect(_alpha(transformed, 5, 20), 0);
    });
  });

  group('Gradients', () {
    test('linear and radial gradients with premultiplied interpolation', () {
      final lin = _render(40, 8, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 40,
          'h': 8,
          'fill': {
            'type': 'linear',
            'x0': 0,
            'y0': 0,
            'x1': 40,
            'y1': 0,
            'stops': [
              {'offset': 0, 'color': '#ff0000'},
              {'offset': 1, 'color': '#0000ff'},
            ],
          },
        },
      ]);
      expect(_ch(lin, 0, 4, 0), greaterThan(240));
      expect(_ch(lin, 0, 4, 2), lessThan(15));
      expect(_ch(lin, 39, 4, 2), greaterThan(240));
      expect(_ch(lin, 39, 4, 0), lessThan(15));
      expect(_ch(lin, 20, 4, 0), inInclusiveRange(100, 155));
      expect(_ch(lin, 20, 4, 2), inInclusiveRange(100, 155));

      final rad = _render(40, 40, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 40,
          'h': 40,
          'fill': {
            'type': 'radial',
            'x0': 20,
            'y0': 20,
            'r0': 0,
            'x1': 20,
            'y1': 20,
            'r1': 16,
            'stops': [
              {'offset': 0, 'color': '#ffff00'},
              {'offset': 1, 'color': '#000000'},
            ],
          },
        },
      ]);
      expect(_ch(rad, 20, 20, 0), greaterThan(240));
      expect(_ch(rad, 20, 20, 1), greaterThan(240));
      expect(_ch(rad, 1, 1, 0), lessThan(20));
      expect(_ch(rad, 1, 1, 1), lessThan(20));

      // Fade from transparent to opaque blue: premultiplied interpolation keeps
      // mid pixels blue rather than dark violet/black fringes.
      final translucent = _render(20, 4, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 20,
          'h': 4,
          'fill': {
            'type': 'linear',
            'x0': 0,
            'y0': 0,
            'x1': 20,
            'y1': 0,
            'stops': [
              {'offset': 0, 'color': 'rgba(0,0,255,0)'},
              {'offset': 1, 'color': 'rgba(0,0,255,1)'},
            ],
          },
        },
      ]);
      expect(_ch(translucent, 10, 2, 3), inInclusiveRange(105, 150));
      expect(_ch(translucent, 10, 2, 2), greaterThan(220));
    });
  });

  group('Patterns, images and image data', () {
    PixelBuffer tile() {
      final img = PixelBuffer(2, 2);
      img.setPixel(0, 0, const Rgba(1, 0, 0, 1));
      img.setPixel(1, 0, const Rgba(0, 1, 0, 1));
      img.setPixel(0, 1, const Rgba(0, 0, 1, 1));
      img.setPixel(1, 1, const Rgba(1, 1, 1, 1));
      return img;
    }

    test('pattern fills tile and repeat/no-repeat modes', () {
      final pattern = _render(8, 8, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 8,
          'h': 8,
          'fill': {
            'type': 'pattern',
            'repeat': 'repeat',
            'image': {'kind': 'image', 'src': 'tile.png'},
          },
        },
      ], images: {'https://example.test/tile.png': tile()}, baseUrl: 'https://example.test/page');
      expect(_ch(pattern, 0, 0, 0), 255);
      expect(_ch(pattern, 1, 0, 1), 255);
      expect(_ch(pattern, 2, 0, 0), 255);
      expect(_ch(pattern, 2, 2, 0), 255);
      expect(_ch(pattern, 1, 1, 2), 255);

      final noRepeat = _render(8, 8, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 8,
          'h': 8,
          'fill': {
            'type': 'pattern',
            'repeat': 'no-repeat',
            'image': {'kind': 'image', 'src': 'tile.png'},
          },
        },
      ], images: {'https://example.test/tile.png': tile()}, baseUrl: 'https://example.test/page');
      expect(_alpha(noRepeat, 0, 0), 255);
      expect(_alpha(noRepeat, 5, 5), 0);

      final missing = _render(4, 4, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 4,
          'h': 4,
          'fill': {
            'type': 'pattern',
            'image': {'kind': 'image', 'src': 'missing.png'},
            'fallback': '#0000ff',
          },
        },
      ]);
      expect(_ch(missing, 2, 2, 2), 255);
    });

    test('drawImage 3/5/9 arg, smoothing and nested canvas', () {
      final img = PixelBuffer(2, 1);
      img.setPixel(0, 0, const Rgba(1, 0, 0, 1));
      img.setPixel(1, 0, const Rgba(0, 0, 1, 1));
      final images = {'img.png': img};

      final three = _render(10, 10, [
        {
          'op': 'drawImage',
          'kind': 'image',
          'src': 'img.png',
          'dx': 2,
          'dy': 2,
          'hasSrc': false,
        },
      ], images: images);
      expect(_ch(three, 2, 2, 0), 255);
      expect(_ch(three, 3, 2, 2), 255);
      expect(_alpha(three, 4, 2), 0);

      final five = _render(12, 12, [
        {
          'op': 'drawImage',
          'kind': 'image',
          'src': 'img.png',
          'dx': 2,
          'dy': 2,
          'dw': 8,
          'dh': 4,
          'hasSrc': false,
          'smoothing': false,
        },
      ], images: images);
      expect(_ch(five, 2, 4, 0), 255);
      expect(_ch(five, 9, 4, 2), 255);
      expect(_alpha(five, 10, 4), 0);

      final smooth = _render(12, 4, [
        {
          'op': 'drawImage',
          'kind': 'image',
          'src': 'img.png',
          'dx': 0,
          'dy': 0,
          'dw': 8,
          'dh': 4,
          'hasSrc': false,
          'smoothing': true,
        },
      ], images: images);
      expect(_ch(smooth, 3, 2, 0), inInclusiveRange(40, 220));
      expect(_ch(smooth, 3, 2, 2), inInclusiveRange(40, 220));

      final nine = _render(12, 12, [
        {
          'op': 'drawImage',
          'kind': 'image',
          'src': 'img.png',
          'hasSrc': true,
          'sx': 1,
          'sy': 0,
          'sw': 1,
          'sh': 1,
          'dx': 4,
          'dy': 4,
          'dw': 4,
          'dh': 4,
          'smoothing': false,
        },
      ], images: images);
      expect(_ch(nine, 5, 5, 2), 255);
      expect(_ch(nine, 5, 5, 0), 0);

      final nested = _render(10, 10, [
        {
          'op': 'drawImage',
          'kind': 'canvas',
          'width': 2,
          'height': 2,
          'commands': [
            {
              'op': 'fillRect',
              'x': 0,
              'y': 0,
              'w': 2,
              'h': 2,
              'fill': '#00ff00',
            },
          ],
          'dx': 2,
          'dy': 2,
          'dw': 6,
          'dh': 6,
          'hasSrc': false,
        },
      ]);
      expect(_ch(nested, 4, 4, 1), 255);
      expect(_alpha(nested, 9, 9), 0);
    });

    test('putImageData, getImageData, readPixels and snapshots', () {
      final bytes = Uint8List.fromList([
        255, 0, 0, 255,
        0, 255, 0, 255,
        0, 0, 255, 255,
        255, 255, 255, 255,
      ]);
      final controller = SoftwareCanvasController(width: 6, height: 6);
      controller.renderCommands([
        {
          'op': 'putImageData',
          'x': 1,
          'y': 1,
          'w': 2,
          'h': 2,
          'encoding': 'base64',
          'data': base64Encode(bytes),
        },
      ]);
      expect(_ch(controller.buffer, 1, 1, 0), 255);
      expect(_ch(controller.buffer, 2, 1, 1), 255);
      expect(_ch(controller.buffer, 1, 2, 2), 255);

      final data = controller.getImageData(1, 1, 2, 2);
      expect(data.width, 2);
      expect(data.data[0], 255);
      expect(data.data[4], 0);
      expect(data.data[5], 255);

      final patch = SoftwareImageData(1, 1, Uint8List.fromList([0, 0, 255, 255]));
      controller.putImageData(patch, 4, 4);
      expect(_ch(controller.buffer, 4, 4, 2), 255);

      final internal = controller.getImageData(0, 0, 2, 2);
      expect(internal.data[0], 0);
      controller.putImageData(SoftwareImageData(1, 1, Uint8List.fromList([1, 2, 3, 255])), 0, 0);
      expect(controller.getImageData(0, 0, 1, 1).data.sublist(0, 4), [1, 2, 3, 255]);

      final topDown = controller.readPixels(1, 1, 2, 2);
      expect(topDown[0], 255); // top-left red
      final bottomUp = controller.readPixels(1, 1, 2, 2, flipY: true);
      expect(bottomUp[0], 0); // bottom-left blue
      expect(bottomUp[2], 255);

      final snap = controller.snapshot();
      controller.renderCommands([]);
      expect(snap.data[0], 1);
      expect(controller.buffer.data.every((v) => v == 0), isTrue);
    });

    test('controller manager keeps per-box surfaces', () {
      final manager = SoftwareCanvasManager();
      manager.renderCommands(7, 8, 8, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 8,
          'h': 8,
          'fill': '#ff0000',
        },
      ]);
      manager.renderCommands(8, 8, 8, [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 8,
          'h': 8,
          'fill': '#0000ff',
        },
      ]);
      expect(manager.getImageData(7, 0, 0, 1, 1)!.data[0], 255);
      expect(manager.getImageData(8, 0, 0, 1, 1)!.data[2], 255);
      expect(manager.snapshot(7)!.getPixel(0, 0).r, 1.0);
      expect(manager.controller(9), isNull);
      manager.clear();
      expect(manager.boxIds.isEmpty, isTrue);
    });
  });

  group('Clips, transforms, shadows and text', () {
    test('clip path/rect, transforms, save/restore', () {
      final clipped = _render(20, 20, [
        {
          'op': 'clip',
          'path': [
            ['M', 4, 4],
            ['L', 16, 4],
            ['L', 16, 16],
            ['L', 4, 16],
            ['Z'],
          ],
        },
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 20,
          'h': 20,
          'fill': '#ffffff',
        },
      ]);
      expect(_alpha(clipped, 10, 10), 255);
      expect(_alpha(clipped, 1, 1), 0);

      final clipRect = _render(10, 10, [
        {'op': 'clipRect', 'x': 2, 'y': 2, 'w': 4, 'h': 4},
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 10,
          'h': 10,
          'fill': '#ff0000',
        },
      ]);
      expect(_ch(clipRect, 3, 3, 0), 255);
      expect(_alpha(clipRect, 8, 8), 0);

      final transformed = _render(30, 30, [
        {'op': 'save'},
        {'op': 'translate', 'x': 5, 'y': 5},
        {'op': 'scale', 'x': 2, 'y': 2},
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 4,
          'h': 4,
          'fill': '#00ff00',
        },
        {'op': 'restore'},
        {
          'op': 'fillRect',
          'x': 0,
          'y': 20,
          'w': 5,
          'h': 5,
          'fill': '#0000ff',
        },
      ]);
      expect(_ch(transformed, 8, 8, 1), 255);
      expect(_alpha(transformed, 15, 15), 0);
      expect(_ch(transformed, 2, 22, 2), 255);

      final rotated = _render(24, 24, [
        {'op': 'translate', 'x': 12, 'y': 12},
        {'op': 'rotate', 'angle': 0.7853981633974483},
        {
          'op': 'fillRect',
          'x': -2,
          'y': -8,
          'w': 4,
          'h': 16,
          'fill': '#ff00ff',
        },
      ]);
      expect(_alpha(rotated, 12, 12), 255);
      expect(_alpha(rotated, 12, 2), 0);
    });

    test('shadow offset and blur approximation', () {
      final sharp = _render(20, 20, [
        {
          'op': 'fillRect',
          'x': 2,
          'y': 2,
          'w': 6,
          'h': 6,
          'fill': '#0000ff',
          'shadowColor': 'rgba(0,0,0,1)',
          'shadowOffsetX': 4,
          'shadowOffsetY': 4,
          'shadowBlur': 0,
        },
      ]);
      expect(_ch(sharp, 8, 8, 0), 0);
      expect(_alpha(sharp, 8, 8), 255);
      expect(_ch(sharp, 3, 3, 2), 255); // actual shape drawn above shadow

      final blurred = _render(24, 24, [
        {
          'op': 'fillRect',
          'x': 8,
          'y': 8,
          'w': 8,
          'h': 8,
          'fill': '#ffffff',
          'shadowColor': 'rgba(0,0,0,1)',
          'shadowOffsetX': 0,
          'shadowOffsetY': 0,
          'shadowBlur': 6,
        },
      ]);
      expect(_alpha(blurred, 8, 8), 255);
      expect(_alpha(blurred, 6, 12), inInclusiveRange(20, 200));
      expect(_ch(blurred, 12, 12, 0), 255);
    });

    test('bitmap fallback text and injected glyph callback', () {
      final text = _render(40, 24, [
        {
          'op': 'fillText',
          'text': 'HI',
          'x': 2,
          'y': 18,
          'font': '16px sans-serif',
          'fill': '#ff0000',
        },
      ]);
      var opaque = 0;
      for (var i = 3; i < text.data.length; i += 4) {
        if (text.data[i] > 200) opaque++;
      }
      expect(opaque, greaterThan(10));
      expect(text.data.any((v) => v > 200), isTrue);

      var calls = 0;
      final injected = _render(8, 8, [
        {
          'op': 'fillText',
          'text': 'A',
          'x': 0,
          'y': 8,
          'fill': '#00ff00',
        },
      ], textRasterizer: (raster, req) {
        calls++;
        expect(req.text, 'A');
        final glyph = PixelBuffer(2, 2);
        glyph.fill(const Rgba(0, 0, 1, 1));
        raster.compositeDeviceBuffer(glyph);
      });
      expect(calls, 1);
      expect(_ch(injected, 0, 0, 2), 255);
      expect(_alpha(injected, 1, 1), 255);
    });
  });

  group('Software WebGL executor', () {
    test('legacy webglClear/webglDraw recording uses NDC viewport', () {
      final gl = SoftwareWebGLContext(16, 16);
      gl.replayCommands([
        {
          'op': 'webglClear',
          'color': [0.2, 0.4, 0.6, 1.0],
          'viewport': [0, 0, 16, 16],
          'width': 16,
          'height': 16,
        },
        {
          'op': 'webglDraw',
          'mode': 4,
          'vertices': [-1, -1, 1, -1, -1, 1],
          'color': [1.0, 0.0, 0.0, 1.0],
          'viewport': [0, 0, 16, 16],
          'width': 16,
          'height': 16,
        },
      ]);
      expect(_ch(gl.buffer, 2, 5, 0), 255);
      expect(_ch(gl.buffer, 2, 5, 1), 0);
      expect(_ch(gl.buffer, 13, 3, 2), greaterThan(140));
      expect(_ch(gl.buffer, 13, 3, 0), inInclusiveRange(40, 60));
    });

    test('GLSL uniform color and buffer-driven triangle', () {
      final gl = SoftwareWebGLContext(16, 16);
      final prog = _link(
        gl,
        'attribute vec2 a_pos; void main(){ gl_Position = vec4(a_pos, 0.0, 1.0); }',
        'precision mediump float; uniform vec4 u_color; void main(){ gl_FragColor = u_color; }',
      );
      gl.useProgram(prog);
      final loc = gl.getAttribLocation(prog, 'a_pos');
      expect(loc, 0);
      final uni = gl.getUniformLocation(prog, 'u_color');
      expect(uni, isNotNull);
      final buf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, buf);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([-1, -1, 1, -1, 0, 1]), SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(loc);
      gl.vertexAttribPointer(
          loc, 2, SoftwareWebGLContext.floatType, false, 0, 0);
      gl.viewport(0, 0, 16, 16);
      gl.clearColor(0, 0, 0, 1);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.uniform4f(uni, 0, 1, 0, 1);
      gl.drawArrays(SoftwareWebGLContext.triangles, 0, 3);
      final top = gl.readPixels(0, 0, 16, 16, flipY: true);
      expect(top[(8 * 16 + 8) * 4], 0);
      expect(top[(8 * 16 + 8) * 4 + 1], 255);
      expect(top[(0 * 16 + 0) * 4 + 1], 0);
    });

    test('varyings and vertex attributes interpolate colors', () {
      final gl = SoftwareWebGLContext(16, 16);
      final prog = _link(
        gl,
        '''
        attribute vec2 a_pos;
        attribute vec3 a_color;
        varying vec3 v_color;
        void main() {
          v_color = a_color;
          gl_Position = vec4(a_pos, 0.0, 1.0);
        }
        ''',
        '''
        precision mediump float;
        varying vec3 v_color;
        void main() { gl_FragColor = vec4(v_color, 1.0); }
        ''',
      );
      gl.useProgram(prog);
      final posLoc = gl.getAttribLocation(prog, 'a_pos');
      final colLoc = gl.getAttribLocation(prog, 'a_color');
      expect(posLoc, 0);
      expect(colLoc, 1);
      final posBuf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, posBuf);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([-1, -1, 1, -1, 0, 1]), SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(posLoc);
      gl.vertexAttribPointer(
          posLoc, 2, SoftwareWebGLContext.floatType, false, 0, 0);
      final colBuf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, colBuf);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([1, 0, 0, 0, 1, 0, 0, 0, 1]), SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(colLoc);
      gl.vertexAttribPointer(
          colLoc, 3, SoftwareWebGLContext.floatType, false, 0, 0);
      gl.clearColor(0, 0, 0, 1);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.drawArrays(SoftwareWebGLContext.triangles, 0, 3);
      final center = gl.readPixels(8, 8, 1, 1, flipY: true);
      // Triangle is top vertex blue + bottom left/right red/green: center is
      // an interpolation of all three.
      expect(center[0], greaterThan(20));
      expect(center[1], greaterThan(20));
      expect(center[2], greaterThan(20));
      expect(center[3], 255);
    });

    test('texture2D sampler and sampler uniform unit', () {
      final gl = SoftwareWebGLContext(8, 8);
      final tex = gl.createTexture();
      gl.bindTexture(SoftwareWebGLContext.texture2D, tex);
      final img = PixelBuffer(2, 2);
      img.setPixel(0, 0, const Rgba(1, 0, 0, 1));
      img.setPixel(1, 0, const Rgba(0, 1, 0, 1));
      img.setPixel(0, 1, const Rgba(0, 0, 1, 1));
      img.setPixel(1, 1, const Rgba(1, 1, 0, 1));
      gl.setTextureImage(tex, img);
      final prog = _link(
        gl,
        '''
        attribute vec2 a_pos;
        attribute vec2 a_uv;
        varying vec2 v_uv;
        void main() {
          v_uv = a_uv;
          gl_Position = vec4(a_pos, 0.0, 1.0);
        }
        ''',
        '''
        precision mediump float;
        uniform sampler2D u_tex;
        varying vec2 v_uv;
        void main() { gl_FragColor = texture2D(u_tex, v_uv); }
        ''',
      );
      gl.useProgram(prog);
      final posLoc = gl.getAttribLocation(prog, 'a_pos');
      final uvLoc = gl.getAttribLocation(prog, 'a_uv');
      final posBuf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, posBuf);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([-1, -1, 1, -1, 1, 1, -1, 1]),
          SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(posLoc);
      gl.vertexAttribPointer(
          posLoc, 2, SoftwareWebGLContext.floatType, false, 0, 0);
      final uvBuf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, uvBuf);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([0, 1, 1, 1, 1, 0, 0, 0]),
          SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(uvLoc);
      gl.vertexAttribPointer(
          uvLoc, 2, SoftwareWebGLContext.floatType, false, 0, 0);
      gl.uniform1i(gl.getUniformLocation(prog, 'u_tex'), 0);
      gl.clearColor(0, 0, 0, 1);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.drawArrays(SoftwareWebGLContext.triangleFan, 0, 4);
      final topLeft = gl.readPixels(1, 1, 1, 1, flipY: true);
      final topRight = gl.readPixels(6, 1, 1, 1, flipY: true);
      final bottomLeft = gl.readPixels(1, 6, 1, 1, flipY: true);
      expect(topLeft[0], 255);
      expect(topLeft[1], 0);
      expect(topRight[1], 255);
      expect(bottomLeft[2], 255);
    });

    test('depth test, viewport/scissor and blending', () {
      final gl = SoftwareWebGLContext(16, 16);
      final prog = _link(
        gl,
        'attribute vec2 a_pos; attribute float a_z; void main(){ gl_Position = vec4(a_pos, a_z, 1.0); }',
        'precision mediump float; uniform vec4 u_color; void main(){ gl_FragColor = u_color; }',
      );
      gl.useProgram(prog);
      final posLoc = gl.getAttribLocation(prog, 'a_pos');
      final zLoc = gl.getAttribLocation(prog, 'a_z');
      final posBuf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, posBuf);
      gl.bufferData(
          SoftwareWebGLContext.arrayBuffer,
          // Two full-screen-ish triangles at different depths would require two
          // binds; instead use vertexAttrib4f? Use per-vertex z and two draws
          // with the same topology by rewriting z buffer.
          Float32List.fromList([-1, -1, 1, -1, 0, 1]),
          SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(posLoc);
      gl.vertexAttribPointer(
          posLoc, 2, SoftwareWebGLContext.floatType, false, 0, 0);
      final zBuf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, zBuf);
      gl.enableVertexAttribArray(zLoc);
      gl.vertexAttribPointer(
          zLoc, 1, SoftwareWebGLContext.floatType, false, 0, 0);

      final colorLoc = gl.getUniformLocation(prog, 'u_color');
      gl.enable(SoftwareWebGLContext.depthTest);
      gl.depthFunc(SoftwareWebGLContext.lequal);
      gl.enable(SoftwareWebGLContext.blend);
      gl.blendFunc(
          SoftwareWebGLContext.srcAlpha, SoftwareWebGLContext.oneMinusSrcAlpha);
      gl.clearColor(0, 0, 0, 1);
      gl.clear(SoftwareWebGLContext.colorBufferBit |
          SoftwareWebGLContext.depthBufferBit);

      // Draw far red triangle, then near blue triangle; blue must win.
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([0.8, 0.8, 0.8]), SoftwareWebGLContext.staticDraw);
      gl.uniform4f(colorLoc, 1, 0, 0, 1);
      gl.drawArrays(SoftwareWebGLContext.triangles, 0, 3);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([0.2, 0.2, 0.2]), SoftwareWebGLContext.staticDraw);
      gl.uniform4f(colorLoc, 0, 0, 1, 1);
      gl.drawArrays(SoftwareWebGLContext.triangles, 0, 3);
      final px = gl.readPixels(7, 8, 1, 1, flipY: true);
      expect(px[2], 255);
      expect(px[0], 0);

      // Viewport restricts subsequent draws.
      gl.disable(SoftwareWebGLContext.depthTest);
      gl.viewport(4, 4, 8, 8);
      gl.clearColor(0, 0, 0, 1);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([0, 0, 0]), SoftwareWebGLContext.staticDraw);
      gl.uniform4f(colorLoc, 0, 1, 0, 1);
      gl.drawArrays(SoftwareWebGLContext.triangles, 0, 3);
      final inside = gl.readPixels(8, 8, 1, 1, flipY: true);
      final outside = gl.readPixels(1, 1, 1, 1, flipY: true);
      expect(inside[1], 255);
      expect(outside[1], 0);
    });

    test('uniform matrix4, drawElements and indexed quad', () {
      final gl = SoftwareWebGLContext(16, 16);
      final prog = _link(
        gl,
        'attribute vec2 a_pos; uniform mat4 u_mvp; void main(){ gl_Position = u_mvp * vec4(a_pos, 0.0, 1.0); }',
        'precision mediump float; uniform vec4 u_color; void main(){ gl_FragColor = u_color; }',
      );
      gl.useProgram(prog);
      final posLoc = gl.getAttribLocation(prog, 'a_pos');
      final posBuf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, posBuf);
      gl.bufferData(
          SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([-1, -1, 1, -1, 1, 1, -1, 1]),
          SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(posLoc);
      gl.vertexAttribPointer(
          posLoc, 2, SoftwareWebGLContext.floatType, false, 0, 0);
      final idxBuf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.elementArrayBuffer, idxBuf);
      gl.bufferData(SoftwareWebGLContext.elementArrayBuffer,
          Uint16List.fromList([0, 1, 2, 0, 2, 3]),
          SoftwareWebGLContext.staticDraw);
      final mvp = gl.getUniformLocation(prog, 'u_mvp');
      gl.uniformMatrix4fv(mvp, false, [
        0.5, 0, 0, 0,
        0, 0.5, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
      ]);
      gl.uniform4f(gl.getUniformLocation(prog, 'u_color'), 1, 1, 0, 1);
      gl.clearColor(0, 0, 0, 1);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.drawElements(
          SoftwareWebGLContext.triangles, 6, SoftwareWebGLContext.unsignedShort, 0);
      final center = gl.readPixels(8, 8, 1, 1, flipY: true);
      final corner = gl.readPixels(1, 1, 1, 1, flipY: true);
      expect(center[0], 255);
      expect(center[1], 255);
      expect(corner[0], 0);
    });

    test('unsupported GLSL logs and never crashes', () {
      final gl = SoftwareWebGLContext(8, 8);
      final bad = gl.createShader(SoftwareWebGLContext.vertexShader);
      gl.shaderSource(
          bad,
          'attribute vec2 a_pos; struct S { float x; }; void main(){ gl_Position = vec4(a_pos,0.0,1.0); }');
      gl.compileShader(bad);
      expect(gl.getShaderParameter(bad, SoftwareWebGLContext.compileStatus), isFalse);
      expect(gl.getShaderInfoLog(bad).toLowerCase(), contains('not supported'));
      expect(gl.logs.any((m) => m.toLowerCase().contains('not supported')), isTrue);

      final goodV = _compile(
          gl,
          SoftwareWebGLContext.vertexShader,
          'attribute vec2 a_pos; void main(){ gl_Position = vec4(a_pos,0.0,1.0); }');
      final badFrag = gl.createShader(SoftwareWebGLContext.fragmentShader);
      gl.shaderSource(
          badFrag,
          'precision mediump float; void main(){ gl_FragColor = mysteryBuiltin(vec4(1.0)); }');
      gl.compileShader(badFrag);
      final prog = gl.createProgram();
      gl.attachShader(prog, goodV);
      gl.attachShader(prog, badFrag);
      gl.linkProgram(prog);
      gl.useProgram(prog);
      final buf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, buf);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([-1, -1, 1, -1, 0, 1]),
          SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(0);
      gl.vertexAttribPointer(
          0, 2, SoftwareWebGLContext.floatType, false, 0, 0);
      expect(() => gl.drawArrays(SoftwareWebGLContext.triangles, 0, 3),
          returnsNormally);
      expect(gl.logs, isNotEmpty);
    });

    test('extended webgl command recording replay with readback', () {
      final logs = <String>[];
      final ctx = SoftwareWebGLContext(8, 8, onLog: logs.add);
      ctx.replayCommands([
        {'op': 'webglCreateShader', 'id': 11, 'type': SoftwareWebGLContext.vertexShader},
        {
          'op': 'webglShaderSource',
          'shader': 11,
          'source':
              'attribute vec2 a_pos; void main(){ gl_Position = vec4(a_pos,0.0,1.0); }',
        },
        {'op': 'webglCompileShader', 'shader': 11},
        {'op': 'webglCreateShader', 'id': 12, 'type': SoftwareWebGLContext.fragmentShader},
        {
          'op': 'webglShaderSource',
          'shader': 12,
          'source':
              'precision mediump float; uniform vec4 u_color; void main(){ gl_FragColor = u_color; }',
        },
        {'op': 'webglCompileShader', 'shader': 12},
        {'op': 'webglCreateProgram', 'id': 20},
        {'op': 'webglAttachShader', 'program': 20, 'shader': 11},
        {'op': 'webglAttachShader', 'program': 20, 'shader': 12},
        {'op': 'webglLinkProgram', 'program': 20},
        {'op': 'webglUseProgram', 'program': 20},
        {'op': 'webglCreateBuffer', 'id': 30},
        {'op': 'webglBindBuffer', 'target': SoftwareWebGLContext.arrayBuffer, 'buffer': 30},
        {
          'op': 'webglBufferData',
          'target': SoftwareWebGLContext.arrayBuffer,
          'data': [-1, -1, 1, -1, 0, 1],
          'usage': SoftwareWebGLContext.staticDraw,
        },
        {'op': 'webglEnableVertexAttribArray', 'index': 0},
        {
          'op': 'webglVertexAttribPointer',
          'index': 0,
          'size': 2,
          'type': SoftwareWebGLContext.floatType,
          'normalized': false,
          'stride': 0,
          'offset': 0,
        },
        {'op': 'webglViewport', 'x': 0, 'y': 0, 'w': 8, 'h': 8},
        {
          'op': 'webglClearColor',
          'color': [0, 0, 0, 1],
        },
        {
          'op': 'webglClear',
          'mask': SoftwareWebGLContext.colorBufferBit,
        },
        {
          'op': 'webglUniform4f',
          'program': 20,
          'name': 'u_color',
          'x': 1,
          'y': 0.5,
          'z': 0,
          'w': 1,
        },
        {
          'op': 'webglDrawArrays',
          'mode': SoftwareWebGLContext.triangles,
          'first': 0,
          'count': 3,
        },
        {
          'op': 'webglReadPixels',
          'x': 4,
          'y': 2,
          'w': 1,
          'h': 1,
          'flipY': true,
          'key': 'tri',
        },
      ]);
      expect(ctx.readbacks['tri']!.length, 4);
      expect(ctx.readbacks['tri']![0], 255);
      expect(ctx.readbacks['tri']![1], inInclusiveRange(120, 135));
      expect(logs, isEmpty);
    });

    test('texture filters, wrap modes, active units and mipmap omission', () {
      final logs = <String>[];
      final gl = SoftwareWebGLContext(8, 8, onLog: logs.add);
      PixelBuffer twoByTwo() {
        final img = PixelBuffer(2, 2);
        img.setPixel(0, 0, const Rgba(1, 0, 0, 1));
        img.setPixel(1, 0, const Rgba(0, 1, 0, 1));
        img.setPixel(0, 1, const Rgba(0, 0, 1, 1));
        img.setPixel(1, 1, const Rgba(1, 1, 0, 1));
        return img;
      }

      final tex0 = gl.createTexture();
      gl.activeTexture(SoftwareWebGLContext.texture0);
      gl.bindTexture(SoftwareWebGLContext.texture2D, tex0);
      gl.texImage2D(SoftwareWebGLContext.texture2D, 0, SoftwareWebGLContext.rgba,
          2, 2, 0, SoftwareWebGLContext.rgba,
          SoftwareWebGLContext.unsignedByte, Uint8List.fromList([
        255, 0, 0, 255, 0, 255, 0, 255,
        0, 0, 255, 255, 255, 255, 0, 255,
      ]));
      // Explicit nearest + repeat-wrap parameters.
      gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2800,
          SoftwareWebGLContext.nearest);
      gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2801,
          SoftwareWebGLContext.nearest);
      gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2802,
          SoftwareWebGLContext.repeat);
      gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2803,
          SoftwareWebGLContext.repeat);

      final tex1 = gl.createTexture();
      gl.activeTexture(SoftwareWebGLContext.texture0 + 1);
      gl.bindTexture(SoftwareWebGLContext.texture2D, tex1);
      gl.setTextureImage(tex1, twoByTwo());
      gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2800,
          SoftwareWebGLContext.linear);
      gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2801,
          SoftwareWebGLContext.linear);
      gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2802,
          SoftwareWebGLContext.clampToEdge);
      gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2803,
          SoftwareWebGLContext.clampToEdge);

      final prog = _link(
        gl,
        '''
        attribute vec2 a_pos;
        varying vec2 v_uv;
        void main() {
          v_uv = (a_pos * 0.5 + 0.5) * 2.0;
          gl_Position = vec4(a_pos, 0.0, 1.0);
        }
        ''',
        '''
        precision mediump float;
        uniform sampler2D u_tex0;
        uniform sampler2D u_tex1;
        uniform float u_mixUnit;
        varying vec2 v_uv;
        void main() {
          vec4 a = texture2D(u_tex0, v_uv);
          vec4 b = texture2D(u_tex1, v_uv);
          gl_FragColor = mix(a, b, u_mixUnit);
        }
        ''',
      );
      gl.useProgram(prog);
      final posLoc = gl.getAttribLocation(prog, 'a_pos');
      final buf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, buf);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([-1, -1, 1, -1, 1, 1, -1, 1]),
          SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(posLoc);
      gl.vertexAttribPointer(
          posLoc, 2, SoftwareWebGLContext.floatType, false, 0, 0);
      gl.uniform1i(gl.getUniformLocation(prog, 'u_tex0'), 0);
      gl.uniform1i(gl.getUniformLocation(prog, 'u_tex1'), 1);
      gl.uniform1f(gl.getUniformLocation(prog, 'u_mixUnit'), 0.0);
      gl.viewport(0, 0, 8, 8);
      gl.clearColor(0, 0, 0, 1);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.drawArrays(SoftwareWebGLContext.triangleFan, 0, 4);
      // At top-down pixel (1, 2), uv = (0.375, 1.375): repeat nearest wraps
      // v=2.75 -> row 0, column 0 => red.
      final repeatPixel = gl.readPixels(1, 2, 1, 1, flipY: true);
      expect(repeatPixel[0], 255);
      expect(repeatPixel[2], 0);

      // Switching to texture unit 1 (clamp + linear) returns a blended
      // sample for the same coordinates.
      gl.uniform1f(gl.getUniformLocation(prog, 'u_mixUnit'), 1.0);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.drawArrays(SoftwareWebGLContext.triangleFan, 0, 4);
      final unit1Pixel = gl.readPixels(1, 2, 1, 1, flipY: true);
      expect(unit1Pixel[2], isNot(equals(repeatPixel[2])));
      expect(unit1Pixel[3], 255);

      // Requesting a mipmap min filter logs the honest omission but keeps
      // sampling base level 0.
      gl.activeTexture(SoftwareWebGLContext.texture0);
      gl.bindTexture(SoftwareWebGLContext.texture2D, tex0);
      gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2801,
          SoftwareWebGLContext.linearMipmapLinear);
      gl.generateMipmap(SoftwareWebGLContext.texture2D);
      gl.uniform1f(gl.getUniformLocation(prog, 'u_mixUnit'), 0.0);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.drawArrays(SoftwareWebGLContext.triangleFan, 0, 4);
      expect(logs.any((m) => m.toLowerCase().contains('mipmap')), isTrue);

      // Malformed texture data is ignored rather than throwing.
      gl.texImage2D(SoftwareWebGLContext.texture2D, 0, SoftwareWebGLContext.rgba,
          4, 4, 0, SoftwareWebGLContext.rgba,
          SoftwareWebGLContext.unsignedByte, Uint8List.fromList([1, 2, 3]));
      expect(() => gl.drawArrays(SoftwareWebGLContext.triangleFan, 0, 4),
          returnsNormally);
    });

    test('for/while loops, break/continue and math builtins', () {
      final gl = SoftwareWebGLContext(8, 8);
      final prog = _link(
        gl,
        'attribute vec2 a_pos; void main(){ gl_Position = vec4(a_pos,0.0,1.0); }',
        '''
        precision mediump float;
        void main() {
          float acc = 0.0;
          for (int i = 0; i < 8; i++) {
            if (i == 2) continue;
            if (i == 7) break;
            acc += float(i);
          }
          vec2 n = normalize(vec2(3.0, 4.0));
          float d = dot(vec3(1.0, 2.0, 3.0), vec3(4.0, 5.0, 6.0));
          float cr = cross(vec3(1.0, 0.0, 0.0), vec3(0.0, 1.0, 0.0)).z;
          float v = mod(acc, 2.0) * 0.5;
          v += step(0.4, pow(2.0, 4.0) / 32.0) * 0.1;
          v = clamp(v, 0.0, 1.0);
          gl_FragColor = vec4(v, step(0.5, n.x), d > 30.0 ? cr : 0.0, 1.0);
        }
        ''',
      );
      gl.useProgram(prog);
      final loc = gl.getAttribLocation(prog, 'a_pos');
      final buf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, buf);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([-1, -1, 1, -1, 0, 1]),
          SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(loc);
      gl.vertexAttribPointer(loc, 2, SoftwareWebGLContext.floatType, false, 0, 0);
      gl.clearColor(0, 0, 0, 1);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.drawArrays(SoftwareWebGLContext.triangles, 0, 3);
      final px = gl.readPixels(4, 6, 1, 1, flipY: true);
      // acc = 0+1+3+4+5+6 = 19 -> mod 2 = 1 -> 0.5; +0.1 step = 0.6.
      expect(px[0], inInclusiveRange(145, 165));
      expect(px[1], 255);
      expect(px[2], 255);
      expect(px[3], 255);

      // Bounded loop: huge iteration count logs and skips instead of hanging.
      final logs = <String>[];
      final bounded = SoftwareWebGLContext(4, 4, onLog: logs.add);
      final badProg = _link(
        bounded,
        'attribute vec2 a_pos; void main(){ gl_Position = vec4(a_pos,0.0,1.0); }',
        'precision mediump float; void main(){ float s=0.0; for (int i=0;i<1000000;i++){ s+=1.0; } gl_FragColor=vec4(s); }',
      );
      bounded.useProgram(badProg);
      final p2 = bounded.getAttribLocation(badProg, 'a_pos');
      final b2 = bounded.createBuffer();
      bounded.bindBuffer(SoftwareWebGLContext.arrayBuffer, b2);
      bounded.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([-1, -1, 1, -1, 0, 1]),
          SoftwareWebGLContext.staticDraw);
      bounded.enableVertexAttribArray(p2);
      bounded.vertexAttribPointer(
          p2, 2, SoftwareWebGLContext.floatType, false, 0, 0);
      expect(() => bounded.drawArrays(SoftwareWebGLContext.triangles, 0, 3),
          returnsNormally);
      expect(
          logs.any((m) => m.toLowerCase().contains('limit') ||
              m.toLowerCase().contains('iteration')),
          isTrue);
    });

    test('framebuffer texture/renderbuffer attach and readPixels', () {
      final gl = SoftwareWebGLContext(8, 8);
      final prog = _link(
        gl,
        'attribute vec2 a_pos; void main(){ gl_Position = vec4(a_pos,0.0,1.0); }',
        'precision mediump float; uniform vec4 u_c; void main(){ gl_FragColor = u_c; }',
      );
      gl.useProgram(prog);
      final posLoc = gl.getAttribLocation(prog, 'a_pos');
      final buf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, buf);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([-1, -1, 1, -1, 0, 1]),
          SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(posLoc);
      gl.vertexAttribPointer(
          posLoc, 2, SoftwareWebGLContext.floatType, false, 0, 0);

      // Default target cleared red.
      gl.clearColor(1, 0, 0, 1);
      gl.clear(SoftwareWebGLContext.colorBufferBit);

      final tex = gl.createTexture();
      gl.bindTexture(SoftwareWebGLContext.texture2D, tex);
      gl.texImage2D(SoftwareWebGLContext.texture2D, 0, SoftwareWebGLContext.rgba,
          8, 8, 0, SoftwareWebGLContext.rgba,
          SoftwareWebGLContext.unsignedByte, null);
      final fbo = gl.createFramebuffer();
      gl.bindFramebuffer(SoftwareWebGLContext.framebuffer, fbo);
      gl.framebufferTexture2D(
          SoftwareWebGLContext.framebuffer,
          SoftwareWebGLContext.colorAttachment0,
          SoftwareWebGLContext.texture2D,
          tex,
          0);
      expect(
          gl.checkFramebufferStatus(SoftwareWebGLContext.framebuffer),
          SoftwareWebGLContext.framebufferComplete);
      gl.viewport(0, 0, 8, 8);
      gl.clearColor(0, 0, 0, 1);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.uniform4f(gl.getUniformLocation(prog, 'u_c'), 0, 0, 1, 1);
      gl.drawArrays(SoftwareWebGLContext.triangles, 0, 3);
      final fboPx = gl.readPixels(4, 6, 1, 1, flipY: true);
      expect(fboPx[2], 255);
      expect(fboPx[0], 0);
      expect(fboPx[3], 255);

      // Default framebuffer was not touched by the FBO draw.
      gl.bindFramebuffer(SoftwareWebGLContext.framebuffer, 0);
      final defaultPx = gl.readPixels(4, 6, 1, 1, flipY: true);
      expect(defaultPx[0], 255);
      expect(defaultPx[2], 0);

      // Renderbuffer color attachment path.
      final rb = gl.createRenderbuffer();
      gl.bindRenderbuffer(SoftwareWebGLContext.renderbuffer, rb);
      gl.renderbufferStorage(SoftwareWebGLContext.renderbuffer,
          SoftwareWebGLContext.rgba, 8, 8);
      final fbo2 = gl.createFramebuffer();
      gl.bindFramebuffer(SoftwareWebGLContext.framebuffer, fbo2);
      gl.framebufferRenderbuffer(
          SoftwareWebGLContext.framebuffer,
          SoftwareWebGLContext.colorAttachment0,
          SoftwareWebGLContext.renderbuffer,
          rb);
      expect(
          gl.checkFramebufferStatus(SoftwareWebGLContext.framebuffer),
          SoftwareWebGLContext.framebufferComplete);
      gl.clearColor(0, 0, 0, 1);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.uniform4f(gl.getUniformLocation(prog, 'u_c'), 0, 1, 0, 1);
      gl.drawArrays(SoftwareWebGLContext.triangles, 0, 3);
      final rbPx = gl.readPixels(4, 6, 1, 1, flipY: true);
      expect(rbPx[1], 255);
      expect(rbPx[0], 0);

      // FBO commands replay.
      final ctx = SoftwareWebGLContext(4, 4);
      ctx.replayCommands([
        {'op': 'webglCreateFramebuffer', 'id': 50},
        {'op': 'webglBindFramebuffer', 'target': SoftwareWebGLContext.framebuffer, 'framebuffer': 50},
        {'op': 'webglCreateRenderbuffer', 'id': 51},
        {'op': 'webglBindRenderbuffer', 'target': SoftwareWebGLContext.renderbuffer, 'renderbuffer': 51},
        {
          'op': 'webglRenderbufferStorage',
          'target': SoftwareWebGLContext.renderbuffer,
          'width': 4,
          'height': 4,
        },
        {
          'op': 'webglFramebufferRenderbuffer',
          'target': SoftwareWebGLContext.framebuffer,
          'attachment': SoftwareWebGLContext.colorAttachment0,
          'renderbuffer': 51,
        },
        {
          'op': 'webglCheckFramebufferStatus',
          'target': SoftwareWebGLContext.framebuffer,
          'key': 'status',
        },
        {
          'op': 'webglClearColor',
          'color': [0, 1, 0, 1],
        },
        {'op': 'webglClear', 'mask': SoftwareWebGLContext.colorBufferBit},
        {
          'op': 'webglReadPixels',
          'x': 1,
          'y': 1,
          'w': 1,
          'h': 1,
          'key': 'fbo',
        },
      ]);
      expect(ctx.framebufferStatus['status'],
          SoftwareWebGLContext.framebufferComplete);
      expect(ctx.readbacks['fbo']![1], 255);
    });

    test('drawElements uint8/uint16/uint32, culling and near clipping', () {
      final gl = SoftwareWebGLContext(16, 16);
      final prog = _link(
        gl,
        'attribute vec2 a_pos; void main(){ gl_Position = vec4(a_pos,0.0,1.0); }',
        'precision mediump float; void main(){ gl_FragColor = vec4(1.0, 0.0, 0.0, 1.0); }',
      );
      gl.useProgram(prog);
      final pos = gl.getAttribLocation(prog, 'a_pos');
      final vb = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, vb);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([-1, -1, 1, -1, 1, 1, -1, 1]),
          SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(pos);
      gl.vertexAttribPointer(pos, 2, SoftwareWebGLContext.floatType, false, 0, 0);
      final ib = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.elementArrayBuffer, ib);
      gl.clearColor(0, 0, 0, 1);

      void drawQuad(int type, Object indices) {
        gl.bufferData(
            SoftwareWebGLContext.elementArrayBuffer, indices, SoftwareWebGLContext.staticDraw);
        gl.clear(SoftwareWebGLContext.colorBufferBit);
        gl.drawElements(SoftwareWebGLContext.triangles, 6, type, 0);
        final px = gl.readPixels(8, 8, 1, 1, flipY: true);
        expect(px[0], 255, reason: 'index type $type');
      }

      drawQuad(SoftwareWebGLContext.unsignedByte,
          Uint8List.fromList([0, 1, 2, 0, 2, 3]));
      drawQuad(SoftwareWebGLContext.unsignedShort,
          Uint16List.fromList([0, 1, 2, 0, 2, 3]));
      drawQuad(SoftwareWebGLContext.unsignedInt,
          Uint32List.fromList([0, 1, 2, 0, 2, 3]));

      // Invalid index type logs and skips.
      gl.drawElements(SoftwareWebGLContext.triangles, 6, SoftwareWebGLContext.floatType, 0);
      expect(gl.logs.any((m) => m.contains('index type')), isTrue);

      // Culling: CCW front triangle kept with cull back, dropped after frontFace(cw).
      gl.disableVertexAttribArray(pos);
      final triBuf = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, triBuf);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([-1, -1, 1, -1, 0, 1]),
          SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(pos);
      gl.vertexAttribPointer(pos, 2, SoftwareWebGLContext.floatType, false, 0, 0);
      gl.enable(SoftwareWebGLContext.cullFaceCap);
      gl.cullFace(SoftwareWebGLContext.back);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.drawArrays(SoftwareWebGLContext.triangles, 0, 3);
      expect(gl.readPixels(8, 12, 1, 1, flipY: true)[0], 255);
      gl.frontFace(SoftwareWebGLContext.cw);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.drawArrays(SoftwareWebGLContext.triangles, 0, 3);
      expect(gl.readPixels(8, 12, 1, 1, flipY: true)[0], 0);
      gl.frontFace(SoftwareWebGLContext.ccw);
      gl.disable(SoftwareWebGLContext.cullFaceCap);

      // Near-plane clipping: triangle with one vertex behind the near plane
      // is clipped instead of dropped or wrapped.
      final clipProg = _link(
        gl,
        'attribute vec3 a_pos; void main(){ gl_Position = vec4(a_pos, 1.0); }',
        'precision mediump float; void main(){ gl_FragColor = vec4(0.0, 1.0, 0.0, 1.0); }',
      );
      gl.useProgram(clipProg);
      final cp = gl.getAttribLocation(clipProg, 'a_pos');
      final cb = gl.createBuffer();
      gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, cb);
      gl.bufferData(SoftwareWebGLContext.arrayBuffer,
          Float32List.fromList([-1, -1, 0, 1, -1, 0, 0, 1, -2]),
          SoftwareWebGLContext.staticDraw);
      gl.enableVertexAttribArray(cp);
      gl.vertexAttribPointer(cp, 3, SoftwareWebGLContext.floatType, false, 0, 0);
      gl.clear(SoftwareWebGLContext.colorBufferBit);
      gl.drawArrays(SoftwareWebGLContext.triangles, 0, 3);
      // Clipped triangle occupies the lower half; upper half stays clear.
      expect(gl.readPixels(8, 12, 1, 1, flipY: true)[1], 255);
      expect(gl.readPixels(8, 2, 1, 1, flipY: true)[1], 0);
    });
  });

  group('Software WebGPU surface and painter integration', () {
    test('render pass clear + colored triangle draw + depth', () {
      final gpu = SoftwareWebGpuSurface(12, 12);
      gpu.replayCommands([
        {
          'op': 'webgpuRenderPass',
          'clear': [0.1, 0.2, 0.3, 1.0],
          'viewport': [0, 0, 12, 12],
          'draws': [
            {
              'mode': 'triangle-list',
              'vertices': [-1, -1, 1, -1, 0, 1],
              'color': [1, 0, 0, 1],
            },
          ],
        },
      ]);
      expect(_ch(gpu.buffer, 11, 1, 0), inInclusiveRange(20, 35));
      expect(_ch(gpu.buffer, 6, 8, 0), 255);
      expect(_ch(gpu.buffer, 6, 8, 1), 0);

      final depthGpu = SoftwareWebGpuSurface(8, 8);
      depthGpu.replayCommands([
        {'op': 'webgpuClear', 'color': [0, 0, 0, 1]},
        {
          'op': 'webgpuDraw',
          'depthTest': true,
          'blend': false,
          'vertices': [
            {'x': -1, 'y': -1, 'z': 0.8},
            {'x': 1, 'y': -1, 'z': 0.8},
            {'x': 0, 'y': 1, 'z': 0.8},
          ],
          'color': [1, 0, 0, 1],
        },
        {
          'op': 'webgpuDraw',
          'depthTest': true,
          'blend': false,
          'vertices': [
            {'x': -1, 'y': -1, 'z': 0.2},
            {'x': 1, 'y': -1, 'z': 0.2},
            {'x': 0, 'y': 1, 'z': 0.2},
          ],
          'color': [0, 0, 1, 1],
        },
      ]);
      final p = depthGpu.buffer.getPixel(4, 5);
      expect(p.blue8, 255);
      expect(p.red8, 0);

      final unknown = SoftwareWebGpuSurface(4, 4);
      unknown.replayCommand({'op': 'webgpuComputePassUnsupported'});
      expect(unknown.logs, isNotEmpty);
    });

    test('paintCanvasCommands still paints and exposes software frames', () {
      final commands = [
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 8,
          'h': 8,
          'fill': '#ff0000',
        },
      ];
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder, const ui.Rect.fromLTWH(0, 0, 8, 8));
      PixelBuffer? frame;
      paintCanvasCommands(
        canvas,
        const ui.Rect.fromLTWH(0, 0, 8, 8),
        commands,
        onSoftwareFrame: (buffer) => frame = buffer,
      );
      final picture = recorder.endRecording();
      picture.dispose();
      expect(frame, isNotNull);
      expect(_ch(frame!, 4, 4, 0), 255);
      expect(_ch(frame!, 4, 4, 3), 255);
    });

    test('async Flutter TextPainter adapter composites glyph pixels', () async {
      final frame = await rasterizeCanvasCommandsWithFlutterText(
        64,
        24,
        [
          {
            'op': 'fillText',
            'text': 'Hello',
            'x': 2,
            'y': 18,
            'font': '16px sans-serif',
            'fill': '#ff0000',
          },
        ],
      );
      var painted = 0;
      for (var y = 0; y < frame.height; y++) {
        for (var x = 0; x < frame.width; x++) {
          if (frame.getPixel(x, y).a > 0.1) painted++;
        }
      }
      expect(painted, greaterThan(5));
    });
  });

  group('WGSL subset and WebGPU execution', () {
    const simpleRed = '''
      @vertex fn vs(@location(0) pos: vec2<f32>) -> @builtin(position) vec4<f32> {
        return vec4<f32>(pos, 0.0, 1.0);
      }
      @fragment fn fs() -> @location(0) vec4<f32> {
        return vec4<f32>(1.0, 0.0, 0.0, 1.0);
      }
    ''';

    test('WGSL vertex/fragment triangle renders and reads back', () {
      final logs = <String>[];
      final gpu = SoftwareWebGpuSurface(8, 8, onLog: logs.add);
      gpu.replayCommands([
        {
          'op': 'webgpuRenderPass',
          'clear': [0, 0, 0, 1],
          'viewport': [0, 0, 8, 8],
          'draws': [
            {
              'op': 'webgpuDraw',
              'wgsl': simpleRed,
              'mode': 'triangle-list',
              'vertices': [-1, -1, 1, -1, 0, 1],
              'blend': false,
            },
          ],
        },
        {'op': 'webgpuCopyTextureToBuffer', 'x': 0, 'y': 0, 'w': 8, 'h': 8, 'key': 'tri'},
      ]);
      final center = gpu.buffer.getPixel(4, 7);
      expect(center.red8, 255);
      expect(center.green8, 0);
      expect(gpu.buffer.getPixel(0, 0).red8, 0);
      expect(gpu.readbacks['tri']!.length, 8 * 8 * 4);
      expect(gpu.readbacks['tri']![(7 * 8 + 4) * 4], 255);
      final one = gpu.copyTextureToBuffer(4, 7, 1, 1);
      expect(one.length, 4);
      expect(one[0], 255);
      expect(logs, isEmpty);
    });

    test('WGSL struct varyings and location vertex buffers interpolate', () {
      final gpu = SoftwareWebGpuSurface(16, 16);
      gpu.replayCommands([
        {
          'op': 'webgpuDraw',
          'wgsl': '''
            struct VOut {
              @builtin(position) pos: vec4<f32>,
              @location(0) color: vec4<f32>,
            };
            @vertex fn vs(@location(0) pos: vec2<f32>, @location(1) color: vec4<f32>) -> VOut {
              var o: VOut;
              o.pos = vec4<f32>(pos, 0.0, 1.0);
              o.color = color;
              return o;
            }
            @fragment fn fs(@location(0) color: vec4<f32>) -> @location(0) vec4<f32> {
              return color;
            }
          ''',
          'mode': 'triangle-list',
          'blend': false,
          'vertexBuffers': [
            {
              'data': [-1, -1, 1, -1, 0, 1],
              'attributes': [
                {'location': 0, 'offset': 0, 'components': 2}
              ],
            },
            {
              'data': [1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, 1],
              'attributes': [
                {'location': 1, 'offset': 0, 'components': 4}
              ],
            },
          ],
        },
      ]);
      final p = gpu.buffer.getPixel(8, 8);
      expect(p.red8, greaterThan(20));
      expect(p.green8, greaterThan(20));
      expect(p.blue8, greaterThan(20));
      expect(p.alpha8, 255);
      expect(gpu.logs, isEmpty);
    });

    test('WGSL uniform, for-loop, swizzle and matrix constructors', () {
      final gpu = SoftwareWebGpuSurface(16, 16);
      gpu.replayCommands([
        {'op': 'webgpuClear', 'color': [0, 0, 0, 1]},
        {
          'op': 'webgpuDraw',
          'blend': false,
          'wgsl': '''
            var<uniform> u_color: vec4<f32>;
            @vertex fn vs(@location(0) pos: vec2<f32>) -> @builtin(position) vec4<f32> {
              let p = (pos * 0.5).xy;
              return vec4<f32>(p, 0.0, 1.0);
            }
            @fragment fn fs() -> @location(0) vec4<f32> {
              var sum: f32 = 0.0;
              for (var i: i32 = 0; i < 4; i++) {
                sum = sum + 0.1;
              }
              let m = mat2x2<f32>(1.0, 0.0, 0.0, 1.0);
              let q = m * vec2<f32>(0.25, 0.25);
              let k = sum + q.x - 0.25;
              return vec4<f32>(u_color.rgb * k, 1.0);
            }
          ''',
          'vertices': [-1, -1, 1, -1, 0, 1],
          'uniforms': {
            'u_color': [1, 1, 1, 1]
          },
        },
      ]);
      final p = gpu.buffer.getPixel(8, 9);
      expect(p.red8, inInclusiveRange(94, 110));
      expect(p.green8, inInclusiveRange(94, 110));
      expect(p.blue8, inInclusiveRange(94, 110));
      expect(p.alpha8, 255);
      expect(gpu.logs, isEmpty);
    });

    test('WGSL pipeline reuse, uniforms and depth test', () {
      final logs = <String>[];
      final gpu = SoftwareWebGpuSurface(8, 8, onLog: logs.add);
      gpu.replayCommands([
        {
          'op': 'webgpuSetPipeline',
          'wgsl': '''
            var<uniform> u_color: vec4<f32>;
            var<uniform> u_z: f32;
            @vertex fn vs(@location(0) pos: vec2<f32>) -> @builtin(position) vec4<f32> {
              return vec4<f32>(pos, u_z, 1.0);
            }
            @fragment fn fs() -> @location(0) vec4<f32> {
              return u_color;
            }
          ''',
          'vertexBuffers': [
            [-1, -1, 1, -1, 0, 1]
          ],
          'mode': 'triangle-list',
          'blend': false,
          'depthTest': true,
        },
        {'op': 'webgpuClear', 'color': [0, 0, 0, 1]},
        {
          'op': 'webgpuDraw',
          'uniforms': {
            'u_color': [1, 0, 0, 1],
            'u_z': 0.8
          }
        },
        {
          'op': 'webgpuDraw',
          'uniforms': {
            'u_color': [0, 0, 1, 1],
            'u_z': 0.2
          }
        },
        {
          'op': 'webgpuDraw',
          'uniforms': {
            'u_color': [1, 0, 0, 1],
            'u_z': 0.9
          }
        },
      ]);
      final p = gpu.buffer.getPixel(4, 5);
      expect(p.blue8, 255);
      expect(p.red8, 0);
      expect(logs, isEmpty);
    });

    test('WGSL textureSample, indexed quad and nearest clamp sampler', () {
      final gpu = SoftwareWebGpuSurface(8, 8);
      gpu.replayCommands([
        {'op': 'webgpuClear', 'color': [0, 0, 0, 1]},
        {
          'op': 'webgpuDraw',
          'mode': 'triangle-list',
          'blend': false,
          'wgsl': '''
            struct VOut {
              @builtin(position) pos: vec4<f32>,
              @location(0) uv: vec2<f32>,
            };
            @group(0) @binding(0) var tex: texture_2d<f32>;
            @group(0) @binding(1) var samp: sampler;
            @vertex fn vs(@location(0) pos: vec2<f32>, @location(1) uv: vec2<f32>) -> VOut {
              var o: VOut;
              o.pos = vec4<f32>(pos, 0.0, 1.0);
              o.uv = uv;
              return o;
            }
            @fragment fn fs(@location(0) uv: vec2<f32>) -> @location(0) vec4<f32> {
              return textureSample(tex, samp, uv);
            }
          ''',
          'vertexBuffers': [
            {
              'data': [-1, -1, 1, -1, 1, 1, -1, 1],
              'attributes': [
                {'location': 0, 'offset': 0, 'components': 2}
              ],
            },
            {
              'data': [0, 1, 1, 1, 1, 0, 0, 0],
              'attributes': [
                {'location': 1, 'offset': 0, 'components': 2}
              ],
            },
          ],
          'indices': [0, 1, 2, 0, 2, 3],
          'texture': {
            'width': 2,
            'height': 2,
            'data': [
              255, 0, 0, 255, 0, 255, 0, 255,
              0, 0, 255, 255, 255, 255, 0, 255,
            ],
          },
          'sampler': {
            'filter': 'nearest',
            'wrapS': 'clamp',
            'wrapT': 'clamp',
          },
        },
      ]);
      final topLeft = gpu.buffer.getPixel(1, 1);
      final topRight = gpu.buffer.getPixel(6, 1);
      final bottomLeft = gpu.buffer.getPixel(1, 6);
      expect(topLeft.red8, 255);
      expect(topLeft.green8, 0);
      expect(topRight.green8, 255);
      expect(bottomLeft.blue8, 255);
      expect(gpu.logs, isEmpty);
    });

    test('WGSL triangle-strip loadOp load and readback', () {
      final gpu = SoftwareWebGpuSurface(8, 8);
      gpu.replayCommands([
        {
          'op': 'webgpuSetPipeline',
          'wgsl': simpleRed,
          'mode': 'triangle-strip',
          'blend': false,
          'vertexBuffers': [
            [-0.5, -0.5, 0.5, -0.5, -0.5, 0.5, 0.5, 0.5]
          ],
        },
        {
          'op': 'webgpuRenderPass',
          'loadOp': 'clear',
          'clear': [0, 0, 1, 1],
        },
        {
          'op': 'webgpuRenderPass',
          'loadOp': 'load',
          'draws': [
            {'op': 'webgpuDraw'}
          ],
        },
        {
          'op': 'webgpuCopyTextureToBuffer',
          'x': 0,
          'y': 0,
          'w': 8,
          'h': 8,
          'key': 'strip',
        },
        {
          'op': 'webgpuReadPixels',
          'x': 3,
          'y': 3,
          'w': 2,
          'h': 2,
          'key': 'center',
          'flipY': true,
        },
      ]);
      final center = gpu.buffer.getPixel(4, 4);
      expect(center.red8, 255);
      expect(center.blue8, 0);
      final corner = gpu.buffer.getPixel(0, 0);
      expect(corner.blue8, 255);
      expect(corner.red8, 0);
      final bytes = gpu.readbacks['strip']!;
      expect(bytes.length, 8 * 8 * 4);
      expect(bytes[(4 * 8 + 4) * 4], 255);
      expect(bytes[(4 * 8 + 4) * 4 + 2], 0);
      expect(bytes[2], 255);
      expect(gpu.readbacks['center']!.length, 16);
      expect(gpu.lastReadPixels!.length, 16);
    });

    test('malformed/unsupported WGSL logs errors and never crashes', () {
      final logs = <String>[];
      final bad = WgslShaderModule.compile(
        '@vertex fn vs(@location(0) pos: vec2<f32>) -> @builtin(position) vec4<f32> { return vec4<f32>(pos, 0.0, 1.0; }',
        onLog: logs.add,
      );
      expect(bad.compiled, isFalse);
      expect(bad.error, isNotNull);
      expect(logs.join(' ').toLowerCase(), contains('wgsl'));
      final badArray = WgslShaderModule.compile('''
        @fragment fn fs() -> @location(0) vec4<f32> {
          var a: array<f32, 2>;
          return vec4<f32>(1.0);
        }
      ''');
      expect(badArray.compiled, isFalse);
      expect(badArray.error!.toLowerCase(), contains('array'));

      final surfaceLogs = <String>[];
      final gpu = SoftwareWebGpuSurface(4, 4, onLog: surfaceLogs.add);
      expect(
        () => gpu.replayCommands([
          {
            'op': 'webgpuSetPipeline',
            'wgsl': '@vertex fn vs() -> @builtin(position) vec4<f32> { return vec4<f32>(0.0); }',
          },
          {
            'op': 'webgpuDraw',
            'wgsl': 'not valid wgsl at all',
          },
          {'op': 'webgpuDraw'},
        ]),
        returnsNormally,
      );
      expect(surfaceLogs, isNotEmpty);
      expect(surfaceLogs.join(' ').toLowerCase(), contains('wgsl'));
    });
  });

  test('WebGL fragment for-loop and nearest clamp sampler smoke', () {
    final gl = SoftwareWebGLContext(8, 8);
    final tex = gl.createTexture();
    gl.bindTexture(SoftwareWebGLContext.texture2D, tex);
    final img = PixelBuffer(2, 2);
    img.setPixel(0, 0, const Rgba(1, 0, 0, 1));
    img.setPixel(1, 0, const Rgba(0, 1, 0, 1));
    img.setPixel(0, 1, const Rgba(0, 0, 1, 1));
    img.setPixel(1, 1, const Rgba(1, 1, 0, 1));
    gl.setTextureImage(tex, img);
    gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2800,
        SoftwareWebGLContext.nearest);
    gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2801,
        SoftwareWebGLContext.nearest);
    gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2802,
        SoftwareWebGLContext.clampToEdge);
    gl.texParameteri(SoftwareWebGLContext.texture2D, 0x2803,
        SoftwareWebGLContext.clampToEdge);
    final prog = _link(
      gl,
      '''
      attribute vec2 a_pos;
      attribute vec2 a_uv;
      varying vec2 v_uv;
      void main() {
        v_uv = a_uv;
        gl_Position = vec4(a_pos, 0.0, 1.0);
      }
      ''',
      '''
      precision mediump float;
      uniform sampler2D u_tex;
      varying vec2 v_uv;
      void main() {
        vec4 acc = vec4(0.0);
        for (int i = 0; i < 3; i++) {
          acc += vec4(0.0);
        }
        gl_FragColor = texture2D(u_tex, v_uv) + acc;
      }
      ''',
    );
    gl.useProgram(prog);
    final posLoc = gl.getAttribLocation(prog, 'a_pos');
    final uvLoc = gl.getAttribLocation(prog, 'a_uv');
    final posBuf = gl.createBuffer();
    gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, posBuf);
    gl.bufferData(SoftwareWebGLContext.arrayBuffer,
        Float32List.fromList([-1, -1, 1, -1, 1, 1, -1, 1]),
        SoftwareWebGLContext.staticDraw);
    gl.enableVertexAttribArray(posLoc);
    gl.vertexAttribPointer(
        posLoc, 2, SoftwareWebGLContext.floatType, false, 0, 0);
    final uvBuf = gl.createBuffer();
    gl.bindBuffer(SoftwareWebGLContext.arrayBuffer, uvBuf);
    gl.bufferData(SoftwareWebGLContext.arrayBuffer,
        Float32List.fromList([2, 2, 2, 2, 2, 2, 2, 2]),
        SoftwareWebGLContext.staticDraw);
    gl.enableVertexAttribArray(uvLoc);
    gl.vertexAttribPointer(
        uvLoc, 2, SoftwareWebGLContext.floatType, false, 0, 0);
    gl.uniform1i(gl.getUniformLocation(prog, 'u_tex'), 0);
    gl.clearColor(0, 0, 0, 1);
    gl.clear(SoftwareWebGLContext.colorBufferBit);
    gl.drawArrays(SoftwareWebGLContext.triangleFan, 0, 4);
    final px = gl.readPixels(4, 4, 1, 1, flipY: true);
    expect(px[0], 255);
    expect(px[1], 255);
    expect(px[2], 0);
    expect(gl.logs.join(' ').toLowerCase(), isNot(contains('not supported')));
  });
}
