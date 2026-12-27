// Live DRM license refresh + key rotation support.
//
// The refresher is independent of FFmpeg/Flutter UI: callers supply the
// license-exchange callback (normally a Rust DrmSession challenge + HTTP POST
// + parseLicense). It merges refreshed CONTENT keys by KID so periods or HLS
// segments encrypted with a rotated key decrypt with the new key while older
// segments still resolve their original key.

import 'dart:async';
import 'dart:typed_data';

import '../engine/engine.dart' show DrmKey;

/// One license refresh attempt (successful or failed).
class DrmLicenseRefreshEvent {
  final int count;
  final int attempt;
  final DateTime time;
  final bool success;
  final String reason;
  final List<DrmKey> keys;
  final List<DrmKey> addedKeys;
  final String? error;
  final int? licenseDurationSeconds;
  final Duration interval;
  final bool live;

  const DrmLicenseRefreshEvent({
    required this.count,
    required this.attempt,
    required this.time,
    required this.success,
    required this.reason,
    required this.keys,
    required this.addedKeys,
    this.error,
    this.licenseDurationSeconds,
    required this.interval,
    required this.live,
  });

  @override
  String toString() => success
      ? 'License refresh #$count ($reason): ${keys.length} key(s), '
          '${addedKeys.length} new, interval=${interval.inMilliseconds}ms'
      : 'License refresh #$attempt failed ($reason): $error';
}

/// Policy metadata best-effort parsed from a Widevine LICENSE response.
class WidevineLicensePolicy {
  final int? licenseDurationSeconds;
  final int? renewalDelaySeconds;
  final int? rentalDurationSeconds;
  final int? playbackDurationSeconds;

  const WidevineLicensePolicy({
    this.licenseDurationSeconds,
    this.renewalDelaySeconds,
    this.rentalDurationSeconds,
    this.playbackDurationSeconds,
  });

  Duration? get suggestedRefreshInterval {
    if (renewalDelaySeconds != null && renewalDelaySeconds! > 0) {
      return Duration(seconds: renewalDelaySeconds!);
    }
    if (licenseDurationSeconds != null && licenseDurationSeconds! > 0) {
      final d = licenseDurationSeconds!;
      // Renew a little before expiry for short licenses, but never wait longer
      // than the duration itself.
      final sec = d > 4 ? d - 1 : (d == 1 ? 1 : d - 1);
      return Duration(seconds: sec < 1 ? 1 : sec);
    }
    return null;
  }
}

/// Minimal protobuf wire parser for license policy metadata.
class _PbReader {
  final Uint8List data;
  int pos = 0;
  _PbReader(this.data);

  bool get atEnd => pos >= data.length;

  int _readVarint() {
    var result = 0;
    var shift = 0;
    while (pos < data.length) {
      final b = data[pos++];
      result |= (b & 0x7f) << shift;
      if ((b & 0x80) == 0) break;
      shift += 7;
      if (shift > 63) break;
    }
    return result;
  }

  ({int field, int wire, int? varint, Uint8List? bytes})? next() {
    if (atEnd) return null;
    final key = _readVarint();
    final field = key >> 3;
    final wire = key & 7;
    switch (wire) {
      case 0:
        return (field: field, wire: wire, varint: _readVarint(), bytes: null);
      case 1:
        if (pos + 8 > data.length) {
          pos = data.length;
          return null;
        }
        final b = data.sublist(pos, pos + 8);
        pos += 8;
        return (field: field, wire: wire, varint: null, bytes: Uint8List.fromList(b));
      case 2:
        final len = _readVarint();
        if (len < 0 || pos + len > data.length) {
          pos = data.length;
          return null;
        }
        final b = data.sublist(pos, pos + len);
        pos += len;
        return (field: field, wire: wire, varint: null, bytes: Uint8List.fromList(b));
      case 5:
        if (pos + 4 > data.length) {
          pos = data.length;
          return null;
        }
        final b = data.sublist(pos, pos + 4);
        pos += 4;
        return (field: field, wire: wire, varint: null, bytes: Uint8List.fromList(b));
      default:
        pos = data.length;
        return null;
    }
  }
}

