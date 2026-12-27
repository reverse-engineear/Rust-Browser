import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'canvas_color.dart';
import 'glsl_interpreter.dart';
import 'pixel_buffer.dart';

/// Result object returned by [SoftwareWebGLContext.getUniformLocation].
class SoftwareUniformLocation {
  final int programId;
  final String name;
  final String type;
  const SoftwareUniformLocation(this.programId, this.name, this.type);

  @override
  String toString() => 'UniformLocation($programId, $name, $type)';
}

class _SoftwareShader {
  final int id;
  final int type; // 0x8B31 vertex / 0x8B30 fragment
  String source = '';
  bool compiled = false;
  String? error;
  bool deleted = false;
  GlslShaderModule? module;
  _SoftwareShader(this.id, this.type);
}

class _ActiveUniform {
  final String name;
  final String type;
  final int size;
  const _ActiveUniform(this.name, this.type, this.size);
}

class _ActiveAttrib {
  final String name;
  final String type;
  final int size;
  const _ActiveAttrib(this.name, this.type, this.size);
}

class _SoftwareProgram {
  final int id;
  final List<int> shaders = [];
  bool linked = false;
  String? error;
  bool deleted = false;
  GlslProgram? glsl;
  final Map<String, int> boundAttribLocations = {};
  final List<_ActiveUniform> activeUniforms = [];
  final List<_ActiveAttrib> activeAttribs = [];
  final List<String> uniformOrder = [];
  final Map<String, GlslValue> uniformValues = {};
  _SoftwareProgram(this.id);
}

class _SoftwareBuffer {
  final int id;
  List<double> data = [];
  Uint8List? rawBytes;
  int byteLength = 0;
  int usage = 0;
  int? target;
  _SoftwareBuffer(this.id);
}

class _SoftwareTexture {
  final int id;
  PixelBuffer? image;
  int minFilter = 0x2703;
  int magFilter = 0x2601;
  int wrapS = 0x812F;
  int wrapT = 0x812F;
  bool minFilterSet = false;
  bool magFilterSet = false;
  int levelCount = 1;
  _SoftwareTexture(this.id);

  GlslTextureParams toParams() => GlslTextureParams(
        minFilter: minFilter,
        magFilter: magFilter,
        wrapS: wrapS,
        wrapT: wrapT,
        minFilterSet: minFilterSet,
        magFilterSet: magFilterSet,
      );
}

class _SoftwareRenderbuffer {
  final int id;
  int width = 0;
  int height = 0;
  PixelBuffer? color;
  Float32List? depth;
  _SoftwareRenderbuffer(this.id);
}

class _SoftwareFramebuffer {
  final int id;
  int? colorTextureId;
  int? depthTextureId;
  int? colorRenderbufferId;
  int? depthRenderbufferId;
  Float32List? ownDepth;
  Uint8List? ownStencil;
  _SoftwareFramebuffer(this.id);
}

class _ClipVertex {
  final List<double> clip;
  final Map<String, List<double>> varyings;
  const _ClipVertex(this.clip, this.varyings);
}

class _AttribPointer {
  int size;
  int type;
  bool normalized;
  int stride;
  int offset;
  int bufferId;
  _AttribPointer({
    required this.size,
    required this.type,
    required this.normalized,
    required this.stride,
    required this.offset,
    required this.bufferId,
  });
}

class _VertexOut {
  final double x;
  final double y;
  final double z;
  final double invW;
  final Map<String, List<double>> varyings;
  const _VertexOut(this.x, this.y, this.z, this.invW, this.varyings);
}

typedef _FragmentFunc = List<double>? Function(
  double px,
  double py,
  double depth,
  double fragW,
  Map<String, List<double>> varyings,
);

/// CPU implementation of the recorded WebGL 1/2 API surface.
///
/// It executes a common GLSL ES 1.00/3.00 subset through
/// [GlslProgram], rasterizes triangles with depth test, viewport, scissor,
/// simple blending, texture sampling and `readPixels`. Unsupported GLSL
/// constructs log via [logs] / [onLog] and skip the draw rather than throwing.
class SoftwareWebGLContext {
  static const int depthBufferBit = 0x0100;
  static const int stencilBufferBit = 0x0400;
  static const int colorBufferBit = 0x4000;

  static const int points = 0x0000;
  static const int lines = 0x0001;
  static const int lineLoop = 0x0002;
  static const int lineStrip = 0x0003;
  static const int triangles = 0x0004;
  static const int triangleStrip = 0x0005;
  static const int triangleFan = 0x0006;

  static const int byte = 0x1400;
  static const int unsignedByte = 0x1401;
  static const int shortType = 0x1402;
  static const int unsignedShort = 0x1403;
  static const int intType = 0x1404;
  static const int unsignedInt = 0x1405;
  static const int floatType = 0x1406;

  static const int vertexShader = 0x8B31;
  static const int fragmentShader = 0x8B30;
  static const int compileStatus = 0x8B81;
  static const int linkStatus = 0x8B82;
  static const int activeUniforms = 0x8B86;
  static const int activeAttributes = 0x8B89;
  static const int attachedShaders = 0x8B85;
  static const int deleteStatus = 0x8B80;

  static const int arrayBuffer = 0x8892;
  static const int elementArrayBuffer = 0x8893;
  static const int staticDraw = 0x88E4;
  static const int dynamicDraw = 0x88E8;
  static const int bufferSize = 0x8764;

  static const int depthTest = 0x0B71;
  static const int blend = 0x0BE2;
  static const int cullFaceCap = 0x0B44;
  static const int scissorTest = 0x0C11;

  static const int never = 0x0200;
  static const int less = 0x0201;
  static const int equal = 0x0202;
  static const int lequal = 0x0203;
  static const int greater = 0x0204;
  static const int notequal = 0x0205;
  static const int gequal = 0x0206;
  static const int always = 0x0207;

  static const int zero = 0;
  static const int one = 1;
  static const int srcColor = 0x0300;
  static const int oneMinusSrcColor = 0x0301;
  static const int srcAlpha = 0x0302;
  static const int oneMinusSrcAlpha = 0x0303;
  static const int dstAlpha = 0x0304;
  static const int oneMinusDstAlpha = 0x0305;
  static const int dstColor = 0x0306;
  static const int oneMinusDstColor = 0x0307;
  static const int srcAlphaSaturate = 0x0308;
  static const int funcAdd = 0x8006;
  static const int funcSubtract = 0x800A;
  static const int funcReverseSubtract = 0x800B;

  static const int front = 0x0404;
  static const int back = 0x0405;
  static const int frontAndBack = 0x0408;
  static const int cw = 0x0900;
  static const int ccw = 0x0901;

  static const int texture2D = 0x0DE1;
  static const int texture0 = 0x84C0;
  static const int rgba = 0x1908;
  static const int nearest = 0x2600;
  static const int linear = 0x2601;
  static const int repeat = 0x2901;
  static const int clampToEdge = 0x812F;
  static const int mirroredRepeat = 0x8370;
  static const int nearestMipmapNearest = 0x2700;
  static const int linearMipmapNearest = 0x2701;
  static const int nearestMipmapLinear = 0x2702;
  static const int linearMipmapLinear = 0x2703;

  static const int framebuffer = 0x8D40;
  static const int renderbuffer = 0x8D41;
  static const int colorAttachment0 = 0x8CE0;
  static const int depthAttachment = 0x8D00;
  static const int framebufferComplete = 0x8CD5;
  static const int framebufferIncompleteAttachment = 0x8CD6;
  static const int framebufferUnsupported = 0x8CDD;

  static const int maxDrawVertices = 200000;
  static const int maxFramebufferDimension = 4096;

  final int width;
  final int height;
  final PixelBuffer buffer;
  late Float32List depthBuffer;
  late Uint8List stencilBuffer;

  final Map<int, _SoftwareShader> _shaders = {};
  final Map<int, _SoftwareProgram> _programs = {};
  final Map<int, _SoftwareBuffer> _buffers = {};
  final Map<int, _SoftwareTexture> _textures = {};
  final Map<int, _SoftwareRenderbuffer> _renderbuffers = {};
  final Map<int, _SoftwareFramebuffer> _framebuffers = {};
  int? _boundFramebufferId;
  int? _boundRenderbufferId;
  final Map<int, _AttribPointer> _attribPointers = {};
  final Set<int> _enabledAttribs = {};
  final Map<int, List<double>> _genericAttribs = {};
  final Set<int> _enabledCaps = {};
  final List<bool> _colorMask = [true, true, true, true];
  int _nextId = 1;

  int? currentProgramId;
  int? _arrayBufferId;
  int? _elementBufferId;
  int? _activeTextureUnit = 0;
  final Map<int, int?> _boundTextures = {};

  Rgba _clearColor = const Rgba(0, 0, 0, 0);
  double _clearDepth = 1.0;
  int clearStencilValue = 0;
  List<int> _viewport = [0, 0, 0, 0];
  List<int> _scissor = [0, 0, 0, 0];
  int depthFuncMode = less;
  bool _depthMask = true;
  int blendSrcRgb = one;
  int blendDstRgb = zero;
  int blendSrcAlpha = one;
  int blendDstAlpha = zero;
  int blendEquationRgb = funcAdd;
  int blendEquationAlpha = funcAdd;
  int cullFaceMode = back;
  int frontFaceMode = ccw;
  double lineWidthValue = 1.0;

  final List<String> logs = [];
  final Set<String> _loggedOnce = {};
  final void Function(String message)? onLog;
  final Map<String, Uint8List> readbacks = {};
  final Map<String, int> framebufferStatus = {};
  Uint8List? lastReadPixels;
  int lastFramebufferStatus = framebufferComplete;

  SoftwareWebGLContext(
    this.width,
    this.height, {
    PixelBuffer? buffer,
    this.onLog,
  })  : buffer = buffer ?? PixelBuffer(width, height),
        depthBuffer = Float32List(width * height)..fillRange(0, width * height, 1.0),
        stencilBuffer = Uint8List(width * height) {
    _viewport = [0, 0, width, height];
    _scissor = [0, 0, width, height];
  }

  void _log(String message) {
    logs.add(message);
    onLog?.call(message);
  }

  void _logOnce(String message) {
    if (_loggedOnce.add(message)) _log(message);
  }

  int _allocId(int? requested) {
    if (requested != null) {
      if (requested >= _nextId) _nextId = requested + 1;
      return requested;
    }
    return _nextId++;
  }

  bool _isEnabled(int cap) => _enabledCaps.contains(cap);

  // ------------------------- framebuffer target ---------------------------

  _SoftwareFramebuffer? get _boundFramebuffer =>
      _boundFramebufferId == null ? null : _framebuffers[_boundFramebufferId];

  PixelBuffer? _fboColorBuffer(_SoftwareFramebuffer fb) {
    if (fb.colorRenderbufferId != null) {
      final rb = _renderbuffers[fb.colorRenderbufferId];
      if (rb != null && rb.color != null) return rb.color;
    }
    if (fb.colorTextureId != null) {
      final img = _textures[fb.colorTextureId]?.image;
      if (img != null) return img;
    }
    return null;
  }

  Float32List? _fboDepthBuffer(_SoftwareFramebuffer fb, int w, int h) {
    if (fb.depthRenderbufferId != null) {
      final rb = _renderbuffers[fb.depthRenderbufferId];
      if (rb != null) {
        if (rb.width <= 0 || rb.height <= 0) {
          rb.width = w;
          rb.height = h;
        }
        final len = rb.width * rb.height;
        rb.depth ??= Float32List(len)..fillRange(0, len, 1.0);
        if (rb.depth!.length >= w * h) {
          if (rb.depth!.length != w * h) {
            rb.depth = Float32List(w * h)..fillRange(0, w * h, 1.0);
          }
          return rb.depth;
        }
        rb.depth = Float32List(w * h)..fillRange(0, w * h, 1.0);
        return rb.depth;
      }
    }
    if (fb.ownDepth == null || fb.ownDepth!.length != w * h) {
      fb.ownDepth = Float32List(w * h)..fillRange(0, w * h, 1.0);
    }
    return fb.ownDepth;
  }

