import 'dart:convert';

import 'package:flutter/services.dart';

/// Maximum number of web fonts loaded per page.
const int kMaxWebFonts = 8;

/// Maximum total font bytes loaded per page (5 MB).
const int kMaxWebFontTotalBytes = 5 * 1024 * 1024;

const Set<String> _supportedFontFormats = {
  '',
  'woff2',
  'woff',
  'truetype',
  'ttf',
  'opentype',
  'otf',
  'collection',
  'woff2-variations',
};

/// One resolved CSS `@font-face` rule.
class WebFontFace {
  final String family;
  final String url;
  final String format;
  final String weight;
  final String style;
  final String display;

  const WebFontFace({
    required this.family,
    required this.url,
    this.format = '',
    this.weight = 'normal',
    this.style = 'normal',
    this.display = 'auto',
  });

  int get weightNumber {
    final w = weight.trim().toLowerCase();
    if (w == 'bold' || w == 'bolder') return 700;
    if (w == 'normal' || w == 'lighter') return 400;
    return int.tryParse(w) ?? 400;
  }

  @override
  String toString() => 'WebFontFace($family, $url, $format)';
}

String _stripCssComments(String css) {
  final out = StringBuffer();
  var i = 0;
  while (i < css.length) {
    final start = css.indexOf('/*', i);
    if (start < 0) {
      out.write(css.substring(i));
      break;
    }
    out.write(css.substring(i, start));
    final end = css.indexOf('*/', start + 2);
    if (end < 0) break;
    out.write(' ');
    i = end + 2;
  }
  return out.toString();
}

/// Extracts the concatenated text of all `<style>` elements in [html].
String inlineStyleCssFromHtml(String html) {
  final re = RegExp(r'<style\b[^>]*>([\s\S]*?)</style>',
      caseSensitive: false);
  return re.allMatches(html).map((m) => m.group(1) ?? '').join('\n');
}

String _unescapeCssIdent(String value) {
  return value.replaceAllMapped(RegExp(r'\\([0-9a-fA-F]{1,6}\s?|.)'), (m) {
    final body = m.group(1)!;
    if (RegExp(r'^[0-9a-fA-F]').hasMatch(body)) {
      final hex = body.trim();
      final code = int.tryParse(hex, radix: 16);
      if (code != null && code > 0) return String.fromCharCode(code);
      return '';
    }
    return body;
  });
}

String _parseFamily(String raw) {
  final parts = _splitTopLevelCommas(raw);
  final first = parts.isEmpty ? '' : parts.first;
  var fam = first.trim();
  if (fam.length >= 2 &&
      ((fam.startsWith('"') && fam.endsWith('"')) ||
          (fam.startsWith("'") && fam.endsWith("'")))) {
    fam = fam.substring(1, fam.length - 1);
  }
  return _unescapeCssIdent(fam).trim();
}

List<String> _splitTopLevelCommas(String input) {
  final out = <String>[];
  final cur = StringBuffer();
  var paren = 0;
  var quote = '';
  for (var i = 0; i < input.length; i++) {
    final ch = input[i];
    if (quote.isNotEmpty) {
      cur.write(ch);
      if (ch == quote && (i == 0 || input[i - 1] != '\\')) quote = '';
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
      cur.write(ch);
      continue;
    }
    if (ch == '(') paren++;
    if (ch == ')' && paren > 0) paren--;
    if (ch == ',' && paren == 0) {
      out.add(cur.toString());
      cur.clear();
      continue;
    }
    cur.write(ch);
  }
  out.add(cur.toString());
  return out;
}

List<List<String>> _splitDeclarations(String body) {
  final out = <List<String>>[];
  final cur = StringBuffer();
  var paren = 0;
  var quote = '';
  void flush() {
    final part = cur.toString();
    cur.clear();
    final colon = part.indexOf(':');
    if (colon <= 0) return;
    final key = part.substring(0, colon).trim().toLowerCase();
    final value = part.substring(colon + 1).trim();
    if (key.isNotEmpty && value.isNotEmpty) out.add([key, value]);
  }

  for (var i = 0; i < body.length; i++) {
    final ch = body[i];
    if (quote.isNotEmpty) {
      cur.write(ch);
      if (ch == quote && (i == 0 || body[i - 1] != '\\')) quote = '';
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
      cur.write(ch);
      continue;
    }
    if (ch == '(') paren++;
    if (ch == ')' && paren > 0) paren--;
    if (ch == ';' && paren == 0) {
      flush();
      continue;
    }
    cur.write(ch);
  }
  flush();
  return out;
}

int? _findBlockEnd(String css, int start) {
  var depth = 1;
  var quote = '';
  for (var i = start; i < css.length; i++) {
    final ch = css[i];
    if (quote.isNotEmpty) {
      if (ch == quote && (i == 0 || css[i - 1] != '\\')) quote = '';
      continue;
    }
    if (ch == '"' || ch == "'") {
      quote = ch;
      continue;
    }
    if (ch == '{') depth++;
    if (ch == '}') {
      depth--;
      if (depth == 0) return i;
    }
  }
  return null;
}

