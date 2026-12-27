import 'dart:math' as math;
import 'dart:typed_data';

import 'canvas_color.dart';

/// Canvas 2D / CSS compositing modes supported by the CPU rasterizer.
enum CanvasComposite {
  sourceOver,
  sourceIn,
  sourceOut,
  sourceAtop,
  destinationOver,
  destinationIn,
  destinationOut,
  destinationAtop,
  lighter,
  copy,
  xor,
  clear,
  multiply,
  screen,
  overlay,
  darken,
  lighten,
  colorDodge,
  colorBurn,
  hardLight,
  softLight,
  difference,
  exclusion,
  hue,
  saturation,
  color,
  luminosity,
}

/// Parses a Canvas `globalCompositeOperation` keyword.
CanvasComposite parseSoftwareComposite(String? raw) {
  switch ((raw ?? '').trim().toLowerCase()) {
    case 'source-in':
    case 'sourcein':
      return CanvasComposite.sourceIn;
    case 'source-out':
    case 'sourceout':
      return CanvasComposite.sourceOut;
    case 'source-atop':
    case 'sourceatop':
      return CanvasComposite.sourceAtop;
    case 'destination-over':
    case 'destinationover':
      return CanvasComposite.destinationOver;
    case 'destination-in':
    case 'destinationin':
      return CanvasComposite.destinationIn;
    case 'destination-out':
    case 'destinationout':
    case 'erase':
      return CanvasComposite.destinationOut;
    case 'destination-atop':
    case 'destinationatop':
      return CanvasComposite.destinationAtop;
    case 'lighter':
    case 'plus-lighter':
    case 'pluslighter':
      return CanvasComposite.lighter;
    case 'copy':
      return CanvasComposite.copy;
    case 'xor':
      return CanvasComposite.xor;
    case 'clear':
      return CanvasComposite.clear;
    case 'multiply':
      return CanvasComposite.multiply;
    case 'screen':
      return CanvasComposite.screen;
    case 'overlay':
      return CanvasComposite.overlay;
    case 'darken':
      return CanvasComposite.darken;
    case 'lighten':
      return CanvasComposite.lighten;
    case 'color-dodge':
      return CanvasComposite.colorDodge;
    case 'color-burn':
      return CanvasComposite.colorBurn;
    case 'hard-light':
      return CanvasComposite.hardLight;
    case 'soft-light':
      return CanvasComposite.softLight;
    case 'difference':
      return CanvasComposite.difference;
    case 'exclusion':
      return CanvasComposite.exclusion;
    case 'hue':
      return CanvasComposite.hue;
    case 'saturation':
      return CanvasComposite.saturation;
    case 'color':
      return CanvasComposite.color;
    case 'luminosity':
      return CanvasComposite.luminosity;
    case 'source-over':
    case 'normal':
    case '':
    default:
      return CanvasComposite.sourceOver;
  }
}

double _c(double v) => v.isNaN ? 0.0 : v.clamp(0.0, 1.0).toDouble();

double _lum(double r, double g, double b) => 0.3 * r + 0.59 * g + 0.11 * b;

List<double> _clipColor(double r, double g, double b) {
  final l = _lum(r, g, b);
  final mn = math.min(r, math.min(g, b));
  final mx = math.max(r, math.max(g, b));
  double rr = r, gg = g, bb = b;
  if (mn < 0) {
    final denom = l - mn;
    if (denom.abs() > 1e-12) {
      rr = l + ((r - l) * l) / denom;
      gg = l + ((g - l) * l) / denom;
      bb = l + ((b - l) * l) / denom;
    }
  } else if (mx > 1) {
    final denom = mx - l;
    if (denom.abs() > 1e-12) {
      rr = l + ((r - l) * (1 - l)) / denom;
      gg = l + ((g - l) * (1 - l)) / denom;
      bb = l + ((b - l) * (1 - l)) / denom;
    }
  }
  return [_c(rr), _c(gg), _c(bb)];
}

List<double> _setLum(double r, double g, double b, double l) {
  final d = l - _lum(r, g, b);
  return _clipColor(r + d, g + d, b + d);
}

double _sat(double r, double g, double b) =>
    math.max(r, math.max(g, b)) - math.min(r, math.min(g, b));