  Uint8List _fboStencilBuffer(_SoftwareFramebuffer fb, int w, int h) {
    if (fb.ownStencil == null || fb.ownStencil!.length != w * h) {
      fb.ownStencil = Uint8List(w * h);
    }
    return fb.ownStencil!;
  }

  PixelBuffer get _colorTarget {
    final fb = _boundFramebuffer;
    if (fb != null) {
      final b = _fboColorBuffer(fb);
      if (b != null) return b;
    }
    return buffer;
  }

  Float32List get _depthTarget {
    final fb = _boundFramebuffer;
    if (fb != null) {
      final color = _fboColorBuffer(fb);
      if (color != null) {
        final d = _fboDepthBuffer(fb, color.width, color.height);
        if (d != null) return d;
      }
    }
    return depthBuffer;
  }

  Uint8List get _stencilTarget {
    final fb = _boundFramebuffer;
    if (fb != null) {
      final color = _fboColorBuffer(fb);
      if (color != null) {
        return _fboStencilBuffer(fb, color.width, color.height);
      }
    }
    return stencilBuffer;
  }

  int get _targetWidth => _boundFramebuffer != null
      ? (_fboColorBuffer(_boundFramebuffer!)?.width ?? width)
      : width;

  int get _targetHeight => _boundFramebuffer != null
      ? (_fboColorBuffer(_boundFramebuffer!)?.height ?? height)
      : height;

  // ------------------------- shader/program API ---------------------------

  int createShader(int type) {
    final id = _nextId++;
    _shaders[id] = _SoftwareShader(id, type);
    return id;
  }

  void shaderSource(int shader, String source) {
    final s = _shaders[shader];
    if (s != null) {
      s.source = source;
      s.compiled = false;
      s.module = null;
      s.error = null;
    }
  }

  String getShaderSource(int shader) => _shaders[shader]?.source ?? '';

  void compileShader(int shader) {
    final s = _shaders[shader];
    if (s == null) return;
    final stage = s.type == vertexShader ? 'vertex' : 'fragment';
    final module = GlslShaderModule.compile(s.source, stage, onLog: _log);
    s.module = module;
    s.compiled = module.compiled;
    s.error = module.error;
  }

  dynamic getShaderParameter(int shader, int pname) {
    final s = _shaders[shader];
    if (s == null) return false;
    if (pname == compileStatus) return s.compiled;
    if (pname == deleteStatus) return s.deleted;
    return false;
  }

  String getShaderInfoLog(int shader) => _shaders[shader]?.error ?? '';
  void deleteShader(int shader) {
    final s = _shaders[shader];
    if (s != null) s.deleted = true;
  }

  bool isShader(int shader) => _shaders.containsKey(shader);

  int createProgram() {
    final id = _nextId++;
    _programs[id] = _SoftwareProgram(id);
    return id;
  }

  void attachShader(int program, int shader) {
    final p = _programs[program];
    if (p == null || !_shaders.containsKey(shader)) return;
    if (!p.shaders.contains(shader)) p.shaders.add(shader);
  }

  void detachShader(int program, int shader) {
    _programs[program]?.shaders.remove(shader);
  }

  List<int> getAttachedShaders(int program) =>
      List<int>.of(_programs[program]?.shaders ?? const []);

  void bindAttribLocation(int program, int index, String name) {
    final p = _programs[program];
    if (p != null) p.boundAttribLocations[name] = index;
  }

  void linkProgram(int program) {
    final p = _programs[program];
    if (p == null) return;
    _SoftwareShader? vs;
    _SoftwareShader? fs;
    for (final sid in p.shaders) {
      final s = _shaders[sid];
      if (s == null) continue;
      if (s.type == vertexShader) vs = s;
      if (s.type == fragmentShader) fs = s;
    }
    if (vs == null || fs == null) {
      p.linked = false;
      p.error = 'program requires one vertex and one fragment shader';
      _log('GLSL link error: ${p.error}');
      return;
    }
    if (vs.module == null) {
      compileShader(vs.id);
    }
    if (fs.module == null) {
      compileShader(fs.id);
    }
    final glsl =
        GlslProgram.link(vs.module!, fs.module!, onLog: _log);
    // Apply bindAttribLocation overrides.
    for (final e in p.boundAttribLocations.entries) {
      if (glsl.attributeTypes.containsKey(e.key)) {
        glsl.attributeLocations[e.key] = e.value;
      }
    }
    p.glsl = glsl;
    p.linked = glsl.linked;
    p.error = glsl.error;
    p.activeUniforms.clear();
    p.activeAttribs.clear();
    p.uniformOrder.clear();
    for (final e in glsl.uniformTypes.entries) {
      p.activeUniforms.add(_ActiveUniform(e.key, e.value, 1));
      p.uniformOrder.add(e.key);
    }
    for (final name in glsl.attributeTypes.keys) {
      p.activeAttribs.add(
          _ActiveAttrib(name, glsl.attributeTypes[name]!, 1));
    }
  }

  void validateProgram(int program) {}
  String getProgramInfoLog(int program) => _programs[program]?.error ?? '';

  dynamic getProgramParameter(int program, int pname) {
    final p = _programs[program];
    if (p == null) return false;
    if (pname == linkStatus) return p.linked;
    if (pname == activeUniforms) return p.activeUniforms.length;
    if (pname == activeAttributes) return p.activeAttribs.length;
    if (pname == attachedShaders) return p.shaders.length;
    if (pname == deleteStatus) return p.deleted;
    return false;
  }

  void deleteProgram(int program) {
    final p = _programs[program];
    if (p != null) p.deleted = true;
  }

  bool isProgram(int program) => _programs.containsKey(program);

  void useProgram(int? program) {
    currentProgramId = (program != null && _programs.containsKey(program))
        ? program
        : null;
  }

  Map<String, dynamic>? getActiveAttrib(int program, int index) {
    final p = _programs[program];
    if (p == null || index < 0 || index >= p.activeAttribs.length) return null;
    final a = p.activeAttribs[index];
    return {'name': a.name, 'size': a.size, 'type': _glTypeFor(a.type)};
  }

  Map<String, dynamic>? getActiveUniform(int program, int index) {
    final p = _programs[program];
    if (p == null || index < 0 || index >= p.activeUniforms.length) return null;
    final u = p.activeUniforms[index];
    return {'name': u.name, 'size': u.size, 'type': _glTypeFor(u.type)};
  }

  int _glTypeFor(String glslType) {
    switch (glslType) {
      case 'float':
        return floatType;
      case 'int':
      case 'bool':
        return intType;
      case 'vec2':
        return 0x8B50;
      case 'vec3':
        return 0x8B51;
      case 'vec4':
        return 0x8B52;
      case 'ivec2':
        return 0x8B53;
      case 'ivec3':
        return 0x8B54;
      case 'ivec4':
        return 0x8B55;
      case 'mat2':
        return 0x8B5A;
      case 'mat3':
        return 0x8B5B;
      case 'mat4':
        return 0x8B5C;
      case 'sampler2D':
        return 0x8B5E;
      default:
        return 0x8B52;
    }
  }

  int getAttribLocation(int program, String name) {
    final glsl = _programs[program]?.glsl;
    if (glsl == null) return -1;
    return glsl.getAttributeLocation(name);
  }

  SoftwareUniformLocation? getUniformLocation(int program, String name) {
    final p = _programs[program];
    final glsl = p?.glsl;
    if (p == null || glsl == null) return null;
    var key = name;
    if (key.endsWith('[0]')) key = key.substring(0, key.length - 3);
    final type = glsl.uniformTypes[key];
    if (type == null) return null;
    return SoftwareUniformLocation(program, key, type);
  }

  SoftwareUniformLocation? _resolveUniformLocation(Object? loc) {
    if (loc is SoftwareUniformLocation) return loc;
    int? programId;
    String? name;
    if (loc is Map) {
      if (loc['program'] is num) programId = (loc['program'] as num).toInt();
      if (loc['name'] is String) name = loc['name'] as String;
      if (name == null && loc['location'] is String) {
        name = loc['location'] as String;
      }
    } else if (loc is String) {
      name = loc;
    }
    final pid = programId ?? currentProgramId;
    if (pid == null) return null;
    final p = _programs[pid];
    if (p == null) return null;
    if (name == null && loc is num) {
      final idx = loc.toInt();
      if (idx >= 0 && idx < p.uniformOrder.length) {
        name = p.uniformOrder[idx];
      }
    }
    if (name == null) return null;
    if (name.endsWith('[0]')) name = name.substring(0, name.length - 3);
    final type = p.glsl?.uniformTypes[name];
    if (type == null) return null;
    return SoftwareUniformLocation(pid, name, type);
  }

  void _setUniformValues(Object? location, List<double> raw) {
    final loc = _resolveUniformLocation(location);
    if (loc == null) return;
    final p = _programs[loc.programId];
    if (p == null) return;
    p.uniformValues[loc.name] = GlslValue.fromUniform(loc.type, raw);
  }

  void uniform1i(Object? location, int v) => _setUniformValues(location, [v.toDouble()]);
  void uniform1f(Object? location, double v) => _setUniformValues(location, [v]);
  void uniform2f(Object? location, double x, double y) =>
      _setUniformValues(location, [x, y]);
  void uniform3f(Object? location, double x, double y, double z) =>
      _setUniformValues(location, [x, y, z]);
  void uniform4f(Object? location, double x, double y, double z, double w) =>
      _setUniformValues(location, [x, y, z, w]);
  void uniform1fv(Object? location, List<num> v) =>
      _setUniformValues(location, v.map((e) => e.toDouble()).toList());
  void uniform2fv(Object? location, List<num> v) =>
      _setUniformValues(location, v.map((e) => e.toDouble()).toList());
  void uniform3fv(Object? location, List<num> v) =>
      _setUniformValues(location, v.map((e) => e.toDouble()).toList());
  void uniform4fv(Object? location, List<num> v) =>
      _setUniformValues(location, v.map((e) => e.toDouble()).toList());
  void uniform1iv(Object? location, List<int> v) =>
      _setUniformValues(location, v.map((e) => e.toDouble()).toList());

  void uniformMatrix2fv(
      Object? location, bool transpose, List<num> value) {
    _setUniformMatrix(location, transpose, value, 2);
  }

  void uniformMatrix3fv(
      Object? location, bool transpose, List<num> value) {
    _setUniformMatrix(location, transpose, value, 3);
  }

  void uniformMatrix4fv(
      Object? location, bool transpose, List<num> value) {
    _setUniformMatrix(location, transpose, value, 4);
  }

  void _setUniformMatrix(
      Object? location, bool transpose, List<num> value, int dim) {
    final vals = value.map((e) => e.toDouble()).toList();
    if (transpose) {
      final out = List<double>.filled(dim * dim, 0);
      for (var c = 0; c < dim; c++) {
        for (var r = 0; r < dim; r++) {
          final src = c * dim + r;
          final dst = r * dim + c;
          if (src < vals.length && dst < out.length) out[dst] = vals[src];
        }
      }
      _setUniformValues(location, out);
      return;
    }
    _setUniformValues(location, vals);
  }

  // ------------------------- buffers --------------------------------------

  int createBuffer() {
    final id = _nextId++;
    _buffers[id] = _SoftwareBuffer(id);
    return id;
  }

  void deleteBuffer(int buffer) => _buffers.remove(buffer);
  bool isBuffer(int buffer) => _buffers.containsKey(buffer);

  void bindBuffer(int target, int? buffer) {
    if (target == arrayBuffer) _arrayBufferId = buffer;
    if (target == elementArrayBuffer) _elementBufferId = buffer;
    if (buffer != null) _buffers[buffer]?.target = target;
  }

