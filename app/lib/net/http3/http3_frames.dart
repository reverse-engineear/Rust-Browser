// HTTP/3 (RFC 9114) frames, unidirectional stream types, SETTINGS codec and
// header validation helpers.

import 'dart:typed_data';

import 'qpack.dart';
import 'quic_packet.dart' show QuicByteReader, QuicByteWriter, QuicVarInt;

/// HTTP/3 application error codes (RFC 9114 Section 8.1) and QPACK error
/// codes (RFC 9204 Section 6).
class Http3ErrorCode {
  const Http3ErrorCode._();
  static const int noError = 0x100;
  static const int generalProtocolError = 0x101;
  static const int internalError = 0x102;
  static const int streamCreationError = 0x103;
  static const int closedCriticalStream = 0x104;
  static const int frameUnexpected = 0x105;
  static const int frameError = 0x106;
  static const int excessiveLoad = 0x107;
  static const int idError = 0x108;
  static const int settingsError = 0x109;
  static const int missingSettings = 0x10a;
  static const int requestRejected = 0x10b;
  static const int requestCancelled = 0x10c;
  static const int requestIncomplete = 0x10d;
  static const int messageError = 0x10e;
  static const int connectError = 0x10f;
  static const int versionFallback = 0x110;
  static const int qpackDecompressionFailed = 0x200;
  static const int qpackEncoderStreamError = 0x201;
  static const int qpackDecoderStreamError = 0x202;
}

/// HTTP/3 frame types (RFC 9114 Section 7.2 / RFC 9220).
class Http3FrameType {
  const Http3FrameType._();
  static const int data = 0x0;
  static const int headers = 0x1;
  static const int cancelPush = 0x3;
  static const int settings = 0x4;
  static const int pushPromise = 0x5;
  static const int goAway = 0x7;
  static const int maxPushId = 0xd;
}

/// HTTP/3 unidirectional stream types (RFC 9114 Section 6.2).
class Http3StreamType {
  const Http3StreamType._();
  static const int control = 0x00;
  static const int push = 0x01;
  static const int qpackEncoder = 0x02;
  static const int qpackDecoder = 0x03;
}

/// HTTP/3 SETTINGS identifiers (RFC 9114 Section 7.2.4.1, RFC 9204).
class Http3SettingId {
  const Http3SettingId._();
  static const int qpackMaxTableCapacity = 0x01;
  static const int maxFieldSectionSize = 0x06;
  static const int qpackBlockedStreams = 0x07;
  static const int enableConnectProtocol = 0x08;
  static const int h3Datagram = 0x33;

  /// Reserved/forbidden identifiers (HTTP/2 settings and 0x0).
  static const Set<int> forbidden = <int>{0x00, 0x02, 0x03, 0x04, 0x05};
}

/// HTTP/3 protocol error.
class Http3Exception implements Exception {
  final String message;
  final int? errorCode;
  final bool retryable;

  const Http3Exception(this.message, {this.errorCode, this.retryable = false});

  @override
  String toString() =>
      'Http3Exception${errorCode == null ? '' : ' (0x${errorCode!.toRadixString(16)})'}: $message';
}

/// A decoded HTTP/3 frame. [payload] excludes the type and length prefix.
class Http3Frame {
  final int type;
  final Uint8List payload;

  Http3Frame(this.type, List<int> payload)
      : payload = payload is Uint8List ? payload : Uint8List.fromList(payload);

  @override
  String toString() => 'Http3Frame(type=0x${type.toRadixString(16)}, ${payload.length} bytes)';
}

/// HTTP/3 frame encoder.
class Http3FrameCodec {
  const Http3FrameCodec._();

  /// Encodes type varint + length varint + payload.
  static Uint8List encodeFrame(int type, List<int> payload) {
    final w = QuicByteWriter();
    w.writeVarInt(type);
    w.writeVarInt(payload.length);
    w.writeBytes(payload);
    return w.toBytes();
  }

  static Uint8List encodeData(List<int> data) =>
      encodeFrame(Http3FrameType.data, data);

  static Uint8List encodeHeaders(List<int> qpackFieldSection) =>
      encodeFrame(Http3FrameType.headers, qpackFieldSection);

  static Uint8List encodeSettings(Http3Settings settings) =>
      encodeFrame(Http3FrameType.settings, settings.encodePayload());

  static Uint8List encodeGoAway({required int streamId, int lastStreamId = 0}) {
    final w = QuicByteWriter();
    w.writeVarInt(streamId);
    w.writeVarInt(lastStreamId);
    return encodeFrame(Http3FrameType.goAway, w.toBytes());
  }

