import 'dart:math' as math;

import 'pixel_buffer.dart';

// ---------------------------------------------------------------------------
// Minimal WGSL subset interpreter for the CPU WebGPU surface.
//
// Supported constructs:
//  * @vertex / @fragment entry functions, helper functions, @location(N)
//    inputs/outputs, @builtin(position), @builtin(vertex_index),
//    @builtin(instance_index), @group/@binding declarations (ignored)
//  * module globals: const, override (same as const), var<uniform>,
//    private var, texture_2d<f32> and sampler bindings
//  * lightweight structs (fields with @location/@builtin), member access,
//    struct construction and local var<struct> declarations
//  * statements: let/var/const, assignment (+= -= *= /=), if/else, bounded
//    for/while with break/continue, return, discard, blocks
//  * expressions: scalar/vec/mat constructors, arithmetic, comparisons,
//    logical/ternary operators, swizzles (.xyzw/.rgba/.stpq), indexing,
//    built-ins (abs, min, max, clamp, mix, dot, length, normalize, etc.)
//    and textureSample(texture, sampler, uv)
//
// Arrays, pointers, atomics, derivative built-ins, compute shaders, bitwise
// operators and non-2D textures are rejected with a WgslUnsupported error
// (logged by the owner) rather than crashing. Loops, calls and steps are
// bounded.
// ---------------------------------------------------------------------------

class WgslUnsupported implements Exception {
  final String message;
  const WgslUnsupported(this.message);
  @override
  String toString() => 'WgslUnsupported: $message';
}

class WgslSampler {
  final String filter; // nearest | linear
  final String wrapS; // clamp | repeat | mirror
  final String wrapT;

  const WgslSampler({
    this.filter = 'linear',
    this.wrapS = 'clamp',
    this.wrapT = 'clamp',
  });

  factory WgslSampler.fromMap(Map<dynamic, dynamic> raw) {
    String f(Object? v, String fallback) {
      final s = '${v ?? fallback}'.toLowerCase();
      if (s.contains('nearest')) return 'nearest';
      if (s.contains('linear')) return 'linear';
      return fallback;
    }

    String w(Object? v) {
      final s = '${v ?? 'clamp'}'.toLowerCase();
      if (s.contains('repeat')) return 'repeat';
      if (s.contains('mirror')) return 'mirror';
      return 'clamp';
    }

    return WgslSampler(
      filter: f(raw['filter'] ?? raw['magFilter'] ?? raw['minFilter'], 'linear'),
      wrapS: w(raw['wrapS'] ?? raw['addressModeU']),
      wrapT: w(raw['wrapT'] ?? raw['addressModeV']),
    );
  }
}

class WgslType {
  final String kind; // scalar | vec | mat | struct | texture | sampler | void
  final String base; // f32/i32/u32/bool or struct name
  final int n; // vector width or matrix columns
  final int rows; // matrix rows

  const WgslType._(this.kind, this.base, this.n, this.rows);

  static const f32 = WgslType._('scalar', 'f32', 1, 1);
  static const i32 = WgslType._('scalar', 'i32', 1, 1);
  static const u32 = WgslType._('scalar', 'u32', 1, 1);
  static const boolean = WgslType._('scalar', 'bool', 1, 1);
  static const voidType = WgslType._('void', 'void', 0, 0);
  static const WgslType texture = WgslType._('texture', 'f32', 0, 0);
  static const WgslType sampler = WgslType._('sampler', 'sampler', 0, 0);

  static WgslType scalarFor(String base) {
    switch (base) {
      case 'f32':
        return f32;
      case 'i32':
        return i32;
      case 'u32':
        return u32;
      case 'bool':
        return boolean;
      default:
        return f32;
    }
  }

  const WgslType.vec(this.base, int width)
      : kind = 'vec',
        n = width,
        rows = 1;

  const WgslType.mat(int cols, int rowCount, [this.base = 'f32'])
      : kind = 'mat',
        n = cols,
        rows = rowCount;

  const WgslType.struct(String name)
      : kind = 'struct',
        base = name,
        n = 0,
        rows = 0;

  bool get isScalar => kind == 'scalar';
  bool get isVec => kind == 'vec';
  bool get isMat => kind == 'mat';
  bool get isStruct => kind == 'struct';
  bool get isBool => kind == 'scalar' && base == 'bool';
  bool get isInt => base == 'i32' || base == 'u32';
  bool get isNumeric => kind == 'scalar' && base != 'bool' ||
      kind == 'vec' && base != 'bool' ||
      kind == 'mat';

  int get components =>
      kind == 'mat' ? n * rows : kind == 'vec' ? n : kind == 'scalar' ? 1 : 0;

  String get text {
    switch (kind) {
      case 'vec':
        return 'vec$n<$base>';
      case 'mat':
        return 'mat${n}x$rows<$base>';
      case 'struct':
        return 'struct:$base';
      case 'texture':
        return 'texture_2d<f32>';
      case 'sampler':
        return 'sampler';
      default:
        return base;
    }
  }

  @override
  String toString() => text;

  @override
  bool operator ==(Object other) => other is WgslType && other.text == text;

  @override
  int get hashCode => text.hashCode;
}

class WgslValue {
  final WgslType type;
  final List<double> v;
  final Map<String, WgslValue>? fields;

  WgslValue(this.type, List<double> values)
      : v = values,
        fields = null;

  WgslValue.struct(this.type, Map<String, WgslValue> fieldMap)
      : v = const [],
        fields = fieldMap;

  bool get truthy => v.isNotEmpty && v[0] != 0;
  double get scalar => v.isNotEmpty ? v[0] : 0;

  WgslValue copy() => fields != null
      ? WgslValue.struct(type, {for (final e in fields!.entries) e.key: e.value.copy()})
      : WgslValue(type, List<double>.of(v));
}

class WgslParam {
  final String name;
  final WgslType type;
  final int? location;
  final String? builtin;
  final bool builtinPosition;

  const WgslParam(
    this.name,
    this.type, {
    this.location,
    this.builtin,
    this.builtinPosition = false,
  });
}

class WgslStructField {
  final String name;
  final WgslType type;
  final int? location;
  final String? builtin;
  final bool builtinPosition;

  const WgslStructField(
    this.name,
    this.type, {
    this.location,
    this.builtin,
    this.builtinPosition = false,
  });
}

class WgslStruct {
  final String name;
  final List<WgslStructField> fields;
  const WgslStruct(this.name, this.fields);
}

class WgslVertexOutput {
  final List<double> position;
  final Map<int, WgslValue> locations;
  const WgslVertexOutput(this.position, this.locations);
}

class WgslFragmentOutput {
  final List<double>? color;
  final Map<int, WgslValue> locations;
  final bool discarded;
  const WgslFragmentOutput(
      this.color, this.locations, {this.discarded = false});
}

// ----------------------------- lexer ---------------------------------------

class _Tok {
  final String text;
  final int line;
  const _Tok(this.text, this.line);
  @override
  String toString() => text;
}

List<_Tok> _tokenize(String src) {
  final out = <_Tok>[];
  var i = 0;
  var line = 1;
  const multi = [
    '->',
    '<=',
    '>=',
    '==',
    '!=',
    '&&',
    '||',
    '+=',
    '-=',
    '*=',
    '/=',
    '++',
    '--',
  ];
  while (i < src.length) {
    final c = src[i];
    if (c == '\n') {
      line++;
      i++;
      continue;
    }
    if (c == ' ' || c == '\t' || c == '\r') {
      i++;
      continue;
    }
    if (c == '/' && i + 1 < src.length && src[i + 1] == '/') {
      i += 2;
      while (i < src.length && src[i] != '\n') {
        i++;
      }
      continue;
    }
    if (c == '/' && i + 1 < src.length && src[i + 1] == '*') {
      i += 2;
      var depth = 1;
      while (i < src.length && depth > 0) {
        if (src[i] == '\n') line++;
        if (src.startsWith('/*', i)) {
          depth++;
          i += 2;
        } else if (src.startsWith('*/', i)) {
          depth--;
          i += 2;
        } else {
          i++;
        }
      }
      continue;
    }
    final code = c.codeUnitAt(0);
    final isDigit = code >= 48 && code <= 57;
    if (isDigit || (c == '.' && i + 1 < src.length && _isDigit(src.codeUnitAt(i + 1)))) {
      final start = i;
      while (i < src.length && _isDigit(src.codeUnitAt(i))) {
        i++;
      }
      if (i < src.length && src[i] == '.') {
        i++;
        while (i < src.length && _isDigit(src.codeUnitAt(i))) {
          i++;
        }
      }
      if (i < src.length && (src[i] == 'e' || src[i] == 'E')) {
        final save = i;
        i++;
        if (i < src.length && (src[i] == '+' || src[i] == '-')) i++;
        if (i < src.length && _isDigit(src.codeUnitAt(i))) {
          while (i < src.length && _isDigit(src.codeUnitAt(i))) {
            i++;
          }
        } else {
          i = save;
        }
      }
      if (i < src.length && 'fFiIuU'.contains(src[i])) i++;
      out.add(_Tok(src.substring(start, i), line));
      continue;
    }
    if (_isIdentStart(code)) {
      final start = i;
      i++;
      while (i < src.length && _isIdentPart(src.codeUnitAt(i))) {
        i++;
      }
      out.add(_Tok(src.substring(start, i), line));
      continue;
    }
    var matched = false;
    if (i + 1 < src.length) {
      final two = src.substring(i, i + 2);
      if (multi.contains(two)) {
        out.add(_Tok(two, line));
        i += 2;
        matched = true;
      }
    }
    if (matched) continue;
    if ('+-*/%=<>!&|^~?:;,.(){}[]@'.contains(c)) {
      out.add(_Tok(c, line));
      i++;
      continue;
    }
    throw WgslUnsupported(
        'unexpected character "$c" at line $line');
  }
  return out;
}