List<double> _setSat(double r, double g, double b, double s) {
  final mx = math.max(r, math.max(g, b));
  final mn = math.min(r, math.min(g, b));
  if (mx == mn) return [0, 0, 0];
  double f(double v) => (v - mn) * s / (mx - mn);
  return [f(r), f(g), f(b)];
}

double _blendChannel(CanvasComposite mode, double cb, double cs) {
  switch (mode) {
    case CanvasComposite.multiply:
      return cb * cs;
    case CanvasComposite.screen:
      return cb + cs - cb * cs;
    case CanvasComposite.overlay:
      return cb <= 0.5 ? 2 * cs * cb : 1 - 2 * (1 - cs) * (1 - cb);
    case CanvasComposite.darken:
      return math.min(cb, cs);
    case CanvasComposite.lighten:
      return math.max(cb, cs);
    case CanvasComposite.colorDodge:
      if (cb <= 0) return 0;
      if (cs >= 1) return 1;
      return math.min(1, cb / (1 - cs));
    case CanvasComposite.colorBurn:
      if (cb >= 1) return 1;
      if (cs <= 0) return 0;
      return 1 - math.min(1, (1 - cb) / cs);
    case CanvasComposite.hardLight:
      return cs <= 0.5
          ? 2 * cs * cb
          : 1 - 2 * (1 - cs) * (1 - cb);
    case CanvasComposite.softLight:
      if (cs <= 0.5) {
        return cb - (1 - 2 * cs) * cb * (1 - cb);
      }
      final d = cb <= 0.25
          ? ((16 * cb - 12) * cb + 4) * cb
          : math.sqrt(cb);
      return cb + (2 * cs - 1) * (d - cb);
    case CanvasComposite.difference:
      return (cb - cs).abs();
    case CanvasComposite.exclusion:
      return cb + cs - 2 * cb * cs;
    case CanvasComposite.sourceOver:
    case CanvasComposite.sourceIn:
    case CanvasComposite.sourceOut:
    case CanvasComposite.sourceAtop:
    case CanvasComposite.destinationOver:
    case CanvasComposite.destinationIn:
    case CanvasComposite.destinationOut:
    case CanvasComposite.destinationAtop:
    case CanvasComposite.lighter:
    case CanvasComposite.copy:
    case CanvasComposite.xor:
    case CanvasComposite.clear:
    case CanvasComposite.hue:
    case CanvasComposite.saturation:
    case CanvasComposite.color:
    case CanvasComposite.luminosity:
      return cs;
  }
}

bool _isSeparableBlend(CanvasComposite m) {
  switch (m) {
    case CanvasComposite.multiply:
    case CanvasComposite.screen:
    case CanvasComposite.overlay:
    case CanvasComposite.darken:
    case CanvasComposite.lighten:
    case CanvasComposite.colorDodge:
    case CanvasComposite.colorBurn:
    case CanvasComposite.hardLight:
    case CanvasComposite.softLight:
    case CanvasComposite.difference:
    case CanvasComposite.exclusion:
      return true;
    default:
      return false;
  }
}

bool _isNonSeparableBlend(CanvasComposite m) {
  switch (m) {
    case CanvasComposite.hue:
    case CanvasComposite.saturation:
    case CanvasComposite.color:
    case CanvasComposite.luminosity:
      return true;
    default:
      return false;
  }
}

