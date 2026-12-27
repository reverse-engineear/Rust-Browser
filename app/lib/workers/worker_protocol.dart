// Wire protocol, structured-clone approximation and SendPort framing shared by
// the isolate-backed Web Worker and Service Worker hosts.
//
// The native Rust engine's Boa realm cannot call back into Dart directly from
// JavaScript.  Instead, each background isolate owns a dedicated
// `BrowserEngine` instance, evaluates a small JS prelude that queues
// `postMessage` / error / lifecycle records, and drains those queues with
// `engine.jsEval`.  All traffic between the shell isolate and a worker isolate
// is JSON framed through `SendPort`/`ReceivePort` using the envelopes in this
// file.

import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

/// Version stamped into every JSON frame.
const int kWorkerProtocolVersion = 1;

/// Default cap for a single encoded worker frame (message or control frame).
const int kDefaultMaxWorkerFrameBytes = 8 * 1024 * 1024;

/// Maximum nested container depth accepted by [encodeWorkerValue].
const int kDefaultMaxWorkerCloneDepth = 64;

/// Typed arrays at or above this many bytes are handed to the receiving
/// isolate through [TransferableTypedData] instead of a regular copy.
const int kWorkerTransferableThresholdBytes = 32 * 1024;

/// Default cap on queued worker requests/messages before older/newer traffic is
/// dropped with a `dropped` metric increment.
const int kDefaultMaxQueuedWorkerMessages = 1024;

/// Internal marker stamped into binary transport frames exchanged directly
/// over a `SendPort` (no JSON/base64 framing overhead).
const String kWorkerTransportMarker = '__rbWorkerTransport';

/// Marker used for typed arrays / ArrayBuffer-like values on the wire.
///
/// The same marker is produced and consumed by the injected Boa prelude, so a
/// `Uint8Array` posted from JavaScript arrives in Dart as a [Uint8List] and a
/// Dart [Uint8List] posted to JavaScript arrives as a `Uint8Array`.
const String kWorkerBinaryMarker = '__rbBinary';

/// Base protocol / framing failure.
class WorkerProtocolException implements Exception {
  final String message;

  const WorkerProtocolException(this.message);

  @override
  String toString() => 'WorkerProtocolException: $message';
}

/// Thrown when a value cannot be represented by the worker structured-clone
/// transport (functions, closures, symbols, cyclic structures, non-string map
/// keys, non-finite numbers, unknown native objects, ...).
class WorkerDataCloneException extends WorkerProtocolException {
  const WorkerDataCloneException(super.message);

  @override
  String toString() => 'WorkerDataCloneException: $message';
}

/// Thrown when an encoded frame exceeds the configured byte limit.
class WorkerMessageTooLargeException extends WorkerProtocolException {
  final int sizeBytes;
  final int maxBytes;

  const WorkerMessageTooLargeException(this.sizeBytes, this.maxBytes)
      : super('Worker frame is $sizeBytes bytes (limit $maxBytes)');
}

/// Immutable performance counters for a worker isolate, Service Worker host,
/// or pool.  Host-side counters count logical messages/frames from the host's
/// point of view: `messagesOut` are host -> worker deliveries and `messagesIn`
/// are worker -> host messages.
class WorkerMetrics {
  /// Host-observed startup wall time from spawn/start request to ready
  /// handshake (milliseconds).
  final double spawnMs;

  /// Isolate-reported initialization time (engine open, prelude, environment
  /// and worker script boot) in milliseconds.  For pooled workers this is the
  /// job-specific bind/boot time after a warm realm was prepared.
  final double initMs;

  /// Messages received from the worker (worker -> host).
  final int messagesIn;

  /// Messages delivered to the worker (host -> worker).
  final int messagesOut;

  /// Estimated encoded bytes received (worker -> host).
  final int bytesIn;

  /// Estimated encoded bytes sent (host -> worker).
  final int bytesOut;

  /// Poll/drain rounds executed (outbox flushes, dispatch polls, pumps).
  final int rounds;

  /// Messages/frames dropped because of queue limits, backpressure or close.
  final int dropped;

  /// Protocol frames (including control/lifecycle frames) received.
  final int framesIn;

  /// Protocol frames sent.
  final int framesOut;

  /// Number of batched SendPort envelope transfers performed.
  final int batches;

  /// Number of binary payloads encoded/transferred.
  final int binaryPayloads;

  /// Number of fetch-like requests handled (Service Worker hosts).
  final int fetchRequests;

  const WorkerMetrics({
    this.spawnMs = 0,
    this.initMs = 0,
    this.messagesIn = 0,
    this.messagesOut = 0,
    this.bytesIn = 0,
    this.bytesOut = 0,
    this.rounds = 0,
    this.dropped = 0,
    this.framesIn = 0,
    this.framesOut = 0,
    this.batches = 0,
    this.binaryPayloads = 0,
    this.fetchRequests = 0,
  });

  /// Total estimated bytes transferred in both directions.
  int get bytes => bytesIn + bytesOut;

  Map<String, Object?> toJson() => <String, Object?>{
        'spawnMs': spawnMs,
        'initMs': initMs,
        'messagesIn': messagesIn,
        'messagesOut': messagesOut,
        'bytes': bytes,
        'bytesIn': bytesIn,
        'bytesOut': bytesOut,
        'rounds': rounds,
        'dropped': dropped,
        'framesIn': framesIn,
        'framesOut': framesOut,
        'batches': batches,
        'binaryPayloads': binaryPayloads,
        'fetchRequests': fetchRequests,
      };

  @override
  String toString() => 'WorkerMetrics(${toJson()})';
}

/// Mutable counter accumulator used internally by worker hosts.  Call
/// [snapshot] to obtain an immutable [WorkerMetrics] value.
class WorkerMetricsAccumulator {
  double spawnMs = 0;
  double initMs = 0;
  int messagesIn = 0;
  int messagesOut = 0;
  int bytesIn = 0;
  int bytesOut = 0;
  int rounds = 0;
  int dropped = 0;
  int framesIn = 0;
  int framesOut = 0;
  int batches = 0;
  int binaryPayloads = 0;
  int fetchRequests = 0;

  void reset() {
    spawnMs = 0;
    initMs = 0;
    messagesIn = 0;
    messagesOut = 0;
    bytesIn = 0;
    bytesOut = 0;
    rounds = 0;
    dropped = 0;
    framesIn = 0;
    framesOut = 0;
    batches = 0;
    binaryPayloads = 0;
    fetchRequests = 0;
  }

  WorkerMetrics snapshot() => WorkerMetrics(
        spawnMs: spawnMs,
        initMs: initMs,
        messagesIn: messagesIn,
        messagesOut: messagesOut,
        bytesIn: bytesIn,
        bytesOut: bytesOut,
        rounds: rounds,
        dropped: dropped,
        framesIn: framesIn,
        framesOut: framesOut,
        batches: batches,
        binaryPayloads: binaryPayloads,
        fetchRequests: fetchRequests,
      );
}

// ---------------------------------------------------------------------------
// Structured-clone approximation (JSON-safe deep copy + binary wrappers)
// ---------------------------------------------------------------------------