bool _isDigit(int c) => c >= 48 && c <= 57;
bool _isIdentStart(int c) =>
    (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95;
bool _isIdentPart(int c) => _isIdentStart(c) || _isDigit(c);

// ----------------------------- AST -----------------------------------------

class _Attr {
  final String name;
  final String args;
  const _Attr(this.name, this.args);
}

class _GlobalDecl {
  final String name;
  final WgslType? type;
  final _Expr? init;
  final bool uniform;
  final bool mutable;
  const _GlobalDecl(this.name, this.type, this.init,
      {required this.uniform, required this.mutable});
}

class _WgslFn {
  final String name;
  final String stage; // vertex | fragment | helper
  final List<WgslParam> params;
  final WgslType returnType;
  final bool returnBuiltinPosition;
  final int? returnLocation;
  final _Stmt body;
  _WgslFn(this.name, this.stage, this.params, this.returnType,
      this.returnBuiltinPosition, this.returnLocation, this.body);
}

abstract class _Stmt {}

class _BlockStmt extends _Stmt {
  final List<_Stmt> body;
  _BlockStmt(this.body);
}

class _VarDeclStmt extends _Stmt {
  final String name;
  final WgslType? type;
  final _Expr? init;
  final bool isConst;
  _VarDeclStmt(this.name, this.type, this.init, this.isConst);
}

class _AssignStmt extends _Stmt {
  final _Expr target;
  final String op; // = += -= *= /= ++ --
  final _Expr? value;
  _AssignStmt(this.target, this.op, this.value);
}

class _ReturnStmt extends _Stmt {
  final _Expr? value;
  _ReturnStmt(this.value);
}

class _IfStmt extends _Stmt {
  final _Expr cond;
  final _Stmt thenBody;
  final _Stmt? elseBody;
  _IfStmt(this.cond, this.thenBody, this.elseBody);
}

class _ForStmt extends _Stmt {
  final _Stmt? init;
  final _Expr? cond;
  final _Stmt? update;
  final _Stmt body;
  _ForStmt(this.init, this.cond, this.update, this.body);
}

class _WhileStmt extends _Stmt {
  final _Expr cond;
  final _Stmt body;
  _WhileStmt(this.cond, this.body);
}

class _BreakStmt extends _Stmt {}
class _ContinueStmt extends _Stmt {}
class _DiscardStmt extends _Stmt {}

class _ExprStmt extends _Stmt {
  final _Expr expr;
  _ExprStmt(this.expr);
}

abstract class _Expr {}

class _LiteralExpr extends _Expr {
  final WgslValue value;
  _LiteralExpr(this.value);
}

class _IdentExpr extends _Expr {
  final String name;
  _IdentExpr(this.name);
}

class _UnaryExpr extends _Expr {
  final String op;
  final _Expr expr;
  _UnaryExpr(this.op, this.expr);
}

class _BinaryExpr extends _Expr {
  final String op;
  final _Expr left;
  final _Expr right;
  _BinaryExpr(this.op, this.left, this.right);
}

class _TernaryExpr extends _Expr {
  final _Expr cond;
  final _Expr a;
  final _Expr b;
  _TernaryExpr(this.cond, this.a, this.b);
}

class _CallExpr extends _Expr {
  final String name;
  final List<_Expr> args;
  final WgslType? ctorType;
  _CallExpr(this.name, this.args, [this.ctorType]);
}

class _MemberExpr extends _Expr {
  final _Expr base;
  final String field;
  _MemberExpr(this.base, this.field);
}

class _IndexExpr extends _Expr {
  final _Expr base;
  final _Expr index;
  _IndexExpr(this.base, this.index);
}

// ----------------------------- parser --------------------------------------

class _Parser {
  final List<_Tok> tokens;
  int pos = 0;
  int _depth = 0;

  final Map<String, WgslType> aliases = {};
  final List<_GlobalDecl> globals = [];
  final Map<String, WgslStruct> structs = {};
  final Map<String, _WgslFn> functions = {};

  _Parser(this.tokens);

  _Tok get peek => tokens[pos];
  bool get atEnd => pos >= tokens.length;
  _Tok next() => tokens[pos++];
  bool isText(String t) => !atEnd && tokens[pos].text == t;
  bool match(String t) {
    if (isText(t)) {
      pos++;
      return true;
    }
    return false;
  }

  _Tok expect(String t) {
    if (isText(t)) return next();
    final got = atEnd ? 'end of input' : '"${tokens[pos].text}"';
    final line = atEnd ? (tokens.isEmpty ? 1 : tokens.last.line) : tokens[pos].line;
    throw WgslUnsupported('WGSL parse error at line $line: expected "$t", got $got');
  }

  String expectIdent() {
    if (atEnd) {
      throw const WgslUnsupported('WGSL parse error: unexpected end of input');
    }
    final t = next();
    if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(t.text)) {
      throw WgslUnsupported(
          'WGSL parse error at line ${t.line}: expected identifier, got "${t.text}"');
    }
    return t.text;
  }

  List<_Attr> parseAttrs() {
    final attrs = <_Attr>[];
    while (match('@')) {
      final name = expectIdent();
      var args = '';
      if (match('(')) {
        var depth = 1;
        final parts = <String>[];
        while (!atEnd && depth > 0) {
          final t = next().text;
          if (t == '(') {
            depth++;
          } else if (t == ')') {
            depth--;
            if (depth == 0) break;
          }
          parts.add(t);
        }
        if (depth != 0) {
          throw const WgslUnsupported('WGSL parse error: unterminated attribute arguments');
        }
        args = parts.join();
      }
      attrs.add(_Attr(name, args));
    }
    return attrs;
  }

  int? _attrLocation(List<_Attr> attrs) {
    for (final a in attrs) {
      if (a.name == 'location') {
        final v = int.tryParse(a.args.replaceAll(RegExp(r'[^0-9-]'), ''));
        if (v == null) {
          throw WgslUnsupported('WGSL @location requires an integer, got "${a.args}"');
        }
        return v;
      }
    }
    return null;
  }

  String? _attrBuiltin(List<_Attr> attrs) {
    for (final a in attrs) {
      if (a.name == 'builtin') {
        return a.args.replaceAll(RegExp(r'[^A-Za-z0-9_]'), '');
      }
    }
    return null;
  }

  WgslType parseType() {
    if (atEnd) {
      throw const WgslUnsupported('WGSL parse error: expected type at end of input');
    }
    final tok = next();
    final name = tok.text;
    if (aliases.containsKey(name)) return aliases[name]!;
    if (name == 'array') {
      throw const WgslUnsupported('WGSL arrays are not supported');
    }
    if (name == 'ptr' || name == 'atomic') {
      throw WgslUnsupported('WGSL $name types are not supported');
    }
    if (name == 'void') return WgslType.voidType;
    if (name == 'bool') return WgslType.boolean;
    if (name == 'f32') return WgslType.f32;
    if (name == 'f16') {
      throw const WgslUnsupported('WGSL f16 is not supported');
    }
    if (name == 'i32') return WgslType.i32;
    if (name == 'u32') return WgslType.u32;
    if (name == 'sampler') {
      if (match('<')) {
        throw const WgslUnsupported('WGSL sampler comparison is not supported');
      }
      return WgslType.sampler;
    }
    if (name == 'sampler_comparison') {
      throw const WgslUnsupported('WGSL sampler_comparison is not supported');
    }
    if (name == 'texture_2d') {
      if (match('<')) {
        parseType();
        expect('>');
      }
      return WgslType.texture;
    }
    if (name.startsWith('texture_')) {
      throw WgslUnsupported('WGSL $name is not supported (only texture_2d<f32>)');
    }
    final vecMatch = RegExp(r'^vec([234])([fiu]?)$').firstMatch(name);
    if (vecMatch != null) {
      final width = int.parse(vecMatch.group(1)!);
      final suffix = vecMatch.group(2)!;
      String base;
      if (suffix.isNotEmpty) {
        base = suffix == 'f' ? 'f32' : suffix == 'i' ? 'i32' : 'u32';
      } else {
        expect('<');
        final bt = expectIdent();
        expect('>');
        if (bt == 'f32') {
          base = 'f32';
        } else if (bt == 'i32') {
          base = 'i32';
        } else if (bt == 'u32') {
          base = 'u32';
        } else if (bt == 'bool') {
          base = 'bool';
        } else {
          throw WgslUnsupported('WGSL unsupported vector element type "$bt"');
        }
      }
      if (positionsValid(width)) return WgslType.vec(base, width);
      throw const WgslUnsupported('WGSL vector width must be 2, 3 or 4');
    }
    final matMatch = RegExp(r'^mat([234])x([234])([fiu]?)$').firstMatch(name);
    if (matMatch != null) {
      final cols = int.parse(matMatch.group(1)!);
      final rows = int.parse(matMatch.group(2)!);
      final suffix = matMatch.group(3)!;
      if (suffix.isNotEmpty) {
        if (suffix != 'f') {
          throw const WgslUnsupported('WGSL only f32 matrices are supported');
        }
      } else {
        expect('<');
        final bt = expectIdent();
        expect('>');
        if (bt != 'f32') {
          throw WgslUnsupported('WGSL only f32 matrices are supported, got "$bt"');
        }
      }
      return WgslType.mat(cols, rows);
    }
    if (structs.containsKey(name)) return WgslType.struct(name);
    throw WgslUnsupported('WGSL unsupported type "$name" at line ${tok.line}');
  }

  bool positionsValid(int width) => width >= 2 && width <= 4;

  void parseModule() {
    while (!atEnd) {
      final attrs = parseAttrs();
      if (atEnd) break;
      final t = peek.text;
      if (t == 'struct') {
        parseStruct();
      } else if (t == 'fn') {
        parseFn(attrs);
      } else if (t == 'const' || t == 'override') {
        parseGlobalConst();
      } else if (t == 'var') {
        parseGlobalVar(attrs);
      } else if (t == 'alias') {
        next();
        final name = expectIdent();
        expect('=');
        final type = parseType();
        expect(';');
        aliases[name] = type;
      } else if (t == ';') {
        next();
      } else {
        final tok = peek;
        throw WgslUnsupported(
            'WGSL unsupported top-level construct "${tok.text}" at line ${tok.line}');
      }
    }
  }

  void parseStruct() {
    expect('struct');
    final name = expectIdent();
    expect('{');
    final fields = <WgslStructField>[];
    final seen = <String>{};
    while (!atEnd && !isText('}')) {
      final attrs = parseAttrs();
      if (isText('}')) break;
      final fname = expectIdent();
      if (!seen.add(fname)) {
        throw WgslUnsupported('WGSL struct $name has duplicate field "$fname"');
      }
      expect(':');
      final type = parseType();
      if (type.kind == 'void' || type.kind == 'texture' || type.kind == 'sampler') {
        throw WgslUnsupported(
            'WGSL struct field "$fname" has unsupported type ${type.text}');
      }
      final builtin = _attrBuiltin(attrs);
      fields.add(WgslStructField(
        fname,
        type,
        location: _attrLocation(attrs),
        builtin: builtin,
        builtinPosition: builtin == 'position',
      ));
      if (!match(',')) {
        // WGSL requires commas between members; tolerate missing trailing one.
        if (!isText('}')) {
          expect(',');
        }
      }
    }
    expect('}');
    match(';');
    structs[name] = WgslStruct(name, fields);
  }

  void parseGlobalConst() {
    next(); // const / override
    final name = expectIdent();
    WgslType? type;
    if (match(':')) type = parseType();
    _Expr? init;
    if (match('=')) init = parseExpr();
    expect(';');
    globals.add(_GlobalDecl(name, type, init, uniform: false, mutable: false));
  }

  void parseGlobalVar(List<_Attr> attrs) {
    expect('var');
    final mods = <String>[];
    if (match('<')) {
      while (!atEnd && !isText('>')) {
        mods.add(next().text);
      }
      expect('>');
    }
    if (mods.contains('storage') ||
        mods.contains('workgroup') ||
        mods.contains('push_constant')) {
      throw WgslUnsupported(
          'WGSL var<${mods.join(',')}> is not supported');
    }
    final name = expectIdent();
    expect(':');
    final type = parseType();
    _Expr? init;
    if (match('=')) init = parseExpr();
    expect(';');
    final uniform = mods.contains('uniform') ||
        type.kind == 'texture' ||
        type.kind == 'sampler';
    if (type.kind == 'texture' || type.kind == 'sampler') {
      globals.add(_GlobalDecl(name, type, null, uniform: false, mutable: false));
    } else {
      globals.add(_GlobalDecl(name, type, init,
          uniform: uniform, mutable: true));
    }
    // attrs are ignored (binding/group accepted)
    attrs.length;
  }

  void parseFn(List<_Attr> attrs) {
    expect('fn');
    final name = expectIdent();
    String stage = 'helper';
    for (final a in attrs) {
      if (a.name == 'vertex') stage = 'vertex';
      if (a.name == 'fragment') stage = 'fragment';
      if (a.name == 'compute') {
        throw const WgslUnsupported('WGSL compute shaders are not supported');
      }
    }
    expect('(');
    final params = <WgslParam>[];
    if (!isText(')')) {
      while (true) {
        final pattrs = parseAttrs();
        final pname = expectIdent();
        expect(':');
        final ptype = parseType();
        if (ptype.kind == 'void') {
          throw const WgslUnsupported('WGSL parameter cannot be void');
        }
        final builtin = _attrBuiltin(pattrs);
        params.add(WgslParam(
          pname,
          ptype,
          location: _attrLocation(pattrs),
          builtin: builtin,
          builtinPosition: builtin == 'position',
        ));
        if (!match(',')) break;
      }
    }
    expect(')');
    WgslType retType = WgslType.voidType;
    var retBuiltinPos = false;
    int? retLocation;
    if (match('->')) {
      final rattrs = parseAttrs();
      retBuiltinPos = _attrBuiltin(rattrs) == 'position';
      retLocation = _attrLocation(rattrs);
      retType = parseType();
    }
    if (atEnd || !isText('{')) {
      final tok = atEnd ? tokens.last : peek;
      throw WgslUnsupported(
          'WGSL function "$name" requires a body at line ${tok.line}');
    }
    final body = parseBlock();
    if (functions.containsKey(name)) {
      throw WgslUnsupported('WGSL duplicate function "$name"');
    }
    functions[name] = _WgslFn(name, stage, params, retType, retBuiltinPos,
        retLocation, body);
  }

  _BlockStmt parseBlock() {
    expect('{');
    final stmts = <_Stmt>[];
    while (!atEnd && !isText('}')) {
      stmts.add(parseStmt());
    }
    expect('}');
    return _BlockStmt(stmts);
  }

  _Stmt parseStmt() {
    if (_depth > 128) {
      throw const WgslUnsupported('WGSL nesting depth limit exceeded');
    }
    _depth++;
    try {
      if (isText('{')) return parseBlock();
      if (isText('var') || isText('let') || isText('const')) {
        return parseVarDecl(consumeSemi: true);
      }
      if (isText('return')) {
        next();
        _Expr? value;
        if (!isText(';')) value = parseExpr();
        expect(';');
        return _ReturnStmt(value);
      }
      if (isText('if')) {
        next();
        final cond = parseCondition();
        final thenBody = parseStmt();
        _Stmt? elseBody;
        if (match('else')) {
          elseBody = parseStmt();
        }
        return _IfStmt(cond, thenBody, elseBody);
      }
      if (isText('for')) {
        next();
        expect('(');
        _Stmt? init;
        if (!isText(';')) {
          if (isText('var') || isText('let') || isText('const')) {
            init = parseVarDecl(consumeSemi: true);
          } else {
            init = parseSimpleStmt(consumeSemi: true);
          }
        } else {
          expect(';');
        }
        _Expr? cond;
        if (!isText(';')) cond = parseExpr();
        expect(';');
        _Stmt? update;
        if (!isText(')')) update = parseSimpleStmt(consumeSemi: false);
        expect(')');
        final body = parseStmt();
        return _ForStmt(init, cond, update, body);
      }
      if (isText('while')) {
        next();
        final cond = parseCondition();
        final body = parseStmt();
        return _WhileStmt(cond, body);
      }
      if (isText('break')) {
        next();
        expect(';');
        return _BreakStmt();
      }
      if (isText('continue')) {
        next();
        expect(';');
        return _ContinueStmt();
      }
      if (isText('discard')) {
        next();
        expect(';');
        return _DiscardStmt();
      }
      if (match(';')) return _BlockStmt(const []);
      return parseSimpleStmt(consumeSemi: true);
    } finally {
      _depth--;
    }
  }

  _Expr parseCondition() {
    if (match('(')) {
      final e = parseExpr();
      expect(')');
      return e;
    }
    return parseExpr();
  }

  _Stmt parseSimpleStmt({required bool consumeSemi}) {
    final expr = parseExpr();
    if (isText('=') ||
        isText('+=') ||
        isText('-=') ||
        isText('*=') ||
        isText('/=')) {
      final op = next().text;
      final rhs = parseExpr();
      if (consumeSemi) expect(';');
      return _AssignStmt(expr, op, rhs);
    }
    if (match('++')) {
      if (consumeSemi) expect(';');
      return _AssignStmt(expr, '++', null);
    }
    if (match('--')) {
      if (consumeSemi) expect(';');
      return _AssignStmt(expr, '--', null);
    }
    if (consumeSemi) expect(';');
    return _ExprStmt(expr);
  }

  _Stmt parseVarDecl({required bool consumeSemi}) {
    final kw = next().text;
    final isConst = kw != 'var';
    if (isText('<')) {
      next();
      final mods = <String>[];
      while (!atEnd && !isText('>')) {
        mods.add(next().text);
      }
      expect('>');
      if (mods.contains('storage') || mods.contains('workgroup')) {
        throw WgslUnsupported('WGSL var<${mods.join(',')}> is not supported');
      }
    }
    final name = expectIdent();
    WgslType? type;
    if (match(':')) type = parseType();
    _Expr? init;
    if (match('=')) init = parseExpr();
    if (type == null && init == null) {
      throw WgslUnsupported(
          'WGSL variable "$name" needs a type or initializer');
    }
    if (type != null &&
        (type.kind == 'void' || type.kind == 'texture' || type.kind == 'sampler')) {
      throw WgslUnsupported(
          'WGSL local variable "$name" cannot have type ${type.text}');
    }
    if (consumeSemi) expect(';');
    return _VarDeclStmt(name, type, init, isConst);
  }

  _Expr parseExpr([int minPrec = 0]) {
    var left = parseUnary();
    while (true) {
      final op = _peekBinaryOp();
      if (op == null) break;
      final prec = _precedence(op);
      if (prec < minPrec) break;
      next();
      final right = parseExpr(prec + 1);
      left = _BinaryExpr(op, left, right);
    }
    if (minPrec == 0 && match('?')) {
      final a = parseExpr();
      expect(':');
      final b = parseExpr();
      left = _TernaryExpr(left, a, b);
    }
    return left;
  }

  String? _peekBinaryOp() {
    if (atEnd) return null;
    const ops = {
      '||',
      '&&',
      '==',
      '!=',
      '<',
      '<=',
      '>',
      '>=',
      '+',
      '-',
      '*',
      '/',
      '%',
    };
    final t = peek.text;
    return ops.contains(t) ? t : null;
  }

  int _precedence(String op) {
    if (op == '||') return 1;
    if (op == '&&') return 2;
    if (op == '==' || op == '!=') return 3;
    if (op == '<' || op == '<=' || op == '>' || op == '>=') return 4;
    if (op == '+' || op == '-') return 5;
    if (op == '*' || op == '/' || op == '%') return 6;
    return 0;
  }

  _Expr parseUnary() {
    if (match('-')) return _UnaryExpr('-', parseUnary());
    if (match('!')) return _UnaryExpr('!', parseUnary());
    if (match('+')) return parseUnary();
    if (isText('&') || isText('*')) {
      throw const WgslUnsupported('WGSL pointers are not supported');
    }
    return parsePostfix();
  }

  _Expr parsePostfix() {
    var e = parsePrimary();
    while (true) {
      if (match('.')) {
        final field = expectIdent();
        e = _MemberExpr(e, field);
      } else if (match('[')) {
        final idx = parseExpr();
        expect(']');
        e = _IndexExpr(e, idx);
      } else {
        break;
      }
    }
    return e;
  }

  _Expr parsePrimary() {
    if (atEnd) {
      throw const WgslUnsupported('WGSL parse error: unexpected end of expression');
    }
    final tok = next();
    final text = tok.text;
    if (text == '(') {
      final e = parseExpr();
      expect(')');
      return e;
    }
    if (text == 'true') {
      return _LiteralExpr(WgslValue(WgslType.boolean, [1]));
    }
    if (text == 'false') {
      return _LiteralExpr(WgslValue(WgslType.boolean, [0]));
    }
    final numMatch =
        RegExp(r'^([0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?([fFiIuU]?)$')
            .firstMatch(text);
    if (numMatch != null) {
      final suffix = numMatch.group(2) ?? '';
      var raw = text;
      if (suffix.isNotEmpty) raw = text.substring(0, text.length - 1);
      double value;
      if (raw.contains('.') || raw.contains('e') || raw.contains('E')) {
        value = double.parse(raw);
      } else {
        value = int.parse(raw).toDouble();
      }
      if (suffix == 'f' || suffix == 'F') {
        return _LiteralExpr(WgslValue(WgslType.f32, [value]));
      }
      if (suffix == 'u' || suffix == 'U') {
        return _LiteralExpr(WgslValue(WgslType.u32, [value]));
      }
      if (suffix == 'i' || suffix == 'I') {
        return _LiteralExpr(WgslValue(WgslType.i32, [value]));
      }
      if (raw.contains('.') || raw.contains('e') || raw.contains('E')) {
        return _LiteralExpr(WgslValue(WgslType.f32, [value]));
      }
      return _LiteralExpr(WgslValue(WgslType.i32, [value]));
    }
    if (RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(text)) {
      if (match('(')) {
        final args = <_Expr>[];
        if (!isText(')')) {
          while (true) {
            args.add(parseExpr());
            if (!match(',')) break;
          }
        }
        expect(')');
        return _CallExpr(text, args);
      }
      // Explicit generic constructor: vec3<f32>(...), mat4x4<f32>(...)
      if (isText('<') &&
          RegExp(r'^(vec[234][fiu]?|mat[234]x[234][fiu]?|texture_2d)$')
              .hasMatch(text)) {
        final type = _parseTypeAfterName(text, tok.line);
        expect('(');
        final args = <_Expr>[];
        if (!isText(')')) {
          while (true) {
            args.add(parseExpr());
            if (!match(',')) break;
          }
        }
        expect(')');
        return _CallExpr(type.text, args, type);
      }
      return _IdentExpr(text);
    }
    throw WgslUnsupported(
        'WGSL parse error at line ${tok.line}: unexpected token "$text"');
  }

  WgslType _parseTypeAfterName(String name, int line) {
    final vecMatch = RegExp(r'^vec([234])([fiu]?)$').firstMatch(name);
    if (vecMatch != null) {
      final width = int.parse(vecMatch.group(1)!);
      final suffix = vecMatch.group(2)!;
      if (suffix.isNotEmpty) return WgslType.vec(_baseForSuffix(suffix), width);
      expect('<');
      final bt = expectIdent();
      expect('>');
      return WgslType.vec(_baseForScalarName(bt), width);
    }
    final matMatch = RegExp(r'^mat([234])x([234])([fiu]?)$').firstMatch(name);
    if (matMatch != null) {
      final cols = int.parse(matMatch.group(1)!);
      final rows = int.parse(matMatch.group(2)!);
      final suffix = matMatch.group(3)!;
      if (suffix.isNotEmpty) {
        if (suffix != 'f') {
          throw const WgslUnsupported('WGSL only f32 matrices are supported');
        }
        return WgslType.mat(cols, rows);
      }
      expect('<');
      final bt = expectIdent();
      expect('>');
      if (bt != 'f32') {
        throw WgslUnsupported('WGSL only f32 matrices are supported, got "$bt"');
      }
      return WgslType.mat(cols, rows);
    }
    if (name == 'texture_2d') {
      expect('<');
      parseType();
      expect('>');
      return WgslType.texture;
    }
    throw WgslUnsupported('WGSL unsupported constructor "$name" at line $line');
  }

  String _baseForSuffix(String s) =>
      s == 'f' ? 'f32' : s == 'i' ? 'i32' : 'u32';

  String _baseForScalarName(String s) {
    if (s == 'f32' || s == 'i32' || s == 'u32' || s == 'bool') return s;
    throw WgslUnsupported('WGSL unsupported scalar type "$s"');
  }
}

