import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/ui/pdf_export.dart';

void main() {
  test('buildImagePdf emits a valid single-page image PDF', () {
    final rgb = Uint8List.fromList(List<int>.filled(4 * 4 * 3, 200));
    final pdf = buildImagePdf(
      CapturedPage(width: 4, height: 4, rgb: rgb),
      title: 'Hello (PDF)',
    );
    final text = latin1.decode(pdf);
    expect(text.startsWith('%PDF-1.4'), isTrue);
    expect(text.contains('/Count 1'), isTrue);
    expect(text.contains('/Filter /FlateDecode'), isTrue);
    expect(text.contains('/Title (Hello \\(PDF\\))'), isTrue);
    expect(text.trimRight().endsWith('%%EOF'), isTrue);
    // Every xref offset must point at an "N 0 obj" header.
    final xrefStart = text.lastIndexOf('\nxref\n') + 1;
    final xrefLines = text.substring(xrefStart).split('\n');
    final declared = xrefLines[1].split(' ').last;
    final count = int.parse(declared);
    expect(count, greaterThanOrEqualTo(5));
    for (var i = 1; i < count; i++) {
      final line = xrefLines[2 + i];
      final offset = int.parse(line.substring(0, 10));
      expect(text.substring(offset, offset + 6), matches(RegExp(r'^\d+ 0 o')));
    }
  });

  test('buildImagePdf slices tall pages across multiple A4 pages', () {
    // Aspect ratio 1:2 exceeds one A4 printable page height but fits in two.
    final rgb = Uint8List.fromList(List<int>.filled(10 * 20 * 3, 128));
    final pdf = buildImagePdf(
      CapturedPage(width: 10, height: 20, rgb: rgb),
      title: 'Tall page',
    );
    final text = latin1.decode(pdf);
    expect(text.contains('/Count 2'), isTrue);
    expect(text.contains('/Im0 Do'), isTrue);
    expect(text.trimRight().endsWith('%%EOF'), isTrue);
  });
}
