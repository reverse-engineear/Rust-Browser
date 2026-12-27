// JSON-line IPC protocol shared by the Dart sandbox supervisor and the
// std-only Rust `sandbox_helper --supervise` process.
//
// Wire format: one compact JSON object per line, UTF-8 encoded, bounded to
// [maxSandboxMessageBytes] (1 MiB) excluding the trailing newline. Envelope:
//
//   {"id": "req-1", "type": "request", "payload": {...}, "seq": 3, "pid": 42}
//
// `id` is an optional non-empty correlation string (<= 256 bytes), `type` is a
// known [SandboxMessageType] wire name, `seq` is a non-negative monotonic
// sequence number, `pid` is a non-negative sender pid and an optional
// `workerId` identifies a supervised worker. Malformed, oversized or unknown
// messages are rejected with [SandboxProtocolException]; partial chunks are
// buffered by [SandboxLineFramer] without unbounded memory growth.

import 'dart:async';
import 'dart:convert';

/// Supervisor/IPC protocol version advertised by `sandbox_helper --check`.
const int sandboxProtocolVersion = 1;

/// Maximum JSON-line size in bytes (excluding the trailing newline).
const int maxSandboxMessageBytes = 1024 * 1024;

const int maxWorkerIdLength = 128;
const int maxRequestIdLength = 256;
const int _maxJsonDepth = 64;

/// Known JSON-line message types.
enum SandboxMessageType {
  hello,
  request,
  response,
  event,
  error,
  ping,
  pong,
  shutdown,
  launch,
  send,
  kill,
  list;

  String get wireName => name;

  static SandboxMessageType? tryParse(Object? raw) {
    if (raw is! String) return null;
    for (final value in SandboxMessageType.values) {
      if (value.name == raw) return value;
    }
    return null;
  }
}

/// Classification of protocol validation / framing failures.
enum SandboxProtocolErrorKind {
  invalidJson,
  notObject,
  missingType,
  invalidType,
  unknownType,
  invalidId,
  invalidSeq,
  invalidPid,
  invalidWorkerId,
  invalidPayload,
  oversize,
  invalidUtf8,
  duplicateRequestId,
  disposed,
}

/// Exception raised for malformed, oversized or invalid protocol messages.
class SandboxProtocolException implements Exception {
  final SandboxProtocolErrorKind kind;
  final String message;
  final String? rawLine;

  const SandboxProtocolException({
    required this.kind,
    required this.message,
    this.rawLine,
  });

  SandboxProtocolException withRawLine(String? line) => SandboxProtocolException(
        kind: kind,
        message: message,
        rawLine: line,
      );

  @override
  String toString() =>
      'SandboxProtocolException(${kind.name}): $message'
      '${rawLine != null ? ' [line=${_preview(rawLine!)}]' : ''}';
}

String _preview(String line, [int max = 120]) {
  if (line.length <= max) return line;
  return '${line.substring(0, max)}...(${line.length} chars)';
}

/// Validated JSON-line envelope.
class SandboxEnvelope {
  final String? id;
  final SandboxMessageType type;
  final Object? payload;
  final int seq;
  final int? pid;
  final String? workerId;

  const SandboxEnvelope({
    required this.type,
    this.id,
    this.payload,
    this.seq = 0,
    this.pid,
    this.workerId,
  });

  factory SandboxEnvelope.request({
    required String id,
    Object? payload,
    SandboxMessageType type = SandboxMessageType.request,
  }) =>
      SandboxEnvelope(id: id, type: type, payload: payload);

  factory SandboxEnvelope.response(String? id, {Object? payload}) =>
      SandboxEnvelope(id: id, type: SandboxMessageType.response, payload: payload);

  factory SandboxEnvelope.error(String? id, String code, String message) =>
      SandboxEnvelope(
        id: id,
        type: SandboxMessageType.error,
        payload: {'ok': false, 'code': code, 'message': message},
      );

  factory SandboxEnvelope.event(String event, {Map<String, dynamic>? data}) =>
      SandboxEnvelope(
        type: SandboxMessageType.event,
        payload: {
          'event': event,
          ...?data,
        },
      );