  void bufferData(int target, Object? data, int usage) {
    final buf = _buffers[
        target == elementArrayBuffer ? _elementBufferId : _arrayBufferId];
    if (buf == null) return;
    buf.usage = usage;
    if (data == null) {
      buf.data = [];
      buf.rawBytes = null;
      buf.byteLength = 0;
      return;
    }
    if (data is num) {
      final bytes = data.toInt().clamp(0, 64 * 1024 * 1024);
      buf.byteLength = bytes;
      buf.data = List<double>.filled(bytes ~/ 4, 0);
      buf.rawBytes = Uint8List(bytes);
      return;
    }
    if (data is PixelBuffer) {
      buf.byteLength = data.data.length;
      buf.data = data.data.map((e) => e.toDouble()).toList();
      buf.rawBytes = Uint8List.fromList(data.data);
      return;
    }
    if (data is String) {
      try {
        final bytes = base64Decode(data);
        buf.byteLength = bytes.length;
        buf.data = bytes.map((e) => e.toDouble()).toList();
        buf.rawBytes = Uint8List.fromList(bytes);
        return;
      } catch (_) {
        buf.data = [];
        buf.rawBytes = null;
        buf.byteLength = 0;
        return;
      }
    }
    if (data is TypedData) {
      final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      buf.byteLength = bytes.length;
      buf.rawBytes = Uint8List.fromList(bytes);
      if (data is Float32List) {
        buf.data = data.map((e) => e.toDouble()).toList();
      } else if (data is Float64List) {
        buf.data = data.map((e) => e.toDouble()).toList();
      } else if (data is Int32List || data is Uint32List || data is Int16List || data is Uint16List || data is Int8List || data is Uint8List || data is Uint8ClampedList) {
        if (data is Uint8List || data is Uint8ClampedList || data is Int8List) {
          buf.data = bytes.map((e) => e.toDouble()).toList();
        } else if (data is Uint16List || data is Int16List) {
          buf.data = (data as List).map((e) => (e as num).toDouble()).toList();
        } else {
          buf.data = (data as List).map((e) => (e as num).toDouble()).toList();
        }
      } else {
        buf.data = bytes.map((e) => e.toDouble()).toList();
      }
      return;
    }
    if (data is List) {
      final out = <double>[];
      for (final e in data) {
        if (e is num) {
          out.add(e.toDouble());
        } else {
          out.add(double.tryParse('$e') ?? 0.0);
        }
      }
      buf.data = out;
      buf.rawBytes = null;
      buf.byteLength = out.length * 4;
      return;
    }
  }

  dynamic getBufferParameter(int target, int pname) {
    final buf = _buffers[
        target == elementArrayBuffer ? _elementBufferId : _arrayBufferId];
    if (buf == null) return null;
    if (pname == bufferSize) return buf.byteLength;
    if (pname == 0x8765) return buf.usage;
    return null;
  }

  // ------------------------- textures -------------------------------------

  int createTexture() {
    final id = _nextId++;
    _textures[id] = _SoftwareTexture(id);
    return id;
  }

  void deleteTexture(int texture) => _textures.remove(texture);
  bool isTexture(int texture) => _textures.containsKey(texture);

  void activeTexture(int unit) {
    _activeTextureUnit = (unit - texture0).clamp(0, 31);
  }

  void bindTexture(int target, int? texture) {
    if (target == texture2D) {
      _boundTextures[_activeTextureUnit ?? 0] = texture;
    }
  }

  void setTextureImage(int texture, PixelBuffer image) {
    final tex = _textures[texture];
    if (tex != null) tex.image = image;
  }

  Uint8List? _decodeTextureBytes(Object? data) {
    if (data == null) return null;
    if (data is Uint8List) return data;
    if (data is TypedData) {
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    }
    if (data is List) {
      try {
        return Uint8List.fromList(
            data.map((e) => e is num ? e.round().clamp(0, 255) : 0).toList());
      } catch (_) {
        return null;
      }
    }
    if (data is String) {
      try {
        return base64Decode(data);
      } catch (_) {
        return null;
      }
    }
    if (data is Map) {
      final raw = data['data'];
      if (raw is String) {
        if ('${data['encoding'] ?? ''}'.toLowerCase() == 'hex' ||
            raw.length.isOdd) {
          final hex = raw.replaceAll(RegExp(r'\s+'), '');
          final out = <int>[];
          for (var i = 0; i + 1 < hex.length; i += 2) {
            out.add(int.tryParse(hex.substring(i, i + 2), radix: 16) ?? 0);
          }
          return Uint8List.fromList(out);
        }
        try {
          return base64Decode(raw);
        } catch (_) {
          return null;
        }
      }
      return _decodeTextureBytes(raw);
    }
    return null;
  }

  void texImage2D(
    int target,
    int level,
    int internalFormat,
    int widthArg,
    int heightArg,
    int border,
    int format,
    int type,
    Object? data,
  ) {
    final texId = _boundTextures[_activeTextureUnit ?? 0];
    final tex = texId != null ? _textures[texId] : null;
    if (tex == null) return;
    if (level < 0) return;
    if (data is PixelBuffer) {
      if (level == 0) {
        tex.image = data;
        tex.levelCount = 1;
      }
      return;
    }
    if (data is Map) {
      final w = (data['width'] as num?)?.toInt() ?? widthArg;
      final h = (data['height'] as num?)?.toInt() ?? heightArg;
      final bytes = _decodeTextureBytes(data);
      if (w > 0 && h > 0) {
        if (bytes != null && bytes.length >= w * h * 4) {
          if (level == 0) {
            tex.image = PixelBuffer.fromRgba(w, h, bytes);
            tex.levelCount = 1;
          }
        } else if (data['data'] == null && level == 0) {
          tex.image = PixelBuffer(w, h);
          tex.levelCount = 1;
        }
      }
      return;
    }
    if (data == null) {
      if (level == 0 && widthArg > 0 && heightArg > 0) {
        tex.image = PixelBuffer(widthArg, heightArg);
        tex.levelCount = 1;
      }
      return;
    }
    if (widthArg <= 0 || heightArg <= 0) return;
    final bytes = _decodeTextureBytes(data);
    if (bytes == null) return;
    if (bytes.length >= widthArg * heightArg * 4) {
      if (level == 0) {
        tex.image = PixelBuffer.fromRgba(widthArg, heightArg, bytes);
        tex.levelCount = 1;
      }
    } else {
      _logOnce('texImage2D data too short for ${widthArg}x$heightArg');
    }
  }

  void texSubImage2D(
    int target,
    int level,
    int xoffset,
    int yoffset,
    int widthArg,
    int heightArg,
    int format,
    int type,
    Object? data,
  ) {
    final texId = _boundTextures[_activeTextureUnit ?? 0];
    final tex = texId != null ? _textures[texId] : null;
    if (tex == null || level != 0) return;
    if (widthArg <= 0 || heightArg <= 0 || xoffset < 0 || yoffset < 0) return;
    var img = tex.image;
    if (img == null) {
      texImage2D(
          target, level, rgba, xoffset + widthArg, yoffset + heightArg, 0,
          format, type, null);
      img = tex.image;
    }
    if (img == null) return;
    if (data is PixelBuffer) {
      final sw = math.min(widthArg, math.min(img.width - xoffset, data.width));
      final sh = math.min(heightArg, math.min(img.height - yoffset, data.height));
      for (var row = 0; row < sh; row++) {
        for (var col = 0; col < sw; col++) {
          final c = data.getPixel(col, row);
          img.setPixel(xoffset + col, yoffset + row, c);
        }
      }
      return;
    }
    Uint8List? bytes;
    if (data is Map) {
      final w = (data['width'] as num?)?.toInt() ?? widthArg;
      final h = (data['height'] as num?)?.toInt() ?? heightArg;
      if (w != widthArg || h != heightArg) {
        // Decode nested image data when dimensions are provided in the map.
        bytes = _decodeTextureBytes(data);
      } else {
        bytes = _decodeTextureBytes(data);
      }
    } else {
      bytes = _decodeTextureBytes(data);
    }
    if (bytes == null || bytes.length < widthArg * heightArg * 4) {
      _logOnce('texSubImage2D data too short for ${widthArg}x$heightArg');
      return;
    }
    img.writePixels(xoffset, yoffset, widthArg, heightArg, bytes);
  }

  void texParameteri(int target, int pname, int param) {
    final texId = _boundTextures[_activeTextureUnit ?? 0];
    final tex = texId != null ? _textures[texId] : null;
    if (tex == null) return;
    if (pname == 0x2800) {
      tex.magFilter = param;
      tex.magFilterSet = true;
    } else if (pname == 0x2801) {
      tex.minFilter = param;
      tex.minFilterSet = true;
      if (param == nearestMipmapNearest ||
          param == linearMipmapNearest ||
          param == nearestMipmapLinear ||
          param == linearMipmapLinear) {
        _logOnce(
            'texParameteri: mipmap min filter requested; software sampler uses base level 0 (mipmaps omitted)');
      }
    } else if (pname == 0x2802) {
      tex.wrapS = param;
    } else if (pname == 0x2803) {
      tex.wrapT = param;
    }
  }

  void texParameterf(int target, int pname, double param) =>
      texParameteri(target, pname, param.round());

  void generateMipmap(int target) {
    _logOnce(
        'generateMipmap: mip levels are omitted in the software WebGL renderer; sampling uses base level 0');
  }

  void pixelStorei(int pname, int param) {}

  // ------------------------- framebuffer / renderbuffer -------------------

  int createFramebuffer() {
    final id = _nextId++;
    _framebuffers[id] = _SoftwareFramebuffer(id);
    return id;
  }

  void deleteFramebuffer(int? framebuffer) {
    if (framebuffer == null) return;
    _framebuffers.remove(framebuffer);
    if (_boundFramebufferId == framebuffer) _boundFramebufferId = null;
  }

  bool isFramebuffer(int framebuffer) => _framebuffers.containsKey(framebuffer);
  int get boundFramebuffer => _boundFramebufferId ?? 0;

  void bindFramebuffer(int target, int? framebufferId) {
    if (target != framebuffer) return;
    if (framebufferId == null || framebufferId == 0) {
      _boundFramebufferId = null;
      return;
    }
    if (_framebuffers.containsKey(framebufferId)) {
      _boundFramebufferId = framebufferId;
    }
  }

  void framebufferTexture2D(
      int target, int attachment, int textarget, int? texture, int level) {
    final fb = _boundFramebuffer;
    if (fb == null) return;
    if (attachment == colorAttachment0) {
      fb.colorTextureId = texture;
      fb.colorRenderbufferId = null;
      if (texture != null) {
        final tex = _textures[texture];
        if (tex != null && tex.image == null) {
          tex.image = PixelBuffer(width, height);
        }
      }
    } else if (attachment == depthAttachment) {
      fb.depthTextureId = texture;
      fb.depthRenderbufferId = null;
    } else {
      _logOnce('framebufferTexture2D: unsupported attachment 0x${attachment.toRadixString(16)}');
    }
  }

  int createRenderbuffer() {
    final id = _nextId++;
    _renderbuffers[id] = _SoftwareRenderbuffer(id);
    return id;
  }

  void deleteRenderbuffer(int? renderbuffer) {
    if (renderbuffer == null) return;
    _renderbuffers.remove(renderbuffer);
    if (_boundRenderbufferId == renderbuffer) _boundRenderbufferId = null;
  }

  bool isRenderbuffer(int renderbuffer) =>
      _renderbuffers.containsKey(renderbuffer);

  void bindRenderbuffer(int target, int? renderbufferId) {
    if (target != renderbuffer) return;
    _boundRenderbufferId = renderbufferId;
  }

  void renderbufferStorage(
      int target, int internalformat, int widthArg, int heightArg) {
    final rb = _renderbuffers[_boundRenderbufferId];
    if (rb == null) return;
    if (widthArg <= 0 || heightArg <= 0) return;
    final w = widthArg.clamp(1, maxFramebufferDimension);
    final h = heightArg.clamp(1, maxFramebufferDimension);
    rb.width = w;
    rb.height = h;
    rb.color = null;
    rb.depth = null;
  }

