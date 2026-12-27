import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/ui/home_page.dart';

void main() {
  group('SceneBox iframe fields', () {
    test('parses sandbox and srcdoc from scene JSON', () {
      const raw = '{"width":390.0,"height":200.0,"background":"#ffffff","boxes":['
          '{"id":1,"domId":4,"x":0.0,"y":0.0,"w":300.0,"h":180.0,'
          '"kind":"frame","src":"https://example.test/frame",'
          '"sandbox":"allow-scripts allow-same-origin"},'
          '{"id":2,"domId":5,"x":0.0,"y":180.0,"w":200.0,"h":100.0,'
          '"kind":"frame","src":"","srcdoc":"<p>hello</p>","sandbox":""}]}';
      final scene = EngineScene.fromJsonString(raw);
      expect(scene.boxes, hasLength(2));
      final first = scene.boxes[0];
      expect(first.kind, 'frame');
      expect(first.src, 'https://example.test/frame');
      expect(first.srcdoc, isNull);
      expect(first.sandbox, 'allow-scripts allow-same-origin');
      final patched = first.copyWith(x: 12.0);
      expect(patched.sandbox, 'allow-scripts allow-same-origin');
      expect(patched.srcdoc, isNull);

      final second = scene.boxes[1];
      expect(second.src, '');
      expect(second.srcdoc, '<p>hello</p>');
      expect(second.sandbox, '');
    });
  });

  group('IframeSandbox', () {
    test('absent attribute is unrestricted', () {
      final sandbox = IframeSandbox.parse(null);
      expect(sandbox.present, isFalse);
      expect(sandbox.allowsScripts, isTrue);
      expect(sandbox.allowsForms, isTrue);
      expect(sandbox.isOpaqueOrigin, isFalse);
      expect(parseSandboxTokens(null), isEmpty);
    });

    test('empty attribute applies maximum restrictions', () {
      final sandbox = IframeSandbox.parse('');
      expect(sandbox.present, isTrue);
      expect(sandbox.tokens, isEmpty);
      expect(sandbox.allowsScripts, isFalse);
      expect(sandbox.allowsSameOrigin, isFalse);
      expect(sandbox.allowsForms, isFalse);
      expect(sandbox.allowsPopups, isFalse);
      expect(sandbox.allowsTopNavigation, isFalse);
      expect(sandbox.isOpaqueOrigin, isTrue);
    });

    test('parses known tokens case-insensitively and ignores unknown tokens', () {
      final sandbox = IframeSandbox.parse(
          '  ALLOW-SCRIPTS   allow-same-origin  allow-forms allow-popups '
          'allow-top-navigation allow-modals allow-pointer-lock '
          'allow-presentation allow-downloads allow-unknown ');
      expect(sandbox.present, isTrue);
      expect(sandbox.tokens, kIframeSandboxTokens);
      expect(sandbox.allowsScripts, isTrue);
      expect(sandbox.allowsSameOrigin, isTrue);
      expect(sandbox.allowsForms, isTrue);
      expect(sandbox.isOpaqueOrigin, isFalse);
      expect(sandbox.toAttribute(), isNot(contains('allow-unknown')));
    });

    test('missing allow-same-origin is an opaque origin', () {
      final sandbox = IframeSandbox.parse('allow-scripts');
      expect(sandbox.allowsScripts, isTrue);
      expect(sandbox.allowsSameOrigin, isFalse);
      expect(sandbox.isOpaqueOrigin, isTrue);
    });

    test('nested sandbox tokens intersect parent restrictions', () {
      expect(
        combineIframeSandbox(null, 'allow-scripts allow-forms'),
        'allow-scripts allow-forms',
      );
      expect(
        combineIframeSandbox('allow-scripts allow-forms', null),
        'allow-forms allow-scripts',
      );
      expect(
        combineIframeSandbox(
          'allow-scripts allow-same-origin',
          'allow-scripts allow-forms',
        ),
        'allow-scripts',
      );
      expect(combineIframeSandbox('', 'allow-scripts'), '');
    });
  });

  group('sandbox HTML restrictions', () {
    test('stripFrameScripts removes script blocks, event attrs and js URLs', () {
      const html = '<head><script>window.x = 1;</script>'
          '<script src="https://cdn.test/a.js"></script></head>'
          '<body><p onclick="evil()">Hello one = 1</p>'
          '<a href="javascript:alert(1)">bad</a>'
          '<a href="java&#x73;cript:alert(2)">encoded</a>'
          '<img src="https://img.test/a.png" onerror="evil()">'
          '<a href="https://ok.test/" onmouseover=\'x()\'>ok</a>'
          '<script>never closed</a></body>';
      final out = stripFrameScripts(html);
      expect(out, isNot(contains('<script')));
      expect(out, isNot(contains('window.x')));
      expect(out, isNot(contains('never closed')));
      expect(out, isNot(contains('onclick')));
      expect(out, isNot(contains('onerror')));
      expect(out, isNot(contains('onmouseover')));
      expect(out, isNot(contains('javascript:')));
      expect(out, contains('Hello one = 1'));
      expect(out, contains('href="https://ok.test/"'));
      expect(out, contains('src="https://img.test/a.png"'));
    });

    test('disableFrameForms unwraps forms and disables controls', () {
      const html = '<form action="https://evil.test/post">'
          '<input name="q" value="a">'
          '<button formaction="https://evil.test/x">Go</button>'
          '<select disabled><option>x</option></select>'
          '</form>';
      final out = disableFrameForms(html);
      expect(out, isNot(contains('<form')));
      expect(out, isNot(contains('</form>')));
      expect(out, isNot(contains('formaction')));
      expect(out, contains('<input name="q" value="a" disabled>'));
      expect(out, contains('disabled>Go</button>'));
      expect(out, contains('<select disabled>'));
    });

    test('prepareSandboxedFrameHtml enforces script and form flags', () {
      const html = '<head></head><body>'
          '<script>window.x = 1;</script>'
          '<form action="/send"><input name="q"></form></body>';
      final locked = prepareSandboxedFrameHtml(html, '');
      expect(locked, isNot(contains('<script')));
      expect(locked, isNot(contains('window.x')));
      expect(locked, isNot(contains('<form')));
      expect(locked, contains('disabled'));

      final scriptsAndForms =
          prepareSandboxedFrameHtml(html, 'allow-scripts allow-forms');
      expect(scriptsAndForms, contains('window.x = 1;'));
      expect(scriptsAndForms, contains('<form action="/send">'));
      expect(scriptsAndForms, contains('__rbChildBridge'));

      final scriptsOnly = prepareSandboxedFrameHtml(html, 'allow-scripts');
      expect(scriptsOnly, contains('window.x = 1;'));
      expect(scriptsOnly, isNot(contains('<form')));
    });

    test('withFrameHostBridge only touches documents hosting iframes', () {
      const plain = '<html><head></head><body><p>hi</p></body></html>';
      expect(withFrameHostBridge(plain), plain);
      const host =
          '<html><head></head><body><iframe src="https://a.test/"></iframe></body></html>';
      final out = withFrameHostBridge(host);
      expect(out, contains('__rbHostBridge'));
      expect(out, contains('<iframe src="https://a.test/"></iframe>'));
    });

    test('frameOriginOf normalizes http(s) origins', () {
      expect(frameOriginOf('https://example.test:443/a/b'), 'https://example.test');
      expect(frameOriginOf('http://example.test:8080/a'), 'http://example.test:8080');
      expect(frameOriginOf('about:blank'), 'null');
      expect(frameOriginOf(''), '');
    });
  });
}
