// Renderer abstraction/prototype bridge to the additive Rust FFI.
//
// The existing Flutter CustomPainter renderer remains the production default.
// This bridge exposes backend capability/probing and runtime selection so the
// shell, DevTools, tests and the wgpu prototype can select a renderer without
// changing HTML/CSS/layout or the existing Scene JSON contract.

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'engine.dart' show engineLibrary;

/// Renderer backend preference understood by `engine_renderer_select`.
enum RendererBackend {
  flutterScene('flutter'),
  wgpu('wgpu');

  const RendererBackend(this.ffiName);
  final String ffiName;

  static RendererBackend? parse(String? value) {
    final v = (value ?? '').trim().toLowerCase();
    if (v.isEmpty) return null;
    if (v == 'flutter' ||
        v == 'flutterscene' ||
        v == 'flutter-scene' ||
        v == 'custompainter') {
      return RendererBackend.flutterScene;
    }
    if (v == 'wgpu' || v == 'wgpu-offscreen' || v == 'wgpu-offscreen-rgba') {
      return RendererBackend.wgpu;
    }
    return null;
  }
}

class RendererSelectionInfo {
  final String selected;
  final String lastRequested;
  final String? fallbackReason;
  final bool wgpuFeatureEnabled;
  final List<String> availableBackends;
  final Map<String, dynamic> flutter;
  final Map<String, dynamic> wgpu;
  final Map<String, dynamic> selectedInfo;
  final bool wgpuPrototypeOnly;

  const RendererSelectionInfo({
    required this.selected,
    required this.lastRequested,
    required this.fallbackReason,
    required this.wgpuFeatureEnabled,
    required this.availableBackends,
    required this.flutter,
    required this.wgpu,
    required this.selectedInfo,
    required this.wgpuPrototypeOnly,
  });

  static RendererSelectionInfo fallbackUnsupported() =>
      const RendererSelectionInfo(
        selected: 'flutter',
        lastRequested: 'flutter',
        fallbackReason: 'renderer FFI symbols unavailable in library',
        wgpuFeatureEnabled: false,
        availableBackends: ['flutter'],
        flutter: <String, dynamic>{},
        wgpu: <String, dynamic>{},
        selectedInfo: <String, dynamic>{},
        wgpuPrototypeOnly: true,
      );

  factory RendererSelectionInfo.fromJson(Map<String, dynamic> json) {
    Map<String, dynamic> map(Object? v) =>
        v is Map ? Map<String, dynamic>.from(v) : <String, dynamic>{};
    final backends = (json['availableBackends'] is List)
        ? (json['availableBackends'] as List).map((e) => '$e').toList()
        : const <String>['flutter'];
    return RendererSelectionInfo(
      selected: '${json['selected'] ?? 'flutter'}',
      lastRequested: '${json['lastRequested'] ?? 'flutter'}',
      fallbackReason: json['fallbackReason'] == null
          ? null
          : '${json['fallbackReason']}',
      wgpuFeatureEnabled: json['wgpuFeatureEnabled'] == true,
      availableBackends: backends,
      flutter: map(json['flutter']),
      wgpu: map(json['wgpu']),
      selectedInfo: map(json['selectedInfo']),
      wgpuPrototypeOnly: json['wgpuPrototypeOnly'] != false,
    );
  }
}

class WgpuProbeInfo {
  final bool featureEnabled;
  final bool available;
  final Map<String, dynamic> info;
  final String? error;

  const WgpuProbeInfo({
    required this.featureEnabled,
    required this.available,
    required this.info,
    this.error,
  });

  factory WgpuProbeInfo.fromJson(Map<String, dynamic> json) {
    return WgpuProbeInfo(
      featureEnabled: json['featureEnabled'] == true,
      available: json['available'] == true,
      info: json['info'] is Map
          ? Map<String, dynamic>.from(json['info'] as Map)
          : <String, dynamic>{},
      error: json['error'] == null ? null : '${json['error']}',
    );
  }
}

typedef _MallocC = Pointer<Uint8> Function(Int64);
typedef _MallocD = Pointer<Uint8> Function(int);
typedef _FreeC = Void Function(Pointer<Uint8>);
typedef _FreeD = void Function(Pointer<Uint8>);
typedef _StringFnC = Pointer<Uint8> Function();
typedef _StringFnD = Pointer<Uint8> Function();
typedef _SelectC = Int32 Function(Pointer<Uint8>);
typedef _SelectD = int Function(Pointer<Uint8>);
typedef _IntFnC = Int32 Function();
typedef _IntFnD = int Function();
typedef _SmokeC = Pointer<Uint8> Function(Uint32, Uint32);
typedef _SmokeD = Pointer<Uint8> Function(int, int);
typedef _FreeStringC = Void Function(Pointer<Uint8>);
typedef _FreeStringD = void Function(Pointer<Uint8>);

DynamicLibrary _libcHandle() {
  if (Platform.isLinux) return DynamicLibrary.open('libc.so.6');
  if (Platform.isMacOS) return DynamicLibrary.open('/usr/lib/libSystem.B.dylib');
  if (Platform.isWindows) return DynamicLibrary.open('msvcrt.dll');
  try {
    return DynamicLibrary.process();
  } catch (_) {
    return DynamicLibrary.open('libc.so.6');
  }
}