  void framebufferRenderbuffer(
      int target, int attachment, int renderbuffertarget, int? renderbuffer) {
    final fb = _boundFramebuffer;
    if (fb == null) return;
    if (attachment == colorAttachment0) {
      fb.colorRenderbufferId = renderbuffer;
      fb.colorTextureId = null;
      if (renderbuffer != null) _ensureRenderbufferColor(renderbuffer);
    } else if (attachment == depthAttachment) {
      fb.depthRenderbufferId = renderbuffer;
      fb.depthTextureId = null;
      if (renderbuffer != null) _ensureRenderbufferDepth(renderbuffer);
    } else {
      _logOnce('framebufferRenderbuffer: unsupported attachment 0x${attachment.toRadixString(16)}');
    }
  }

  void _ensureRenderbufferColor(int? renderbuffer) {
    if (renderbuffer == null) return;
    final rb = _renderbuffers[renderbuffer];
    if (rb == null) return;
    if (rb.width <= 0 || rb.height <= 0) {
      rb.width = width;
      rb.height = height;
    }
    rb.color ??= PixelBuffer(rb.width, rb.height);
  }

  void _ensureRenderbufferDepth(int? renderbuffer) {
    if (renderbuffer == null) return;
    final rb = _renderbuffers[renderbuffer];
    if (rb == null) return;
    if (rb.width <= 0 || rb.height <= 0) {
      rb.width = width;
      rb.height = height;
    }
    rb.depth ??= Float32List(rb.width * rb.height)
      ..fillRange(0, rb.width * rb.height, 1.0);
  }

  int checkFramebufferStatus(int target) {
    final fb = _boundFramebuffer;
    if (fb == null) return framebufferComplete;
    final color = _fboColorBuffer(fb);
    final depthRb =
        fb.depthRenderbufferId != null ? _renderbuffers[fb.depthRenderbufferId] : null;
    final hasDepth = fb.depthRenderbufferId != null ||
        fb.depthTextureId != null ||
        depthRb != null;
    if (color == null && !hasDepth) return framebufferIncompleteAttachment;
    if (color != null &&
        (color.width <= 0 ||
            color.height <= 0 ||
            color.width > maxFramebufferDimension ||
            color.height > maxFramebufferDimension)) {
      return framebufferIncompleteAttachment;
    }
    return framebufferComplete;
  }

  // ------------------------- vertex attributes ----------------------------

  void enableVertexAttribArray(int index) => _enabledAttribs.add(index);
  void disableVertexAttribArray(int index) => _enabledAttribs.remove(index);

  void vertexAttribPointer(
    int index,
    int size,
    int type,
    bool normalized,
    int stride,
    int offset,
  ) {
    _attribPointers[index] = _AttribPointer(
      size: size <= 0 ? 4 : size,
      type: type,
      normalized: normalized,
      stride: stride,
      offset: offset,
      bufferId: _arrayBufferId ?? 0,
    );
  }

  void vertexAttrib1f(int index, double x) => _genericAttribs[index] = [x, 0, 0, 1];
  void vertexAttrib2f(int index, double x, double y) =>
      _genericAttribs[index] = [x, y, 0, 1];
  void vertexAttrib3f(int index, double x, double y, double z) =>
      _genericAttribs[index] = [x, y, z, 1];
  void vertexAttrib4f(int index, double x, double y, double z, double w) =>
      _genericAttribs[index] = [x, y, z, w];

  void vertexAttrib4fv(int index, List<num> values) {
    final out = [0.0, 0.0, 0.0, 1.0];
    for (var i = 0; i < 4 && i < values.length; i++) {
      out[i] = values[i].toDouble();
    }
    _genericAttribs[index] = out;
  }

  int _bytesPerType(int type) {
    switch (type) {
      case byte:
      case unsignedByte:
        return 1;
      case shortType:
      case unsignedShort:
        return 2;
      case intType:
      case unsignedInt:
      case floatType:
        return 4;
      default:
        return 4;
    }
  }

  List<double> _readAttributeForVertex(
      int location, String glslType, int vertexIndex) {
    final count = glslVectorSize(glslType);
    final ptr = _attribPointers[location];
    List<double> source;
    if (ptr != null && ptr.bufferId != 0 && _buffers.containsKey(ptr.bufferId)) {
      final buf = _buffers[ptr.bufferId]!;
      final size = ptr.size;
      final bpv = _bytesPerType(ptr.type);
      final strideValues = ptr.stride > 0 ? ptr.stride / bpv : (size * bpv) / bpv;
      final offsetValues = ptr.offset / bpv;
      final start = offsetValues + vertexIndex * strideValues;
      source = [0, 0, 0, 1];
      for (var i = 0; i < size && i < 4; i++) {
        final idx = (start + i).floor();
        double v = (idx >= 0 && idx < buf.data.length) ? buf.data[idx] : 0.0;
        if (ptr.normalized) {
          if (ptr.type == unsignedByte) {
            v = v / 255.0;
          } else if (ptr.type == byte) {
            v = (v > 127 ? v - 256 : v) / 127.0;
          } else if (ptr.type == unsignedShort) {
            v = v / 65535.0;
          } else if (ptr.type == shortType) {
            v = v / 32767.0;
          }
        }
        source[i] = v;
      }
    } else {
      source = _genericAttribs[location] ?? const [0.0, 0.0, 0.0, 1.0];
    }
    final out = List<double>.filled(count, 0.0);
    for (var i = 0; i < count; i++) {
      out[i] = i < source.length ? source[i] : (i == 3 ? 1.0 : 0.0);
    }
    return out;
  }

  // ------------------------- state ----------------------------------------

  void enable(int cap) => _enabledCaps.add(cap);
  void disable(int cap) => _enabledCaps.remove(cap);
  bool isEnabled(int cap) => _enabledCaps.contains(cap);

  void clearColor(double r, double g, double b, double a) {
    _clearColor = Rgba(
      r.clamp(0.0, 1.0).toDouble(),
      g.clamp(0.0, 1.0).toDouble(),
      b.clamp(0.0, 1.0).toDouble(),
      a.clamp(0.0, 1.0).toDouble(),
    );
  }

  void setClearColor(List<dynamic> values) {
    _clearColor = Rgba.fromList(values);
  }

  void clearDepth(double d) => _clearDepth = d.clamp(0.0, 1.0).toDouble();
  void clearStencil(int s) => clearStencilValue = s;
  void depthMask(bool flag) => _depthMask = flag;
  void depthFunc(int func) => depthFuncMode = func;
  void colorMask(bool r, bool g, bool b, bool a) {
    _colorMask[0] = r;
    _colorMask[1] = g;
    _colorMask[2] = b;
    _colorMask[3] = a;
  }

  void viewport(int x, int y, int w, int h) => _viewport = [x, y, w, h];
  void scissor(int x, int y, int w, int h) => _scissor = [x, y, w, h];

  void blendFunc(int src, int dst) {
    blendSrcRgb = src;
    blendDstRgb = dst;
    blendSrcAlpha = src;
    blendDstAlpha = dst;
  }

  void blendFuncSeparate(int srcRgb, int dstRgb, int srcA, int dstA) {
    blendSrcRgb = srcRgb;
    blendDstRgb = dstRgb;
    blendSrcAlpha = srcA;
    blendDstAlpha = dstA;
  }

  void blendEquation(int mode) {
    blendEquationRgb = mode;
    blendEquationAlpha = mode;
  }

  void blendEquationSeparate(int rgb, int alpha) {
    blendEquationRgb = rgb;
    blendEquationAlpha = alpha;
  }

  void cullFace(int mode) => cullFaceMode = mode;
  void frontFace(int mode) => frontFaceMode = mode;
  void lineWidth(double w) => lineWidthValue = w;
  void finish() {}
  void flush() {}
  int getError() => 0;

  void clear(int mask) {
    final colorTarget = _colorTarget;
    final tw = colorTarget.width;
    final x0 = _clipX0();
    final y0 = _clipY0();
    final x1 = _clipX1();
    final y1 = _clipY1();
    if ((mask & colorBufferBit) != 0) {
      final r = _clearColor.red8, g = _clearColor.green8,
          b = _clearColor.blue8, a = _clearColor.alpha8;
      for (var y = y0; y < y1; y++) {
        for (var x = x0; x < x1; x++) {
          final i = (y * tw + x) * 4;
          if (_colorMask[0]) colorTarget.data[i] = r;
          if (_colorMask[1]) colorTarget.data[i + 1] = g;
          if (_colorMask[2]) colorTarget.data[i + 2] = b;
          if (_colorMask[3]) colorTarget.data[i + 3] = a;
        }
      }
    }
    final depthTarget = _depthTarget;
    if ((mask & depthBufferBit) != 0) {
      for (var y = y0; y < y1; y++) {
        for (var x = x0; x < x1; x++) {
          final idx = y * tw + x;
          if (idx >= 0 && idx < depthTarget.length) {
            depthTarget[idx] = _clearDepth;
          }
        }
      }
    }
    final stencilTarget = _stencilTarget;
    if ((mask & stencilBufferBit) != 0) {
      for (var y = y0; y < y1; y++) {
        for (var x = x0; x < x1; x++) {
          final idx = y * tw + x;
          if (idx >= 0 && idx < stencilTarget.length) {
            stencilTarget[idx] = clearStencilValue & 0xff;
          }
        }
      }
    }
  }

  int _clipX0() {
    var x = 0;
    if (_isEnabled(scissorTest)) x = math.max(x, _scissor[0]);
    return x.clamp(0, _targetWidth);
  }

  int _clipY0() {
    var y = 0;
    if (_isEnabled(scissorTest)) y = math.max(y, _scissor[1]);
    return y.clamp(0, _targetHeight);
  }

  int _clipX1() {
    var x = _targetWidth;
    if (_isEnabled(scissorTest)) x = math.min(x, _scissor[0] + _scissor[2]);
    return x.clamp(0, _targetWidth);
  }

  int _clipY1() {
    var y = _targetHeight;
    if (_isEnabled(scissorTest)) y = math.min(y, _scissor[1] + _scissor[3]);
    return y.clamp(0, _targetHeight);
  }

  // ------------------------- drawing --------------------------------------

  void drawArrays(int mode, int first, int count) {
    if (first < 0 || count <= 0) return;
    if (count > maxDrawVertices) {
      _logOnce('drawArrays count $count exceeds cap $maxDrawVertices; clamped');
      count = maxDrawVertices;
    }
    final indices = <int>[];
    for (var i = 0; i < count; i++) {
      indices.add(first + i);
    }
    _drawIndexed(mode, indices);
  }

  int? _readElementIndex(_SoftwareBuffer buf, int offsetBytes, int type,
      int indexIndex, int count) {
    final raw = buf.rawBytes;
    if (raw != null) {
      final pos = offsetBytes + indexIndex * _bytesPerType(type);
      if (type == unsignedByte) {
        if (pos >= raw.length) return null;
        return raw[pos];
      }
      if (pos < 0 || pos + _bytesPerType(type) > raw.length) return null;
      final data = ByteData.sublistView(raw);
      if (type == unsignedShort) return data.getUint16(pos, Endian.little);
      if (type == unsignedInt) return data.getUint32(pos, Endian.little);
      return null;
    }
    final bpv = _bytesPerType(type);
    final base = bpv == 0 ? 0 : offsetBytes ~/ bpv;
    final idx = base + indexIndex;
    if (idx < 0 || idx >= buf.data.length) return null;
    return buf.data[idx].round();
  }

