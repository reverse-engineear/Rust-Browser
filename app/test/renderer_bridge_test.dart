import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/renderer_bridge.dart';

void main() {
  test('RendererBackend.parse understands runtime names and rejects unknown', () {
    expect(RendererBackend.parse('flutter'), RendererBackend.flutterScene);
    expect(RendererBackend.parse('FlutterScene'), RendererBackend.flutterScene);
    expect(RendererBackend.parse('wgpu'), RendererBackend.wgpu);
    expect(RendererBackend.parse('wgpu-offscreen'), RendererBackend.wgpu);
    expect(RendererBackend.parse(''), isNull);
    expect(RendererBackend.parse('vulkan-magic'), isNull);
  });

  test('selection info parses backend/capability fields and fallback', () {
    final info = RendererSelectionInfo.fromJson(<String, dynamic>{
      'selected': 'flutter',
      'lastRequested': 'wgpu',
      'fallbackReason': 'crate feature wgpu is not enabled',
      'wgpuFeatureEnabled': false,
      'availableBackends': ['flutter'],
      'flutter': {'kind': 'flutter', 'gpuRendering': false},
      'wgpu': {'kind': 'wgpu', 'gpuRendering': true},
      'selectedInfo': {'kind': 'flutter'},
      'wgpuPrototypeOnly': true,
    });
    expect(info.selected, 'flutter');
    expect(info.lastRequested, 'wgpu');
    expect(info.fallbackReason, contains('wgpu'));
    expect(info.wgpuFeatureEnabled, isFalse);
    expect(info.availableBackends, ['flutter']);
    expect(info.flutter['gpuRendering'], isFalse);
    expect(info.wgpu['gpuRendering'], isTrue);
    expect(info.wgpuPrototypeOnly, isTrue);
  });

  test('wgpu probe JSON parses honestly', () {
    final probe = WgpuProbeInfo.fromJson(<String, dynamic>{
      'featureEnabled': false,
      'available': false,
      'info': {'fallbackReason': 'feature disabled'},
    });
    expect(probe.featureEnabled, isFalse);
    expect(probe.available, isFalse);
    expect(probe.info['fallbackReason'], 'feature disabled');
    final ok = WgpuProbeInfo.fromJson(<String, dynamic>{
      'featureEnabled': true,
      'available': true,
      'info': {'adapterName': 'llvmpipe'},
    });
    expect(ok.available, isTrue);
    expect(ok.info['adapterName'], 'llvmpipe');
  });

  test('bridge degrades safely when FFI symbols are absent', () {
    // Use a system library that definitely does not contain engine symbols
    // (DynamicLibrary.process() may resolve symbols from an already loaded
    // libwebengine in the test process).
    final DynamicLibrary plainLib;
    if (Platform.isLinux) {
      plainLib = DynamicLibrary.open('libc.so.6');
    } else if (Platform.isMacOS) {
      plainLib = DynamicLibrary.open('/usr/lib/libSystem.B.dylib');
    } else if (Platform.isWindows) {
      plainLib = DynamicLibrary.open('msvcrt.dll');
    } else {
      plainLib = DynamicLibrary.process();
    }
    final bridge = RendererBridge.fromLibrary(plainLib);
    expect(bridge.supportsRendererFfi, isFalse);
    expect(bridge.info().selected, 'flutter');
    expect(bridge.info().fallbackReason, isNotNull);
    expect(bridge.probeWgpu().available, isFalse);
    expect(bridge.select(RendererBackend.wgpu), -99);
    expect(bridge.reset(), -99);
    expect(bridge.smoke()['error'], isNotNull);
  });

  test('real engine renderer FFI info/select/smoke defaults to Flutter', () {
    final bridge = RendererBridge.open();
    if (bridge == null || !bridge.supportsRendererFfi) {
      // Older engine libraries without the additive renderer FFI symbols are
      // tolerated; the bridge falls back honestly instead of crashing.
      return;
    }
    bridge.reset();
    final info = bridge.info();
    expect(info.selected, 'flutter');
    expect(info.availableBackends, contains('flutter'));
    expect(info.wgpuPrototypeOnly, isTrue);
    final probe = bridge.probeWgpu();
    if (!info.wgpuFeatureEnabled) {
      expect(probe.featureEnabled, isFalse);
      expect(bridge.select(RendererBackend.wgpu), -2);
      final fallback = bridge.info();
      expect(fallback.selected, 'flutter');
      expect(fallback.fallbackReason, isNotNull);
    } else if (!probe.available) {
      expect(bridge.select(RendererBackend.wgpu), -2);
    }
    expect(bridge.select(RendererBackend.flutterScene), 0);
    final smoke = bridge.smoke(width: 160, height: 120);
    expect(smoke['error'], isNull);
    expect(smoke['presented'], isTrue);
    expect((smoke['info'] as Map)['kind'], 'flutter');
    expect(bridge.reset(), 0);
  });
}
