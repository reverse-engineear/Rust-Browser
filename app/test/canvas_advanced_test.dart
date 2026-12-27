import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/ui/canvas_painter.dart';

Future<Uint8List> _render(
  List<Map<String, dynamic>> commands, {
  int width = 40,
  int height = 40,
  double opacity = 1.0,
  Map<String, ui.Image> images = const {},
  String baseUrl = '',
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(
    recorder,
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
  );
  paintCanvasCommands(
    canvas,
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    commands,
    opacity: opacity,
    images: images,
    baseUrl: baseUrl,
  );
  final picture = recorder.endRecording();
  final image = picture.toImageSync(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  picture.dispose();
  return data!.buffer.asUint8List();
}

int _px(Uint8List rgba, int width, int x, int y, int channel) =>
    rgba[(y * width + x) * 4 + channel];

ui.Image _testImage(int width, int height, void Function(Canvas) draw) {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(
    recorder,
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
  );
  draw(canvas);
  final picture = recorder.endRecording();
  final image = picture.toImageSync(width, height);
  picture.dispose();
  return image;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Canvas 2D gradients and patterns', () {
    test('linear gradient fillRect interpolates between color stops', () async {
      final rgba = await _render([
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 40,
          'h': 40,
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
        }
      ]);
      expect(_px(rgba, 40, 0, 20, 0), greaterThan(220));
      expect(_px(rgba, 40, 0, 20, 2), lessThan(35));
      expect(_px(rgba, 40, 39, 20, 2), greaterThan(220));
      expect(_px(rgba, 40, 39, 20, 0), lessThan(35));
      final midRed = _px(rgba, 40, 20, 20, 0);
      final midBlue = _px(rgba, 40, 20, 20, 2);
      expect(midRed, inInclusiveRange(60, 200));
      expect(midBlue, inInclusiveRange(60, 200));
    });

    test('radial gradient fills center and outer stop', () async {
      final rgba = await _render([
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
        }
      ]);
      expect(_px(rgba, 40, 20, 20, 0), greaterThan(220));
      expect(_px(rgba, 40, 20, 20, 1), greaterThan(220));
      expect(_px(rgba, 40, 1, 1, 0), lessThan(30));
      expect(_px(rgba, 40, 1, 1, 1), lessThan(30));
    });

    test('pattern shader tiles cached image and falls back to color',
        () async {
      final tile = _testImage(2, 2, (c) {
        c.drawRect(const Rect.fromLTWH(0, 0, 2, 2),
            Paint()..color = const Color(0xFF00FF00));
      });
      final rgba = await _render(
        [
          {
            'op': 'fillRect',
            'x': 0,
            'y': 0,
            'w': 10,
            'h': 10,
            'fill': {
              'type': 'pattern',
              'repeat': 'repeat',
              'image': {
                'kind': 'image',
                'src': 'tile.png',
              },
            },
          },
        ],
        images: {'https://example.test/tile.png': tile},
        baseUrl: 'https://example.test/page',
      );
      expect(_px(rgba, 40, 5, 5, 1), greaterThan(220));
      expect(_px(rgba, 40, 5, 5, 0), lessThan(30));

      final fallback = await _render([
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 10,
          'h': 10,
          'fill': {
            'type': 'pattern',
            'repeat': 'repeat',
            'image': {'kind': 'image', 'src': 'missing.png'},
            'fallback': '#0000ff',
          },
        }
      ]);
      expect(_px(fallback, 40, 5, 5, 2), greaterThan(220));
      expect(_px(fallback, 40, 5, 5, 0), lessThan(30));
    });

    test('gradient applies to strokePath and alpha/opacity are honored',
        () async {
      final rgba = await _render([
        {
          'op': 'strokePath',
          'path': [
            ['M', 4, 20],
            ['L', 36, 20],
          ],
          'stroke': {
            'type': 'linear',
            'x0': 4,
            'y0': 20,
            'x1': 36,
            'y1': 20,
            'stops': [
              {'offset': 0, 'color': '#ff0000'},
              {'offset': 1, 'color': '#0000ff'},
            ],
          },
          'sw': 6,
          'alpha': 0.5,
        }
      ]);
      final left = _px(rgba, 40, 6, 20, 0);
      final right = _px(rgba, 40, 34, 20, 2);
      final leftAlpha = _px(rgba, 40, 6, 20, 3);
      expect(left, greaterThan(100));
      expect(right, greaterThan(100));
      expect(leftAlpha, inInclusiveRange(100, 150));
    });
  });

  group('Canvas 2D transforms and state stack', () {
    test('translate/rotate/scale/transform matrices replay correctly',
        () async {
      final rgba = await _render([
        // Multiply translate(10, 5), then draw green 10x10.
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 10,
          'h': 10,
          'fill': '#ff0000',
        },
        {'op': 'save'},
        {
          'op': 'transform',
          'mode': 'mul',
          'm': [1, 0, 0, 1, 20, 0],
        },
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 10,
          'h': 10,
          'fill': '#0000ff',
        },
        {'op': 'restore'},
        {
          'op': 'fillRect',
          'x': 0,
          'y': 20,
          'w': 10,
          'h': 10,
          'fill': '#00ff00',
        },
      ]);
      expect(_px(rgba, 40, 5, 5, 0), greaterThan(220));
      expect(_px(rgba, 40, 5, 5, 1), lessThan(30));
      expect(_px(rgba, 40, 25, 5, 2), greaterThan(220));
      expect(_px(rgba, 40, 5, 25, 1), greaterThan(220));
      expect(_px(rgba, 40, 25, 25, 1), lessThan(30));
    });

    test('setTransform replaces matrix and scales coordinates', () async {
      final rgba = await _render([
        {
          'op': 'transform',
          'mode': 'set',
          'm': [2, 0, 0, 2, 0, 0],
        },
        {
          'op': 'fillRect',
          'x': 2,
          'y': 2,
          'w': 5,
          'h': 5,
          'fill': '#ff0000',
        },
        {
          'op': 'transform',
          'mode': 'set',
          'm': [0, 1, -1, 0, 20, 0],
        },
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 4,
          'h': 4,
          'fill': '#00ff00',
        },
        {
          'op': 'transform',
          'mode': 'set',
          'm': [1, 0, 0, 1, 0, 0],
        },
        {
          'op': 'fillRect',
          'x': 1,
          'y': 1,
          'w': 3,
          'h': 3,
          'fill': '#0000ff',
        },
      ]);
      // Scaled rect spans [4,14) x [4,14).
      expect(_px(rgba, 40, 8, 8, 0), greaterThan(220));
      expect(_px(rgba, 40, 14, 14, 3), 0);
      // Rotated rect: local (x,y) -> (20 - y, x), spans x in [16,20), y in [0,4).
      expect(_px(rgba, 40, 18, 2, 1), greaterThan(220));
      // reset matrix draws at 1..4.
      expect(_px(rgba, 40, 2, 2, 2), greaterThan(220));
    });

    test('clear, clip and composite blend modes', () async {
      final rgba = await _render([
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 40,
          'h': 40,
          'fill': '#ff0000',
        },
        {
          'op': 'fillRect',
          'x': 10,
          'y': 10,
          'w': 10,
          'h': 10,
          'fill': '#0000ff',
          'composite': 'destination-out',
        },
        {
          'op': 'fillRect',
          'x': 24,
          'y': 4,
          'w': 10,
          'h': 10,
          'fill': '#00ff00',
          'composite': 'screen',
        },
      ]);
      expect(_px(rgba, 40, 15, 15, 3), 0);
      expect(_px(rgba, 40, 5, 5, 0), greaterThan(220));
      // screen red + green -> yellow.
      final r = _px(rgba, 40, 28, 8, 0);
      final g = _px(rgba, 40, 28, 8, 1);
      final b = _px(rgba, 40, 28, 8, 2);
      expect(r, greaterThan(220));
      expect(g, greaterThan(220));
      expect(b, lessThan(30));

      final clipped = await _render([
        {
          'op': 'clip',
          'path': [
            ['M', 10, 10],
            ['L', 30, 10],
            ['L', 30, 30],
            ['L', 10, 30],
            ['Z'],
          ],
        },
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 40,
          'h': 40,
          'fill': '#ffffff',
        },
      ]);
      expect(_px(clipped, 40, 20, 20, 3), 255);
      expect(_px(clipped, 40, 2, 2, 3), 0);
    });
  });

  group('Canvas 2D image APIs', () {
    test('putImageData decodes base64 pixels and paints them', () async {
      // 2x2 RGBA: red, green / blue, opaque white.
      final bytes = Uint8List.fromList([
        255, 0, 0, 255,
        0, 255, 0, 255,
        0, 0, 255, 255,
        255, 255, 255, 255,
      ]);
      final rgba = await _render([
        {
          'op': 'putImageData',
          'x': 2,
          'y': 3,
          'w': 2,
          'h': 2,
          'encoding': 'base64',
          'data': base64Encode(bytes),
        }
      ]);
      expect(_px(rgba, 40, 2, 3, 0), greaterThan(220));
      expect(_px(rgba, 40, 2, 3, 3), 255);
      expect(_px(rgba, 40, 3, 3, 1), greaterThan(220));
      expect(_px(rgba, 40, 2, 4, 2), greaterThan(220));
      expect(_px(rgba, 40, 3, 4, 0), greaterThan(220));
      expect(_px(rgba, 40, 0, 0, 3), 0);
    });

    test('drawImage paints cached URL images with source and dest rects',
        () async {
      final image = _testImage(4, 4, (c) {
        c.drawRect(const Rect.fromLTWH(0, 0, 2, 4),
            Paint()..color = const Color(0xFFFF0000));
        c.drawRect(const Rect.fromLTWH(2, 0, 2, 4),
            Paint()..color = const Color(0xFF0000FF));
      });
      final images = {'https://example.test/pic.png': image};
      final full = await _render(
        [
          {
            'op': 'drawImage',
            'kind': 'image',
            'src': 'pic.png',
            'hasSrc': false,
            'dx': 0,
            'dy': 0,
            'dw': 8,
            'dh': 8,
          }
        ],
        images: images,
        baseUrl: 'https://example.test/page',
      );
      expect(_px(full, 40, 1, 4, 0), greaterThan(220));
      expect(_px(full, 40, 7, 4, 2), greaterThan(220));

      final cropped = await _render(
        [
          {
            'op': 'drawImage',
            'kind': 'image',
            'src': 'https://example.test/pic.png',
            'hasSrc': true,
            'sx': 2,
            'sy': 0,
            'sw': 2,
            'sh': 4,
            'dx': 10,
            'dy': 10,
            'dw': 8,
            'dh': 8,
          }
        ],
        images: images,
      );
      expect(_px(cropped, 40, 14, 14, 2), greaterThan(220));
      expect(_px(cropped, 40, 14, 14, 0), lessThan(30));
    });

    test('drawImage replays nested canvas commands with crop and scale',
        () async {
      final rgba = await _render([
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
          'hasSrc': false,
          'dx': 10,
          'dy': 10,
          'dw': 8,
          'dh': 8,
        },
        {
          'op': 'drawImage',
          'kind': 'canvas',
          'width': 4,
          'height': 4,
          'commands': [
            {
              'op': 'fillRect',
              'x': 0,
              'y': 0,
              'w': 4,
              'h': 4,
              'fill': '#ff0000',
            },
          ],
          'hasSrc': true,
          'sx': 2,
          'sy': 2,
          'sw': 2,
          'sh': 2,
          'dx': 24,
          'dy': 24,
          'dw': 8,
          'dh': 8,
        },
      ]);
      expect(_px(rgba, 40, 14, 14, 1), greaterThan(220));
      expect(_px(rgba, 40, 28, 28, 0), greaterThan(220));
      expect(_px(rgba, 40, 23, 28, 3), 0);
    });

    test('collectCanvasImageUrls finds nested and pattern sources', () {
      final urls = collectCanvasImageUrls([
        {
          'op': 'drawImage',
          'kind': 'image',
          'src': 'a.png',
        },
        {
          'op': 'drawImage',
          'kind': 'image',
          'src': 'a.png',
        },
        {
          'op': 'drawImage',
          'kind': 'canvas',
          'commands': [
            {
              'op': 'drawImage',
              'kind': 'image',
              'src': 'b.png',
            }
          ],
        },
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 4,
          'h': 4,
          'fill': {
            'type': 'pattern',
            'image': {'kind': 'image', 'src': 'tile.png'},
          },
        },
      ]);
      expect(urls, ['a.png', 'b.png', 'tile.png']);
    });
  });

  group('WebGL command surface in painter', () {
    test('webglClear paints clearColor and webglDraw renders triangles',
        () async {
      final clear = await _render([
        {
          'op': 'webglClear',
          'mask': 0x4000,
          'color': [0.2, 0.4, 0.6, 1.0],
          'viewport': [0, 0, 40, 40],
          'width': 40,
          'height': 40,
        }
      ]);
      expect(_px(clear, 40, 20, 20, 0), inInclusiveRange(48, 55));
      expect(_px(clear, 40, 20, 20, 1), inInclusiveRange(98, 106));
      expect(_px(clear, 40, 20, 20, 2), inInclusiveRange(148, 158));
      expect(_px(clear, 40, 20, 20, 3), 255);

      final tri = await _render([
        {
          'op': 'webglDraw',
          'mode': 4,
          'vertices': [0, 0, 40, 0, 0, 40],
          'color': [1.0, 0.0, 0.0, 1.0],
          'viewport': [0, 0, 40, 40],
          'width': 40,
          'height': 40,
        }
      ]);
      expect(_px(tri, 40, 5, 5, 0), 255);
      expect(_px(tri, 40, 35, 35, 3), 0);
    });
  });

  group('canvas command parsing helpers', () {
    test('parses CSS colors and composite modes deterministically', () {
      expect(parseCanvasColor('#ff0000'), const Color(0xFFFF0000));
      expect(parseCanvasColor('#0f08'), const Color(0x8800FF00));
      expect(parseCanvasColor('rgba(0, 128, 255, 0.5)').a,
          closeTo(0.5, 0.01));
      expect(parseCanvasColor('rgb(255, 0, 0)'), const Color(0xFFFF0000));
      expect(parseCanvasComposite('destination-out'), BlendMode.dstOut);
      expect(parseCanvasComposite('multiply'), BlendMode.multiply);
      expect(parseCanvasComposite('lighter'), BlendMode.plus);
      expect(parseCanvasComposite('source-over'), BlendMode.srcOver);
    });

    test('SceneBox.fromJson retains advanced canvas commands', () {
      final box = SceneBox.fromJson({
        'id': 1,
        'kind': 'canvas',
        'x': 0,
        'y': 0,
        'w': 100,
        'h': 50,
        'commands': [
          {'op': 'save'},
          {
            'op': 'transform',
            'mode': 'mul',
            'm': [1, 0, 0, 1, 5, 5]
          },
          {
            'op': 'fillRect',
            'x': 0,
            'y': 0,
            'w': 10,
            'h': 10,
            'fill': {
              'type': 'linear',
              'x0': 0,
              'y0': 0,
              'x1': 10,
              'y1': 0,
              'stops': [
                {'offset': 0, 'color': '#f00'},
                {'offset': 1, 'color': '#00f'},
              ],
            },
          },
          {'op': 'restore'},
        ],
      });
      expect(box.canvasCommands, hasLength(4));
      expect(box.canvasCommands[2]['fill'], isA<Map>());
      expect(collectCanvasImageUrls(box.canvasCommands), isEmpty);
    });
  });
}
