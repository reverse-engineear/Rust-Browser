import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Supported translation targets shown in the shell UI.
const Map<String, String> translationLanguages = {
  'Bengali': 'bn',
  'English': 'en',
  'Hindi': 'hi',
  'Urdu': 'ur',
  'Arabic': 'ar',
  'Spanish': 'es',
  'French': 'fr',
  'German': 'de',
  'Japanese': 'ja',
  'Chinese (Simplified)': 'zh-CN',
};

/// Extracts translated text segments from the Google translate gtx response:
/// `[[["translated","original",...], ...], ...]`.
String parseTranslateResponse(String body) {
  final decoded = jsonDecode(body);
  if (decoded is! List || decoded.isEmpty) return '';
  final first = decoded.first;
  if (first is! List) return '';
  final buf = StringBuffer();
  for (final seg in first) {
    if (seg is List && seg.isNotEmpty && seg.first is String) {
      buf.write(seg.first as String);
    }
  }
  return buf.toString();
}

/// Splits long page text into API-sized chunks on paragraph/line boundaries.
List<String> splitTranslationChunks(String text, {int maxChars = 1600}) {
  final chunks = <String>[];
  var current = StringBuffer();
  void flush() {
    final out = current.toString();
    if (out.trim().isNotEmpty) chunks.add(out);
    current = StringBuffer();
  }

  for (final line in text.split('\n')) {
    if (line.length > maxChars) {
      flush();
      for (var i = 0; i < line.length; i += maxChars) {
        final end =
            (i + maxChars) < line.length ? i + maxChars : line.length;
        chunks.add(line.substring(i, end));
      }
      continue;
    }
    if (current.length + line.length + 1 > maxChars) flush();
    if (current.isNotEmpty) current.write('\n');
    current.write(line);
  }
  flush();
  return chunks;
}

Future<String> _translateChunk(
  HttpClient client,
  String chunk,
  String target,
) async {
  final uri = Uri.https('translate.googleapis.com', '/translate_a/single', {
    'client': 'gtx',
    'sl': 'auto',
    'tl': target,
    'dt': 't',
    'q': chunk,
  });
  final request = await client.getUrl(uri).timeout(const Duration(seconds: 12));
  request.headers.set(HttpHeaders.userAgentHeader,
      'Mozilla/5.0 (X11; Linux aarch64) RustBrowser/0.1');
  final response = await request.close().timeout(const Duration(seconds: 15));
  final body = await response.transform(utf8.decoder).join();
  if (response.statusCode != HttpStatus.ok) {
    throw HttpException('Translate HTTP ${response.statusCode}', uri: uri);
  }
  return parseTranslateResponse(body);
}

/// Translates page text chunk-by-chunk, preserving blank-line paragraph breaks.
Future<String> translatePageText(String text, String target) async {
  if (text.trim().isEmpty) return '';
  final chunks = splitTranslationChunks(text);
  final client = HttpClient();
  client.connectionTimeout = const Duration(seconds: 10);
  try {
    final parts = <String>[];
    for (final chunk in chunks) {
      parts.add((await _translateChunk(client, chunk, target)).trim());
    }
    return parts.where((p) => p.isNotEmpty).join('\n\n');
  } finally {
    client.close(force: true);
  }
}