String? resolveWebFontUrl(String rawUrl, String baseUrl) {
  final raw = rawUrl.trim();
  if (raw.isEmpty) return null;
  final lower = raw.toLowerCase();
  if (lower.startsWith('data:')) return raw;
  if (lower.startsWith('http://') || lower.startsWith('https://')) return raw;
  if (lower.startsWith('//')) {
    try {
      final base = Uri.parse(baseUrl);
      return '${base.scheme.isEmpty ? 'https' : base.scheme}:$raw';
    } catch (_) {
      return 'https:$raw';
    }
  }
  if (lower.startsWith('file:') || lower.startsWith('blob:')) return null;
  if (baseUrl.trim().isEmpty) return raw;
  try {
    return Uri.parse(baseUrl).resolve(raw).toString();
  } catch (_) {
    return raw;
  }
}

/// Parses all `@font-face` rules from [css], resolving relative URLs against
/// [baseUrl]. Local `local(...)` sources and unsupported formats are skipped.
List<WebFontFace> parseFontFaces(String css, String baseUrl) {
  final clean = _stripCssComments(css);
  final lower = clean.toLowerCase();
  final out = <WebFontFace>[];
  var i = 0;
  while (i < clean.length) {
    final rel = lower.indexOf('@font-face', i);
    if (rel < 0) break;
    final start = rel + '@font-face'.length;
    final brace = clean.indexOf('{', start);
    if (brace < 0) break;
    final end = _findBlockEnd(clean, brace + 1);
    if (end == null) break;
    final body = clean.substring(brace + 1, end);
    i = end + 1;
    final decls = _splitDeclarations(body);
    var family = '';
    var weight = 'normal';
    var style = 'normal';
    var display = 'auto';
    var srcValue = '';
    for (final d in decls) {
      switch (d[0]) {
        case 'font-family':
          family = _parseFamily(d[1]);
          break;
        case 'src':
          srcValue = d[1];
          break;
        case 'font-weight':
          final w = d[1].trim().toLowerCase();
          if (RegExp(r'^(normal|bold|bolder|lighter|[1-9]00)$').hasMatch(w)) {
            weight = w;
          }
          break;
        case 'font-style':
          final s = d[1].trim().toLowerCase();
          if (s.startsWith('italic') || s.startsWith('oblique')) {
            style = 'italic';
          } else if (s == 'normal') {
            style = 'normal';
          }
          break;
        case 'font-display':
          final f = d[1].trim().toLowerCase();
          if (const {'auto', 'block', 'swap', 'fallback', 'optional'}
              .contains(f)) {
            display = f;
          }
          break;
      }
    }
    if (family.isEmpty || srcValue.isEmpty) continue;
    final urlRe = RegExp(
        r'''url\(\s*(?:"([^"]*)"|'([^']*)'|([^)'"\s]+))\s*\)''',
        caseSensitive: false);
    String? chosenUrl;
    var chosenFormat = '';
    for (final m in urlRe.allMatches(srcValue)) {
      final raw = (m.group(1) ?? m.group(2) ?? m.group(3) ?? '').trim();
      if (raw.isEmpty) continue;
      final after = srcValue.substring(m.end);
      final afterParts = _splitTopLevelCommas(after);
      final nextComma = afterParts.isEmpty ? after : afterParts.first;
      final fmtMatch = RegExp(
              r'''format\(\s*(?:"([^"]*)"|'([^']*)'|([^)\s]+))\s*\)''',
              caseSensitive: false)
          .firstMatch(nextComma);
      final fmt = (fmtMatch?.group(1) ??
              fmtMatch?.group(2) ??
              fmtMatch?.group(3) ??
              '')
          .trim()
          .toLowerCase();
      if (!_supportedFontFormats.contains(fmt)) continue;
      chosenUrl = resolveWebFontUrl(raw, baseUrl);
      chosenFormat = fmt;
      if (chosenUrl != null) break;
    }
    if (chosenUrl == null) continue;
    out.add(WebFontFace(
      family: family,
      url: chosenUrl,
      format: chosenFormat,
      weight: weight,
      style: style,
      display: display,
    ));
  }
  return out;
}

Uint8List? decodeDataFontUrl(String url) {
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

/// Fetches and registers up to [kMaxWebFonts] font faces with Flutter's
/// [FontLoader]. Fetch failures are ignored so fallback fonts render.
Future<int> loadWebFonts({
  required List<WebFontFace> faces,
  required Future<Uint8List?> Function(String url, String kind) fetch,
  required Set<String> loadedKeys,
  int maxFonts = kMaxWebFonts,
  int maxTotalBytes = kMaxWebFontTotalBytes,
  void Function()? onLoaded,
}) async {
  var loaded = 0;
  var totalBytes = 0;
  var attempted = 0;
  for (final face in faces) {
    if (attempted >= maxFonts) break;
    final key = '${face.family}|${face.url}';
    if (loadedKeys.contains(key)) continue;
    attempted++;
    Uint8List? bytes = decodeDataFontUrl(face.url);
    if (bytes == null) {
      try {
        bytes = await fetch(face.url, 'font');
      } catch (_) {
        bytes = null;
      }
    }
    if (bytes == null || bytes.isEmpty) continue;
    if (totalBytes + bytes.length > maxTotalBytes) continue;
    try {
      final loader = FontLoader(face.family);
      loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
      loadedKeys.add(key);
      totalBytes += bytes.length;
      loaded++;
      onLoaded?.call();
    } catch (_) {
      // Keep fallback fonts if the engine rejects malformed font bytes.
    }
  }
  return loaded;
}