/// Deep-copies [value] into a JSON-serialisable structure.
///
/// Supported values: `null`, `bool`, finite `num`, `String`, `List`, `Map`
/// with `String` keys and typed-data views (`Uint8List`, `Int8List`,
/// `Uint8ClampedList`, `Int16List`, `Uint16List`, `Int32List`, `Uint32List`,
/// `Int64List`, `Uint64List`, `Float32List`, `Float64List`, `ByteData`),
/// which are encoded as `{"__rbBinary": {"type": ..., "base64": ...}}`.
///
/// Rejects functions/closures, `Symbol`-like values (anything not listed),
/// non-finite doubles, cycles, non-string map keys and excessive nesting.
Object? encodeWorkerValue(
  Object? value, {
  int maxDepth = kDefaultMaxWorkerCloneDepth,
  Set<Object>? activeSet,
}) {
  final active = activeSet ?? Set<Object>.identity();

  Object? walk(Object? v, int depth) {
    if (depth > maxDepth) {
      throw WorkerDataCloneException(
          'Value exceeds maximum clone depth of $maxDepth');
    }
    if (v == null) return null;
    if (v is bool || v is String) return v;
    if (v is num) {
      if (v is double && !v.isFinite) {
        throw const WorkerDataCloneException(
            'Non-finite numbers cannot be cloned');
      }
      return v;
    }
    if (v is Uint8List) return _encodeBinary('Uint8Array', _typedBytes(v));
    if (v is Int8List) return _encodeBinary('Int8Array', _typedBytes(v));
    if (v is Uint8ClampedList) {
      return _encodeBinary('Uint8ClampedArray', _typedBytes(v));
    }
    if (v is Int16List) return _encodeBinary('Int16Array', _typedBytes(v));
    if (v is Uint16List) return _encodeBinary('Uint16Array', _typedBytes(v));
    if (v is Int32List) return _encodeBinary('Int32Array', _typedBytes(v));
    if (v is Uint32List) return _encodeBinary('Uint32Array', _typedBytes(v));
    if (v is Int64List) return _encodeBinary('Int64Array', _typedBytes(v));
    if (v is Uint64List) return _encodeBinary('Uint64Array', _typedBytes(v));
    if (v is Float32List) {
      return _encodeBinary('Float32Array', _typedBytes(v));
    }
    if (v is Float64List) {
      return _encodeBinary('Float64Array', _typedBytes(v));
    }
    if (v is ByteData) {
      return _encodeBinary('DataView', _typedBytes(v));
    }
    // Any remaining typed-data flavour is transported as raw bytes.
    if (v is TypedData) {
      return _encodeBinary('Uint8Array', _typedBytes(v));
    }
    if (v is List) {
      if (!active.add(v)) {
        throw const WorkerDataCloneException(
            'Cyclic values cannot be cloned by the JSON worker transport');
      }
      try {
        // Growable lists are copied into a fresh growable list; fixed-length
        // lists become fixed-length to preserve the closest semantics.
        final out = <Object?>[
          for (final item in v) walk(item, depth + 1),
        ];
        return out;
      } finally {
        active.remove(v);
      }
    }
    if (v is Map) {
      if (!active.add(v)) {
        throw const WorkerDataCloneException(
            'Cyclic values cannot be cloned by the JSON worker transport');
      }
      try {
        final out = <String, Object?>{};
        for (final entry in v.entries) {
          final key = entry.key;
          if (key is! String) {
            throw WorkerDataCloneException(
                'Map keys must be strings (got ${key.runtimeType})');
          }
          out[key] = walk(entry.value, depth + 1);
        }
        return out;
      } finally {
        active.remove(v);
      }
    }
    throw WorkerDataCloneException(
        'Value of type ${v.runtimeType} cannot be cloned');
  }

  return walk(value, 0);
}

/// Public alias for [encodeWorkerValue] used by callers that want a deep copy
/// without caring about the binary wrapper representation.
Object? cloneWorkerValue(
  Object? value, {
  int maxDepth = kDefaultMaxWorkerCloneDepth,
}) =>
    encodeWorkerValue(value, maxDepth: maxDepth);

Uint8List _typedBytes(TypedData value) =>
    value.buffer.asUint8List(value.offsetInBytes, value.lengthInBytes);

Map<String, Object?> _encodeBinary(String type, List<int> bytes) {
  return <String, Object?>{
    kWorkerBinaryMarker: <String, Object?>{
      'type': type,
      'base64': base64Encode(bytes),
    },
  };
}

/// Reconstructs values encoded by [encodeWorkerValue] / the Boa prelude.
Object? decodeWorkerValue(Object? value) {
  if (value == null || value is bool || value is String || value is num) {
    return value;
  }
  if (value is List) {
    return <Object?>[for (final item in value) decodeWorkerValue(item)];
  }
  if (value is Map) {
    final marker = value[kWorkerBinaryMarker];
    if (marker is Map) {
      final type = marker['type'];
      final b64 = marker['base64'];
      if (type is String && b64 is String) {
        try {
          return decodeWorkerBytes(type, base64Decode(b64));
        } catch (e) {
          if (e is WorkerProtocolException) rethrow;
          throw WorkerProtocolException('Invalid binary payload: $e');
        }
      }
    }
    final out = <String, Object?>{};
    for (final entry in value.entries) {
      out['${entry.key}'] = decodeWorkerValue(entry.value);
    }
    return out;
  }
  return value;
}

/// Reconstructs a typed list from a JS typed-array [type] name and bytes.
Object decodeWorkerBytes(String type, Uint8List bytes) {
  switch (type) {
    case 'ArrayBuffer':
    case 'Uint8Array':
    case 'Uint8ClampedArray':
      return bytes;
    case 'Int8Array':
      return Int8List.view(bytes.buffer, bytes.offsetInBytes, bytes.lengthInBytes);
    case 'DataView':
      return ByteData.sublistView(bytes);
    case 'Int16Array':
      return _decodeInt16(bytes);
    case 'Uint16Array':
      return _decodeUint16(bytes);
    case 'Int32Array':
      return _decodeInt32(bytes);
    case 'Uint32Array':
      return _decodeUint32(bytes);
    case 'Float32Array':
      return _decodeFloat32(bytes, Endian.little);
    case 'Float64Array':
      return _decodeFloat64(bytes, Endian.little);
    case 'Int64Array':
    case 'BigInt64Array':
      return _decodeInt64(bytes, true);
    case 'Uint64Array':
    case 'BigUint64Array':
      return _decodeInt64(bytes, false);
    default:
      throw WorkerProtocolException('Unsupported binary type "$type"');
  }
}

Int16List _decodeInt16(Uint8List bytes) {
  final len = bytes.length ~/ 2;
  if (Endian.host == Endian.little &&
      bytes.offsetInBytes.isEven &&
      bytes.length >= len * 2) {
    return Int16List.view(bytes.buffer, bytes.offsetInBytes, len);
  }
  final bd = ByteData.sublistView(bytes);
  final out = Int16List(len);
  for (var i = 0; i < len; i++) {
    out[i] = bd.getInt16(i * 2, Endian.little);
  }
  return out;
}

Uint16List _decodeUint16(Uint8List bytes) {
  final len = bytes.length ~/ 2;
  if (Endian.host == Endian.little &&
      bytes.offsetInBytes.isEven &&
      bytes.length >= len * 2) {
    return Uint16List.view(bytes.buffer, bytes.offsetInBytes, len);
  }
  final bd = ByteData.sublistView(bytes);
  final out = Uint16List(len);
  for (var i = 0; i < len; i++) {
    out[i] = bd.getUint16(i * 2, Endian.little);
  }
  return out;
}