  static Uint8List encodeMaxPushId(int pushId) {
    final w = QuicByteWriter();
    w.writeVarInt(pushId);
    return encodeFrame(Http3FrameType.maxPushId, w.toBytes());
  }

  static Uint8List encodeCancelPush(int pushId) {
    final w = QuicByteWriter();
    w.writeVarInt(pushId);
    return encodeFrame(Http3FrameType.cancelPush, w.toBytes());
  }

  /// Parses a GOAWAY payload into (streamId, lastStreamId).
  static (int, int) decodeGoAway(Uint8List payload) {
    final r = QuicByteReader(payload, requireMinimalVarInts: true);
    final streamId = r.readVarInt();
    final lastStreamId = r.readVarInt();
    if (!r.isDone) {
      throw const Http3Exception('GOAWAY frame has trailing bytes',
          errorCode: Http3ErrorCode.frameError);
    }
    if ((streamId & 0x3) != 0) {
      throw const Http3Exception('GOAWAY stream ID is not client-initiated',
          errorCode: Http3ErrorCode.idError);
    }
    return (streamId, lastStreamId);
  }
}

/// Incremental HTTP/3 frame parser for a single stream.
class Http3FrameParser {
  final int maxFrameSize;
  Uint8List _buffer = Uint8List(0);

  Http3FrameParser({this.maxFrameSize = 4 * 1024 * 1024});

  /// Bytes currently buffered awaiting a complete frame.
  int get bufferedBytes => _buffer.length;

  void reset() {
    _buffer = Uint8List(0);
  }

  List<Http3Frame> addBytes(List<int> chunk) {
    if (chunk.isEmpty) return const <Http3Frame>[];
    final combined = Uint8List(_buffer.length + chunk.length);
    combined.setRange(0, _buffer.length, _buffer);
    combined.setRange(_buffer.length, combined.length, chunk);
    _buffer = combined;
    final frames = <Http3Frame>[];
    var offset = 0;
    while (offset < _buffer.length) {
      // Try to decode type varint.
      if (offset >= _buffer.length) break;
      final typeInfo = _tryVarInt(_buffer, offset);
      if (typeInfo == null) break;
      final (type, typeLen) = typeInfo;
      if ((type & 0x1f) == 0x1d && type >= 0x21) {
        // Reserved frame types of the form 0x1f * N + 0x21 (RFC 9114 7.2.8)
        // are ignored as unknown frames by this client.
      }
      final lenInfo = _tryVarInt(_buffer, offset + typeLen);
      if (lenInfo == null) break;
      final (length, lenLen) = lenInfo;
      if (length > maxFrameSize) {
        throw Http3Exception(
            'HTTP/3 frame length $length exceeds limit $maxFrameSize',
            errorCode: Http3ErrorCode.excessiveLoad);
      }
      final headerLen = typeLen + lenLen;
      if (offset + headerLen + length > _buffer.length) break;
      final payload = Uint8List.fromList(
          _buffer.sublist(offset + headerLen, offset + headerLen + length));
      frames.add(Http3Frame(type, payload));
      offset += headerLen + length;
    }
    if (offset > 0) {
      _buffer = offset == _buffer.length
          ? Uint8List(0)
          : Uint8List.fromList(_buffer.sublist(offset));
    }
    return frames;
  }

  static (int, int)? _tryVarInt(Uint8List data, int offset) {
    if (offset >= data.length) return null;
    final length = 1 << (data[offset] >>> 6);
    if (offset + length > data.length) return null;
    var value = data[offset] & 0x3f;
    for (var i = 1; i < length; i++) {
      value = (value << 8) | data[offset + i];
    }
    return (value, length);
  }
}

/// HTTP/3 SETTINGS frame payload codec. Unknown settings are preserved and
/// ignored by consumers; forbidden/duplicate identifiers are rejected.
class Http3Settings {
  final Map<int, int> values;

  Http3Settings([Map<int, int>? values])
      : values = Map<int, int>.unmodifiable(values ?? const <int, int>{});

  int? operator [](int id) => values[id];

  bool get enableConnectProtocol =>
      (values[Http3SettingId.enableConnectProtocol] ?? 0) != 0;

  int get qpackMaxTableCapacity =>
      values[Http3SettingId.qpackMaxTableCapacity] ?? 0;

  int get qpackBlockedStreams =>
      values[Http3SettingId.qpackBlockedStreams] ?? 0;

  int? get maxFieldSectionSize =>
      values[Http3SettingId.maxFieldSectionSize];

