import 'package:flutter/widgets.dart';

/// Fallback font chain applied to page text and shell text surfaces so that
/// Bengali, Devanagari, Arabic and other complex scripts can be shaped by
/// Skia/HarfBuzz instead of rendering as tofu boxes.
const List<String> fontFamilyFallback = [
  'Noto Sans Bengali',
  'Noto Sans Devanagari',
  'Noto Naskh Arabic',
  'Noto Sans Arabic',
  'Noto Sans',
  'DejaVu Sans',
  'Arial Unicode MS',
];

/// Returns [TextDirection.rtl] when the first strong directional character in
/// [text] belongs to a right-to-left script, otherwise [TextDirection.ltr].
///
/// Digits, punctuation, whitespace, combining marks and Unicode format
/// controls are skipped while scanning. [align] is accepted for call-site
/// convenience; alignment never overrides the strong-character scan and
/// defaults to LTR for neutral-only text.
TextDirection detectTextDirection(String text, {String? align}) {
  for (final rune in text.runes) {
    if (_isNeutralOrDigit(rune)) continue;
    if (_isRtlStrong(rune)) return TextDirection.rtl;
    if (_isLtrStrong(rune)) return TextDirection.ltr;
  }
  return TextDirection.ltr;
}

/// Whether [text] contains both strong RTL and strong LTR characters.
///
/// Flutter's [TextPainter] performs bidi reordering automatically once the
/// base [TextDirection] is supplied; this helper is useful for tests and for
/// opting into extra layout care on mixed-direction strings.
bool hasMixedDirectionRuns(String text) {
  var hasRtl = false;
  var hasLtr = false;
  for (final rune in text.runes) {
    if (_isNeutralOrDigit(rune)) continue;
    if (_isRtlStrong(rune)) {
      hasRtl = true;
    } else if (_isLtrStrong(rune)) {
      hasLtr = true;
    }
    if (hasRtl && hasLtr) return true;
  }
  return false;
}

/// Maps a CSS-like `text-align` value to a Flutter [TextAlign], resolving
/// logical `start` / `end` against [direction]. `left` and `right` stay
/// physical, and `center` remains centered in both directions.
TextAlign resolveTextAlign(String? align, TextDirection direction) {
  switch ((align ?? '').trim().toLowerCase()) {
    case 'center':
      return TextAlign.center;
    case 'right':
      return TextAlign.right;
    case 'left':
      return TextAlign.left;
    case 'end':
      return direction == TextDirection.rtl ? TextAlign.left : TextAlign.right;
    case 'justify':
      return TextAlign.justify;
    case 'start':
      return direction == TextDirection.rtl ? TextAlign.right : TextAlign.left;
    default:
      return direction == TextDirection.rtl ? TextAlign.right : TextAlign.left;
  }
}

bool _isNeutralOrDigit(int r) {
  // ASCII digits, punctuation and whitespace.
  if (r < 0x41) return true;
  if (r > 0x5A && r < 0x61) return true;
  if (r > 0x7A && r < 0xC0) return true;
  if (r == 0xD7 || r == 0xF7) return true;
  // Common digit ranges across scripts (Unicode Nd / bidi EN/AN weak class).
  if (_isDigitRune(r)) return true;
  // Hebrew / Arabic combining marks and punctuation (bidi NSM / neutral).
  if (r >= 0x0591 && r <= 0x05BD) return true;
  if (r == 0x05BF || (r >= 0x05C1 && r <= 0x05C2)) return true;
  if ((r >= 0x05C4 && r <= 0x05C5) || r == 0x05C7) return true;
  if (r == 0x05BE || r == 0x05C0 || r == 0x05C3 || r == 0x05C6) return true;
  if (r >= 0x05F3 && r <= 0x05F4) return true;
  if (r >= 0x0600 && r <= 0x0605) return true;
  if (r == 0x0608 || r == 0x060C || (r >= 0x061B && r <= 0x061F)) return true;
  if (r >= 0x0610 && r <= 0x061A) return true;
  if (r >= 0x064B && r <= 0x065F) return true;
  if (r == 0x0670) return true;
  if (r >= 0x066A && r <= 0x066D) return true;
  if (r >= 0x06D4 && r <= 0x06DE) return true;
  if (r == 0x06E9 || r == 0x06FD || r == 0x06FE) return true;
  if (r >= 0x06D6 && r <= 0x06ED) return true;
  // Unicode bidi controls, zero-width marks and BOM.
  if (r >= 0x200B && r <= 0x200F) return true;
  if (r >= 0x202A && r <= 0x202E) return true;
  if (r >= 0x2060 && r <= 0x2069) return true;
  if (r == 0xFEFF) return true;
  return false;
}