String _readCString(Pointer<Uint8> ptr) {
  if (ptr == nullptr) return '';
  final bytes = <int>[];
  var i = 0;
  while (true) {
    final b = ptr[i];
    if (b == 0) break;
    bytes.add(b);
    i++;
  }
  return utf8.decode(bytes, allowMalformed: true);
}

class RendererBridge {
  RendererBridge._(this._lib, this._freeString);

  final DynamicLibrary _lib;
  final _FreeStringD? _freeString;

  static RendererBridge? _defaultInstance;

  /// Opens the engine library via the same resolution rules as BrowserEngine.
  /// Returns null if the library itself cannot be loaded.
  static RendererBridge? open() {
    if (_defaultInstance != null) return _defaultInstance;
    try {
      final lib = engineLibrary();
      _FreeStringD? freeStr;
      try {
        freeStr = lib.lookupFunction<_FreeStringC, _FreeStringD>(
            'engine_string_free');
      } catch (_) {}
      _defaultInstance = RendererBridge._(lib, freeStr);
      return _defaultInstance;
    } catch (_) {
      return null;
    }
  }

  /// For tests: build against an explicit DynamicLibrary.
  factory RendererBridge.fromLibrary(DynamicLibrary lib) {
    _FreeStringD? freeStr;
    try {
      freeStr = lib.lookupFunction<_FreeStringC, _FreeStringD>(
          'engine_string_free');
    } catch (_) {}
    return RendererBridge._(lib, freeStr);
  }

  _StringFnD? _lookupString(String name) {
    try {
      return _lib.lookupFunction<_StringFnC, _StringFnD>(name);
    } catch (_) {
      return null;
    }
  }

  bool get supportsRendererFfi => _lookupString('engine_renderer_info_json') != null;

  String _take(Pointer<Uint8> ptr) {
    if (ptr == nullptr) return '';
    try {
      return _readCString(ptr);
    } finally {
      final free = _freeString;
      if (free != null) {
        free(ptr);
      }
    }
  }

  /// Raw JSON info (for diagnostics) or `{}` when symbols are unavailable.
  String infoJson() {
    final fn = _lookupString('engine_renderer_info_json');
    if (fn == null) return '{}';
    return _take(fn());
  }

  RendererSelectionInfo info() {
    if (!supportsRendererFfi) {
      return RendererSelectionInfo.fallbackUnsupported();
    }
    final raw = infoJson();
    if (raw.trim().isEmpty) return RendererSelectionInfo.fallbackUnsupported();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return RendererSelectionInfo.fromJson(
            Map<String, dynamic>.from(decoded));
      }
    } catch (_) {}
    return RendererSelectionInfo.fallbackUnsupported();
  }

  WgpuProbeInfo probeWgpu() {
    final fn = _lookupString('engine_renderer_probe_wgpu_json');
    if (fn == null) {
      return const WgpuProbeInfo(
        featureEnabled: false,
        available: false,
        info: <String, dynamic>{},
        error: 'renderer probe FFI symbol unavailable',
      );
    }
    final raw = _take(fn());
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return WgpuProbeInfo.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (e) {
      return WgpuProbeInfo(
        featureEnabled: false,
        available: false,
        info: const <String, dynamic>{},
        error: '$e',
      );
    }
    return const WgpuProbeInfo(
      featureEnabled: false,
      available: false,
      info: <String, dynamic>{},
      error: 'invalid renderer probe JSON',
    );
  }

  /// Runtime backend selection. Returns 0 when selected, -2 when the requested
  /// backend is unavailable (selection stays Flutter with fallback reason),
  /// -1 invalid input, -3 internal error, -99 FFI symbols unavailable.
  int select(RendererBackend backend) {
    _SelectD? fn;
    try {
      fn = _lib.lookupFunction<_SelectC, _SelectD>('engine_renderer_select');
    } catch (_) {
      return -99;
    }
    final libc = _libcHandle();
    final malloc = libc.lookupFunction<_MallocC, _MallocD>('malloc');
    final free = libc.lookupFunction<_FreeC, _FreeD>('free');
    final bytes = utf8.encode(backend.ffiName);
    final buf = malloc(bytes.length + 1);
    try {
      final view = buf.asTypedList(bytes.length + 1);
      view.setAll(0, bytes);
      view[bytes.length] = 0;
      return fn(buf);
    } finally {
      free(buf);
    }
  }

  /// Returns to the safe production default (`flutter`).
  int reset() {
    try {
      final fn =
          _lib.lookupFunction<_IntFnC, _IntFnD>('engine_renderer_reset');
      return fn();
    } catch (_) {
      return -99;
    }
  }

  /// Runs the shared renderer lifecycle smoke path from Rust and returns its
  /// JSON summary (`info`, `fallback`, `stats`, `presented`) or an error map.
  Map<String, dynamic> smoke({int width = 320, int height = 240}) {
    try {
      final fn =
          _lib.lookupFunction<_SmokeC, _SmokeD>('engine_renderer_smoke_json');
      final raw = _take(fn(width, height));
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (e) {
      return <String, dynamic>{'error': '$e'};
    }
    return <String, dynamic>{'error': 'invalid renderer smoke response'};
  }

  /// Reads the environment preference (`RUST_BROWSER_RENDERER`), if valid.
  static RendererBackend? environmentPreference() =>
      RendererBackend.parse(Platform.environment['RUST_BROWSER_RENDERER']);
}
