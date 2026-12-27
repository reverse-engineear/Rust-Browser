// In-process IPC broker for renderer <-> browser message routing.
//
// Pure Dart message router used by the multi-process sandbox layer (and
// testable without any OS processes). It:
//  - registers IPC endpoints keyed by endpoint id and process id;
//  - routes request/response messages with request-id correlation and
//    per-request timeouts;
//  - broadcasts events to registered endpoint listeners;
//  - authorizes each method against [SandboxPolicy] profiles, capability
//    grants and broker flags (networkViaBroker / filesystemWriteViaBroker)
//    before forwarding;
//  - validates envelopes/sizes through sandbox_protocol.dart;
//  - bounds endpoints, pending requests and audit entries; dispose() fails all
//    in-flight requests and rejects further traffic.

import 'dart:async';

import 'sandbox_policy.dart';
import 'sandbox_protocol.dart';

enum IpcBrokerDenialReason {
  unknownEndpoint,
  duplicateEndpoint,
  endpointLimit,
  pendingLimit,
  invalidMessage,
  methodNotAllowed,
  wrongRole,
  policyDenied,
  capabilityNotGranted,
  payloadTooLarge,
  noHandler,
  unknownRequest,
  correlationMismatch,
  timeout,
  handlerError,
  disposed,
}

class IpcBrokerException implements Exception {
  final String message;
  const IpcBrokerException(this.message);

  @override
  String toString() => 'IpcBrokerException: $message';
}

/// One registered IPC endpoint (for example a renderer or browser process).
class IpcEndpoint {
  final String id;
  final int processId;
  final ProcessRole role;
  final String? origin;
  final Set<String> grantedPermissions;
  final Map<String, dynamic> metadata;

  IpcEndpoint({
    required this.id,
    required this.processId,
    required this.role,
    this.origin,
    Set<String> grantedPermissions = const {},
    Map<String, dynamic> metadata = const {},
  })  : grantedPermissions = Set.unmodifiable(
          grantedPermissions
              .map((p) => p.trim().toLowerCase())
              .where((p) => p.isNotEmpty),
        ),
        metadata = Map.unmodifiable(metadata);

  Map<String, dynamic> toJson() => {
        'id': id,
        'processId': processId,
        'role': role.name,
        if (origin != null) 'origin': origin,
        'grantedPermissions': grantedPermissions.toList()..sort(),
        'metadata': metadata,
      };

  @override
  String toString() =>
      'IpcEndpoint($id pid=$processId role=${role.name}'
      '${origin != null ? ' origin=$origin' : ''})';
}

/// Least-privilege rule for one broker method. `null` role sets mean any role.
class IpcMethodRule {
  final String method;
  final Set<ProcessRole>? allowedSenderRoles;
  final Set<ProcessRole>? allowedRecipientRoles;
  final SandboxCapability? requiredCapability;
  final bool requiresNetworkBroker;
  final bool requiresFilesystemWriteBroker;

  const IpcMethodRule({
    required this.method,
    this.allowedSenderRoles,
    this.allowedRecipientRoles,
    this.requiredCapability,
    this.requiresNetworkBroker = false,
    this.requiresFilesystemWriteBroker = false,
  });

  Map<String, dynamic> toJson() => {
        'method': method,
        if (allowedSenderRoles != null)
          'allowedSenderRoles':
              (allowedSenderRoles!.map((r) => r.name).toList()..sort()),
        if (allowedRecipientRoles != null)
          'allowedRecipientRoles':
              (allowedRecipientRoles!.map((r) => r.name).toList()..sort()),
        if (requiredCapability != null)
          'requiredCapability': requiredCapability!.name,
        'requiresNetworkBroker': requiresNetworkBroker,
        'requiresFilesystemWriteBroker': requiresFilesystemWriteBroker,
      };
}