  void drawElements(int mode, int count, int type, int offset) {
    final buf = _buffers[_elementBufferId];
    if (buf == null) {
      _logOnce('drawElements without bound element buffer');
      return;
    }
    if (type != unsignedByte && type != unsignedShort && type != unsignedInt) {
      _logOnce(
          'drawElements: unsupported index type 0x${type.toRadixString(16)}');
      return;
    }
    if (count <= 0 || offset < 0) return;
    if (count > maxDrawVertices) {
      _logOnce('drawElements count $count exceeds cap $maxDrawVertices; clamped');
      count = maxDrawVertices;
    }
    final indices = <int>[];
    for (var i = 0; i < count; i++) {
      final idx = _readElementIndex(buf, offset, type, i, count);
      if (idx == null) break;
      indices.add(idx);
    }
    _drawIndexed(mode, indices);
  }

  Map<int, PixelBuffer> _boundTextureImages() {
    final out = <int, PixelBuffer>{};
    for (final e in _boundTextures.entries) {
      final texId = e.value;
      if (texId == null) continue;
      final img = _textures[texId]?.image;
      if (img != null) out[e.key] = img;
    }
    return out;
  }

  Map<int, GlslTextureParams> _boundTextureParams() {
    final out = <int, GlslTextureParams>{};
    for (final e in _boundTextures.entries) {
      final texId = e.value;
      if (texId == null) continue;
      final tex = _textures[texId];
      if (tex != null) out[e.key] = tex.toParams();
    }
    return out;
  }

  void _drawIndexed(int mode, List<int> indices) {
    if (indices.isEmpty) return;
    final prog = currentProgramId != null ? _programs[currentProgramId] : null;
    if (prog != null && prog.linked && prog.glsl != null) {
      _drawWithProgram(prog, mode, indices);
      return;
    }
    if (prog != null) {
      _logOnce('draw skipped: program is not linked ${prog.error ?? ''}');
      return;
    }
    _logOnce('draw skipped: no active program');
  }

  void _drawWithProgram(_SoftwareProgram prog, int mode, List<int> indices) {
    final glsl = prog.glsl!;
    final vertices = <_ClipVertex?>[];
    final includeVaryings = Set<String>.of(glsl.varyingTypes.keys);
    for (final idx in indices) {
      final attrs = <String, GlslValue>{};
      for (final e in glsl.attributeTypes.entries) {
        final loc = glsl.getAttributeLocation(e.key);
        final vals = _readAttributeForVertex(loc, e.value, idx);
        attrs[e.key] = GlslValue(e.value, vals);
      }
      final result = glsl.executeVertex(
        attributes: attrs,
        uniforms: prog.uniformValues,
        onLog: _logOnce,
      );
      if (result == null) {
        vertices.add(null);
        continue;
      }
      final clip = result.clipPosition;
      if (clip.length < 4 || clip.any((v) => !v.isFinite)) {
        vertices.add(null);
        continue;
      }
      final varyings = <String, List<double>>{};
      for (final name in includeVaryings) {
        final val = result.varyings[name];
        if (val != null) {
          varyings[name] =
              List<double>.of(val.v.length == 0
                  ? List<double>.filled(
                      glslComponentSize(glsl.varyingTypes[name]!), 0)
                  : val.v);
        } else {
          varyings[name] =
              List<double>.filled(glslComponentSize(glsl.varyingTypes[name]!), 0);
        }
      }
      vertices.add(_ClipVertex(List<double>.of(clip), varyings));
    }
    final textures = _boundTextureImages();
    final textureParams = _boundTextureParams();
    final varyingTypes = glsl.varyingTypes;
    List<double>? fragment(
        double px, double py, double depth, double fragW,
        Map<String, List<double>> interp) {
      final varyingVals = <String, GlslValue>{};
      for (final e in interp.entries) {
        varyingVals[e.key] = GlslValue(
            glslConstructType(varyingTypes[e.key] ?? 'vec4', e.value.length),
            e.value);
      }
      final frag = glsl.executeFragment(
        varyings: varyingVals,
        fragCoord: GlslValue.vec4(px, py, depth, fragW),
        uniforms: prog.uniformValues,
        textures: textures,
        textureParams: textureParams,
        onLog: _logOnce,
      );
      if (frag == null) return null;
      return [frag.v[0], frag.v[1], frag.v[2], frag.v[3]];
    }

    _assembleProgramPrimitives(mode, vertices, fragment);
  }

  double _clipPlaneDistance(List<double> c, int plane) {
    final x = c[0], y = c[1], z = c[2], w = c[3];
    switch (plane) {
      case 0:
        return z + w; // near
      case 1:
        return w - z; // far
      case 2:
        return x + w; // left
      case 3:
        return w - x; // right
      case 4:
        return y + w; // bottom
      case 5:
        return w - y; // top
      default:
        return 1.0;
    }
  }

  _ClipVertex _lerpClip(_ClipVertex a, _ClipVertex b, double t) {
    List<double> lerpList(List<double> x, List<double> y, int n) {
      final out = List<double>.filled(n, 0.0);
      for (var i = 0; i < n; i++) {
        final xv = i < x.length ? x[i] : 0.0;
        final yv = i < y.length ? y[i] : 0.0;
        out[i] = xv + (yv - xv) * t;
      }
      return out;
    }

    final clip = lerpList(a.clip, b.clip, 4);
    final varyings = <String, List<double>>{};
    final names = <String>{...a.varyings.keys, ...b.varyings.keys};
    for (final name in names) {
      final av = a.varyings[name] ?? const <double>[];
      final bv = b.varyings[name] ?? const <double>[];
      final n = math.max(av.length, bv.length);
      varyings[name] = lerpList(av, bv, n);
    }
    return _ClipVertex(clip, varyings);
  }

  List<_ClipVertex> _clipPolygon(List<_ClipVertex> poly) {
    var current = poly;
    for (var plane = 0; plane < 6; plane++) {
      if (current.isEmpty) break;
      final out = <_ClipVertex>[];
      var prev = current.last;
      var prevDist = _clipPlaneDistance(prev.clip, plane);
      var prevInside = prevDist >= 0;
      for (final cur in current) {
        final curDist = _clipPlaneDistance(cur.clip, plane);
        final curInside = curDist >= 0;
        if (curInside != prevInside) {
          final denom = prevDist - curDist;
          final t = denom.abs() < 1e-12 ? 0.0 : prevDist / denom;
          out.add(_lerpClip(prev, cur, t.clamp(0.0, 1.0).toDouble()));
        }
        if (curInside) out.add(cur);
        prev = cur;
        prevDist = curDist;
        prevInside = curInside;
      }
      current = out;
    }
    return current;
  }

  _VertexOut? _projectVertex(_ClipVertex v) {
    final clip = v.clip;
    final w = clip[3];
    if (!w.isFinite || w <= 1e-9) return null;
    final ndcX = clip[0] / w;
    final ndcY = clip[1] / w;
    final ndcZ = clip[2] / w;
    if (!ndcX.isFinite || !ndcY.isFinite || !ndcZ.isFinite) return null;
    final vx = _viewport[0] + (ndcX * 0.5 + 0.5) * _viewport[2];
    final vy = _viewport[1] + (1.0 - (ndcY * 0.5 + 0.5)) * _viewport[3];
    final wz = ndcZ * 0.5 + 0.5;
    return _VertexOut(vx, vy, wz, 1.0 / w, v.varyings);
  }

  (_ClipVertex, _ClipVertex)? _clipSegment(_ClipVertex a, _ClipVertex b) {
    var t0 = 0.0, t1 = 1.0;
    for (var plane = 0; plane < 6; plane++) {
      final da = _clipPlaneDistance(a.clip, plane);
      final db = _clipPlaneDistance(b.clip, plane);
      if (da < 0 && db < 0) return null;
      if (da < 0) {
        final t = da / (da - db);
        if (t > t0) t0 = t;
      } else if (db < 0) {
        final t = da / (da - db);
        if (t < t1) t1 = t;
      }
    }
    if (t0 > t1) return null;
    final start = t0 <= 1e-9 ? a : _lerpClip(a, b, t0);
    final end = t1 >= 1 - 1e-9 ? b : _lerpClip(a, b, t1);
    return (start, end);
  }

  void _rasterizeClippedTriangle(
    _ClipVertex a,
    _ClipVertex b,
    _ClipVertex c,
    _FragmentFunc fragment,
  ) {
    final poly = _clipPolygon([a, b, c]);
    if (poly.length < 3) return;
    final projected = <_VertexOut>[];
    for (final v in poly) {
      final p = _projectVertex(v);
      if (p == null) return;
      projected.add(p);
    }
    for (var i = 1; i + 1 < projected.length; i++) {
      _rasterizeTriangle(projected[0], projected[i], projected[i + 1], fragment);
    }
  }

  void _assembleProgramPrimitives(
    int mode,
    List<_ClipVertex?> verts,
    _FragmentFunc fragment,
  ) {
    switch (mode) {
      case triangles:
        for (var i = 0; i + 2 < verts.length; i += 3) {
          final a = verts[i], b = verts[i + 1], c = verts[i + 2];
          if (a != null && b != null && c != null) {
            _rasterizeClippedTriangle(a, b, c, fragment);
          }
        }
        break;
      case triangleStrip:
        for (var i = 0; i + 2 < verts.length; i++) {
          final a = verts[i], b = verts[i + 1], c = verts[i + 2];
          if (a == null || b == null || c == null) continue;
          if (i.isEven) {
            _rasterizeClippedTriangle(a, b, c, fragment);
          } else {
            _rasterizeClippedTriangle(b, a, c, fragment);
          }
        }
        break;
      case triangleFan:
        if (verts.length < 3) break;
        final a = verts[0];
        for (var i = 1; i + 1 < verts.length; i++) {
          final b = verts[i], c = verts[i + 1];
          if (a != null && b != null && c != null) {
            _rasterizeClippedTriangle(a, b, c, fragment);
          }
        }
        break;
      case lines:
        for (var i = 0; i + 1 < verts.length; i += 2) {
          final a = verts[i], b = verts[i + 1];
          if (a == null || b == null) continue;
          _rasterizeClippedLine(a, b, fragment);
        }
        break;
      case lineStrip:
        for (var i = 0; i + 1 < verts.length; i++) {
          final a = verts[i], b = verts[i + 1];
          if (a == null || b == null) continue;
          _rasterizeClippedLine(a, b, fragment);
        }
        break;
      case lineLoop:
        for (var i = 0; i < verts.length; i++) {
          final a = verts[i], b = verts[(i + 1) % verts.length];
          if (a == null || b == null) continue;
          _rasterizeClippedLine(a, b, fragment);
        }
        break;
      case points:
        for (final v in verts) {
          if (v == null) continue;
          final p = _projectVertex(v);
          if (p == null) continue;
          final x = p.x.floor();
          final y = p.y.floor();
          if (!_inClipRect(x, y)) continue;
          _writeFragmentPixel(x, y, p.z, p.invW, fragment, p.varyings);
        }
        break;
      default:
        _logOnce('unsupported WebGL draw mode 0x${mode.toRadixString(16)}');
    }
  }

  void _rasterizeClippedLine(
    _ClipVertex a,
    _ClipVertex b,
    _FragmentFunc fragment,
  ) {
    final clipped = _clipSegment(a, b);
    if (clipped == null) return;
    final pa = _projectVertex(clipped.$1);
    final pb = _projectVertex(clipped.$2);
    if (pa == null || pb == null) return;
    _rasterizeLine(pa, pb, fragment);
  }