/// Blends a straight-alpha source color into the RGBA bytes at [offset].
///
/// [sr], [sg], [sb], [sa] are straight source components (0..1) and [sa]
/// already includes coverage/globalAlpha factors.
void blendRgbaIntoBytes(
  Uint8List data,
  int offset,
  double sr,
  double sg,
  double sb,
  double sa,
  CanvasComposite mode,
) {
  final as = _c(sa);
  final dr = data[offset] / 255.0;
  final dg = data[offset + 1] / 255.0;
  final db = data[offset + 2] / 255.0;
  final ab = data[offset + 3] / 255.0;

  if (mode == CanvasComposite.clear) {
    data[offset] = 0;
    data[offset + 1] = 0;
    data[offset + 2] = 0;
    data[offset + 3] = 0;
    return;
  }
  if (mode == CanvasComposite.copy) {
    data[offset] = _c(sr * 1.0).mul255;
    data[offset + 1] = _c(sg).mul255;
    data[offset + 2] = _c(sb).mul255;
    data[offset + 3] = _c(as).mul255;
    return;
  }
  if (as <= 0 && mode != CanvasComposite.destinationOver) return;

  double outA;
  double outR;
  double outG;
  double outB;

  if (_isSeparableBlend(mode) || _isNonSeparableBlend(mode)) {
    double br, bg, bb;
    if (_isSeparableBlend(mode)) {
      br = _c(_blendChannel(mode, _c(dr), _c(sr)));
      bg = _c(_blendChannel(mode, _c(dg), _c(sg)));
      bb = _c(_blendChannel(mode, _c(db), _c(sb)));
    } else {
      final cs = [_c(sr), _c(sg), _c(sb)];
      final cb = [_c(dr), _c(dg), _c(db)];
      List<double> res;
      switch (mode) {
        case CanvasComposite.hue:
          res = _setLum(
            _setSat(cs[0], cs[1], cs[2], _sat(cb[0], cb[1], cb[2]))[0],
            _setSat(cs[0], cs[1], cs[2], _sat(cb[0], cb[1], cb[2]))[1],
            _setSat(cs[0], cs[1], cs[2], _sat(cb[0], cb[1], cb[2]))[2],
            _lum(cb[0], cb[1], cb[2]),
          );
          break;
        case CanvasComposite.saturation:
          final s = _setSat(cb[0], cb[1], cb[2], _sat(cs[0], cs[1], cs[2]));
          res = _setLum(s[0], s[1], s[2], _lum(cb[0], cb[1], cb[2]));
          break;
        case CanvasComposite.color:
          res = _setLum(cs[0], cs[1], cs[2], _lum(cb[0], cb[1], cb[2]));
          break;
        case CanvasComposite.luminosity:
          res = _setLum(cb[0], cb[1], cb[2], _lum(cs[0], cs[1], cs[2]));
          break;
        default:
          res = cs;
      }
      br = res[0];
      bg = res[1];
      bb = res[2];
    }
    // W3C compositing: source-over with blend function B(Cb, Cs).
    outA = as + ab * (1 - as);
    final pr = as * (1 - ab) * sr + as * ab * br + (1 - as) * ab * dr;
    final pg = as * (1 - ab) * sg + as * ab * bg + (1 - as) * ab * dg;
    final pb = as * (1 - ab) * sb + as * ab * bb + (1 - as) * ab * db;
    outR = outA <= 1e-9 ? 0 : pr / outA;
    outG = outA <= 1e-9 ? 0 : pg / outA;
    outB = outA <= 1e-9 ? 0 : pb / outA;
  } else {
    final spr = as * sr;
    final spg = as * sg;
    final spb = as * sb;
    final dpr = ab * dr;
    final dpg = ab * dg;
    final dpb = ab * db;
    double pr = 0, pg = 0, pb = 0;
    switch (mode) {
      case CanvasComposite.sourceIn:
        outA = as * ab;
        pr = spr * ab;
        pg = spg * ab;
        pb = spb * ab;
        break;
      case CanvasComposite.sourceOut:
        outA = as * (1 - ab);
        pr = spr * (1 - ab);
        pg = spg * (1 - ab);
        pb = spb * (1 - ab);
        break;
      case CanvasComposite.sourceAtop:
        outA = ab;
        pr = spr * ab + dpr * (1 - as);
        pg = spg * ab + dpg * (1 - as);
        pb = spb * ab + dpb * (1 - as);
        break;
      case CanvasComposite.destinationOver:
        outA = ab + as * (1 - ab);
        pr = dpr + spr * (1 - ab);
        pg = dpg + spg * (1 - ab);
        pb = dpb + spb * (1 - ab);
        break;
      case CanvasComposite.destinationIn:
        outA = ab * as;
        pr = dpr * as;
        pg = dpg * as;
        pb = dpb * as;
        break;
      case CanvasComposite.destinationOut:
        outA = ab * (1 - as);
        pr = dpr * (1 - as);
        pg = dpg * (1 - as);
        pb = dpb * (1 - as);
        break;
      case CanvasComposite.destinationAtop:
        outA = as;
        pr = spr * (1 - ab) + dpr * as;
        pg = spg * (1 - ab) + dpg * as;
        pb = spb * (1 - ab) + dpb * as;
        break;
      case CanvasComposite.lighter:
        outA = _c(as + ab);
        pr = _c(spr + dpr);
        pg = _c(spg + dpg);
        pb = _c(spb + dpb);
        break;
      case CanvasComposite.xor:
        outA = as * (1 - ab) + ab * (1 - as);
        pr = spr * (1 - ab) + dpr * (1 - as);
        pg = spg * (1 - ab) + dpg * (1 - as);
        pb = spb * (1 - ab) + dpb * (1 - as);
        break;
      case CanvasComposite.sourceOver:
      default:
        outA = as + ab * (1 - as);
        pr = spr + dpr * (1 - as);
        pg = spg + dpg * (1 - as);
        pb = spb + dpb * (1 - as);
        break;
    }
    if (outA <= 1e-9) {
      outR = 0;
      outG = 0;
      outB = 0;
    } else {
      outR = _c(pr / outA);
      outG = _c(pg / outA);
      outB = _c(pb / outA);
    }
  }

  data[offset] = _c(outR).mul255;
  data[offset + 1] = _c(outG).mul255;
  data[offset + 2] = _c(outB).mul255;
  data[offset + 3] = _c(outA).mul255;
}