/// Best-effort extract of Widevine `License.policy` durations from a
/// SignedMessage LICENSE response. Returns null if the response is not a
/// protobuf LICENSE or has no policy.
WidevineLicensePolicy? parseWidevineLicensePolicy(Uint8List response) {
  if (response.isEmpty) return null;
  try {
    Uint8List? licenseBytes;
    var r = _PbReader(response);
    while (true) {
      final f = r.next();
      if (f == null) break;
      if (f.field == 2 && f.bytes != null) {
        licenseBytes = f.bytes;
        break;
      }
    }
    if (licenseBytes == null) return null;
    Uint8List? policyBytes;
    r = _PbReader(licenseBytes);
    while (true) {
      final f = r.next();
      if (f == null) break;
      if (f.field == 2 && f.bytes != null) {
        policyBytes = f.bytes;
        break;
      }
    }
    if (policyBytes == null) return null;
    int? rental;
    int? playback;
    int? license;
    int? renewal;
    r = _PbReader(policyBytes);
    while (true) {
      final f = r.next();
      if (f == null) break;
      if (f.wire != 0 || f.varint == null) continue;
      switch (f.field) {
        case 4:
          rental = f.varint;
          break;
        case 5:
          playback = f.varint;
          break;
        case 6:
          license = f.varint;
          break;
        case 7:
          renewal = f.varint;
          break;
      }
    }
    if (rental == null && playback == null && license == null && renewal == null) {
      return null;
    }
    return WidevineLicensePolicy(
      licenseDurationSeconds: license,
      renewalDelaySeconds: renewal,
      rentalDurationSeconds: rental,
      playbackDurationSeconds: playback,
    );
  } catch (_) {
    return null;
  }
}

String normalizeKidHex(String kid) {
  var t = kid.trim().replaceFirst(RegExp(r'^0[xX]'), '').replaceAll('-', '').toLowerCase();
  if (t.isNotEmpty && t.length < 32) t = t.padLeft(32, '0');
  return t;
}

bool _sameKey(DrmKey a, DrmKey b) => normalizeKidHex(a.kid) == normalizeKidHex(b.kid) &&
    a.key.toLowerCase() == b.key.toLowerCase();

/// Periodic/on-demand license refresher with key merging + rotation support.
class DrmLicenseRefresher {
  final Future<List<DrmKey>> Function() exchange;

  /// Callback for every refresh attempt (success or failure).
  final void Function(DrmLicenseRefreshEvent event)? onEvent;

  /// Log sink (also receives success/failure lines).
  final void Function(String line)? onLog;

  /// Explicitly configured interval (the default is 60s).
  final Duration configuredInterval;

  /// Whether to shorten the interval using Widevine license policy metadata.
  final bool autoIntervalFromLicense;

  /// If true, a failed refresh rethrows from [refresh]; otherwise it is
  /// reported via event/log and the existing keys are kept.
  bool throwOnError;

  final bool live;

  List<DrmKey> _keys;
  List<DrmLicenseRefreshEvent> _history = <DrmLicenseRefreshEvent>[];
  int _attempts = 0;
  int _successes = 0;
  int _failures = 0;
  int? _licenseDurationSeconds;
  Duration _interval;
  DateTime? _lastAttempt;
  DateTime? _lastSuccess;
  String? _lastError;
  Timer? _timer;
  Future<bool>? _inFlight;
  bool _disposed = false;

  DrmLicenseRefresher({
    required this.exchange,
    required List<DrmKey> initialKeys,
    Duration interval = const Duration(seconds: 60),
    this.live = false,
    this.autoIntervalFromLicense = true,
    this.onEvent,
    this.onLog,
    this.throwOnError = false,
    int? licenseDurationSeconds,
  })  : configuredInterval = interval,
        _interval = interval,
        _keys = List<DrmKey>.from(initialKeys),
        _licenseDurationSeconds = licenseDurationSeconds;

  List<DrmKey> get keys => List<DrmKey>.unmodifiable(_keys);
  List<DrmKey> get contentKeys =>
      List<DrmKey>.unmodifiable(_keys.where((k) => k.type == 'CONTENT' || k.type.isEmpty));
  List<DrmLicenseRefreshEvent> get history => List<DrmLicenseRefreshEvent>.unmodifiable(_history);
  int get refreshCount => _successes;
  int get refreshAttempts => _attempts;
  int get refreshFailures => _failures;
  int? get licenseDurationSeconds => _licenseDurationSeconds;
  Duration get interval => _interval;
  DateTime? get lastRefresh => _lastSuccess;
  DateTime? get lastAttempt => _lastAttempt;
  String? get lastError => _lastError;
  bool get disposed => _disposed;

  /// Update the effective refresh interval from Widevine license policy.
  void updateFromPolicy(WidevineLicensePolicy? policy) {
    if (policy == null) return;
    _licenseDurationSeconds = policy.licenseDurationSeconds ?? _licenseDurationSeconds;
    if (!autoIntervalFromLicense) return;
    final suggested = policy.suggestedRefreshInterval;
    if (suggested == null) return;
    final effective =
        suggested < configuredInterval ? suggested : configuredInterval;
    if (effective > Duration.zero && effective != _interval) {
      _interval = effective;
      if (_timer != null) {
        _timer!.cancel();
        _timer = null;
        _startTimer();
      }
    }
  }

