import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';

void main() {
  test('SceneBox parses maskImage and transition metadata', () {
    const raw = '{"width":390.0,"height":200.0,"background":"#ffffff","boxes":['
        '{"id":1,"domId":7,"x":10.0,"y":20.0,"w":100.0,"h":40.0,'
        '"opacity":0.5,"bg":"#112233","kind":"block","radius":4.0,'
        '"maskImage":"linear-gradient(to bottom, black, transparent)",'
        '"transition":{"properties":["opacity","transform","background-color"],'
        '"duration":300.0,"delay":50.0,"timing":"ease-in"}}]}';
    final scene = EngineScene.fromJsonString(raw);
    expect(scene.boxes, hasLength(1));
    final box = scene.boxes.first;
    expect(box.maskImage, 'linear-gradient(to bottom, black, transparent)');
    expect(box.transition, isNotNull);
    expect(box.transition!['properties'], ['opacity', 'transform', 'background-color']);
    expect(box.transition!['duration'], 300.0);
    expect(box.transition!['delay'], 50.0);
    expect(box.transition!['timing'], 'ease-in');

    final patched = box.copyWith(
      x: 12.0,
      y: 24.0,
      opacity: 0.75,
      tf: [1.0, 0.0, 0.0, 1.0, 0.0, 0.0],
      bg: '#445566',
      color: '#abcdef',
    );
    expect(patched.x, 12.0);
    expect(patched.y, 24.0);
    expect(patched.opacity, 0.75);
    expect(patched.bg, '#445566');
    expect(patched.color, '#abcdef');
    expect(patched.maskImage, box.maskImage);
    expect(patched.transition, box.transition);
    expect(patched.kind, 'block');
    expect(patched.radius, 4.0);
  });
}