  /// Parses and validates a decoded JSON value. Throws
  /// [SandboxProtocolException] on any invalid field.
  factory SandboxEnvelope.fromJson(Object? json, {String? rawLine}) {
    if (json is! Map) {
      throw SandboxProtocolException(
        kind: SandboxProtocolErrorKind.notObject,
        message: 'envelope must be a JSON object',
        rawLine: rawLine,
      );
    }
    final map = json is Map<String, dynamic>
        ? json
        : Map<String, dynamic>.from(json);
    final rawType = map['type'];
    if (rawType == null) {
      throw SandboxProtocolException(
        kind: SandboxProtocolErrorKind.missingType,
        message: 'missing type field',
        rawLine: rawLine,
      );
    }
    if (rawType is! String) {
      throw SandboxProtocolException(
        kind: SandboxProtocolErrorKind.invalidType,
        message: 'type must be a string',
        rawLine: rawLine,
      );
    }
    final type = SandboxMessageType.tryParse(rawType);
    if (type == null) {
      throw SandboxProtocolException(
        kind: SandboxProtocolErrorKind.unknownType,
        message: 'unknown message type: $rawType',
        rawLine: rawLine,
      );
    }

    String? id;
    if (map.containsKey('id') && map['id'] != null) {
      final rawId = map['id'];
      if (rawId is! String ||
          rawId.isEmpty ||
          rawId.length > maxRequestIdLength) {
        throw SandboxProtocolException(
          kind: SandboxProtocolErrorKind.invalidId,
          message: 'id must be a non-empty string (<= $maxRequestIdLength chars)',
          rawLine: rawLine,
        );
      }
      id = rawId;
    }

    var seq = 0;
    if (map.containsKey('seq') && map['seq'] != null) {
      final rawSeq = map['seq'];
      if (rawSeq is! num ||
          !rawSeq.isFinite ||
          rawSeq < 0 ||
          rawSeq != rawSeq.roundToDouble()) {
        throw SandboxProtocolException(
          kind: SandboxProtocolErrorKind.invalidSeq,
          message: 'seq must be a non-negative integer',
          rawLine: rawLine,
        );
      }
      seq = rawSeq.toInt();
    }

    int? pid;
    if (map.containsKey('pid') && map['pid'] != null) {
      final rawPid = map['pid'];
      if (rawPid is! num ||
          !rawPid.isFinite ||
          rawPid < 0 ||
          rawPid != rawPid.roundToDouble()) {
        throw SandboxProtocolException(
          kind: SandboxProtocolErrorKind.invalidPid,
          message: 'pid must be a non-negative integer',
          rawLine: rawLine,
        );
      }
      pid = rawPid.toInt();
    }

    String? workerId;
    if (map.containsKey('workerId') && map['workerId'] != null) {
      final rawWorkerId = map['workerId'];
      if (rawWorkerId is! String ||
          rawWorkerId.isEmpty ||
          rawWorkerId.length > maxWorkerIdLength) {
        throw SandboxProtocolException(
          kind: SandboxProtocolErrorKind.invalidWorkerId,
          message:
              'workerId must be a non-empty string (<= $maxWorkerIdLength chars)',
          rawLine: rawLine,
        );
      }
      workerId = rawWorkerId;
    }

    final payload = map['payload'];
    if (!_isJsonValue(payload, 0)) {
      throw SandboxProtocolException(
        kind: SandboxProtocolErrorKind.invalidPayload,
        message: 'payload must be JSON-encodable',
        rawLine: rawLine,
      );
    }

    return SandboxEnvelope(
      id: id,
      type: type,
      payload: payload,
      seq: seq,
      pid: pid,
      workerId: workerId,
    );
  }

  /// Parses a single JSON line (without trailing newline) into an envelope.
  factory SandboxEnvelope.fromLine(
    String line, {
    int maxBytes = maxSandboxMessageBytes,
  }) {
    final bytes = utf8.encode(line);
    if (bytes.length > maxBytes) {
      throw SandboxProtocolException(
        kind: SandboxProtocolErrorKind.oversize,
        message: 'message exceeds $maxBytes bytes',
        rawLine: line,
      );
    }
    Object? decoded;
    try {
      decoded = jsonDecode(line);
    } catch (error) {
      throw SandboxProtocolException(
        kind: SandboxProtocolErrorKind.invalidJson,
        message: 'invalid JSON: $error',
        rawLine: line,
      );
    }
    return SandboxEnvelope.fromJson(decoded, rawLine: line);
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'type': type.wireName,
        'payload': payload,
        'seq': seq,
        if (pid != null) 'pid': pid,
        if (workerId != null) 'workerId': workerId,
      };

  /// Encodes one line (without newline), enforcing [maxBytes].
  String toLine({int maxBytes = maxSandboxMessageBytes}) =>
      encodeSandboxLine(toJson(), maxBytes: maxBytes);

  SandboxEnvelope copyWith({
    String? id,
    SandboxMessageType? type,
    Object? payload,
    int? seq,
    int? pid,
    String? workerId,
  }) =>
      SandboxEnvelope(
        id: id ?? this.id,
        type: type ?? this.type,
        payload: payload ?? this.payload,
        seq: seq ?? this.seq,
        pid: pid ?? this.pid,
        workerId: workerId ?? this.workerId,
      );

