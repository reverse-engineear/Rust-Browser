import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/canvas/canvas_color.dart';
import 'package:rust_browser/canvas/gpu_canvas_backend.dart';
import 'package:rust_browser/canvas/gpu_webgl_executor.dart';
import 'package:rust_browser/canvas/pixel_buffer.dart';
import 'package:rust_browser/canvas/software_webgl.dart';
import 'package:rust_browser/ui/canvas_painter.dart';

class _VertexDraw {
  final GpuVerticesSpec vertices;
  final ui.BlendMode blendMode;
  final ui.Paint paint;
  _VertexDraw(this.vertices, this.blendMode, this.paint);
}

class _ImageDraw {
  final ui.Image image;
  final ui.Rect src;
  final ui.Rect dst;
  final ui.Paint paint;
  _ImageDraw(this.image, this.src, this.dst, this.paint);
}

class _ImageShaderCall {
  final ui.Image image;
  final ui.TileMode tmx;
  final ui.TileMode tmy;
  final ui.FilterQuality? filterQuality;
  _ImageShaderCall(this.image, this.tmx, this.tmy, this.filterQuality);
}

class _FakeGpuDelegate extends GpuCanvasDelegate {
  final bool supported;
  final bool throwsOnLoad;
  int loadCalls = 0;
  final List<_VertexDraw> vertexDraws = [];
  final List<_ImageDraw> imageDraws = [];
  final List<ui.Rect> rectDraws = [];
  final List<_ImageShaderCall> imageShaders = [];

  _FakeGpuDelegate({
    this.supported = true,
    this.throwsOnLoad = false,
  });

  @override
  bool get isSupported => supported;

  @override
  Future<ui.FragmentProgram?> loadFragmentProgram(String assetKey) async {
    loadCalls++;
    if (throwsOnLoad) {
      throw StateError('shader asset missing');
    }
    return null;
  }

  @override
  ui.FragmentShader createFragmentShader(ui.FragmentProgram program) {
    throw UnimplementedError('fake delegate has no shader program');
  }

  @override
  ui.Paint createPaint() => ui.Paint();

  @override
  ui.Shader createImageShader(
    ui.Image image,
    ui.TileMode tmx,
    ui.TileMode tmy,
    Float64List matrix4, {
    ui.FilterQuality? filterQuality,
  }) {
    imageShaders.add(_ImageShaderCall(image, tmx, tmy, filterQuality));
    return ui.ImageShader(image, tmx, tmy, matrix4,
        filterQuality: filterQuality);
  }

  @override
  void drawVertices(
    ui.Canvas canvas,
    GpuVerticesSpec vertices,
    ui.BlendMode blendMode,
    ui.Paint paint,
  ) {
    vertexDraws.add(_VertexDraw(vertices, blendMode, paint));
  }

  @override
  void drawImageRect(
    ui.Canvas canvas,
    ui.Image image,
    ui.Rect src,
    ui.Rect dst,
    ui.Paint paint,
  ) {
    imageDraws.add(_ImageDraw(image, src, dst, paint));
  }

  @override
  void drawRect(ui.Canvas canvas, ui.Rect rect, ui.Paint paint) {
    rectDraws.add(rect);
    // Draw into the real canvas too so readback tests using fake delegates
    // still have useful output when requested.
    canvas.drawRect(rect, paint);
  }

  @override
  void drawPath(ui.Canvas canvas, ui.Path path, ui.Paint paint) {
    canvas.drawPath(path, paint);
  }
}

ui.Image _solidImage(int w, int h, ui.Color color) {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder, ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()));
  canvas.drawRect(
    ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    ui.Paint()..color = color,
  );
  final picture = recorder.endRecording();
  final image = picture.toImageSync(w, h);
  picture.dispose();
  return image;
}