/// Default method catalog for renderer <-> browser IPC. Unknown methods are
/// denied; hosts can override/extend via `IpcBroker(rules: ...)`.
Map<String, IpcMethodRule> defaultIpcMethodRules() {
  const rendererOnly = {ProcessRole.renderer};
  const browserOnly = {ProcessRole.browser};
  return {
    'ping': const IpcMethodRule(method: 'ping'),
    'event': const IpcMethodRule(method: 'event'),
    'renderer.ready': const IpcMethodRule(
      method: 'renderer.ready',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
    ),
    'renderer.event': const IpcMethodRule(
      method: 'renderer.event',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
    ),
    'postMessage': const IpcMethodRule(
      method: 'postMessage',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
    ),
    'page.command': const IpcMethodRule(
      method: 'page.command',
      allowedSenderRoles: browserOnly,
      allowedRecipientRoles: rendererOnly,
    ),
    'net.fetch': const IpcMethodRule(
      method: 'net.fetch',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiresNetworkBroker: true,
    ),
    'network.request': const IpcMethodRule(
      method: 'network.request',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiresNetworkBroker: true,
    ),
    'storage.write': const IpcMethodRule(
      method: 'storage.write',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiresFilesystemWriteBroker: true,
    ),
    'fs.write': const IpcMethodRule(
      method: 'fs.write',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiresFilesystemWriteBroker: true,
    ),
    'storage.read': const IpcMethodRule(
      method: 'storage.read',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
    ),
    'clipboard.read': const IpcMethodRule(
      method: 'clipboard.read',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiredCapability: SandboxCapability.clipboardRead,
    ),
    'clipboard.write': const IpcMethodRule(
      method: 'clipboard.write',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiredCapability: SandboxCapability.clipboardWrite,
    ),
    'camera.start': const IpcMethodRule(
      method: 'camera.start',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiredCapability: SandboxCapability.camera,
    ),
    'microphone.start': const IpcMethodRule(
      method: 'microphone.start',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiredCapability: SandboxCapability.microphone,
    ),
    'geolocation.get': const IpcMethodRule(
      method: 'geolocation.get',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiredCapability: SandboxCapability.geolocation,
    ),
    'notifications.show': const IpcMethodRule(
      method: 'notifications.show',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiredCapability: SandboxCapability.notifications,
    ),
    'media.play': const IpcMethodRule(
      method: 'media.play',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiredCapability: SandboxCapability.media,
    ),
    'sharedMemory.create': const IpcMethodRule(
      method: 'sharedMemory.create',
      allowedSenderRoles: rendererOnly,
      allowedRecipientRoles: browserOnly,
      requiredCapability: SandboxCapability.sharedMemory,
    ),
    'gpu.alloc': const IpcMethodRule(
      method: 'gpu.alloc',
      requiredCapability: SandboxCapability.gpu,
    ),
  };
}

class IpcBrokerResult {
  final bool ok;
  final IpcBrokerDenialReason? reason;
  final String? detail;
  final SandboxEnvelope? response;
  final String? requestId;
  final int delivered;

  const IpcBrokerResult._({
    required this.ok,
    this.reason,
    this.detail,
    this.response,
    this.requestId,
    this.delivered = 0,
  });

  factory IpcBrokerResult.success({
    String? detail,
    SandboxEnvelope? response,
    String? requestId,
    int delivered = 0,
  }) =>
      IpcBrokerResult._(
        ok: true,
        detail: detail,
        response: response,
        requestId: requestId,
        delivered: delivered,
      );

  factory IpcBrokerResult.failure(
    IpcBrokerDenialReason reason,
    String detail, {
    SandboxEnvelope? response,
    String? requestId,
  }) =>
      IpcBrokerResult._(
        ok: false,
        reason: reason,
        detail: detail,
        response: response,
        requestId: requestId,
      );

  bool get isFailure => !ok;

  Map<String, dynamic> toJson() => {
        'ok': ok,
        if (reason != null) 'reason': reason!.name,
        if (detail != null) 'detail': detail,
        if (response != null) 'response': response!.toJson(),
        if (requestId != null) 'requestId': requestId,
        'delivered': delivered,
      };

  @override
  String toString() =>
      'IpcBrokerResult(ok=$ok${reason != null ? ' reason=${reason!.name}' : ''}'
      '${detail != null ? ' detail=$detail' : ''})';
}

class IpcBrokerAuditEntry {
  final DateTime timestamp;
  final String action;
  final bool allowed;
  final IpcBrokerDenialReason? reason;
  final String detail;
  final String? from;
  final String? to;
  final String? method;
  final String? requestId;
  final int? processId;

  const IpcBrokerAuditEntry({
    required this.timestamp,
    required this.action,
    required this.allowed,
    required this.detail,
    this.reason,
    this.from,
    this.to,
    this.method,
    this.requestId,
    this.processId,
  });

  Map<String, dynamic> toJson() => {
        'timestamp': timestamp.toUtc().toIso8601String(),
        'action': action,
        'allowed': allowed,
        if (reason != null) 'reason': reason!.name,
        'detail': detail,
        if (from != null) 'from': from,
        if (to != null) 'to': to,
        if (method != null) 'method': method,
        if (requestId != null) 'requestId': requestId,
        if (processId != null) 'processId': processId,
      };

  @override
  String toString() =>
      'IpcBrokerAuditEntry($action allowed=$allowed'
      '${reason != null ? ' reason=${reason!.name}' : ''}: $detail)';
}