// ----------------------------- runtime -------------------------------------

class _Env {
  final Map<String, WgslValue> vars = {};
  final _Env? parent;
  _Env([this.parent]);

  WgslValue? lookup(String name) {
    if (vars.containsKey(name)) return vars[name];
    return parent?.lookup(name);
  }

  bool assign(String name, WgslValue value) {
    if (vars.containsKey(name)) {
      vars[name] = value;
      return true;
    }
    return parent?.assign(name, value) ?? false;
  }

  void define(String name, WgslValue value) {
    vars[name] = value;
  }
}

class _Flow {
  final int kind; // 0 normal, 1 break, 2 continue, 3 return
  final WgslValue? value;
  const _Flow(this.kind, [this.value]);
  static const normal = _Flow(0);
  static const brk = _Flow(1);
  static const cont = _Flow(2);
}

class _DiscardSignal implements Exception {}

class _Exec {
  static const int maxSteps = 200000;
  static const int maxLoopIterations = 10000;
  static const int maxCallDepth = 32;

  final WgslShaderModule module;
  final Map<String, WgslValue> uniformValues;
  final PixelBuffer? texture;
  final WgslSampler sampler;
  final _Env root = _Env();
  int steps = 0;
  int callDepth = 0;

  _Exec(this.module, this.uniformValues, this.texture, this.sampler) {
    _initGlobals();
  }