bool _isApproxColor(Object actual, int r, int g, int b, [int a = 255]) {
  int ar, ag, ab, aa;
  if (actual is Rgba) {
    ar = actual.red8;
    ag = actual.green8;
    ab = actual.blue8;
    aa = actual.alpha8;
  } else {
    final c = actual as ui.Color;
    ar = (c.r * 255).round();
    ag = (c.g * 255).round();
    ab = (c.b * 255).round();
    aa = (c.a * 255).round();
  }
  return (ar - r).abs() <= 2 &&
      (ag - g).abs() <= 2 &&
      (ab - b).abs() <= 2 &&
      (aa - a).abs() <= 2;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('GpuCanvasBackend availability/fallback', () {
    test('probe falls back cleanly when shader loading throws', () async {
      final logs = <String>[];
      final fake = _FakeGpuDelegate(throwsOnLoad: true);
      final backend = await GpuCanvasBackend.probe(
        delegate: fake,
        logger: logs.add,
      );
      expect(fake.loadCalls, 1);
      expect(backend.available, isFalse);
      expect(backend.hasFragmentShader, isFalse);
      expect(backend.backendName, 'software');
      expect(backend.fallbackReason, contains('shader asset missing'));
      expect(logs.join(' '), contains('unavailable'));
    });

    test('probe falls back when loader returns null or delegate unsupported',
        () async {
      final nullFake = _FakeGpuDelegate();
      final nullBackend =
          await GpuCanvasBackend.probe(delegate: nullFake);
      expect(nullFake.loadCalls, 1);
      expect(nullBackend.available, isFalse);
      expect(nullBackend.fallbackReason, contains('returned null'));

      final unsupported = _FakeGpuDelegate(supported: false);
      final unsupportedBackend =
          await GpuCanvasBackend.probe(delegate: unsupported);
      expect(unsupported.loadCalls, 0);
      expect(unsupportedBackend.available, isFalse);
      expect(unsupportedBackend.fallbackReason, contains('not supported'));
    });

    test('fake delegate without shader exposes GPU primitive backend', () {
      final fake = _FakeGpuDelegate();
      final backend = GpuCanvasBackend(delegate: fake);
      expect(backend.available, isTrue);
      expect(backend.hasFragmentShader, isFalse);
      expect(backend.backendName, 'flutter-gpu');
      // Unavailable backend never draws.
      final off = GpuCanvasBackend.software(reason: 'test', delegate: fake);
      expect(off.available, isFalse);
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder, const ui.Rect.fromLTWH(0, 0, 8, 8));
      expect(
        off.paintGradientRect(
          canvas,
          const ui.Rect.fromLTWH(0, 0, 8, 8),
          {
            'type': 'linear',
            'x0': 0,
            'y0': 0,
            'x1': 8,
            'y1': 0,
            'stops': [
              {'offset': 0, 'color': '#ff0000'},
              {'offset': 1, 'color': '#0000ff'},
            ],
          },
        ),
        isFalse,
      );
      expect(fake.rectDraws, isEmpty);
      recorder.endRecording().dispose();
    });

    test('real shader gradient/filter renders through Flutter engine', () async {
      final backend = await GpuCanvasBackend.probe();
      if (!backend.hasFragmentShader) {
        // Headless environment without shader assets: fallback is valid.
        expect(backend.available, isFalse);
        expect(backend.fallbackReason, isNotNull);
        return;
      }
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder, const ui.Rect.fromLTWH(0, 0, 16, 16));
      final painted = backend.paintGradientRect(
        canvas,
        const ui.Rect.fromLTWH(0, 0, 16, 16),
        {
          'type': 'linear',
          'x0': 0,
          'y0': 0,
          'x1': 16,
          'y1': 0,
          'stops': [
            {'offset': 0, 'color': '#ff0000'},
            {'offset': 1, 'color': '#0000ff'},
          ],
        },
        parseColor: parseCanvasColor,
      );
      expect(painted, isTrue);
      final picture = recorder.endRecording();
      final image = await picture.toImage(16, 16);
      final data =
          await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      expect(data, isNotNull);
      final bytes = data!.buffer.asUint8List(
          data.offsetInBytes, data.lengthInBytes);
      int px(int x, int y, int c) => bytes[(y * 16 + x) * 4 + c];
      expect(px(1, 8, 0), greaterThan(200));
      expect(px(1, 8, 2), lessThan(60));
      expect(px(14, 8, 2), greaterThan(200));
      expect(px(14, 8, 0), lessThan(60));
      expect(px(8, 8, 3), 255);
      image.dispose();
      picture.dispose();

      // Texture + filter shader path (brightness 2x, opacity 0.5).
      final src = _solidImage(4, 4, const ui.Color(0xFF808080));
      addTearDown(src.dispose);
      final r2 = ui.PictureRecorder();
      final c2 = ui.Canvas(r2, const ui.Rect.fromLTWH(0, 0, 8, 8));
      final okFilter = backend.paintFilteredImage(
        c2,
        src,
        const ui.Rect.fromLTWH(0, 0, 8, 8),
        filter: const GpuImageFilterSpec(brightness: 2, opacity: 0.5),
      );
      expect(okFilter, isTrue);
      final p2 = r2.endRecording();
      final img2 = await p2.toImage(8, 8);
      final d2 =
          await img2.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      expect(d2, isNotNull);
      final b2 = d2!.buffer.asUint8List(d2.offsetInBytes, d2.lengthInBytes);
      final cx = (4 * 8 + 4) * 4;
      expect(b2[cx], greaterThan(220));
      expect(b2[cx + 3], inInclusiveRange(120, 136));
      img2.dispose();
      p2.dispose();
    });

    test('real shader probe is guarded and never throws', () async {
      final logs = <String>[];
      final backend = await GpuCanvasBackend.probe(logger: logs.add);
      expect(backend.available || backend.fallbackReason != null, isTrue);
      if (backend.hasFragmentShader) {
        expect(backend.backendName, 'flutter-gpu-shader');
        final mapping = mapGpuGradient({
          'type': 'linear',
          'x0': 0,
          'y0': 0,
          'x1': 16,
          'y1': 0,
          'stops': [
            {'offset': 0, 'color': '#ff0000'},
            {'offset': 1, 'color': '#0000ff'},
          ],
        })!;
        final shader = backend.createGradientShader(
          const ui.Rect.fromLTWH(0, 0, 16, 16),
          mapping,
        );
        expect(shader, isNotNull);
        shader?.dispose();
      } else {
        expect(backend.backendName, 'software');
        expect(backend.fallbackReason, isNotNull);
      }
    });
  });

  group('GPU gradients, blends, filters and commands', () {
    test('linear/radial gradient mapping and shader uniforms', () {
      final linear = mapGpuGradient({
        'type': 'linear',
        'x0': 2,
        'y0': 3,
        'x1': 12,
        'y1': 3,
        'stops': [
          {'offset': 1.0, 'color': '#0000ffff'},
          {'offset': 0.0, 'color': 'rgba(255,0,0,0.5)'},
        ],
      }, alpha: 0.5)!;
      expect(linear.isRadial, isFalse);
      expect(linear.fitsShaderStops, isTrue);
      expect(linear.stops, [0.0, 1.0]);
      expect(linear.colors.length, 2);
      expect(linear.colors.first.r, 1.0);
      expect(linear.colors.first.a, closeTo(0.25, 0.01));
      expect(linear.colors.last.b, 1.0);
      final u = linear.shaderUniforms(const ui.Rect.fromLTWH(2, 3, 10, 8));
      expect(u['u_rect'], [2, 3, 10, 8]);
      expect(u['u_geom0'], [0, 0, 10, 0]);
      expect(u['u_geom1']![1], 0);
      expect(u['u_geom1']![3], 0);
      expect(u['u_stops']!.length, 4);
      expect(u['u_c0']!.length, 4);

      final radial = mapGpuGradient({
        'type': 'radial',
        'x0': 5,
        'y0': 5,
        'r0': 1,
        'x1': 5,
        'y1': 5,
        'r1': 10,
        'stops': [
          {'offset': 0, 'color': '#ffffff'},
          {'offset': 1, 'color': '#000000'},
        ],
      })!;
      expect(radial.isRadial, isTrue);
      expect(radial.r0, 1);
      expect(radial.r1, 10);
      expect(radial.shaderUniforms(const ui.Rect.fromLTWH(0, 0, 20, 20))['u_geom1']![3], 1);

      expect(
        mapGpuGradient({
          'type': 'radial',
          'x1': 0,
          'y1': 0,
          'r1': 0,
          'stops': [
            {'offset': 0, 'color': '#ffffff'},
          ],
        }),
        isNull,
      );
      final many = mapGpuGradient({
        'type': 'linear',
        'x0': 0,
        'y0': 0,
        'x1': 10,
        'y1': 0,
        'stops': [
          for (var i = 0; i < 6; i++)
            {'offset': i / 5, 'color': '#ff0000'},
        ],
      })!;
      expect(many.fitsShaderStops, isFalse);
    });

    test('blend mode keyword mapping covers Canvas/CSS modes', () {
      expect(parseGpuBlendMode('source-over'), ui.BlendMode.srcOver);
      expect(parseGpuBlendMode('multiply'), ui.BlendMode.multiply);
      expect(parseGpuBlendMode('screen'), ui.BlendMode.screen);
      expect(parseGpuBlendMode('plus-lighter'), ui.BlendMode.plus);
      expect(parseGpuBlendMode('destination-out'), ui.BlendMode.dstOut);
      expect(parseGpuBlendMode('color-dodge'), ui.BlendMode.colorDodge);
      expect(parseGpuBlendMode('luminosity'), ui.BlendMode.luminosity);
      expect(parseGpuBlendMode('not-a-mode'), ui.BlendMode.srcOver);
      expect(gpuShaderBlendCode(ui.BlendMode.multiply), 1);
      expect(gpuShaderBlendCode(ui.BlendMode.screen), 2);
      expect(gpuShaderBlendCode(ui.BlendMode.overlay), 3);
      expect(gpuShaderBlendCode(ui.BlendMode.plus), 4);
      expect(gpuShaderBlendCode(ui.BlendMode.difference), 5);
      expect(gpuShaderBlendCode(ui.BlendMode.srcOver), 0);
    });

    test('image filter parsing and color matrix/blur mapping', () {
      final spec = mapGpuImageFilter(
        'brightness(150%) contrast(0.8) saturate(2) grayscale(0.5) '
        'invert(1) sepia(0.5) blur(4px) opacity(50%)',
      );
      expect(spec.brightness, closeTo(1.5, 1e-6));
      expect(spec.contrast, closeTo(0.8, 1e-6));
      expect(spec.saturation, 2);
      expect(spec.grayscale, 0.5);
      expect(spec.effectiveSaturation, closeTo(1.0, 1e-6));
      expect(spec.invert, 1);
      expect(spec.sepia, 0.5);
      expect(spec.blur, 4);
      expect(spec.blurSigma, 2);
      expect(spec.opacity, 0.5);
      expect(spec.toShaderUniforms()['brightness'], 1.5);
      expect(spec.toShaderUniforms()['blur'], 2);

      final bright = const GpuImageFilterSpec(brightness: 2);
      final bm = bright.toColorMatrix();
      expect(bm[0], closeTo(2, 1e-6));
      expect(bm[6], closeTo(2, 1e-6));
      expect(bm[12], closeTo(2, 1e-6));
      expect(bm[3], 0);

      final contrast = const GpuImageFilterSpec(contrast: 0.5);
      final cm = contrast.toColorMatrix();
      expect(cm[0], closeTo(0.5, 1e-6));
      expect(cm[4], closeTo(63.75, 1e-6));

      final gray = const GpuImageFilterSpec(saturation: 0);
      final gm = gray.toColorMatrix();
      expect(gm[0], closeTo(0.2126, 1e-6));
      expect(gm[1], closeTo(0.7152, 1e-6));
      expect(gm[2], closeTo(0.0722, 1e-6));

      final inverted = const GpuImageFilterSpec(invert: 1);
      final im = inverted.toColorMatrix();
      expect(im[0], closeTo(-1, 1e-6));
      expect(im[4], closeTo(255, 1e-6));

      final sepia = const GpuImageFilterSpec(sepia: 1);
      final sm = sepia.toColorMatrix();
      expect(sm[0], closeTo(0.393, 1e-6));
      expect(sm[1], closeTo(0.769, 1e-6));
      expect(sm[6], closeTo(0.686, 1e-6));

      final translucent = const GpuImageFilterSpec();
      final tm = translucent.toColorMatrix(opacityMultiplier: 0.25);
      expect(tm[18], closeTo(0.25, 1e-6));
      expect(spec.toColorFilter(), isNotNull);
      expect(GpuImageFilterSpec.identity.toColorFilter(), isNull);
    });

    test('fake GPU delegate captures ImageShader and drawVertices commands',
        () async {
      final fake = _FakeGpuDelegate();
      final backend = GpuCanvasBackend(delegate: fake);
      final image = _solidImage(2, 2, const ui.Color(0xFFFF0000));
      addTearDown(image.dispose);

      // Gradient fillRect uses Flutter's native GPU gradient through delegate.
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder, const ui.Rect.fromLTWH(0, 0, 16, 16));
      final ok = backend.paintGradientRect(
        canvas,
        const ui.Rect.fromLTWH(0, 0, 16, 16),
        {
          'type': 'linear',
          'x0': 0,
          'y0': 0,
          'x1': 16,
          'y1': 0,
          'stops': [
            {'offset': 0, 'color': '#ff0000'},
            {'offset': 1, 'color': '#0000ff'},
          ],
        },
        alpha: 0.75,
        blendMode: ui.BlendMode.multiply,
        parseColor: parseCanvasColor,
      );
      expect(ok, isTrue);
      expect(fake.rectDraws.single, const ui.Rect.fromLTWH(0, 0, 16, 16));
      expect(fake.vertexDraws, isEmpty);

      // ImageShader + drawVertices via backend.
      final textured = backend.drawTexturedVertices(
        canvas,
        GpuVerticesSpec(
          mode: ui.VertexMode.triangles,
          positions: Float32List.fromList([0, 0, 8, 0, 8, 8, 0, 8]),
          textureCoordinates: Float32List.fromList([0, 0, 1, 0, 1, 1, 0, 1]),
          indices: Uint16List.fromList([0, 1, 2, 0, 2, 3]),
        ),
        image: image,
        tmx: ui.TileMode.repeated,
        tmy: ui.TileMode.clamp,
        blendMode: ui.BlendMode.screen,
        filterQuality: ui.FilterQuality.none,
        tint: const ui.Color(0x80FFFFFF),
      );
      expect(textured, isTrue);
      expect(fake.imageShaders.length, 1);
      expect(fake.imageShaders.single.tmx, ui.TileMode.repeated);
      expect(fake.imageShaders.single.tmy, ui.TileMode.clamp);
      expect(fake.imageShaders.single.filterQuality, ui.FilterQuality.none);
      expect(fake.vertexDraws.length, 1);
      final vd = fake.vertexDraws.single;
      expect(vd.vertices.vertexCount, 4);
      expect(vd.vertices.indices, [0, 1, 2, 0, 2, 3]);
      expect(vd.blendMode, ui.BlendMode.screen);
      expect(vd.paint.shader, isNotNull);
      expect(vd.paint.colorFilter, isNotNull);

      // Filtered image uses drawImageRect + ColorFilter/ImageFilter fallback
      // (fake backend has no fragment program).
      final filtered = backend.paintFilteredImage(
        canvas,
        image,
        const ui.Rect.fromLTWH(0, 0, 16, 16),
        filter: mapGpuImageFilter('brightness(1.5) blur(2px)'),
        opacity: 0.5,
        blendMode: ui.BlendMode.darken,
      );
      expect(filtered, isTrue);
      expect(fake.imageDraws.length, 1);
      final id = fake.imageDraws.single;
      expect(id.dst, const ui.Rect.fromLTWH(0, 0, 16, 16));
      expect(id.paint.blendMode, ui.BlendMode.darken);
      expect(id.paint.colorFilter, isNotNull);
      expect(id.paint.imageFilter, isNotNull);
      recorder.endRecording().dispose();
    });

    test('paintCanvasCommands optional GPU path routes gradients/images', () {
      final fake = _FakeGpuDelegate();
      final backend = GpuCanvasBackend(delegate: fake);
      final image = _solidImage(4, 4, const ui.Color(0xFF00FF00));
      addTearDown(image.dispose);
      final commands = <Map<String, dynamic>>[
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 8,
          'h': 8,
          'fill': {
            'type': 'linear',
            'x0': 0,
            'y0': 0,
            'x1': 8,
            'y1': 0,
            'stops': [
              {'offset': 0, 'color': '#ff0000'},
              {'offset': 1, 'color': '#0000ff'},
            ],
          },
        },
        {
          'op': 'drawImage',
          'kind': 'image',
          'src': 'img.png',
          'dx': 1,
          'dy': 1,
          'dw': 4,
          'dh': 4,
          'filter': 'contrast(1.5) blur(3px)',
        },
      ];
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder, const ui.Rect.fromLTWH(0, 0, 16, 16));
      paintCanvasCommands(
        canvas,
        const ui.Rect.fromLTWH(0, 0, 16, 16),
        commands,
        images: const {},
        gpuBackend: backend,
      );
      expect(fake.rectDraws.length, 1);
      expect(fake.rectDraws.single, const ui.Rect.fromLTWH(0, 0, 8, 8));
      // Image was not supplied under the resolved URL, so trigger image-needed
      // path by passing the raw key map.
      final recorder2 = ui.PictureRecorder();
      final canvas2 = ui.Canvas(recorder2, const ui.Rect.fromLTWH(0, 0, 16, 16));
      paintCanvasCommands(
        canvas2,
        const ui.Rect.fromLTWH(0, 0, 16, 16),
        commands,
        images: {'img.png': image},
        gpuBackend: backend,
      );
      expect(fake.imageDraws.length, 1);
      expect(fake.imageDraws.single.paint.colorFilter, isNotNull);
      expect(fake.imageDraws.single.paint.imageFilter, isNotNull);
      recorder.endRecording().dispose();
      recorder2.endRecording().dispose();
    });

    test('unavailable backend preserves software painter fallback', () async {
      final fake = _FakeGpuDelegate(throwsOnLoad: true);
      final unavailable = await GpuCanvasBackend.probe(delegate: fake);
      expect(unavailable.available, isFalse);
      final commands = <Map<String, dynamic>>[
        {
          'op': 'fillRect',
          'x': 0,
          'y': 0,
          'w': 8,
          'h': 8,
          'fill': {
            'type': 'linear',
            'x0': 0,
            'y0': 0,
            'x1': 8,
            'y1': 0,
            'stops': [
              {'offset': 0, 'color': '#ff0000'},
              {'offset': 1, 'color': '#0000ff'},
            ],
          },
        },
        {
          'op': 'drawImage',
          'kind': 'image',
          'src': 'missing.png',
          'dx': 0,
          'dy': 0,
          'dw': 4,
          'dh': 4,
        },
      ];
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder, const ui.Rect.fromLTWH(0, 0, 8, 8));
      PixelBuffer? softwareFrame;
      paintCanvasCommands(
        canvas,
        const ui.Rect.fromLTWH(0, 0, 8, 8),
        commands,
        onSoftwareFrame: (f) => softwareFrame = f,
        gpuBackend: unavailable,
      );
      expect(softwareFrame, isNotNull);
      expect(softwareFrame!.getPixel(1, 1).a, 1.0);
      expect(fake.rectDraws, isEmpty);
      expect(fake.imageDraws, isEmpty);
      recorder.endRecording().dispose();
    });
  });

  group('GPU WebGL executor', () {
    test('legacy clear/draw maps to drawRect/drawVertices and readback',
        () async {
      final fake = _FakeGpuDelegate();
      final backend = GpuCanvasBackend(delegate: fake);
      final executor = GpuWebGlExecutor(
        width: 8,
        height: 8,
        backend: backend,
      );
      final execution = executor.execute([
        {
          'op': 'webglClear',
          'color': [0.0, 0.0, 1.0, 1.0],
          'width': 8,
          'height': 8,
          'viewport': [0, 0, 8, 8],
        },
        {
          'op': 'webglDraw',
          'width': 8,
          'height': 8,
          'viewport': [0, 0, 8, 8],
          'mode': 4,
          'vertices': [-1, -1, 1, -1, 0, 1],
          'color': [1.0, 0.0, 0.0, 0.5],
        },
      ]);
      expect(execution.usedGpu, isTrue);
      expect(execution.fallbackReason, isNull);
      expect(execution.ops.length, 2);
      expect(execution.ops[0], isA<GpuWebGlClearOp>());
      expect(execution.ops[1], isA<GpuWebGlDrawOp>());
      final draw = execution.ops[1] as GpuWebGlDrawOp;
      expect(draw.solidColor, isNotNull);
      expect(draw.solidColor!.a, closeTo(0.5, 1e-6));
      expect(draw.vertices.vertexCount, 3);
      expect(draw.vertices.positions[0], 0);
      expect(draw.vertices.positions[1], 8);
      expect(draw.vertices.positions[2], 8);
      expect(draw.vertices.positions[3], 8);

      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(
          recorder, const ui.Rect.fromLTWH(0, 0, 16.0, 16.0));
      final painted = execution.paint(
        canvas,
        backend,
        target: const ui.Rect.fromLTWH(0, 0, 16, 16),
      );
      expect(painted, isTrue);
      expect(fake.rectDraws.length, 1);
      expect(fake.rectDraws.first, const ui.Rect.fromLTWH(0, 0, 8, 8));
      expect(fake.vertexDraws.length, 1);
      expect(fake.vertexDraws.first.vertices.vertexCount, 3);
      expect(fake.vertexDraws.first.blendMode, ui.BlendMode.srcOver);
      recorder.endRecording().dispose();

      // Software buffer is always kept in sync for sync/CPU readback.
      final px = execution.softwareBuffer.getPixel(4, 4);
      expect(px.red8, greaterThan(100));
      expect(px.blue8, greaterThan(90));
      final read = await execution.readPixelsAsync(
        backend,
        4,
        4,
        1,
        1,
        flipY: true,
        allowGpuReadback: false,
      );
      expect(read.length, 4);
      expect(read[0], px.red8);
    });

    test('per-vertex colors and blend state map to drawVertices', () {
      final fake = _FakeGpuDelegate();
      final backend = GpuCanvasBackend(delegate: fake);
      final executor = GpuWebGlExecutor(width: 8, height: 8, backend: backend);
      final execution = executor.execute([
        {
          'op': 'webglEnable',
          'cap': SoftwareWebGLContext.blend,
        },
        {
          'op': 'webglBlendFunc',
          'src': SoftwareWebGLContext.srcAlpha,
          'dst': SoftwareWebGLContext.oneMinusSrcAlpha,
        },
        {
          'op': 'webglDraw',
          'width': 8,
          'height': 8,
          'mode': 4,
          'vertices': [-1, -1, 1, -1, 0, 1],
          'color': [1, 1, 1, 1],
          'colors': [
            [1, 0, 0, 1],
            [0, 1, 0, 1],
            [0, 0, 1, 1],
          ],
        },
      ]);
      expect(execution.usedGpu, isTrue);
      final draw = execution.ops.single as GpuWebGlDrawOp;
      expect(draw.blendMode, ui.BlendMode.srcOver);
      expect(draw.colors, isNotNull);
      expect(draw.colors!.length, 3);
      expect((draw.colors![0] >> 16) & 0xff, 255);
      expect((draw.colors![1] >> 8) & 0xff, 255);
      expect(draw.colors![2] & 0xff, 255);
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder, const ui.Rect.fromLTWH(0, 0, 8, 8));
      execution.paint(canvas, backend);
      expect(fake.vertexDraws.single.vertices.colors, isNotNull);
      recorder.endRecording().dispose();
    });

    test('stateful textured shader maps to ImageShader + drawVertices', () {
      final fake = _FakeGpuDelegate();
      final backend = GpuCanvasBackend(delegate: fake);
      final executor = GpuWebGlExecutor(width: 8, height: 8, backend: backend);
      final execution = executor.execute([
        {
          'op': 'webglCreateShader',
          'id': 1,
          'type': SoftwareWebGLContext.vertexShader,
        },
        {
          'op': 'webglShaderSource',
          'shader': 1,
          'source': '''
            attribute vec2 a_pos;
            attribute vec2 a_uv;
            varying vec2 v_uv;
            void main() {
              v_uv = a_uv;
              gl_Position = vec4(a_pos, 0.0, 1.0);
            }
          ''',
        },
        {'op': 'webglCompileShader', 'shader': 1},
        {
          'op': 'webglCreateShader',
          'id': 2,
          'type': SoftwareWebGLContext.fragmentShader,
        },
        {
          'op': 'webglShaderSource',
          'shader': 2,
          'source': '''
            precision mediump float;
            uniform sampler2D u_tex;
            varying vec2 v_uv;
            void main() {
              gl_FragColor = texture2D(u_tex, v_uv);
            }
          ''',
        },
        {'op': 'webglCompileShader', 'shader': 2},
        {'op': 'webglCreateProgram', 'id': 10},
        {'op': 'webglAttachShader', 'program': 10, 'shader': 1},
        {'op': 'webglAttachShader', 'program': 10, 'shader': 2},
        {'op': 'webglLinkProgram', 'program': 10},
        {'op': 'webglUseProgram', 'program': 10},
        {'op': 'webglCreateBuffer', 'id': 20},
        {'op': 'webglBindBuffer', 'target': SoftwareWebGLContext.arrayBuffer, 'buffer': 20},
        {
          'op': 'webglBufferData',
          'target': SoftwareWebGLContext.arrayBuffer,
          'data': Float32List.fromList([-1, -1, 1, -1, 1, 1, -1, 1]),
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
        {'op': 'webglCreateBuffer', 'id': 21},
        {'op': 'webglBindBuffer', 'target': SoftwareWebGLContext.arrayBuffer, 'buffer': 21},
        {
          'op': 'webglBufferData',
          'target': SoftwareWebGLContext.arrayBuffer,
          'data': Float32List.fromList([0, 1, 1, 1, 1, 0, 0, 0]),
        },
        {'op': 'webglEnableVertexAttribArray', 'index': 1},
        {
          'op': 'webglVertexAttribPointer',
          'index': 1,
          'size': 2,
          'type': SoftwareWebGLContext.floatType,
          'normalized': false,
          'stride': 0,
          'offset': 0,
        },
        {'op': 'webglCreateTexture', 'id': 30},
        {
          'op': 'webglActiveTexture',
          'unit': SoftwareWebGLContext.texture0,
        },
        {'op': 'webglBindTexture', 'target': SoftwareWebGLContext.texture2D, 'texture': 30},
        {
          'op': 'webglTexImage2D',
          'width': 2,
          'height': 2,
          'data': [
            255, 0, 0, 255, 0, 255, 0, 255,
            0, 0, 255, 255, 255, 255, 0, 255,
          ],
        },
        {
          'op': 'webglTexParameteri',
          'pname': 0x2801,
          'param': SoftwareWebGLContext.nearest,
        },
        {
          'op': 'webglTexParameteri',
          'pname': 0x2802,
          'param': SoftwareWebGLContext.clampToEdge,
        },
        {
          'op': 'webglUniform1i',
          'name': 'u_tex',
          'x': 0,
        },
        {
          'op': 'webglDrawArrays',
          'mode': SoftwareWebGLContext.triangleFan,
          'first': 0,
          'count': 4,
        },
      ]);
      expect(execution.usedGpu, isTrue,
          reason: execution.fallbackReason ?? executor.logs.join(' '));
      expect(execution.ops.single, isA<GpuWebGlDrawOp>());
      final draw = execution.ops.single as GpuWebGlDrawOp;
      expect(draw.texture, isNotNull);
      expect(draw.texture!.width, 2);
      expect(draw.vertices.vertexCount, 4);
      expect(draw.vertices.textureCoordinates, isNotNull);
      expect(draw.vertices.textureCoordinates![0], 0);
      expect(draw.vertices.textureCoordinates![1], 1);
      expect(draw.filterQuality, ui.FilterQuality.none);

      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder, const ui.Rect.fromLTWH(0, 0, 8, 8));
      expect(execution.paint(canvas, backend), isTrue);
      expect(fake.imageShaders.length, 1);
      expect(fake.imageShaders.single.tmy, ui.TileMode.clamp);
      expect(fake.vertexDraws.length, 1);
      expect(fake.vertexDraws.single.paint.shader, isNotNull);
      expect(fake.vertexDraws.single.vertices.textureCoordinates, isNotNull);
      recorder.endRecording().dispose();
      draw.texture?.dispose();
    });

    test('uniform color, mix gradient and GL blend mapping', () {
      final fake = _FakeGpuDelegate();
      final backend = GpuCanvasBackend(delegate: fake);
      final executor = GpuWebGlExecutor(width: 8, height: 8, backend: backend);
      final execution = executor.execute([
        {
          'op': 'webglCreateShader',
          'id': 1,
          'type': SoftwareWebGLContext.vertexShader,
        },
        {
          'op': 'webglShaderSource',
          'shader': 1,
          'source': '''
            attribute vec2 a_pos;
            attribute vec3 a_uvw;
            varying vec3 v_uvw;
            void main() {
              v_uvw = a_uvw;
              gl_Position = vec4(a_pos, 0.0, 1.0);
            }
          ''',
        },
        {'op': 'webglCompileShader', 'shader': 1},
        {
          'op': 'webglCreateShader',
          'id': 2,
          'type': SoftwareWebGLContext.fragmentShader,
        },
        {
          'op': 'webglShaderSource',
          'shader': 2,
          'source': '''
            precision mediump float;
            uniform vec4 u_color;
            void main() {
              gl_FragColor = u_color;
            }
          ''',
        },
        {'op': 'webglCompileShader', 'shader': 2},
        {'op': 'webglCreateProgram', 'id': 10},
        {'op': 'webglAttachShader', 'program': 10, 'shader': 1},
        {'op': 'webglAttachShader', 'program': 10, 'shader': 2},
        {'op': 'webglLinkProgram', 'program': 10},
        {'op': 'webglUseProgram', 'program': 10},
        {'op': 'webglCreateBuffer', 'id': 20},
        {'op': 'webglBindBuffer', 'target': SoftwareWebGLContext.arrayBuffer, 'buffer': 20},
        {
          'op': 'webglBufferData',
          'target': SoftwareWebGLContext.arrayBuffer,
          'data': Float32List.fromList([-1, -1, 1, -1, 1, 1, -1, 1]),
        },
        {'op': 'webglEnableVertexAttribArray', 'index': 0},
        {
          'op': 'webglVertexAttribPointer',
          'index': 0,
          'size': 2,
          'type': SoftwareWebGLContext.floatType,
          'stride': 0,
          'offset': 0,
        },
        {'op': 'webglEnableVertexAttribArray', 'index': 1},
        {
          'op': 'webglVertexAttribPointer',
          'index': 1,
          'size': 3,
          'type': SoftwareWebGLContext.floatType,
          'stride': 0,
          'offset': 0,
        },
        {
          'op': 'webglUniform4f',
          'name': 'u_color',
          'x': 0.25,
          'y': 0.5,
          'z': 0.75,
          'w': 1.0,
        },
        {
          'op': 'webglDrawArrays',
          'mode': SoftwareWebGLContext.triangleFan,
          'first': 0,
          'count': 4,
        },
      ]);
      expect(execution.usedGpu, isTrue,
          reason: execution.fallbackReason ?? executor.logs.join(' '));
      final draw = execution.ops.single as GpuWebGlDrawOp;
      expect(draw.solidColor, isNotNull);
      expect(draw.solidColor!.r, closeTo(0.25, 0.01));
      expect(draw.solidColor!.g, closeTo(0.5, 0.01));
      expect(draw.solidColor!.b, closeTo(0.75, 0.01));

      // Blend factors map to Flutter BlendMode.
      final blendExec = executor.execute([
        {'op': 'webglEnable', 'cap': SoftwareWebGLContext.blend},
        {'op': 'webglBlendFunc', 'src': SoftwareWebGLContext.one, 'dst': SoftwareWebGLContext.one},
        {
          'op': 'webglDraw',
          'width': 8,
          'height': 8,
          'mode': 4,
          'vertices': [-1, -1, 1, -1, 0, 1],
          'color': [1, 1, 1, 1],
        },
      ]);
      expect(blendExec.usedGpu, isTrue);
      expect((blendExec.ops.single as GpuWebGlDrawOp).blendMode, ui.BlendMode.plus);

      // Mix shader produces per-vertex colors from two uniforms + varying.
      final mixExec = executor.execute([
        {
          'op': 'webglCreateShader',
          'id': 1,
          'type': SoftwareWebGLContext.vertexShader,
        },
        {
          'op': 'webglShaderSource',
          'shader': 1,
          'source': '''
            attribute vec2 a_pos;
            attribute vec3 a_uvw;
            varying vec3 v_uvw;
            void main() {
              v_uvw = a_uvw;
              gl_Position = vec4(a_pos, 0.0, 1.0);
            }
          ''',
        },
        {'op': 'webglCompileShader', 'shader': 1},
        {
          'op': 'webglCreateShader',
          'id': 2,
          'type': SoftwareWebGLContext.fragmentShader,
        },
        {
          'op': 'webglShaderSource',
          'shader': 2,
          'source': '''
            precision mediump float;
            uniform vec4 u_a;
            uniform vec4 u_b;
            varying vec3 v_uvw;
            void main() {
              gl_FragColor = mix(u_a, u_b, v_uvw.x);
            }
          ''',
        },
        {'op': 'webglCompileShader', 'shader': 2},
        {'op': 'webglCreateProgram', 'id': 10},
        {'op': 'webglAttachShader', 'program': 10, 'shader': 1},
        {'op': 'webglAttachShader', 'program': 10, 'shader': 2},
        {'op': 'webglLinkProgram', 'program': 10},
        {'op': 'webglUseProgram', 'program': 10},
        {'op': 'webglCreateBuffer', 'id': 20},
        {'op': 'webglBindBuffer', 'target': SoftwareWebGLContext.arrayBuffer, 'buffer': 20},
        {
          'op': 'webglBufferData',
          'target': SoftwareWebGLContext.arrayBuffer,
          'data': Float32List.fromList([-1, -1, 1, -1, 1, 1, -1, 1]),
        },
        {'op': 'webglEnableVertexAttribArray', 'index': 0},
        {
          'op': 'webglVertexAttribPointer',
          'index': 0,
          'size': 2,
          'type': SoftwareWebGLContext.floatType,
          'stride': 0,
          'offset': 0,
        },
        {'op': 'webglCreateBuffer', 'id': 21},
        {'op': 'webglBindBuffer', 'target': SoftwareWebGLContext.arrayBuffer, 'buffer': 21},
        {
          'op': 'webglBufferData',
          'target': SoftwareWebGLContext.arrayBuffer,
          'data': Float32List.fromList([0, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0]),
        },
        {'op': 'webglEnableVertexAttribArray', 'index': 1},
        {
          'op': 'webglVertexAttribPointer',
          'index': 1,
          'size': 3,
          'type': SoftwareWebGLContext.floatType,
          'stride': 0,
          'offset': 0,
        },
        {'op': 'webglUniform4f', 'name': 'u_a', 'x': 1, 'y': 0, 'z': 0, 'w': 1},
        {'op': 'webglUniform4f', 'name': 'u_b', 'x': 0, 'y': 0, 'z': 1, 'w': 1},
        {
          'op': 'webglDrawArrays',
          'mode': SoftwareWebGLContext.triangleFan,
          'first': 0,
          'count': 4,
        },
      ]);
      expect(mixExec.usedGpu, isTrue,
          reason: mixExec.fallbackReason ?? executor.logs.join(' '));
      final mixDraw = mixExec.ops.single as GpuWebGlDrawOp;
      expect(mixDraw.colors, isNotNull);
      expect(mixDraw.colors!.length, 4);
      expect((mixDraw.colors![0] >> 16) & 0xff, 255);
      expect(mixDraw.colors![1] & 0xff, 255);
    });

    test('unsupported shader and depth state fall back to software buffer', () {
      final fake = _FakeGpuDelegate();
      final backend = GpuCanvasBackend(delegate: fake);
      final executor = GpuWebGlExecutor(width: 8, height: 8, backend: backend);
      final execution = executor.execute([
        {
          'op': 'webglCreateShader',
          'id': 1,
          'type': SoftwareWebGLContext.vertexShader,
        },
        {
          'op': 'webglShaderSource',
          'shader': 1,
          'source': '''
            attribute vec2 a_pos;
            void main() { gl_Position = vec4(a_pos, 0.0, 1.0); }
          ''',
        },
        {'op': 'webglCompileShader', 'shader': 1},
        {
          'op': 'webglCreateShader',
          'id': 2,
          'type': SoftwareWebGLContext.fragmentShader,
        },
        {
          'op': 'webglShaderSource',
          'shader': 2,
          'source': '''
            precision mediump float;
            uniform float u_phase;
            void main() {
              gl_FragColor = vec4(1.0, 0.0, 0.0, 1.0);
              for (int i = 0; i < 2; i++) { }
            }
          ''',
        },
        {'op': 'webglCompileShader', 'shader': 2},
        {'op': 'webglCreateProgram', 'id': 10},
        {'op': 'webglAttachShader', 'program': 10, 'shader': 1},
        {'op': 'webglAttachShader', 'program': 10, 'shader': 2},
        {'op': 'webglLinkProgram', 'program': 10},
        {'op': 'webglUseProgram', 'program': 10},
        {'op': 'webglCreateBuffer', 'id': 20},
        {'op': 'webglBindBuffer', 'target': SoftwareWebGLContext.arrayBuffer, 'buffer': 20},
        {
          'op': 'webglBufferData',
          'target': SoftwareWebGLContext.arrayBuffer,
          'data': Float32List.fromList([-1, -1, 1, -1, 0, 1]),
        },
        {'op': 'webglEnableVertexAttribArray', 'index': 0},
        {
          'op': 'webglVertexAttribPointer',
          'index': 0,
          'size': 2,
          'type': SoftwareWebGLContext.floatType,
          'stride': 0,
          'offset': 0,
        },
        {'op': 'webglClearColor', 'r': 0, 'g': 0, 'b': 0, 'a': 1},
        {'op': 'webglClear', 'mask': SoftwareWebGLContext.colorBufferBit},
        {
          'op': 'webglDrawArrays',
          'mode': SoftwareWebGLContext.triangles,
          'first': 0,
          'count': 3,
        },
        {
          'op': 'webglReadPixels',
          'x': 4,
          'y': 4,
          'w': 1,
          'h': 1,
          'flipY': true,
          'key': 'center',
        },
      ]);
      expect(execution.usedGpu, isFalse);
      expect(execution.fallbackReason, isNotNull);
      expect(execution.readbacks.containsKey('center'), isTrue);
      expect(execution.readbacks['center']!.length, 4);
      expect(execution.softwareBuffer.getPixel(4, 4).red8, 255);
      expect(fake.vertexDraws, isEmpty);

      final depthExec = executor.execute([
        {
          'op': 'webglEnable',
          'cap': SoftwareWebGLContext.depthTest,
        },
        {
          'op': 'webglDraw',
          'width': 8,
          'height': 8,
          'mode': 4,
          'vertices': [-1, -1, 1, -1, 0, 1],
          'color': [1, 0, 0, 1],
        },
      ]);
      expect(depthExec.usedGpu, isFalse);
      expect(depthExec.fallbackReason, contains('depth'));
    });

    test('readPixelsAsync GPU→CPU readback with real Flutter delegate', () async {
      final backend = GpuCanvasBackend(
        delegate: const FlutterGpuCanvasDelegate(),
      );
      final executor = GpuWebGlExecutor(width: 8, height: 8, backend: backend);
      final execution = executor.execute([
        {
          'op': 'webglClear',
          'width': 8,
          'height': 8,
          'viewport': [0, 0, 8, 8],
          'color': [0, 0, 1, 1],
        },
        {
          'op': 'webglDraw',
          'width': 8,
          'height': 8,
          'viewport': [0, 0, 8, 8],
          'mode': 4,
          'vertices': [-1, -1, 1, -1, 0, 1],
          'color': [1, 0, 0, 1],
        },
      ]);
      expect(execution.usedGpu, isTrue);
      final gpuBytes = await execution.readPixelsAsync(
        backend,
        4,
        4,
        1,
        1,
        flipY: true,
      );
      expect(gpuBytes.length, 4);
      expect(gpuBytes[0], greaterThan(200));
      expect(gpuBytes[2], lessThan(50));
      final cpuBytes = await execution.readPixelsAsync(
        backend,
        4,
        4,
        1,
        1,
        flipY: true,
        allowGpuReadback: false,
      );
      expect(cpuBytes, gpuBytes);
    });
  });

  group('GPU buffer conversions', () {
    test('PixelBuffer ↔ RGBA bytes, flip and premultiply helpers', () {
      final buffer = PixelBuffer(2, 2);
      buffer.setPixel(0, 0, const Rgba(1, 0, 0, 1));
      buffer.setPixel(1, 0, const Rgba(0, 1, 0, 1));
      buffer.setPixel(0, 1, const Rgba(0, 0, 1, 1));
      buffer.setPixel(1, 1, const Rgba(0.5, 0.5, 0.5, 0.5));

      final bytes = rgbaBytesFromPixelBuffer(buffer);
      expect(bytes.length, 16);
      expect(bytes.sublist(0, 4), [255, 0, 0, 255]);

      final flipped = pixelBufferFromRgbaBytes(2, 2, bytes, flipY: true);
      expect(_isApproxColor(flipped.getPixel(0, 0), 0, 0, 255), isTrue);
      expect(_isApproxColor(flipped.getPixel(1, 0), 128, 128, 128, 128), isTrue);
      final same = pixelBufferFromRgbaBytes(2, 2, bytes);
      expect(_isApproxColor(same.getPixel(0, 0), 255, 0, 0), isTrue);

      final premul = premultiplyRgbaBytes(bytes);
      expect(premul[12], 64);
      expect(premul[13], 64);
      expect(premul[14], 64);
      expect(premul[15], 128);
      final straight = unpremultiplyRgbaBytes(premul);
      for (var i = 0; i < 12; i++) {
        expect(straight[i], bytes[i]);
      }
      expect(straight[12], inInclusiveRange(126, 128));
    });

    test('PixelBuffer ↔ ui.Image roundtrip', () async {
      final buffer = PixelBuffer(2, 2);
      buffer.setPixel(0, 0, const Rgba(1, 0, 0, 1));
      buffer.setPixel(1, 0, const Rgba(0, 1, 0, 1));
      buffer.setPixel(0, 1, const Rgba(0, 0, 1, 1));
      buffer.setPixel(1, 1, const Rgba(1, 1, 1, 1));
      final image = uiImageFromPixelBuffer(buffer);
      expect(image.width, 2);
      expect(image.height, 2);
      final back = await pixelBufferFromUiImage(image);
      expect(back, isNotNull);
      expect(back!.width, 2);
      expect(back.height, 2);
      expect(_isApproxColor(back.getPixel(0, 0), 255, 0, 0), isTrue);
      expect(_isApproxColor(back.getPixel(1, 0), 0, 255, 0), isTrue);
      expect(_isApproxColor(back.getPixel(0, 1), 0, 0, 255), isTrue);
      expect(_isApproxColor(back.getPixel(1, 1), 255, 255, 255), isTrue);
      image.dispose();
      final flipped = await pixelBufferFromUiImage(
        uiImageFromPixelBuffer(buffer),
        flipY: true,
      );
      expect(flipped, isNotNull);
      expect(_isApproxColor(flipped!.getPixel(0, 0), 0, 0, 255), isTrue);
    });
  });

  test('painting legacy WebGL path with optional GPU backend uses executor', () {
    final fake = _FakeGpuDelegate();
    final backend = GpuCanvasBackend(delegate: fake);
    final commands = <Map<String, dynamic>>[
      {
        'op': 'webglClear',
        'width': 8,
        'height': 8,
        'viewport': [0, 0, 8, 8],
        'color': [0, 1, 0, 1],
      },
      {
        'op': 'webglDraw',
        'width': 8,
        'height': 8,
        'viewport': [0, 0, 8, 8],
        'mode': 4,
        'vertices': [-1, -1, 1, -1, 0, 1],
        'color': [1, 0, 0, 1],
      },
    ];
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder, const ui.Rect.fromLTWH(0, 0, 16, 16));
    paintCanvasCommands(
      canvas,
      const ui.Rect.fromLTWH(0, 0, 16, 16),
      commands,
      gpuBackend: backend,
    );
    expect(fake.rectDraws.length, 1);
    expect(fake.rectDraws.single, const ui.Rect.fromLTWH(0, 0, 8, 8));
    expect(fake.vertexDraws.length, 1);
    recorder.endRecording().dispose();
  });
}