typedef IpcMessageHandler = FutureOr<Object?> Function(
  SandboxEnvelope request,
);
typedef IpcEventListener = void Function(SandboxEnvelope event);

class _BrokerPending {
  final String requestId;
  final String from;
  final String to;
  final String method;
  final Completer<IpcBrokerResult> completer;
  Timer? timer;

  _BrokerPending({
    required this.requestId,
    required this.from,
    required this.to,
    required this.method,
    required this.completer,
  });
}

/// Pure-Dart in-process IPC router with policy checks, timeouts and audit.
class IpcBroker {
  final SandboxPolicy policy;
  final Map<String, IpcMethodRule> rules;
  final int maxEndpoints;
  final int maxPendingRequests;
  final int maxAuditEntries;
  final int maxMessageBytes;
  final Duration defaultRequestTimeout;
  final DateTime Function() _clock;

  final Map<String, IpcEndpoint> _endpoints = {};
  final Map<String, IpcMessageHandler> _handlers = {};
  final Map<String, IpcEventListener> _listeners = {};
  final Map<String, _BrokerPending> _pending = {};
  final List<IpcBrokerAuditEntry> _audit = [];

  bool _disposed = false;
  int _seq = 0;
  int _requestSeq = 0;
  int _eventSeq = 0;

  IpcBroker({
    SandboxPolicy? policy,
    Map<String, IpcMethodRule>? rules,
    this.maxEndpoints = 64,
    this.maxPendingRequests = 64,
    this.maxAuditEntries = 256,
    this.maxMessageBytes = maxSandboxMessageBytes,
    this.defaultRequestTimeout = const Duration(seconds: 10),
    DateTime Function()? clock,
  })  : policy = policy ?? SandboxPolicy.current(),
        rules = Map.unmodifiable({
          ...defaultIpcMethodRules(),
          ...?rules,
        }),
        _clock = clock ?? DateTime.now {
    if (maxEndpoints < 1) {
      throw ArgumentError.value(maxEndpoints, 'maxEndpoints', 'must be >= 1');
    }
    if (maxPendingRequests < 1) {
      throw ArgumentError.value(
        maxPendingRequests,
        'maxPendingRequests',
        'must be >= 1',
      );
    }
    if (maxMessageBytes < 1) {
      throw ArgumentError.value(maxMessageBytes, 'maxMessageBytes', 'must be >= 1');
    }
  }

  bool get isDisposed => _disposed;
  int get endpointCount => _endpoints.length;
  int get pendingCount => _pending.length;
  List<IpcBrokerAuditEntry> get auditLog => List.unmodifiable(_audit);
  Iterable<IpcEndpoint> get endpoints => _endpoints.values;
  IpcEndpoint? endpoint(String id) => _endpoints[id];

  /// Registers an endpoint, enforcing id/process uniqueness and limits.
  IpcBrokerResult registerEndpoint(IpcEndpoint endpoint) {
    if (_disposed) {
      const detail = 'broker has been disposed';
      _record(action: 'registerEndpoint', allowed: false,
          reason: IpcBrokerDenialReason.disposed, detail: detail, from: endpoint.id);
      return IpcBrokerResult.failure(IpcBrokerDenialReason.disposed, detail);
    }
    if (endpoint.id.isEmpty || endpoint.id.length > maxWorkerIdLength) {
      const detail = 'endpoint id must be non-empty and <= 128 chars';
      _record(action: 'registerEndpoint', allowed: false,
          reason: IpcBrokerDenialReason.invalidMessage,
          detail: detail, from: endpoint.id);
      return IpcBrokerResult.failure(IpcBrokerDenialReason.invalidMessage, detail);
    }
    if (endpoint.processId <= 0) {
      const detail = 'processId must be positive';
      _record(action: 'registerEndpoint', allowed: false,
          reason: IpcBrokerDenialReason.invalidMessage,
          detail: detail, from: endpoint.id, processId: endpoint.processId);
      return IpcBrokerResult.failure(IpcBrokerDenialReason.invalidMessage, detail);
    }
    if (_endpoints.containsKey(endpoint.id)) {
      final detail = 'endpoint already registered: ${endpoint.id}';
      _record(action: 'registerEndpoint', allowed: false,
          reason: IpcBrokerDenialReason.duplicateEndpoint,
          detail: detail, from: endpoint.id, processId: endpoint.processId);
      return IpcBrokerResult.failure(
        IpcBrokerDenialReason.duplicateEndpoint,
        detail,
      );
    }
    if (_endpoints.length >= maxEndpoints) {
      final detail = 'endpoint limit ($maxEndpoints) reached';
      _record(action: 'registerEndpoint', allowed: false,
          reason: IpcBrokerDenialReason.endpointLimit,
          detail: detail, from: endpoint.id, processId: endpoint.processId);
      return IpcBrokerResult.failure(IpcBrokerDenialReason.endpointLimit, detail);
    }
    if (policy.maybeProfileFor(endpoint.role) == null) {
      final detail = 'policy has no profile for role ${endpoint.role.name}';
      _record(action: 'registerEndpoint', allowed: false,
          reason: IpcBrokerDenialReason.policyDenied,
          detail: detail, from: endpoint.id, processId: endpoint.processId);
      return IpcBrokerResult.failure(IpcBrokerDenialReason.policyDenied, detail);
    }
    _endpoints[endpoint.id] = endpoint;
    _record(
      action: 'registerEndpoint',
      allowed: true,
      detail: 'role=${endpoint.role.name} pid=${endpoint.processId}'
          '${endpoint.origin != null ? ' origin=${endpoint.origin}' : ''}',
      from: endpoint.id,
      processId: endpoint.processId,
    );
    return IpcBrokerResult.success(detail: 'registered ${endpoint.id}');
  }

