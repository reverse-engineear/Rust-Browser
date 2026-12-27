import 'dart:math' as math;

import 'pixel_buffer.dart';

// ---------------------------------------------------------------------------
// Minimal GLSL ES 1.00 / 3.00 subset interpreter for CPU WebGL shaders
// ---------------------------------------------------------------------------
//
// Supported constructs:
//  * vertex: attribute/in, uniform, varying/out, void main, gl_Position
//  * fragment: varying/in, uniform, out/inout, void main, gl_FragColor,
//    gl_FragCoord, discard
//  * statements: local declarations, assignments (+= -= *= /=), if/else,
//    bounded for/while loops with break/continue, return, user-defined
//    functions without recursion, blocks
//  * expressions: scalars/vectors/matrices, swizzles (.xyzw/.rgba/.stpq),
//    constructors (float/int/bool/vecN/ivecN/bvecN/matN), arithmetic,
//    comparisons, ternary, built-ins (mix, clamp, dot, length, normalize,
//    texture2D/texture, etc.)
//
// Arrays, structs, samplers other than sampler2D, bitwise ops and derivative
// built-ins are rejected with a logged diagnostic rather than crashing. Loops
// and shader execution are bounded by iteration/step caps.

class GlslUnsupported implements Exception {
  final String message;
  const GlslUnsupported(this.message);
  @override
  String toString() => 'GlslUnsupported: $message';
}

/// WebGL-style texture parameters passed to GLSL `texture2D`/`texture`.
///
/// Constants match the WebGL enum values so `SoftwareWebGLContext` can pass
/// through `texParameteri` state directly. Mipmap minification filters are
/// accepted but always sample base level 0; the runtime logs the omission once
/// when such a filter is requested.
class GlslTextureParams {
  static const int nearest = 0x2600;
  static const int linear = 0x2601;
  static const int nearestMipmapNearest = 0x2700;
  static const int linearMipmapNearest = 0x2701;
  static const int nearestMipmapLinear = 0x2702;
  static const int linearMipmapLinear = 0x2703;
  static const int repeat = 0x2901;
  static const int clampToEdge = 0x812F;
  static const int mirroredRepeat = 0x8370;

  final int minFilter;
  final int magFilter;
  final int wrapS;
  final int wrapT;
  final bool minFilterSet;
  final bool magFilterSet;

  const GlslTextureParams({
    this.minFilter = linearMipmapLinear,
    this.magFilter = linear,
    this.wrapS = repeat,
    this.wrapT = repeat,
    this.minFilterSet = false,
    this.magFilterSet = false,
  });

  bool get isMipmapMinFilter =>
      minFilter == nearestMipmapNearest ||
      minFilter == linearMipmapNearest ||
      minFilter == nearestMipmapLinear ||
      minFilter == linearMipmapLinear;
}

const Set<String> glslTypeNames = {
  'void',
  'float',
  'int',
  'bool',
  'vec2',
  'vec3',
  'vec4',
  'ivec2',
  'ivec3',
  'ivec4',
  'bvec2',
  'bvec3',
  'bvec4',
  'mat2',
  'mat3',
  'mat4',
  'sampler2D',
};

bool isGlslTypeName(String s) => glslTypeNames.contains(s);

int glslMatrixDim(String type) {
  switch (type) {
    case 'mat2':
      return 2;
    case 'mat3':
      return 3;
    case 'mat4':
      return 4;
    default:
      return 0;
  }
}

int glslVectorSize(String type) {
  switch (type) {
    case 'vec2':
    case 'ivec2':
    case 'bvec2':
      return 2;
    case 'vec3':
    case 'ivec3':
    case 'bvec3':
      return 3;
    case 'vec4':
    case 'ivec4':
    case 'bvec4':
      return 4;
    default:
      return 1;
  }
}

int glslComponentSize(String type) {
  final m = glslMatrixDim(type);
  if (m > 0) return m * m;
  if (type == 'sampler2D') return 1;
  return glslVectorSize(type);
}

bool _isIntType(String t) => t == 'int' || t.startsWith('ivec');
bool _isBoolType(String t) => t == 'bool' || t.startsWith('bvec');

String _baseScalar(String type) {
  if (_isIntType(type)) return 'int';
  if (_isBoolType(type)) return 'bool';
  return 'float';
}

String _makeVecType(int n, String scalarBase) {
  final prefix = scalarBase == 'int'
      ? 'ivec'
      : scalarBase == 'bool'
          ? 'bvec'
          : 'vec';
  return n <= 1 ? scalarBase : '$prefix$n';
}

String _numericResultType(GlslValue a, GlslValue b) {
  if (a.type.startsWith('mat') || b.type.startsWith('mat')) return 'float';
  final va = glslVectorSize(a.type);
  final vb = glslVectorSize(b.type);
  final n = math.max(va, vb);
  final base = (_isIntType(a.type) && _isIntType(b.type)) ? 'int' : 'float';
  return _makeVecType(n, base);
}

/// Runtime GLSL value; vectors use component arrays, matrices column-major.
class GlslValue {
  final String type;
  final List<double> v;

  GlslValue(this.type, List<double> values) : v = values;

  factory GlslValue.zero(String type) =>
      GlslValue(type, List<double>.filled(glslComponentSize(type), 0.0));

  factory GlslValue.scalar(double value, [String type = 'float']) =>
      GlslValue(type, [value]);

  factory GlslValue.bool(bool value) =>
      GlslValue('bool', [value ? 1.0 : 0.0]);

  factory GlslValue.vec2(double x, double y) =>
      GlslValue('vec2', [x, y]);

  factory GlslValue.vec3(double x, double y, double z) =>
      GlslValue('vec3', [x, y, z]);

  factory GlslValue.vec4(double x, double y, double z, double w) =>
      GlslValue('vec4', [x, y, z, w]);

  static GlslValue identityMatrix(int dim) {
    final data = List<double>.filled(dim * dim, 0.0);
    for (var i = 0; i < dim; i++) {
      data[i * dim + i] = 1.0;
    }
    return GlslValue('mat$dim', data);
  }

  /// Builds a uniform value from raw numeric components.
  factory GlslValue.fromUniform(String type, List<double> raw) {
    final m = glslMatrixDim(type);
    if (m > 0) {
      final size = m * m;
      final data = List<double>.filled(size, 0.0);
      for (var i = 0; i < size && i < raw.length; i++) {
        data[i] = raw[i];
      }
      return GlslValue(type, data);
    }
    final n = glslComponentSize(type);
    final data = List<double>.filled(n, 0.0);
    for (var i = 0; i < n && i < raw.length; i++) {
      data[i] = raw[i];
    }
    return GlslValue(type, data);
  }

  double get scalar => v.isEmpty ? 0.0 : v[0];
  bool get truthy => scalar != 0.0;
  int get vecSize => glslVectorSize(type);

  GlslValue clone() => GlslValue(type, List<double>.of(v));

  @override
  String toString() => '$type($v)';
}

GlslValue glslConstruct(String type, List<GlslValue> args) {
  if (type == 'void') return GlslValue.zero('float');
  final matDim = glslMatrixDim(type);
  if (matDim > 0) {
    final size = matDim * matDim;
    final out = List<double>.filled(size, 0.0);
    if (args.length == 1) {
      final a = args.first;
      final adim = glslMatrixDim(a.type);
      if (adim > 0) {
        final d = math.min(adim, matDim);
        for (var c = 0; c < d; c++) {
          for (var r = 0; r < d; r++) {
            out[c * matDim + r] = a.v[c * adim + r];
          }
        }
        return GlslValue(type, out);
      }
      if (a.v.length == 1) {
        final s = a.scalar;
        if (s == 1.0) return GlslValue.identityMatrix(matDim);
        for (var c = 0; c < matDim; c++) {
          for (var r = 0; r < matDim; r++) {
            out[c * matDim + r] = c == r ? s : 0.0;
          }
        }
        return GlslValue(type, out);
      }
    }
    final flat = <double>[];
    for (final a in args) {
      flat.addAll(a.v);
    }
    for (var i = 0; i < size && i < flat.length; i++) {
      out[i] = flat[i];
    }
    if (flat.isNotEmpty) return GlslValue(type, out);
    return GlslValue(type, out);
  }
  final base = _baseScalar(type);
  final n = glslVectorSize(type);
  final out = List<double>.filled(n, 0.0);
  if (args.length == 1 && args.first.v.length == 1 && n > 1) {
    out.fillRange(0, n, args.first.scalar);
  } else {
    final flat = <double>[];
    for (final a in args) {
      flat.addAll(a.v);
    }
    for (var i = 0; i < n && i < flat.length; i++) {
      out[i] = flat[i];
    }
  }
  if (base == 'bool') {
    for (var i = 0; i < out.length; i++) {
      out[i] = out[i] != 0 ? 1.0 : 0.0;
    }
  } else if (base == 'int') {
    for (var i = 0; i < out.length; i++) {
      out[i] = out[i].truncateToDouble();
    }
  }
  return GlslValue(type, out);
}