  factory Http3Settings.decode(Uint8List payload) {
    final r = QuicByteReader(payload, requireMinimalVarInts: true);
    final map = <int, int>{};
    while (!r.isDone) {
      final id = r.readVarInt();
      if (r.isDone) {
        throw const Http3Exception('SETTINGS identifier without value',
            errorCode: Http3ErrorCode.frameError);
      }
      final value = r.readVarInt();
      if (Http3SettingId.forbidden.contains(id)) {
        throw Http3Exception(
            'Forbidden SETTINGS identifier 0x${id.toRadixString(16)}',
            errorCode: Http3ErrorCode.settingsError);
      }
      if (map.containsKey(id)) {
        throw Http3Exception(
            'Duplicate SETTINGS identifier 0x${id.toRadixString(16)}',
            errorCode: Http3ErrorCode.settingsError);
      }
      map[id] = value;
    }
    return Http3Settings(map);
  }

  Uint8List encodePayload() {
    final w = QuicByteWriter();
    final sortedKeys = values.keys.toList()..sort();
    for (final id in sortedKeys) {
      if (Http3SettingId.forbidden.contains(id)) {
        throw Http3Exception(
            'Forbidden SETTINGS identifier 0x${id.toRadixString(16)}',
            errorCode: Http3ErrorCode.settingsError);
      }
      final value = values[id]!;
      if (value < 0 || value > QuicVarInt.max) {
        throw RangeError.range(value, 0, QuicVarInt.max, 'setting value');
      }
      w.writeVarInt(id);
      w.writeVarInt(value);
    }
    return w.toBytes();
  }
}

/// Validates and normalizes HTTP/3 request pseudo-headers and regular headers.
/// Returns the field list to QPACK-encode. Rejects uppercase names, malformed
/// names, forbidden connection-specific headers, pseudo-headers after regular
/// fields, duplicate/missing pseudo-headers and invalid schemes/paths.
List<Http3Header> buildHttp3RequestHeaders({
  required String method,
  required Uri uri,
  List<Http3Header> headers = const <Http3Header>[],
  String? authorityOverride,
  String? schemeOverride,
}) {
  if (uri.scheme != 'https' && schemeOverride == null) {
    throw const Http3Exception(
        'HTTP/3 requires an https URI (QUIC uses TLS 1.3)',
        errorCode: Http3ErrorCode.generalProtocolError);
  }
  final m = method.toUpperCase();
  if (m.isEmpty || !RegExp(r'^[A-Z]+$').hasMatch(m)) {
    throw const Http3Exception('Invalid HTTP method',
        errorCode: Http3ErrorCode.messageError);
  }
  final scheme = schemeOverride ?? uri.scheme;
  final authority = authorityOverride ?? _defaultAuthority(uri);
  final path = uri.hasQuery ? '${uri.path.isEmpty ? '/' : uri.path}?${uri.query}' : (uri.path.isEmpty ? '/' : uri.path);

  final result = <Http3Header>[
    Http3Header(':method', m),
    Http3Header(':scheme', scheme),
    Http3Header(':authority', authority),
    Http3Header(':path', path),
  ];

  final seenRegular = <String>{};
  for (final h in headers) {
    _validateHeaderField(h);
    if (h.name == 'host') {
      throw const Http3Exception(
          'Use :authority instead of Host in HTTP/3 requests',
          errorCode: Http3ErrorCode.messageError);
    }
    if (h.name.startsWith(':')) {
      throw Http3Exception(
          'Additional pseudo-header ${h.name} is not allowed for regular requests',
          errorCode: Http3ErrorCode.messageError);
    }
    if (_forbiddenRequestHeaders.contains(h.name)) {
      throw Http3Exception('Forbidden HTTP/3 request header ${h.name}',
          errorCode: Http3ErrorCode.messageError);
    }
    if (h.name == 'te' && h.value.toLowerCase() != 'trailers') {
      throw const Http3Exception('HTTP/3 only allows "te: trailers"',
          errorCode: Http3ErrorCode.messageError);
    }
    seenRegular.add(h.name);
    result.add(h);
  }
  return result;
}

String _defaultAuthority(Uri uri) {
  final host = uri.host;
  if (host.isEmpty) {
    throw const Http3Exception('URI has no authority',
        errorCode: Http3ErrorCode.messageError);
  }
  final bracketed = host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
  final defaultPort = uri.scheme == 'https' ? 443 : 80;
  return uri.hasPort && uri.port != defaultPort
      ? '$bracketed:${uri.port}'
      : bracketed;
}

const Set<String> _forbiddenRequestHeaders = <String>{
  'connection',
  'proxy-connection',
  'keep-alive',
  'transfer-encoding',
  'upgrade',
};