  bool unregisterEndpoint(String id) {
    if (_disposed) {
      _record(action: 'unregisterEndpoint', allowed: false,
          reason: IpcBrokerDenialReason.disposed,
          detail: 'broker has been disposed', from: id);
      return false;
    }
    final removed = _endpoints.remove(id) != null;
    _handlers.remove(id);
    _listeners.remove(id);
    if (removed) {
      final affected = _pending.values
          .where((p) => p.from == id || p.to == id)
          .toList();
      for (final pending in affected) {
        _pending.remove(pending.requestId);
        pending.timer?.cancel();
        if (!pending.completer.isCompleted) {
          pending.completer.complete(
            IpcBrokerResult.failure(
              IpcBrokerDenialReason.unknownEndpoint,
              'endpoint $id unregistered',
              requestId: pending.requestId,
            ),
          );
        }
        _record(
          action: 'request',
          allowed: false,
          reason: IpcBrokerDenialReason.unknownEndpoint,
          detail: 'endpoint $id unregistered',
          from: pending.from,
          to: pending.to,
          method: pending.method,
          requestId: pending.requestId,
        );
      }
    }
    _record(
      action: 'unregisterEndpoint',
      allowed: removed,
      reason: removed ? null : IpcBrokerDenialReason.unknownEndpoint,
      detail: removed ? 'unregistered $id' : 'unknown endpoint $id',
      from: id,
    );
    return removed;
  }

  void setHandler(String endpointId, IpcMessageHandler handler) {
    _ensureNotDisposed();
    _handlers[endpointId] = handler;
  }

  void clearHandler(String endpointId) {
    _handlers.remove(endpointId);
  }

  void setEventListener(String endpointId, IpcEventListener listener) {
    _ensureNotDisposed();
    _listeners[endpointId] = listener;
  }

  void removeEventListener(String endpointId) {
    _listeners.remove(endpointId);
  }