  void tick() {
    steps++;
    if (steps > maxSteps) {
      throw const WgslUnsupported('WGSL execution step limit exceeded');
    }
  }

  WgslValue zero(WgslType t) {
    if (t.kind == 'struct') {
      final def = module.structs[t.base];
      if (def == null) {
        throw WgslUnsupported('WGSL unknown struct ${t.base}');
      }
      return WgslValue.struct(t, {
        for (final f in def.fields) f.name: zero(f.type),
      });
    }
    if (t.kind == 'void' || t.kind == 'texture' || t.kind == 'sampler') {
      return WgslValue(t, const []);
    }
    return WgslValue(t, List<double>.filled(t.components, 0.0));
  }

  WgslValue coerce(WgslValue v, WgslType t) {
    if (t.kind == 'struct') {
      if (v.type == t) return v;
      throw WgslUnsupported(
          'WGSL cannot convert ${v.type.text} to ${t.text}');
    }
    if (t.kind == 'void' || t.kind == 'texture' || t.kind == 'sampler') {
      return v;
    }
    final n = t.components;
    final out = List<double>.filled(n, 0.0);
    if (v.v.length == 1 && n > 1) {
      out.fillRange(0, n, v.v[0]);
    } else {
      for (var i = 0; i < n && i < v.v.length; i++) {
        out[i] = v.v[i];
      }
    }
    for (var i = 0; i < n; i++) {
      out[i] = _castScalar(out[i], t.base);
    }
    return WgslValue(t, out);
  }

  double _castScalar(double v, String base) {
    switch (base) {
      case 'i32':
      case 'u32':
        return v.isFinite ? v.truncateToDouble() : 0.0;
      case 'bool':
        return v != 0 ? 1.0 : 0.0;
      case 'f32':
      default:
        return v.isNaN ? 0.0 : v;
    }
  }

  void _initGlobals() {
    for (final g in module.globalDecls) {
      WgslType type;
      if (g.type != null) {
        type = g.type!;
      } else if (g.init != null) {
        type = eval(g.init!, root).type;
      } else {
        throw WgslUnsupported('WGSL global "${g.name}" needs a type');
      }
      WgslValue value;
      if (g.type?.kind == 'texture' || g.type?.kind == 'sampler') {
        value = WgslValue(type, const []);
      } else if (g.uniform && uniformValues.containsKey(g.name)) {
        value = coerce(uniformValues[g.name]!, type);
      } else if (g.init != null) {
        value = coerce(eval(g.init!, root), type);
      } else {
        value = zero(type);
      }
      root.define(g.name, value);
    }
    for (final e in uniformValues.entries) {
      if (!root.vars.containsKey(e.key)) {
        root.define(e.key, e.value);
      }
    }
  }

  WgslValue execFunction(String name, Map<String, WgslValue> args) {
    final fn = module.functions[name];
    if (fn == null) {
      throw WgslUnsupported('WGSL function "$name" not found');
    }
    return _callFn(fn, args);
  }

  WgslValue _callFn(_WgslFn fn, Map<String, WgslValue> args) {
    callDepth++;
    if (callDepth > maxCallDepth) {
      throw const WgslUnsupported('WGSL call depth limit exceeded');
    }
    try {
      final env = _Env(root);
      for (final p in fn.params) {
        final raw = args[p.name];
        if (raw == null) {
          if (fn.stage == 'vertex' || fn.stage == 'fragment') {
            env.define(p.name, zero(p.type));
          } else {
            throw WgslUnsupported(
                'WGSL function "${fn.name}" missing argument "${p.name}"');
          }
        } else {
          env.define(p.name, coerce(raw, p.type));
        }
      }
      final res = _execStmt(fn.body, env);
      if (res.kind == 3) {
        final v = res.value;
        if (fn.returnType.kind == 'void') {
          return WgslValue(WgslType.voidType, const []);
        }
        if (v == null) {
          throw WgslUnsupported('WGSL function "${fn.name}" returned no value');
        }
        return coerce(v, fn.returnType);
      }
      if (fn.returnType.kind == 'void') {
        return WgslValue(WgslType.voidType, const []);
      }
      throw WgslUnsupported(
          'WGSL function "${fn.name}" ended without returning ${fn.returnType.text}');
    } finally {
      callDepth--;
    }
  }

