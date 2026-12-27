import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Captured RGB bitmap of a rendered Flutter page.
class CapturedPage {
  final int width;
  final int height;
  final Uint8List rgb;

  const CapturedPage({
    required this.width,
    required this.height,
    required this.rgb,
  });
}

/// Captures a [RepaintBoundary] as tightly packed RGB24 pixels.
/// The pixel ratio is capped so very tall pages stay within a safe texture size.
Future<CapturedPage?> captureBoundaryPixels(GlobalKey key) async {
  final object = key.currentContext?.findRenderObject();
  if (object is! RenderRepaintBoundary) return null;
  final size = object.size;
  if (size.width < 1 || size.height < 1) return null;
  final largest = math.max(size.width, size.height);
  var ratio = 2.0;
  if (largest * ratio > 6000) ratio = 6000 / largest;
  ratio = ratio.clamp(0.35, 2.0);
  final image = await object.toImage(pixelRatio: ratio);
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) return null;
    final rgba = data.buffer
        .asUint8List(data.offsetInBytes, data.lengthInBytes);
    final w = image.width;
    final h = image.height;
    final rgb = Uint8List(w * h * 3);
    var j = 0;
    for (var i = 0; i < w * h; i++) {
      final p = i * 4;
      rgb[j++] = rgba[p];
      rgb[j++] = rgba[p + 1];
      rgb[j++] = rgba[p + 2];
    }
    return CapturedPage(width: w, height: h, rgb: rgb);
  } finally {
    image.dispose();
  }
}

String _pdfText(String input) {
  final safe = input
      .replaceAll(RegExp(r'[^\x20-\x7E]'), ' ')
      .replaceAll(r'\', r'\\')
      .replaceAll('(', r'\(')
      .replaceAll(')', r'\)');
  return safe;
}

/// Builds a multi-page A4 PDF containing a captured page screenshot.
/// Long pages are sliced across pages by clipping the same image XObject.
Uint8List buildImagePdf(CapturedPage page, {String title = 'Page'}) {
  const double pageW = 595.28;
  const double pageH = 841.89;
  const double margin = 24.0;
  const double printableW = pageW - margin * 2;
  const double printableH = pageH - margin * 2;
  if (page.width <= 0 || page.height <= 0) {
    throw ArgumentError('image has empty dimensions');
  }
  final scale = printableW / page.width;
  final displayH = page.height * scale;
  final pageCount = math.max(1, (displayH / printableH).ceil());
  final compressed = zlib.encode(page.rgb);

  final objects = <List<int>>[];
  void addObject(String body) => objects.add(latin1.encode(body));
  void addStreamObject(String dict, List<int> stream) {
    final head = latin1.encode('$dict\nstream\n');
    final tail = latin1.encode('\nendstream');
    objects.add(<int>[...head, ...stream, ...tail]);
  }

  // Object 1: catalog, 2: pages, 3: image XObject, then page/content pairs.
  addObject('<< /Type /Catalog /Pages 2 0 R >>');
  final kids = <String>[];
  for (var i = 0; i < pageCount; i++) {
    kids.add('${4 + i * 2} 0 R');
  }
  addObject(
      '<< /Type /Pages /Kids [${kids.join(' ')}] /Count $pageCount >>');
  addStreamObject(
      '<< /Type /XObject /Subtype /Image /Width ${page.width} '
      '/Height ${page.height} /ColorSpace /DeviceRGB /BitsPerComponent 8 '
      '/Filter /FlateDecode /Length ${compressed.length} >>',
      compressed);

  for (var i = 0; i < pageCount; i++) {
    final pageNum = 4 + i * 2;
    final contentNum = pageNum + 1;
    // Place the full image so page i reveals its next vertical slice.
    final imageY = pageH - margin - displayH + i * printableH;
    final content = latin1.encode(
      'q\n'
      '$margin $margin $printableW $printableH re W n\n'
      '$printableW 0 0 ${displayH.toStringAsFixed(3)} '
      '$margin ${imageY.toStringAsFixed(3)} cm\n'
      '/Im0 Do\n'
      'Q\n',
    );
    addObject(
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 $pageW $pageH] '
        '/Resources << /XObject << /Im0 3 0 R >> >> '
        '/Contents $contentNum 0 R >>');
    addStreamObject('<< /Length ${content.length} >>', content);
  }

  final infoNum = objects.length + 1;
  addObject(
      '<< /Title (${_pdfText(title)}) /Producer (Rust Browser) >>');

  final out = BytesBuilder();
  out.add(latin1.encode('%PDF-1.4\n'));
  out.add(<int>[0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A]);
  final offsets = <int>[];
  for (final obj in objects) {
    offsets.add(out.length);
    out.add(latin1.encode('${offsets.length} 0 obj\n'));
    out.add(obj);
    out.add(latin1.encode('\nendobj\n'));
  }
  final xrefPos = out.length;
  final xref = StringBuffer()
    ..writeln('xref')
    ..writeln('0 ${objects.length + 1}')
    ..writeln('0000000000 65535 f ');
  for (final off in offsets) {
    xref.writeln('${off.toString().padLeft(10, '0')} 00000 n ');
  }
  xref
    ..writeln('trailer')
    ..writeln('<< /Size ${objects.length + 1} /Root 1 0 R '
        '/Info $infoNum 0 R >>')
    ..writeln('startxref')
    ..writeln(xrefPos)
    ..writeln('%%EOF');
  out.add(latin1.encode(xref.toString()));
  return out.toBytes();
}