bool _isDigitRune(int r) {
  if (r >= 0x30 && r <= 0x39) return true;
  if (r >= 0x660 && r <= 0x669) return true;
  if (r >= 0x6F0 && r <= 0x6F9) return true;
  if (r >= 0x7C0 && r <= 0x7C9) return true;
  if (r >= 0x966 && r <= 0x96F) return true;
  if (r >= 0x9E6 && r <= 0x9EF) return true;
  if (r >= 0xA66 && r <= 0xA6F) return true;
  if (r >= 0xAE6 && r <= 0xAEF) return true;
  if (r >= 0xB66 && r <= 0xB6F) return true;
  if (r >= 0xBE6 && r <= 0xBEF) return true;
  if (r >= 0xC66 && r <= 0xC6F) return true;
  if (r >= 0xCE6 && r <= 0xCEF) return true;
  if (r >= 0xD66 && r <= 0xD6F) return true;
  if (r >= 0xDE6 && r <= 0xDEF) return true;
  if (r >= 0xE50 && r <= 0xE59) return true;
  if (r >= 0xED0 && r <= 0xED9) return true;
  if (r >= 0xF20 && r <= 0xF33) return true;
  if (r >= 0x1040 && r <= 0x1049) return true;
  if (r >= 0x1090 && r <= 0x1099) return true;
  if (r >= 0x17E0 && r <= 0x17E9) return true;
  if (r >= 0x1810 && r <= 0x1819) return true;
  if (r >= 0x1946 && r <= 0x194F) return true;
  if (r >= 0x19D0 && r <= 0x19D9) return true;
  if (r >= 0x1A80 && r <= 0x1A89) return true;
  if (r >= 0x1A90 && r <= 0x1A99) return true;
  if (r >= 0x1B50 && r <= 0x1B59) return true;
  if (r >= 0x1BB0 && r <= 0x1BB9) return true;
  if (r >= 0x1C40 && r <= 0x1C49) return true;
  if (r >= 0x1C50 && r <= 0x1C59) return true;
  if (r >= 0xA620 && r <= 0xA629) return true;
  if (r >= 0xA8D0 && r <= 0xA8D9) return true;
  if (r >= 0xA900 && r <= 0xA909) return true;
  if (r >= 0xA9D0 && r <= 0xA9D9) return true;
  if (r >= 0xA9F0 && r <= 0xA9F9) return true;
  if (r >= 0xAA50 && r <= 0xAA59) return true;
  if (r >= 0xABF0 && r <= 0xABF9) return true;
  if (r >= 0xFF10 && r <= 0xFF19) return true;
  if (r >= 0x1D7CE && r <= 0x1D7FF) return true;
  return false;
}

bool _isRtlStrong(int r) {
  if (r >= 0x0590 && r <= 0x05FF) return true; // Hebrew
  if (r >= 0x0600 && r <= 0x06FF) return true; // Arabic
  if (r >= 0x0700 && r <= 0x074F) return true; // Syriac
  if (r >= 0x0750 && r <= 0x077F) return true; // Arabic Supplement
  if (r >= 0x0780 && r <= 0x07BF) return true; // Thaana
  if (r >= 0x07C0 && r <= 0x07FF) return true; // NKo
  if (r >= 0x0800 && r <= 0x083F) return true; // Samaritan
  if (r >= 0x0840 && r <= 0x085F) return true; // Mandaic
  if (r >= 0x0860 && r <= 0x086F) return true; // Syriac Supplement
  if (r >= 0x0870 && r <= 0x089F) return true; // Arabic Extended-B
  if (r >= 0x08A0 && r <= 0x08FF) return true; // Arabic Extended-A/C
  if (r >= 0xFB1D && r <= 0xFDFF) return true; // Hebrew + Arabic Pres. A
  if (r >= 0xFE70 && r <= 0xFEFF) return true; // Arabic Pres. B
  // Historic and modern RTL scripts outside the Arabic/Hebrew blocks.
  if (r >= 0x10A00 && r <= 0x10A5F) return true; // Kharoshthi
  if (r >= 0x10A60 && r <= 0x10A7F) return true; // Old South Arabian
  if (r >= 0x10A80 && r <= 0x10A9F) return true; // Old North Arabian
  if (r >= 0x10AC0 && r <= 0x10AFF) return true; // Manichaean
  if (r >= 0x10B00 && r <= 0x10B3F) return true; // Avestan
  if (r >= 0x10B40 && r <= 0x10B5F) return true; // Inscriptional Parthian
  if (r >= 0x10B60 && r <= 0x10B7F) return true; // Inscriptional Pahlavi
  if (r >= 0x10B80 && r <= 0x10BAF) return true; // Psalter Pahlavi
  if (r >= 0x10C00 && r <= 0x10C4F) return true; // Old Turkic
  if (r >= 0x10C80 && r <= 0x10CFF) return true; // Old Hungarian
  if (r >= 0x10D00 && r <= 0x10D8F) return true; // Hanifi Rohingya / Garay
  if (r >= 0x10E80 && r <= 0x10EBF) return true; // Yezidi
  if (r >= 0x10F00 && r <= 0x10F2F) return true; // Old Sogdian
  if (r >= 0x10F30 && r <= 0x10F6F) return true; // Sogdian
  if (r >= 0x10F70 && r <= 0x10FAF) return true; // Old Uyghur
  if (r >= 0x10FB0 && r <= 0x10FDF) return true; // Chorasmian
  if (r >= 0x10FE0 && r <= 0x10FFF) return true; // Elymaic
  if (r >= 0x1E800 && r <= 0x1E8DF) return true; // Mende Kikakui
  if (r >= 0x1E900 && r <= 0x1E95F) return true; // Adlam
  return false;
}