  void _emit(DrmLicenseRefreshEvent ev) {
    _history.add(ev);
    if (_history.length > 64) _history.removeAt(0);
    onLog?.call(ev.toString());
    onEvent?.call(ev);
  }

  /// Run one license exchange. Successful refreshes merge new keys by KID;
  /// existing keys are retained for segments already in flight / older periods.
  Future<bool> refresh({String reason = 'interval'}) async {
    if (_disposed) return false;
    while (_inFlight != null) {
      try {
        await _inFlight;
      } catch (_) {}
    }
    final completer = Completer<bool>();
    final future = completer.future;
    _inFlight = future;
    try {
      _attempts++;
      final attempt = _attempts;
      _lastAttempt = DateTime.now();
      try {
        final incoming = await exchange();
        final content = incoming
            .where((k) => k.type.toUpperCase() == 'CONTENT' || k.type.toUpperCase().isEmpty)
            .toList();
        if (content.isEmpty) {
          throw StateError('license refresh returned no CONTENT keys');
        }
        final merged = List<DrmKey>.from(_keys);
        final added = <DrmKey>[];
        for (final k in incoming) {
          final idx = merged.indexWhere(
              (e) => normalizeKidHex(e.kid) == normalizeKidHex(k.kid) && e.kid.isNotEmpty);
          final incomingType = k.type.toUpperCase();
          // Replace same-KID key if it changed (key rotation with reused KID);
          // do not drop unrelated non-content entries.
          if (idx >= 0 && merged[idx].key.toLowerCase() != k.key.toLowerCase()) {
            merged[idx] = k;
            if (!added.any((a) => _sameKey(a, k))) added.add(k);
          } else if (idx < 0) {
            if (k.kid.isEmpty) {
              final exists = merged.any((e) => e.kid.isEmpty && e.key == k.key);
              if (!exists) {
                merged.add(k);
                added.add(k);
              }
            } else {
              merged.add(k);
              added.add(k);
            }
          } else if (incomingType == 'CONTENT' && merged[idx].type != 'CONTENT') {
            merged[idx] = k;
          }
        }
        _keys = merged;
        _successes++;
        _lastSuccess = DateTime.now();
        _lastError = null;
        final ev = DrmLicenseRefreshEvent(
          count: _successes,
          attempt: attempt,
          time: _lastSuccess!,
          success: true,
          reason: reason,
          keys: List<DrmKey>.unmodifiable(_keys),
          addedKeys: List<DrmKey>.unmodifiable(added),
          licenseDurationSeconds: _licenseDurationSeconds,
          interval: _interval,
          live: live,
        );
        _emit(ev);
        completer.complete(true);
        return true;
      } catch (e) {
        _failures++;
        _lastError = '$e';
        final ev = DrmLicenseRefreshEvent(
          count: _successes,
          attempt: attempt,
          time: DateTime.now(),
          success: false,
          reason: reason,
          keys: List<DrmKey>.unmodifiable(_keys),
          addedKeys: const <DrmKey>[],
          error: '$e',
          licenseDurationSeconds: _licenseDurationSeconds,
          interval: _interval,
          live: live,
        );
        _emit(ev);
        if (throwOnError) {
          // Complete the in-flight signal normally so concurrent waiters do not
          // receive an unhandled error; the caller still gets the exception.
          completer.complete(false);
          throw e;
        }
        completer.complete(false);
        return false;
      }
    } finally {
      _inFlight = null;
    }
  }

  bool get isDue {
    if (_interval <= Duration.zero) return false;
    final last = _lastAttempt;
    if (last == null) return true;
    return DateTime.now().difference(last) >= _interval;
  }

  /// Refresh when at least [interval] has elapsed since the last attempt.
  /// Returns true only when a refresh was attempted and succeeded.
  Future<bool> refreshIfDue({String reason = 'interval'}) async {
    if (_disposed || !isDue) return false;
    return refresh(reason: reason);
  }

  /// Request a refresh because the manifest/segment key id or PSSH changed.
  Future<bool> refreshForKeyRotation({String reason = 'key-rotation'}) =>
      refresh(reason: reason);

  void _startTimer() {
    if (_disposed || _interval <= Duration.zero) return;
    _timer ??= Timer.periodic(_interval, (_) {
      if (_disposed || _timer == null) return;
      // Skip ticks while a previous refresh is still in flight instead of
      // queueing refreshes that could fire after stop()/dispose().
      if (_inFlight != null) return;
      // Fire and forget: refresh serializes concurrent calls and reports errors
      // through onEvent/onLog.
      refresh(reason: 'interval').catchError((_) => false);
    });
  }