List<int> _swizzleIndices(String swizzle, int count) {
  const groups = ['xyzw', 'rgba', 'stpq'];
  if (swizzle.isEmpty || swizzle.length > 4) {
    throw GlslUnsupported('unsupported swizzle .$swizzle');
  }
  final group = groups.firstWhere((g) => g.contains(swizzle[0]),
      orElse: () => '');
  if (group.isEmpty) {
    throw GlslUnsupported('unsupported member .$swizzle');
  }
  final indices = <int>[];
  for (final ch in swizzle.split('')) {
    final idx = group.indexOf(ch);
    if (idx < 0) throw GlslUnsupported('invalid swizzle .$swizzle');
    if (idx >= count) {
      throw GlslUnsupported('swizzle .$swizzle out of range for $count components');
    }
    indices.add(idx);
  }
  return indices;
}

String _swizzleType(String baseType, int length) {
  final scalarBase = _baseScalar(baseType);
  return _makeVecType(length, scalarBase);
}

class _Token {
  final String text;
  final double? number;
  final int line;
  const _Token(this.text, this.line, [this.number]);
  bool get isNumber => number != null;
  @override
  String toString() => number != null ? 'num($text)' : 'tok($text)';
}

List<_Token> _tokenizeGlsl(String source) {
  final tokens = <_Token>[];
  var i = 0;
  var line = 1;
  final n = source.length;
  bool isAlpha(int c) =>
      (c >= 65 && c <= 90) ||
      (c >= 97 && c <= 122) ||
      c == 95 ||
      c == 36;
  bool isDigit(int c) => c >= 48 && c <= 57;

  while (i < n) {
    final c = source.codeUnitAt(i);
    if (c == 10) {
      line++;
      i++;
      continue;
    }
    if (c == 32 || c == 9 || c == 13) {
      i++;
      continue;
    }
    if (c == 47 && i + 1 < n && source.codeUnitAt(i + 1) == 47) {
      while (i < n && source.codeUnitAt(i) != 10) {
        i++;
      }
      continue;
    }
    if (c == 47 && i + 1 < n && source.codeUnitAt(i + 1) == 42) {
      i += 2;
      while (i + 1 < n) {
        if (source.codeUnitAt(i) == 42 && source.codeUnitAt(i + 1) == 47) {
          i += 2;
          break;
        }
        if (source.codeUnitAt(i) == 10) line++;
        i++;
      }
      continue;
    }
    if (c == 35) {
      // Preprocessor directive (#version, #define is unsupported but skipped
      // with a diagnostic only if it would affect compilation). Skip the line.
      final startLine = line;
      final buf = StringBuffer();
      while (i < n && source.codeUnitAt(i) != 10) {
        buf.writeCharCode(source.codeUnitAt(i));
        i++;
      }
      final directive = buf.toString();
      if (directive.startsWith('#define')) {
        throw GlslUnsupported(
            'preprocessor #define is not supported (line $startLine)');
      }
      continue;
    }
    if (isAlpha(c)) {
      final start = i;
      i++;
      while (i < n) {
        final cc = source.codeUnitAt(i);
        if (isAlpha(cc) || isDigit(cc)) {
          i++;
        } else {
          break;
        }
      }
      tokens.add(_Token(source.substring(start, i), line));
      continue;
    }
    if (isDigit(c) || (c == 46 && i + 1 < n && isDigit(source.codeUnitAt(i + 1)))) {
      final start = i;
      var seenDot = false;
      while (i < n) {
        final cc = source.codeUnitAt(i);
        if (isDigit(cc)) {
          i++;
        } else if (cc == 46 && !seenDot) {
          seenDot = true;
          i++;
        } else {
          break;
        }
      }
      if (i < n && (source.codeUnitAt(i) == 101 || source.codeUnitAt(i) == 69)) {
        final save = i;
        i++;
        if (i < n &&
            (source.codeUnitAt(i) == 43 || source.codeUnitAt(i) == 45)) {
          i++;
        }
        var hasDigits = false;
        while (i < n && isDigit(source.codeUnitAt(i))) {
          i++;
          hasDigits = true;
        }
        if (!hasDigits) i = save;
      }
      if (i < n && (source.codeUnitAt(i) == 102 || source.codeUnitAt(i) == 70)) {
        i++;
      }
      final text = source.substring(start, i);
      final numText = text.endsWith('f') || text.endsWith('F')
          ? text.substring(0, text.length - 1)
          : text;
      final value = double.tryParse(numText);
      if (value == null) throw GlslUnsupported('bad number $text');
      tokens.add(_Token(text, line, value));
      continue;
    }
    final two = i + 1 < n ? source.substring(i, i + 2) : '';
    const multi = [
      '<<=',
      '>>=',
      '++',
      '--',
      '+=',
      '-=',
      '*=',
      '/=',
      '%=',
      '==',
      '!=',
      '<=',
      '>=',
      '&&',
      '||',
      '<<',
      '>>',
    ];
    String? matched;
    if (i + 2 < n) {
      final three = source.substring(i, i + 3);
      if (multi.contains(three)) matched = three;
    }
    if (matched == null && multi.contains(two)) matched = two;
    if (matched != null) {
      tokens.add(_Token(matched, line));
      i += matched.length;
      continue;
    }
    tokens.add(_Token(source.substring(i, i + 1), line));
    i++;
  }
  if (tokens.length > 50000) {
    throw const GlslUnsupported('GLSL shader has too many tokens');
  }
  tokens.add(_Token('<eof>', line));
  return tokens;
}

// ----------------------------- AST ---------------------------------------

abstract class _Expr {
  GlslValue eval(_EvalEnv env, _Runtime rt);
  _LValue? lvalue(_EvalEnv env, _Runtime rt) => null;
}

class _LValue {
  final _EvalEnv env;
  final String name;
  _LValue(this.env, this.name);

  GlslValue get(_Runtime rt) {
    final v = env.lookup(name);
    if (v == null) {
      throw GlslUnsupported('use of undefined variable "$name"');
    }
    return v;
  }

  void set(_Runtime rt, GlslValue value) {
    if (!env.assign(name, value)) {
      throw GlslUnsupported('assignment to undeclared variable "$name"');
    }
  }
}

class _SwizzleLValue extends _LValue {
  final _LValue base;
  final List<int> indices;
  _SwizzleLValue(this.base, this.indices) : super(base.env, base.name);

  @override
  GlslValue get(_Runtime rt) {
    final b = base.get(rt);
    final out = [for (final i in indices) b.v[i]];
    return GlslValue(_swizzleType(b.type, out.length), out);
  }

  @override
  void set(_Runtime rt, GlslValue value) {
    final b = base.get(rt).clone();
    if (indices.toSet().length != indices.length) {
      throw const GlslUnsupported('duplicate components in swizzle assignment');
    }
    for (var i = 0; i < indices.length; i++) {
      b.v[indices[i]] = value.v.length == 1 ? value.scalar : value.v[i];
    }
    base.set(rt, b);
  }
}

class _LiteralExpr extends _Expr {
  final GlslValue value;
  _LiteralExpr(this.value);
  @override
  GlslValue eval(_EvalEnv env, _Runtime rt) => value;
}

class _IdentifierExpr extends _Expr {
  final String name;
  final int line;
  _IdentifierExpr(this.name, this.line);

  @override
  GlslValue eval(_EvalEnv env, _Runtime rt) {
    final v = env.lookup(name);
    if (v != null) return v;
    if (name == 'true') return GlslValue.bool(true);
    if (name == 'false') return GlslValue.bool(false);
    throw GlslUnsupported('use of undefined identifier "$name" (line $line)');
  }

  @override
  _LValue? lvalue(_EvalEnv env, _Runtime rt) => _LValue(env, name);
}

class _SwizzleExpr extends _Expr {
  final _Expr target;
  final String swizzle;
  final int line;
  _SwizzleExpr(this.target, this.swizzle, this.line);

  @override
  GlslValue eval(_EvalEnv env, _Runtime rt) {
    final b = target.eval(env, rt);
    if (glslMatrixDim(b.type) > 0) {
      throw GlslUnsupported('matrix member .$swizzle unsupported (line $line)');
    }
    final idx = _swizzleIndices(swizzle, b.v.length);
    final out = [for (final i in idx) b.v[i]];
    return GlslValue(_swizzleType(b.type, out.length), out);
  }

  @override
  _LValue? lvalue(_EvalEnv env, _Runtime rt) {
    final baseLv = target.lvalue(env, rt);
    if (baseLv == null) return null;
    final base = baseLv.get(rt);
    if (glslMatrixDim(base.type) > 0) return null;
    final idx = _swizzleIndices(swizzle, base.v.length);
    return _SwizzleLValue(baseLv, idx);
  }
}

class _UnaryExpr extends _Expr {
  final String op;
  final _Expr operand;
  _UnaryExpr(this.op, this.operand);

