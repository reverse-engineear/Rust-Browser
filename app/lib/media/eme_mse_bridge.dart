// EME JS key/license queue → native MSE `addKey` playback bridge.
//
// Rust queues page-side MediaSource/EME control operations and metadata; this
// bridge drains those queues, drives `MsePlayerController` sessions (FFmpeg
// fMP4 accumulation + CENC external-key decrypt), resolves EME license requests
// through a host responder / external key map / platform CDM adapter, and
// pushes host events (MSE updateend/sourceopen/errors, EME license/key status/
// messages/keystorechange) back into the JS realm over FFI.
//
// The bridge is testable without the Rust library: inject a fake engine
// adapter (or any object exposing the `js*` queue methods) and a fake
// `controllerFactory`.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../drm/license_service.dart';
import '../drm/persistent_license_store.dart';
import '../engine/engine.dart';
import 'cdm_playback_session.dart';
import 'media_capabilities.dart';
import 'mse_player.dart';
import 'native_cdm_channel.dart';
import 'platform_cdm.dart';

export 'cdm_playback_session.dart';
export 'platform_cdm.dart';

// ---------------------------------------------------------------------------
// Injectable engine adapter
// ---------------------------------------------------------------------------

/// Thin adapter over the engine's JS MSE/EME queue FFI methods. Every method is
/// optional and degrades gracefully (empty JSON / `-1`) when an older engine
/// library lacks the symbol.
class EmeMseEngineAdapter {
  final String Function() drainMseRequests;
  final String Function() takeMseChunks;
  final int Function(int mediaSourceId, int sourceBufferId, String kind,
      String detail) mseEvent;
  final String Function(int mediaSourceId) mseState;
  final String Function() drainEmeRequests;
  final int Function(int id, String licenseHex) emeLicense;
  final int Function(int id, String message) emeError;
  final int Function(String sessionId, String keyIdHex, String status)
      emeKeyStatus;
  final int Function(String sessionId, String messageType, String messageHex)
      emeMessage;
  final int Function(String sessionId) emeKeystorechange;
  final int Function(int domId, String initDataType, String initDataHex)
      emeEncrypted;
  final bool supportsEmeMse;

  EmeMseEngineAdapter({
    String Function()? drainMseRequests,
    String Function()? takeMseChunks,
    int Function(int, int, String, String)? mseEvent,
    String Function(int)? mseState,
    String Function()? drainEmeRequests,
    int Function(int, String)? emeLicense,
    int Function(int, String)? emeError,
    int Function(String, String, String)? emeKeyStatus,
    int Function(String, String, String)? emeMessage,
    int Function(String)? emeKeystorechange,
    int Function(int, String, String)? emeEncrypted,
    bool supportsEmeMse = true,
  })  : drainMseRequests = drainMseRequests ?? (() => '[]'),
        takeMseChunks = takeMseChunks ?? (() => '[]'),
        mseEvent = mseEvent ?? ((_, __, ___, ____) => -1),
        mseState = mseState ?? ((_) => ''),
        drainEmeRequests = drainEmeRequests ?? (() => '[]'),
        emeLicense = emeLicense ?? ((_, __) => -1),
        emeError = emeError ?? ((_, __) => -1),
        emeKeyStatus = emeKeyStatus ?? ((_, __, ___) => -1),
        emeMessage = emeMessage ?? ((_, __, ___) => -1),
        emeKeystorechange = emeKeystorechange ?? ((_) => -1),
        emeEncrypted = emeEncrypted ?? ((_, __, ___) => -1),
        supportsEmeMse = supportsEmeMse;

  factory EmeMseEngineAdapter.noop() =>
      EmeMseEngineAdapter(supportsEmeMse: false);