  /// Routes a request from [from] to [to] and waits for the recipient handler
  /// to produce a response (or for [timeout] to elapse). The method is checked
  /// against [rules] and the active [SandboxPolicy] before forwarding.
  Future<IpcBrokerResult> request({
    required String from,
    required String to,
    required String method,
    Map<String, dynamic> payload = const {},
    Duration? timeout,
  }) {
    final effectiveTimeout = timeout ?? defaultRequestTimeout;
    if (_disposed) {
      const detail = 'broker has been disposed';
      _record(action: 'request', allowed: false,
          reason: IpcBrokerDenialReason.disposed,
          detail: detail, from: from, to: to, method: method);
      return Future.value(
        IpcBrokerResult.failure(IpcBrokerDenialReason.disposed, detail),
      );
    }
    final sender = _endpoints[from];
    if (sender == null) {
      final detail = 'unknown sender endpoint: $from';
      _record(action: 'request', allowed: false,
          reason: IpcBrokerDenialReason.unknownEndpoint,
          detail: detail, from: from, to: to, method: method);
      return Future.value(
        IpcBrokerResult.failure(IpcBrokerDenialReason.unknownEndpoint, detail),
      );
    }
    final recipient = _endpoints[to];
    if (recipient == null) {
      final detail = 'unknown recipient endpoint: $to';
      _record(action: 'request', allowed: false,
          reason: IpcBrokerDenialReason.unknownEndpoint,
          detail: detail, from: from, to: to, method: method,
          processId: sender.processId);
      return Future.value(
        IpcBrokerResult.failure(IpcBrokerDenialReason.unknownEndpoint, detail),
      );
    }
    if (method.isEmpty || method.length > 128) {
      const detail = 'method must be non-empty and <= 128 chars';
      _record(action: 'request', allowed: false,
          reason: IpcBrokerDenialReason.invalidMessage,
          detail: detail, from: from, to: to, method: method,
          processId: sender.processId);
      return Future.value(
        IpcBrokerResult.failure(IpcBrokerDenialReason.invalidMessage, detail),
      );
    }
    final denial = _authorizeRequest(sender, recipient, method);
    if (denial != null) {
      final (reason, detail) = denial;
      _record(action: 'request', allowed: false, reason: reason, detail: detail,
          from: from, to: to, method: method, processId: sender.processId);
      return Future.value(IpcBrokerResult.failure(reason, detail));
    }
    final handler = _handlers[to];
    if (handler == null) {
      final detail = 'no handler registered for endpoint $to';
      _record(action: 'request', allowed: false,
          reason: IpcBrokerDenialReason.noHandler,
          detail: detail, from: from, to: to, method: method,
          processId: sender.processId);
      return Future.value(
        IpcBrokerResult.failure(IpcBrokerDenialReason.noHandler, detail),
      );
    }
    if (_pending.length >= maxPendingRequests) {
      final detail = 'pending request limit ($maxPendingRequests) reached';
      _record(action: 'request', allowed: false,
          reason: IpcBrokerDenialReason.pendingLimit,
          detail: detail, from: from, to: to, method: method,
          processId: sender.processId);
      return Future.value(
        IpcBrokerResult.failure(IpcBrokerDenialReason.pendingLimit, detail),
      );
    }

    final requestId = 'ipc-${++_requestSeq}';
    final normalizedPayload = <String, dynamic>{
      ...payload,
      'method': method,
    };
    final envelope = SandboxEnvelope(
      id: requestId,
      type: SandboxMessageType.request,
      payload: normalizedPayload,
      seq: ++_seq,
      pid: sender.processId,
    );
    try {
      encodeSandboxLine(envelope.toJson(), maxBytes: maxMessageBytes);
    } on SandboxProtocolException catch (error) {
      final reason = error.kind == SandboxProtocolErrorKind.oversize
          ? IpcBrokerDenialReason.payloadTooLarge
          : IpcBrokerDenialReason.invalidMessage;
      _record(action: 'request', allowed: false, reason: reason,
          detail: error.message, from: from, to: to, method: method,
          requestId: requestId, processId: sender.processId);
      return Future.value(IpcBrokerResult.failure(reason, error.message,
          requestId: requestId));
    }

    final pending = _BrokerPending(
      requestId: requestId,
      from: from,
      to: to,
      method: method,
      completer: Completer<IpcBrokerResult>(),
    );
    _pending[requestId] = pending;
    _record(
      action: 'request',
      allowed: true,
      detail: 'method=$method seq=${envelope.seq}',
      from: from,
      to: to,
      method: method,
      requestId: requestId,
      processId: sender.processId,
    );
    if (effectiveTimeout > Duration.zero) {
      pending.timer = Timer(effectiveTimeout, () {
        final current = _pending.remove(requestId);
        if (current == null) return;
        if (!current.completer.isCompleted) {
          _record(
            action: 'timeout',
            allowed: false,
            reason: IpcBrokerDenialReason.timeout,
            detail: 'request $requestId timed out after '
                '${effectiveTimeout.inMilliseconds}ms',
            from: from,
            to: to,
            method: method,
            requestId: requestId,
            processId: sender.processId,
          );
          current.completer.complete(
            IpcBrokerResult.failure(
              IpcBrokerDenialReason.timeout,
              'request timed out after ${effectiveTimeout.inMilliseconds}ms',
              requestId: requestId,
            ),
          );
        }
      });
    }

    Future.sync(() => handler(envelope)).then((result) {
      _completeFromHandler(pending, recipient, result);
    }, onError: (Object error) {
      _completeFromHandlerError(pending, error);
    });
    return pending.completer.future;
  }