Int32List _decodeInt32(Uint8List bytes) {
  final len = bytes.length ~/ 4;
  if (Endian.host == Endian.little &&
      bytes.offsetInBytes % 4 == 0 &&
      bytes.length >= len * 4) {
    return Int32List.view(bytes.buffer, bytes.offsetInBytes, len);
  }
  final bd = ByteData.sublistView(bytes);
  final out = Int32List(len);
  for (var i = 0; i < len; i++) {
    out[i] = bd.getInt32(i * 4, Endian.little);
  }
  return out;
}

Uint32List _decodeUint32(Uint8List bytes) {
  final len = bytes.length ~/ 4;
  if (Endian.host == Endian.little &&
      bytes.offsetInBytes % 4 == 0 &&
      bytes.length >= len * 4) {
    return Uint32List.view(bytes.buffer, bytes.offsetInBytes, len);
  }
  final bd = ByteData.sublistView(bytes);
  final out = Uint32List(len);
  for (var i = 0; i < len; i++) {
    out[i] = bd.getUint32(i * 4, Endian.little);
  }
  return out;
}

Float32List _decodeFloat32(Uint8List bytes, Endian endian) {
  final len = bytes.length ~/ 4;
  if (endian == Endian.host &&
      Endian.host == Endian.little &&
      bytes.offsetInBytes % 4 == 0 &&
      bytes.length >= len * 4) {
    return Float32List.view(bytes.buffer, bytes.offsetInBytes, len);
  }
  final bd = ByteData.sublistView(bytes);
  final out = Float32List(len);
  for (var i = 0; i < len; i++) {
    out[i] = bd.getFloat32(i * 4, endian);
  }
  return out;
}

Float64List _decodeFloat64(Uint8List bytes, Endian endian) {
  final len = bytes.length ~/ 8;
  if (endian == Endian.host &&
      Endian.host == Endian.little &&
      bytes.offsetInBytes % 8 == 0 &&
      bytes.length >= len * 8) {
    return Float64List.view(bytes.buffer, bytes.offsetInBytes, len);
  }
  final bd = ByteData.sublistView(bytes);
  final out = Float64List(len);
  for (var i = 0; i < len; i++) {
    out[i] = bd.getFloat64(i * 8, endian);
  }
  return out;
}

Int64List _decodeInt64(Uint8List bytes, bool signed) {
  final len = bytes.length ~/ 8;
  if (Endian.host == Endian.little &&
      bytes.offsetInBytes % 8 == 0 &&
      bytes.length >= len * 8) {
    return Int64List.view(bytes.buffer, bytes.offsetInBytes, len);
  }
  final bd = ByteData.sublistView(bytes);
  final out = Int64List(len);
  for (var i = 0; i < len; i++) {
    out[i] = signed
        ? bd.getInt64(i * 8, Endian.little)
        : bd.getUint64(i * 8, Endian.little);
  }
  return out;
}

// ---------------------------------------------------------------------------
// Error serialisation
// ---------------------------------------------------------------------------

/// Serialisable error record exchanged between workers and the host.
class WorkerError {
  final String name;
  final String message;
  final String? stack;
  final String? filename;
  final int? line;
  final int? column;
  final String? code;

  const WorkerError({
    this.name = 'Error',
    required this.message,
    this.stack,
    this.filename,
    this.line,
    this.column,
    this.code,
  });

  Map<String, Object?> toJson() => <String, Object?>{
        'name': name,
        'message': message,
        if (stack != null && stack!.isNotEmpty) 'stack': stack,
        if (filename != null && filename!.isNotEmpty) 'filename': filename,
        if (line != null) 'line': line,
        if (column != null) 'column': column,
        if (code != null && code!.isNotEmpty) 'code': code,
      };

  factory WorkerError.fromJson(Map<String, dynamic> json) {
    final lineRaw = json['line'] ?? json['lineno'];
    final columnRaw = json['column'] ?? json['colno'];
    return WorkerError(
      name: '${json['name'] ?? 'Error'}',
      message: '${json['message'] ?? ''}',
      stack: json['stack']?.toString(),
      filename: json['filename']?.toString(),
      line: _asInt(lineRaw),
      column: _asInt(columnRaw),
      code: json['code']?.toString(),
    );
  }

  /// Wraps a Dart error/exception (or passes through an existing
  /// [WorkerError]) for wire delivery.
  factory WorkerError.fromObject(Object error, [StackTrace? stack]) {
    if (error is WorkerError) return error;
    var name = error.runtimeType.toString();
    var message = error.toString();
    if (error is Error || error is Exception) {
      // Prefer a concise message when the runtime type duplicates it.
      final text = error.toString();
      if (name == 'Exception' && text.startsWith('Exception: ')) {
        message = text.substring('Exception: '.length);
      }
    }
    return WorkerError(
      name: name,
      message: message,
      stack: stack?.toString(),
    );
  }

  @override
  String toString() => '$name: $message';
}

/// Convenience wrapper around [WorkerError.fromObject].
WorkerError serializeWorkerError(Object error, [StackTrace? stack]) =>
    WorkerError.fromObject(error, stack);

int? _asInt(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse('$value');
}

// ---------------------------------------------------------------------------
// WorkerEvent
// ---------------------------------------------------------------------------

/// Event kinds emitted by [IsolateWorker] and carried in [WorkerEvent].
enum WorkerEventType {
  message('message'),
  error('error'),
  close('close'),
  online('online');

  final String wireName;
  const WorkerEventType(this.wireName);

  static WorkerEventType fromWire(String name) {
    for (final type in WorkerEventType.values) {
      if (type.wireName == name) return type;
    }
    throw WorkerProtocolException('Unknown worker event type "$name"');
  }
}

/// Typed event delivered on the main side for a worker.
class WorkerEvent {
  final WorkerEventType type;
  final Object? data;
  final WorkerError? error;
  final String? origin;
  final String? reason;
  final DateTime timestamp;