  bool get isResponse =>
      type == SandboxMessageType.response || type == SandboxMessageType.error;

  @override
  String toString() =>
      'SandboxEnvelope(type=${type.name}, id=$id, seq=$seq, pid=$pid'
      '${workerId != null ? ', workerId=$workerId' : ''})';
}

bool _isJsonValue(Object? value, int depth) {
  if (depth > _maxJsonDepth) return false;
  if (value == null || value is bool || value is String || value is int) {
    return true;
  }
  if (value is double) return value.isFinite;
  if (value is List) {
    for (final item in value) {
      if (!_isJsonValue(item, depth + 1)) return false;
    }
    return true;
  }
  if (value is Map) {
    for (final entry in value.entries) {
      if (entry.key is! String) return false;
      if (!_isJsonValue(entry.value, depth + 1)) return false;
    }
    return true;
  }
  return false;
}

/// JSON-encodes [value] as one line, enforcing the byte cap.
String encodeSandboxLine(
  Object? value, {
  int maxBytes = maxSandboxMessageBytes,
}) {
  if (value is! Map) {
    throw const SandboxProtocolException(
      kind: SandboxProtocolErrorKind.notObject,
      message: 'JSON-line messages must be JSON objects',
    );
  }
  if (!_isJsonValue(value, 0)) {
    throw const SandboxProtocolException(
      kind: SandboxProtocolErrorKind.invalidPayload,
      message: 'message contains non-JSON values',
    );
  }
  final String encoded;
  try {
    encoded = jsonEncode(value);
  } catch (error) {
    throw SandboxProtocolException(
      kind: SandboxProtocolErrorKind.invalidPayload,
      message: 'failed to encode message: $error',
    );
  }
  if (utf8.encode(encoded).length > maxBytes) {
    throw SandboxProtocolException(
      kind: SandboxProtocolErrorKind.oversize,
      message: 'encoded message exceeds $maxBytes bytes',
    );
  }
  return encoded;
}

/// One framing outcome: either a validated [envelope] or a protocol [error].
class SandboxFramerEvent {
  final SandboxEnvelope? envelope;
  final SandboxProtocolException? error;

  const SandboxFramerEvent._(this.envelope, this.error);

  factory SandboxFramerEvent.envelope(SandboxEnvelope envelope) =>
      SandboxFramerEvent._(envelope, null);

  factory SandboxFramerEvent.error(SandboxProtocolException error) =>
      SandboxFramerEvent._(null, error);

  bool get isEnvelope => envelope != null;
  bool get isError => error != null;

  @override
  String toString() => isEnvelope
      ? 'SandboxFramerEvent(envelope: $envelope)'
      : 'SandboxFramerEvent(error: $error)';
}

/// Buffers arbitrary byte chunks and emits newline-delimited envelopes.
///
/// Oversized lines are discarded up to the next newline without unbounded
/// buffering and reported as [SandboxProtocolErrorKind.oversize].
class SandboxLineFramer {
  final int maxLineBytes;
  final List<int> _buffer = <int>[];
  bool _discardingOversize = false;

  SandboxLineFramer({this.maxLineBytes = maxSandboxMessageBytes});

  int get bufferedBytes => _buffer.length;
  bool get isDiscardingOversize => _discardingOversize;

  List<SandboxFramerEvent> addBytes(List<int> chunk) {
    final events = <SandboxFramerEvent>[];
    for (final byte in chunk) {
      if (_discardingOversize) {
        if (byte == 0x0a) {
          _discardingOversize = false;
          events.add(SandboxFramerEvent.error(SandboxProtocolException(
            kind: SandboxProtocolErrorKind.oversize,
            message: 'line exceeds $maxLineBytes bytes',
          )));
        }
        continue;
      }
      if (byte == 0x0a) {
        final bytes = List<int>.from(_buffer);
        _buffer.clear();
        if (bytes.isNotEmpty && bytes.last == 0x0d) {
          bytes.removeLast();
        }
        events.addAll(_processLine(bytes));
      } else {
        _buffer.add(byte);
        if (_buffer.length > maxLineBytes) {
          _buffer.clear();
          _discardingOversize = true;
        }
      }
    }
    return events;
  }

  List<SandboxFramerEvent> addString(String chunk, {bool appendNewline = false}) =>
      addBytes(utf8.encode(appendNewline ? '$chunk\n' : chunk));