  _Flow _execStmt(_Stmt stmt, _Env env) {
    tick();
    if (stmt is _BlockStmt) {
      return _execBlock(stmt.body, env);
    }
    if (stmt is _VarDeclStmt) {
      WgslType? type = stmt.type;
      WgslValue? value;
      if (stmt.init != null) {
        value = eval(stmt.init!, env);
      }
      if (type == null) {
        type = value!.type;
      }
      if (value == null) {
        value = zero(type);
      } else {
        value = coerce(value, type);
      }
      env.define(stmt.name, value);
      return _Flow.normal;
    }
    if (stmt is _AssignStmt) {
      if (stmt.op == '++' || stmt.op == '--') {
        final cur = eval(stmt.target, env);
        final one = WgslValue(cur.type, [stmt.op == '++' ? 1.0 : -1.0]);
        final next = _binary('+', cur, coerce(one, cur.type));
        _assign(stmt.target, next, env);
        return _Flow.normal;
      }
      final rhs = eval(stmt.value!, env);
      if (stmt.op == '=') {
        _assign(stmt.target, rhs, env);
      } else {
        final cur = eval(stmt.target, env);
        final op = stmt.op.substring(0, 1);
        _assign(stmt.target, _binary(op, cur, rhs), env);
      }
      return _Flow.normal;
    }
    if (stmt is _ExprStmt) {
      eval(stmt.expr, env);
      return _Flow.normal;
    }
    if (stmt is _ReturnStmt) {
      final v = stmt.value == null ? null : eval(stmt.value!, env);
      return _Flow(3, v);
    }
    if (stmt is _IfStmt) {
      final c = eval(stmt.cond, env);
      if (_truthy(c)) {
        return _execStmt(stmt.thenBody, env);
      } else if (stmt.elseBody != null) {
        return _execStmt(stmt.elseBody!, env);
      }
      return _Flow.normal;
    }
    if (stmt is _ForStmt) {
      final loopEnv = _Env(env);
      if (stmt.init != null) {
        final f = _execStmt(stmt.init!, loopEnv);
        if (f.kind != 0) return f;
      }
      var iterations = 0;
      while (true) {
        tick();
        if (stmt.cond != null && !_truthy(eval(stmt.cond!, loopEnv))) break;
        iterations++;
        if (iterations > maxLoopIterations) {
          throw const WgslUnsupported('WGSL loop iteration limit exceeded');
        }
        final f = _execStmt(stmt.body, loopEnv);
        if (f.kind == 1) break; // break
        if (f.kind == 3) return f;
        if (f.kind != 2) {
          // normal or continue -> run update
        }
        if (stmt.update != null) {
          final uf = _execStmt(stmt.update!, loopEnv);
          if (uf.kind == 1) break;
          if (uf.kind == 3) return uf;
        }
      }
      return _Flow.normal;
    }
    if (stmt is _WhileStmt) {
      var iterations = 0;
      while (true) {
        tick();
        if (!_truthy(eval(stmt.cond, env))) break;
        iterations++;
        if (iterations > maxLoopIterations) {
          throw const WgslUnsupported('WGSL loop iteration limit exceeded');
        }
        final f = _execStmt(stmt.body, env);
        if (f.kind == 1) break;
        if (f.kind == 3) return f;
      }
      return _Flow.normal;
    }
    if (stmt is _BreakStmt) return _Flow.brk;
    if (stmt is _ContinueStmt) return _Flow.cont;
    if (stmt is _DiscardStmt) throw _DiscardSignal();
    return _Flow.normal;
  }

  _Flow _execBlock(List<_Stmt> body, _Env parent) {
    final env = _Env(parent);
    for (final s in body) {
      final f = _execStmt(s, env);
      if (f.kind != 0) return f;
    }
    return _Flow.normal;
  }

  bool _truthy(WgslValue v) {
    if (v.v.isEmpty) return false;
    if (v.type.kind == 'vec') {
      for (final x in v.v) {
        if (x != 0) return true;
      }
      return false;
    }
    return v.v[0] != 0;
  }

  WgslValue eval(_Expr e, _Env env) {
    tick();
    if (e is _LiteralExpr) return e.value;
    if (e is _IdentExpr) {
      final v = env.lookup(e.name);
      if (v == null) {
        throw WgslUnsupported('WGSL unknown identifier "${e.name}"');
      }
      return v;
    }
    if (e is _UnaryExpr) {
      final v = eval(e.expr, env);
      if (e.op == '-') {
        return WgslValue(v.type, [for (final x in v.v) -x]);
      }
      if (e.op == '!') {
        return WgslValue(v.type, [for (final x in v.v) x == 0 ? 1.0 : 0.0]);
      }
      throw WgslUnsupported('WGSL unsupported unary operator "${e.op}"');
    }
    if (e is _BinaryExpr) {
      final a = eval(e.left, env);
      if (e.op == '&&') {
        if (!_truthy(a)) return WgslValue(WgslType.boolean, [0]);
        final b = eval(e.right, env);
        return WgslValue(WgslType.boolean, [_truthy(b) ? 1.0 : 0.0]);
      }
      if (e.op == '||') {
        if (_truthy(a)) return WgslValue(WgslType.boolean, [1]);
        final b = eval(e.right, env);
        return WgslValue(WgslType.boolean, [_truthy(b) ? 1.0 : 0.0]);
      }
      final b = eval(e.right, env);
      return _binary(e.op, a, b);
    }
    if (e is _TernaryExpr) {
      final c = eval(e.cond, env);
      return _truthy(c) ? eval(e.a, env) : eval(e.b, env);
    }
    if (e is _CallExpr) {
      final args = [for (final a in e.args) eval(a, env)];
      return evalCall(e.name, args, e.ctorType);
    }
    if (e is _MemberExpr) {
      final base = eval(e.base, env);
      return _member(base, e.field);
    }
    if (e is _IndexExpr) {
      final base = eval(e.base, env);
      final idxV = eval(e.index, env);
      final idx = idxV.scalar.truncate();
      if (base.type.kind == 'vec') {
        if (idx < 0 || idx >= base.v.length) {
          throw WgslUnsupported('WGSL vector index $idx out of range');
        }
        return WgslValue(WgslType.scalarFor(base.type.base), [base.v[idx]]);
      }
      if (base.type.kind == 'mat') {
        if (idx < 0 || idx >= base.type.n) {
          throw WgslUnsupported('WGSL matrix index $idx out of range');
        }
        final col = <double>[];
        for (var r = 0; r < base.type.rows; r++) {
          col.add(base.v[idx * base.type.rows + r]);
        }
        return WgslValue(WgslType.vec(base.type.base, base.type.rows), col);
      }
      throw WgslUnsupported(
          'WGSL indexing is only supported on vectors and matrices');
    }
    throw const WgslUnsupported('WGSL unsupported expression');
  }

  WgslValue _member(WgslValue base, String field) {
    if (base.type.kind == 'struct') {
      final v = base.fields?[field];
      if (v == null) {
        throw WgslUnsupported(
            'WGSL struct ${base.type.base} has no field "$field"');
      }
      return v;
    }
    if (base.type.kind == 'vec' || base.type.kind == 'scalar') {
      final sw = _swizzleIndices(field, base.v.length);
      if (sw.length == 1) {
        return WgslValue(WgslType.scalarFor(base.type.base), [base.v[sw[0]]]);
      }
      return WgslValue(WgslType.vec(base.type.base, sw.length),
          [for (final i in sw) base.v[i]]);
    }
    throw WgslUnsupported(
        'WGSL unsupported member ".$field" on ${base.type.text}');
  }

  List<int> _swizzleIndices(String s, int count) {
    if (s.isEmpty || s.length > 4) {
      throw WgslUnsupported('WGSL unsupported swizzle ".$s"');
    }
    const groups = ['xyzw', 'rgba', 'stpq'];
    String? group;
    for (final g in groups) {
      if (g.contains(s[0])) {
        group = g;
        break;
      }
    }
    if (group == null) {
      throw WgslUnsupported('WGSL unsupported swizzle ".$s"');
    }
    final out = <int>[];
    for (final ch in s.split('')) {
      final i = group.indexOf(ch);
      if (i < 0) throw WgslUnsupported('WGSL invalid swizzle ".$s"');
      if (i >= count) {
        throw WgslUnsupported('WGSL swizzle ".$s" out of range for $count components');
      }
      out.add(i);
    }
    return out;
  }

  void _assign(_Expr target, WgslValue value, _Env env) {
    if (target is _IdentExpr) {
      final cur = env.lookup(target.name);
      if (cur == null) {
        throw WgslUnsupported('WGSL assignment to undefined "${target.name}"');
      }
      env.assign(target.name, coerce(value, cur.type));
      return;
    }
    if (target is _MemberExpr) {
      final base = eval(target.base, env);
      if (base.type.kind == 'struct') {
        final field = base.fields![target.field];
        if (field == null) {
          throw WgslUnsupported(
              'WGSL struct ${base.type.base} has no field "${target.field}"');
        }
        base.fields![target.field] = coerce(value, field.type);
        return;
      }
      if (base.type.kind == 'vec' || base.type.kind == 'scalar') {
        final sw = _swizzleIndices(target.field, base.v.length);
        for (var i = 0; i < sw.length; i++) {
          base.v[sw[i]] = i < value.v.length ? value.v[i] : 0.0;
        }
        return;
      }
      throw WgslUnsupported('WGSL unsupported assignment target');
    }
    if (target is _IndexExpr) {
      final base = eval(target.base, env);
      final idx = eval(target.index, env).scalar.truncate();
      if (base.type.kind == 'vec') {
        if (idx < 0 || idx >= base.v.length) {
          throw WgslUnsupported('WGSL vector index $idx out of range');
        }
        base.v[idx] = value.scalar;
        return;
      }
      if (base.type.kind == 'mat') {
        if (idx < 0 || idx >= base.type.n) {
          throw WgslUnsupported('WGSL matrix index $idx out of range');
        }
        for (var r = 0; r < base.type.rows; r++) {
          base.v[idx * base.type.rows + r] =
              r < value.v.length ? value.v[r] : 0.0;
        }
        return;
      }
      throw WgslUnsupported('WGSL unsupported indexed assignment');
    }
    throw const WgslUnsupported('WGSL unsupported assignment target');
  }