  WorkerEvent({
    required this.type,
    this.data,
    this.error,
    this.origin,
    this.reason,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  factory WorkerEvent.message(Object? data, {String origin = ''}) =>
      WorkerEvent(type: WorkerEventType.message, data: data, origin: origin);

  factory WorkerEvent.errorEvent(WorkerError error) =>
      WorkerEvent(type: WorkerEventType.error, error: error);

  factory WorkerEvent.close({String? reason}) =>
      WorkerEvent(type: WorkerEventType.close, reason: reason);

  factory WorkerEvent.online() => WorkerEvent(type: WorkerEventType.online);

  Map<String, Object?> toJson() => <String, Object?>{
        'type': type.wireName,
        if (data != null) 'data': encodeWorkerValue(data),
        if (error != null) 'error': error!.toJson(),
        if (origin != null && origin!.isNotEmpty) 'origin': origin,
        if (reason != null && reason!.isNotEmpty) 'reason': reason,
        'timestamp': timestamp.millisecondsSinceEpoch,
      };

  factory WorkerEvent.fromJson(Map<String, dynamic> json) {
    final type = WorkerEventType.fromWire('${json['type']}');
    return WorkerEvent(
      type: type,
      data: decodeWorkerValue(json['data']),
      error: json['error'] is Map
          ? WorkerError.fromJson(Map<String, dynamic>.from(json['error'] as Map))
          : null,
      origin: json['origin']?.toString(),
      reason: json['reason']?.toString(),
      timestamp: _asInt(json['timestamp']) == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(_asInt(json['timestamp'])!),
    );
  }

  @override
  String toString() => 'WorkerEvent(${type.wireName})';
}

// ---------------------------------------------------------------------------
// Request / Response envelopes
// ---------------------------------------------------------------------------

/// Host -> worker isolate request envelope.
///
/// [type] identifies the operation.  Worker hosts use `init`, `postMessage`,
/// `terminate`, `ping`; Service Worker hosts additionally use `activate`,
/// `fetch`, `message`, `update`, `unregister`, `addClient`,
/// `removeClient` and `shutdown`.  [url] / [scriptType] are top-level
/// convenience fields for worker bootstrap; operation-specific data lives in
/// [payload].
class WorkerRequest {
  final int id;
  final String type;
  final String? url;
  final String? scriptType;
  final Object? payload;
  final List<String> transferables;

  const WorkerRequest({
    required this.id,
    required this.type,
    this.url,
    this.scriptType,
    this.payload,
    this.transferables = const <String>[],
  });

  Map<String, Object?> toJson() => <String, Object?>{
        'v': kWorkerProtocolVersion,
        'id': id,
        'type': type,
        if (url != null) 'url': url,
        if (scriptType != null) 'scriptType': scriptType,
        if (payload != null) 'payload': encodeWorkerValue(payload),
        if (transferables.isNotEmpty)
          'transferables': List<String>.from(transferables),
      };

  factory WorkerRequest.fromJson(Map<String, dynamic> json) {
    final id = _asInt(json['id']);
    final type = json['type'];
    if (id == null || type is! String || type.isEmpty) {
      throw const WorkerProtocolException(
          'Invalid WorkerRequest: missing numeric id or string type');
    }
    return WorkerRequest(
      id: id,
      type: type,
      url: json['url']?.toString(),
      scriptType: json['scriptType']?.toString(),
      payload: decodeWorkerValue(json['payload']),
      transferables: _stringList(json['transferables']),
    );
  }

  /// Encodes this request as a JSON frame.
  String encode({int maxFrameBytes = kDefaultMaxWorkerFrameBytes}) =>
      encodeWorkerRequestFrame(this, maxFrameBytes: maxFrameBytes);

  /// Decodes a JSON frame produced by [encode].
  factory WorkerRequest.decode(
    String source, {
    int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
  }) =>
      decodeWorkerRequestFrame(source, maxFrameBytes: maxFrameBytes);
}

/// Worker isolate -> host response envelope.
///
/// A response with [id] `0` is an unsolicited event (for example a posted
/// message, state change, client message or error).  Responses with a
/// non-zero [id] answer the [WorkerRequest] with the same id.  [error] being
/// non-null marks a failed operation; [ok] is `error == null`.
class WorkerResponse {
  final int id;
  final String type;
  final Object? payload;
  final WorkerError? error;
  final List<String> transferables;

  const WorkerResponse({
    required this.id,
    required this.type,
    this.payload,
    this.error,
    this.transferables = const <String>[],
  });

  bool get ok => error == null;

  factory WorkerResponse.success(
    int id,
    String type, {
    Object? payload,
    List<String> transferables = const <String>[],
  }) =>
      WorkerResponse(
          id: id,
          type: type,
          payload: payload,
          transferables: transferables);

  factory WorkerResponse.failure(int id, String type, WorkerError error) =>
      WorkerResponse(id: id, type: type, error: error);

  factory WorkerResponse.event(String type, {Object? payload}) =>
      WorkerResponse(id: 0, type: type, payload: payload);

  Map<String, Object?> toJson() => <String, Object?>{
        'v': kWorkerProtocolVersion,
        'id': id,
        'type': type,
        if (payload != null) 'payload': encodeWorkerValue(payload),
        if (error != null) 'error': error!.toJson(),
        if (transferables.isNotEmpty)
          'transferables': List<String>.from(transferables),
      };

  factory WorkerResponse.fromJson(Map<String, dynamic> json) {
    final id = _asInt(json['id']);
    final type = json['type'];
    if (id == null || type is! String || type.isEmpty) {
      throw const WorkerProtocolException(
          'Invalid WorkerResponse: missing numeric id or string type');
    }
    final err = json['error'];
    return WorkerResponse(
      id: id,
      type: type,
      payload: decodeWorkerValue(json['payload']),
      error: err is Map
          ? WorkerError.fromJson(Map<String, dynamic>.from(err))
          : null,
      transferables: _stringList(json['transferables']),
    );
  }

  String encode({int maxFrameBytes = kDefaultMaxWorkerFrameBytes}) =>
      encodeWorkerResponseFrame(this, maxFrameBytes: maxFrameBytes);

  factory WorkerResponse.decode(
    String source, {
    int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
  }) =>
      decodeWorkerResponseFrame(source, maxFrameBytes: maxFrameBytes);
}

List<String> _stringList(Object? raw) {
  if (raw == null) return const <String>[];
  if (raw is! List) {
    throw const WorkerProtocolException('transferables must be a list');
  }
  return <String>[for (final item in raw) '$item'];
}

// ---------------------------------------------------------------------------
// Fast binary transport frames (used between the host and worker isolates)
// ---------------------------------------------------------------------------

/// Batch marker used to coalesce several transport frames in one `SendPort`
/// message.
const String kWorkerBatchMarker = '__rbWorkerBatch';

/// Result of transport-encoding a value.  [value] is a JSON-safe tree whose
/// binary leaves carry raw bytes (or a [TransferableTypedData]) instead of
/// base64 strings.
class WorkerTransportEncoding {
  final Object? value;
  final bool hasBinary;
  final int bytes;
  final int binaryBytes;
  final int binaryCount;

  const WorkerTransportEncoding({
    required this.value,
    required this.hasBinary,
    required this.bytes,
    required this.binaryBytes,
    required this.binaryCount,
  });
}

/// Computes the UTF-8 byte length of [source] without allocating an encoded
/// copy.  Matches `utf8.encode(source).length` for well-formed strings.
int workerUtf8ByteLength(String source) {
  var bytes = 0;
  for (var i = 0; i < source.length; i++) {
    final unit = source.codeUnitAt(i);
    if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if (unit >= 0xD800 &&
        unit <= 0xDBFF &&
        i + 1 < source.length &&
        source.codeUnitAt(i + 1) >= 0xDC00 &&
        source.codeUnitAt(i + 1) <= 0xDFFF) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

int _jsonStringByteLength(String value) {
  var bytes = 2; // quotes
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (unit == 0x22 || unit == 0x5C) {
      bytes += 2;
    } else if (unit < 0x20) {
      bytes += (unit == 0x08 ||
              unit == 0x0C ||
              unit == 0x0A ||
              unit == 0x0D ||
              unit == 0x09)
          ? 2
          : 6;
    } else if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if (unit >= 0xD800 &&
        unit <= 0xDBFF &&
        i + 1 < value.length &&
        value.codeUnitAt(i + 1) >= 0xDC00 &&
        value.codeUnitAt(i + 1) <= 0xDFFF) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

String _typedArrayType(TypedData value) {
  if (value is Uint8List) return 'Uint8Array';
  if (value is Int8List) return 'Int8Array';
  if (value is Uint8ClampedList) return 'Uint8ClampedArray';
  if (value is Int16List) return 'Int16Array';
  if (value is Uint16List) return 'Uint16Array';
  if (value is Int32List) return 'Int32Array';
  if (value is Uint32List) return 'Uint32Array';
  if (value is Int64List) return 'Int64Array';
  if (value is Uint64List) return 'Uint64Array';
  if (value is Float32List) return 'Float32Array';
  if (value is Float64List) return 'Float64Array';
  if (value is ByteData) return 'DataView';
  return 'Uint8Array';
}

Object _storeTransportBytes(Uint8List bytes, {bool transferLarge = true}) {
  if (transferLarge && bytes.length >= kWorkerTransferableThresholdBytes) {
    return TransferableTypedData.fromList(<TypedData>[bytes]);
  }
  return Uint8List.fromList(bytes);
}

/// Deep-copies/clones [value] for the binary transport, keeping typed data as
/// raw bytes (or a [TransferableTypedData] for large payloads) so no base64 is
/// produced on the host side.
WorkerTransportEncoding encodeWorkerTransportValue(
  Object? value, {
  int maxDepth = kDefaultMaxWorkerCloneDepth,
  Set<Object>? activeSet,
  bool transferLarge = true,
}) {
  final active = activeSet ?? Set<Object>.identity();
  var totalBytes = 0;
  var binaryBytes = 0;
  var binaryCount = 0;
  var hasBinary = false;

  Object? walk(Object? v, int depth) {
    if (depth > maxDepth) {
      throw WorkerDataCloneException(
          'Value exceeds maximum clone depth of $maxDepth');
    }
    if (v == null) {
      totalBytes += 4;
      return null;
    }
    if (v is bool) {
      totalBytes += 5;
      return v;
    }
    if (v is String) {
      totalBytes += _jsonStringByteLength(v);
      return v;
    }
    if (v is num) {
      if (v is double && !v.isFinite) {
        throw const WorkerDataCloneException(
            'Non-finite numbers cannot be cloned');
      }
      totalBytes += v.toString().length;
      return v;
    }
    if (v is TypedData) {
      final view = _typedBytes(v);
      final rawLen = view.lengthInBytes;
      final type = _typedArrayType(v);
      binaryBytes += rawLen;
      binaryCount++;
      hasBinary = true;
      totalBytes += ((rawLen + 2) ~/ 3) * 4 + 96;
      final stored = transferLarge && rawLen >= kWorkerTransferableThresholdBytes
          ? TransferableTypedData.fromList(<TypedData>[view])
          : Uint8List.fromList(view);
      return <String, Object?>{
        kWorkerBinaryMarker: <String, Object?>{
          'type': type,
          'bytes': stored,
          'length': rawLen,
        },
      };
    }
    if (v is List) {
      if (!active.add(v)) {
        throw const WorkerDataCloneException(
            'Cyclic values cannot be cloned by the JSON worker transport');
      }
      totalBytes += 2;
      try {
        final out = <Object?>[];
        for (final item in v) {
          totalBytes += 1;
          out.add(walk(item, depth + 1));
        }
        return out;
      } finally {
        active.remove(v);
      }
    }
    if (v is Map) {
      if (!active.add(v)) {
        throw const WorkerDataCloneException(
            'Cyclic values cannot be cloned by the JSON worker transport');
      }
      totalBytes += 2;
      try {
        final out = <String, Object?>{};
        for (final entry in v.entries) {
          final key = entry.key;
          if (key is! String) {
            throw WorkerDataCloneException(
                'Map keys must be strings (got ${key.runtimeType})');
          }
          totalBytes += _jsonStringByteLength(key) + 2;
          out[key] = walk(entry.value, depth + 1);
        }
        return out;
      } finally {
        active.remove(v);
      }
    }
    throw WorkerDataCloneException(
        'Value of type ${v.runtimeType} cannot be cloned');
  }

  final encoded = walk(value, 0);
  return WorkerTransportEncoding(
    value: encoded,
    hasBinary: hasBinary,
    bytes: totalBytes,
    binaryBytes: binaryBytes,
    binaryCount: binaryCount,
  );
}

Uint8List _materializeTransportBytes(Object? raw) {
  if (raw is TransferableTypedData) {
    final buffer = raw.materialize();
    return Uint8List.view(buffer);
  }
  if (raw is Uint8List) return raw;
  if (raw is ByteBuffer) return Uint8List.view(raw);
  if (raw is TypedData) {
    return raw.buffer.asUint8List(raw.offsetInBytes, raw.lengthInBytes);
  }
  if (raw is List) {
    final out = Uint8List(raw.length);
    for (var i = 0; i < raw.length; i++) {
      final item = raw[i];
      out[i] = item is num ? item.toInt() & 0xFF : int.parse('$item') & 0xFF;
    }
    return out;
  }
  throw WorkerProtocolException(
      'Invalid binary transport payload (${raw.runtimeType})');
}

/// Reconstructs a Dart value from a transport-encoded tree.  When [inPlace] is
/// true, already-decoded maps/lists owned by the receiver are reused to avoid
/// a second copy of large structured-clone containers.
Object? decodeWorkerValueTransport(Object? value, {bool inPlace = false}) {
  if (value == null || value is bool || value is String || value is num) {
    return value;
  }
  if (value is List) {
    final List<Object?> out = inPlace ? value : <Object?>[];
    if (identical(out, value)) {
      for (var i = 0; i < value.length; i++) {
        out[i] = decodeWorkerValueTransport(value[i], inPlace: inPlace);
      }
    } else {
      for (final item in value) {
        out.add(decodeWorkerValueTransport(item, inPlace: inPlace));
      }
    }
    return out;
  }
  if (value is Map) {
    final marker = value[kWorkerBinaryMarker];
    if (marker is Map && marker.containsKey('bytes')) {
      final type = marker['type'];
      final bytes = _materializeTransportBytes(marker['bytes']);
      return decodeWorkerBytes(
          type is String && type.isNotEmpty ? type : 'Uint8Array', bytes);
    }
    final out = inPlace && value is Map<String, Object?>
        ? value
        : <String, Object?>{};
    for (final entry in value.entries) {
      out['${entry.key}'] =
          decodeWorkerValueTransport(entry.value, inPlace: inPlace);
    }
    return out;
  }
  if (value is TypedData) {
    return decodeWorkerBytes(_typedArrayType(value), _typedBytes(value));
  }
  return value;
}

/// Converts a JSON-decoded value from the JS prelude (whose typed arrays use
/// `{__rbBinary: {type, base64}}`) into a raw-bytes transport tree, decoding
/// base64 exactly once.
Object? jsonValueToWorkerTransport(Object? value) {
  if (value == null || value is bool || value is String || value is num) {
    return value;
  }
  if (value is List) {
    return <Object?>[for (final item in value) jsonValueToWorkerTransport(item)];
  }
  if (value is Map) {
    final marker = value[kWorkerBinaryMarker];
    if (marker is Map) {
      final type = marker['type'];
      if (type is String) {
        final raw = marker['bytes'];
        if (raw != null) {
          final bytes = _materializeTransportBytes(raw);
          return <String, Object?>{
            kWorkerBinaryMarker: <String, Object?>{
              'type': type,
              'bytes': _storeTransportBytes(bytes),
              'length': bytes.length,
            },
          };
        }
        final b64 = marker['base64'];
        if (b64 is String) {
          try {
            final bytes = base64Decode(b64);
            return <String, Object?>{
              kWorkerBinaryMarker: <String, Object?>{
                'type': type,
                'bytes': _storeTransportBytes(bytes),
                'length': bytes.length,
              },
            };
          } catch (e) {
            throw WorkerProtocolException('Invalid binary payload: $e');
          }
        }
      }
    }
    final out = <String, Object?>{};
    for (final entry in value.entries) {
      out['${entry.key}'] = jsonValueToWorkerTransport(entry.value);
    }
    return out;
  }
  return value;
}

/// Estimates the JSON/base64 wire size of a transport tree without
/// materializing [TransferableTypedData] leaves (their `length` metadata is
/// used instead).
int countWorkerTransportBinary(Object? value) {
  if (value is TypedData) return 1;
  if (value is List) {
    var count = 0;
    for (final item in value) {
      count += countWorkerTransportBinary(item);
    }
    return count;
  }
  if (value is Map) {
    final marker = value[kWorkerBinaryMarker];
    if (marker is Map && marker.containsKey('bytes')) return 1;
    var count = 0;
    for (final item in value.values) {
      count += countWorkerTransportBinary(item);
    }
    return count;
  }
  return 0;
}

int estimateWorkerTransportValueBytes(Object? value) {
  if (value == null) return 4;
  if (value is bool) return 5;
  if (value is String) return _jsonStringByteLength(value);
  if (value is num) return value.toString().length;
  if (value is TypedData) {
    final len = value.lengthInBytes;
    return ((len + 2) ~/ 3) * 4 + 96;
  }
  if (value is List) {
    var total = 2;
    for (final item in value) {
      total += estimateWorkerTransportValueBytes(item) + 1;
    }
    return total;
  }
  if (value is Map) {
    final marker = value[kWorkerBinaryMarker];
    if (marker is Map && marker.containsKey('bytes')) {
      final raw = marker['bytes'];
      final lengthRaw = marker['length'];
      var len = 0;
      if (lengthRaw is num) {
        len = lengthRaw.toInt();
      } else if (raw is TypedData) {
        len = raw.lengthInBytes;
      }
      return ((len + 2) ~/ 3) * 4 + 96;
    }
    var total = 2;
    for (final entry in value.entries) {
      total += _jsonStringByteLength('${entry.key}');
      total += 2;
      total += estimateWorkerTransportValueBytes(entry.value);
      total += 1;
    }
    return total;
  }
  return 8;
}

String _jsonEncodeJsString(String value) {
  var encoded = jsonEncode(value);
  if (encoded.contains('\u2028') || encoded.contains('\u2029')) {
    encoded = encoded.replaceAll('\u2028', '\\u2028').replaceAll('\u2029', '\\u2029');
  }
  return encoded;
}

void _writeTransportJson(StringBuffer out, Object? value) {
  if (value == null) {
    out.write('null');
    return;
  }
  if (value is bool) {
    out.write(value ? 'true' : 'false');
    return;
  }
  if (value is String) {
    out.write(_jsonEncodeJsString(value));
    return;
  }
  if (value is num) {
    if (value is double && !value.isFinite) {
      throw const WorkerDataCloneException(
          'Non-finite numbers cannot be cloned');
    }
    out.write(value);
    return;
  }
  if (value is TypedData) {
    final bytes = _typedBytes(value);
    out.write('{"__rbBinary":{"type":');
    out.write(_jsonEncodeJsString(_typedArrayType(value)));
    out.write(',"base64":"');
    out.write(base64Encode(bytes));
    out.write('"}}');
    return;
  }
  if (value is List) {
    out.write('[');
    for (var i = 0; i < value.length; i++) {
      if (i > 0) out.write(',');
      _writeTransportJson(out, value[i]);
    }
    out.write(']');
    return;
  }
  if (value is Map) {
    final marker = value[kWorkerBinaryMarker];
    if (marker is Map && marker.containsKey('bytes')) {
      final typeRaw = marker['type'];
      final type = typeRaw is String && typeRaw.isNotEmpty
          ? typeRaw
          : 'Uint8Array';
      final bytes = _materializeTransportBytes(marker['bytes']);
      out.write('{"__rbBinary":{"type":');
      out.write(_jsonEncodeJsString(type));
      out.write(',"base64":"');
      out.write(base64Encode(bytes));
      out.write('"}}');
      return;
    }
    if (marker is Map && marker['base64'] is String) {
      final typeRaw = marker['type'];
      final type = typeRaw is String && typeRaw.isNotEmpty
          ? typeRaw
          : 'Uint8Array';
      out.write('{"__rbBinary":{"type":');
      out.write(_jsonEncodeJsString(type));
      out.write(',"base64":');
      out.write(_jsonEncodeJsString(marker['base64'] as String));
      out.write('}}');
      return;
    }
    out.write('{');
    var first = true;
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) {
        throw WorkerDataCloneException(
            'Map keys must be strings (got ${key.runtimeType})');
      }
      if (!first) out.write(',');
      first = false;
      out.write(_jsonEncodeJsString(key));
      out.write(':');
      _writeTransportJson(out, entry.value);
    }
    out.write('}');
    return;
  }
  throw WorkerDataCloneException(
      'Value of type ${value.runtimeType} cannot be cloned');
}

/// Serialises a transport tree as JSON suitable for embedding directly as a
/// JavaScript expression (one JSON write instead of JSON-inside-JSON escaping).
String workerTransportToJsJson(Object? value) {
  final out = StringBuffer();
  _writeTransportJson(out, value);
  return out.toString();
}

bool isWorkerTransportFrame(Object? frame) =>
    frame is Map && frame[kWorkerTransportMarker] == kWorkerProtocolVersion;

/// Wraps several transport frames into one `SendPort` batch message.
Map<String, Object?> makeWorkerBatchFrame(List<Map<String, Object?>> frames) =>
    <String, Object?>{
      kWorkerBatchMarker: kWorkerProtocolVersion,
      'frames': frames,
    };

bool isWorkerBatchFrame(Object? frame) =>
    frame is Map && frame[kWorkerBatchMarker] == kWorkerProtocolVersion;

List<Map<String, Object?>> decodeWorkerBatchFrames(Object? frame) {
  if (!isWorkerBatchFrame(frame)) return const <Map<String, Object?>>[];
  final raw = (frame as Map)['frames'];
  if (raw is! List) return const <Map<String, Object?>>[];
  final out = <Map<String, Object?>>[];
  for (final item in raw) {
    if (item is Map) out.add(Map<String, Object?>.from(item));
  }
  return out;
}

int estimateWorkerTransportFrameBytes(Map frame) {
  var total = 96;
  final kind = frame['kind'];
  if (kind is String) total += kind.length + 12;
  final body = frame['body'];
  if (body is Map) {
    final id = body['id'];
    if (id != null) total += '$id'.length + 8;
    final type = body['type'];
    if (type is String) total += type.length + 12;
    final url = body['url'];
    if (url is String) total += _jsonStringByteLength(url) + 8;
    final scriptType = body['scriptType'];
    if (scriptType is String) total += scriptType.length + 14;
    if (body.containsKey('payload')) {
      total += estimateWorkerTransportValueBytes(body['payload']) + 12;
    }
    final err = body['error'];
    if (err is Map) total += estimateWorkerTransportValueBytes(err) + 10;
    final transferables = body['transferables'];
    if (transferables is List) {
      for (final item in transferables) {
        total += _jsonStringByteLength('$item') + 1;
      }
    }
  }
  return total;
}

Map<String, Object?> _encodeTransportFrameBody({
  required String kind,
  required Map<String, Object?> body,
  required int maxFrameBytes,
  int binaryCount = 0,
}) {
  final frame = <String, Object?>{
    kWorkerTransportMarker: kWorkerProtocolVersion,
    'kind': kind,
    if (binaryCount > 0) 'binary': binaryCount,
    'body': body,
  };
  final size = estimateWorkerTransportFrameBytes(frame);
  if (size > maxFrameBytes) {
    throw WorkerMessageTooLargeException(size, maxFrameBytes);
  }
  return frame;
}

/// Encodes a [WorkerRequest] into a binary transport frame for `SendPort`.
Map<String, Object?> encodeWorkerRequestTransportFrame(
  WorkerRequest request, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) {
  final body = <String, Object?>{
    'v': kWorkerProtocolVersion,
    'id': request.id,
    'type': request.type,
    if (request.url != null) 'url': request.url,
    if (request.scriptType != null) 'scriptType': request.scriptType,
    if (request.transferables.isNotEmpty)
      'transferables': List<String>.from(request.transferables),
  };
  var binaryCount = 0;
  if (request.payload != null) {
    final encoded = encodeWorkerTransportValue(request.payload);
    body['payload'] = encoded.value;
    binaryCount = encoded.binaryCount;
  }
  return _encodeTransportFrameBody(
    kind: _kFrameKindRequest,
    body: body,
    maxFrameBytes: maxFrameBytes,
    binaryCount: binaryCount,
  );
}

/// Encodes a [WorkerResponse] into a binary transport frame for `SendPort`.
Map<String, Object?> encodeWorkerResponseTransportFrame(
  WorkerResponse response, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) =>
    encodeWorkerResponseTransportRaw(
      id: response.id,
      type: response.type,
      payloadIsTransport: false,
      payload: response.payload,
      error: response.error,
      transferables: response.transferables,
      maxFrameBytes: maxFrameBytes,
    );

/// Encodes a response whose [payload] is already a transport tree (for
/// example a message decoded from the JS outbox without a second clone).
Map<String, Object?> encodeWorkerResponseTransportRaw({
  required int id,
  required String type,
  Object? payload,
  bool payloadIsTransport = false,
  WorkerError? error,
  List<String> transferables = const <String>[],
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) {
  final body = <String, Object?>{
    'v': kWorkerProtocolVersion,
    'id': id,
    'type': type,
    if (transferables.isNotEmpty)
      'transferables': List<String>.from(transferables),
    if (error != null) 'error': error.toJson(),
  };
  var binaryCount = 0;
  if (payload != null) {
    if (payloadIsTransport) {
      body['payload'] = payload;
      binaryCount = countWorkerTransportBinary(payload);
    } else {
      final encoded = encodeWorkerTransportValue(payload);
      body['payload'] = encoded.value;
      binaryCount = encoded.binaryCount;
    }
  }
  return _encodeTransportFrameBody(
    kind: _kFrameKindResponse,
    body: body,
    maxFrameBytes: maxFrameBytes,
    binaryCount: binaryCount,
  );
}

/// Decoded transport request retaining the raw transport payload tree so
/// callers can serialise it to JavaScript without a decode/re-encode cycle.
class WorkerTransportRequest {
  final int id;
  final String type;
  final String? url;
  final String? scriptType;
  final Object? payload;
  final bool hasPayload;
  final List<String> transferables;
  final int bytes;
  final int binaryCount;

  const WorkerTransportRequest({
    required this.id,
    required this.type,
    this.url,
    this.scriptType,
    this.payload,
    this.hasPayload = false,
    this.transferables = const <String>[],
    this.bytes = 0,
    this.binaryCount = 0,
  });

  /// Decodes the transport payload into Dart values (materializing binary
  /// transferables once).
  WorkerRequest decode({bool inPlace = false}) => WorkerRequest(
        id: id,
        type: type,
        url: url,
        scriptType: scriptType,
        payload: hasPayload
            ? decodeWorkerValueTransport(payload, inPlace: inPlace)
            : null,
        transferables: transferables,
      );
}

WorkerTransportRequest decodeWorkerRequestTransport(
  Object? frame, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) {
  if (!isWorkerTransportFrame(frame)) {
    throw const WorkerProtocolException('Not a worker transport frame');
  }
  final map = frame as Map;
  if (map['kind'] != _kFrameKindRequest) {
    throw WorkerProtocolException(
        'Expected request frame, got "${map['kind']}"');
  }
  final bodyRaw = map['body'];
  if (bodyRaw is! Map) {
    throw const WorkerProtocolException('Worker frame body must be an object');
  }
  final body = Map<String, Object?>.from(bodyRaw);
  final size = estimateWorkerTransportFrameBytes(map);
  if (size > maxFrameBytes) {
    throw WorkerMessageTooLargeException(size, maxFrameBytes);
  }
  final id = _asInt(body['id']);
  final type = body['type'];
  if (id == null || type is! String || type.isEmpty) {
    throw const WorkerProtocolException(
        'Invalid WorkerRequest: missing numeric id or string type');
  }
  return WorkerTransportRequest(
    id: id,
    type: type,
    url: body['url']?.toString(),
    scriptType: body['scriptType']?.toString(),
    payload: body['payload'],
    hasPayload: body.containsKey('payload'),
    transferables: _stringList(body['transferables']),
    bytes: size,
    binaryCount: _asInt(map['binary']) ?? 0,
  );
}

/// Decoded transport response plus the estimated wire size.
class WorkerTransportResponse {
  final WorkerResponse response;
  final int bytes;
  final int binaryCount;

  const WorkerTransportResponse({
    required this.response,
    required this.bytes,
    this.binaryCount = 0,
  });
}

WorkerTransportResponse decodeWorkerResponseTransport(
  Object? frame, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
  bool inPlace = false,
}) {
  if (!isWorkerTransportFrame(frame)) {
    throw const WorkerProtocolException('Not a worker transport frame');
  }
  final map = frame as Map;
  if (map['kind'] != _kFrameKindResponse) {
    throw WorkerProtocolException(
        'Expected response frame, got "${map['kind']}"');
  }
  final bodyRaw = map['body'];
  if (bodyRaw is! Map) {
    throw const WorkerProtocolException('Worker frame body must be an object');
  }
  final body = Map<String, Object?>.from(bodyRaw);
  final size = estimateWorkerTransportFrameBytes(map);
  if (size > maxFrameBytes) {
    throw WorkerMessageTooLargeException(size, maxFrameBytes);
  }
  final id = _asInt(body['id']);
  final type = body['type'];
  if (id == null || type is! String || type.isEmpty) {
    throw const WorkerProtocolException(
        'Invalid WorkerResponse: missing numeric id or string type');
  }
  final err = body['error'];
  final payload = body.containsKey('payload')
      ? decodeWorkerValueTransport(body['payload'], inPlace: inPlace)
      : null;
  return WorkerTransportResponse(
    bytes: size,
    binaryCount: _asInt(map['binary']) ?? 0,
    response: WorkerResponse(
      id: id,
      type: type,
      payload: payload,
      error: err is Map
          ? WorkerError.fromJson(Map<String, dynamic>.from(err))
          : null,
      transferables: _stringList(body['transferables']),
    ),
  );
}

// ---------------------------------------------------------------------------
// Framing for SendPort / ReceivePort
// ---------------------------------------------------------------------------

const String _kFrameTag = 'rbWorker';
const String _kFrameKindRequest = 'request';
const String _kFrameKindResponse = 'response';
const String _kHandshakeTag = 'rbWorkerHandshake';

String _encodeFrame(
  String kind,
  Map<String, Object?> body, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) {
  final frame = <String, Object?>{
    _kFrameTag: kWorkerProtocolVersion,
    'kind': kind,
    'body': body,
  };
  final encoded = jsonEncode(frame);
  final size = workerUtf8ByteLength(encoded);
  if (size > maxFrameBytes) {
    throw WorkerMessageTooLargeException(size, maxFrameBytes);
  }
  return encoded;
}

Map<String, dynamic> _decodeFrameMap(
  Object? frame, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) {
  Object? decoded = frame;
  if (frame is String) {
    final size = workerUtf8ByteLength(frame);
    if (size > maxFrameBytes) {
      throw WorkerMessageTooLargeException(size, maxFrameBytes);
    }
    if (frame.isEmpty) {
      throw const WorkerProtocolException('Empty worker frame');
    }
    try {
      decoded = jsonDecode(frame);
    } catch (e) {
      throw WorkerProtocolException('Malformed worker JSON frame: $e');
    }
  } else if (frame is Map) {
    // Re-encode size check for map frames passed directly in tests.
    final size = utf8.encode(jsonEncode(frame)).length;
    if (size > maxFrameBytes) {
      throw WorkerMessageTooLargeException(size, maxFrameBytes);
    }
  } else {
    throw WorkerProtocolException(
        'Unsupported worker frame type ${frame.runtimeType}');
  }
  if (decoded is! Map) {
    throw const WorkerProtocolException('Worker frame must be a JSON object');
  }
  final map = Map<String, dynamic>.from(decoded);
  final version = map[_kFrameTag];
  if (version != kWorkerProtocolVersion) {
    throw WorkerProtocolException(
        'Unsupported worker frame version "$version"');
  }
  return map;
}

Map<String, dynamic> _decodeFrameBody(
  Object? frame,
  String expectedKind, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) {
  final map = _decodeFrameMap(frame, maxFrameBytes: maxFrameBytes);
  if (map['kind'] != expectedKind) {
    throw WorkerProtocolException(
        'Expected $expectedKind frame, got "${map['kind']}"');
  }
  final body = map['body'];
  if (body is! Map) {
    throw const WorkerProtocolException('Worker frame body must be an object');
  }
  return Map<String, dynamic>.from(body);
}

/// Encodes a [WorkerRequest] as a framed JSON string suitable for `SendPort`.
String encodeWorkerRequestFrame(
  WorkerRequest request, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) =>
    _encodeFrame(_kFrameKindRequest, request.toJson(),
        maxFrameBytes: maxFrameBytes);

/// Encodes a [WorkerResponse] as a framed JSON string suitable for `SendPort`.
String encodeWorkerResponseFrame(
  WorkerResponse response, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) =>
    _encodeFrame(_kFrameKindResponse, response.toJson(),
        maxFrameBytes: maxFrameBytes);

/// Decodes a framed request; throws [WorkerProtocolException] on malformed,
/// oversized or wrong-kind frames.
WorkerRequest decodeWorkerRequestFrame(
  Object? frame, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) {
  if (isWorkerTransportFrame(frame)) {
    return decodeWorkerRequestTransport(frame, maxFrameBytes: maxFrameBytes)
        .decode();
  }
  return WorkerRequest.fromJson(
    _decodeFrameBody(frame, _kFrameKindRequest,
        maxFrameBytes: maxFrameBytes),
  );
}

/// Decodes a framed response; throws [WorkerProtocolException] on malformed,
/// oversized or wrong-kind frames.
WorkerResponse decodeWorkerResponseFrame(
  Object? frame, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) {
  if (isWorkerTransportFrame(frame)) {
    return decodeWorkerResponseTransport(frame, maxFrameBytes: maxFrameBytes)
        .response;
  }
  return WorkerResponse.fromJson(
    _decodeFrameBody(frame, _kFrameKindResponse,
        maxFrameBytes: maxFrameBytes),
  );
}

bool isWorkerRequestFrame(Object? frame) {
  try {
    if (isWorkerTransportFrame(frame)) {
      return (frame as Map)['kind'] == _kFrameKindRequest;
    }
    return _decodeFrameMap(frame)['kind'] == _kFrameKindRequest;
  } on WorkerProtocolException {
    return false;
  }
}

bool isWorkerResponseFrame(Object? frame) {
  try {
    if (isWorkerTransportFrame(frame)) {
      return (frame as Map)['kind'] == _kFrameKindResponse;
    }
    return _decodeFrameMap(frame)['kind'] == _kFrameKindResponse;
  } on WorkerProtocolException {
    return false;
  }
}

/// Sends a framed [WorkerRequest] over [port].
void sendWorkerRequest(
  SendPort port,
  WorkerRequest request, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) {
  port.send(encodeWorkerRequestFrame(request, maxFrameBytes: maxFrameBytes));
}

/// Sends a framed [WorkerResponse] over [port].
void sendWorkerResponse(
  SendPort port,
  WorkerResponse response, {
  int maxFrameBytes = kDefaultMaxWorkerFrameBytes,
}) {
  port.send(encodeWorkerResponseFrame(response, maxFrameBytes: maxFrameBytes));
}

// ---------------------------------------------------------------------------
// Isolate boot handshake
// ---------------------------------------------------------------------------

/// Raw (non-JSON, because it carries a [SendPort]) handshake message sent once
/// from a freshly spawned worker isolate back to its host.
class WorkerHandshake {
  final WorkerResponse ready;
  final SendPort? commandPort;

  const WorkerHandshake({required this.ready, this.commandPort});

  Map<String, Object?> toWire() => <String, Object?>{
        _kHandshakeTag: kWorkerProtocolVersion,
        'port': commandPort,
        'response': ready.toJson(),
      };

  static bool isHandshake(Object? message) =>
      message is Map && message[_kHandshakeTag] == kWorkerProtocolVersion;

  factory WorkerHandshake.fromWire(Map<Object?, Object?> message) {
    final responseJson = message['response'];
    if (responseJson is! Map) {
      throw const WorkerProtocolException(
          'Worker handshake missing response body');
    }
    final port = message['port'];
    return WorkerHandshake(
      ready: WorkerResponse.fromJson(Map<String, dynamic>.from(responseJson)),
      commandPort: port is SendPort ? port : null,
    );
  }
}
