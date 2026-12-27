import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'canvas_color.dart';
import 'pixel_buffer.dart';
import 'wgsl_interpreter.dart';

class _GpuVertex {
  final double x;
  final double y;
  final double z;
  final List<double> color;
  const _GpuVertex(this.x, this.y, this.z, this.color);
}

class _WgslAttr {
  final int location;
  final int offset;
  final int components;
  const _WgslAttr(this.location, this.offset, this.components);
}

class _WgslBuffer {
  final List<double> data;
  final int stride;
  final int offset;
  final String stepMode;
  final List<_WgslAttr> attrs;
  const _WgslBuffer(
      this.data, this.stride, this.offset, this.stepMode, this.attrs);
}

class _WgslVertex {
  final double x;
  final double y;
  final double z;
  final double invW;
  final Map<int, WgslValue> locations;
  final Map<int, WgslType> locationTypes;
  const _WgslVertex(
      this.x, this.y, this.z, this.invW, this.locations, this.locationTypes);
}

/// Minimal CPU WebGPU render-pass surface for recorded command streams.
///
/// Supports two draw paths:
///  * Legacy recording subset (`webgpuClear` / `webgpuDraw` /
///    `webgpuRenderPass`): flat or per-vertex-colored NDC triangles, clear
///    loading, viewport/scissor clipping, optional depth test and source-over
///    alpha blending.
///  * WGSL subset pipelines: pass `wgsl` source (or set one via
///    `webgpuSetPipeline`), `@vertex`/`@fragment` entries, `@location`
///    vertex buffers / indices, uniforms, optional `textureSample`, depth
///    compare/write and blending. See `docs/canvas_raster.md`.
///
/// Readback is available through [readPixels], [copyTextureToBuffer] and the
/// `webgpuCopyTextureToBuffer` / `webgpuReadPixels` commands, which fill
/// [lastReadPixels] and named [readbacks]. Unsupported WGSL and command ops
/// are logged rather than crashing.
class SoftwareWebGpuSurface {
  final int width;
  final int height;
  final PixelBuffer buffer;
  late Float32List _depth;
  final void Function(String message)? onLog;
  final List<String> logs = [];

  List<int> viewport = [0, 0, 0, 0];
  List<int>? scissor;
  Rgba clearColor = const Rgba(0, 0, 0, 1);
  bool defaultBlend = true;

  final Map<String, Uint8List> readbacks = {};
  Uint8List? lastReadPixels;
  Map<String, dynamic>? _pipeline;
  final Map<String, WgslShaderModule> _moduleCache = {};

  SoftwareWebGpuSurface(
    this.width,
    this.height, {
    PixelBuffer? buffer,
    this.onLog,
  })  : buffer = buffer ?? PixelBuffer(width, height),
        _depth = Float32List(width * height)..fillRange(0, width * height, 1.0) {
    viewport = [0, 0, width, height];
  }

  void _log(String message) {
    logs.add(message);
    onLog?.call(message);
  }