  /// Flushes any trailing line without a newline (or a pending oversize error)
  /// at end-of-stream.
  List<SandboxFramerEvent> finish() {
    if (_discardingOversize) {
      _discardingOversize = false;
      return [
        SandboxFramerEvent.error(SandboxProtocolException(
          kind: SandboxProtocolErrorKind.oversize,
          message: 'line exceeds $maxLineBytes bytes',
        )),
      ];
    }
    if (_buffer.isEmpty) return const [];
    final bytes = List<int>.from(_buffer);
    _buffer.clear();
    if (bytes.isNotEmpty && bytes.last == 0x0d) {
      bytes.removeLast();
    }
    return _processLine(bytes);
  }

  void reset() {
    _buffer.clear();
    _discardingOversize = false;
  }

  List<SandboxFramerEvent> _processLine(List<int> bytes) {
    if (bytes.isEmpty) return const [];
    if (bytes.length > maxLineBytes) {
      return [
        SandboxFramerEvent.error(SandboxProtocolException(
          kind: SandboxProtocolErrorKind.oversize,
          message: 'line exceeds $maxLineBytes bytes',
        )),
      ];
    }
    String line;
    try {
      line = utf8.decode(bytes, allowMalformed: false);
    } catch (_) {
      return [
        SandboxFramerEvent.error(const SandboxProtocolException(
          kind: SandboxProtocolErrorKind.invalidUtf8,
          message: 'line is not valid UTF-8',
        )),
      ];
    }
    try {
      return [
        SandboxFramerEvent.envelope(
          SandboxEnvelope.fromLine(line, maxBytes: maxLineBytes),
        ),
      ];
    } on SandboxProtocolException catch (error) {
      return [
        SandboxFramerEvent.error(error.withRawLine(_preview(line))),
      ];
    }
  }

  /// Convenience byte-stream adapter.
  Stream<SandboxFramerEvent> decodeStream(Stream<List<int>> chunks) async* {
    await for (final chunk in chunks) {
      for (final event in addBytes(chunk)) {
        yield event;
      }
    }
    for (final event in finish()) {
      yield event;
    }
  }
}

class _PendingRequest {
  final Completer<SandboxEnvelope> completer;
  Timer? timer;

  _PendingRequest(this.completer);
}

/// Tracks outbound request ids and completes the matching response/error.
class SandboxRequestCorrelator {
  final Map<String, _PendingRequest> _pending = {};
  bool _disposed = false;

  int get pendingCount => _pending.length;
  bool get isDisposed => _disposed;

  /// Registers [id] and returns a future completed by [complete]. Throws
  /// [SandboxProtocolException] when disposed, invalid, duplicate, or a
  /// [TimeoutException] when [timeout] elapses.
  Future<SandboxEnvelope> create(
    String id, {
    Duration? timeout = const Duration(seconds: 10),
  }) {
    if (_disposed) {
      return Future.error(const SandboxProtocolException(
        kind: SandboxProtocolErrorKind.disposed,
        message: 'request correlator has been disposed',
      ));
    }
    if (id.isEmpty || id.length > maxRequestIdLength) {
      return Future.error(const SandboxProtocolException(
        kind: SandboxProtocolErrorKind.invalidId,
        message: 'invalid request id',
      ));
    }
    if (_pending.containsKey(id)) {
      return Future.error(SandboxProtocolException(
        kind: SandboxProtocolErrorKind.duplicateRequestId,
        message: 'request id already pending: $id',
      ));
    }
    final pending = _PendingRequest(Completer<SandboxEnvelope>());
    _pending[id] = pending;
    if (timeout != null) {
      pending.timer = Timer(timeout, () {
        final current = _pending.remove(id);
        if (current == null) return;
        if (!current.completer.isCompleted) {
          current.completer.completeError(
            TimeoutException(
              'IPC request "$id" timed out after ${timeout.inMilliseconds}ms',
              timeout,
            ),
          );
        }
      });
    }
    return pending.completer.future;
  }

  /// Completes the pending request matching [envelope.id]. Returns false when
  /// there is no matching id, the envelope is not a response/error, or the
  /// request was already completed.
  bool complete(SandboxEnvelope envelope) {
    final id = envelope.id;
    if (id == null || !envelope.isResponse) return false;
    final pending = _pending.remove(id);
    if (pending == null) return false;
    pending.timer?.cancel();
    if (!pending.completer.isCompleted) {
      pending.completer.complete(envelope);
    }
    return true;
  }

  bool completeError(String id, Object error) {
    final pending = _pending.remove(id);
    if (pending == null) return false;
    pending.timer?.cancel();
    if (!pending.completer.isCompleted) {
      pending.completer.completeError(error);
    }
    return true;
  }

  int failAll(Object error) {
    final ids = _pending.keys.toList();
    for (final id in ids) {
      completeError(id, error);
    }
    return ids.length;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    failAll(const SandboxProtocolException(
      kind: SandboxProtocolErrorKind.disposed,
      message: 'request correlator disposed',
    ));
  }
}