extension _Mul255 on double {
  int get mul255 => (this * 255.0).round().clamp(0, 255);
}

/// A CPU RGBA8 pixel buffer with top-left origin and straight alpha storage.
///
/// Allocations are capped at [maxDimension] per side and [maxPixels] total to
/// keep malformed canvas/WebGL recordings from exhausting memory.
class PixelBuffer {
  static const int maxDimension = 8192;
  static const int maxPixels = 16 * 1024 * 1024;

  final int width;
  final int height;
  final Uint8List data;

  PixelBuffer(this.width, this.height, {Uint8List? data})
      : data = data ??
            Uint8List(
                (math.max(0, width) * math.max(0, height) * 4).toInt()) {
    if (width < 0 ||
        height < 0 ||
        width > maxDimension ||
        height > maxDimension ||
        width * height > maxPixels) {
      throw ArgumentError(
          'PixelBuffer ${width}x$height exceeds software raster caps '
          '($maxDimension per side, $maxPixels pixels)');
    }
    final expected = math.max(0, width) * math.max(0, height) * 4;
    if (this.data.length != expected) {
      throw ArgumentError(
          'PixelBuffer data length ${this.data.length} != expected $expected');
    }
  }

  factory PixelBuffer.fromRgba(int width, int height, List<int> bytes) {
    final out = Uint8List(width * height * 4);
    final n = math.min(out.length, bytes.length);
    for (var i = 0; i < n; i++) {
      final v = bytes[i];
      out[i] = v.clamp(0, 255);
    }
    return PixelBuffer(width, height, data: out);
  }

  int get length => data.length;
  bool contains(int x, int y) => x >= 0 && y >= 0 && x < width && y < height;

  Rgba getPixel(int x, int y) {
    if (!contains(x, y)) return Rgba.transparent;
    final i = (y * width + x) * 4;
    return Rgba(
      data[i] / 255.0,
      data[i + 1] / 255.0,
      data[i + 2] / 255.0,
      data[i + 3] / 255.0,
    );
  }

  void setPixel(int x, int y, Rgba color) {
    if (!contains(x, y)) return;
    final i = (y * width + x) * 4;
    data[i] = color.red8;
    data[i + 1] = color.green8;
    data[i + 2] = color.blue8;
    data[i + 3] = color.alpha8;
  }

  void blendPixel(
    int x,
    int y,
    Rgba src,
    CanvasComposite mode, {
    double coverage = 1.0,
  }) {
    if (!contains(x, y) || coverage <= 0) return;
    final i = (y * width + x) * 4;
    blendRgbaIntoBytes(
      data,
      i,
      src.r,
      src.g,
      src.b,
      src.a * coverage.clamp(0.0, 1.0),
      mode,
    );
  }