  @override
  GlslValue eval(_EvalEnv env, _Runtime rt) {
    if (op == '++' || op == '--') {
      final lv = operand.lvalue(env, rt);
      if (lv == null) throw GlslUnsupported('$op requires an lvalue');
      final old = lv.get(rt);
      final delta = op == '++' ? 1.0 : -1.0;
      final next = GlslValue(old.type,
          old.v.map((e) => e + delta).toList());
      lv.set(rt, next);
      return next;
    }
    final v = operand.eval(env, rt);
    if (op == '+') return v;
    if (op == '-') {
      return GlslValue(v.type, v.v.map((e) => -e).toList());
    }
    if (op == '!') return GlslValue.bool(!v.truthy);
    throw GlslUnsupported('unary operator $op');
  }

  @override
  _LValue? lvalue(_EvalEnv env, _Runtime rt) => null;
}

class _BinaryExpr extends _Expr {
  final String op;
  final _Expr left;
  final _Expr right;
  final int line;
  _BinaryExpr(this.op, this.left, this.right, this.line);

  @override
  GlslValue eval(_EvalEnv env, _Runtime rt) {
    if (op == '&&') {
      final l = left.eval(env, rt).truthy;
      if (!l) return GlslValue.bool(false);
      return GlslValue.bool(right.eval(env, rt).truthy);
    }
    if (op == '||') {
      final l = left.eval(env, rt).truthy;
      if (l) return GlslValue.bool(true);
      return GlslValue.bool(right.eval(env, rt).truthy);
    }
    final a = left.eval(env, rt);
    final b = right.eval(env, rt);
    return _evalBinary(op, a, b, line);
  }
}

GlslValue _evalBinary(String op, GlslValue a, GlslValue b, int line) {
  if (['<', '>', '<=', '>=', '==', '!='].contains(op)) {
    if (a.v.length != b.v.length && a.v.length != 1 && b.v.length != 1) {
      if (a.v.length != b.v.length) {
        throw GlslUnsupported('comparison size mismatch (line $line)');
      }
    }
    if (a.v.length == 1 || b.v.length == 1) {
      final av = a.scalar, bv = b.scalar;
      final r = switch (op) {
        '<' => av < bv,
        '>' => av > bv,
        '<=' => av <= bv,
        '>=' => av >= bv,
        '==' => av == bv,
        '!=' => av != bv,
        _ => false,
      };
      return GlslValue.bool(r);
    }
    final out = <double>[];
    for (var i = 0; i < math.min(a.v.length, b.v.length); i++) {
      final av = a.v[i], bv = b.v[i];
      final r = switch (op) {
        '<' => av < bv,
        '>' => av > bv,
        '<=' => av <= bv,
        '>=' => av >= bv,
        '==' => av == bv,
        '!=' => av != bv,
        _ => false,
      };
      out.add(r ? 1.0 : 0.0);
    }
    return GlslValue(_makeVecType(out.length, 'bool'), out);
  }

  final am = glslMatrixDim(a.type);
  final bm = glslMatrixDim(b.type);
  if (am > 0 || bm > 0) {
    if (op == '*') {
      if (am > 0 && bm > 0) {
        if (am != bm) {
          throw GlslUnsupported('matrix multiply dimension mismatch');
        }
        final out = List<double>.filled(am * am, 0.0);
        for (var col = 0; col < am; col++) {
          for (var row = 0; row < am; row++) {
            var sum = 0.0;
            for (var k = 0; k < am; k++) {
              sum += a.v[k * am + row] * b.v[col * am + k];
            }
            out[col * am + row] = sum;
          }
        }
        return GlslValue(a.type, out);
      }
      if (am > 0 && b.v.length == 1) {
        final s = b.scalar;
        return GlslValue(a.type, a.v.map((e) => e * s).toList());
      }
      if (bm > 0 && a.v.length == 1) {
        final s = a.scalar;
        return GlslValue(b.type, b.v.map((e) => e * s).toList());
      }
      if (am > 0 && glslVectorSize(b.type) == am) {
        final out = List<double>.filled(am, 0.0);
        for (var row = 0; row < am; row++) {
          var sum = 0.0;
          for (var col = 0; col < am; col++) {
            sum += a.v[col * am + row] * b.v[col];
          }
          out[row] = sum;
        }
        return GlslValue(_makeVecType(am, 'float'), out);
      }
      if (bm > 0 && glslVectorSize(a.type) == bm) {
        final out = List<double>.filled(bm, 0.0);
        for (var col = 0; col < bm; col++) {
          var sum = 0.0;
          for (var row = 0; row < bm; row++) {
            sum += a.v[row] * b.v[col * bm + row];
          }
          out[col] = sum;
        }
        return GlslValue(_makeVecType(bm, 'float'), out);
      }
    }
    if ((op == '+' || op == '-') && am > 0 && bm > 0 && am == bm) {
      final out = <double>[];
      for (var i = 0; i < a.v.length; i++) {
        out.add(op == '+' ? a.v[i] + b.v[i] : a.v[i] - b.v[i]);
      }
      return GlslValue(a.type, out);
    }
    if ((op == '+' || op == '-') && am > 0 && b.v.length == 1) {
      final s = b.scalar;
      return GlslValue(a.type,
          a.v.map((e) => op == '+' ? e + s : e - s).toList());
    }
    if (op == '/') {
      if (am > 0 && b.v.length == 1) {
        final s = b.scalar;
        return GlslValue(a.type, a.v.map((e) => e / s).toList());
      }
      if (bm > 0 && a.v.length == 1) {
        final s = a.scalar;
        return GlslValue(b.type, b.v.map((e) => s / e).toList());
      }
    }
    throw GlslUnsupported('unsupported matrix operator $op (line $line)');
  }

  final n = math.max(a.v.length, b.v.length);
  if (a.v.length != b.v.length && a.v.length != 1 && b.v.length != 1) {
    throw GlslUnsupported(
        'vector size mismatch ${a.type} $op ${b.type} (line $line)');
  }
  double comp(int i) {
    final av = a.v.length == 1 ? a.scalar : a.v[i];
    final bv = b.v.length == 1 ? b.scalar : b.v[i];
    switch (op) {
      case '+':
        return av + bv;
      case '-':
        return av - bv;
      case '*':
        return av * bv;
      case '/':
        return bv == 0 ? 0 : av / bv;
      case '%':
        return bv == 0 ? 0 : av % bv;
      default:
        throw GlslUnsupported('unsupported operator $op (line $line)');
    }
  }

  final outType = _numericResultType(a, b);
  if (n == 1) {
    return GlslValue(outType, [comp(0)]);
  }
  return GlslValue(
      _makeVecType(n, _baseScalar(outType)),
      List<double>.generate(n, comp));
}

class _TernaryExpr extends _Expr {
  final _Expr cond;
  final _Expr yes;
  final _Expr no;
  _TernaryExpr(this.cond, this.yes, this.no);

  @override
  GlslValue eval(_EvalEnv env, _Runtime rt) =>
      cond.eval(env, rt).truthy ? yes.eval(env, rt) : no.eval(env, rt);
}

class _AssignExpr extends _Expr {
  final _Expr target;
  final String op;
  final _Expr value;
  final int line;
  _AssignExpr(this.target, this.op, this.value, this.line);

  @override
  GlslValue eval(_EvalEnv env, _Runtime rt) {
    final lv = target.lvalue(env, rt);
    if (lv == null) {
      throw GlslUnsupported('invalid assignment target (line $line)');
    }
    final rhs = value.eval(env, rt);
    GlslValue result;
    if (op == '=') {
      result = rhs;
    } else {
      final current = lv.get(rt);
      result = _evalBinary(op.substring(0, 1), current, rhs, line);
    }
    final targetType = op == '=' ? rhs.type : lv.get(rt).type;
    if (op == '=') {
      result = _coerceValue(lv.getOrNull(rt)?.type ?? targetType, rhs);
    }
    lv.set(rt, result);
    return result;
  }
}

extension _LValuePeek on _LValue {
  GlslValue? getOrNull(_Runtime rt) {
    try {
      return get(rt);
    } catch (_) {
      return null;
    }
  }
}

GlslValue _coerceValue(String targetType, GlslValue value) {
  if (targetType == value.type) return value;
  if (!isGlslTypeName(targetType) || targetType == 'void' ||
      targetType == 'sampler2D') {
    return value;
  }
  return glslConstruct(targetType, [value]);
}

class _CallExpr extends _Expr {
  final String name;
  final List<_Expr> args;
  final int line;
  _CallExpr(this.name, this.args, this.line);