  void _assemblePrimitives(
    int mode,
    List<_VertexOut?> verts,
    _FragmentFunc fragment,
  ) {
    switch (mode) {
      case triangles:
        for (var i = 0; i + 2 < verts.length; i += 3) {
          final a = verts[i], b = verts[i + 1], c = verts[i + 2];
          if (a != null && b != null && c != null) {
            _rasterizeTriangle(a, b, c, fragment);
          }
        }
        break;
      case triangleStrip:
        for (var i = 0; i + 2 < verts.length; i++) {
          final a = verts[i], b = verts[i + 1], c = verts[i + 2];
          if (a == null || b == null || c == null) continue;
          if (i.isEven) {
            _rasterizeTriangle(a, b, c, fragment);
          } else {
            _rasterizeTriangle(b, a, c, fragment);
          }
        }
        break;
      case triangleFan:
        if (verts.length < 3) break;
        final a = verts[0];
        for (var i = 1; i + 1 < verts.length; i++) {
          final b = verts[i], c = verts[i + 1];
          if (a != null && b != null && c != null) {
            _rasterizeTriangle(a, b, c, fragment);
          }
        }
        break;
      case lines:
        for (var i = 0; i + 1 < verts.length; i += 2) {
          final a = verts[i], b = verts[i + 1];
          if (a != null && b != null) _rasterizeLine(a, b, fragment);
        }
        break;
      case lineStrip:
        for (var i = 0; i + 1 < verts.length; i++) {
          final a = verts[i], b = verts[i + 1];
          if (a != null && b != null) _rasterizeLine(a, b, fragment);
        }
        break;
      case lineLoop:
        for (var i = 0; i < verts.length; i++) {
          final a = verts[i], b = verts[(i + 1) % verts.length];
          if (a != null && b != null) _rasterizeLine(a, b, fragment);
        }
        break;
      case points:
        for (final v in verts) {
          if (v == null) continue;
          final x = v.x.floor();
          final y = v.y.floor();
          if (!_inClipRect(x, y)) continue;
          _writeFragmentPixel(x, y, v.z, v.invW, fragment, v.varyings);
        }
        break;
      default:
        _logOnce('unsupported WebGL draw mode 0x${mode.toRadixString(16)}');
    }
  }

  bool _depthCompare(int func, double src, double dst) {
    const eps = 1e-7;
    switch (func) {
      case never:
        return false;
      case less:
        return src < dst - eps;
      case equal:
        return (src - dst).abs() <= eps;
      case lequal:
        return src <= dst + eps;
      case greater:
        return src > dst + eps;
      case notequal:
        return (src - dst).abs() > eps;
      case gequal:
        return src >= dst - eps;
      case always:
      default:
        return true;
    }
  }

  void _rasterizeTriangle(
    _VertexOut v0,
    _VertexOut v1,
    _VertexOut v2,
    _FragmentFunc fragment,
  ) {
    if (!v0.x.isFinite || !v0.y.isFinite ||
        !v1.x.isFinite || !v1.y.isFinite ||
        !v2.x.isFinite || !v2.y.isFinite) {
      return;
    }
    final area = _edge(v0.x, v0.y, v1.x, v1.y, v2.x, v2.y);
    if (!area.isFinite || area.abs() < 1e-9) return;
    if (_isEnabled(cullFaceCap)) {
      // In screen space (y down), CCW in NDC has negative signed area.
      final screenArea =
          (v1.x - v0.x) * (v2.y - v0.y) - (v1.y - v0.y) * (v2.x - v0.x);
      final frontIsCcw = frontFaceMode == ccw;
      final isFront = frontIsCcw ? screenArea < 0 : screenArea > 0;
      bool cull;
      if (cullFaceMode == front) {
        cull = isFront;
      } else if (cullFaceMode == back) {
        cull = !isFront;
      } else if (cullFaceMode == frontAndBack) {
        cull = true;
      } else {
        cull = false;
      }
      if (cull) return;
    }
    final minX = math.min(v0.x, math.min(v1.x, v2.x));
    final maxX = math.max(v0.x, math.max(v1.x, v2.x));
    final minY = math.min(v0.y, math.min(v1.y, v2.y));
    final maxY = math.max(v0.y, math.max(v1.y, v2.y));
    var x0 = math.max(_clipX0(), minX.floor());
    var y0 = math.max(_clipY0(), minY.floor());
    var x1 = math.min(_clipX1(), maxX.ceil());
    var y1 = math.min(_clipY1(), maxY.ceil());
    if (x1 <= x0 || y1 <= y0) return;
    final invArea = 1.0 / area;
    for (var y = y0; y < y1; y++) {
      final py = y + 0.5;
      for (var x = x0; x < x1; x++) {
        final px = x + 0.5;
        final l0 = _edge(v1.x, v1.y, v2.x, v2.y, px, py) * invArea;
        final l1 = _edge(v2.x, v2.y, v0.x, v0.y, px, py) * invArea;
        final l2 = _edge(v0.x, v0.y, v1.x, v1.y, px, py) * invArea;
        if (l0 < -1e-6 || l1 < -1e-6 || l2 < -1e-6) continue;
        final depth = l0 * v0.z + l1 * v1.z + l2 * v2.z;
        final w0 = l0 * v0.invW;
        final w1 = l1 * v1.invW;
        final w2 = l2 * v2.invW;
        var denom = w0 + w1 + w2;
        if (denom.abs() < 1e-12) denom = 1;
        final interp = <String, List<double>>{};
        final names = <String>{
          ...v0.varyings.keys,
          ...v1.varyings.keys,
          ...v2.varyings.keys,
        };
        for (final name in names) {
          final a = v0.varyings[name] ?? const <double>[];
          final b = v1.varyings[name] ?? const <double>[];
          final c = v2.varyings[name] ?? const <double>[];
          final n = math.max(a.length, math.max(b.length, c.length));
          final vals = List<double>.filled(n, 0);
          for (var i = 0; i < n; i++) {
            final av = i < a.length ? a[i] : 0.0;
            final bv = i < b.length ? b[i] : 0.0;
            final cv = i < c.length ? c[i] : 0.0;
            vals[i] = (w0 * av + w1 * bv + w2 * cv) / denom;
          }
          interp[name] = vals;
        }
        _writeFragmentPixelAt(x, y, depth, denom, fragment, interp);
      }
    }
  }

  void _writeFragmentPixel(
    int x,
    int y,
    double depth,
    double fragW,
    _FragmentFunc fragment,
    Map<String, List<double>> varyings,
  ) {
    if (!_inClipRect(x, y)) return;
    _writeFragmentPixelAt(x, y, depth, fragW, fragment, varyings);
  }

  void _writeFragmentPixelAt(
    int x,
    int y,
    double depth,
    double fragW,
    _FragmentFunc fragment,
    Map<String, List<double>> varyings,
  ) {
    final colorTarget = _colorTarget;
    final tw = colorTarget.width;
    final th = colorTarget.height;
    if (x < 0 || y < 0 || x >= tw || y >= th) return;
    final idx = y * tw + x;
    final useDepth = _isEnabled(depthTest);
    final depthTarget = _depthTarget;
    if (useDepth && idx < depthTarget.length) {
      final dst = depthTarget[idx];
      if (!_depthCompare(depthFuncMode, depth, dst)) return;
    }
    final color = fragment(x + 0.5, y + 0.5, depth, fragW, varyings);
    if (color == null) return;
    if (useDepth && _depthMask && idx < depthTarget.length) {
      depthTarget[idx] = depth;
    }
    _writeColor(x, y, color[0], color[1], color[2], color.length > 3 ? color[3] : 1.0,
        colorTarget);
  }

  double _edge(double ax, double ay, double bx, double by, double px, double py) =>
      (bx - ax) * (py - ay) - (by - ay) * (px - ax);

  bool _inClipRect(int x, int y) {
    if (x < _clipX0() || x >= _clipX1() || y < _clipY0() || y >= _clipY1()) {
      return false;
    }
    if (x < 0 || y < 0 || x >= _targetWidth || y >= _targetHeight) return false;
    return true;
  }

  void _rasterizeLine(
    _VertexOut a,
    _VertexOut b,
    _FragmentFunc fragment,
  ) {
    final dx = b.x - a.x;
    final dy = b.y - a.y;
    final steps = math.max(1, math.max(dx.abs(), dy.abs()).ceil() * 2);
    int? lastX;
    int? lastY;
    for (var i = 0; i <= steps; i++) {
      final t = i / steps;
      final x = (a.x + dx * t).floor();
      final y = (a.y + dy * t).floor();
      if (x == lastX && y == lastY) continue;
      lastX = x;
      lastY = y;
      if (!_inClipRect(x, y)) continue;
      final depth = a.z + (b.z - a.z) * t;
      final fragW = a.invW + (b.invW - a.invW) * t;
      final interp = <String, List<double>>{};
      final names = <String>{...a.varyings.keys, ...b.varyings.keys};
      for (final name in names) {
        final av = a.varyings[name] ?? const <double>[];
        final bv = b.varyings[name] ?? const <double>[];
        final n = math.max(av.length, bv.length);
        final vals = List<double>.filled(n, 0);
        for (var k = 0; k < n; k++) {
          final x0 = k < av.length ? av[k] : 0.0;
          final x1 = k < bv.length ? bv[k] : 0.0;
          vals[k] = x0 + (x1 - x0) * t;
        }
        interp[name] = vals;
      }
      _writeFragmentPixelAt(x, y, depth, fragW, fragment, interp);
    }
  }

  double _blendFactor(
      int factor, double src, double dst, double srcA, double dstA, bool isAlpha) {
    switch (factor) {
      case zero:
        return 0.0;
      case one:
        return 1.0;
      case srcColor:
        return src;
      case oneMinusSrcColor:
        return 1.0 - src;
      case dstColor:
        return dst;
      case oneMinusDstColor:
        return 1.0 - dst;
      case srcAlpha:
        return srcA;
      case oneMinusSrcAlpha:
        return 1.0 - srcA;
      case dstAlpha:
        return dstA;
      case oneMinusDstAlpha:
        return 1.0 - dstA;
      case srcAlphaSaturate:
        return isAlpha ? 1.0 : math.min(srcA, 1.0 - dstA);
      default:
        return 1.0;
    }
  }

  double _blendOp(int op, double s, double d) {
    switch (op) {
      case funcSubtract:
        return s - d;
      case funcReverseSubtract:
        return d - s;
      case funcAdd:
      default:
        return s + d;
    }
  }

  void _writeColor(
      int x, int y, double r, double g, double b, double a, PixelBuffer target) {
    if (x < 0 || y < 0 || x >= target.width || y >= target.height) return;
    r = r.isNaN ? 0 : r.clamp(0.0, 1.0).toDouble();
    g = g.isNaN ? 0 : g.clamp(0.0, 1.0).toDouble();
    b = b.isNaN ? 0 : b.clamp(0.0, 1.0).toDouble();
    a = a.isNaN ? 0 : a.clamp(0.0, 1.0).toDouble();
    final i = (y * target.width + x) * 4;
    final dstR = target.data[i] / 255.0;
    final dstG = target.data[i + 1] / 255.0;
    final dstB = target.data[i + 2] / 255.0;
    final dstA = target.data[i + 3] / 255.0;
    double outR = r, outG = g, outB = b, outA = a;
    if (_isEnabled(blend)) {
      double blendChan(double s, double d, int srcF, int dstF, int eq) {
        final sf = _blendFactor(srcF, s, d, a, dstA, false);
        final df = _blendFactor(dstF, s, d, a, dstA, false);
        return _blendOp(eq, s * sf, d * df).clamp(0.0, 1.0).toDouble();
      }
      outR = blendChan(r, dstR, blendSrcRgb, blendDstRgb, blendEquationRgb);
      outG = blendChan(g, dstG, blendSrcRgb, blendDstRgb, blendEquationRgb);
      outB = blendChan(b, dstB, blendSrcRgb, blendDstRgb, blendEquationRgb);
      double blendAlpha(double s, double d, int srcF, int dstF, int eq) {
        final sf = _blendFactor(srcF, s, d, a, dstA, true);
        final df = _blendFactor(dstF, s, d, a, dstA, true);
        return _blendOp(eq, s * sf, d * df).clamp(0.0, 1.0).toDouble();
      }
      outA = blendAlpha(a, dstA, blendSrcAlpha, blendDstAlpha, blendEquationAlpha);
    }
    if (_colorMask[0]) target.data[i] = (outR * 255).round().clamp(0, 255);
    if (_colorMask[1]) target.data[i + 1] = (outG * 255).round().clamp(0, 255);
    if (_colorMask[2]) target.data[i + 2] = (outB * 255).round().clamp(0, 255);
    if (_colorMask[3]) target.data[i + 3] = (outA * 255).round().clamp(0, 255);
  }