  void blendIndex(int index, Rgba src, CanvasComposite mode,
      {double coverage = 1.0}) {
    if (index < 0 || index + 3 >= data.length || coverage <= 0) return;
    blendRgbaIntoBytes(
      data,
      index,
      src.r,
      src.g,
      src.b,
      src.a * coverage.clamp(0.0, 1.0),
      mode,
    );
  }

  void clear() => data.fillRange(0, data.length, 0);

  void fill(Rgba color) {
    final r = color.red8, g = color.green8, b = color.blue8, a = color.alpha8;
    for (var i = 0; i < data.length; i += 4) {
      data[i] = r;
      data[i + 1] = g;
      data[i + 2] = b;
      data[i + 3] = a;
    }
  }

  void fillRect(int x, int y, int w, int h, Rgba color) {
    final x0 = x.clamp(0, width);
    final y0 = y.clamp(0, height);
    final x1 = (x + w).clamp(0, width);
    final y1 = (y + h).clamp(0, height);
    final r = color.red8, g = color.green8, b = color.blue8, a = color.alpha8;
    for (var yy = y0; yy < y1; yy++) {
      for (var xx = x0; xx < x1; xx++) {
        final i = (yy * width + xx) * 4;
        data[i] = r;
        data[i + 1] = g;
        data[i + 2] = b;
        data[i + 3] = a;
      }
    }
  }

  PixelBuffer clone() =>
      PixelBuffer(width, height, data: Uint8List.fromList(data));

  PixelBuffer subImage(int x, int y, int w, int h) {
    final out = PixelBuffer(w, h);
    for (var row = 0; row < h; row++) {
      final sy = y + row;
      if (sy < 0 || sy >= height) continue;
      for (var col = 0; col < w; col++) {
        final sx = x + col;
        if (sx < 0 || sx >= width) continue;
        final si = (sy * width + sx) * 4;
        final di = (row * w + col) * 4;
        out.data[di] = data[si];
        out.data[di + 1] = data[si + 1];
        out.data[di + 2] = data[si + 2];
        out.data[di + 3] = data[si + 3];
      }
    }
    return out;
  }

  /// Copies [src] into this buffer at [x],[y], optionally alpha blending.
  void drawBuffer(
    PixelBuffer src,
    int x,
    int y, {
    CanvasComposite mode = CanvasComposite.sourceOver,
    double alpha = 1.0,
  }) {
    for (var row = 0; row < src.height; row++) {
      final dy = y + row;
      if (dy < 0 || dy >= height) continue;
      for (var col = 0; col < src.width; col++) {
        final dx = x + col;
        if (dx < 0 || dx >= width) continue;
        final si = (row * src.width + col) * 4;
        final a = (src.data[si + 3] / 255.0) * alpha;
        if (a <= 0 && mode != CanvasComposite.copy) continue;
        final di = (dy * width + dx) * 4;
        blendRgbaIntoBytes(
          data,
          di,
          src.data[si] / 255.0,
          src.data[si + 1] / 255.0,
          src.data[si + 2] / 255.0,
          a,
          mode,
        );
      }
    }
  }

  /// Overwrites a rectangle with raw straight RGBA bytes (putImageData).
  void writePixels(
    int x,
    int y,
    int w,
    int h,
    Uint8List bytes, {
    int srcOffset = 0,
    int? srcStride,
  }) {
    if (w <= 0 || h <= 0) return;
    final stride = srcStride ?? w * 4;
    for (var row = 0; row < h; row++) {
      final dy = y + row;
      if (dy < 0 || dy >= height) continue;
      for (var col = 0; col < w; col++) {
        final dx = x + col;
        if (dx < 0 || dx >= width) continue;
        final si = srcOffset + row * stride + col * 4;
        if (si + 3 >= bytes.length) continue;
        final di = (dy * width + dx) * 4;
        data[di] = bytes[si];
        data[di + 1] = bytes[si + 1];
        data[di + 2] = bytes[si + 2];
        data[di + 3] = bytes[si + 3];
      }
    }
  }