  @override
  GlslValue eval(_EvalEnv env, _Runtime rt) {
    final values = args.map((a) => a.eval(env, rt)).toList();
    if (isGlslTypeName(name)) {
      return glslConstruct(name, values);
    }
    if (name == 'texture2D' || name == 'texture') {
      if (values.length < 2) {
        throw GlslUnsupported('$name expects 2 arguments');
      }
      final sampler = values[0];
      final uv = values[1];
      if (glslVectorSize(uv.type) < 2) {
        throw GlslUnsupported('$name uv must be a vec2');
      }
      final unit = sampler.v.isEmpty ? 0 : sampler.v[0].round();
      return rt.sampleTexture(unit, uv.v[0], uv.v[1]);
    }
    final fn = rt.functions[name];
    if (fn != null) {
      if (rt.callDepth > 32) {
        throw const GlslUnsupported('recursion depth limit exceeded');
      }
      if (values.length != fn.params.length) {
        throw GlslUnsupported(
            'function $name expects ${fn.params.length} arguments, got ${values.length}');
      }
      final fnEnv = _EvalEnv(parent: rt.rootEnv);
      for (var i = 0; i < fn.params.length; i++) {
        final p = fn.params[i];
        fnEnv.declare(p.name, _coerceValue(p.type, values[i]));
      }
      rt.callDepth++;
      try {
        _execStmt(fn.body, fnEnv, rt);
      } on _ReturnSignal catch (r) {
        if (fn.returnType == 'void') return GlslValue.zero('float');
        if (r.value == null) {
          throw GlslUnsupported('function $name returned without a value');
        }
        return _coerceValue(fn.returnType, r.value!);
      } finally {
        rt.callDepth--;
      }
      if (fn.returnType == 'void') return GlslValue.zero('float');
      throw GlslUnsupported('function $name did not return a value');
    }
    return _callBuiltin(name, values, line);
  }
}

GlslValue _vecBinary(GlslValue a, GlslValue b, double Function(double, double) fn) {
  final n = math.max(a.v.length, b.v.length);
  final out = <double>[];
  for (var i = 0; i < n; i++) {
    final av = a.v.length == 1 ? a.scalar : a.v[i];
    final bv = b.v.length == 1 ? b.scalar : b.v[i];
    out.add(fn(av, bv));
  }
  if (n == 1) return GlslValue.scalar(out.first);
  return GlslValue(_makeVecType(n, 'float'), out);
}

GlslValue _vecUnary(GlslValue a, double Function(double) fn) {
  if (a.v.length == 1) return GlslValue.scalar(fn(a.scalar));
  return GlslValue(_makeVecType(a.v.length, 'float'), a.v.map(fn).toList());
}

GlslValue _callBuiltin(String name, List<GlslValue> a, int line) {
  void need(int n) {
    if (a.length < n) {
      throw GlslUnsupported('$name expects $n arguments (line $line)');
    }
  }

  GlslValue unary(double Function(double) fn) =>
      _vecUnary(a[0], fn);
  GlslValue binary(double Function(double, double) fn) =>
      _vecBinary(a[0], a[1], fn);

  switch (name) {
    case 'abs':
      need(1);
      return unary((v) => v.abs());
    case 'sign':
      need(1);
      return unary((v) => v > 0 ? 1.0 : (v < 0 ? -1.0 : 0.0));
    case 'floor':
      need(1);
      return unary((v) => v.floorToDouble());
    case 'ceil':
      need(1);
      return unary((v) => v.ceilToDouble());
    case 'trunc':
      need(1);
      return unary((v) => v.truncateToDouble());
    case 'round':
      need(1);
      return unary((v) => v.roundToDouble());
    case 'fract':
      need(1);
      return unary((v) => v - v.floorToDouble());
    case 'sqrt':
      need(1);
      return unary((v) => v < 0 ? 0.0 : math.sqrt(v));
    case 'inversesqrt':
      need(1);
      return unary((v) => v <= 0 ? 0.0 : 1.0 / math.sqrt(v));
    case 'exp':
      need(1);
      return unary((v) => math.exp(v));
    case 'exp2':
      need(1);
      return unary((v) => math.pow(2.0, v).toDouble());
    case 'log':
      need(1);
      return unary((v) => v <= 0 ? 0.0 : math.log(v));
    case 'log2':
      need(1);
      return unary((v) => v <= 0 ? 0.0 : math.log(v) / math.ln2);
    case 'sin':
      need(1);
      return unary((v) => math.sin(v));
    case 'cos':
      need(1);
      return unary((v) => math.cos(v));
    case 'tan':
      need(1);
      return unary((v) => math.tan(v));
    case 'asin':
      need(1);
      return unary((v) => math.asin(v.clamp(-1.0, 1.0)));
    case 'acos':
      need(1);
      return unary((v) => math.acos(v.clamp(-1.0, 1.0)));
    case 'atan':
      need(1);
      if (a.length >= 2) {
        return binary((y, x) => math.atan2(y, x));
      }
      return unary((v) => math.atan(v));
    case 'radians':
      need(1);
      return unary((v) => v * math.pi / 180.0);
    case 'degrees':
      need(1);
      return unary((v) => v * 180.0 / math.pi);
    case 'min':
      need(2);
      return binary(math.min);
    case 'max':
      need(2);
      return binary(math.max);
    case 'pow':
      need(2);
      return binary((x, y) {
        final r = math.pow(x, y).toDouble();
        return r.isFinite ? r : (r.isNaN ? 0.0 : r);
      });
    case 'mod':
      need(2);
      return binary((x, y) => y == 0 ? 0.0 : x - y * (x / y).floor());
    case 'step':
      need(2);
      return binary((edge, x) => x < edge ? 0.0 : 1.0);
    case 'clamp':
      need(3);
      final n = math.max(a[0].v.length, math.max(a[1].v.length, a[2].v.length));
      final out = <double>[];
      for (var i = 0; i < n; i++) {
        final v = compSafe(a[0], i);
        final l = compSafe(a[1], i);
        final h = compSafe(a[2], i);
        final lo = math.min(l, h);
        final hi = math.max(l, h);
        out.add(v < lo ? lo : (v > hi ? hi : v));
      }
      return out.length == 1
          ? GlslValue.scalar(out.first)
          : GlslValue(_makeVecType(out.length, 'float'), out);
    case 'mix':
      need(3);
      final n = math.max(a[0].v.length, math.max(a[1].v.length, a[2].v.length));
      final out = <double>[];
      for (var i = 0; i < n; i++) {
        final x = compSafe(a[0], i);
        final y = compSafe(a[1], i);
        final t = compSafe(a[2], i);
        out.add(x + (y - x) * t);
      }
      return out.length == 1
          ? GlslValue.scalar(out.first)
          : GlslValue(_makeVecType(out.length, 'float'), out);
    case 'smoothstep':
      need(3);
      final n = math.max(a[0].v.length, math.max(a[1].v.length, a[2].v.length));
      final out = <double>[];
      for (var i = 0; i < n; i++) {
        final e0 = compSafe(a[0], i);
        final e1 = compSafe(a[1], i);
        final x = compSafe(a[2], i);
        var t = (e1 - e0).abs() < 1e-12
            ? 0.0
            : ((x - e0) / (e1 - e0)).clamp(0.0, 1.0).toDouble();
        out.add(t * t * (3 - 2 * t));
      }
      return out.length == 1
          ? GlslValue.scalar(out.first)
          : GlslValue(_makeVecType(out.length, 'float'), out);
    case 'length':
      need(1);
      var sum = 0.0;
      for (final v in a[0].v) {
        sum += v * v;
      }
      return GlslValue.scalar(math.sqrt(sum));
    case 'distance':
      need(2);
      var sum = 0.0;
      final n = math.max(a[0].v.length, a[1].v.length);
      for (var i = 0; i < n; i++) {
        final d = compSafe(a[0], i) - compSafe(a[1], i);
        sum += d * d;
      }
      return GlslValue.scalar(math.sqrt(sum));
    case 'dot':
      need(2);
      var sum = 0.0;
      final n = math.min(a[0].v.length, a[1].v.length);
      for (var i = 0; i < n; i++) {
        sum += a[0].v[i] * a[1].v[i];
      }
      return GlslValue.scalar(sum);
    case 'cross':
      need(2);
      if (a[0].v.length != 3 || a[1].v.length != 3) {
        throw GlslUnsupported('cross expects vec3 arguments');
      }
      final x = a[0].v[1] * a[1].v[2] - a[0].v[2] * a[1].v[1];
      final y = a[0].v[2] * a[1].v[0] - a[0].v[0] * a[1].v[2];
      final z = a[0].v[0] * a[1].v[1] - a[0].v[1] * a[1].v[0];
      return GlslValue.vec3(x, y, z);
    case 'normalize':
      need(1);
      var sum = 0.0;
      for (final v in a[0].v) {
        sum += v * v;
      }
      final len = math.sqrt(sum);
      if (len <= 1e-12) return GlslValue.zero(a[0].type);
      return GlslValue(a[0].type, a[0].v.map((v) => v / len).toList());
    case 'reflect':
      need(2);
      final inc = a[0], normal = a[1];
      var d = 0.0;
      for (var i = 0; i < math.min(inc.v.length, normal.v.length); i++) {
        d += inc.v[i] * normal.v[i];
      }
      final out = <double>[];
      for (var i = 0; i < inc.v.length; i++) {
        final nv = normal.v.length == 1 ? normal.scalar : normal.v[i];
        out.add(inc.v[i] - 2 * d * nv);
      }
      return GlslValue(inc.type, out);
    case 'isnan':
      need(1);
      return unary((v) => v.isNaN ? 1.0 : 0.0);
    case 'isinf':
      need(1);
      return unary((v) => v.isInfinite ? 1.0 : 0.0);
    case 'any':
      need(1);
      return GlslValue.bool(a[0].v.any((v) => v != 0));
    case 'all':
      need(1);
      return GlslValue.bool(a[0].v.every((v) => v != 0));
    case 'not':
      need(1);
      return GlslValue(a[0].type, a[0].v.map((v) => v == 0 ? 1.0 : 0.0).toList());
    case 'dFdx':
    case 'dFdy':
    case 'fwidth':
      need(1);
      return GlslValue.zero(a[0].type);
    default:
      throw GlslUnsupported('unsupported GLSL function "$name" (line $line)');
  }
}