  WgslValue evalCall(String name, List<WgslValue> args, WgslType? ctorType) {
    if (ctorType != null) {
      return _construct(ctorType, args);
    }
    // scalar casts
    if (name == 'f32' || name == 'i32' || name == 'u32' || name == 'bool') {
      if (args.isEmpty) {
        throw WgslUnsupported('WGSL $name() requires an argument');
      }
      final base = name;
      final a = args.first;
      if (a.v.length <= 1) {
        return WgslValue(WgslType.scalarFor(base),
            [_castScalar(a.scalar, base)]);
      }
      final t = WgslType.vec(base, a.v.length);
      return WgslValue(t, [for (final x in a.v) _castScalar(x, base)]);
    }
    // vector / matrix constructor aliases without explicit generic
    final vecMatch = RegExp(r'^vec([234])([fiu]?)$').firstMatch(name);
    if (vecMatch != null) {
      final width = int.parse(vecMatch.group(1)!);
      final suffix = vecMatch.group(2)!;
      String base;
      if (suffix.isNotEmpty) {
        base = suffix == 'f' ? 'f32' : suffix == 'i' ? 'i32' : 'u32';
      } else {
        base = _inferBase(args, allowInt: true);
      }
      return _construct(WgslType.vec(base, width), args);
    }
    final matMatch = RegExp(r'^mat([234])x([234])([fiu]?)$').firstMatch(name);
    if (matMatch != null) {
      final cols = int.parse(matMatch.group(1)!);
      final rows = int.parse(matMatch.group(2)!);
      return _construct(WgslType.mat(cols, rows), args);
    }
    if (module.structs.containsKey(name)) {
      return _construct(WgslType.struct(name), args);
    }
    final fn = module.functions[name];
    if (fn != null) {
      if (fn.stage == 'vertex' || fn.stage == 'fragment') {
        throw WgslUnsupported(
            'WGSL entry function "$name" cannot be called directly');
      }
      final map = <String, WgslValue>{};
      for (var i = 0; i < fn.params.length && i < args.length; i++) {
        map[fn.params[i].name] = args[i];
      }
      return _callFn(fn, map);
    }
    return _builtin(name, args);
  }

  String _inferBase(List<WgslValue> args, {bool allowInt = false}) {
    var sawU = false;
    var sawI = false;
    var sawF = false;
    var sawBool = false;
    for (final a in args) {
      final b = a.type.base;
      if (b == 'f32') {
        sawF = true;
      } else if (b == 'u32') {
        sawU = true;
      } else if (b == 'i32') {
        sawI = true;
      } else if (b == 'bool') {
        sawBool = true;
      }
    }
    if (sawF) return 'f32';
    if (sawBool && !allowInt) return 'bool';
    if (sawU && !sawI) return 'u32';
    if (sawI) return 'i32';
    if (sawU) return 'u32';
    return 'f32';
  }

  WgslValue _construct(WgslType type, List<WgslValue> args) {
    if (type.kind == 'struct') {
      final def = module.structs[type.base]!;
      final fields = <String, WgslValue>{};
      for (var i = 0; i < def.fields.length; i++) {
        final f = def.fields[i];
        fields[f.name] =
            i < args.length ? coerce(args[i], f.type) : zero(f.type);
      }
      return WgslValue.struct(type, fields);
    }
    if (type.kind == 'vec') {
      final n = type.n;
      final out = List<double>.filled(n, 0.0);
      if (args.length == 1 && args.first.v.length == 1) {
        out.fillRange(0, n, _castScalar(args.first.scalar, type.base));
      } else {
        final flat = <double>[];
        for (final a in args) {
          flat.addAll(a.v);
        }
        for (var i = 0; i < n && i < flat.length; i++) {
          out[i] = _castScalar(flat[i], type.base);
        }
      }
      return WgslValue(type, out);
    }
    if (type.kind == 'mat') {
      final cols = type.n, rows = type.rows;
      final out = List<double>.filled(cols * rows, 0.0);
      if (args.length == 1) {
        final a = args.first;
        if (a.type.kind == 'mat') {
          final ac = a.type.n, ar = a.type.rows;
          for (var c = 0; c < math.min(cols, ac); c++) {
            for (var r = 0; r < math.min(rows, ar); r++) {
              out[c * rows + r] = a.v[c * ar + r];
            }
          }
          return WgslValue(type, out);
        }
        if (a.v.length == 1) {
          final s = a.scalar;
          for (var c = 0; c < cols; c++) {
            for (var r = 0; r < rows; r++) {
              out[c * rows + r] = c == r ? s : 0.0;
            }
          }
          return WgslValue(type, out);
        }
      }
      final flat = <double>[];
      for (final a in args) {
        flat.addAll(a.v);
      }
      for (var i = 0; i < cols * rows && i < flat.length; i++) {
        out[i] = flat[i];
      }
      return WgslValue(type, out);
    }
    if (type.kind == 'scalar') {
      final a = args.isNotEmpty
          ? args.first
          : WgslValue(type, [0.0]);
      return coerce(a, type);
    }
    if (type.kind == 'void') {
      return WgslValue(WgslType.voidType, const []);
    }
    throw WgslUnsupported('WGSL cannot construct type ${type.text}');
  }

  WgslValue _builtin(String name, List<WgslValue> args) {
    WgslValue unary(double Function(double) f) {
      if (args.length != 1) {
        throw WgslUnsupported('WGSL $name() expects 1 argument');
      }
      final a = args[0];
      return WgslValue(
        a.type.kind == 'bool' ? WgslType.f32 : a.type,
        [for (final x in a.v) f(x)],
      );
    }

    WgslValue binary(double Function(double, double) f, {String? name2}) {
      if (args.length != 2) {
        throw WgslUnsupported('WGSL $name() expects 2 arguments');
      }
      final a = args[0], b = args[1];
      final t = _commonType(a.type, b.type);
      final n = t.components;
      final out = List<double>.filled(n, 0.0);
      for (var i = 0; i < n; i++) {
        final av = _pick(a, i);
        final bv = _pick(b, i);
        out[i] = _castScalar(f(av, bv), t.base);
      }
      return WgslValue(t, out);
    }

    WgslValue ternary(double Function(double, double, double) f, String fn) {
      if (args.length != 3) {
        throw WgslUnsupported('WGSL $fn() expects 3 arguments');
      }
      final a = args[0], b = args[1], c = args[2];
      final t = _commonType(_commonType(a.type, b.type), c.type);
      final n = t.components;
      final out = List<double>.filled(n, 0.0);
      for (var i = 0; i < n; i++) {
        out[i] = _castScalar(
            f(_pick(a, i), _pick(b, i), _pick(c, i)), t.base);
      }
      return WgslValue(t, out);
    }

    switch (name) {
      case 'abs':
        return unary((x) => x.abs());
      case 'floor':
        return unary((x) => x.floorToDouble());
      case 'ceil':
        return unary((x) => x.ceilToDouble());
      case 'round':
        return unary((x) => x.roundToDouble());
      case 'fract':
        return unary((x) => x - x.floorToDouble());
      case 'trunc':
        return unary((x) => x.truncateToDouble());
      case 'sin':
        return unary(math.sin);
      case 'cos':
        return unary(math.cos);
      case 'tan':
        return unary(math.tan);
      case 'asin':
        return unary(math.asin);
      case 'acos':
        return unary(math.acos);
      case 'sqrt':
        return unary(math.sqrt);
      case 'inverseSqrt':
        return unary((x) => 1.0 / math.sqrt(x));
      case 'exp':
        return unary(math.exp);
      case 'exp2':
        return unary((x) => math.pow(2.0, x).toDouble());
      case 'log':
        return unary(math.log);
      case 'log2':
        return unary((x) => math.log(x) / math.ln2);
      case 'sign':
        return unary((x) => x > 0 ? 1.0 : x < 0 ? -1.0 : 0.0);
      case 'saturate':
        return unary((x) => x.clamp(0.0, 1.0).toDouble());
      case 'min':
        return binary(math.min);
      case 'max':
        return binary(math.max);
      case 'pow':
        return binary((a, b) => math.pow(a, b).toDouble());
      case 'atan2':
        return binary(math.atan2);
      case 'step':
        return binary((edge, x) => x >= edge ? 1.0 : 0.0);
      case 'mod':
        return binary((a, b) => a - b * (a / b).floorToDouble());
      case 'clamp':
        return ternary((x, lo, hi) => x.clamp(lo, hi).toDouble(), name);
      case 'mix':
        return ternary((a, b, t) => a + (b - a) * t, name);
      case 'smoothstep':
        return ternary((e0, e1, x) {
          if (e0 == e1) return x < e0 ? 0.0 : 1.0;
          final t = ((x - e0) / (e1 - e0)).clamp(0.0, 1.0).toDouble();
          return t * t * (3 - 2 * t);
        }, name);
      case 'length':
        if (args.length != 1) {
          throw const WgslUnsupported('WGSL length() expects 1 argument');
        }
        var sum = 0.0;
        for (final x in args[0].v) {
          sum += x * x;
        }
        return WgslValue(WgslType.f32, [math.sqrt(sum)]);
      case 'distance':
        if (args.length != 2) {
          throw const WgslUnsupported('WGSL distance() expects 2 arguments');
        }
        var sum = 0.0;
        final n = math.max(args[0].v.length, args[1].v.length);
        for (var i = 0; i < n; i++) {
          final d = _pick(args[0], i) - _pick(args[1], i);
          sum += d * d;
        }
        return WgslValue(WgslType.f32, [math.sqrt(sum)]);
      case 'dot':
        if (args.length != 2) {
          throw const WgslUnsupported('WGSL dot() expects 2 arguments');
        }
        final n = math.max(args[0].v.length, args[1].v.length);
        var sum = 0.0;
        for (var i = 0; i < n; i++) {
          sum += _pick(args[0], i) * _pick(args[1], i);
        }
        return WgslValue(WgslType.f32, [sum]);
      case 'cross':
        if (args.length != 2 ||
            args[0].v.length != 3 ||
            args[1].v.length != 3) {
          throw const WgslUnsupported('WGSL cross() expects two vec3 values');
        }
        final a = args[0].v, b = args[1].v;
        return WgslValue(WgslType.vec('f32', 3), [
          a[1] * b[2] - a[2] * b[1],
          a[2] * b[0] - a[0] * b[2],
          a[0] * b[1] - a[1] * b[0],
        ]);
      case 'normalize':
        if (args.length != 1) {
          throw const WgslUnsupported('WGSL normalize() expects 1 argument');
        }
        var sum = 0.0;
        for (final x in args[0].v) {
          sum += x * x;
        }
        final len = math.sqrt(sum);
        final inv = len > 1e-20 ? 1.0 / len : 0.0;
        return WgslValue(args[0].type, [for (final x in args[0].v) x * inv]);
      case 'reflect':
        if (args.length != 2) {
          throw const WgslUnsupported('WGSL reflect() expects 2 arguments');
        }
        final a = args[0], n = args[1];
        var d = 0.0;
        for (var i = 0; i < a.v.length; i++) {
          d += _pick(a, i) * _pick(n, i);
        }
        return WgslValue(a.type, [
          for (var i = 0; i < a.v.length; i++) _pick(a, i) - 2 * _pick(n, i) * d
        ]);
      case 'select':
        if (args.length != 3) {
          throw const WgslUnsupported('WGSL select() expects 3 arguments');
        }
        final cond = _truthy(args[2]);
        return cond ? args[1] : args[0];
      case 'textureSample':
        if (args.length < 3) {
          throw const WgslUnsupported(
              'WGSL textureSample() expects texture, sampler and uv');
        }
        final uv = args[2];
        return _sampleTexture(uv.v.isNotEmpty ? uv.v[0] : 0.0,
            uv.v.length > 1 ? uv.v[1] : 0.0);
    }
    throw WgslUnsupported('WGSL unsupported function "$name"');
  }