  double _num(Object? v, [double fallback = 0]) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? fallback;
    return fallback;
  }

  int _int(Object? v, [int fallback = 0]) {
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v) ?? fallback;
    return fallback;
  }

  List<double> _numList(Object? raw) {
    if (raw is List) return raw.map((e) => _num(e)).toList();
    if (raw is Float32List) return raw.map((e) => e.toDouble()).toList();
    if (raw is Uint8List) return raw.map((e) => e.toDouble()).toList();
    return const [];
  }

  List<int> _intList(Object? raw) =>
      raw is List ? raw.map((e) => _int(e)).toList() : const [];

  /// Clears the color attachment (and depth to 1.0).
  void clear(Rgba color) {
    buffer.fill(color);
    _depth.fillRange(0, _depth.length, 1.0);
  }

  void clearColorSet(Object? raw) {
    if (raw is List) clearColor = Rgba.fromList(raw);
  }

  Uint8List readPixels(int x, int y, int w, int h, {bool flipY = false}) =>
      buffer.readPixels(x, y, w, h, bottomUp: flipY);

  /// WebGPU-style copy of a texture region to a CPU buffer (top-down rows
  /// unless [flipY] is set).
  Uint8List copyTextureToBuffer(
    int x,
    int y,
    int w,
    int h, {
    bool flipY = false,
  }) {
    final px = readPixels(x, y, w, h, flipY: flipY);
    lastReadPixels = px;
    return px;
  }

  void replayCommands(List<Map<String, dynamic>> commands) {
    for (final cmd in commands) {
      replayCommand(cmd);
    }
  }

  void replayCommand(Map<String, dynamic> cmd) {
    final op = '${cmd['op'] ?? ''}';
    switch (op) {
      case 'webgpuConfigure':
        if (cmd['viewport'] is List) {
          final v = _intList(cmd['viewport']);
          if (v.length >= 4) viewport = v;
        }
        if (cmd['clear'] is List || cmd['clearColor'] is List) {
          clearColorSet(cmd['clear'] ?? cmd['clearColor']);
        }
        break;
      case 'webgpuClear':
        if (cmd['color'] is List || cmd['clearColor'] is List) {
          clearColorSet(cmd['color'] ?? cmd['clearColor']);
        }
        clear(clearColor);
        break;
      case 'webgpuSetPipeline':
      case 'webgpuCreateRenderPipeline':
        _storePipeline(cmd);
        _precompilePipelineSource();
        break;
      case 'webgpuRenderPass':
        final loadOp = '${cmd['loadOp'] ?? 'clear'}'.toLowerCase();
        if (loadOp != 'load') {
          if (cmd['clear'] is List || cmd['clearColor'] is List) {
            clearColorSet(cmd['clear'] ?? cmd['clearColor']);
          } else if (cmd['color'] is List) {
            clearColorSet(cmd['color']);
          }
          clear(clearColor);
        }
        if (cmd['viewport'] is List) {
          final v = _intList(cmd['viewport']);
          if (v.length >= 4) viewport = v;
        }
        _storePipeline(cmd);
        _precompilePipelineSource();
        if (cmd['draws'] is List) {
          for (final raw in cmd['draws'] as List) {
            if (raw is Map) {
              final draw = Map<String, dynamic>.from(raw);
              if (!draw.containsKey('viewport') && cmd['viewport'] != null) {
                draw['viewport'] = cmd['viewport'];
              }
              if (!draw.containsKey('scissor') && cmd['scissor'] != null) {
                draw['scissor'] = cmd['scissor'];
              }
              replayCommand({...draw, 'op': '${draw['op'] ?? 'webgpuDraw'}'});
            }
          }
        }
        if (cmd['draw'] is Map) {
          final draw = Map<String, dynamic>.from(cmd['draw'] as Map);
          replayCommand({...draw, 'op': '${draw['op'] ?? 'webgpuDraw'}'});
        }
        break;
      case 'webgpuDraw':
      case 'webgpuDrawArrays':
      case 'webgpuDrawIndexed':
        _draw(cmd);
        break;
      case 'webgpuSetViewport':
        final v = _intList(cmd['v'] ?? cmd['viewport']);
        if (v.length >= 4) viewport = v;
        break;
      case 'webgpuSetScissor':
        if (cmd['scissor'] == null && cmd['v'] == null) {
          scissor = null;
        } else {
          final v = _intList(cmd['v'] ?? cmd['scissor']);
          if (v.length >= 4) scissor = v;
        }
        break;
      case 'webgpuCopyTextureToBuffer':
      case 'webgpuReadPixels':
      case 'webgpuReadback':
      case 'webgpuCopyToBuffer':
        final x = _int(cmd['x']);
        final y = _int(cmd['y']);
        final w = _int(cmd['w'] ?? cmd['width'], width);
        final h = _int(cmd['h'] ?? cmd['height'], height);
        final px = readPixels(
          x,
          y,
          w,
          h,
          flipY: cmd['flipY'] == true || cmd['bottomUp'] == true,
        );
        lastReadPixels = px;
        final key = cmd['key'] ??
            cmd['resultKey'] ??
            cmd['name'] ??
            cmd['target'] ??
            cmd['dst'] ??
            cmd['buffer'];
        if (key != null) readbacks['$key'] = px;
        break;
      default:
        if (op.startsWith('webgpu')) {
          _log('unsupported WebGPU command op "$op"');
        }
        break;
    }
  }

  String? _sourceOf(Map<String, dynamic> cmd) {
    for (final key in const [
      'wgsl',
      'shader',
      'shaderSource',
      'wgslSource',
      'shaderCode',
      'code',
    ]) {
      final v = cmd[key];
      if (v is String && v.trim().isNotEmpty) return v;
    }
    return null;
  }

  void _storePipeline(Map<String, dynamic> cmd) {
    final p = <String, dynamic>{...?_pipeline};
    for (final e in cmd.entries) {
      if (const {
        'op',
        'draws',
        'draw',
        'viewport',
        'scissor',
        'loadOp',
        'clear',
        'clearColor',
        'color',
      }.contains(e.key)) {
        continue;
      }
      p[e.key] = e.value;
    }
    _pipeline = p;
  }

  void _precompilePipelineSource() {
    final p = _pipeline;
    if (p == null) return;
    final source = _sourceOf(p);
    if (source != null) _compileModule(source);
  }

  WgslShaderModule _compileModule(String source) {
    final cached = _moduleCache[source];
    if (cached != null) return cached;
    if (_moduleCache.length >= 16) _moduleCache.clear();
    final module = WgslShaderModule.compile(source, onLog: _log);
    _moduleCache[source] = module;
    return module;
  }

  void _draw(Map<String, dynamic> cmd) {
    final merged = <String, dynamic>{...?_pipeline, ...cmd};
    final source = _sourceOf(merged);
    if (source != null) {
      _drawWgsl(merged, source);
      return;
    }
    _legacyDraw(merged);
  }

  void _legacyDraw(Map<String, dynamic> cmd) {
    final vpRaw = cmd['viewport'];
    final savedViewport = viewport;
    if (vpRaw is List && vpRaw.length >= 4) {
      viewport = _intList(vpRaw);
    }
    final drawScissor = cmd['scissor'] is List ? _intList(cmd['scissor']) : null;
    final baseColorRaw = cmd['color'];
    final baseColor =
        baseColorRaw is List ? Rgba.fromList(baseColorRaw) : Rgba.white;
    final vertices = <_GpuVertex>[];
    final rawVerts = cmd['vertices'];
    final colorsRaw = cmd['colors'];
    List<double> flatColors = const [];
    if (colorsRaw is List) {
      if (colorsRaw.isNotEmpty && colorsRaw.first is List) {
        flatColors = [
          for (final c in colorsRaw) ..._numList(c),
        ];
      } else {
        flatColors = _numList(colorsRaw);
      }
    }
    final ndc = <List<double>>[];
    if (rawVerts is List) {
      if (rawVerts.isNotEmpty && rawVerts.first is Map) {
        for (final raw in rawVerts) {
          if (raw is! Map) continue;
          final m = raw;
          ndc.add([
            _num(m['x']),
            _num(m['y']),
            _num(m['z']),
          ]);
        }
      } else {
        final nums = _numList(rawVerts);
        var stride = _int(cmd['vertexStride'], 2);
        if (cmd.containsKey('dimensions')) {
          stride = _int(cmd['dimensions'], 2);
        } else if (cmd['z'] == true) {
          stride = 3;
        }
        if (stride < 2) stride = 2;
        for (var i = 0; i + stride - 1 < nums.length; i += stride) {
          ndc.add([
            nums[i],
            nums[i + 1],
            stride >= 3 ? nums[i + 2] : 0.0,
          ]);
        }
      }
    }
    for (var i = 0; i < ndc.length; i++) {
      final n = ndc[i];
      final sx = viewport[0] + (n[0] * 0.5 + 0.5) * viewport[2];
      final sy = viewport[1] + (1.0 - (n[1] * 0.5 + 0.5)) * viewport[3];
      List<double> color = [baseColor.r, baseColor.g, baseColor.b, baseColor.a];
      if (flatColors.length >= (i + 1) * 4) {
        color = flatColors.sublist(i * 4, i * 4 + 4);
      }
      vertices.add(_GpuVertex(sx, sy, n[2], color));
    }
    final rawMode = cmd['mode'];
    int mode;
    if (rawMode is String) {
      switch (rawMode.toLowerCase()) {
        case 'triangle-strip':
          mode = 5;
          break;
        case 'triangle-fan':
          mode = 6;
          break;
        case 'triangle-list':
        case 'triangles':
        default:
          mode = 4;
          break;
      }
    } else {
      mode = _int(rawMode, 4);
    }
    final depthTest = cmd['depthTest'] == true;
    final blend = cmd.containsKey('blend') ? cmd['blend'] == true : defaultBlend;
    final clip = _resolveClip(drawScissor);
    void emit(int ia, int ib, int ic) {
      if (ia < 0 || ib < 0 || ic < 0 || ia >= vertices.length ||
          ib >= vertices.length || ic >= vertices.length) {
        return;
      }
      _rasterTriangle(
        vertices[ia],
        vertices[ib],
        vertices[ic],
        clip,
        depthTest,
        blend,
        cmd['depthFunc'] == 'less-equal',
      );
    }

    if (mode == 4) {
      for (var i = 0; i + 2 < vertices.length; i += 3) {
        emit(i, i + 1, i + 2);
      }
    } else if (mode == 5) {
      for (var i = 0; i + 2 < vertices.length; i++) {
        if (i.isEven) {
          emit(i, i + 1, i + 2);
        } else {
          emit(i + 1, i, i + 2);
        }
      }
    } else if (mode == 6) {
      for (var i = 1; i + 1 < vertices.length; i++) {
        emit(0, i, i + 1);
      }
    } else {
      _log('unsupported WebGPU primitive mode "$rawMode"');
    }
    viewport = savedViewport;
  }

  // ----------------------------- WGSL path --------------------------------

  List<double> _flattenNumbers(Object? raw) {
    final out = <double>[];
    void visit(Object? v) {
      if (v == null) return;
      if (v is num) {
        out.add(v.toDouble());
      } else if (v is String) {
        final d = double.tryParse(v);
        if (d != null) out.add(d);
      } else if (v is List) {
        for (final item in v) {
          visit(item);
        }
      }
    }

    visit(raw);
    return out;
  }

  WgslValue _convertNumeric(WgslType type, List<double> flat,
      {bool broadcast = true}) {
    final n = type.components;
    final out = List<double>.filled(n, 0.0);
    if (flat.length == 1 && n > 1 && broadcast) {
      out.fillRange(0, n, flat.first);
    } else {
      for (var i = 0; i < n && i < flat.length; i++) {
        out[i] = flat[i];
      }
    }
    for (var i = 0; i < n; i++) {
      final x = out[i];
      switch (type.base) {
        case 'i32':
        case 'u32':
          out[i] = x.isFinite ? x.truncateToDouble() : 0.0;
          break;
        case 'bool':
          out[i] = x != 0 ? 1.0 : 0.0;
          break;
        default:
          out[i] = x.isNaN ? 0.0 : x;
      }
    }
    return WgslValue(type, out);
  }

  WgslValue _valueFromRaw(WgslShaderModule module, WgslType type, Object? raw) {
    if (type.kind == 'struct') {
      if (raw is Map) {
        final zero = module.zeroValue(type);
        final fields = <String, WgslValue>{
          ...(zero.fields ?? const <String, WgslValue>{})
        };
        final st = module.structs[type.base];
        if (st != null) {
          for (final f in st.fields) {
            if (raw.containsKey(f.name)) {
              fields[f.name] = _valueFromRaw(module, f.type, raw[f.name]);
            }
          }
        }
        return WgslValue.struct(type, fields);
      }
      return module.zeroValue(type);
    }
    if (!type.isNumeric) return module.zeroValue(type);
    return _convertNumeric(type, _flattenNumbers(raw));
  }

  List<int>? _parseIndices(Object? raw) {
    if (raw is Map) return _parseIndices(raw['data'] ?? raw['values']);
    if (raw is List) return [for (final e in raw) _int(e)];
    if (raw is Uint16List || raw is Uint32List) {
      return [for (final e in raw as List) _int(e)];
    }
    return null;
  }

  PixelBuffer? _parseTextureFromCommand(Map<String, dynamic> cmd) {
    Object? raw = cmd['texture'] ?? cmd['textureImage'];
    if (raw is PixelBuffer) return raw;
    if (raw is Map) {
      final m = raw;
      final w = _int(m['width'] ?? m['w']);
      final h = _int(m['height'] ?? m['h']);
      if (w > 0 && h > 0) {
        final img = _decodeTextureBytes(w, h, m['data'] ?? m['pixels'] ?? m['rgba'] ?? m['bytes']);
        if (img != null) return img;
      }
    }
    final w = _int(cmd['textureWidth']);
    final h = _int(cmd['textureHeight']);
    if (w > 0 && h > 0) {
      return _decodeTextureBytes(
          w, h, cmd['textureData'] ?? cmd['texturePixels']);
    }
    return null;
  }

  PixelBuffer? _decodeTextureBytes(int w, int h, Object? data) {
    if (w > PixelBuffer.maxDimension ||
        h > PixelBuffer.maxDimension ||
        w * h > PixelBuffer.maxPixels) {
      _log('WGSL texture ${w}x$h exceeds software raster caps');
      return null;
    }
    List<int>? bytes;
    if (data is Uint8List) {
      bytes = data;
    } else if (data is List) {
      bytes = [for (final e in data) _num(e).round().clamp(0, 255)];
    } else if (data is String && data.isNotEmpty) {
      try {
        final hex = data.replaceAll(RegExp(r'\s+'), '');
        if (data.length.isOdd || !RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(data)) {
          final out = <int>[];
          for (var i = 0; i + 1 < hex.length; i += 2) {
            out.add(int.tryParse(hex.substring(i, i + 2), radix: 16) ?? 0);
          }
          bytes = out;
        } else {
          bytes = base64Decode(data);
        }
      } catch (_) {
        bytes = null;
      }
    }
    if (bytes == null || bytes.length < w * h * 4) {
      _log('WGSL texture data too short for ${w}x$h');
      return null;
    }
    return PixelBuffer.fromRgba(w, h, bytes);
  }

  WgslSampler _parseSampler(Map<String, dynamic> cmd) {
    final raw = cmd['sampler'];
    if (raw is Map) return WgslSampler.fromMap(raw);
    final map = <String, dynamic>{};
    for (final key in const [
      'filter',
      'textureFilter',
      'minFilter',
      'magFilter',
      'wrapS',
      'wrapT',
      'addressModeU',
      'addressModeV',
    ]) {
      if (cmd[key] != null) map[key] = cmd[key];
    }
    return map.isEmpty ? const WgslSampler() : WgslSampler.fromMap(map);
  }

  Map<String, WgslValue> _parseUniforms(
      Map<String, dynamic> cmd, WgslShaderModule module) {
    final out = <String, WgslValue>{};
    final raw = cmd['uniforms'];
    if (raw is! Map) return out;
    for (final entry in raw.entries) {
      final name = '${entry.key}';
      final type = module.uniformTypes[name] ?? module.globalType(name);
      if (type != null && type.kind != 'texture' && type.kind != 'sampler') {
        out[name] = _valueFromRaw(module, type, entry.value);
      } else {
        final flat = _flattenNumbers(entry.value);
        if (flat.length <= 1) {
          out[name] = WgslValue(WgslType.f32, [flat.isEmpty ? 0.0 : flat.first]);
        } else {
          final n = flat.length.clamp(2, 4);
          out[name] = WgslValue(WgslType.vec('f32', n), flat.sublist(0, n));
        }
      }
    }
    return out;
  }

  void _drawWgsl(Map<String, dynamic> cmd, String source) {
    final module = _compileModule(source);
    if (!module.compiled) {
      _log('WGSL draw skipped: ${module.error ?? 'shader failed to compile'}');
      return;
    }
    final vsNameRaw = cmd['vertexEntry'] ?? cmd['vs'];
    final vsName = vsNameRaw is String
        ? vsNameRaw
        : (module.vertexEntries.isNotEmpty ? module.vertexEntries.first : null);
    if (vsName == null) {
      _log('WGSL draw skipped: module has no @vertex entry');
      return;
    }
    final fsNameRaw = cmd['fragmentEntry'] ?? cmd['fs'];
    final fsName = fsNameRaw is String
        ? fsNameRaw
        : (module.fragmentEntries.isNotEmpty
            ? module.fragmentEntries.first
            : null);
    if (fsName == null) {
      _log('WGSL draw skipped: module has no @fragment entry');
      return;
    }
    final WgslFunctionInfo vsInfo;
    final WgslFunctionInfo fsInfo;
    try {
      vsInfo = module.functionInfo(vsName);
      fsInfo = module.functionInfo(fsName);
    } on WgslUnsupported catch (e) {
      _log('WGSL draw error: ${e.message}');
      return;
    }

    final savedViewport = viewport;
    try {
      final vpRaw = cmd['viewport'];
      if (vpRaw is List && vpRaw.length >= 4) {
        viewport = _intList(vpRaw);
      }
      final clip = _resolveClip(
          cmd['scissor'] is List ? _intList(cmd['scissor']) : null);
      final uniforms = _parseUniforms(cmd, module);
      final texture = _parseTextureFromCommand(cmd);
      final sampler = _parseSampler(cmd);

      final locParams = [
        for (final p in vsInfo.params)
          if (p.location != null) p,
      ]..sort((a, b) => a.location!.compareTo(b.location!));

      final rawVerts = cmd['vertices'] ?? cmd['vertexData'];
      List<Map<String, dynamic>>? vertexMaps;
      List<double>? flatVerts;
      if (rawVerts is List && rawVerts.isNotEmpty) {
        if (rawVerts.first is Map) {
          vertexMaps = [
            for (final m in rawVerts)
              if (m is Map) Map<String, dynamic>.from(m),
          ];
        } else if (rawVerts.first is List) {
          vertexMaps = [
            for (final m in rawVerts)
              if (m is Map) Map<String, dynamic>.from(m),
          ];
          if (vertexMaps.isEmpty) {
            vertexMaps = null;
            flatVerts = _flattenNumbers(rawVerts);
          }
        } else {
          flatVerts = _flattenNumbers(rawVerts);
        }
      }

      final buffers = <_WgslBuffer>[];
      var nextParam = 0;
      final rawBuffers = cmd['vertexBuffers'];
      if (rawBuffers is List) {
        for (final rawBuf in rawBuffers) {
          if (rawBuf is List) {
            if (nextParam >= locParams.length) break;
            final p = locParams[nextParam++];
            final comps = p.type.components.clamp(1, 16);
            final data = _flattenNumbers(rawBuf);
            if (data.isEmpty) continue;
            buffers.add(_WgslBuffer(
              data,
              comps,
              0,
              'vertex',
              [_WgslAttr(p.location!, 0, comps)],
            ));
          } else if (rawBuf is Map) {
            final m = Map<String, dynamic>.from(rawBuf);
            final data = _flattenNumbers(
                m['data'] ?? m['values'] ?? m['buffer'] ?? m['array']);
            if (data.isEmpty) continue;
            final attrs = <_WgslAttr>[];
            final attrsRaw = m['attributes'] ?? m['layout'];
            if (attrsRaw is List) {
              for (final a in attrsRaw) {
                if (a is! Map) continue;
                final loc = _int(a['location'] ?? a['shaderLocation'] ?? a['loc']);
                final off = _int(a['offset']);
                var comps = _int(a['components']);
                if (comps <= 0) {
                  final fmt = '${a['format'] ?? a['type'] ?? ''}'.toLowerCase();
                  final mFmt = RegExp(r'([234])').firstMatch(fmt);
                  if (mFmt != null) {
                    comps = int.parse(mFmt.group(1)!);
                  } else {
                    WgslParam? p;
                    for (final q in locParams) {
                      if (q.location == loc) p = q;
                    }
                    comps = p?.type.components ?? 1;
                  }
                }
                if (comps <= 0) comps = 1;
                attrs.add(_WgslAttr(loc, off, comps));
              }
            }
            if (attrs.isEmpty) {
              if (nextParam < locParams.length) {
                final p = locParams[nextParam++];
                attrs.add(_WgslAttr(
                    p.location!, 0, p.type.components.clamp(1, 16)));
              } else {
                continue;
              }
            }
            var stride = _int(m['stride']);
            if (stride <= 0) {
              stride = 0;
              for (final a in attrs) {
                stride = math.max(stride, a.offset + a.components);
              }
            }
            if (stride <= 0) stride = 1;
            buffers.add(_WgslBuffer(
              data,
              stride,
              _int(m['offset']),
              '${m['stepMode'] ?? 'vertex'}',
              attrs,
            ));
          }
        }
      }
      if (buffers.isEmpty &&
          vertexMaps == null &&
          flatVerts != null &&
          flatVerts.isNotEmpty &&
          locParams.isNotEmpty) {
        final first = locParams.first;
        final comps = first.type.components.clamp(1, 16);
        final stride = math.max(comps, _int(cmd['vertexStride'], comps));
        final attrs = <_WgslAttr>[];
        var off = 0;
        for (final p in locParams) {
          final c = p.type.components.clamp(1, 16);
          if (off + c > stride) break;
          attrs.add(_WgslAttr(p.location!, off, c));
          off += c;
        }
        if (attrs.isNotEmpty) {
          buffers.add(_WgslBuffer(flatVerts, stride, 0, 'vertex', attrs));
        }
      }

      // Determine vertex count / indices.
      List<int>? indices =
          _parseIndices(cmd['indices'] ?? cmd['indexBuffer']);
      var availableVertexCount = 0;
      if (vertexMaps != null) {
        availableVertexCount = vertexMaps.length;
      } else if (buffers.isNotEmpty) {
        availableVertexCount = 1 << 30;
        var any = false;
        for (final b in buffers) {
          if (b.stepMode == 'instance') continue;
          any = true;
          final count =
              b.stride > 0 ? math.max(0, (b.data.length - b.offset) ~/ b.stride) : 0;
          availableVertexCount = math.min(availableVertexCount, count);
        }
        if (!any) availableVertexCount = 1;
      } else if (flatVerts != null) {
        availableVertexCount = 0;
      }

      if (indices != null) {
        final start = _int(cmd['indexOffset'] ?? cmd['firstIndex']);
        if (start > 0) {
          indices = start >= indices.length ? const [] : indices.sublist(start);
        }
        final explicitCount = cmd.containsKey('indexCount')
            ? _int(cmd['indexCount'])
            : cmd.containsKey('count')
                ? _int(cmd['count'])
                : null;
        if (explicitCount != null && explicitCount < indices.length) {
          indices = indices.sublist(0, explicitCount);
        }
        if (indices.length > 200000) {
          _log('WGSL draw: index count ${indices.length} exceeds cap 200000; clamped');
          indices = indices.sublist(0, 200000);
        }
        if (indices.isEmpty) return;
      } else {
        final explicit = cmd.containsKey('vertexCount')
            ? _int(cmd['vertexCount'])
            : cmd.containsKey('count')
                ? _int(cmd['count'])
                : null;
        final count = explicit ?? availableVertexCount;
        if (count <= 0) {
          _log('WGSL draw has no vertices');
          return;
        }
        if (count > 65536) {
          _log('WGSL draw: vertex count $count exceeds cap 65536; clamped');
        }
        final capped = math.min(count, 65536);
        indices = [for (var i = 0; i < capped; i++) i];
      }

      int maxIndex = 0;
      for (final i in indices) {
        if (i > maxIndex) maxIndex = i;
      }
      if (maxIndex >= 65536) {
        _log('WGSL draw: vertex index $maxIndex exceeds cap 65535');
        return;
      }

      WgslValue zeroFor(WgslType t) {
        if (t.kind == 'struct') return module.zeroValue(t);
        if (!t.isNumeric) return WgslValue(t, const []);
        return WgslValue(t, List<double>.filled(t.components, 0.0));
      }

      Map<String, WgslValue> vertexArgs(int vi) {
        final args = <String, WgslValue>{};
        if (vertexMaps != null) {
          if (vi < 0 || vi >= vertexMaps.length) return args;
          final m = vertexMaps[vi];
          for (final p in locParams) {
            final raw = m[p.name] ??
                m['loc${p.location}'] ??
                m['location${p.location}'] ??
                m['${p.location}'];
            if (raw != null) {
              args[p.name] = _valueFromRaw(module, p.type, raw);
            }
          }
          return args;
        }
        for (final p in locParams) {
          _WgslAttr? attr;
          _WgslBuffer? buf;
          for (final b in buffers) {
            for (final a in b.attrs) {
              if (a.location == p.location) {
                attr = a;
                buf = b;
                break;
              }
            }
            if (attr != null) break;
          }
          if (attr == null || buf == null) continue;
          final b = buf;
          final a = attr;
          final viIndex = b.stepMode == 'instance' ? 0 : vi;
          final base = b.offset + viIndex * b.stride + a.offset;
          final flat = <double>[];
          for (var k = 0; k < a.components; k++) {
            final idx = base + k;
            flat.add(idx >= 0 && idx < b.data.length ? b.data[idx] : 0.0);
          }
          args[p.name] = p.type.isNumeric
              ? _convertNumeric(p.type, flat)
              : zeroFor(p.type);
        }
        return args;
      }

      final vertexCache = <int, _WgslVertex?>{};
      var vertexFailed = false;
      _WgslVertex? processVertex(int vi) {
        if (vertexCache.containsKey(vi)) return vertexCache[vi];
        try {
          final out = module.executeVertex(
            vsName,
            args: vertexArgs(vi),
            uniforms: uniforms,
            texture: texture,
            sampler: sampler,
            vertexIndex: vi,
          );
          final clip = out.position;
          final w = clip.length > 3 ? clip[3] : 1.0;
          if (!w.isFinite || w.abs() < 1e-9) {
            return vertexCache[vi] = null;
          }
          final ndcX = clip[0] / w;
          final ndcY = clip[1] / w;
          final ndcZ = clip[2] / w;
          if (!ndcX.isFinite || !ndcY.isFinite || !ndcZ.isFinite) {
            return vertexCache[vi] = null;
          }
          final sx = viewport[0] + (ndcX * 0.5 + 0.5) * viewport[2];
          final sy = viewport[1] + (1.0 - (ndcY * 0.5 + 0.5)) * viewport[3];
          final locTypes = <int, WgslType>{...vsInfo.outputLocations};
          for (final e in out.locations.entries) {
            locTypes.putIfAbsent(
              e.key,
              () => e.value.type.kind == 'vec'
                  ? e.value.type
                  : WgslType.vec('f32', e.value.v.length.clamp(1, 4)),
            );
          }
          return vertexCache[vi] =
              _WgslVertex(sx, sy, ndcZ, 1.0 / w, out.locations, locTypes);
        } on WgslUnsupported catch (e) {
          if (!vertexFailed) {
            vertexFailed = true;
            _log('WGSL vertex error: ${e.message}');
          }
        } catch (e) {
          if (!vertexFailed) {
            vertexFailed = true;
            _log('WGSL vertex runtime error: $e');
          }
        }
        return vertexCache[vi] = null;
      }

      // Pre-process the vertices we will actually use.
      final needed = <int>{...indices};
      for (final vi in needed) {
        processVertex(vi);
        if (vertexFailed) return;
      }

      final rawMode = cmd['mode'];
      int mode;
      if (rawMode is String) {
        switch (rawMode.toLowerCase()) {
          case 'triangle-strip':
            mode = 5;
            break;
          case 'triangle-fan':
            mode = 6;
            break;
          case 'triangle-list':
          case 'triangles':
          default:
            mode = 4;
            break;
        }
      } else {
        mode = _int(rawMode, 4);
      }
      if (mode != 4 && mode != 5 && mode != 6) {
        _log('WGSL unsupported primitive mode "$rawMode"');
        return;
      }

      final depthEnabled = cmd['depthTest'] == true ||
          cmd['depthCompare'] != null ||
          cmd['depthFunc'] != null;
      final depthCompare =
          '${cmd['depthCompare'] ?? cmd['depthFunc'] ?? 'less'}'.toLowerCase();
      final depthWrite =
          depthEnabled && cmd['depthWrite'] != false;
      final blend =
          cmd.containsKey('blend') ? cmd['blend'] == true : defaultBlend;
      var fragmentFailed = false;

      bool depthPass(double z, double dst) {
        switch (depthCompare) {
          case 'less-equal':
          case 'lessequal':
          case 'lequal':
            return z <= dst + 1e-7;
          case 'greater':
            return z > dst + 1e-7;
          case 'greater-equal':
          case 'greaterequal':
          case 'gequal':
            return z >= dst - 1e-7;
          case 'always':
            return true;
          case 'never':
            return false;
          case 'less':
          default:
            return z < dst - 1e-7;
        }
      }

      void raster(_WgslVertex a, _WgslVertex b, _WgslVertex c) {
        if (fragmentFailed) return;
        final area =
            (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
        if (area.abs() < 1e-9) return;
        final minX = math.min(a.x, math.min(b.x, c.x));
        final maxX = math.max(a.x, math.max(b.x, c.x));
        final minY = math.min(a.y, math.min(b.y, c.y));
        final maxY = math.max(a.y, math.max(b.y, c.y));
        final x0 = math.max(clip[0], minX.floor());
        final y0 = math.max(clip[1], minY.floor());
        final x1 = math.min(clip[2], maxX.ceil());
        final y1 = math.min(clip[3], maxY.ceil());
        if (x1 <= x0 || y1 <= y0) return;
        final invArea = 1.0 / area;
        for (var y = y0; y < y1 && !fragmentFailed; y++) {
          final py = y + 0.5;
          for (var x = x0; x < x1; x++) {
            final px = x + 0.5;
            final lc = _edge(a.x, a.y, b.x, b.y, px, py) * invArea;
            final la = _edge(b.x, b.y, c.x, c.y, px, py) * invArea;
            final lb = _edge(c.x, c.y, a.x, a.y, px, py) * invArea;
            if (la < -1e-6 || lb < -1e-6 || lc < -1e-6) continue;
            final z = la * a.z + lb * b.z + lc * c.z;
            final di = y * width + x;
            if (depthEnabled) {
              final dst = _depth[di];
              if (!depthPass(z, dst)) continue;
              if (depthWrite) _depth[di] = z;
            }
            final invW = la * a.invW + lb * b.invW + lc * c.invW;
            final fragArgs = <String, WgslValue>{};
            Map<int, WgslValue>? locVals;
            for (final p in fsInfo.params) {
              if (p.location == null) continue;
              final loc = p.location!;
              locVals ??= <int, WgslValue>{};
              var v = locVals[loc];
              if (v == null) {
                final n = a.locationTypes[loc]?.components ??
                    b.locationTypes[loc]?.components ??
                    c.locationTypes[loc]?.components ??
                    (a.locations[loc]?.v.length ??
                        b.locations[loc]?.v.length ??
                        c.locations[loc]?.v.length ??
                        0);
                if (n > 0) {
                  final av = a.locations[loc]?.v;
                  final bv = b.locations[loc]?.v;
                  final cv = c.locations[loc]?.v;
                  final out = List<double>.filled(n, 0.0);
                  for (var i = 0; i < n; i++) {
                    final x0v = av != null && i < av.length
                        ? av[i]
                        : (av != null && av.length == 1 ? av[0] : 0.0);
                    final x1v = bv != null && i < bv.length
                        ? bv[i]
                        : (bv != null && bv.length == 1 ? bv[0] : 0.0);
                    final x2v = cv != null && i < cv.length
                        ? cv[i]
                        : (cv != null && cv.length == 1 ? cv[0] : 0.0);
                    out[i] = la * x0v + lb * x1v + lc * x2v;
                  }
                  final t = a.locationTypes[loc] ??
                      b.locationTypes[loc] ??
                      c.locationTypes[loc] ??
                      WgslType.vec('f32', n);
                  v = WgslValue(t, out);
                  locVals[loc] = v;
                }
              }
              if (v != null) {
                fragArgs[p.name] = p.type.isNumeric
                    ? _convertNumeric(p.type, v.v)
                    : v;
              }
            }
            try {
              final out = module.executeFragment(
                fsName,
                args: fragArgs,
                uniforms: uniforms,
                texture: texture,
                sampler: sampler,
                fragCoord: [px, py, z, invW],
              );
              if (out.color == null) continue;
              final r = out.color![0].clamp(0.0, 1.0).toDouble();
              final g = out.color![1].clamp(0.0, 1.0).toDouble();
              final bl = out.color![2].clamp(0.0, 1.0).toDouble();
              final al = out.color![3].clamp(0.0, 1.0).toDouble();
              if (blend) {
                buffer.blendIndex(
                    di * 4, Rgba(r, g, bl, al), CanvasComposite.sourceOver);
              } else {
                final d = buffer.data;
                d[di * 4] = (r * 255).round();
                d[di * 4 + 1] = (g * 255).round();
                d[di * 4 + 2] = (bl * 255).round();
                d[di * 4 + 3] = (al * 255).round();
              }
            } on WgslUnsupported catch (e) {
              fragmentFailed = true;
              _log('WGSL fragment error: ${e.message}');
              break;
            } catch (e) {
              fragmentFailed = true;
              _log('WGSL fragment runtime error: $e');
              break;
            }
          }
        }
      }

      void emitIndices(int ia, int ib, int ic) {
        final a = vertexCache[ia];
        final b = vertexCache[ib];
        final c = vertexCache[ic];
        if (a == null || b == null || c == null) return;
        raster(a, b, c);
      }

      if (mode == 4) {
        for (var i = 0; i + 2 < indices.length; i += 3) {
          emitIndices(indices[i], indices[i + 1], indices[i + 2]);
          if (fragmentFailed) break;
        }
      } else if (mode == 5) {
        for (var i = 0; i + 2 < indices.length; i++) {
          if (i.isEven) {
            emitIndices(indices[i], indices[i + 1], indices[i + 2]);
          } else {
            emitIndices(indices[i + 1], indices[i], indices[i + 2]);
          }
          if (fragmentFailed) break;
        }
      } else {
        for (var i = 1; i + 1 < indices.length; i++) {
          emitIndices(indices[0], indices[i], indices[i + 1]);
          if (fragmentFailed) break;
        }
      }
    } on WgslUnsupported catch (e) {
      _log('WGSL draw error: ${e.message}');
    } catch (e) {
      _log('WGSL draw runtime error: $e');
    } finally {
      viewport = savedViewport;
    }
  }

  List<int> _resolveClip(List<int>? extraScissor) {
    var x0 = math.max(0, viewport[0]);
    var y0 = math.max(0, viewport[1]);
    var x1 = math.min(width, viewport[0] + viewport[2]);
    var y1 = math.min(height, viewport[1] + viewport[3]);
    for (final s in [scissor, extraScissor]) {
      if (s == null || s.length < 4) continue;
      x0 = math.max(x0, s[0]);
      y0 = math.max(y0, s[1]);
      x1 = math.min(x1, s[0] + s[2]);
      y1 = math.min(y1, s[1] + s[3]);
    }
    return [
      x0.clamp(0, width),
      y0.clamp(0, height),
      x1.clamp(0, width),
      y1.clamp(0, height)
    ];
  }

  void _rasterTriangle(
    _GpuVertex a,
    _GpuVertex b,
    _GpuVertex c,
    List<int> clip,
    bool depthTest,
    bool blend,
    bool lessEqual,
  ) {
    final area =
        (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
    if (area.abs() < 1e-9) return;
    final minX = math.min(a.x, math.min(b.x, c.x));
    final maxX = math.max(a.x, math.max(b.x, c.x));
    final minY = math.min(a.y, math.min(b.y, c.y));
    final maxY = math.max(a.y, math.max(b.y, c.y));
    final x0 = math.max(clip[0], minX.floor());
    final y0 = math.max(clip[1], minY.floor());
    final x1 = math.min(clip[2], maxX.ceil());
    final y1 = math.min(clip[3], maxY.ceil());
    if (x1 <= x0 || y1 <= y0) return;
    final invArea = 1.0 / area;
    for (var y = y0; y < y1; y++) {
      final py = y + 0.5;
      for (var x = x0; x < x1; x++) {
        final px = x + 0.5;
        final lc = _edge(a.x, a.y, b.x, b.y, px, py) * invArea;
        final la = _edge(b.x, b.y, c.x, c.y, px, py) * invArea;
        final lb = _edge(c.x, c.y, a.x, a.y, px, py) * invArea;
        if (la < -1e-6 || lb < -1e-6 || lc < -1e-6) continue;
        final z = la * a.z + lb * b.z + lc * c.z;
        final di = y * width + x;
        if (depthTest) {
          final dst = _depth[di];
          final pass = lessEqual ? z <= dst + 1e-7 : z < dst - 1e-7;
          if (!pass) continue;
          _depth[di] = z;
        }
        final r = (la * a.color[0] + lb * b.color[0] + lc * c.color[0])
            .clamp(0.0, 1.0)
            .toDouble();
        final g = (la * a.color[1] + lb * b.color[1] + lc * c.color[1])
            .clamp(0.0, 1.0)
            .toDouble();
        final bl = (la * a.color[2] + lb * b.color[2] + lc * c.color[2])
            .clamp(0.0, 1.0)
            .toDouble();
        final al = (la * a.color[3] + lb * b.color[3] + lc * c.color[3])
            .clamp(0.0, 1.0)
            .toDouble();
        if (blend) {
          buffer.blendIndex(
              di * 4, Rgba(r, g, bl, al), CanvasComposite.sourceOver);
        } else {
          final d = buffer.data;
          d[di * 4] = (r * 255).round();
          d[di * 4 + 1] = (g * 255).round();
          d[di * 4 + 2] = (bl * 255).round();
          d[di * 4 + 3] = (al * 255).round();
        }
      }
    }
  }

  double _edge(double ax, double ay, double bx, double by, double px, double py) =>
      (bx - ax) * (py - ay) - (by - ay) * (px - ax);
}
