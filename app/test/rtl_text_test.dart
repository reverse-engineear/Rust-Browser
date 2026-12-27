import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/ui/text_direction.dart';

void main() {
  group('detectTextDirection', () {
    test('detects right-to-left scripts', () {
      expect(detectTextDirection('مرحبا بالعالم'), TextDirection.rtl);
      expect(detectTextDirection('שלום עולם'), TextDirection.rtl);
      expect(detectTextDirection('سلام دنیا'), TextDirection.rtl);
      expect(detectTextDirection('ܫܠܡܐ'), TextDirection.rtl); // Syriac
      expect(detectTextDirection('ދިވެހި'), TextDirection.rtl); // Thaana
      expect(detectTextDirection('ߒߞߏ'), TextDirection.rtl); // NKo
      expect(
        detectTextDirection(String.fromCharCode(0x10A00)),
        TextDirection.rtl,
      ); // Kharoshthi
    });

    test('detects left-to-right scripts', () {
      expect(detectTextDirection('Hello world'), TextDirection.ltr);
      expect(detectTextDirection('বাংলা লেখা'), TextDirection.ltr);
      expect(detectTextDirection('नमस्ते दुनिया'), TextDirection.ltr);
      expect(detectTextDirection('日本語'), TextDirection.ltr);
    });

    test('defaults to LTR for neutral, punctuation, and digits only', () {
      expect(detectTextDirection(''), TextDirection.ltr);
      expect(detectTextDirection('   '), TextDirection.ltr);
      expect(detectTextDirection('123 456 !!!'), TextDirection.ltr);
      expect(detectTextDirection('١٢٣ ٤٥٦'), TextDirection.ltr);
      expect(detectTextDirection('... -- ()'), TextDirection.ltr);
    });

    test('uses the first strong character for mixed-direction text', () {
      expect(detectTextDirection('Hello مرحبا'), TextDirection.ltr);
      expect(detectTextDirection('مرحبا Hello'), TextDirection.rtl);
      expect(detectTextDirection('123 مرحبا'), TextDirection.rtl);
      expect(detectTextDirection('123 Hello'), TextDirection.ltr);
      expect(detectTextDirection('  - שלום 123'), TextDirection.rtl);
    });

    test('detects mixed-direction runs', () {
      expect(hasMixedDirectionRuns('Hello مرحبا'), isTrue);
      expect(hasMixedDirectionRuns('مرحبا 123'), isFalse);
      expect(hasMixedDirectionRuns('বাংলা 123'), isFalse);
    });
  });

  group('resolveTextAlign', () {
    test('resolves start/end against direction', () {
      expect(resolveTextAlign('start', TextDirection.ltr), TextAlign.left);
      expect(resolveTextAlign('start', TextDirection.rtl), TextAlign.right);
      expect(resolveTextAlign('end', TextDirection.ltr), TextAlign.right);
      expect(resolveTextAlign('end', TextDirection.rtl), TextAlign.left);
    });

    test('keeps physical and centered alignment', () {
      expect(resolveTextAlign('left', TextDirection.rtl), TextAlign.left);
      expect(resolveTextAlign('right', TextDirection.ltr), TextAlign.right);
      expect(resolveTextAlign('center', TextDirection.rtl), TextAlign.center);
      expect(resolveTextAlign(null, TextDirection.ltr), TextAlign.left);
    });
  });

  test('font fallback chain covers complex scripts', () {
    expect(fontFamilyFallback, contains('Noto Sans Bengali'));
    expect(fontFamilyFallback, contains('Noto Sans Devanagari'));
    expect(fontFamilyFallback, contains('Noto Naskh Arabic'));
  });
}