  WgslValue _sampleTexture(double u, double v) {
    final img = texture;
    if (img == null || img.width <= 0 || img.height <= 0) {
      throw const WgslUnsupported(
          'WGSL textureSample() called without a bound texture');
    }
    final w = img.width, h = img.height;
    int wrap(int i, int size, String mode) {
      if (mode == 'repeat') {
        var r = i % size;
        if (r < 0) r += size;
        return r;
      }
      if (mode == 'mirror') {
        final period = size * 2;
        var r = i % period;
        if (r < 0) r += period;
        return r < size ? r : period - 1 - r;
      }
      return i.clamp(0, size - 1);
    }

    if (sampler.filter == 'nearest') {
      final ix = wrap((u * w).floor(), w, sampler.wrapS);
      final iy = wrap((v * h).floor(), h, sampler.wrapT);
      final c = img.getPixel(ix, iy);
      return WgslValue(WgslType.vec('f32', 4), [c.r, c.g, c.b, c.a]);
    }
    final fx = u * w - 0.5;
    final fy = v * h - 0.5;
    final x0 = fx.floor();
    final y0 = fy.floor();
    final tx = fx - x0;
    final ty = fy - y0;
    final xa = wrap(x0, w, sampler.wrapS);
    final xb = wrap(x0 + 1, w, sampler.wrapS);
    final ya = wrap(y0, h, sampler.wrapT);
    final yb = wrap(y0 + 1, h, sampler.wrapT);
    final c00 = img.getPixel(xa, ya);
    final c10 = img.getPixel(xb, ya);
    final c01 = img.getPixel(xa, yb);
    final c11 = img.getPixel(xb, yb);
    double mixc(double a, double b, double c, double d) {
      final top = a + (b - a) * tx;
      final bot = c + (d - c) * tx;
      return top + (bot - top) * ty;
    }

    return WgslValue(WgslType.vec('f32', 4), [
      mixc(c00.r, c10.r, c01.r, c11.r).clamp(0.0, 1.0),
      mixc(c00.g, c10.g, c01.g, c11.g).clamp(0.0, 1.0),
      mixc(c00.b, c10.b, c01.b, c11.b).clamp(0.0, 1.0),
      mixc(c00.a, c10.a, c01.a, c11.a).clamp(0.0, 1.0),
    ]);
  }

  double _pick(WgslValue v, int i) {
    if (v.v.isEmpty) return 0.0;
    if (v.v.length == 1) return v.v[0];
    return v.v[i % v.v.length];
  }

  WgslType _commonType(WgslType a, WgslType b) {
    if (a.kind == 'mat') return a;
    if (b.kind == 'mat') return b;
    final n = math.max(a.kind == 'vec' ? a.n : 1, b.kind == 'vec' ? b.n : 1);
    String base;
    if (a.base == 'f32' || b.base == 'f32') {
      base = 'f32';
    } else if (a.base == 'bool' && b.base == 'bool') {
      base = 'bool';
    } else if (a.base == 'u32' || b.base == 'u32') {
      base = 'u32';
    } else {
      base = 'i32';
    }
    if (n <= 1) return WgslType.scalarFor(base);
    return WgslType.vec(base, n);
  }

  WgslValue _binary(String op, WgslValue a, WgslValue b) {
    // comparisons
    if (op == '==' ||
        op == '!=' ||
        op == '<' ||
        op == '<=' ||
        op == '>' ||
        op == '>=') {
      if (a.type.kind == 'struct' || b.type.kind == 'struct') {
        throw const WgslUnsupported('WGSL cannot compare structs');
      }
      final n = math.max(a.v.length, b.v.length);
      final out = <double>[];
      for (var i = 0; i < n; i++) {
        final x = _pick(a, i), y = _pick(b, i);
        bool r;
        switch (op) {
          case '==':
            r = x == y;
            break;
          case '!=':
            r = x != y;
            break;
          case '<':
            r = x < y;
            break;
          case '<=':
            r = x <= y;
            break;
          case '>':
            r = x > y;
            break;
          default:
            r = x >= y;
            break;
        }
        out.add(r ? 1.0 : 0.0);
      }
      if (n <= 1) return WgslValue(WgslType.boolean, out);
      return WgslValue(WgslType.vec('bool', n), out);
    }
    if (a.type.kind == 'struct' || b.type.kind == 'struct') {
      throw WgslUnsupported('WGSL unsupported operator "$op" on structs');
    }
    // matrix arithmetic
    if (op == '*') {
      if (a.type.kind == 'mat' && b.type.kind == 'mat') {
        final ac = a.type.n, ar = a.type.rows;
        final bc = b.type.n, br = b.type.rows;
        if (ac != br) {
          throw WgslUnsupported(
              'WGSL matrix multiply dimension mismatch ${a.type.text} * ${b.type.text}');
        }
        final out = List<double>.filled(bc * ar, 0.0);
        for (var c = 0; c < bc; c++) {
          for (var r = 0; r < ar; r++) {
            var sum = 0.0;
            for (var k = 0; k < ac; k++) {
              sum += a.v[k * ar + r] * b.v[c * br + k];
            }
            out[c * ar + r] = sum;
          }
        }
        return WgslValue(WgslType.mat(bc, ar), out);
      }
      if (a.type.kind == 'mat' && b.type.kind == 'vec') {
        final cols = a.type.n, rows = a.type.rows;
        if (b.v.length != cols) {
          throw WgslUnsupported(
              'WGSL matrix-vector multiply dimension mismatch ${a.type.text} * ${b.type.text}');
        }
        final out = List<double>.filled(rows, 0.0);
        for (var r = 0; r < rows; r++) {
          var sum = 0.0;
          for (var c = 0; c < cols; c++) {
            sum += a.v[c * rows + r] * b.v[c];
          }
          out[r] = sum;
        }
        return WgslValue(WgslType.vec(a.type.base, rows), out);
      }
      if (a.type.kind == 'mat' && b.v.length == 1) {
        final s = b.scalar;
        return WgslValue(a.type, [for (final x in a.v) x * s]);
      }
      if (b.type.kind == 'mat' && a.v.length == 1) {
        final s = a.scalar;
        return WgslValue(b.type, [for (final x in b.v) x * s]);
      }
    }
    if (a.type.kind == 'mat' || b.type.kind == 'mat') {
      if (op == '+' || op == '-') {
        final t = a.type.kind == 'mat' ? a.type : b.type;
        if (a.v.length != b.v.length) {
          throw WgslUnsupported('WGSL matrix $op dimension mismatch');
        }
        return WgslValue(t, [
          for (var i = 0; i < a.v.length; i++)
            op == '+' ? a.v[i] + b.v[i] : a.v[i] - b.v[i]
        ]);
      }
      throw WgslUnsupported('WGSL unsupported matrix operator "$op"');
    }
    final t = _commonType(a.type, b.type);
    final n = t.components;
    final out = List<double>.filled(n, 0.0);
    for (var i = 0; i < n; i++) {
      final x = _pick(a, i), y = _pick(b, i);
      double r;
      switch (op) {
        case '+':
          r = x + y;
          break;
        case '-':
          r = x - y;
          break;
        case '*':
          r = x * y;
          break;
        case '/':
          if (y == 0) {
            r = x == 0 ? 0.0 : (x > 0 ? double.infinity : double.negativeInfinity);
          } else if (t.isInt) {
            r = (x / y).truncateToDouble();
          } else {
            r = x / y;
          }
          break;
        case '%':
          if (y == 0) {
            r = 0.0;
          } else if (t.isInt) {
            r = (x - y * (x / y).truncateToDouble());
          } else {
            r = x - y * (x / y).floorToDouble();
          }
          break;
        default:
          throw WgslUnsupported('WGSL unsupported operator "$op"');
      }
      out[i] = _castScalar(r, t.base);
    }
    return WgslValue(t, out);
  }
}