  /// Builds an adapter from a [BrowserEngine], an [EmeMseEngine], another
  /// [EmeMseEngineAdapter], or a duck-typed fake exposing the `jsMse*`/
  /// `jsEme*` methods used by [BrowserEngine].
  factory EmeMseEngineAdapter.fromEngine(Object engine) {
    if (engine is EmeMseEngineAdapter) return engine;
    if (engine is EmeMseEngine) {
      return EmeMseEngineAdapter(
        supportsEmeMse: engine.supportsEmeMseApis,
        drainMseRequests: engine.jsDrainMseRequests,
        takeMseChunks: engine.jsTakeMseChunks,
        mseEvent: (ms, sb, kind, detail) =>
            engine.jsMseEvent(ms, sb, kind, detail: detail),
        mseState: engine.jsMseState,
        drainEmeRequests: engine.jsDrainEmeRequests,
        emeLicense: (id, hex) => engine.jsEmeLicense(id, hex),
        emeError: engine.jsEmeError,
        emeKeyStatus: engine.jsEmeKeyStatus,
        emeMessage: (sid, type, hex) => engine.jsEmeMessage(sid, type, hex),
        emeKeystorechange: engine.jsEmeKeystorechange,
        emeEncrypted: (dom, type, hex) =>
            engine.jsEmeEncrypted(dom, type, hex),
      );
    }
    // Duck-typed fake. Each call is defensive so partial fakes still work.
    T safe<T>(T Function() fn, T fallback) {
      try {
        return fn();
      } catch (_) {
        return fallback;
      }
    }

    int asStatus(dynamic v, [int fallback = -1]) {
      if (v is num) return v.toInt();
      if (v is bool) return v ? 0 : -1;
      return int.tryParse('$v') ?? fallback;
    }

    final dynamic e = engine;
    final supports = safe<bool>(() => e.supportsEmeMseApis == true, true);
    return EmeMseEngineAdapter(
      supportsEmeMse: supports,
      drainMseRequests: () => safe<String>(
          () => (e.jsDrainMseRequests() as String?) ?? '[]', '[]'),
      takeMseChunks: () =>
          safe<String>(() => (e.jsTakeMseChunks() as String?) ?? '[]', '[]'),
      mseEvent: (ms, sb, kind, detail) {
        try {
          return asStatus(e.jsMseEvent(ms, sb, kind, detail: detail));
        } catch (_) {
          try {
            return asStatus(e.jsMseEvent(ms, sb, kind, detail));
          } catch (_) {
            return -1;
          }
        }
      },
      mseState: (ms) =>
          safe<String>(() => (e.jsMseState(ms) as String?) ?? '', ''),
      drainEmeRequests: () => safe<String>(
          () => (e.jsDrainEmeRequests() as String?) ?? '[]', '[]'),
      emeLicense: (id, hex) {
        try {
          return asStatus(e.jsEmeLicense(id, hex));
        } catch (_) {
          return -1;
        }
      },
      emeError: (id, msg) {
        try {
          return asStatus(e.jsEmeError(id, msg));
        } catch (_) {
          return -1;
        }
      },
      emeKeyStatus: (sid, kid, status) {
        try {
          return asStatus(e.jsEmeKeyStatus(sid, kid, status));
        } catch (_) {
          return -1;
        }
      },
      emeMessage: (sid, type, hex) {
        try {
          return asStatus(e.jsEmeMessage(sid, type, hex));
        } catch (_) {
          return -1;
        }
      },
      emeKeystorechange: (sid) {
        try {
          return asStatus(e.jsEmeKeystorechange(sid));
        } catch (_) {
          return -1;
        }
      },
      emeEncrypted: (dom, type, hex) {
        try {
          return asStatus(e.jsEmeEncrypted(dom, type, hex));
        } catch (_) {
          return -1;
        }
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Controller factory + duck-typed wrapper
// ---------------------------------------------------------------------------

/// Creates a controller per JS MediaSource. Named parameters mirror
/// [MsePlayerController]; tests can return any fake exposing the controller
/// methods used by the bridge.
typedef MseControllerFactory = dynamic Function({
  required String mime,
  required int sourceBufferId,
});

bool _boolProp(dynamic raw, String name, bool fallback) {
  try {
    final dynamic v = switch (name) {
      'supported' => raw.supported,
      'sessionReady' => raw.sessionReady,
      'isClosed' => raw.isClosed,
      'supportsEncrypted' => raw.supportsEncrypted,
      'encrypted' => raw.encrypted,
      _ => null,
    };
    return v is bool ? v : fallback;
  } catch (_) {
    return fallback;
  }
}

dynamic _prop(dynamic raw, String name) {
  try {
    switch (name) {
      case 'error':
        return raw.error;
      case 'mime':
        return raw.mime;
      case 'keyCount':
        return raw.keyCount;
      case 'sessionId':
        return raw.sessionId;
      case 'durationMs':
        return raw.durationMs;
      case 'tempPath':
        return raw.tempPath;
      case 'state':
        return raw.state;
      case 'buffered':
        return raw.buffered;
      case 'bufferedRanges':
        return raw.bufferedRanges;
    }
  } catch (_) {}
  return null;
}

MseState? _coerceState(dynamic value) {
  if (value is MseState) return value;
  if (value is Map) {
    try {
      return MseState.fromJson(Map<String, dynamic>.from(value));
    } catch (_) {}
  }
  return null;
}

/// Adapts any fake/real controller object to [MseControllerLike].
class _DynamicMseController implements MseControllerLike {
  final dynamic _raw;
  final String _initialMime;
  final int _primarySbId;

  _DynamicMseController(this._raw, this._initialMime, this._primarySbId);

  @override
  bool get supported => _boolProp(_raw, 'supported', true);
  @override
  bool get sessionReady => _boolProp(_raw, 'sessionReady', true);
  @override
  String? get error {
    final e = _prop(_raw, 'error');
    return e == null ? null : '$e';
  }

  @override
  String get mime {
    final m = _prop(_raw, 'mime');
    return m == null ? _initialMime : '$m';
  }

  @override
  bool get isClosed => _boolProp(_raw, 'isClosed', false);
  @override
  bool get supportsEncrypted => _boolProp(_raw, 'supportsEncrypted', false);
  @override
  bool get encrypted => _boolProp(_raw, 'encrypted', false);
  @override
  int get keyCount {
    final k = _prop(_raw, 'keyCount');
    return k is num ? k.toInt() : int.tryParse('$k') ?? 0;
  }

  @override
  int? get sessionId {
    final id = _prop(_raw, 'sessionId');
    return id is num ? id.toInt() : int.tryParse('$id');
  }

  @override
  double get durationMs {
    final d = _prop(_raw, 'durationMs');
    return d is num ? d.toDouble() : double.tryParse('$d') ?? 0.0;
  }

  @override
  String? get tempPath {
    final p = _prop(_raw, 'tempPath');
    return p == null ? null : '$p';
  }

  @override
  MseState? get state => _coerceState(_prop(_raw, 'state'));

  List<List<double>>? get rawBufferedRanges {
    final dynamic b =
        _prop(_raw, 'bufferedRanges') ?? _prop(_raw, 'buffered');
    if (b is! List) return null;
    final out = <List<double>>[];
    for (final item in b) {
      if (item is List && item.length >= 2) {
        final a = item[0];
        final c = item[1];
        if (a is num && c is num) out.add(<double>[a.toDouble(), c.toDouble()]);
      }
    }
    return out;
  }

  Future<void> _callNamedOrPositional(
      FutureOr<dynamic> Function() named, FutureOr<dynamic> Function()? fallback) async {
    try {
      await Future<dynamic>.sync(named);
    } on NoSuchMethodError {
      if (fallback == null) rethrow;
      await Future<dynamic>.sync(fallback);
    }
  }

  @override
  Future<void> appendBuffer(
    Uint8List data, {
    String? mime,
    int? sourceBufferId,
  }) async {
    final effectiveMime = mime ?? _initialMime;
    final sb = sourceBufferId ?? _primarySbId;
    await _callNamedOrPositional(
      () => _raw.appendBuffer(data,
          mime: effectiveMime, sourceBufferId: sb),
      () => _raw.appendBuffer(data),
    );
  }

  @override
  Future<void> addKey(String kidHex, String keyHex) async {
    await Future<dynamic>.sync(() => _raw.addKey(kidHex, keyHex));
  }

  @override
  Future<void> addSourceBuffer(int sourceBufferId, String mime) async {
    try {
      await Future<dynamic>.sync(
          () => _raw.addSourceBuffer(sourceBufferId, mime));
    } on NoSuchMethodError {
      // Fake controllers may not track extra source buffers; appends carry the
      // mime and native id explicitly.
    }
  }

  @override
  Future<void> removeRange(double startSec, double endSec,
      {int? sourceBufferId}) async {
    await _callNamedOrPositional(
      () => _raw.removeRange(startSec, endSec,
          sourceBufferId: sourceBufferId ?? _primarySbId),
      () => _raw.removeRange(startSec, endSec),
    );
  }

  @override
  Future<void> abort({int? sourceBufferId}) async {
    await _callNamedOrPositional(
      () => _raw.abort(sourceBufferId: sourceBufferId ?? _primarySbId),
      () => _raw.abort(),
    );
  }

  @override
  Future<void> changeType(String mime, {int? sourceBufferId}) async {
    await _callNamedOrPositional(
      () => _raw.changeType(mime,
          sourceBufferId: sourceBufferId ?? _primarySbId),
      () => _raw.changeType(mime),
    );
  }

  @override
  Future<void> setDuration(double seconds) async {
    try {
      await Future<dynamic>.sync(() => _raw.setDuration(seconds));
    } on NoSuchMethodError {
      // Optional in fakes.
    }
  }

  @override
  Future<void> endOfStream({String? error}) async {
    try {
      await Future<dynamic>.sync(() => _raw.endOfStream(error: error));
    } on NoSuchMethodError {
      try {
        await Future<dynamic>.sync(() => _raw.endOfStream());
      } on NoSuchMethodError {
        // Optional in fakes.
      }
    }
  }

  @override
  Future<void> close() async {
    try {
      await Future<dynamic>.sync(() => _raw.close());
    } catch (_) {}
  }

  @override
  void dispose() {
    try {
      _raw.dispose();
    } catch (_) {}
  }
}

// ---------------------------------------------------------------------------
// Bridge status snapshots
// ---------------------------------------------------------------------------

class EmeKeyStatusEntry {
  final String sessionId;
  final String keyIdHex;
  final String status;
  final String backend;

  const EmeKeyStatusEntry({
    required this.sessionId,
    required this.keyIdHex,
    required this.status,
    this.backend = '',
  });

  @override
  String toString() => 'EmeKeyStatusEntry($sessionId $keyIdHex=$status'
      '${backend.isEmpty ? '' : ' backend=$backend'})';
}

class EmeStatusSnapshot {
  final String keySystem;
  final String sessionId;
  final String state;
  final List<String> keyIds;
  final Map<String, String> keyStatuses;
  final String? error;
  final String cdmId;
  final String cdmDisplayName;
  final String cdmMode;
  final String cdmNotes;
  final bool cdmAvailable;
  final bool platformCdm;
  final bool externalKeys;
  final int licenseCount;
  final bool encrypted;

  /// Active key/license backend: `native`, `external` or `clear`.
  final String backend;

  /// Native CDM session id when a native platform CDM session is active.
  final String nativeSessionId;

  /// True when a native CDM attempt failed/was unavailable and the external
  /// key / FFmpeg path was used instead.
  final bool fallbackUsed;

  /// Human-readable reason for [fallbackUsed], or null.
  final String? fallbackReason;

  /// Persistent stored session/key-set id when a persistent license was
  /// loaded from or saved to the license store.
  final String persistentSessionId;

  /// Stored license record id when a persistent license is active.
  final String persistentLicenseId;

  const EmeStatusSnapshot({
    required this.keySystem,
    required this.sessionId,
    required this.state,
    required this.keyIds,
    required this.keyStatuses,
    required this.error,
    required this.cdmId,
    required this.cdmDisplayName,
    required this.cdmMode,
    required this.cdmNotes,
    required this.cdmAvailable,
    required this.platformCdm,
    required this.externalKeys,
    required this.licenseCount,
    required this.encrypted,
    this.backend = '',
    this.nativeSessionId = '',
    this.fallbackUsed = false,
    this.fallbackReason,
    this.persistentSessionId = '',
    this.persistentLicenseId = '',
  });

  bool get hasNativeBackend => backend == EmeCdmBackend.native;
  bool get hasExternalBackend => backend == EmeCdmBackend.external;
  bool get hasClearBackend => backend == EmeCdmBackend.clear;

  bool get hasUsableKeys =>
      keyStatuses.values.any((s) => s.trim().toLowerCase() == 'usable');

  bool get hasError => state == 'error' || (error?.isNotEmpty ?? false);

  String get badgeLabel {
    final parts = <String>[];
    if (hasError) {
      parts.add('EME error');
    } else if (keySystem.isNotEmpty || state != 'idle') {
      final stateLabel = state == 'license-request'
          ? 'license…'
          : state == 'usable'
              ? 'usable'
              : state == 'license-acquired'
                  ? 'licensed'
                  : state == 'closed'
                      ? 'closed'
                      : state;
      parts.add('EME $stateLabel');
      if (keyIds.isNotEmpty) {
        parts.add('${keyIds.length} key${keyIds.length == 1 ? '' : 's'}');
      }
      if (keySystem.isNotEmpty) {
        final short = keySystem.replaceFirst('com.', '').split('.').first;
        if (short.isNotEmpty) parts.add(short);
      }
    } else {
      parts.add('CDM');
      parts.add(cdmDisplayName);
      if (platformCdm) {
        parts.add('platform');
      } else if (externalKeys || cdmMode == 'external_keys') {
        parts.add('ext-keys');
      } else {
        parts.add('unavailable');
      }
    }
    return parts.join(' · ');
  }

  @override
  String toString() => 'EmeStatusSnapshot($badgeLabel)';
}

// ---------------------------------------------------------------------------
// Internal session records
// ---------------------------------------------------------------------------

class _MseMediaSourceRecord {
  final int mediaSourceId;
  final MseControllerLike controller;
  final Map<int, int> sourceBufferMap = <int, int>{};
  final Set<int> nativeSourceBufferIds = <int>{};
  final Map<int, String> mimeByJsSourceBuffer = <int, String>{};
  bool sourceOpenSent = false;
  bool closed = false;
  int nextNativeSbId;
  double? lastDuration;

  _MseMediaSourceRecord({
    required this.mediaSourceId,
    required this.controller,
    required this.nextNativeSbId,
  });
}

class _EmeSessionRecord {
  final String sessionId;
  String keySystem;
  String sessionType;
  String state = 'idle';
  String? error;
  String lastInitDataType = '';
  String lastInitDataHex = '';
  String lastLicenseHex = '';
  int licenseCount = 0;
  int lastRequestId = 0;
  String? nativeSessionId;
  String? keySetIdHex;
  String? persistentLicenseId;
  String? persistentSessionId;
  String backend = '';
  bool fallbackUsed = false;
  String? fallbackReason;
  final List<String> keyIds = <String>[];
  final Map<String, String> keyStatuses = <String, String>{};

  _EmeSessionRecord({
    required this.sessionId,
    required this.keySystem,
    this.sessionType = 'temporary',
  });
}

// ---------------------------------------------------------------------------
// Bridge
// ---------------------------------------------------------------------------

/// Bridges JS MSE/EME queues to native MSE playback and the CDM/key pipeline.
class EmeMsePlaybackBridge extends ChangeNotifier {
  late final EmeMseEngineAdapter _engine;
  late final MseControllerFactory _controllerFactory;
  late final PlatformCdmAdapter cdmAdapter;
  late final Duration pollInterval;
  late final int width;
  late final int height;
  late final bool autoPlay;
  late final EmeLicenseRequestCallback? _licenseResponder;
  late final EmeLicenseTransport? _licenseTransport;
  late final DrmLicenseService? _licenseService;
  late final List<MediaDrmKey> _staticExternalKeys;
  late final Object? _externalKeyProvider;
  late final Map<String, String> _keyMap;
  late final PersistentLicenseStore? _licenseStore;
  late final void Function(EmeKeyStatusEntry entry)? onKeyStatus;
  late final void Function(Object error, StackTrace stack)? onError;

  Timer? _timer;
  Future<void>? _pumpInFlight;
  StreamSubscription<NativeCdmEvent>? _nativeCdmSubscription;
  bool _started = false;
  bool _disposed = false;

  final Map<int, _MseMediaSourceRecord> _mediaSources =
      <int, _MseMediaSourceRecord>{};
  final Map<String, _EmeSessionRecord> _emeSessions =
      <String, _EmeSessionRecord>{};
  final Map<String, MediaDrmKey> _knownKeys = <String, MediaDrmKey>{};
  final List<EmeKeyStatusEntry> _keyStatusEntries = <EmeKeyStatusEntry>[];
  final Map<int, String> _mseChunkErrors = <int, String>{};

  String _latestEmeSessionId = '';
  String? _lastError;
  String _serverCertificateHex = '';
  int _mseRequestCount = 0;
  int _mseChunkCount = 0;
  int _emeRequestCount = 0;
  int _licenseRequestCount = 0;
  int _lastMseEventStatus = 0;

  EmeMsePlaybackBridge({
    Object? engine,
    EmeMseEngineAdapter? engineAdapter,
    Function? controllerFactory,
    Function? mseControllerFactory,
    Duration pollInterval = const Duration(milliseconds: 50),
    bool autoStart = false,
    int width = 480,
    int height = 270,
    bool autoPlay = true,
    EmeLicenseRequestCallback? onLicenseRequest,
    EmeLicenseRequestCallback? licenseResponder,
    EmeLicenseTransport? licenseTransport,
    DrmLicenseService? licenseService,
    Iterable<MediaDrmKey> externalKeys = const [],
    Object? externalKeyProvider,
    Map<String, String>? keyMap,
    PlatformCdmAdapter? cdmAdapter,
    NativePlatformCdmAdapter? nativeCdmAdapter,
    PersistentLicenseStore? licenseStore,
    bool listenNativeEvents = true,
    this.onKeyStatus,
    this.onError,
  }) {
    _engine = engineAdapter ??
        (engine != null
            ? EmeMseEngineAdapter.fromEngine(engine)
            : EmeMseEngineAdapter.noop());
    final factory = controllerFactory ?? mseControllerFactory;
    if (factory == null) {
      _controllerFactory = ({required String mime, required int sourceBufferId}) =>
          MsePlayerController(
            mime: mime,
            sourceBufferId: sourceBufferId,
            width: width,
            height: height,
            autoPlay: autoPlay,
          );
    } else {
      _controllerFactory = ({required String mime, required int sourceBufferId}) {
        try {
          return Function.apply(
            factory,
            const <Object?>[],
            <Symbol, Object?>{
              #mime: mime,
              #sourceBufferId: sourceBufferId,
            },
          );
        } on NoSuchMethodError {
          return Function.apply(factory, <Object?>[mime, sourceBufferId]);
        }
      };
    }
    this.cdmAdapter =
        cdmAdapter ?? nativeCdmAdapter ?? PlatformCdmRegistry.current();
    _licenseStore = licenseStore ?? this.cdmAdapter.licenseStore;
    this.pollInterval = pollInterval;
    this.width = width;
    this.height = height;
    this.autoPlay = autoPlay;
    _licenseResponder = onLicenseRequest ?? licenseResponder;
    _licenseTransport = licenseTransport;
    _licenseService = licenseService;
    _staticExternalKeys = List<MediaDrmKey>.unmodifiable(externalKeys);
    _externalKeyProvider = externalKeyProvider;
    _keyMap = Map<String, String>.unmodifiable(keyMap ?? const {});
    if (listenNativeEvents) _attachNativeCdmEvents();
    if (autoStart) start();
  }

  bool get isDisposed => _disposed;
  bool get isPolling => _timer != null;
  bool get listeningToNativeCdm => _nativeCdmSubscription != null;
  bool get supportsEmeMse => _engine.supportsEmeMse;
  PersistentLicenseStore? get licenseStore => _licenseStore;
  DrmLicenseService? get licenseService => _licenseService;
  String? get lastError => _lastError;
  int get lastMseEventStatus => _lastMseEventStatus;
  int get mseRequestCount => _mseRequestCount;
  int get mseChunkCount => _mseChunkCount;
  int get emeRequestCount => _emeRequestCount;
  int get licenseRequestCount => _licenseRequestCount;
  String get serverCertificateHex => _serverCertificateHex;

  List<MseControllerLike> get controllers => _mediaSources.values
      .where((s) => !s.closed)
      .map((s) => s.controller)
      .toList(growable: false);

  Map<int, MseControllerLike> get controllersByMediaSource => {
        for (final e in _mediaSources.entries)
          if (!e.value.closed) e.key: e.value.controller,
      };

  List<EmeKeyStatusEntry> get keyStatuses =>
      List<EmeKeyStatusEntry>.unmodifiable(_keyStatusEntries);

  Set<MediaDrmKey> get knownKeys => Set<MediaDrmKey>.unmodifiable(_knownKeys.values);

  bool get encrypted => controllers.any((c) => c.encrypted);

  MseControllerLike? controllerFor(int mediaSourceId) {
    final rec = _mediaSources[mediaSourceId];
    if (rec == null || rec.closed) return null;
    return rec.controller;
  }

  MseState? mseState(int mediaSourceId) => controllerFor(mediaSourceId)?.state;

  int? nativeSourceBufferId(int mediaSourceId, int jsSourceBufferId) {
    final rec = _mediaSources[mediaSourceId];
    if (rec == null || rec.closed) return null;
    return rec.sourceBufferMap[jsSourceBufferId];
  }

  EmeStatusSnapshot get status => _buildStatus();

  String _defaultBackend() {
    final adapter = cdmAdapter;
    final caps = adapter.capabilities;
    if (adapter is NativePlatformCdmAdapter && adapter.nativeSessionsAvailable) {
      return EmeCdmBackend.native;
    }
    if (caps.available && caps.supportsPlatformCdm) {
      return EmeCdmBackend.native;
    }
    if (caps.supportsExternalKeys || caps.mode == 'external_keys') {
      return EmeCdmBackend.external;
    }
    return EmeCdmBackend.clear;
  }

  String _backendForResponse(
    _EmeSessionRecord record,
    EmeLicenseResponse response, {
    required bool nativeAttempted,
  }) {
    if (response.nativeSessionUsed) return EmeCdmBackend.native;
    if (response.keys.isNotEmpty) {
      final ks = normalizeNativeCdmKeySystem(record.keySystem);
      if (ks == kCdmKeySystemClearKey) return EmeCdmBackend.clear;
      return EmeCdmBackend.external;
    }
    if (response.keyStatuses.isNotEmpty) {
      if (nativeAttempted && response.fallbackReason == null) {
        return EmeCdmBackend.native;
      }
      return EmeCdmBackend.clear;
    }
    if (response.fallbackReason != null) {
      final adapter = cdmAdapter;
      if (adapter is NativePlatformCdmAdapter &&
          adapter.capabilities.supportsExternalKeys) {
        return EmeCdmBackend.external;
      }
      if (normalizeNativeCdmKeySystem(record.keySystem) ==
          kCdmKeySystemClearKey) {
        return EmeCdmBackend.clear;
      }
      return EmeCdmBackend.external;
    }
    if (response.resolvedLicenseHex != null) {
      // License bytes acknowledged but no key material installed yet.
      return EmeCdmBackend.clear;
    }
    return _defaultBackend();
  }

  EmeStatusSnapshot _buildStatus() {
    final caps = cdmAdapter.capabilities;
    _EmeSessionRecord? session;
    if (_latestEmeSessionId.isNotEmpty) {
      session = _emeSessions[_latestEmeSessionId];
    }
    if (session == null && _emeSessions.isNotEmpty) {
      session = _emeSessions.values.last;
    }
    final allStatuses = <String, String>{
      ...?session?.keyStatuses,
    };
    final keyIds = <String>[...?session?.keyIds];
    final backend = session != null && session.backend.isNotEmpty
        ? session.backend
        : _defaultBackend();
    return EmeStatusSnapshot(
      keySystem: session?.keySystem ?? '',
      sessionId: session?.sessionId ?? '',
      state: session?.state ?? 'idle',
      keyIds: List<String>.unmodifiable(keyIds),
      keyStatuses: Map<String, String>.unmodifiable(allStatuses),
      error: session?.error ?? _lastError,
      cdmId: caps.id,
      cdmDisplayName: caps.displayName,
      cdmMode: caps.mode,
      cdmNotes: caps.notes,
      cdmAvailable: caps.available,
      platformCdm: caps.supportsPlatformCdm,
      externalKeys: caps.supportsExternalKeys,
      licenseCount: session?.licenseCount ?? 0,
      encrypted: encrypted,
      backend: backend,
      nativeSessionId: session?.nativeSessionId ?? '',
      fallbackUsed: session?.fallbackUsed ?? false,
      fallbackReason: session?.fallbackReason,
      persistentSessionId: session?.persistentSessionId ??
          session?.keySetIdHex ??
          '',
      persistentLicenseId: session?.persistentLicenseId ?? '',
    );
  }

  void _notify() {
    if (_disposed) return;
    try {
      notifyListeners();
    } catch (_) {}
  }

  void _reportError(Object error, [StackTrace? stack]) {
    _lastError = '$error';
    onError?.call(error, stack ?? StackTrace.current);
  }

  void _attachNativeCdmEvents() {
    final adapter = cdmAdapter;
    if (adapter is! NativePlatformCdmAdapter) return;
    if (adapter.channel == null) return;
    try {
      _nativeCdmSubscription = adapter.events.listen(
        (event) {
          if (_disposed) return;
          unawaited(_handleNativeCdmEvent(event, adapter));
        },
        onError: (Object error, StackTrace stack) {
          if (!_disposed) _reportError(error, stack);
        },
        cancelOnError: false,
      );
    } catch (e, st) {
      _reportError(e, st);
    }
  }

  EmeLicenseRequestCallback? _resolveLicenseResponder() {
    final responder = _licenseResponder;
    if (responder != null) return responder;
    final service = _licenseService;
    if (service != null) {
      return (EmeHostRequest request) => service.requestLicense(request);
    }
    final transport = _licenseTransport;
    if (transport == null) return null;
    return (EmeHostRequest request) => transport.requestLicense(request);
  }

  bool _isNativeFallbackError(Object error) {
    if (error is UnsupportedError || error is UnimplementedError) return true;
    if (error is NativeCdmException) {
      final code = error.code.trim().toUpperCase();
      return const <String>{
        'UNSUPPORTED',
        'UNSUPPORTED_KEY_SYSTEM',
        'UNAVAILABLE',
        'MISSING_PLUGIN',
        'NOT_IMPLEMENTED',
        'NOT_AVAILABLE',
        'NOT_SUPPORTED',
        'DISPOSED',
      }.contains(code) ||
          error.missingPlugin ||
          error.fallbackAvailable;
    }
    return false;
  }

  String _describeNativeError(Object error) {
    if (error is NativeCdmException) {
      return '${error.code}: ${error.message}';
    }
    return '$error';
  }

  String _nativeUnavailableReason(
      NativePlatformCdmAdapter adapter, String keySystem) {
    if (!adapter.capabilities.available) {
      return 'Native CDM unavailable (${adapter.capabilities.id}): '
          '${adapter.capabilities.notes}';
    }
    if (!adapter.capabilities.supportsPlatformCdm) {
      return 'Native CDM does not support platform sessions '
          '(${adapter.capabilities.id}): ${adapter.capabilities.notes}';
    }
    if (adapter.channel == null) {
      return 'Native CDM channel is not attached (${adapter.capabilities.id})';
    }
    return 'Key system "$keySystem" is not supported by native CDM '
        '${adapter.capabilities.id}';
  }

  _EmeSessionRecord? _findRecordForNativeEvent(String nativeSessionId) {
    if (nativeSessionId.isNotEmpty) {
      for (final rec in _emeSessions.values) {
        if (rec.nativeSessionId == nativeSessionId ||
            rec.sessionId == nativeSessionId) {
          return rec;
        }
      }
      final direct = _emeSessions[nativeSessionId];
      if (direct != null) return direct;
      // Events emitted while openSession/updateLicense is still in flight can
      // arrive before the bridge records the native session id. Route them to
      // the in-flight session when it is unambiguous.
      final inFlight = _emeSessions.values
          .where((r) =>
              r.state == 'license-request' && r.nativeSessionId == null)
          .toList(growable: false);
      if (inFlight.length == 1) return inFlight.single;
      final latest = _latestEmeSessionId.isNotEmpty
          ? _emeSessions[_latestEmeSessionId]
          : null;
      if (latest != null &&
          (latest.state == 'license-request' || _emeSessions.length == 1)) {
        return latest;
      }
      return null;
    }
    if (_emeSessions.isEmpty) return null;
    final latest = _latestEmeSessionId.isNotEmpty
        ? _emeSessions[_latestEmeSessionId]
        : null;
    return latest ?? _emeSessions.values.last;
  }

  Future<void> _handleNativeCdmEvent(
    NativeCdmEvent event,
    NativePlatformCdmAdapter adapter,
  ) async {
    if (_disposed) return;
    final type =
        event.type.trim().toLowerCase().replaceAll(RegExp(r'[_\-\s]'), '');
    final record = _findRecordForNativeEvent(event.sessionId);
    if (record == null) return;
    switch (type) {
      case 'keystatus':
      case 'keystorechange':
        final kid = emeNormalizeHex(event.keyIdHex);
        final status = normalizeNativeCdmKeyStatus(event.status);
        if (kid.isNotEmpty &&
            status.isNotEmpty &&
            status != 'unknown' &&
            status != 'event') {
          final changed = record.keyStatuses[kid] != status;
          _recordNativeKeyStatus(record, kid, status);
          if (_licenseStore != null && _recordIsPersistent(record)) {
            await _syncStoredStatusFromRecord(record);
          }
          if (changed) {
            _engine.emeKeystorechange(record.sessionId);
          }
          _notify();
          return;
        }
        final nativeSid = event.sessionId.isNotEmpty
            ? event.sessionId
            : record.nativeSessionId;
        if (nativeSid == null || nativeSid.isEmpty) return;
        try {
          final snapshot = await adapter.getKeyStatus(nativeSid);
          if (_disposed) return;
          final statuses = <String, String>{...snapshot.statuses};
          for (final key in snapshot.keys) {
            final entryKid = emeNormalizeHex(key['keyIdHex']);
            if (entryKid.isEmpty) continue;
            statuses.putIfAbsent(
              entryKid,
              () => normalizeNativeCdmKeyStatus(key['status']),
            );
          }
          if (statuses.isNotEmpty) {
            await _applyKeyStatusMap(
              record,
              statuses,
              backend: EmeCdmBackend.native,
            );
            if (_licenseStore != null && _recordIsPersistent(record)) {
              await _syncStoredStatusFromRecord(record);
            }
          }
          _notify();
        } catch (e, st) {
          if (!_disposed) _reportError(e, st);
          _notify();
        }
        return;

      case 'keymessage':
      case 'licenserenewal':
      case 'licenserequest':
      case 'message':
        final raw = event.raw;
        final rawType = (raw['messageType'] ??
                raw['message_type'] ??
                raw['keyMessageType'] ??
                raw['key_message_type'])
            ?.toString()
            .trim();
        final isRenewal = type == 'licenserenewal' ||
            (rawType ?? '').toLowerCase().contains('renewal');
        final messageType = (rawType != null && rawType.isNotEmpty)
            ? rawType
            : (isRenewal ? 'license-renewal' : 'license-request');
        var messageHex = event.requestHex ?? '';
        if (messageHex.isEmpty) {
          final rawBytes = raw['messageBytes'] ??
              raw['message_bytes'] ??
              raw['data'];
          if (rawBytes != null) {
            messageHex = nativeCdmNormalizeHex(rawBytes);
          }
        }
        _engine.emeMessage(record.sessionId, messageType, messageHex);
        _notify();
        return;

      case 'sessionclosed':
        record.nativeSessionId = null;
        record.state = 'closed';
        _engine.emeKeystorechange(record.sessionId);
        _notify();
        return;

      case 'sessioncreated':
        if (event.sessionId.isNotEmpty) {
          record.nativeSessionId = event.sessionId;
        }
        _notify();
        return;

      case 'error':
        final message = event.message.trim().isNotEmpty
            ? event.message.trim()
            : (event.code.trim().isNotEmpty
                ? event.code.trim()
                : 'Native CDM error');
        record.state = 'error';
        record.error = message;
        _lastError = message;
        _engine.emeError(record.lastRequestId, message);
        onError?.call(StateError(message), StackTrace.current);
        _notify();
        return;

      default:
        return;
    }
  }

  void _recordNativeKeyStatus(
    _EmeSessionRecord record,
    String keyIdHex,
    String status,
  ) {
    final kid = emeNormalizeHex(keyIdHex);
    if (kid.isEmpty) return;
    final normalized = normalizeNativeCdmKeyStatus(status);
    final effective = normalized.isEmpty ? 'unknown' : normalized;
    if (!record.keyIds.contains(kid)) record.keyIds.add(kid);
    record.keyStatuses[kid] = effective;
    if (effective == 'usable' && record.state != 'closed') {
      record.state = 'usable';
      record.error = null;
    }
    final entry = EmeKeyStatusEntry(
      sessionId: record.sessionId,
      keyIdHex: kid,
      status: effective,
      backend: EmeCdmBackend.native,
    );
    _keyStatusEntries.add(entry);
    if (record.sessionId.isNotEmpty) {
      _engine.emeKeyStatus(record.sessionId, kid, effective);
    }
    onKeyStatus?.call(entry);
  }

  Future<int> _applyKeyStatusMap(
    _EmeSessionRecord record,
    Map<String, String> statuses, {
    required String backend,
  }) async {
    var emitted = 0;
    var anyUsable = false;
    for (final entry in statuses.entries) {
      final kid = emeNormalizeHex(entry.key);
      if (kid.isEmpty) continue;
      final normalized = normalizeNativeCdmKeyStatus(entry.value);
      final effective = normalized.isEmpty ? 'unknown' : normalized;
      if (effective == 'usable') anyUsable = true;
      if (record.keyStatuses[kid] == effective) continue;
      if (!record.keyIds.contains(kid)) record.keyIds.add(kid);
      record.keyStatuses[kid] = effective;
      final statusEntry = EmeKeyStatusEntry(
        sessionId: record.sessionId,
        keyIdHex: kid,
        status: effective,
        backend: backend,
      );
      _keyStatusEntries.add(statusEntry);
      if (record.sessionId.isNotEmpty) {
        _engine.emeKeyStatus(record.sessionId, kid, effective);
      }
      onKeyStatus?.call(statusEntry);
      emitted++;
    }
    if (anyUsable && record.state != 'closed') {
      record.state = 'usable';
      record.error = null;
    }
    if (emitted > 0 && record.sessionId.isNotEmpty) {
      _engine.emeKeystorechange(record.sessionId);
    }
    return emitted;
  }

  // ---- lifecycle ---------------------------------------------------------

  /// Starts polling the engine queues. The first pump runs immediately.
  void start() {
    if (_disposed || _started) return;
    _started = true;
    unawaited(pumpOnce());
    if (pollInterval > Duration.zero) {
      _timer = Timer.periodic(pollInterval, (_) {
        if (!_disposed) unawaited(pumpOnce());
      });
    }
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _started = false;
  }

  void cancel() => stop();

  /// Drains MSE + EME queues once. Serialized; concurrent calls share the
  /// in-flight pump future.
  Future<void> pumpOnce() {
    if (_disposed) return Future<void>.value();
    final existing = _pumpInFlight;
    if (existing != null) return existing;
    final future = _doPump();
    _pumpInFlight = future;
    future.whenComplete(() {
      if (identical(_pumpInFlight, future)) _pumpInFlight = null;
    });
    return future;
  }

  Future<void> poll() => pumpOnce();
  Future<void> pump() => pumpOnce();
  Future<void> pollNow() => pumpOnce();

  Future<void> _doPump() async {
    try {
      await _drainMse();
    } catch (e, st) {
      _reportError(e, st);
    }
    if (_disposed) return;
    try {
      await _drainEme();
    } catch (e, st) {
      _reportError(e, st);
    }
  }

  // ---- queue decoding ----------------------------------------------------

  List<Map<String, dynamic>> _decodeList(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return const <Map<String, dynamic>>[];
    try {
      final decoded = jsonDecode(text);
      if (decoded is List) {
        return decoded
            .whereType<Map>()
            .map((m) => Map<String, dynamic>.from(m))
            .toList(growable: false);
      }
    } catch (_) {}
    return const <Map<String, dynamic>>[];
  }

  int _asInt(dynamic v, [int fallback = 0]) {
    if (v is num) return v.toInt();
    return int.tryParse('$v') ?? fallback;
  }

  double _asDouble(dynamic v, [double fallback = 0.0]) {
    if (v is num) return v.toDouble();
    return double.tryParse('$v') ?? fallback;
  }

  String _asString(dynamic v) => v == null ? '' : '$v';

  // ---- MSE draining ------------------------------------------------------

  Future<void> _drainMse() async {
    final requests = _decodeList(_engine.drainMseRequests());
    final chunksRaw = _engine.takeMseChunks();
    final chunks = _decodeList(chunksRaw);
    final chunkById = <int, Map<String, dynamic>>{};
    for (final chunk in chunks) {
      final id = _asInt(chunk['id'], -1);
      if (id >= 0 && !chunkById.containsKey(id)) chunkById[id] = chunk;
    }
    final usedChunkIds = <int>{};
    for (final req in requests) {
      if (_disposed) return;
      _mseRequestCount++;
      await _handleMseRequest(req, chunkById, usedChunkIds);
    }
    // Chunks without a paired appendBuffer request (e.g. drained separately).
    for (final chunk in chunks) {
      if (_disposed) return;
      final id = _asInt(chunk['id'], -1);
      if (id >= 0 && usedChunkIds.contains(id)) continue;
      if (id >= 0) usedChunkIds.add(id);
      final synthetic = <String, dynamic>{
        'id': id,
        'type': 'appendBuffer',
        'mediaSourceId': chunk['mediaSourceId'],
        'sourceBufferId': chunk['sourceBufferId'],
        'mime': chunk['mime'],
      };
      await _handleMseRequest(synthetic, chunkById, usedChunkIds,
          fallbackChunk: chunk);
    }
  }

  Map<String, dynamic>? _findChunk(
    Map<String, dynamic> req,
    Map<int, Map<String, dynamic>> chunkById,
    Set<int> usedChunkIds,
  ) {
    final id = _asInt(req['id'], -1);
    if (id >= 0) {
      final exact = chunkById[id];
      if (exact != null) return exact;
    }
    final ms = _asInt(req['mediaSourceId'], -1);
    final sb = _asInt(req['sourceBufferId'], -1);
    for (final entry in chunkById.entries) {
      if (usedChunkIds.contains(entry.key)) continue;
      final c = entry.value;
      if (_asInt(c['mediaSourceId'], -1) == ms &&
          _asInt(c['sourceBufferId'], -1) == sb) {
        return c;
      }
    }
    return null;
  }

  Future<void> _handleMseRequest(
    Map<String, dynamic> req,
    Map<int, Map<String, dynamic>> chunkById,
    Set<int> usedChunkIds, {
    Map<String, dynamic>? fallbackChunk,
  }) async {
    final type = _asString(req['type']).trim().toLowerCase();
    final mediaSourceId = _asInt(req['mediaSourceId'], 0);
    final jsSourceBufferId = _asInt(req['sourceBufferId'], 0);
    var mime = _asString(req['mime']).trim();

    switch (type) {
      case 'addsourcebuffer':
        final rec = await _ensureMediaSource(
            mediaSourceId, jsSourceBufferId, mime,
            createSourceBuffer: false);
        if (rec == null) return;
        // Constructor registered the primary source buffer; extra ids need
        // native addSourceBuffer.
        if (jsSourceBufferId > 0 &&
            !rec.sourceBufferMap.containsKey(jsSourceBufferId)) {
          await _ensureSourceBuffer(rec, mediaSourceId, jsSourceBufferId, mime);
        }
        if (!rec.sourceOpenSent) {
          rec.sourceOpenSent = true;
          _emitMseEvent(mediaSourceId, 0, 'sourceopen', '');
        }
        _notify();
        return;

      case 'appendbuffer':
        final chunk =
            fallbackChunk ?? _findChunk(req, chunkById, usedChunkIds);
        final chunkId = chunk != null
            ? _asInt(chunk['id'], -1)
            : _asInt(req['id'], -1);
        if (chunkId >= 0) usedChunkIds.add(chunkId);
        final effectiveMime = mime.isNotEmpty
            ? mime
            : (chunk != null ? _asString(chunk['mime']).trim() : '');
        final hex =
            chunk != null ? _asString(chunk['dataHex']) : _asString(req['dataHex']);
        Uint8List bytes;
        try {
          bytes = emeHexToBytes(hex);
        } catch (e) {
          final message = 'invalid MSE hex payload: $e';
          _mseChunkErrors[chunkId] = message;
          _emitMseEvent(mediaSourceId, jsSourceBufferId, 'error',
              jsonEncode(<String, dynamic>{'message': message}));
          return;
        }
        final rec = await _ensureMediaSource(
          mediaSourceId,
          jsSourceBufferId,
          effectiveMime.isEmpty ? defaultMseMime : effectiveMime,
        );
        if (rec == null) return;
        final nativeSb =
            rec.sourceBufferMap[jsSourceBufferId] ?? jsSourceBufferId;
        _mseChunkCount++;
        try {
          await rec.controller.appendBuffer(
            bytes,
            mime: effectiveMime.isEmpty ? null : effectiveMime,
            sourceBufferId: nativeSb,
          );
        } catch (e, st) {
          final message = '$e';
          _mseChunkErrors[chunkId] = message;
          _reportError(e, st);
          _emitMseEvent(mediaSourceId, jsSourceBufferId, 'error',
              jsonEncode(<String, dynamic>{'message': message}));
          _notify();
          return;
        }
        final detail = _bufferedDetail(rec.controller);
        _emitMseEvent(
            mediaSourceId, jsSourceBufferId, 'updateend', detail);
        _notify();
        return;

      case 'remove':
        final rec = _mediaSources[mediaSourceId];
        if (rec == null || rec.closed) {
          _emitMseEvent(mediaSourceId, jsSourceBufferId, 'error',
              jsonEncode(<String, dynamic>{'message': 'unknown MediaSource'}));
          return;
        }
        final nativeSb =
            rec.sourceBufferMap[jsSourceBufferId] ?? jsSourceBufferId;
        try {
          await rec.controller.removeRange(
            _asDouble(req['start'], 0.0),
            _asDouble(req['end'], 0.0),
            sourceBufferId: nativeSb,
          );
          _emitMseEvent(mediaSourceId, jsSourceBufferId, 'updateend',
              _bufferedDetail(rec.controller));
        } catch (e) {
          _emitMseEvent(mediaSourceId, jsSourceBufferId, 'error',
              jsonEncode(<String, dynamic>{'message': '$e'}));
        }
        _notify();
        return;

      case 'abort':
        final rec = _mediaSources[mediaSourceId];
        if (rec != null && !rec.closed) {
          final nativeSb =
              rec.sourceBufferMap[jsSourceBufferId] ?? jsSourceBufferId;
          try {
            await rec.controller.abort(sourceBufferId: nativeSb);
          } catch (e) {
            _emitMseEvent(mediaSourceId, jsSourceBufferId, 'error',
                jsonEncode(<String, dynamic>{'message': '$e'}));
          }
        }
        _emitMseEvent(mediaSourceId, jsSourceBufferId, 'abort', '');
        _notify();
        return;

      case 'changetype':
        final rec = _mediaSources[mediaSourceId];
        if (rec != null && !rec.closed) {
          final nativeSb =
              rec.sourceBufferMap[jsSourceBufferId] ?? jsSourceBufferId;
          try {
            await rec.controller.changeType(mime, sourceBufferId: nativeSb);
            rec.mimeByJsSourceBuffer[jsSourceBufferId] = mime;
          } catch (e) {
            _emitMseEvent(mediaSourceId, jsSourceBufferId, 'error',
                jsonEncode(<String, dynamic>{'message': '$e'}));
          }
        }
        _notify();
        return;

      case 'endofstream':
        final rec = _mediaSources[mediaSourceId];
        if (rec == null || rec.closed) {
          _emitMseEvent(mediaSourceId, 0, 'error',
              jsonEncode(<String, dynamic>{'message': 'unknown MediaSource'}));
          return;
        }
        final err = _asString(req['detail']).trim();
        try {
          await rec.controller.endOfStream(error: err.isEmpty ? null : err);
          _emitMseEvent(mediaSourceId, 0, 'sourceended', '');
        } catch (e) {
          _emitMseEvent(mediaSourceId, 0, 'error',
              jsonEncode(<String, dynamic>{'message': '$e'}));
        }
        _notify();
        return;

      case 'removesourcebuffer':
        final rec = _mediaSources[mediaSourceId];
        if (rec != null && !rec.closed) {
          final removed = rec.sourceBufferMap.remove(jsSourceBufferId);
          rec.mimeByJsSourceBuffer.remove(jsSourceBufferId);
          if (removed != null) rec.nativeSourceBufferIds.remove(removed);
          if (rec.sourceBufferMap.isEmpty) {
            await closeMediaSource(mediaSourceId, notifyJs: true);
            return;
          }
        }
        _notify();
        return;

      case 'setduration':
      case 'duration':
        final rec = _mediaSources[mediaSourceId];
        if (rec != null && !rec.closed) {
          final seconds = _asDouble(
            req['end'] ?? req['start'] ?? req['duration'],
            rec.lastDuration ?? 0.0,
          );
          rec.lastDuration = seconds;
          try {
            await rec.controller.setDuration(seconds);
          } catch (_) {}
        }
        return;

      case 'setliveseekablerange':
      case 'clearliveseekablerange':
        return;

      default:
        return;
    }
  }

  String _bufferedDetail(MseControllerLike controller) {
    final state = controller.state;
    if (state != null) return jsonEncode(state.buffered);
    if (controller is _DynamicMseController) {
      final raw = controller.rawBufferedRanges;
      if (raw != null) return jsonEncode(raw);
    }
    return '';
  }

  int _emitMseEvent(
      int mediaSourceId, int sourceBufferId, String kind, String detail) {
    final status = _engine.mseEvent(
        mediaSourceId, sourceBufferId, kind, detail);
    _lastMseEventStatus = status;
    return status;
  }

  Future<_MseMediaSourceRecord?> _ensureMediaSource(
    int mediaSourceId,
    int jsSourceBufferId,
    String mime, {
    bool createSourceBuffer = true,
  }) async {
    final existing = _mediaSources[mediaSourceId];
    if (existing != null && !existing.closed) {
      if (createSourceBuffer && jsSourceBufferId > 0) {
        await _ensureSourceBuffer(
            existing, mediaSourceId, jsSourceBufferId, mime);
      }
      return existing;
    }
    if (!createSourceBuffer) {
      // addSourceBuffer itself creates the controller with the primary buffer
      // already registered.
    }
    final primaryJsId = jsSourceBufferId > 0 ? jsSourceBufferId : 1;
    final effectiveMime = mime.trim().isEmpty ? defaultMseMime : mime.trim();
    MseControllerLike controller;
    try {
      dynamic raw = _controllerFactory(
        mime: effectiveMime,
        sourceBufferId: primaryJsId,
      );
      if (raw is Future) raw = await raw;
      controller = raw is MseControllerLike
          ? raw
          : _DynamicMseController(raw, effectiveMime, primaryJsId);
    } catch (e, st) {
      _reportError(e, st);
      _emitMseEvent(mediaSourceId, jsSourceBufferId, 'error',
          jsonEncode(<String, dynamic>{'message': 'MSE open failed: $e'}));
      return null;
    }
    final rec = _MseMediaSourceRecord(
      mediaSourceId: mediaSourceId,
      controller: controller,
      nextNativeSbId: primaryJsId + 1,
    );
    rec.sourceBufferMap[primaryJsId] = primaryJsId;
    rec.nativeSourceBufferIds.add(primaryJsId);
    rec.mimeByJsSourceBuffer[primaryJsId] = effectiveMime;
    _mediaSources[mediaSourceId] = rec;
    // Install keys learned before the media source existed.
    if (_knownKeys.isNotEmpty) {
      for (final key in _knownKeys.values) {
        try {
          await controller.addKey(key.kidHex, key.keyHex);
        } catch (e, st) {
          _reportError(e, st);
        }
      }
    }
    if (!rec.sourceOpenSent) {
      rec.sourceOpenSent = true;
      _emitMseEvent(mediaSourceId, 0, 'sourceopen', '');
    }
    if (controller.error != null && !controller.supported) {
      _emitMseEvent(mediaSourceId, jsSourceBufferId, 'error',
          jsonEncode(<String, dynamic>{'message': controller.error}));
    }
    _notify();
    return rec;
  }

  Future<void> _ensureSourceBuffer(
    _MseMediaSourceRecord rec,
    int mediaSourceId,
    int jsSourceBufferId,
    String mime,
  ) async {
    if (jsSourceBufferId <= 0) return;
    if (rec.sourceBufferMap.containsKey(jsSourceBufferId)) return;
    var nativeId = jsSourceBufferId;
    if (rec.nativeSourceBufferIds.contains(nativeId)) {
      while (rec.nativeSourceBufferIds.contains(rec.nextNativeSbId)) {
        rec.nextNativeSbId++;
      }
      nativeId = rec.nextNativeSbId;
    }
    rec.nextNativeSbId = nativeId + 1;
    final effectiveMime = mime.trim().isEmpty ? defaultMseMime : mime.trim();
    try {
      await rec.controller.addSourceBuffer(nativeId, effectiveMime);
    } catch (e) {
      _emitMseEvent(mediaSourceId, jsSourceBufferId, 'error',
          jsonEncode(<String, dynamic>{'message': 'addSourceBuffer failed: $e'}));
      return;
    }
    rec.sourceBufferMap[jsSourceBufferId] = nativeId;
    rec.nativeSourceBufferIds.add(nativeId);
    rec.mimeByJsSourceBuffer[jsSourceBufferId] = effectiveMime;
  }

  // ---- EME draining ------------------------------------------------------

  Future<void> _drainEme() async {
    final requests = _decodeList(_engine.drainEmeRequests());
    for (final map in requests) {
      if (_disposed) return;
      _emeRequestCount++;
      final req = EmeHostRequest.fromJson(map);
      await _handleEmeRequest(req);
    }
  }

  Future<void> _handleEmeRequest(EmeHostRequest req) async {
    switch (req.normalizedType) {
      case 'generaterequest':
        await _handleEmeLicenseRequest(req);
        return;
      case 'update':
        await _handleEmeUpdate(req);
        return;
      case 'setservercertificate':
        _serverCertificateHex = emeNormalizeHex(req.dataHex);
        final session = _emeSessions[_latestEmeSessionId];
        if (session != null) {
          _notify();
        }
        return;
      case 'load':
        await _handleEmeLoad(req);
        return;
      case 'remove':
        await _handleEmeRemove(req);
        return;
      case 'close':
        await _handleEmeClose(req);
        return;
      default:
        // Best-effort acknowledgement for unknown host↔page operations.
        if (req.id > 0) {
          _engine.emeLicense(req.id, req.dataHex);
        }
        return;
    }
  }

  _EmeSessionRecord _sessionFor(EmeHostRequest req) {
    final sid = req.sessionId.isNotEmpty
        ? req.sessionId
        : 'request-${req.id}';
    final record = _emeSessions.putIfAbsent(
      sid,
      () => _EmeSessionRecord(
        sessionId: req.sessionId,
        keySystem: req.keySystem,
        sessionType: req.sessionType.isEmpty ? 'temporary' : req.sessionType,
      ),
    );
    _latestEmeSessionId = record.sessionId.isNotEmpty ? record.sessionId : sid;
    return record;
  }

  void _releaseRecordKeys(_EmeSessionRecord record) {
    final backend =
        record.backend.isEmpty ? _defaultBackend() : record.backend;
    for (final kid in List<String>.from(record.keyIds)) {
      if (record.keyStatuses[kid] == 'released') continue;
      record.keyStatuses[kid] = 'released';
      final entry = EmeKeyStatusEntry(
        sessionId: record.sessionId,
        keyIdHex: kid,
        status: 'released',
        backend: backend,
      );
      _keyStatusEntries.add(entry);
      if (record.sessionId.isNotEmpty) {
        _engine.emeKeyStatus(record.sessionId, kid, 'released');
      }
      onKeyStatus?.call(entry);
    }
  }

  Future<void> _closeNativeSession(
    _EmeSessionRecord record, {
    required String reason,
  }) async {
    final sid = record.nativeSessionId;
    record.nativeSessionId = null;
    if (sid == null || sid.isEmpty) return;
    final adapter = cdmAdapter;
    if (adapter is NativePlatformCdmAdapter && adapter.nativeSessionsAvailable) {
      try {
        await adapter.closeSession(sid);
      } catch (e) {
        record.fallbackReason ??=
            'Native CDM session close failed during $reason: ${_describeNativeError(e)}';
      }
    }
  }

  // ---- persistent license store integration ------------------------------

  bool _recordIsPersistent(_EmeSessionRecord record, [EmeHostRequest? req]) {
    final type = (req != null && req.sessionType.trim().isNotEmpty)
        ? req.sessionType.trim()
        : record.sessionType.trim();
    return normalizeStoredLicenseType(type) == 'persistent';
  }

  List<StoredKey> _bridgeStoredKeysFromMedia(
    Iterable<MediaDrmKey> keys, [
    Iterable<StoredKey> existing = const <StoredKey>[],
  ]) {
    final byId = <String, StoredKey>{};
    final order = <String>[];
    void add(StoredKey key) {
      if (key.key.isEmpty) return;
      final kid = normalizeStoredLicenseHex(key.kid);
      final type = key.type.trim().isEmpty ? 'CONTENT' : key.type.toUpperCase();
      final id = '$kid:$type';
      if (!byId.containsKey(id)) order.add(id);
      byId[id] = key.copyWith(kid: kid, type: type);
    }

    for (final key in keys) {
      add(StoredKey(
        kid: key.kidHex,
        key: key.keyHex,
        type: 'CONTENT',
      ));
    }
    if (byId.isEmpty && existing.isNotEmpty) {
      for (final key in existing) {
        add(key);
      }
    }
    return List<StoredKey>.unmodifiable(
      order.map((id) => byId[id]!).toList(growable: false),
    );
  }

  List<MediaDrmKey> _bridgeMediaKeysFromStored(StoredLicense license) {
    final out = <MediaDrmKey>[];
    final seen = <String>{};
    for (final key in license.keys) {
      try {
        final parsed = MediaDrmKey.parse(key.kid, key.key);
        if (seen.add(parsed.kidHex)) out.add(parsed);
      } catch (_) {}
    }
    return out;
  }

  Map<String, String> _bridgeStatusesFromStored(StoredLicense license) {
    final out = <String, String>{};
    final raw = license.metadata['keyStatuses'] ?? license.metadata['key_statuses'];
    if (raw is Map) {
      raw.forEach((kid, status) {
        final normalizedKid = emeNormalizeHex('$kid');
        if (normalizedKid.isEmpty) return;
        final normalized = normalizeNativeCdmKeyStatus(status);
        out[normalizedKid] =
            (normalized.isEmpty || normalized == 'unknown') ? 'usable' : normalized;
      });
    }
    for (final kid in license.keyIds) {
      out.putIfAbsent(kid, () => 'usable');
    }
    return out;
  }

  bool _storedMaterialChanged(
    StoredLicense existing,
    List<StoredKey> keys,
    Uint8List? opaque,
    StoredLicensePolicy? policy,
  ) {
    if (!existing.isUsable()) return true;
    if (opaque != null) {
      final existingBytes = existing.opaqueLicense;
      if (existingBytes == null || existingBytes.length != opaque.length) {
        return true;
      }
      for (var i = 0; i < opaque.length; i++) {
        if (existingBytes[i] != opaque[i]) return true;
      }
    }
    if (keys.isNotEmpty) {
      if (existing.keys.length != keys.length) return true;
      for (final key in keys) {
        final match = existing.keys.where(
          (e) => e.kid == key.kid && e.type == key.type,
        );
        if (match.isEmpty) return true;
        final current = match.first;
        if (current.key != key.key || current.iv != key.iv) return true;
      }
    }
    if (policy?.expiresAt != null) {
      final old = existing.expiresAt;
      if (old == null || !old.isAtSameMomentAs(policy!.expiresAt!)) {
        return true;
      }
    }
    return false;
  }

  Future<StoredLicense?> _persistBridgeLicense({
    required _EmeSessionRecord record,
    required EmeHostRequest req,
    required EmeLicenseResponse response,
    Iterable<MediaDrmKey> extraKeys = const <MediaDrmKey>[],
  }) async {
    final store = _licenseStore;
    if (store == null || !_recordIsPersistent(record, req)) return null;
    final keySystemRaw = req.keySystem.trim().isNotEmpty
        ? req.keySystem.trim()
        : record.keySystem.trim();
    if (keySystemRaw.isEmpty) return null;
    final keySystem = normalizeStoredLicenseKeySystem(keySystemRaw);
    final requestedSession = req.sessionId.trim().isNotEmpty
        ? req.sessionId.trim()
        : record.sessionId.trim();
    final keySetId = (response.keySetId ?? record.keySetIdHex ?? '').trim();
    final nativeId = record.nativeSessionId?.trim() ?? '';
    final sessionForStore = requestedSession.isNotEmpty
        ? requestedSession
        : (keySetId.isNotEmpty ? keySetId : nativeId);
    final suppliedKeys = <MediaDrmKey>[
      ...extraKeys,
      ...response.keys,
    ];
    final storedKeys = _bridgeStoredKeysFromMedia(suppliedKeys);
    Uint8List? opaque;
    if (response.licenseBytes != null) {
      opaque = Uint8List.fromList(response.licenseBytes!);
    } else if (response.licenseHex != null &&
        response.licenseHex!.trim().isNotEmpty) {
      try {
        opaque = emeHexToBytes(response.licenseHex!);
      } catch (_) {}
    }
    final statuses = <String, String>{};
    final combinedStatuses = <String, String>{
      ...?response.keyStatuses.isEmpty ? null : response.keyStatuses,
      ...record.keyStatuses,
    };
    combinedStatuses.forEach((kid, status) {
      final normalizedKid = normalizeStoredLicenseHex(kid);
      if (normalizedKid.isEmpty) return;
      final normalized = normalizeNativeCdmKeyStatus(status);
      statuses[normalizedKid] =
          normalized.isEmpty ? 'usable' : normalized;
    });
    final allKeyIds = <String>[...statuses.keys];
    for (final key in storedKeys) {
      if (key.kid.isNotEmpty && !allKeyIds.contains(key.kid)) {
        allKeyIds.add(key.kid);
      }
    }
    StoredLicense? existing;
    if (record.persistentLicenseId != null &&
        record.persistentLicenseId!.trim().isNotEmpty) {
      existing = await store.get(record.persistentLicenseId!);
    }
    if (existing == null && sessionForStore.isNotEmpty) {
      existing = await store.findBySession(
        keySystem: keySystem,
        sessionId: sessionForStore,
        usableOnly: false,
      );
    }
    if (existing == null && keySetId.isNotEmpty) {
      existing = await store.findBySession(
        keySystem: keySystem,
        sessionId: keySetId,
        usableOnly: false,
      );
    }
    if (existing == null && nativeId.isNotEmpty) {
      existing = await store.findBySession(
        keySystem: keySystem,
        sessionId: nativeId,
        usableOnly: false,
      );
    }
    final policy = response.licensePolicy;
    final meta = <String, dynamic>{
      'format': 'eme-bridge',
      if (nativeId.isNotEmpty) 'nativeSessionId': nativeId,
      if (requestedSession.isNotEmpty) 'requestedSessionId': requestedSession,
      if (keySetId.isNotEmpty) 'keySetId': keySetId,
      if (allKeyIds.isNotEmpty) 'keyIds': allKeyIds,
      if (statuses.isNotEmpty) 'keyStatuses': statuses,
      if (record.backend.isNotEmpty) 'backend': record.backend,
      'requestId': req.id,
    };
    StoredLicense stored;
    if (existing != null) {
      final changed = _storedMaterialChanged(existing, storedKeys, opaque, policy);
      if (changed) {
        stored = await store.renew(
          existing.id,
          keys: storedKeys.isEmpty ? null : storedKeys,
          opaqueLicense: opaque,
          policy: policy,
          serverUrl: response.serverUrl,
          metadata: meta,
        ) ??
            existing;
      } else {
        stored = await store.save(existing.copyWith(
          metadata: <String, dynamic>{...existing.metadata, ...meta},
          policy: policy ?? existing.policy,
          serverUrl: response.serverUrl ?? existing.serverUrl,
          keySetId: keySetId.isNotEmpty ? keySetId : existing.keySetId,
        ));
      }
    } else {
      final id = cdmPersistentLicenseId(
        keySystem: keySystem,
        sessionId: sessionForStore.isEmpty ? keySystem : sessionForStore,
        keySetId: keySetId,
      );
      stored = await store.save(StoredLicense(
        id: id,
        keySystem: keySystem,
        sessionId: sessionForStore,
        keySetId: keySetId.isNotEmpty ? keySetId : null,
        serverUrl: (response.serverUrl ?? '').trim(),
        licenseType: StoredLicense.licenseTypePersistent,
        keys: storedKeys,
        policy: policy ?? const StoredLicensePolicy(),
        opaqueLicense: opaque,
        metadata: meta,
      ));
    }
    record.persistentLicenseId = stored.id;
    final pSid = (stored.keySetId?.trim().isNotEmpty ?? false)
        ? stored.keySetId
        : (stored.sessionId.trim().isNotEmpty ? stored.sessionId : null);
    if (pSid != null) record.persistentSessionId = pSid;
    if (stored.keySetId != null && stored.keySetId!.trim().isNotEmpty) {
      record.keySetIdHex = stored.keySetId;
    }
    return stored;
  }

  Future<EmeLicenseResponse?> _loadStoredLicenseResponse(
    _EmeSessionRecord record,
    EmeHostRequest req, {
    bool skipIfRenewalDue = false,
  }) async {
    final store = _licenseStore;
    if (store == null || !_recordIsPersistent(record, req)) return null;
    final keySystemRaw = req.keySystem.trim().isNotEmpty
        ? req.keySystem.trim()
        : record.keySystem.trim();
    if (keySystemRaw.trim().isEmpty) return null;
    final keySystem = normalizeStoredLicenseKeySystem(keySystemRaw);
    final requestedSession = req.sessionId.trim().isNotEmpty
        ? req.sessionId.trim()
        : record.sessionId.trim();
    final stored = await store.findMatching(
      keySystem: keySystem,
      sessionId: requestedSession.isEmpty ? null : requestedSession,
      keyIds: req.keyIds,
    );
    if (stored == null) return null;
    if (skipIfRenewalDue && stored.needsRenewal()) {
      // Let the configured DrmLicenseService refresh/renew the stored license
      // through the license server instead of serving the aging cache.
      return null;
    }
    final mediaKeys = _bridgeMediaKeysFromStored(stored);
    var statuses = _bridgeStatusesFromStored(stored);
    String? nativeSessionId;
    String? fallbackReason;
    final adapter = cdmAdapter;
    if (adapter is NativePlatformCdmAdapter) {
      final keySystemOk = req.keySystem.trim().isEmpty ||
          adapter.supportsKeySystem(req.keySystem) ||
          adapter.supportsKeySystem(stored.keySystem);
      if (adapter.nativeSessionsAvailable && keySystemOk) {
        try {
          final session = await adapter.loadPersistentSession(
            keySystem: stored.keySystem,
            sessionId: requestedSession.isEmpty ? null : requestedSession,
            keyIds: req.keyIds,
            initData: req.initDataBytes,
            initDataHex: req.initDataHex,
            initDataType: req.initDataType,
            mime: 'video/mp4',
            touch: true,
          );
          if (session != null) {
            nativeSessionId = session.sessionId;
            try {
              final snapshot = await adapter.getKeyStatus(session.sessionId);
              if (snapshot.statuses.isNotEmpty) {
                statuses = <String, String>{...snapshot.statuses};
              }
            } catch (_) {}
          }
        } catch (e) {
          fallbackReason =
              'Stored native license load failed: ${_describeNativeError(e)}';
        }
      } else if (mediaKeys.isEmpty) {
        return null;
      }
    } else {
      try {
        await store.markUsed(stored.id);
      } catch (_) {}
    }
    if (nativeSessionId == null && mediaKeys.isEmpty) return null;
    record.persistentLicenseId = stored.id;
    final pSid = (stored.keySetId?.trim().isNotEmpty ?? false)
        ? stored.keySetId!
        : (stored.sessionId.trim().isNotEmpty ? stored.sessionId : null);
    if (pSid != null) record.persistentSessionId = pSid;
    if (stored.keySetId != null && stored.keySetId!.trim().isNotEmpty) {
      record.keySetIdHex = stored.keySetId;
    }
    final opaque = stored.opaqueLicense;
    final messages = <EmeHostMessage>[];
    if (stored.needsRenewal()) {
      messages.add(EmeHostMessage(
        type: 'license-renewal',
        bytes: Uint8List.fromList(opaque ?? Uint8List(0)),
      ));
    }
    final usable = statuses.values.any((s) => s.trim().toLowerCase() == 'usable');
    return EmeLicenseResponse(
      licenseHex: opaque == null ? null : emeBytesToHex(opaque),
      licenseBytes: opaque == null ? null : Uint8List.fromList(opaque),
      keys: List<MediaDrmKey>.unmodifiable(mediaKeys),
      messages: List<EmeHostMessage>.unmodifiable(messages),
      status: usable ? 'usable' : 'license-acquired',
      keyStatuses: Map<String, String>.unmodifiable(statuses),
      nativeSessionId: nativeSessionId,
      nativeSessionUsed: nativeSessionId != null,
      fallbackReason: fallbackReason,
      serverUrl: stored.serverUrl.isEmpty ? null : stored.serverUrl,
      licensePolicy: stored.policy,
      keySetId: stored.keySetId,
      persistentSessionId: pSid,
    );
  }

  Future<void> _removeStoredLicenses(
    _EmeSessionRecord record,
    EmeHostRequest req,
  ) async {
    final store = _licenseStore;
    if (store == null) return;
    final keySystem = req.keySystem.trim().isNotEmpty
        ? req.keySystem.trim()
        : record.keySystem.trim();
    final sessions = <String>{
      if (req.sessionId.trim().isNotEmpty) req.sessionId.trim(),
      if (record.sessionId.trim().isNotEmpty) record.sessionId.trim(),
      if (record.keySetIdHex?.trim().isNotEmpty ?? false)
        record.keySetIdHex!.trim(),
      if (record.persistentSessionId?.trim().isNotEmpty ?? false)
        record.persistentSessionId!.trim(),
      if (record.nativeSessionId?.trim().isNotEmpty ?? false)
        record.nativeSessionId!.trim(),
    };
    try {
      for (final sessionId in sessions) {
        await store.removeBySession(
          keySystem: keySystem,
          sessionId: sessionId,
        );
      }
      if (record.persistentLicenseId != null &&
          record.persistentLicenseId!.trim().isNotEmpty) {
        await store.remove(record.persistentLicenseId!.trim());
      }
      if (keySystem.isEmpty && sessions.isNotEmpty) {
        for (final sessionId in sessions) {
          await store.removeBySession(keySystem: '', sessionId: sessionId);
        }
      }
    } catch (e, st) {
      _reportError(e, st);
    }
    record.persistentLicenseId = null;
    record.persistentSessionId = null;
  }

  Future<void> _syncStoredStatusFromRecord(_EmeSessionRecord record) async {
    final store = _licenseStore;
    final id = record.persistentLicenseId;
    if (store == null || id == null || id.isEmpty) return;
    try {
      final existing = await store.get(id);
      if (existing == null) return;
      final raw = existing.metadata['keyStatuses'] ??
          existing.metadata['key_statuses'];
      final statuses = <String, String>{};
      if (raw is Map) {
        raw.forEach((kid, status) {
          final normalizedKid = normalizeStoredLicenseHex(kid);
          if (normalizedKid.isNotEmpty) {
            statuses[normalizedKid] = normalizeNativeCdmKeyStatus(status);
          }
        });
      }
      record.keyStatuses.forEach((kid, status) {
        final normalizedKid = normalizeStoredLicenseHex(kid);
        if (normalizedKid.isNotEmpty) {
          statuses[normalizedKid] = normalizeNativeCdmKeyStatus(status);
        }
      });
      final allKids = <String>[
        ...record.keyIds.map(normalizeStoredLicenseHex).where((k) => k.isNotEmpty),
      ];
      for (final kid in statuses.keys) {
        if (!allKids.contains(kid)) allKids.add(kid);
      }
      final meta = <String, dynamic>{
        ...existing.metadata,
        'keyStatuses': statuses,
        'keyIds': allKids,
      };
      final anyUsable = statuses.values
          .any((s) => s.trim().toLowerCase() == 'usable');
      final allExpired = statuses.isNotEmpty &&
          statuses.values.every((s) => s.trim().toLowerCase() == 'expired');
      if (allExpired) {
        await store.updateStatus(
          id,
          storedLicenseStatusExpired,
          persistNow: true,
        );
      } else if (anyUsable && existing.status == storedLicenseStatusExpired) {
        await store.renew(
          id,
          metadata: meta,
        );
      } else {
        await store.save(existing.copyWith(metadata: meta));
      }
    } catch (_) {}
  }

  Future<void> _persistBridgeUpdate({
    required _EmeSessionRecord record,
    required EmeHostRequest req,
    required List<MediaDrmKey> keys,
    String? keySetId,
    String? licenseHex,
  }) async {
    if (_licenseStore == null || !_recordIsPersistent(record, req)) return;
    try {
      Uint8List? licenseBytes;
      if (licenseHex != null && licenseHex.trim().isNotEmpty) {
        try {
          licenseBytes = emeHexToBytes(licenseHex);
        } catch (_) {}
      }
      await _persistBridgeLicense(
        record: record,
        req: req,
        response: EmeLicenseResponse(
          licenseHex: licenseHex,
          licenseBytes: licenseBytes,
          keys: keys,
          status: record.state,
          keyStatuses: Map<String, String>.from(record.keyStatuses),
          keySetId: keySetId ?? record.keySetIdHex,
          persistentSessionId: record.persistentSessionId,
        ),
      );
    } catch (e, st) {
      record.fallbackReason = 'License persistence failed: $e';
      _reportError(e, st);
    }
  }

  Future<void> _handleEmeLoad(EmeHostRequest req) async {
    final record = _sessionFor(req);
    record.lastRequestId = req.id;
    if (req.sessionType.isNotEmpty) record.sessionType = req.sessionType;
    record.state = 'license-request';
    record.error = null;
    if (_licenseStore != null && _recordIsPersistent(record, req)) {
      final storedResponse = await _loadStoredLicenseResponse(record, req);
      if (_disposed) return;
      if (storedResponse != null) {
        if (storedResponse.nativeSessionUsed) {
          record.nativeSessionId = storedResponse.nativeSessionId;
          record.backend = EmeCdmBackend.native;
          record.fallbackUsed = false;
          record.fallbackReason = null;
        } else {
          record.backend = _backendForResponse(
            record,
            storedResponse,
            nativeAttempted: true,
          );
          record.fallbackUsed = storedResponse.fallbackReason != null;
          record.fallbackReason = storedResponse.fallbackReason;
        }
        if (storedResponse.keySetId != null) {
          record.keySetIdHex = storedResponse.keySetId;
        }
        if (storedResponse.persistentSessionId != null) {
          record.persistentSessionId = storedResponse.persistentSessionId;
        }
        for (final msg in storedResponse.messages) {
          _engine.emeMessage(record.sessionId, msg.type, msg.hex);
        }
        if (storedResponse.keys.isNotEmpty) {
          final failures = await _applyKeys(
            storedResponse.keys,
            sessionId: record.sessionId,
            status: storedResponse.status,
            record: record,
            backend: record.backend,
          );
          if (failures.isNotEmpty) {
            final message = failures.first;
            record.state = 'error';
            record.error = message;
            _lastError = message;
            _engine.emeError(req.id, message);
            onError?.call(StateError(message), StackTrace.current);
            _notify();
            return;
          }
        }
        if (storedResponse.keyStatuses.isNotEmpty) {
          await _applyKeyStatusMap(
            record,
            storedResponse.keyStatuses,
            backend: record.backend.isEmpty
                ? EmeCdmBackend.native
                : record.backend,
          );
        }
        record.state = record.keyStatuses.values
                    .any((s) => s.trim().toLowerCase() == 'usable') ||
                storedResponse.status.trim().toLowerCase() == 'usable'
            ? 'usable'
            : 'license-acquired';
        _engine.emeLicense(req.id, storedResponse.resolvedLicenseHex ?? '');
        _engine.emeKeystorechange(record.sessionId);
        _notify();
        return;
      }
    }
    final adapter = cdmAdapter;
    if (adapter is NativePlatformCdmAdapter) {
      final keySystem = req.keySystem.trim().isNotEmpty
          ? req.keySystem.trim()
          : (adapter.capabilities.keySystems.isNotEmpty
              ? adapter.capabilities.keySystems.first
              : '');
      final keySystemOk = keySystem.isEmpty ||
          adapter.supportsKeySystem(keySystem) ||
          req.keySystem.trim().isEmpty;
      if (adapter.nativeSessionsAvailable && keySystemOk) {
        try {
          final session = await adapter.openOrCreateSession(
            keySystem: keySystem,
            initData: req.initDataBytes,
            initDataHex: req.initDataHex,
            initDataType: req.initDataType,
            mime: 'video/mp4',
            sessionType: record.sessionType.isEmpty
                ? 'persistent-license'
                : record.sessionType,
            sessionId:
                record.sessionId.isNotEmpty ? record.sessionId : null,
          );
          record.nativeSessionId = session.sessionId;
          record.backend = EmeCdmBackend.native;
          record.fallbackUsed = false;
          record.fallbackReason = null;
          try {
            final snapshot = await adapter.getKeyStatus(session.sessionId);
            if (_disposed) return;
            if (snapshot.statuses.isNotEmpty) {
              await _applyKeyStatusMap(
                record,
                snapshot.statuses,
                backend: EmeCdmBackend.native,
              );
            }
            record.state = record.keyStatuses.values.any(
              (s) => s.trim().toLowerCase() == 'usable',
            )
                ? 'usable'
                : 'license-acquired';
          } catch (_) {
            record.state = 'license-request';
          }
        } catch (e) {
          if (_disposed) return;
          if (_isNativeFallbackError(e)) {
            record.fallbackUsed = true;
            record.fallbackReason =
                'Native CDM load fallback: ${_describeNativeError(e)}';
            record.backend = adapter.capabilities.supportsExternalKeys
                ? EmeCdmBackend.external
                : EmeCdmBackend.clear;
            record.state = 'license-request';
          } else {
            final message = 'Native CDM load failed: $e';
            record.state = 'error';
            record.error = message;
            _lastError = message;
            _engine.emeError(req.id, message);
            onError?.call(StateError(message), StackTrace.current);
            _notify();
            return;
          }
        }
      } else {
        record.fallbackUsed = true;
        record.fallbackReason = _nativeUnavailableReason(adapter, keySystem);
        record.backend = adapter.capabilities.supportsExternalKeys
            ? EmeCdmBackend.external
            : EmeCdmBackend.clear;
      }
    }
    _engine.emeLicense(req.id, '');
    _notify();
  }

  Future<void> _handleEmeRemove(EmeHostRequest req) async {
    final record = _sessionFor(req);
    record.lastRequestId = req.id;
    await _removeStoredLicenses(record, req);
    final service = _licenseService;
    if (service != null) {
      final keySystem = req.keySystem.trim().isNotEmpty
          ? req.keySystem.trim()
          : record.keySystem.trim();
      final sid = req.sessionId.trim().isNotEmpty
          ? req.sessionId.trim()
          : record.sessionId.trim();
      try {
        await service.removeStoredLicense(
          keySystem: keySystem,
          sessionId: sid,
        );
      } catch (_) {}
    }
    await _closeNativeSession(record, reason: 'remove');
    record.state = 'closed';
    _releaseRecordKeys(record);
    _engine.emeLicense(req.id, '');
    _engine.emeKeystorechange(req.sessionId.isNotEmpty ? req.sessionId : '');
    _notify();
  }

  Future<void> _handleEmeClose(EmeHostRequest req) async {
    final record = _sessionFor(req);
    record.lastRequestId = req.id;
    await _closeNativeSession(record, reason: 'close');
    record.state = 'closed';
    _releaseRecordKeys(record);
    if (req.sessionId.isEmpty || req.sessionId == _latestEmeSessionId) {
      _latestEmeSessionId = record.sessionId;
    }
    _engine.emeLicense(req.id, '');
    _engine.emeKeystorechange(req.sessionId.isNotEmpty ? req.sessionId : '');
    _notify();
  }

  Future<void> _handleEmeLicenseRequest(EmeHostRequest req) async {
    final sid = req.sessionId.isNotEmpty
        ? req.sessionId
        : 'request-${req.id}';
    final record = _emeSessions.putIfAbsent(
      sid,
      () => _EmeSessionRecord(
        sessionId: req.sessionId,
        keySystem: req.keySystem,
        sessionType: req.sessionType.isEmpty ? 'temporary' : req.sessionType,
      ),
    );
    record.lastInitDataType = req.initDataType;
    record.lastInitDataHex = req.initDataHex;
    record.lastRequestId = req.id;
    record.state = 'license-request';
    record.error = null;
    if (req.sessionType.trim().isNotEmpty) record.sessionType = req.sessionType.trim();
    if (req.keySystem.trim().isNotEmpty) record.keySystem = req.keySystem.trim();
    _latestEmeSessionId = record.sessionId.isNotEmpty ? record.sessionId : sid;
    _licenseRequestCount++;
    _notify();

    EmeLicenseResponse? storedResponse;
    if (_licenseStore != null && _recordIsPersistent(record, req)) {
      try {
        storedResponse = await _loadStoredLicenseResponse(
          record,
          req,
          skipIfRenewalDue: _licenseService != null,
        );
      } catch (e, st) {
        _reportError(e, st);
      }
    }
    if (_disposed) return;

    EmeLicenseResponse? response;
    Object? failure;
    try {
      if (storedResponse != null) {
        response = storedResponse;
        if (response.nativeSessionUsed) {
          record.nativeSessionId = response.nativeSessionId;
          record.backend = EmeCdmBackend.native;
          record.fallbackUsed = false;
          record.fallbackReason = null;
        } else {
          record.fallbackUsed = response.fallbackReason != null;
          record.fallbackReason = response.fallbackReason;
          record.backend = _backendForResponse(
            record,
            response,
            nativeAttempted: true,
          );
        }
        if (response.keySetId != null) record.keySetIdHex = response.keySetId;
        if (response.persistentSessionId != null) {
          record.persistentSessionId = response.persistentSessionId;
        }
      } else {
      Iterable<MediaDrmKey> providerKeys = const <MediaDrmKey>[];
      final provider = _externalKeyProvider;
      if (provider is Function) {
        Object? rawKeys;
        try {
          rawKeys = Function.apply(provider, <Object?>[req]);
        } on NoSuchMethodError {
          rawKeys = Function.apply(provider, const <Object?>[]);
        }
        if (rawKeys is Iterable<MediaDrmKey>) {
          providerKeys = rawKeys;
        } else if (rawKeys is Iterable) {
          providerKeys = rawKeys.whereType<MediaDrmKey>();
        } else if (rawKeys is MediaDrmKey) {
          providerKeys = <MediaDrmKey>[rawKeys];
        }
      }
      final combinedExt = <MediaDrmKey>[
        ..._staticExternalKeys,
        ...providerKeys,
      ];
      final effectiveResponder = _resolveLicenseResponder();
      final adapter = cdmAdapter;
      if (adapter is NativePlatformCdmAdapter) {
        final keySystemOk = req.keySystem.trim().isEmpty ||
            adapter.supportsKeySystem(req.keySystem);
        final nativeActive = adapter.nativeSessionsAvailable && keySystemOk;
        if (nativeActive) {
          try {
            response = await adapter.acquireLicense(
              req,
              responder: effectiveResponder,
              externalKeys: combinedExt,
              keyMap: _keyMap.isEmpty ? null : _keyMap,
            );
            if (response != null) {
              if (response.nativeSessionUsed) {
                record.nativeSessionId = response.nativeSessionId;
                record.backend = EmeCdmBackend.native;
                record.fallbackUsed = false;
                record.fallbackReason = null;
              } else if (response.fallbackReason != null) {
                record.fallbackUsed = true;
                record.fallbackReason = response.fallbackReason;
                record.backend = _backendForResponse(
                  record,
                  response,
                  nativeAttempted: true,
                );
              } else if (response.error == null) {
                record.backend = _backendForResponse(
                  record,
                  response,
                  nativeAttempted: true,
                );
              }
              if (response.nativeSessionId != null &&
                  response.nativeSessionId!.isNotEmpty) {
                record.nativeSessionId = response.nativeSessionId;
              }
            }
          } catch (e) {
            if (_isNativeFallbackError(e)) {
              final reason = _describeNativeError(e);
              response = await resolveExternalLicense(
                req,
                responder: effectiveResponder,
                externalKeys: combinedExt,
                keyMap: _keyMap.isEmpty ? null : _keyMap,
              );
              record.fallbackUsed = true;
              record.fallbackReason = 'Native CDM fallback: $reason';
              record.backend = response == null
                  ? EmeCdmBackend.external
                  : _backendForResponse(
                      record,
                      response,
                      nativeAttempted: true,
                    );
            } else {
              rethrow;
            }
            // ignore: unused_catch_clause
          }
        } else {
          final reason = _nativeUnavailableReason(adapter, req.keySystem);
          response = await resolveExternalLicense(
            req,
            responder: effectiveResponder,
            externalKeys: combinedExt,
            keyMap: _keyMap.isEmpty ? null : _keyMap,
          );
          record.fallbackUsed = true;
          record.fallbackReason = reason;
          record.backend = response == null
              ? (adapter.capabilities.supportsExternalKeys
                  ? EmeCdmBackend.external
                  : EmeCdmBackend.clear)
              : _backendForResponse(
                  record,
                  response,
                  nativeAttempted: true,
                );
        }
      } else {
        response = await adapter.acquireLicense(
          req,
          responder: effectiveResponder,
          externalKeys: combinedExt,
          keyMap: _keyMap.isEmpty ? null : _keyMap,
        );
        if (response != null) {
          if (response.fallbackReason != null) {
            record.fallbackUsed = true;
            record.fallbackReason = response.fallbackReason;
          }
          if (response.nativeSessionId != null &&
              response.nativeSessionId!.isNotEmpty) {
            record.nativeSessionId = response.nativeSessionId;
          }
          record.backend = _backendForResponse(
            record,
            response,
            nativeAttempted: false,
          );
        }
      }
      if (response == null &&
          effectiveResponder == null &&
          combinedExt.isEmpty &&
          _keyMap.isEmpty) {
        failure =
            'No license responder or external keys configured for ${req.keySystem}';
      }
      }
    } catch (e, st) {
      failure = e;
      _reportError(e, st);
    }
    if (_disposed) return;

    if (response?.error != null || failure != null) {
      final message = response?.error ?? '$failure';
      record.state = 'error';
      record.error = message;
      if (response?.fallbackReason != null) {
        record.fallbackUsed = true;
        record.fallbackReason = response!.fallbackReason;
      }
      _lastError = message;
      _engine.emeError(req.id, message);
      onError?.call(StateError(message), StackTrace.current);
      _notify();
      return;
    }
    if (response == null) {
      final message =
          'No license response or external keys for ${req.keySystem}';
      record.state = 'error';
      record.error = message;
      _lastError = message;
      _engine.emeError(req.id, message);
      onError?.call(StateError(message), StackTrace.current);
      _notify();
      return;
    }

    final licenseHex = response.resolvedLicenseHex;
    record.lastLicenseHex = licenseHex ?? '';
    record.licenseCount++;
    if (record.backend.isEmpty) {
      record.backend = _backendForResponse(
        record,
        response,
        nativeAttempted: false,
      );
    }
    // Resolve/ack the queued JS request even when only external keys are
    // supplied (licenseHex == null -> empty response).
    _engine.emeLicense(req.id, licenseHex ?? '');

    // Host messages (license-renewal/release etc).
    for (final msg in response.messages) {
      _engine.emeMessage(record.sessionId, msg.type, msg.hex);
    }
    if (response.messageType != null &&
        response.messageType!.trim().isNotEmpty) {
      final bytes = response.messageBytes ??
          (licenseHex != null ? emeSafeHex(licenseHex) : Uint8List(0));
      _engine.emeMessage(
          record.sessionId, response.messageType!, emeBytesToHex(bytes));
    }

    if (response.keys.isNotEmpty) {
      final failures = await _applyKeys(
        response.keys,
        sessionId: record.sessionId,
        status: response.status,
        record: record,
        backend: record.backend,
      );
      if (failures.isNotEmpty) {
        final msg = failures.first;
        record.state = 'error';
        record.error = msg;
        _lastError = msg;
        _engine.emeError(req.id, msg);
        onError?.call(StateError(msg), StackTrace.current);
        _notify();
        return;
      }
    }
    if (response.keyStatuses.isNotEmpty) {
      await _applyKeyStatusMap(
        record,
        response.keyStatuses,
        backend: record.backend.isEmpty ? _defaultBackend() : record.backend,
      );
    }
    if (response.keys.isNotEmpty || response.keyStatuses.isNotEmpty) {
      final hasUsable = response.status.trim().toLowerCase() == 'usable' ||
          response.keyStatuses.values
              .any((s) => s.trim().toLowerCase() == 'usable') ||
          record.keyStatuses.values.any((s) => s.trim().toLowerCase() == 'usable');
      record.state = hasUsable ? 'usable' : 'license-acquired';
      _engine.emeKeystorechange(record.sessionId);
    } else {
      record.state = 'license-acquired';
    }
    if (_licenseStore != null && _recordIsPersistent(record, req)) {
      try {
        await _persistBridgeLicense(
          record: record,
          req: req,
          response: response,
        );
      } catch (e, st) {
        record.fallbackReason = 'License persistence failed: $e';
        _lastError = record.fallbackReason;
        _reportError(e, st);
      }
    }
    if (_disposed) return;
    _notify();
  }

  Future<void> _handleEmeUpdate(EmeHostRequest req) async {
    final sid = req.sessionId.isNotEmpty
        ? req.sessionId
        : 'request-${req.id}';
    final record = _emeSessions[sid] ??
        _emeSessions.putIfAbsent(
          sid,
          () => _EmeSessionRecord(
            sessionId: req.sessionId,
            keySystem: req.keySystem,
            sessionType: req.sessionType.isEmpty ? 'temporary' : req.sessionType,
          ),
        );
    record.lastRequestId = req.id;
    if (req.sessionType.trim().isNotEmpty) record.sessionType = req.sessionType.trim();
    if (req.keySystem.trim().isNotEmpty) record.keySystem = req.keySystem.trim();
    var appliedJsonKeys = false;
    final updateKeys = <MediaDrmKey>[];
    String? updateKeySetId;
    String? updateOpaqueHex;
    // Some pages pass a JSON license/key blob through session.update(); map
    // any keys it contains to native addKey before acking.
    if (req.dataHex.isNotEmpty) {
      final bytes = emeSafeHex(req.dataHex);
      String? text;
      if (bytes.isNotEmpty && (bytes.first == 0x7b || bytes.first == 0x5b)) {
        try {
          text = utf8.decode(bytes);
        } catch (_) {}
      }
      if (text != null) {
        try {
          final decoded = jsonDecode(text);
          final resp = normalizeEmeLicenseResponse(decoded, req);
          if (resp?.error != null) {
            record.state = 'error';
            record.error = resp!.error;
            _lastError = resp.error;
            _engine.emeError(req.id, resp.error!);
            _notify();
            return;
          }
          if (resp != null && resp.keys.isNotEmpty) {
            final effectiveBackend = record.backend.isEmpty
                ? EmeCdmBackend.external
                : record.backend;
            final failures = await _applyKeys(
              resp.keys,
              sessionId: record.sessionId,
              status: resp.status,
              record: record,
              backend: effectiveBackend,
            );
            if (failures.isNotEmpty) {
              record.state = 'error';
              record.error = failures.first;
              _lastError = failures.first;
              _engine.emeError(req.id, failures.first);
              _notify();
              return;
            }
            if (record.backend.isEmpty) record.backend = effectiveBackend;
            appliedJsonKeys = true;
            updateKeys.addAll(resp.keys);
            if (resp.keySetId != null) updateKeySetId = resp.keySetId;
            record.state = 'usable';
            _engine.emeKeystorechange(record.sessionId);
          }
        } catch (_) {}
      }
    }

    // Forward update() payloads to an active native CDM session.
    final adapter = cdmAdapter;
    final nativeSid = record.nativeSessionId;
    if (adapter is NativePlatformCdmAdapter &&
        adapter.nativeSessionsAvailable &&
        nativeSid != null &&
        nativeSid.isNotEmpty &&
        req.dataHex.isNotEmpty) {
      try {
        final result = await adapter.updateLicense(
          sessionId: nativeSid,
          responseHex: req.dataHex,
        );
        final statuses = <String, String>{...result.keyStatuses};
        if (statuses.isEmpty) {
          try {
            final snapshot = await adapter.getKeyStatus(nativeSid);
            statuses.addAll(snapshot.statuses);
          } catch (_) {}
        }
        if (_disposed) return;
        if (statuses.isNotEmpty) {
          await _applyKeyStatusMap(
            record,
            statuses,
            backend: EmeCdmBackend.native,
          );
        }
        record.backend = EmeCdmBackend.native;
        record.fallbackUsed = false;
        record.fallbackReason = null;
        if (result.keySetIdHex != null) {
          record.keySetIdHex = result.keySetIdHex;
          updateKeySetId = result.keySetIdHex;
        }
        updateOpaqueHex = req.dataHex;
        final hasUsable = statuses.values
                .any((s) => s.trim().toLowerCase() == 'usable') ||
            appliedJsonKeys ||
            record.state == 'usable';
        record.state = hasUsable ? 'usable' : 'license-acquired';
        _engine.emeKeystorechange(record.sessionId);
      } catch (e, st) {
        if (_disposed) return;
        if (_isNativeFallbackError(e)) {
          record.fallbackUsed = true;
          record.fallbackReason =
              'Native CDM update failed: ${_describeNativeError(e)}';
          if (!appliedJsonKeys) {
            final message = record.fallbackReason!;
            record.state = 'error';
            record.error = message;
            _lastError = message;
            _engine.emeError(req.id, message);
            onError?.call(StateError(message), st);
            _notify();
            return;
          }
          record.backend = EmeCdmBackend.external;
        } else {
          final message = 'Native CDM update failed: $e';
          record.state = 'error';
          record.error = message;
          _lastError = message;
          _engine.emeError(req.id, message);
          onError?.call(StateError(message), st);
          _notify();
          return;
        }
      }
    }

    if (_licenseStore != null &&
        _recordIsPersistent(record, req) &&
        (appliedJsonKeys ||
            updateKeys.isNotEmpty ||
            updateKeySetId != null ||
            updateOpaqueHex != null)) {
      await _persistBridgeUpdate(
        record: record,
        req: req,
        keys: updateKeys,
        keySetId: updateKeySetId,
        licenseHex: updateOpaqueHex,
      );
    }
    _engine.emeLicense(req.id, req.dataHex);
    if (record.state == 'license-request') record.state = 'license-acquired';
    _notify();
  }

  Future<List<String>> _applyKeys(
    Iterable<MediaDrmKey> keys, {
    required String sessionId,
    required String status,
    _EmeSessionRecord? record,
    String backend = EmeCdmBackend.external,
  }) async {
    final failures = <String>[];
    for (final key in keys) {
      _knownKeys[key.kidHex] = key;
      var failed = false;
      String? firstError;
      for (final rec in _mediaSources.values) {
        if (rec.closed) continue;
        try {
          await rec.controller.addKey(key.kidHex, key.keyHex);
        } catch (e) {
          failed = true;
          firstError ??= '$e';
        }
      }
      final effectiveStatus = failed ? 'internal-error' : status;
      final entry = EmeKeyStatusEntry(
        sessionId: sessionId,
        keyIdHex: key.kidHex,
        status: effectiveStatus,
        backend: backend,
      );
      _keyStatusEntries.add(entry);
      if (record != null) {
        if (!record.keyIds.contains(key.kidHex)) record.keyIds.add(key.kidHex);
        record.keyStatuses[key.kidHex] = effectiveStatus;
        if (sessionId.isNotEmpty) {
          _latestEmeSessionId = record.sessionId.isNotEmpty
              ? record.sessionId
              : _latestEmeSessionId;
        }
      }
      if (sessionId.isNotEmpty) {
        _engine.emeKeyStatus(sessionId, key.kidHex, effectiveStatus);
      }
      onKeyStatus?.call(entry);
      if (failed) {
        failures.add(firstError ?? 'failed to add key ${key.kidHex}');
      }
    }
    return failures;
  }

  // ---- manual host event helpers ----------------------------------------

  int emitMseEvent(int mediaSourceId, int sourceBufferId, String kind,
      {String detail = ''}) {
    return _emitMseEvent(mediaSourceId, sourceBufferId, kind, detail);
  }

  int emitEmeEncrypted(
    int domId,
    Object initData, {
    String initDataType = 'cenc',
  }) {
    final hex = initData is String ? emeNormalizeHex(initData) : emeNormalizeHex(initData);
    return _engine.emeEncrypted(domId, initDataType, hex);
  }

  int emitEmeKeyStatus(
    String sessionId,
    String keyIdHex,
    String status, {
    String backend = '',
  }) {
    final normalizedKid = emeNormalizeHex(keyIdHex);
    final record = _emeSessions[sessionId];
    final effectiveBackend = backend.isNotEmpty
        ? backend
        : (record != null && record.backend.isNotEmpty
            ? record.backend
            : _defaultBackend());
    final entry = EmeKeyStatusEntry(
      sessionId: sessionId,
      keyIdHex: normalizedKid,
      status: status,
      backend: effectiveBackend,
    );
    _keyStatusEntries.add(entry);
    if (record != null) {
      if (!record.keyIds.contains(entry.keyIdHex)) {
        record.keyIds.add(entry.keyIdHex);
      }
      record.keyStatuses[entry.keyIdHex] = status;
    }
    onKeyStatus?.call(entry);
    final rc = _engine.emeKeyStatus(sessionId, entry.keyIdHex, status);
    _notify();
    return rc;
  }

  int emitEmeMessage(String sessionId, String messageType, Object message) {
    return _engine.emeMessage(
        sessionId, messageType, emeNormalizeHex(message));
  }

  int emitEmeKeystorechange([String sessionId = '']) {
    final rc = _engine.emeKeystorechange(sessionId);
    _notify();
    return rc;
  }

  // ---- close / dispose ---------------------------------------------------

  Future<void> closeMediaSource(int mediaSourceId, {bool notifyJs = true}) async {
    final rec = _mediaSources.remove(mediaSourceId);
    if (rec == null) return;
    if (rec.closed) return;
    rec.closed = true;
    try {
      await rec.controller.close();
    } catch (_) {}
    rec.controller.dispose();
    if (notifyJs && !_disposed) {
      _emitMseEvent(mediaSourceId, 0, 'sourceclose', '');
    }
    _notify();
  }

  Future<void> closeAll({bool notifyJs = true}) async {
    final ids = _mediaSources.keys.toList(growable: false);
    for (final id in ids) {
      await closeMediaSource(id, notifyJs: notifyJs);
    }
    _notify();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    _started = false;
    final sub = _nativeCdmSubscription;
    _nativeCdmSubscription = null;
    if (sub != null) {
      try {
        unawaited(sub.cancel());
      } catch (_) {}
    }
    final adapter = cdmAdapter;
    final nativeSessions = <String>{};
    for (final rec in _emeSessions.values) {
      final nsid = rec.nativeSessionId;
      if (nsid != null && nsid.isNotEmpty) nativeSessions.add(nsid);
    }
    if (adapter is NativePlatformCdmAdapter && adapter.nativeSessionsAvailable) {
      for (final sid in nativeSessions) {
        try {
          unawaited(adapter.closeSession(sid).catchError((_) {}));
        } catch (_) {}
      }
    }
    final transport = _licenseTransport;
    if (transport != null) {
      try {
        unawaited(transport.close().catchError((_) {}));
      } catch (_) {}
    }
    final records = _mediaSources.values.toList(growable: false);
    _mediaSources.clear();
    for (final rec in records) {
      if (rec.closed) continue;
      rec.closed = true;
      try {
        unawaited(Future<dynamic>.sync(() => rec.controller.close())
            .then((_) {}, onError: (_) {}));
      } catch (_) {}
      rec.controller.dispose();
    }
    _emeSessions.clear();
    super.dispose();
  }
}