  /// Start periodic refreshes. Safe to call multiple times.
  void startPeriodic() {
    if (_disposed) return;
    _startTimer();
  }

  /// Stop periodic refreshes without discarding accumulated keys/status.
  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// Cancel timers and reject further refreshes.
  void dispose() {
    _disposed = true;
    stop();
  }
}

// ---------------------------------------------------------------------------
// Live manifest detection + PSSH/KID helpers
// ---------------------------------------------------------------------------

bool isLiveDashManifest(String mpd) {
  final m = RegExp(r'<(?:[A-Za-z0-9_]+:)?MPD\b([^>]*)>', caseSensitive: false).firstMatch(mpd);
  if (m == null) return false;
  final attrs = <String, String>{};
  for (final am in RegExp(r'([A-Za-z0-9_:.-]+)\s*=\s*"([^"]*)"').allMatches(m.group(1)!)) {
    attrs[am.group(1)!] = am.group(2)!;
  }
  if ((attrs['type'] ?? '').toLowerCase() == 'dynamic') return true;
  if ((attrs['availabilityStartTime'] ?? '').isNotEmpty) return true;
  if ((attrs['timeShiftBufferDepth'] ?? '').isNotEmpty) return true;
  if ((attrs['minimumUpdatePeriod'] ?? '').isNotEmpty) return true;
  return false;
}

List<String> extractDefaultKidsFromMpd(String mpd) {
  final out = <String>[];
  final re = RegExp(r'''default_KID\s*=\s*["']([0-9a-fA-F-]+)["']''', caseSensitive: false);
  for (final m in re.allMatches(mpd)) {
    final kid = normalizeKidHex(m.group(1)!);
    if (kid.isNotEmpty && !out.contains(kid)) out.add(kid);
  }
  return out;
}

/// Recursive `pssh` box scan over an in-memory fMP4/MP4 buffer. Prefers a
/// Widevine system-id PSSH when multiple systems are present.
Uint8List? extractPsshFromBytes(Uint8List data) {
  const widevine = [0xed, 0xef, 0x8b, 0xa9, 0x79, 0xd6, 0x4a, 0xce, 0xa3, 0xc8, 0x27, 0xdc, 0xd5, 0x1d, 0x21, 0xed];
  Uint8List? firstAny;
  bool isWidevine(Uint8List box) {
    if (box.length < 28) return false;
    for (var i = 0; i < 16; i++) {
      if (box[12 + i] != widevine[i]) return false;
    }
    return true;
  }

  void scan(int start, int end, int depth) {
    if (depth > 12 || firstAny != null && isWidevine(firstAny!)) return;
    final bd = ByteData.sublistView(data);
    var off = start;
    while (off + 8 <= end) {
      var size = bd.getUint32(off);
      final type = String.fromCharCodes(data.sublist(off + 4, off + 8));
      var header = 8;
      if (size == 1) {
        if (off + 16 > end) break;
        size = bd.getUint64(off + 8);
        header = 16;
      } else if (size == 0) {
        size = end - off;
      }
      if (size < header || off + size > end) break;
      if (type == 'pssh') {
        final box = Uint8List.fromList(data.sublist(off, off + size));
        if (isWidevine(box)) {
          firstAny = box;
          return;
        }
        firstAny ??= box;
      } else if (const {
        'moov',
        'trak',
        'mdia',
        'minf',
        'stbl',
        'moof',
        'traf',
        'mvex',
        'sinf'
      }.contains(type)) {
        scan(off + header, off + size, depth + 1);
        if (firstAny != null && isWidevine(firstAny!)) return;
      }
      off += size;
    }
  }

  scan(0, data.length, 0);
  return firstAny;
}

String? extractPsshBase64FromBytes(Uint8List data) {
  final p = extractPsshFromBytes(data);
  if (p == null) return null;
  const b64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  final sb = StringBuffer();
  for (var i = 0; i < p.length; i += 3) {
    final b0 = p[i];
    final b1 = i + 1 < p.length ? p[i + 1] : 0;
    final b2 = i + 2 < p.length ? p[i + 2] : 0;
    final triple = (b0 << 16) | (b1 << 8) | b2;
    sb.write(b64[(triple >> 18) & 0x3f]);
    sb.write(b64[(triple >> 12) & 0x3f]);
    sb.write(i + 1 < p.length ? b64[(triple >> 6) & 0x3f] : '=');
    sb.write(i + 2 < p.length ? b64[triple & 0x3f] : '=');
  }
  return sb.toString();
}