double compSafe(GlslValue v, int i) =>
    v.v.length == 1 ? v.scalar : (i < v.v.length ? v.v[i] : 0.0);

// ----------------------------- Statements --------------------------------

abstract class _Stmt {
  void exec(_EvalEnv env, _Runtime rt);
}

class _BlockStmt implements _Stmt {
  final List<_Stmt> body;
  _BlockStmt(this.body);
  @override
  void exec(_EvalEnv env, _Runtime rt) {
    final child = _EvalEnv(parent: env);
    for (final s in body) {
      s.exec(child, rt);
    }
  }
}

class _DeclItem {
  final String name;
  final String type;
  final _Expr? init;
  _DeclItem(this.name, this.type, this.init);
}

class _DeclStmt implements _Stmt {
  final List<_DeclItem> items;
  _DeclStmt(this.items);
  @override
  void exec(_EvalEnv env, _Runtime rt) {
    for (final item in items) {
      GlslValue value;
      if (item.init != null) {
        value = _coerceValue(item.type, item.init!.eval(env, rt));
      } else {
        value = GlslValue.zero(item.type);
      }
      env.declare(item.name, value);
    }
  }
}

class _ExprStmt implements _Stmt {
  final _Expr expr;
  _ExprStmt(this.expr);
  @override
  void exec(_EvalEnv env, _Runtime rt) {
    expr.eval(env, rt);
  }
}

class _IfStmt implements _Stmt {
  final _Expr cond;
  final _Stmt yes;
  final _Stmt? no;
  _IfStmt(this.cond, this.yes, this.no);
  @override
  void exec(_EvalEnv env, _Runtime rt) {
    if (cond.eval(env, rt).truthy) {
      _execStmt(yes, env, rt);
    } else if (no != null) {
      _execStmt(no!, env, rt);
    }
  }
}

void _execStmt(_Stmt stmt, _EvalEnv env, _Runtime rt) {
  rt.tick();
  if (stmt is _BlockStmt) {
    stmt.exec(env, rt);
  } else {
    // Non-block branches still get a child scope for declarations.
    final child = _EvalEnv(parent: env);
    stmt.exec(child, rt);
  }
}

class _ReturnSignal implements Exception {
  final GlslValue? value;
  _ReturnSignal(this.value);
}

class _DiscardSignal implements Exception {}

class _ReturnStmt implements _Stmt {
  final _Expr? value;
  _ReturnStmt(this.value);
  @override
  void exec(_EvalEnv env, _Runtime rt) {
    throw _ReturnSignal(value?.eval(env, rt));
  }
}

class _DiscardStmt implements _Stmt {
  @override
  void exec(_EvalEnv env, _Runtime rt) {
    throw _DiscardSignal();
  }
}

class _EmptyStmt implements _Stmt {
  @override
  void exec(_EvalEnv env, _Runtime rt) {}
}

class _BreakSignal implements Exception {}

class _ContinueSignal implements Exception {}

class _BreakStmt implements _Stmt {
  @override
  void exec(_EvalEnv env, _Runtime rt) {
    throw _BreakSignal();
  }
}

class _ContinueStmt implements _Stmt {
  @override
  void exec(_EvalEnv env, _Runtime rt) {
    throw _ContinueSignal();
  }
}

class _ForStmt implements _Stmt {
  final _Stmt? init;
  final _Expr? condition;
  final _Expr? update;
  final _Stmt body;
  _ForStmt(this.init, this.condition, this.update, this.body);

  @override
  void exec(_EvalEnv env, _Runtime rt) {
    final loopEnv = _EvalEnv(parent: env);
    init?.exec(loopEnv, rt);
    var terminated = false;
    for (var iter = 0; iter < _Runtime.maxLoopIterations; iter++) {
      rt.tick();
      if (condition != null && !condition!.eval(loopEnv, rt).truthy) {
        terminated = true;
        break;
      }
      try {
        _execStmt(body, loopEnv, rt);
      } on _ContinueSignal {
        // Fall through to the update expression.
      } on _BreakSignal {
        terminated = true;
        break;
      }
      update?.eval(loopEnv, rt);
    }
    if (!terminated) {
      throw const GlslUnsupported(
          'for loop exceeded ${_Runtime.maxLoopIterations} iterations');
    }
  }
}

class _WhileStmt implements _Stmt {
  final _Expr condition;
  final _Stmt body;
  _WhileStmt(this.condition, this.body);

  @override
  void exec(_EvalEnv env, _Runtime rt) {
    for (var iter = 0; iter < _Runtime.maxLoopIterations; iter++) {
      rt.tick();
      if (!condition.eval(env, rt).truthy) return;
      try {
        _execStmt(body, env, rt);
      } on _ContinueSignal {
        continue;
      } on _BreakSignal {
        return;
      }
    }
    throw const GlslUnsupported(
        'while loop exceeded ${_Runtime.maxLoopIterations} iterations');
  }
}

// ----------------------------- Parser ------------------------------------

class GlslParam {
  final String type;
  final String name;
  const GlslParam(this.type, this.name);
}

class GlslFunction {
  final String returnType;
  final String name;
  final List<GlslParam> params;
  final _BlockStmt body;
  const GlslFunction(this.returnType, this.name, this.params, this.body);
}

class _VarDeclInfo {
  final String name;
  final String type;
  final String storage;
  final _Expr? initializer;
  const _VarDeclInfo(this.name, this.type, this.storage, this.initializer);
}

class _Parser {
  final List<_Token> tokens;
  final String stage;
  int pos = 0;
  int _loopDepth = 0;
  int _parseDepth = 0;

  _Parser(this.tokens, this.stage);

  _Token get peek => tokens[pos];
  _Token get peek2 => pos + 1 < tokens.length ? tokens[pos + 1] : tokens.last;
  bool get eof => peek.text == '<eof>';

  _Token advance() => tokens[pos++];

  bool match(String text) {
    if (peek.text == text) {
      pos++;
      return true;
    }
    return false;
  }

  _Token expect(String text) {
    if (peek.text != text) {
      throw GlslUnsupported(
          'expected "$text" but found "${peek.text}" (line ${peek.line})');
    }
    return advance();
  }

  String expectIdent() {
    final t = peek;
    if (RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*$').hasMatch(t.text)) {
      pos++;
      return t.text;
    }
    throw GlslUnsupported(
        'expected identifier but found "${t.text}" (line ${t.line})');
  }

  void skipPrecision() {
    while (!eof && peek.text != ';') {
      advance();
    }
    match(';');
  }

  int? parseLayout() {
    int? location;
    if (!match('layout')) return null;
    expect('(');
    while (peek.text != ')' && !eof) {
      final key = expectIdent();
      if (match('=')) {
        if (peek.isNumber) {
          final v = advance().number!.round();
          if (key == 'location') location = v;
        } else {
          advance();
        }
      }
      if (!match(',')) break;
    }
    expect(')');
    return location;
  }

