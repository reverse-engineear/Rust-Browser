import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';

void main() {
  test('SceneBox parses inline text layout fields', () {
    const raw = '{"width":390.0,"height":120.0,"background":"#ffffff","boxes":['
        '{"id":1,"domId":3,"x":10.0,"y":20.0,"w":160.0,"h":60.0,'
        '"kind":"text","text":"hello   world\\nsecond","fontSize":18.0,'
        '"whiteSpace":"pre-wrap","maxLines":2,"ellipsis":true,'
        '"letterSpacing":1.5,"wordSpacing":3.0,"nowrap":false}]}';
    final scene = EngineScene.fromJsonString(raw);
    expect(scene.boxes, hasLength(1));
    final box = scene.boxes.first;
    expect(box.kind, 'text');
    expect(box.text, 'hello   world\nsecond');
    expect(box.whiteSpace, 'pre-wrap');
    expect(box.maxLines, 2);
    expect(box.ellipsis, isTrue);
    expect(box.letterSpacing, 1.5);
    expect(box.wordSpacing, 3.0);
    expect(box.nowrap, isFalse);

    final patched = box.copyWith(x: 24.0, color: '#abcdef');
    expect(patched.x, 24.0);
    expect(patched.color, '#abcdef');
    expect(patched.whiteSpace, 'pre-wrap');
    expect(patched.maxLines, 2);
    expect(patched.ellipsis, isTrue);
    expect(patched.letterSpacing, 1.5);
    expect(patched.wordSpacing, 3.0);
  });

  test('SceneBox defaults inline text fields when absent', () {
    const raw = '{"width":200.0,"height":80.0,"background":"#ffffff","boxes":['
        '{"id":1,"kind":"text","x":0.0,"y":0.0,"w":100.0,"h":20.0,"text":"plain"}]}';
    final scene = EngineScene.fromJsonString(raw);
    final box = scene.boxes.first;
    expect(box.whiteSpace, 'normal');
    expect(box.maxLines, isNull);
    expect(box.ellipsis, isFalse);
    expect(box.letterSpacing, isNull);
    expect(box.wordSpacing, isNull);
  });
}