/// Validates HTTP/3 header field syntax (RFC 9110 token names, no CR/LF/NUL).
void _validateHeaderField(Http3Header h) {
  if (h.name.isEmpty) {
    throw const Http3Exception('Empty header name',
        errorCode: Http3ErrorCode.messageError);
  }
  if (h.name != h.name.toLowerCase()) {
    throw Http3Exception('Uppercase header name "${h.name}"',
        errorCode: Http3ErrorCode.messageError);
  }
  for (final c in h.name.codeUnits) {
    final ok = (c >= 0x61 && c <= 0x7a) ||
        (c >= 0x30 && c <= 0x39) ||
        RegExp(r"^[a-z0-9!#$%&'*+.^_`|~-]$").hasMatch(String.fromCharCode(c));
    if (!ok && !(h.name.startsWith(':') && _isPseudoName(h.name))) {
      throw Http3Exception('Invalid header name "${h.name}"',
          errorCode: Http3ErrorCode.messageError);
    }
  }
  for (final c in h.value.codeUnits) {
    if (c == 0x00 || c == 0x0a || c == 0x0d) {
      throw Http3Exception('Invalid character in header value for ${h.name}',
          errorCode: Http3ErrorCode.messageError);
    }
  }
}

bool _isPseudoName(String name) {
  if (!name.startsWith(':')) return false;
  for (final c in name.substring(1).codeUnits) {
    final ok = (c >= 0x61 && c <= 0x7a) || (c >= 0x30 && c <= 0x39) || c == 0x2d;
    if (!ok) return false;
  }
  return name.length > 1;
}

/// Validates a decoded response header list and extracts `:status`.
/// Returns (statusCode, regularHeaders). Informational 1xx responses may have
/// only pseudo-header `:status`; trailers must not contain pseudo-headers.
({int status, List<Http3Header> headers}) parseHttp3ResponseHeaders(
  List<Http3Header> fields, {
  bool trailers = false,
}) {
  int? status;
  final headers = <Http3Header>[];
  var seenRegular = false;
  for (final h in fields) {
    if (h.name.startsWith(':')) {
      if (trailers) {
        throw const Http3Exception('Pseudo-header in trailers',
            errorCode: Http3ErrorCode.messageError);
      }
      if (seenRegular) {
        throw const Http3Exception('Pseudo-header after regular response header',
            errorCode: Http3ErrorCode.messageError);
      }
      if (h.name != ':status') {
        throw Http3Exception('Unexpected response pseudo-header ${h.name}',
            errorCode: Http3ErrorCode.messageError);
      }
      if (status != null) {
        throw const Http3Exception('Duplicate :status pseudo-header',
            errorCode: Http3ErrorCode.messageError);
      }
      if (!RegExp(r'^[1-5][0-9][0-9]$').hasMatch(h.value)) {
        throw Http3Exception('Invalid :status value "${h.value}"',
            errorCode: Http3ErrorCode.messageError);
      }
      status = int.parse(h.value);
      continue;
    }
    _validateHeaderField(h);
    if (_forbiddenResponseHeaders.contains(h.name)) {
      throw Http3Exception('Forbidden HTTP/3 response header ${h.name}',
          errorCode: Http3ErrorCode.messageError);
    }
    seenRegular = true;
    headers.add(h);
  }
  if (!trailers) {
    if (status == null) {
      throw const Http3Exception('Response HEADERS missing :status',
          errorCode: Http3ErrorCode.messageError);
    }
    if (status == 101) {
      throw const Http3Exception('101 Switching Protocols is invalid in HTTP/3',
          errorCode: Http3ErrorCode.messageError);
    }
  } else if (fields.any((h) => h.name.startsWith(':'))) {
    throw const Http3Exception('Trailers contain pseudo-header',
        errorCode: Http3ErrorCode.messageError);
  }
  return (status: status ?? 0, headers: headers);
}

const Set<String> _forbiddenResponseHeaders = <String>{
  'connection',
  'proxy-connection',
  'keep-alive',
  'transfer-encoding',
  'upgrade',
};

/// Convenience: lowercase header name lookup from a list, joining duplicates
/// with ", " as allowed for most HTTP fields.
String? http3HeaderValue(List<Http3Header> headers, String lowerName) {
  final matches = headers
      .where((h) => h.name == lowerName)
      .map((h) => h.value)
      .toList(growable: false);
  if (matches.isEmpty) return null;
  return matches.join(', ');
}

/// Decodes a settings/frame varint helper exposed for tests.
Uint8List encodeHttp3VarInt(int value) => QuicVarInt.encode(value);