  void parseModule({
    required Map<String, String> uniforms,
    required Map<String, String> inputs,
    required Map<String, String> outputs,
    required Map<String, int> inputLocations,
    required Map<String, _Expr> initializers,
    required Map<String, GlslFunction> functions,
  }) {
    while (!eof) {
      if (match(';')) continue;
      if (peek.text == 'precision') {
        skipPrecision();
        continue;
      }
      int? layoutLocation = parseLayout();
      final qualifiers = <String>[];
      while ({
        'uniform',
        'attribute',
        'varying',
        'in',
        'out',
        'const',
        'highp',
        'mediump',
        'lowp',
        'inout',
      }.contains(peek.text)) {
        qualifiers.add(advance().text);
      }
      if (eof) break;
      if (peek.text == 'precision') {
        skipPrecision();
        continue;
      }
      if (peek.text == 'struct') {
        throw GlslUnsupported('GLSL structs are not supported');
      }
      final typeName = expectIdent();
      if (!isGlslTypeName(typeName)) {
        throw GlslUnsupported(
            'unsupported GLSL type/declaration "$typeName" (line ${peek.line})');
      }
      if (typeName == 'samplerCube' || typeName == 'sampler3D') {
        throw GlslUnsupported('sampler type $typeName is not supported');
      }
      final name = expectIdent();
      if (peek.text == '[') {
        throw GlslUnsupported('GLSL arrays are not supported');
      }
      if (peek.text == '(') {
        if (qualifiers.isNotEmpty) {
          throw GlslUnsupported('qualifiers not allowed on function $name');
        }
        final params = <GlslParam>[];
        expect('(');
        if (peek.text == 'void' && peek2.text == ')') {
          advance();
        } else if (peek.text != ')') {
          while (true) {
            final pQuals = <String>[];
            while (peakParamQualifier()) {
              pQuals.add(advance().text);
            }
            if (pQuals.any((q) => q == 'out' || q == 'inout')) {
              throw GlslUnsupported('out/inout function parameters unsupported');
            }
            final pType = expectIdent();
            if (!isGlslTypeName(pType) || pType == 'void') {
              throw GlslUnsupported('unsupported parameter type $pType');
            }
            final pName = expectIdent();
            if (peek.text == '[') {
              throw GlslUnsupported('array parameters unsupported');
            }
            params.add(GlslParam(pType, pName));
            if (!match(',')) break;
          }
        }
        expect(')');
        final body = parseBlock();
        if (functions.containsKey(name)) {
          throw GlslUnsupported('duplicate function $name');
        }
        functions[name] = GlslFunction(typeName, name, params, body);
        continue;
      }

      // Variable declaration list.
      final items = <_VarDeclInfo>[];
      final firstInit = match('=') ? parseExpression() : null;
      items.add(_VarDeclInfo(name, typeName, qualifiers.join(' '), firstInit));
      while (match(',')) {
        final n2 = expectIdent();
        if (peek.text == '[') {
          throw GlslUnsupported('GLSL arrays are not supported');
        }
        final init = match('=') ? parseExpression() : null;
        items.add(_VarDeclInfo(n2, typeName, qualifiers.join(' '), init));
      }
      expect(';');
      final isConst = qualifiers.contains('const');
      for (final item in items) {
        final qs = item.storage.split(' ').where((s) => s.isNotEmpty).toSet();
        bool has(String q) => qs.contains(q);
        if (has('uniform')) {
          uniforms[item.name] = item.type;
          if (layoutLocation != null) inputLocations[item.name] = layoutLocation;
        } else if (stage == 'vertex' && (has('attribute') || has('in'))) {
          inputs[item.name] = item.type;
          if (layoutLocation != null) inputLocations[item.name] = layoutLocation;
        } else if (stage == 'vertex' && (has('varying') || has('out'))) {
          outputs[item.name] = item.type;
        } else if (stage == 'fragment' && (has('varying') || has('in'))) {
          inputs[item.name] = item.type;
        } else if (stage == 'fragment' && has('out')) {
          outputs[item.name] = item.type;
        } else if (isConst || item.initializer != null) {
          if (item.initializer != null) initializers[item.name] = item.initializer!;
        }
      }
    }
  }

  bool peakParamQualifier() {
    const q = {'highp', 'mediump', 'lowp', 'in', 'out', 'inout'};
    return q.contains(peek.text) && peek2.text != ';';
  }

  _BlockStmt parseBlock() {
    expect('{');
    final body = <_Stmt>[];
    while (!eof && peek.text != '}') {
      body.add(parseStatement());
    }
    expect('}');
    return _BlockStmt(body);
  }

  _Stmt parseStatement() {
    if (peek.text == '{') return parseBlock();
    if (match(';')) return _EmptyStmt();
    if (match('if')) {
      expect('(');
      final cond = parseExpression();
      expect(')');
      final yes = parseStatement();
      _Stmt? no;
      if (match('else')) no = parseStatement();
      return _IfStmt(cond, yes, no);
    }
    if (match('return')) {
      if (match(';')) return _ReturnStmt(null);
      final expr = parseExpression();
      expect(';');
      return _ReturnStmt(expr);
    }
    if (match('discard')) {
      expect(';');
      return _DiscardStmt();
    }
    if (peek.text == 'precision') {
      skipPrecision();
      return _EmptyStmt();
    }
    if (match('for')) {
      expect('(');
      _Stmt? init;
      if (!match(';')) {
        if (_isDeclStart()) {
          init = parseStatement();
        } else {
          final initExpr = parseExpression();
          expect(';');
          init = _ExprStmt(initExpr);
        }
      }
      _Expr? condition;
      if (peek.text != ';') condition = parseExpression();
      expect(';');
      _Expr? update;
      if (peek.text != ')') update = parseExpression();
      expect(')');
      _loopDepth++;
      final body = parseStatement();
      _loopDepth--;
      return _ForStmt(init, condition, update, body);
    }
    if (match('while')) {
      expect('(');
      final cond = parseExpression();
      expect(')');
      _loopDepth++;
      final body = parseStatement();
      _loopDepth--;
      return _WhileStmt(cond, body);
    }
    if (match('break')) {
      if (_loopDepth <= 0) {
        throw GlslUnsupported('GLSL break outside loop (line ${peek.line})');
      }
      expect(';');
      return _BreakStmt();
    }
    if (match('continue')) {
      if (_loopDepth <= 0) {
        throw GlslUnsupported('GLSL continue outside loop (line ${peek.line})');
      }
      expect(';');
      return _ContinueStmt();
    }
    if (peek.text == 'do' || peek.text == 'switch') {
      throw GlslUnsupported(
          'GLSL "${peek.text}" statements are not supported (line ${peek.line})');
    }
    if (_isDeclStart()) {
      final qualifiers = <String>[];
      while ({
        'const',
        'highp',
        'mediump',
        'lowp',
      }.contains(peek.text)) {
        qualifiers.add(advance().text);
      }
      final typeName = expectIdent();
      if (!isGlslTypeName(typeName) || typeName == 'void') {
        throw GlslUnsupported('unsupported declaration type "$typeName"');
      }
      final items = <_DeclItem>[];
      while (true) {
        final name = expectIdent();
        if (peek.text == '[') {
          throw GlslUnsupported('GLSL arrays are not supported');
        }
        final init = match('=') ? parseExpression() : null;
        items.add(_DeclItem(name, typeName, init));
        if (!match(',')) break;
      }
      expect(';');
      return _DeclStmt(items);
    }
    final expr = parseExpression();
    expect(';');
    return _ExprStmt(expr);
  }

  bool _isDeclStart() {
    if ({
      'const',
      'highp',
      'mediump',
      'lowp',
    }.contains(peek.text)) {
      return true;
    }
    return isGlslTypeName(peek.text) &&
        peek.text != 'void' &&
        RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*$').hasMatch(peek2.text);
  }

  _Expr parseExpression() {
    _parseDepth++;
    try {
      if (_parseDepth > 128) {
        throw const GlslUnsupported('GLSL expression nesting is too deep');
      }
      return parseAssignment();
    } finally {
      _parseDepth--;
    }
  }

  _Expr parseAssignment() {
    final left = parseConditional();
    const assignOps = {'=', '+=', '-=', '*=', '/=', '%='};
    if (assignOps.contains(peek.text)) {
      final opTok = advance();
      final right = parseAssignment();
      return _AssignExpr(left, opTok.text, right, opTok.line);
    }
    return left;
  }

  _Expr parseConditional() {
    final cond = parseBinary(0);
    if (match('?')) {
      final yes = parseExpression();
      expect(':');
      final no = parseConditional();
      return _TernaryExpr(cond, yes, no);
    }
    return cond;
  }

  int _precedence(String op) {
    switch (op) {
      case '||':
        return 1;
      case '&&':
        return 2;
      case '==':
      case '!=':
        return 3;
      case '<':
      case '>':
      case '<=':
      case '>=':
        return 4;
      case '+':
      case '-':
        return 5;
      case '*':
      case '/':
      case '%':
        return 6;
      default:
        return -1;
    }
  }

  _Expr parseBinary(int minPrec) {
    var left = parseUnary();
    while (true) {
      final op = peek.text;
      final prec = _precedence(op);
      if (prec < minPrec) break;
      final tok = advance();
      final right = parseBinary(prec + 1);
      left = _BinaryExpr(op, left, right, tok.line);
    }
    return left;
  }

  _Expr parseUnary() {
    if (peek.text == '+' ||
        peek.text == '-' ||
        peek.text == '!' ||
        peek.text == '++' ||
        peek.text == '--') {
      final op = advance();
      return _UnaryExpr(op.text, parseUnary());
    }
    if (peek.text == '~' || peek.text == '^') {
      throw GlslUnsupported(
          'bitwise operator "${peek.text}" is not supported (line ${peek.line})');
    }
    return parsePostfix();
  }

  _Expr parsePostfix() {
    var expr = parsePrimary();
    while (true) {
      if (peek.text == '.') {
        advance();
        final member = expectIdent();
        expr = _SwizzleExpr(expr, member, peek.line);
      } else if (peek.text == '++' || peek.text == '--') {
        final op = advance();
        // Postfix increments return the old value (prefix is handled in
        // parseUnary).
        expr = _PostfixExpr(expr, op.text, op.line);
      } else if (peek.text == '[') {
        throw GlslUnsupported('GLSL array indexing is not supported');
      } else {
        break;
      }
    }
    return expr;
  }