  /// Routes an externally produced response/error envelope to the pending
  /// request with the matching id. Useful when a handler is split across an
  /// asynchronous channel instead of returning a value.
  IpcBrokerResult submitResponse(SandboxEnvelope response) {
    if (_disposed) {
      const detail = 'broker has been disposed';
      _record(action: 'response', allowed: false,
          reason: IpcBrokerDenialReason.disposed, detail: detail,
          requestId: response.id);
      return IpcBrokerResult.failure(IpcBrokerDenialReason.disposed, detail,
          requestId: response.id);
    }
    final id = response.id;
    if (!response.isResponse || id == null) {
      const detail = 'response must be a response/error envelope with an id';
      _record(action: 'response', allowed: false,
          reason: IpcBrokerDenialReason.invalidMessage,
          detail: detail, requestId: id);
      return IpcBrokerResult.failure(IpcBrokerDenialReason.invalidMessage, detail,
          requestId: id);
    }
    final pending = _pending.remove(id);
    if (pending == null) {
      final detail = 'no pending request for response id $id';
      _record(action: 'response', allowed: false,
          reason: IpcBrokerDenialReason.unknownRequest,
          detail: detail, requestId: id);
      return IpcBrokerResult.failure(
          IpcBrokerDenialReason.unknownRequest, detail,
          requestId: id);
    }
    pending.timer?.cancel();
    SandboxEnvelope normalized;
    try {
      encodeSandboxLine(response.toJson(), maxBytes: maxMessageBytes);
      normalized = response;
    } on SandboxProtocolException catch (error) {
      final reason = error.kind == SandboxProtocolErrorKind.oversize
          ? IpcBrokerDenialReason.payloadTooLarge
          : IpcBrokerDenialReason.invalidMessage;
      _record(action: 'response', allowed: false, reason: reason,
          detail: error.message, from: pending.from, to: pending.to,
          method: pending.method, requestId: id);
      if (!pending.completer.isCompleted) {
        pending.completer.complete(IpcBrokerResult.failure(
            reason, error.message,
            requestId: id));
      }
      return IpcBrokerResult.failure(reason, error.message, requestId: id);
    }
    _record(
      action: 'response',
      allowed: true,
      detail: 'type=${normalized.type.name}',
      from: pending.to,
      to: pending.from,
      method: pending.method,
      requestId: id,
    );
    if (!pending.completer.isCompleted) {
      pending.completer.complete(IpcBrokerResult.success(
        response: normalized,
        requestId: id,
        detail: 'response received',
      ));
    }
    return IpcBrokerResult.success(response: normalized, requestId: id);
  }

  /// Broadcasts an event envelope to registered endpoints (all except [from]
  /// unless [recipients] is supplied). Returns the number of listeners that
  /// received the event in [IpcBrokerResult.delivered].
  IpcBrokerResult broadcastEvent({
    required String from,
    required String event,
    Map<String, dynamic>? data,
    Set<String>? recipients,
  }) {
    if (_disposed) {
      const detail = 'broker has been disposed';
      _record(action: 'event', allowed: false,
          reason: IpcBrokerDenialReason.disposed, detail: detail, from: from);
      return IpcBrokerResult.failure(IpcBrokerDenialReason.disposed, detail);
    }
    final sender = _endpoints[from];
    if (sender == null) {
      final detail = 'unknown sender endpoint: $from';
      _record(action: 'event', allowed: false,
          reason: IpcBrokerDenialReason.unknownEndpoint,
          detail: detail, from: from);
      return IpcBrokerResult.failure(
          IpcBrokerDenialReason.unknownEndpoint, detail);
    }
    if (event.isEmpty || event.length > 128) {
      const detail = 'event name must be non-empty and <= 128 chars';
      _record(action: 'event', allowed: false,
          reason: IpcBrokerDenialReason.invalidMessage,
          detail: detail, from: from, processId: sender.processId);
      return IpcBrokerResult.failure(
          IpcBrokerDenialReason.invalidMessage, detail);
    }
    final denial = _authorizeSender(sender, 'event');
    if (denial != null) {
      final (reason, detail) = denial;
      _record(action: 'event', allowed: false, reason: reason, detail: detail,
          from: from, method: 'event', processId: sender.processId);
      return IpcBrokerResult.failure(reason, detail);
    }
    final targets = <IpcEndpoint>[];
    if (recipients != null) {
      for (final id in recipients) {
        final endpoint = _endpoints[id];
        if (endpoint == null) {
          final detail = 'unknown event recipient: $id';
          _record(action: 'event', allowed: false,
              reason: IpcBrokerDenialReason.unknownEndpoint,
              detail: detail, from: from, to: id, method: 'event',
              processId: sender.processId);
          return IpcBrokerResult.failure(
              IpcBrokerDenialReason.unknownEndpoint, detail);
        }
        targets.add(endpoint);
      }
    } else {
      targets.addAll(_endpoints.values.where((endpoint) => endpoint.id != from));
    }
    final envelope = SandboxEnvelope(
      id: 'evt-${++_eventSeq}',
      type: SandboxMessageType.event,
      payload: {'event': event, ...?data},
      seq: ++_seq,
      pid: sender.processId,
    );
    try {
      encodeSandboxLine(envelope.toJson(), maxBytes: maxMessageBytes);
    } on SandboxProtocolException catch (error) {
      final reason = error.kind == SandboxProtocolErrorKind.oversize
          ? IpcBrokerDenialReason.payloadTooLarge
          : IpcBrokerDenialReason.invalidMessage;
      _record(action: 'event', allowed: false, reason: reason,
          detail: error.message, from: from, method: 'event',
          requestId: envelope.id, processId: sender.processId);
      return IpcBrokerResult.failure(reason, error.message,
          requestId: envelope.id);
    }
    var delivered = 0;
    for (final target in targets) {
      final listener = _listeners[target.id];
      if (listener == null) continue;
      try {
        listener(envelope);
        delivered++;
      } catch (error) {
        _record(
          action: 'eventListenerError',
          allowed: false,
          reason: IpcBrokerDenialReason.handlerError,
          detail: 'listener ${target.id} failed: $error',
          from: from,
          to: target.id,
          method: 'event',
          requestId: envelope.id,
        );
      }
    }
    _record(
      action: 'event',
      allowed: true,
      detail: 'event=$event delivered=$delivered',
      from: from,
      method: 'event',
      requestId: envelope.id,
      processId: sender.processId,
    );
    return IpcBrokerResult.success(
      detail: 'broadcast $event',
      response: envelope,
      requestId: envelope.id,
      delivered: delivered,
    );
  }