// ----------------------------- module --------------------------------------

class WgslShaderModule {
  final String source;
  final String? error;
  final bool compiled;
  final Map<String, _WgslFn> functions;
  final List<_GlobalDecl> globalDecls;
  final Map<String, WgslStruct> structs;

  WgslShaderModule._(
    this.source,
    this.error,
    this.compiled,
    this.functions,
    this.globalDecls,
    this.structs,
  ) {
    for (final fn in functions.values) {
      if (fn.stage == 'vertex') vertexEntries.add(fn.name);
      if (fn.stage == 'fragment') fragmentEntries.add(fn.name);
    }
  }

  final List<String> vertexEntries = [];
  final List<String> fragmentEntries = [];

  static WgslShaderModule compile(
    String source, {
    void Function(String message)? onLog,
  }) {
    try {
      if (source.length > 262144) {
        throw const WgslUnsupported('WGSL shader source is too large');
      }
      final tokens = _tokenize(source);
      if (tokens.isEmpty) {
        throw const WgslUnsupported('WGSL shader source is empty');
      }
      final parser = _Parser(tokens);
      parser.parseModule();
      final module = WgslShaderModule._(
        source,
        null,
        true,
        parser.functions,
        parser.globals,
        parser.structs,
      );
      if (module.vertexEntries.isEmpty &&
          module.fragmentEntries.isEmpty) {
        throw const WgslUnsupported(
            'WGSL module has no @vertex or @fragment entry point');
      }
      return module;
    } on WgslUnsupported catch (e) {
      final msg = e.message.startsWith('WGSL') ? e.message : 'WGSL ${e.message}';
      onLog?.call('WGSL compile error: $msg');
      return WgslShaderModule._(
          source, msg, false, const {}, const [], const {});
    } catch (e) {
      final msg = 'WGSL parse error: $e';
      onLog?.call('WGSL compile error: $msg');
      return WgslShaderModule._(
          source, msg, false, const {}, const [], const {});
    }
  }

  List<WgslParam> paramsOf(String entry) =>
      functions[entry]?.params ?? const [];

  WgslType returnTypeOf(String entry) =>
      functions[entry]?.returnType ?? WgslType.voidType;

  Map<String, WgslType> get uniformTypes {
    final out = <String, WgslType>{};
    for (final g in globalDecls) {
      if (g.uniform && g.type != null) out[g.name] = g.type!;
    }
    return out;
  }

  WgslType? globalType(String name) {
    for (final g in globalDecls) {
      if (g.name == name) return g.type;
    }
    return null;
  }

  WgslFunctionInfo functionInfo(String entry) {
    final fn = functions[entry];
    if (fn == null) {
      throw WgslUnsupported('WGSL entry point "$entry" not found');
    }
    final outputLocations = <int, WgslType>{};
    if (fn.returnType.kind == 'struct') {
      final def = structs[fn.returnType.base];
      if (def == null) {
        throw WgslUnsupported('WGSL unknown struct ${fn.returnType.base}');
      }
      for (final f in def.fields) {
        if (f.location != null) outputLocations[f.location!] = f.type;
      }
    } else if (fn.returnLocation != null) {
      outputLocations[fn.returnLocation!] = fn.returnType;
    }
    return WgslFunctionInfo(
      fn.name,
      fn.stage,
      fn.params,
      fn.returnType,
      outputLocations,
      fn.returnBuiltinPosition || _structHasBuiltinPosition(fn.returnType),
    );
  }

  bool _structHasBuiltinPosition(WgslType t) {
    if (t.kind != 'struct') return false;
    final def = structs[t.base];
    return def != null && def.fields.any((f) => f.builtinPosition);
  }

  /// Converts raw command/uniform data into a typed WGSL value.
  WgslValue convertRaw(WgslType type, Object? raw) {
    WgslValue v;
    if (raw is num) {
      v = WgslValue(WgslType.f32, [raw.toDouble()]);
    } else if (raw is List) {
      final flat = <double>[];
      for (final item in raw) {
        if (item is List) {
          for (final sub in item) {
            flat.add(_asDouble(sub));
          }
        } else {
          flat.add(_asDouble(item));
        }
      }
      v = WgslValue(WgslType.vec('f32', flat.length.clamp(1, 4)), flat);
    } else {
      v = WgslValue(WgslType.f32, [_asDouble(raw)]);
    }
    final exec = _Exec(this, const {}, null, const WgslSampler());
    try {
      return exec.coerce(v, type);
    } finally {
      // no resources held
    }
  }

  double _asDouble(Object? v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? 0.0;
    return 0.0;
  }

  WgslValue zeroValue(WgslType type) {
    final exec = _Exec(this, const {}, null, const WgslSampler());
    return exec.zero(type);
  }

  WgslValue coerceValue(WgslValue v, WgslType type) {
    final exec = _Exec(this, const {}, null, const WgslSampler());
    return exec.coerce(v, type);
  }

  WgslVertexOutput executeVertex(
    String entry, {
    Map<String, WgslValue> args = const {},
    Map<String, WgslValue> uniforms = const {},
    PixelBuffer? texture,
    WgslSampler sampler = const WgslSampler(),
    int vertexIndex = 0,
    int instanceIndex = 0,
  }) {
    final fn = functions[entry];
    if (fn == null) {
      throw WgslUnsupported('WGSL vertex entry "$entry" not found');
    }
    if (fn.stage != 'vertex') {
      throw WgslUnsupported('WGSL function "$entry" is not @vertex');
    }
    final exec = _Exec(this, uniforms, texture, sampler);
    final fullArgs = Map<String, WgslValue>.of(args);
    for (final p in fn.params) {
      if (fullArgs.containsKey(p.name)) continue;
      if (p.builtin == 'vertex_index') {
        fullArgs[p.name] = exec.coerce(
            WgslValue(WgslType.u32, [vertexIndex.toDouble()]), p.type);
      } else if (p.builtin == 'instance_index') {
        fullArgs[p.name] = exec.coerce(
            WgslValue(WgslType.u32, [instanceIndex.toDouble()]), p.type);
      }
    }
    final out = exec.execFunction(entry, fullArgs);
    List<double> position = const [];
    final locations = <int, WgslValue>{};
    if (fn.returnType.kind == 'struct') {
      final def = structs[fn.returnType.base]!;
      for (final f in def.fields) {
        final v = out.fields![f.name]!;
        if (f.builtinPosition) {
          position = v.v;
        } else if (f.location != null) {
          locations[f.location!] = v;
        }
      }
    } else {
      if (fn.returnBuiltinPosition ||
          fn.returnType.kind == 'vec' ||
          fn.returnType.kind == 'scalar') {
        position = out.v;
      }
    }
    if (position.length < 4) {
      final padded = List<double>.filled(4, 0.0);
      for (var i = 0; i < position.length; i++) {
        padded[i] = position[i];
      }
      if (position.isEmpty) padded[3] = 1.0;
      position = padded;
    }
    return WgslVertexOutput(position, locations);
  }

  WgslFragmentOutput executeFragment(
    String entry, {
    Map<String, WgslValue> args = const {},
    Map<String, WgslValue> uniforms = const {},
    PixelBuffer? texture,
    WgslSampler sampler = const WgslSampler(),
    List<double> fragCoord = const [0, 0, 0, 1],
  }) {
    final fn = functions[entry];
    if (fn == null) {
      throw WgslUnsupported('WGSL fragment entry "$entry" not found');
    }
    if (fn.stage != 'fragment') {
      throw WgslUnsupported('WGSL function "$entry" is not @fragment');
    }
    final exec = _Exec(this, uniforms, texture, sampler);
    final fullArgs = Map<String, WgslValue>.of(args);
    for (final p in fn.params) {
      if (fullArgs.containsKey(p.name)) continue;
      if (p.builtin == 'position') {
        fullArgs[p.name] = exec.coerce(
            WgslValue(WgslType.vec('f32', 4), fragCoord), p.type);
      }
    }
    try {
      final out = exec.execFunction(entry, fullArgs);
      final locations = <int, WgslValue>{};
      List<double>? color;
      if (fn.returnType.kind == 'struct') {
        final def = structs[fn.returnType.base]!;
        for (final f in def.fields) {
          final v = out.fields![f.name]!;
          if (f.location != null) {
            locations[f.location!] = v;
            if (f.location == 0) color = v.v;
          }
        }
      } else if (fn.returnType.kind != 'void') {
        locations[fn.returnLocation ?? 0] = out;
        color = out.v;
      }
      if (color != null && color.length < 4) {
        final c = List<double>.filled(4, 0.0);
        for (var i = 0; i < color.length; i++) {
          c[i] = color[i];
        }
        if (color.length < 4) c[3] = 1.0;
        color = c;
      }
      return WgslFragmentOutput(color, locations);
    } on _DiscardSignal {
      return const WgslFragmentOutput(null, {}, discarded: true);
    }
  }
}

class WgslFunctionInfo {
  final String name;
  final String stage;
  final List<WgslParam> params;
  final WgslType returnType;
  final Map<int, WgslType> outputLocations;
  final bool hasBuiltinPosition;
  const WgslFunctionInfo(
    this.name,
    this.stage,
    this.params,
    this.returnType,
    this.outputLocations,
    this.hasBuiltinPosition,
  );
}
