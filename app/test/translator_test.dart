import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/net/translator.dart';

void main() {
  test('parseTranslateResponse concatenates segments', () {
    const body = '[[["Bonjour ","Hello ",null,null,10],'
        '["le monde","world",null,null,10]],null,"en"]';
    expect(parseTranslateResponse(body), 'Bonjour le monde');
  });

  test('parseTranslateResponse tolerates malformed payloads', () {
    expect(parseTranslateResponse('{}'), '');
    expect(parseTranslateResponse('[]'), '');
    expect(parseTranslateResponse('[[[1,2],[3]]]'), '');
  });

  test('splitTranslationChunks respects maxChars and paragraphs', () {
    final chunks = splitTranslationChunks('one\ntwo\nthree', maxChars: 5);
    expect(chunks, ['one', 'two', 'three']);
    final para = splitTranslationChunks('abc\n\ndef', maxChars: 100);
    expect(para, ['abc\n\ndef']);
    final long = splitTranslationChunks('abcdefghij', maxChars: 4);
    expect(long, ['abcd', 'efgh', 'ij']);
  });
}