bool _isLtrStrong(int r) {
  if (r >= 0x0041 && r <= 0x005A) return true;
  if (r >= 0x0061 && r <= 0x007A) return true;
  if (r >= 0x00C0 && r <= 0x02AF) return true; // Latin / IPA
  if (r >= 0x0370 && r <= 0x03FF) return true; // Greek
  if (r >= 0x0400 && r <= 0x052F) return true; // Cyrillic
  if (r >= 0x0530 && r <= 0x058F) return true; // Armenian
  if (r >= 0x0900 && r <= 0x0DFF) return true; // Indic scripts
  if (r >= 0x0E00 && r <= 0x0EFF) return true; // Thai / Lao
  if (r >= 0x1000 && r <= 0x109F) return true; // Myanmar
  if (r >= 0x10A0 && r <= 0x10FF) return true; // Georgian
  if (r >= 0x1100 && r <= 0x11FF) return true; // Hangul Jamo
  if (r >= 0x1200 && r <= 0x137F) return true; // Ethiopic
  if (r >= 0x13A0 && r <= 0x13FF) return true; // Cherokee
  if (r >= 0x1400 && r <= 0x167F) return true; // Canadian Aboriginal
  if (r >= 0x1680 && r <= 0x169F) return true; // Ogham
  if (r >= 0x16A0 && r <= 0x16FF) return true; // Runic
  if (r >= 0x1780 && r <= 0x17FF) return true; // Khmer
  if (r >= 0x1800 && r <= 0x18AF) return true; // Mongolian
  if (r >= 0x1E00 && r <= 0x1FFF) return true; // Latin Extended Additional
  if (r >= 0x2C00 && r <= 0x2DFF) return true; // Glagolitic/Coptic/etc.
  if (r >= 0x3040 && r <= 0x30FF) return true; // Hiragana / Katakana
  if (r >= 0x3100 && r <= 0x31BF) return true; // Bopomofo / Hangul Compat
  if (r >= 0x31F0 && r <= 0x31FF) return true; // Katakana Phonetic Ext
  if (r >= 0x3400 && r <= 0x4DBF) return true; // CJK Ext A
  if (r >= 0x4E00 && r <= 0x9FFF) return true; // CJK Unified
  if (r >= 0xA000 && r <= 0xA4CF) return true; // Yi
  if (r >= 0xA640 && r <= 0xA69F) return true; // Cyrillic Ext-B
  if (r >= 0xAC00 && r <= 0xD7AF) return true; // Hangul Syllables
  if (r >= 0xF900 && r <= 0xFAFF) return true; // CJK Compat
  if (r >= 0xFB00 && r <= 0xFB1C) return true; // Latin ligatures
  if (r >= 0xFF21 && r <= 0xFF3A) return true; // Fullwidth Latin
  if (r >= 0xFF41 && r <= 0xFF5A) return true;
  if (r >= 0x20000 && r <= 0x2FA1F) return true; // CJK Ext B-F
  return false;
}