  // ------------------------- readPixels -----------------------------------

  /// Reads RGBA/UNSIGNED_BYTE pixels.
  ///
  /// With `flipY: false` (default) this follows WebGL's bottom-left origin:
  /// `y=0` is the bottom row and returned rows are bottom-up. With `flipY: true`
  /// coordinates and returned rows are top-down.
  Uint8List readPixels(
    int x,
    int y,
    int w,
    int h, {
    int format = rgba,
    int type = unsignedByte,
    bool flipY = false,
  }) {
    final out = Uint8List((math.max(0, w) * math.max(0, h) * 4).toInt());
    if (w <= 0 || h <= 0) return out;
    final target = _colorTarget;
    final tw = target.width;
    final th = target.height;
    for (var row = 0; row < h; row++) {
      final sy = flipY ? (y + row) : (th - 1 - (y + row));
      if (sy < 0 || sy >= th) continue;
      for (var col = 0; col < w; col++) {
        final sx = x + col;
        if (sx < 0 || sx >= tw) continue;
        final si = (sy * tw + sx) * 4;
        final di = (row * w + col) * 4;
        out[di] = target.data[si];
        out[di + 1] = target.data[si + 1];
        out[di + 2] = target.data[si + 2];
        out[di + 3] = target.data[si + 3];
      }
    }
    return out;
  }