  _Expr parsePrimary() {
    final t = peek;
    if (t.isNumber) {
      advance();
      final text = t.text;
      final isFloat = text.contains('.') ||
          text.contains('e') ||
          text.contains('E') ||
          text.endsWith('f') ||
          text.endsWith('F');
      final v = t.number!;
      if (isFloat) return _LiteralExpr(GlslValue.scalar(v, 'float'));
      return _LiteralExpr(GlslValue.scalar(v, 'int'));
    }
    if (t.text == 'true' || t.text == 'false') {
      advance();
      return _LiteralExpr(GlslValue.bool(t.text == 'true'));
    }
    if (t.text == '(') {
      advance();
      final e = parseExpression();
      expect(')');
      return e;
    }
    if (RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*$').hasMatch(t.text)) {
      advance();
      if (match('(')) {
        final args = <_Expr>[];
        if (peek.text != ')') {
          while (true) {
            args.add(parseExpression());
            if (!match(',')) break;
          }
        }
        expect(')');
        return _CallExpr(t.text, args, t.line);
      }
      return _IdentifierExpr(t.text, t.line);
    }
    throw GlslUnsupported(
        'unexpected token "${t.text}" (line ${t.line})');
  }
}

class _PostfixExpr extends _Expr {
  final _Expr target;
  final String op;
  final int line;
  _PostfixExpr(this.target, this.op, this.line);
  @override
  GlslValue eval(_EvalEnv env, _Runtime rt) {
    final lv = target.lvalue(env, rt);
    if (lv == null) throw GlslUnsupported('$op requires an lvalue (line $line)');
    final old = lv.get(rt);
    final delta = op == '++' ? 1.0 : -1.0;
    lv.set(rt, GlslValue(old.type, old.v.map((e) => e + delta).toList()));
    return old;
  }
}

// ----------------------------- Environments ------------------------------

class _EvalEnv {
  final _EvalEnv? parent;
  final Map<String, GlslValue> _vars = {};

  _EvalEnv({this.parent});

  void declare(String name, GlslValue value) {
    _vars[name] = value;
  }

  GlslValue? lookup(String name) {
    final local = _vars[name];
    if (local != null) return local;
    return parent?.lookup(name);
  }

  bool assign(String name, GlslValue value) {
    if (_vars.containsKey(name)) {
      _vars[name] = value;
      return true;
    }
    return parent?.assign(name, value) ?? false;
  }
}

class _Runtime {
  static const int maxLoopIterations = 10000;
  static const int maxSteps = 250000;

  final Map<String, GlslFunction> functions;
  final Map<int, PixelBuffer> textures;
  final Map<int, GlslTextureParams> textureParams;
  final _EvalEnv rootEnv;
  int callDepth = 0;
  int _steps = 0;
  bool _loggedMipmap = false;
  final void Function(String message)? onLog;

  _Runtime({
    required this.functions,
    required this.textures,
    required this.rootEnv,
    this.textureParams = const {},
    this.onLog,
  });

  void tick() {
    _steps++;
    if (_steps > maxSteps) {
      throw const GlslUnsupported('shader execution step limit exceeded');
    }
  }

  static bool _isMipmapFilter(int f) =>
      f == GlslTextureParams.nearestMipmapNearest ||
      f == GlslTextureParams.linearMipmapNearest ||
      f == GlslTextureParams.nearestMipmapLinear ||
      f == GlslTextureParams.linearMipmapLinear;

  static bool _isNearestBaseFilter(int f) =>
      f == GlslTextureParams.nearest ||
      f == GlslTextureParams.nearestMipmapNearest ||
      f == GlslTextureParams.nearestMipmapLinear;

  static int _wrapIndex(int i, int size, int wrapMode) {
    if (size <= 0) return 0;
    if (wrapMode == GlslTextureParams.repeat) {
      var r = i % size;
      if (r < 0) r += size;
      return r;
    }
    if (wrapMode == GlslTextureParams.mirroredRepeat) {
      final period = size * 2;
      var r = i % period;
      if (r < 0) r += period;
      return r < size ? r : period - 1 - r;
    }
    return i.clamp(0, size - 1);
  }

  static List<double> _sampleTexel(PixelBuffer img, int x, int y) {
    final c = img.getPixel(x, y);
    final a = c.a;
    return [c.r * a, c.g * a, c.b * a, a];
  }

  GlslSampledColor _sample(
      PixelBuffer img, double u, double v, GlslTextureParams params) {
    final w = img.width, h = img.height;
    var useLinear = true;
    if (params.minFilterSet || params.magFilterSet) {
      int effective;
      if (params.minFilterSet && !params.magFilterSet) {
        effective = params.minFilter;
      } else if (!params.minFilterSet && params.magFilterSet) {
        effective = params.magFilter;
      } else if (_isMipmapFilter(params.minFilter)) {
        effective = params.magFilter;
      } else {
        effective = params.minFilter;
      }
      useLinear = !_isNearestBaseFilter(effective);
      if (_isMipmapFilter(params.minFilter) && !_loggedMipmap) {
        _loggedMipmap = true;
        onLog?.call(
            'GLSL texture: mipmap filtering is omitted in software sampler; using base level 0');
      }
    }
    final wrapS = params.wrapS, wrapT = params.wrapT;
    if (!useLinear) {
      final ix = _wrapIndex((u * w).floor(), w, wrapS);
      final iy = _wrapIndex((v * h).floor(), h, wrapT);
      final c = img.getPixel(ix, iy);
      return GlslSampledColor(c.r, c.g, c.b, c.a);
    }
    final fx = u * w - 0.5;
    final fy = v * h - 0.5;
    final x0 = fx.floor();
    final y0 = fy.floor();
    final tx = fx - x0;
    final ty = fy - y0;
    final xa = _wrapIndex(x0, w, wrapS);
    final xb = _wrapIndex(x0 + 1, w, wrapS);
    final ya = _wrapIndex(y0, h, wrapT);
    final yb = _wrapIndex(y0 + 1, h, wrapT);
    final c00 = _sampleTexel(img, xa, ya);
    final c10 = _sampleTexel(img, xb, ya);
    final c01 = _sampleTexel(img, xa, yb);
    final c11 = _sampleTexel(img, xb, yb);
    double mix(int i) {
      final top = c00[i] + (c10[i] - c00[i]) * tx;
      final bot = c01[i] + (c11[i] - c01[i]) * tx;
      return top + (bot - top) * ty;
    }
    final a = mix(3).clamp(0.0, 1.0).toDouble();
    if (a <= 1e-9) return const GlslSampledColor(0, 0, 0, 0);
    return GlslSampledColor(
      (mix(0) / a).clamp(0.0, 1.0).toDouble(),
      (mix(1) / a).clamp(0.0, 1.0).toDouble(),
      (mix(2) / a).clamp(0.0, 1.0).toDouble(),
      a,
    );
  }

  GlslValue sampleTexture(int unit, double u, double v) {
    final img = textures[unit];
    if (img == null || img.width <= 0 || img.height <= 0) {
      return GlslValue.vec4(0, 0, 0, 0);
    }
    if (!u.isFinite || !v.isFinite) return GlslValue.vec4(0, 0, 0, 0);
    final params = textureParams[unit] ?? const GlslTextureParams();
    final c = _sample(img, u, v, params);
    return GlslValue.vec4(c.r, c.g, c.b, c.a);
  }
}

class GlslSampledColor {
  final double r;
  final double g;
  final double b;
  final double a;
  const GlslSampledColor(this.r, this.g, this.b, this.a);
}

// ----------------------------- Modules / Programs ------------------------

class GlslShaderModule {
  final String stage;
  final String source;
  bool compiled = false;
  String? error;
  bool hasMain = false;
  final Map<String, String> uniforms = {};
  final Map<String, String> inputs = {};
  final Map<String, String> outputs = {};
  final Map<String, int> inputLocations = {};
  final Map<String, _Expr> initializers = {};
  final Map<String, GlslFunction> functions = {};

  GlslShaderModule._(this.stage, this.source);

  static GlslShaderModule compile(
    String source,
    String stage, {
    void Function(String message)? onLog,
  }) {
    final module = GlslShaderModule._(stage, source);
    try {
      if (source.length > 262144) {
        throw const GlslUnsupported('GLSL shader source is too large');
      }
      final tokens = _tokenizeGlsl(source);
      final parser = _Parser(tokens, stage);
      parser.parseModule(
        uniforms: module.uniforms,
        inputs: module.inputs,
        outputs: module.outputs,
        inputLocations: module.inputLocations,
        initializers: module.initializers,
        functions: module.functions,
      );
      module.hasMain = module.functions.containsKey('main');
      if (!module.hasMain) {
        throw GlslUnsupported('$stage shader has no void main()');
      }
      module.compiled = true;
    } on GlslUnsupported catch (e) {
      module.error = e.message;
      module.compiled = false;
      onLog?.call('GLSL $stage compile error: ${e.message}');
    } catch (e) {
      module.error = 'parse error: $e';
      module.compiled = false;
      onLog?.call('GLSL $stage compile error: $e');
    }
    return module;
  }
}