  /// Fails pending requests and clears endpoints/handlers/listeners.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final pending = _pending.values.toList();
    _pending.clear();
    for (final item in pending) {
      item.timer?.cancel();
      if (!item.completer.isCompleted) {
        item.completer.complete(IpcBrokerResult.failure(
          IpcBrokerDenialReason.disposed,
          'broker disposed',
          requestId: item.requestId,
        ));
      }
    }
    final endpointCount = _endpoints.length;
    _endpoints.clear();
    _handlers.clear();
    _listeners.clear();
    _record(
      action: 'dispose',
      allowed: true,
      detail: 'disposed broker ($endpointCount endpoint(s), '
          '${pending.length} pending request(s))',
    );
  }

  // ---- internals ----

  (IpcBrokerDenialReason, String)? _authorizeRequest(
    IpcEndpoint sender,
    IpcEndpoint recipient,
    String method,
  ) {
    final profile = policy.maybeProfileFor(sender.role);
    if (profile == null) {
      return (
        IpcBrokerDenialReason.policyDenied,
        'no policy profile for sender role ${sender.role.name}',
      );
    }
    final rule = rules[method];
    if (rule == null) {
      return (
        IpcBrokerDenialReason.methodNotAllowed,
        'method "$method" is not in the broker allow list',
      );
    }
    if (rule.allowedSenderRoles != null &&
        !rule.allowedSenderRoles!.contains(sender.role)) {
      return (
        IpcBrokerDenialReason.wrongRole,
        'role ${sender.role.name} may not send method "$method"',
      );
    }
    if (rule.allowedRecipientRoles != null &&
        !rule.allowedRecipientRoles!.contains(recipient.role)) {
      return (
        IpcBrokerDenialReason.wrongRole,
        'role ${recipient.role.name} may not receive method "$method"',
      );
    }
    if (rule.requiresNetworkBroker && !policy.allowsNetworkViaBroker(sender.role)) {
      return (
        IpcBrokerDenialReason.policyDenied,
        'network broker is not permitted for ${sender.role.name}',
      );
    }
    if (rule.requiresFilesystemWriteBroker &&
        !policy.allowsFilesystemWriteViaBroker(sender.role)) {
      return (
        IpcBrokerDenialReason.policyDenied,
        'filesystem write broker is not permitted for ${sender.role.name}',
      );
    }
    final required = rule.requiredCapability;
    if (required != null) {
      final allowed = policy.allows(
        sender.role,
        required,
        grantedPermissions: sender.grantedPermissions,
      );
      if (!allowed) {
        if (profile.grantableCapabilities.contains(required) &&
            !profile.capabilities.allows(required)) {
          return (
            IpcBrokerDenialReason.capabilityNotGranted,
            '${required.name} requires an unexpired permission grant',
          );
        }
        return (
          IpcBrokerDenialReason.policyDenied,
          '${required.name} is not permitted by the '
              '${profile.platform.name}/${sender.role.name} profile',
        );
      }
    }
    return null;
  }

  (IpcBrokerDenialReason, String)? _authorizeSender(
    IpcEndpoint sender,
    String method,
  ) {
    final profile = policy.maybeProfileFor(sender.role);
    if (profile == null) {
      return (
        IpcBrokerDenialReason.policyDenied,
        'no policy profile for sender role ${sender.role.name}',
      );
    }
    final rule = rules[method];
    if (rule == null) {
      return (
        IpcBrokerDenialReason.methodNotAllowed,
        'method "$method" is not in the broker allow list',
      );
    }
    if (rule.allowedSenderRoles != null &&
        !rule.allowedSenderRoles!.contains(sender.role)) {
      return (
        IpcBrokerDenialReason.wrongRole,
        'role ${sender.role.name} may not send "$method"',
      );
    }
    return null;
  }

  void _completeFromHandler(
    _BrokerPending pending,
    IpcEndpoint recipient,
    Object? result,
  ) {
    if (_pending[pending.requestId] != pending) {
      return; // Timed out or cancelled; ignore late handler result.
    }
    _pending.remove(pending.requestId);
    pending.timer?.cancel();
    SandboxEnvelope response;
    if (result is SandboxEnvelope) {
      if (!result.isResponse) {
        _failPending(pending, IpcBrokerDenialReason.handlerError,
            'handler returned non-response envelope type ${result.type.name}');
        return;
      }
      if (result.id != null && result.id != pending.requestId) {
        _failPending(
          pending,
          IpcBrokerDenialReason.correlationMismatch,
          'handler response id ${result.id} does not match '
              '${pending.requestId}',
        );
        return;
      }
      response = result.id == pending.requestId
          ? result
          : result.copyWith(id: pending.requestId, pid: recipient.processId);
    } else {
      final Object? responsePayload;
      if (result is Map) {
        responsePayload =
            result is Map<String, dynamic> ? result : Map<String, dynamic>.from(result);
      } else {
        responsePayload = {'result': result};
      }
      response = SandboxEnvelope(
        id: pending.requestId,
        type: SandboxMessageType.response,
        payload: responsePayload,
        seq: ++_seq,
        pid: recipient.processId,
      );
    }
    try {
      encodeSandboxLine(response.toJson(), maxBytes: maxMessageBytes);
    } on SandboxProtocolException catch (error) {
      final reason = error.kind == SandboxProtocolErrorKind.oversize
          ? IpcBrokerDenialReason.payloadTooLarge
          : IpcBrokerDenialReason.invalidMessage;
      _failPending(pending, reason, error.message);
      return;
    }
    _record(
      action: 'response',
      allowed: true,
      detail: 'type=${response.type.name} method=${pending.method}',
      from: pending.to,
      to: pending.from,
      method: pending.method,
      requestId: pending.requestId,
      processId: recipient.processId,
    );
    if (!pending.completer.isCompleted) {
      pending.completer.complete(IpcBrokerResult.success(
        response: response,
        requestId: pending.requestId,
        detail: 'response received',
      ));
    }
  }

  void _completeFromHandlerError(_BrokerPending pending, Object error) {
    if (_pending[pending.requestId] != pending) return;
    _pending.remove(pending.requestId);
    pending.timer?.cancel();
    _failPending(
      pending,
      IpcBrokerDenialReason.handlerError,
      'handler failed: $error',
      alreadyRemoved: true,
    );
  }

  void _failPending(
    _BrokerPending pending,
    IpcBrokerDenialReason reason,
    String detail, {
    bool alreadyRemoved = false,
  }) {
    if (!alreadyRemoved) {
      _pending.remove(pending.requestId);
      pending.timer?.cancel();
    }
    _record(
      action: 'response',
      allowed: false,
      reason: reason,
      detail: detail,
      from: pending.to,
      to: pending.from,
      method: pending.method,
      requestId: pending.requestId,
    );
    final errorEnvelope = SandboxEnvelope.error(
      pending.requestId,
      reason.name,
      detail,
    );
    if (!pending.completer.isCompleted) {
      pending.completer.complete(IpcBrokerResult.failure(
        reason,
        detail,
        response: errorEnvelope,
        requestId: pending.requestId,
      ));
    }
  }

  void _ensureNotDisposed() {
    if (_disposed) {
      throw const IpcBrokerException('IpcBroker has been disposed');
    }
  }

  void _record({
    required String action,
    required bool allowed,
    required String detail,
    IpcBrokerDenialReason? reason,
    String? from,
    String? to,
    String? method,
    String? requestId,
    int? processId,
  }) {
    _audit.add(IpcBrokerAuditEntry(
      timestamp: _clock(),
      action: action,
      allowed: allowed,
      reason: reason,
      detail: detail,
      from: from,
      to: to,
      method: method,
      requestId: requestId,
      processId: processId,
    ));
    final limit = maxAuditEntries < 1 ? 1 : maxAuditEntries;
    while (_audit.length > limit) {
      _audit.removeAt(0);
    }
  }
}