  // ------------------------- recorded command replay ----------------------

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
    if (raw is List) {
      return raw.map((e) => _num(e)).toList();
    }
    if (raw is TypedData) {
      if (raw is Float32List) return raw.map((e) => e.toDouble()).toList();
      if (raw is Float64List) return raw.toList();
      if (raw is Uint8List) return raw.map((e) => e.toDouble()).toList();
    }
    return const [];
  }

  List<int> _intList(Object? raw) {
    if (raw is List) return raw.map((e) => _int(e)).toList();
    return const [];
  }

  void replayCommands(List<Map<String, dynamic>> commands) {
    for (final cmd in commands) {
      replayCommand(cmd);
    }
  }

  /// Replays one recorded WebGL command map.
  ///
  /// Supports both the compact legacy `webglClear`/`webglDraw` recordings
  /// emitted by the Rust Canvas prelude and the extended stateful recording
  /// schema (`webglCreateShader`, `webglUniform4f`, `webglDrawArrays`, ...).
  void replayCommand(Map<String, dynamic> cmd) {
    final op = '${cmd['op'] ?? ''}';
    switch (op) {
      case 'webglClear':
        final colorRaw = cmd['color'];
        if (colorRaw is List) _clearColor = Rgba.fromList(colorRaw);
        final maskRaw = cmd['mask'];
        final mask = maskRaw is num ? maskRaw.toInt() : colorBufferBit;
        if ((mask & depthBufferBit) != 0 && cmd['depth'] != null) {
          _clearDepth = _num(cmd['depth'], 1.0).clamp(0.0, 1.0).toDouble();
        }
        clear(mask);
        break;
      case 'webglDraw':
        _replayLegacyDraw(cmd);
        break;
      case 'webglCreateShader':
        final sid = _allocId(
            cmd['id'] is num ? _int(cmd['id']) : null);
        _shaders[sid] = _SoftwareShader(sid, _int(cmd['type'], vertexShader));
        break;
      case 'webglShaderSource':
        shaderSource(_int(cmd['shader'] ?? cmd['id']),
            '${cmd['source'] ?? cmd['src'] ?? ''}');
        break;
      case 'webglCompileShader':
        compileShader(_int(cmd['shader'] ?? cmd['id']));
        break;
      case 'webglCreateProgram':
        final pid = _allocId(
            cmd['id'] is num ? _int(cmd['id']) : null);
        _programs[pid] = _SoftwareProgram(pid);
        break;
      case 'webglAttachShader':
        attachShader(
            _int(cmd['program']), _int(cmd['shader']));
        break;
      case 'webglBindAttribLocation':
        bindAttribLocation(
            _int(cmd['program']), _int(cmd['index'] ?? cmd['location']),
            '${cmd['name'] ?? ''}');
        break;
      case 'webglLinkProgram':
        linkProgram(_int(cmd['program']));
        break;
      case 'webglUseProgram':
        final raw = cmd['program'];
        useProgram(raw == null ? null : _int(raw));
        break;
      case 'webglCreateBuffer':
        final bid = _allocId(
            cmd['id'] is num ? _int(cmd['id']) : null);
        _buffers[bid] = _SoftwareBuffer(bid);
        break;
      case 'webglBindBuffer':
        bindBuffer(_int(cmd['target'], arrayBuffer),
            cmd['buffer'] == null ? null : _int(cmd['buffer']));
        break;
      case 'webglBufferData':
        bufferData(
          _int(cmd['target'], arrayBuffer),
          _decodeBufferPayload(cmd),
          _int(cmd['usage'], staticDraw),
        );
        break;
      case 'webglCreateTexture':
        final tid = _allocId(
            cmd['id'] is num ? _int(cmd['id']) : null);
        _textures[tid] = _SoftwareTexture(tid);
        break;
      case 'webglBindTexture':
        bindTexture(_int(cmd['target'], texture2D),
            cmd['texture'] == null ? null : _int(cmd['texture']));
        break;
      case 'webglActiveTexture':
        activeTexture(_int(cmd['unit'] ?? cmd['texture'], texture0));
        break;
      case 'webglTexImage2D':
        final texId = _boundTextures[_activeTextureUnit ?? 0];
        if (texId != null) {
          final img = _decodeImagePayload(cmd);
          if (img != null) setTextureImage(texId, img);
        }
        break;
      case 'webglTexSubImage2D':
        final texId = _boundTextures[_activeTextureUnit ?? 0];
        if (texId != null) {
          final w = _int(cmd['width'] ?? cmd['w']);
          final h = _int(cmd['height'] ?? cmd['h']);
          Object? payload;
          if (cmd['image'] is Map) {
            final m = Map<String, dynamic>.from(cmd['image'] as Map);
            if (!m.containsKey('width')) m['width'] = w;
            if (!m.containsKey('height')) m['height'] = h;
            payload = _decodeImagePayload(m);
            if (payload is PixelBuffer) {
              final sw = math.min(w, payload.width);
              final sh = math.min(h, payload.height);
              payload = payload.subImage(0, 0, sw, sh);
            }
          } else if (cmd.containsKey('data')) {
            payload = cmd['data'];
          } else {
            payload = _decodeBufferPayload(cmd);
          }
          texSubImage2D(
            _int(cmd['target'], texture2D),
            _int(cmd['level']),
            _int(cmd['xoffset'] ?? cmd['x']),
            _int(cmd['yoffset'] ?? cmd['y']),
            w,
            h,
            _int(cmd['format'], rgba),
            _int(cmd['type'], unsignedByte),
            payload,
          );
        }
        break;
      case 'webglTexParameteri':
        texParameteri(_int(cmd['target'], texture2D), _int(cmd['pname']),
            _int(cmd['param'] ?? cmd['value']));
        break;
      case 'webglTexParameterf':
        texParameterf(_int(cmd['target'], texture2D), _int(cmd['pname']),
            _num(cmd['param'] ?? cmd['value']));
        break;
      case 'webglCreateFramebuffer':
        final fid = _allocId(cmd['id'] is num ? _int(cmd['id']) : null);
        _framebuffers[fid] = _SoftwareFramebuffer(fid);
        break;
      case 'webglDeleteFramebuffer':
        deleteFramebuffer(cmd['framebuffer'] == null ? null : _int(cmd['framebuffer']));
        break;
      case 'webglBindFramebuffer':
        bindFramebuffer(
            _int(cmd['target'], framebuffer),
            cmd['framebuffer'] == null || _int(cmd['framebuffer']) == 0
                ? null
                : _int(cmd['framebuffer']));
        break;
      case 'webglFramebufferTexture2D':
        framebufferTexture2D(
          _int(cmd['target'], framebuffer),
          _int(cmd['attachment'], colorAttachment0),
          _int(cmd['textarget'], texture2D),
          cmd['texture'] == null ? null : _int(cmd['texture']),
          _int(cmd['level']),
        );
        break;
      case 'webglCreateRenderbuffer':
        final rid = _allocId(cmd['id'] is num ? _int(cmd['id']) : null);
        _renderbuffers[rid] = _SoftwareRenderbuffer(rid);
        break;
      case 'webglDeleteRenderbuffer':
        deleteRenderbuffer(cmd['renderbuffer'] == null ? null : _int(cmd['renderbuffer']));
        break;
      case 'webglBindRenderbuffer':
        bindRenderbuffer(
            _int(cmd['target'], renderbuffer),
            cmd['renderbuffer'] == null ? null : _int(cmd['renderbuffer']));
        break;
      case 'webglRenderbufferStorage':
        renderbufferStorage(
          _int(cmd['target'], renderbuffer),
          _int(cmd['internalformat'] ?? cmd['format']),
          _int(cmd['width'] ?? cmd['w']),
          _int(cmd['height'] ?? cmd['h']),
        );
        break;
      case 'webglFramebufferRenderbuffer':
        framebufferRenderbuffer(
          _int(cmd['target'], framebuffer),
          _int(cmd['attachment'], colorAttachment0),
          _int(cmd['renderbuffertarget'], renderbuffer),
          cmd['renderbuffer'] == null ? null : _int(cmd['renderbuffer']),
        );
        break;
      case 'webglCheckFramebufferStatus':
        final status = checkFramebufferStatus(_int(cmd['target'], framebuffer));
        final key = cmd['key'] ?? cmd['resultKey'];
        if (key != null) {
          framebufferStatus[key.toString()] = status;
        }
        lastFramebufferStatus = status;
        break;
      case 'webglEnableVertexAttribArray':
        enableVertexAttribArray(_int(cmd['index']));
        break;
      case 'webglDisableVertexAttribArray':
        disableVertexAttribArray(_int(cmd['index']));
        break;
      case 'webglVertexAttribPointer':
        vertexAttribPointer(
          _int(cmd['index']),
          _int(cmd['size'], 4),
          _int(cmd['type'], floatType),
          cmd['normalized'] == true,
          _int(cmd['stride']),
          _int(cmd['offset']),
        );
        break;
      case 'webglVertexAttrib4f':
        final v = _numList(cmd['v'] ?? cmd['value']);
        if (v.length >= 4) {
          vertexAttrib4f(_int(cmd['index']), v[0], v[1], v[2], v[3]);
        } else {
          vertexAttrib4f(
            _int(cmd['index']),
            _num(cmd['x'], v.isNotEmpty ? v[0] : 0),
            _num(cmd['y'], v.length > 1 ? v[1] : 0),
            _num(cmd['z'], v.length > 2 ? v[2] : 0),
            _num(cmd['w'], v.length > 3 ? v[3] : 1),
          );
        }
        break;
      case 'webglUniform1i':
      case 'webglUniform1f':
      case 'webglUniform2f':
      case 'webglUniform3f':
      case 'webglUniform4f':
        _replayUniform(op, cmd);
        break;
      case 'webglUniform1fv':
      case 'webglUniform2fv':
      case 'webglUniform3fv':
      case 'webglUniform4fv':
      case 'webglUniform1iv':
        _replayUniformVector(cmd);
        break;
      case 'webglUniformMatrix2fv':
      case 'webglUniformMatrix3fv':
      case 'webglUniformMatrix4fv':
        final loc = _replayUniformLocation(cmd);
        final vals = _numList(cmd['v'] ?? cmd['value'] ?? cmd['data']);
        final transpose = cmd['transpose'] == true;
        if (op == 'webglUniformMatrix2fv') {
          uniformMatrix2fv(loc, transpose, vals);
        } else if (op == 'webglUniformMatrix3fv') {
          uniformMatrix3fv(loc, transpose, vals);
        } else {
          uniformMatrix4fv(loc, transpose, vals);
        }
        break;
      case 'webglViewport':
        final v = _intList(cmd['v'] ?? cmd['viewport']);
        if (v.length >= 4) {
          viewport(v[0], v[1], v[2], v[3]);
        } else {
          viewport(_int(cmd['x']), _int(cmd['y']), _int(cmd['w']),
              _int(cmd['h']));
        }
        break;
      case 'webglScissor':
        final v = _intList(cmd['v'] ?? cmd['scissor']);
        if (v.length >= 4) {
          scissor(v[0], v[1], v[2], v[3]);
        } else {
          scissor(_int(cmd['x']), _int(cmd['y']), _int(cmd['w']),
              _int(cmd['h']));
        }
        break;
      case 'webglEnable':
        enable(_int(cmd['cap'] ?? cmd['value']));
        break;
      case 'webglDisable':
        disable(_int(cmd['cap'] ?? cmd['value']));
        break;
      case 'webglClearColor':
        final v = _numList(cmd['color'] ?? cmd['v'] ?? cmd['value']);
        if (v.length >= 4) {
          setClearColor(v);
        } else {
          clearColor(_num(cmd['r']), _num(cmd['g']), _num(cmd['b']),
              _num(cmd['a'], 1.0));
        }
        break;
      case 'webglClearDepth':
        clearDepth(_num(cmd['depth'] ?? cmd['value'], 1.0));
        break;
      case 'webglDepthFunc':
        depthFunc(_int(cmd['func'] ?? cmd['value'], less));
        break;
      case 'webglDepthMask':
        depthMask(cmd['flag'] != false && cmd['value'] != false);
        break;
      case 'webglColorMask':
        final v = cmd['v'];
        if (v is List && v.length >= 4) {
          colorMask(v[0] == true, v[1] == true, v[2] == true, v[3] == true);
        } else {
          colorMask(cmd['r'] != false, cmd['g'] != false, cmd['b'] != false,
              cmd['a'] != false);
        }
        break;
      case 'webglBlendFunc':
        blendFunc(
            _int(cmd['src'] ?? cmd['sfactor'], one),
            _int(cmd['dst'] ?? cmd['dfactor'], zero));
        break;
      case 'webglBlendFuncSeparate':
        blendFuncSeparate(
          _int(cmd['srcRGB'] ?? cmd['srcRgb'] ?? cmd['src'], one),
          _int(cmd['dstRGB'] ?? cmd['dstRgb'] ?? cmd['dst'], zero),
          _int(cmd['srcAlpha'] ?? cmd['srcA'] ?? cmd['src'], one),
          _int(cmd['dstAlpha'] ?? cmd['dstA'] ?? cmd['dst'], zero),
        );
        break;
      case 'webglBlendEquation':
        blendEquation(_int(cmd['mode'] ?? cmd['value'], funcAdd));
        break;
      case 'webglBlendEquationSeparate':
        blendEquationSeparate(
          _int(cmd['modeRGB'] ?? cmd['mode'], funcAdd),
          _int(cmd['modeAlpha'], funcAdd),
        );
        break;
      case 'webglCullFace':
        cullFace(_int(cmd['mode'] ?? cmd['value'], back));
        break;
      case 'webglFrontFace':
        frontFace(_int(cmd['mode'] ?? cmd['value'], ccw));
        break;
      case 'webglDrawArrays':
        drawArrays(
          _int(cmd['mode'], triangles),
          _int(cmd['first']),
          _int(cmd['count']),
        );
        break;
      case 'webglDrawElements':
        drawElements(
          _int(cmd['mode'], triangles),
          _int(cmd['count']),
          _int(cmd['type'], unsignedShort),
          _int(cmd['offset']),
        );
        break;
      case 'webglReadPixels':
        final x = _int(cmd['x']);
        final y = _int(cmd['y']);
        final w = _int(cmd['w'] ?? cmd['width']);
        final h = _int(cmd['h'] ?? cmd['height']);
        final px = readPixels(x, y, w, h, flipY: cmd['flipY'] == true);
        lastReadPixels = px;
        final key = cmd['key'] ?? cmd['resultKey'];
        if (key != null) readbacks['$key'] = px;
        break;
      case 'webglGenerateMipmap':
        generateMipmap(_int(cmd['target'], texture2D));
        break;
      case 'webglFinish':
      case 'webglFlush':
      case 'webglPixelStorei':
        break;
      default:
        if (op.startsWith('webgl')) {
          _log('unsupported WebGL command op "$op"');
        }
        break;
    }
  }

  Object? _decodeBufferPayload(Map<String, dynamic> cmd) {
    if (cmd.containsKey('data')) {
      final data = cmd['data'];
      if (data is String) {
        if ('${cmd['encoding'] ?? ''}'.toLowerCase() == 'base64') {
          return data;
        }
        // Try base64 if it looks like base64.
        if (!data.contains('[')) return data;
      }
      return data;
    }
    if (cmd['values'] is List) return cmd['values'];
    return null;
  }

  PixelBuffer? _decodeImagePayload(Map<String, dynamic> cmd) {
    if (cmd['image'] is Map) {
      final m = Map<String, dynamic>.from(cmd['image'] as Map);
      return _decodeImagePayload(m);
    }
    final w = _int(cmd['width'] ?? cmd['w']);
    final h = _int(cmd['height'] ?? cmd['h']);
    if (cmd['data'] is Map) {
      final m = Map<String, dynamic>.from(cmd['data'] as Map);
      return _decodeImagePayload(m);
    }
    if (w <= 0 || h <= 0) return null;
    final raw = cmd['data'];
    if (raw is List) {
      final bytes = Uint8List.fromList(
          raw.map((e) => e is num ? e.round().clamp(0, 255) : 0).toList());
      if (bytes.length < w * h * 4) return null;
      return PixelBuffer.fromRgba(w, h, bytes);
    }
    if (raw is String) {
      Uint8List? bytes;
      try {
        if ('${cmd['encoding'] ?? ''}'.toLowerCase() == 'hex' ||
            raw.length.isOdd) {
          final hex = raw.replaceAll(RegExp(r'\s+'), '');
          final out = <int>[];
          for (var i = 0; i + 1 < hex.length; i += 2) {
            out.add(int.tryParse(hex.substring(i, i + 2), radix: 16) ?? 0);
          }
          bytes = Uint8List.fromList(out);
        } else {
          bytes = base64Decode(raw);
        }
      } catch (_) {
        bytes = null;
      }
      if (bytes != null && bytes.length >= w * h * 4) {
        return PixelBuffer.fromRgba(w, h, bytes);
      }
    }
    return null;
  }

  Object? _replayUniformLocation(Map<String, dynamic> cmd) {
    final name = cmd['name'] ?? cmd['uniform'];
    if (name is String) {
      final programId = cmd['program'] is num
          ? _int(cmd['program'])
          : currentProgramId;
      if (programId != null) {
        final loc = getUniformLocation(programId, name);
        if (loc != null) return loc;
      }
      return name;
    }
    final loc = cmd['location'];
    if (loc is String) return loc;
    if (loc is num) return loc;
    return null;
  }

  void _replayUniform(String op, Map<String, dynamic> cmd) {
    final loc = _replayUniformLocation(cmd);
    if (loc == null) return;
    final v = _numList(cmd['v'] ?? cmd['value']);
    switch (op) {
      case 'webglUniform1i':
        uniform1i(loc, _int(cmd['x'] ?? cmd['value'] ?? (v.isNotEmpty ? v[0] : 0)));
        break;
      case 'webglUniform1f':
        uniform1f(loc, _num(cmd['x'] ?? cmd['value'] ?? (v.isNotEmpty ? v[0] : 0)));
        break;
      case 'webglUniform2f':
        uniform2f(
          loc,
          _num(cmd['x'], v.isNotEmpty ? v[0] : 0),
          _num(cmd['y'], v.length > 1 ? v[1] : 0),
        );
        break;
      case 'webglUniform3f':
        uniform3f(
          loc,
          _num(cmd['x'], v.isNotEmpty ? v[0] : 0),
          _num(cmd['y'], v.length > 1 ? v[1] : 0),
          _num(cmd['z'], v.length > 2 ? v[2] : 0),
        );
        break;
      case 'webglUniform4f':
        uniform4f(
          loc,
          _num(cmd['x'], v.isNotEmpty ? v[0] : 0),
          _num(cmd['y'], v.length > 1 ? v[1] : 0),
          _num(cmd['z'], v.length > 2 ? v[2] : 0),
          _num(cmd['w'], v.length > 3 ? v[3] : 1),
        );
        break;
    }
  }

  void _replayUniformVector(Map<String, dynamic> cmd) {
    final loc = _replayUniformLocation(cmd);
    if (loc == null) return;
    final v = _numList(cmd['v'] ?? cmd['value'] ?? cmd['data']);
    _setUniformValues(loc, v);
  }

  void _replayLegacyDraw(Map<String, dynamic> cmd) {
    final rawVerts = cmd['vertices'];
    if (rawVerts is! List || rawVerts.length < 4) return;
    final colorRaw = cmd['color'];
    final color = colorRaw is List ? Rgba.fromList(colorRaw) : _clearColor;
    final mode = _int(cmd['mode'], triangles);
    final vpRaw = cmd['viewport'];
    final savedViewport = _viewport;
    if (vpRaw is List && vpRaw.length >= 4) {
      _viewport = vpRaw.map((e) => _num(e).round()).toList();
    }
    final verts = <_VertexOut?>[];
    for (var i = 0; i + 1 < rawVerts.length; i += 2) {
      final nx = _num(rawVerts[i]);
      final ny = _num(rawVerts[i + 1]);
      final vx = _viewport[0] + (nx * 0.5 + 0.5) * _viewport[2];
      final vy = _viewport[1] + (1.0 - (ny * 0.5 + 0.5)) * _viewport[3];
      verts.add(_VertexOut(vx, vy, 0.0, 1.0, const {}));
    }
    // Legacy recordings used source-over blending in the Flutter painter.
    final wasBlend = _isEnabled(blend);
    final savedSrc = blendSrcRgb, savedDst = blendDstRgb;
    final savedSrcA = blendSrcAlpha, savedDstA = blendDstAlpha;
    final needLegacyBlend = color.a < 0.999 && !wasBlend;
    if (needLegacyBlend) {
      enable(blend);
      blendSrcRgb = srcAlpha;
      blendDstRgb = oneMinusSrcAlpha;
      blendSrcAlpha = one;
      blendDstAlpha = oneMinusSrcAlpha;
    }
    _assemblePrimitives(
      mode,
      verts,
      (px, py, depth, fragW, varyings) =>
          [color.r, color.g, color.b, color.a],
    );
    if (needLegacyBlend) {
      blendSrcRgb = savedSrc;
      blendDstRgb = savedDst;
      blendSrcAlpha = savedSrcA;
      blendDstAlpha = savedDstA;
      if (!wasBlend) disable(blend);
    }
    _viewport = savedViewport;
  }

  /// Convenience wrapper for [readPixels] with top-left coordinates/top-down
  /// row order (`flipY: true`).
  Uint8List readPixelsTopDown(int x, int y, int w, int h) =>
      readPixels(x, y, w, h, flipY: true);
}

/// Helper retained for GLSL varying value construction (component count).
String glslConstructType(String type, int componentCount) {
  if (type == 'int' || type.startsWith('ivec')) {
    if (componentCount <= 1) return 'int';
    return 'ivec$componentCount';
  }
  if (type == 'bool' || type.startsWith('bvec')) {
    if (componentCount <= 1) return 'bool';
    return 'bvec$componentCount';
  }
  if (componentCount <= 1) return 'float';
  return 'vec$componentCount';
}