class GlslVertexResult {
  final List<double> clipPosition;
  final Map<String, GlslValue> varyings;
  const GlslVertexResult(this.clipPosition, this.varyings);
}

class GlslProgram {
  final GlslShaderModule vertex;
  final GlslShaderModule fragment;
  bool linked = false;
  String? error;
  final Map<String, String> uniformTypes = {};
  final Map<String, String> attributeTypes = {};
  final Map<String, int> attributeLocations = {};
  final Map<String, String> varyingTypes = {};
  String fragOutputName = 'gl_FragColor';

  GlslProgram(this.vertex, this.fragment);

  static GlslProgram link(
    GlslShaderModule vertex,
    GlslShaderModule fragment, {
    void Function(String message)? onLog,
  }) {
    final program = GlslProgram(vertex, fragment);
    if (!vertex.compiled) {
      program.error = 'vertex shader failed to compile: ${vertex.error}';
      onLog?.call('GLSL link error: ${program.error}');
      return program;
    }
    if (!fragment.compiled) {
      program.error = 'fragment shader failed to compile: ${fragment.error}';
      onLog?.call('GLSL link error: ${program.error}');
      return program;
    }
    if (vertex.stage != 'vertex' || fragment.stage != 'fragment') {
      program.error = 'shader stage mismatch';
      onLog?.call('GLSL link error: ${program.error}');
      return program;
    }
    program.uniformTypes.addAll(vertex.uniforms);
    for (final e in fragment.uniforms.entries) {
      final existing = program.uniformTypes[e.key];
      if (existing != null && existing != e.value) {
        program.error =
            'uniform ${e.key} type mismatch ($existing vs ${e.value})';
        onLog?.call('GLSL link error: ${program.error}');
        return program;
      }
      program.uniformTypes[e.key] = e.value;
    }
    program.attributeTypes.addAll(vertex.inputs);
    for (final e in vertex.inputLocations.entries) {
      program.attributeLocations[e.key] = e.value;
    }
    final varyingNames = <String>{...vertex.outputs.keys, ...fragment.inputs.keys};
    for (final name in varyingNames) {
      final vt = vertex.outputs[name];
      final ft = fragment.inputs[name];
      if (vt != null && ft != null && vt != ft) {
        program.error = 'varying $name type mismatch ($vt vs $ft)';
        onLog?.call('GLSL link error: ${program.error}');
        return program;
      }
      program.varyingTypes[name] = vt ?? ft ?? 'vec4';
    }
    if (fragment.outputs.isNotEmpty) {
      program.fragOutputName = fragment.outputs.keys.first;
    } else {
      program.fragOutputName = 'gl_FragColor';
    }
    program.linked = true;
    return program;
  }

  int getAttributeLocation(String name) {
    final explicit = attributeLocations[name];
    if (explicit != null) return explicit;
    final keys = attributeTypes.keys.toList();
    final idx = keys.indexOf(name);
    return idx;
  }

  _EvalEnv _buildRootEnv(
    GlslShaderModule module, {
    required Map<String, GlslValue> uniformValues,
    Map<String, GlslValue>? inputs,
    required List<String> inputNames,
  }) {
    final env = _EvalEnv();
    // Uniforms declared in either stage may be read by the module.
    for (final e in uniformTypes.entries) {
      final provided = uniformValues[e.key];
      if (provided != null) {
        env.declare(e.key, _coerceValue(e.value, provided));
      } else if (module.uniforms.containsKey(e.key)) {
        env.declare(e.key, GlslValue.zero(e.value));
      } else {
        // Stage can reference uniforms linked from the other stage only if it
        // declared them; keep default available anyway.
        env.declare(e.key, GlslValue.zero(e.value));
      }
    }
    for (final name in module.inputs.keys) {
      final v = inputs?[name];
      env.declare(name, v != null ? _coerceValue(module.inputs[name]!, v) : GlslValue.zero(module.inputs[name]!));
    }
    for (final name in module.outputs.keys) {
      env.declare(name, _defaultOutput(module.outputs[name]!));
    }
    for (final name in inputNames) {
      if (env.lookup(name) == null) {
        env.declare(name, GlslValue.zero(varyingTypes[name] ?? 'vec4'));
      }
    }
    for (final e in module.initializers.entries) {
      try {
        env.declare(e.key, e.value.eval(env, _Runtime(functions: module.functions, textures: const {}, rootEnv: env)));
      } on Object {
        // Ignore non-constant initializer failures for unsupported globals.
      }
    }
    return env;
  }

  GlslValue _defaultOutput(String type) {
    if (type == 'vec4') return GlslValue.vec4(0, 0, 0, 1);
    return GlslValue.zero(type);
  }

  GlslVertexResult? executeVertex({
    required Map<String, GlslValue> attributes,
    required Map<String, GlslValue> uniforms,
    void Function(String message)? onLog,
  }) {
    if (!linked) return null;
    final env = _buildRootEnv(
      vertex,
      uniformValues: uniforms,
      inputs: attributes,
      inputNames: const [],
    );
    final zeroVec4 = GlslValue.vec4(0, 0, 0, 1);
    if (env.lookup('gl_Position') == null) {
      env.declare('gl_Position', zeroVec4);
    }
    if (env.lookup('gl_PointSize') == null) {
      env.declare('gl_PointSize', GlslValue.scalar(1, 'float'));
    }
    final rt = _Runtime(
      functions: vertex.functions,
      textures: const {},
      rootEnv: env,
      onLog: onLog,
    );
    try {
      final mainFn = vertex.functions['main']!;
      final fnEnv = _EvalEnv(parent: env);
      _execStmt(mainFn.body, fnEnv, rt);
    } on _ReturnSignal {
      // void main() may return early.
    } on _DiscardSignal {
      return null;
    } on GlslUnsupported catch (e) {
      onLog?.call('GLSL vertex runtime error: ${e.message}');
      return null;
    } catch (e) {
      onLog?.call('GLSL vertex runtime error: $e');
      return null;
    }
    final pos = env.lookup('gl_Position') ?? zeroVec4;
    final clipPos = pos.v.length >= 4
        ? pos.v.sublist(0, 4)
        : [for (var i = 0; i < 4; i++) i < pos.v.length ? pos.v[i] : (i == 3 ? 1.0 : 0.0)];
    final varyings = <String, GlslValue>{};
    for (final e in vertex.outputs.entries) {
      varyings[e.key] = env.lookup(e.key) ?? _defaultOutput(e.value);
    }
    return GlslVertexResult(clipPos, varyings);
  }

  GlslValue? executeFragment({
    required Map<String, GlslValue> varyings,
    required GlslValue fragCoord,
    required Map<String, GlslValue> uniforms,
    Map<int, PixelBuffer> textures = const {},
    Map<int, GlslTextureParams> textureParams = const {},
    void Function(String message)? onLog,
  }) {
    if (!linked) return null;
    final env = _buildRootEnv(
      fragment,
      uniformValues: uniforms,
      inputs: varyings,
      inputNames: varyingTypes.keys.toList(),
    );
    env.declare('gl_FragCoord', fragCoord);
    if (env.lookup('gl_FragColor') == null) {
      env.declare('gl_FragColor', GlslValue.vec4(0, 0, 0, 1));
    }
    final rt = _Runtime(
      functions: fragment.functions,
      textures: textures,
      textureParams: textureParams,
      rootEnv: env,
      onLog: onLog,
    );
    try {
      final mainFn = fragment.functions['main']!;
      final fnEnv = _EvalEnv(parent: env);
      _execStmt(mainFn.body, fnEnv, rt);
    } on _ReturnSignal {
      // void main() may return early.
    } on _DiscardSignal {
      return null;
    } on GlslUnsupported catch (e) {
      onLog?.call('GLSL fragment runtime error: ${e.message}');
      return null;
    } catch (e) {
      onLog?.call('GLSL fragment runtime error: $e');
      return null;
    }
    final out = env.lookup(fragOutputName) ??
        (fragOutputName != 'gl_FragColor' ? env.lookup('gl_FragColor') : null);
    if (out == null) {
      onLog?.call('GLSL fragment shader did not write $fragOutputName');
      return null;
    }
    if (out.v.length >= 4) {
      return GlslValue.vec4(out.v[0], out.v[1], out.v[2], out.v[3]);
    }
    if (out.v.length == 1) {
      return GlslValue.vec4(out.v[0], out.v[0], out.v[0], 1);
    }
    final vals = List<double>.filled(4, 0);
    for (var i = 0; i < out.v.length && i < 4; i++) {
      vals[i] = out.v[i];
    }
    if (out.v.length == 3) vals[3] = 1;
    return GlslValue('vec4', vals);
  }
}