  /// Reads RGBA bytes; [bottomUp] flips rows (WebGL readPixels orientation).
  Uint8List readPixels(
    int x,
    int y,
    int w,
    int h, {
    bool bottomUp = false,
  }) {
    final out = Uint8List((math.max(0, w) * math.max(0, h) * 4).toInt());
    if (w <= 0 || h <= 0) return out;
    for (var row = 0; row < h; row++) {
      final sy = bottomUp ? (y + h - 1 - row) : (y + row);
      if (sy < 0 || sy >= height) continue;
      for (var col = 0; col < w; col++) {
        final sx = x + col;
        if (sx < 0 || sx >= width) continue;
        final si = (sy * width + sx) * 4;
        final di = (row * w + col) * 4;
        out[di] = data[si];
        out[di + 1] = data[si + 1];
        out[di + 2] = data[si + 2];
        out[di + 3] = data[si + 3];
      }
    }
    return out;
  }

  /// Nearest-neighbor sample with normalized coordinates (0..1).
  Rgba sampleNearest(double u, double v, {bool clamp = true}) {
    if (width <= 0 || height <= 0) return Rgba.transparent;
    double fu = u, fv = v;
    if (clamp) {
      fu = fu.clamp(0.0, 0.999999);
      fv = fv.clamp(0.0, 0.999999);
    } else {
      fu -= fu.floorToDouble();
      fv -= fv.floorToDouble();
    }
    final ix = (fu * width).floor().clamp(0, width - 1);
    final iy = (fv * height).floor().clamp(0, height - 1);
    return getPixel(ix, iy);
  }

  /// Bilinear sample with normalized coordinates (0..1), premultiplied.
  Rgba sampleBilinear(double u, double v, {bool clamp = true}) {
    if (width <= 0 || height <= 0) return Rgba.transparent;
    double fu = u, fv = v;
    if (clamp) {
      fu = fu.clamp(0.0, 1.0);
      fv = fv.clamp(0.0, 1.0);
    } else {
      fu -= fu.floorToDouble();
      fv -= fv.floorToDouble();
    }
    final fx = fu * width - 0.5;
    final fy = fv * height - 0.5;
    final x0 = fx.floor();
    final y0 = fy.floor();
    final tx = fx - x0;
    final ty = fy - y0;

    List<double> premul(int x, int y) {
      int ix = x, iy = y;
      if (clamp) {
        ix = ix.clamp(0, width - 1);
        iy = iy.clamp(0, height - 1);
      } else {
        ix = ix % width;
        if (ix < 0) ix += width;
        iy = iy % height;
        if (iy < 0) iy += height;
      }
      final c = getPixel(ix, iy);
      return [c.r * c.a, c.g * c.a, c.b * c.a, c.a];
    }

    final c00 = premul(x0, y0);
    final c10 = premul(x0 + 1, y0);
    final c01 = premul(x0, y0 + 1);
    final c11 = premul(x0 + 1, y0 + 1);
    double mix(int i) {
      final top = c00[i] + (c10[i] - c00[i]) * tx;
      final bot = c01[i] + (c11[i] - c01[i]) * tx;
      return top + (bot - top) * ty;
    }

    final a = _c(mix(3));
    if (a <= 1e-9) return Rgba.transparent;
    return Rgba(
      _c(mix(0) / a),
      _c(mix(1) / a),
      _c(mix(2) / a),
      a,
    );
  }

  /// Quality preset naming conformance helper; clones the buffer.
  PixelBuffer copy() => clone();
}

/// Canvas `ImageData`-compatible raw RGBA container.
class SoftwareImageData {
  final int width;
  final int height;
  final Uint8List data;

  SoftwareImageData(this.width, this.height, [Uint8List? data])
      : data = data ??
            Uint8List(
                (math.max(0, width) * math.max(0, height) * 4).toInt()) {
    final expected = math.max(0, width) * math.max(0, height) * 4;
    if (this.data.length != expected) {
      throw ArgumentError(
          'SoftwareImageData length ${this.data.length} != $expected');
    }
  }

  factory SoftwareImageData.fromBuffer(PixelBuffer buffer) =>
      SoftwareImageData(
          buffer.width, buffer.height, Uint8List.fromList(buffer.data));
}
