// Disk-persisted TLS certificate observation metadata.
//
// The store records, per host, the SHA-256 fingerprint of the observed leaf
// certificate (DER bytes, available from `X509Certificate.der` and
// `HttpClientResponse.certificate`), first/last seen timestamps, certificate
// rotation history, allow-bad-certificate decisions, and the last TLS error.
//
// It is intentionally a metadata/observation store: PageLoader records every
// certificate it sees (including bad-certificate callbacks) and can optionally
// block on an unexpected fingerprint change via `tlsBlockOnCertChange`.
// Pinning is per host (not host:port) and is stored as JSON under the browser
// cache directory (`tls_state.json`), respecting `BROWSER_CACHE_DIR` /
// `httpCacheDirOverride` through a directory provider.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Result of comparing an observed certificate against persisted state.
enum TlsCertStatus {
  /// The host was previously observed with the same certificate fingerprint.
  same,

  /// The host was previously observed with a different certificate.
  changed,

  /// No previous certificate fingerprint is recorded for the host (`new`).
  newCert;

  String get label => this == newCert ? 'new' : name;
  bool get isSame => this == same;
  bool get isChanged => this == changed;
  bool get isNew => this == newCert;

  @override
  String toString() => label;
}

/// Persisted TLS metadata for a single host.
class TlsCertRecord {
  final String host;
  final String? fingerprint;
  final String? previousFingerprint;
  final DateTime firstSeen;
  final DateTime lastSeen;
  final DateTime? changedAt;
  final int? port;
  final bool allowBadCert;
  final String? lastError;
  final DateTime? lastErrorAt;

  const TlsCertRecord({
    required this.host,
    required this.fingerprint,
    this.previousFingerprint,
    required this.firstSeen,
    required this.lastSeen,
    this.changedAt,
    this.port,
    this.allowBadCert = false,
    this.lastError,
    this.lastErrorAt,
  });

  bool get hasFingerprint => fingerprint != null && fingerprint!.isNotEmpty;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'host': host,
        'fingerprint': fingerprint,
        'previousFingerprint': previousFingerprint,
        'firstSeen': firstSeen.millisecondsSinceEpoch,
        'lastSeen': lastSeen.millisecondsSinceEpoch,
        'changedAt': changedAt?.millisecondsSinceEpoch,
        'port': port,
        'allowBadCert': allowBadCert,
        'lastError': lastError,
        'lastErrorAt': lastErrorAt?.millisecondsSinceEpoch,
      };

  static TlsCertRecord? fromJson(String fallbackHost, dynamic raw) {
    if (raw is! Map) return null;
    final host = raw['host'] is String && (raw['host'] as String).isNotEmpty
        ? raw['host'] as String
        : fallbackHost;
    final firstSeenRaw = raw['firstSeen'];
    final lastSeenRaw = raw['lastSeen'];
    if (firstSeenRaw is! num || lastSeenRaw is! num) return null;
    DateTime? parseTime(dynamic value) {
      if (value is num) {
        return DateTime.fromMillisecondsSinceEpoch(value.toInt());
      }
      return null;
    }

    final fingerprint = raw['fingerprint'];
    final previousFingerprint = raw['previousFingerprint'];
    final portRaw = raw['port'];
    final lastError = raw['lastError'];
    return TlsCertRecord(
      host: host.toLowerCase(),
      fingerprint: fingerprint is String && fingerprint.isNotEmpty
          ? fingerprint.toLowerCase()
          : null,
      previousFingerprint: previousFingerprint is String &&
              previousFingerprint.isNotEmpty
          ? previousFingerprint.toLowerCase()
          : null,
      firstSeen: DateTime.fromMillisecondsSinceEpoch(firstSeenRaw.toInt()),
      lastSeen: DateTime.fromMillisecondsSinceEpoch(lastSeenRaw.toInt()),
      changedAt: parseTime(raw['changedAt']),
      port: portRaw is num ? portRaw.toInt() : null,
      allowBadCert: raw['allowBadCert'] == true,
      lastError: lastError is String ? lastError : null,
      lastErrorAt: parseTime(raw['lastErrorAt']),
    );
  }

  @override
  String toString() =>
      'TlsCertRecord($host, fp=${fingerprint ?? '-'}, firstSeen=$firstSeen, '
      'lastSeen=$lastSeen, lastError=${lastError ?? '-'})';
}

String _sha256HexFromBytes(List<int> input) =>
    sha256Hex(Uint8List.fromList(input));

String defaultNetStateDirectory() {
  final envDir = Platform.environment['BROWSER_CACHE_DIR'];
  if (envDir != null && envDir.isNotEmpty) return envDir;
  return '${Directory.current.path}/.rust_browser_cache';
}

/// Computes the lowercase hex SHA-256 digest of [bytes].
String sha256Hex(List<int> bytes) {
  final input = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
  const k = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];
  var h0 = 0x6a09e667;
  var h1 = 0xbb67ae85;
  var h2 = 0x3c6ef372;
  var h3 = 0xa54ff53a;
  var h4 = 0x510e527f;
  var h5 = 0x9b05688c;
  var h6 = 0x1f83d9ab;
  var h7 = 0x5be0cd19;

  final bitLength = input.length * 8;
  final paddedLength = ((input.length + 9 + 63) ~/ 64) * 64;
  final padded = Uint8List(paddedLength);
  padded.setRange(0, input.length, input);
  padded[input.length] = 0x80;
  final lengthHigh = (bitLength ~/ 0x100000000) & 0xFFFFFFFF;
  final lengthLow = bitLength & 0xFFFFFFFF;
  padded[paddedLength - 8] = (lengthHigh >> 24) & 0xFF;
  padded[paddedLength - 7] = (lengthHigh >> 16) & 0xFF;
  padded[paddedLength - 6] = (lengthHigh >> 8) & 0xFF;
  padded[paddedLength - 5] = lengthHigh & 0xFF;
  padded[paddedLength - 4] = (lengthLow >> 24) & 0xFF;
  padded[paddedLength - 3] = (lengthLow >> 16) & 0xFF;
  padded[paddedLength - 2] = (lengthLow >> 8) & 0xFF;
  padded[paddedLength - 1] = lengthLow & 0xFF;

  int rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xFFFFFFFF;

  final w = List<int>.filled(64, 0);
  for (var offset = 0; offset < paddedLength; offset += 64) {
    for (var i = 0; i < 16; i++) {
      final j = offset + i * 4;
      w[i] = (padded[j] << 24) |
          (padded[j + 1] << 16) |
          (padded[j + 2] << 8) |
          padded[j + 3];
    }
    for (var i = 16; i < 64; i++) {
      final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
      final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xFFFFFFFF;
    }
    var a = h0, b = h1, c = h2, d = h3;
    var e = h4, f = h5, g = h6, h = h7;
    for (var i = 0; i < 64; i++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xFFFFFFFF) & g);
      final temp1 = (h + s1 + ch + k[i] + w[i]) & 0xFFFFFFFF;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xFFFFFFFF;
      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xFFFFFFFF;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xFFFFFFFF;
    }
    h0 = (h0 + a) & 0xFFFFFFFF;
    h1 = (h1 + b) & 0xFFFFFFFF;
    h2 = (h2 + c) & 0xFFFFFFFF;
    h3 = (h3 + d) & 0xFFFFFFFF;
    h4 = (h4 + e) & 0xFFFFFFFF;
    h5 = (h5 + f) & 0xFFFFFFFF;
    h6 = (h6 + g) & 0xFFFFFFFF;
    h7 = (h7 + h) & 0xFFFFFFFF;
  }
  final digest = <int>[h0, h1, h2, h3, h4, h5, h6, h7];
  final out = StringBuffer();
  for (final word in digest) {
    out.write(word.toRadixString(16).padLeft(8, '0'));
  }
  return out.toString();
}

/// Normalizes a host for TLS state keys.
String normalizeTlsStateHost(String host) {
  var value = host.trim().toLowerCase();
  if (value.startsWith('[') && value.endsWith(']')) {
    value = value.substring(1, value.length - 1);
  }
  if (value.endsWith('.')) value = value.substring(0, value.length - 1);
  return value;
}

/// Extracts a lowercase hex SHA-256 fingerprint from an X509Certificate,
/// raw DER bytes, or an existing fingerprint string.
String tlsFingerprintOf(Object certOrBytes) {
  if (certOrBytes is X509Certificate) {
    return sha256Hex(certOrBytes.der);
  }
  if (certOrBytes is Uint8List) {
    return sha256Hex(certOrBytes);
  }
  if (certOrBytes is List<int>) {
    return sha256Hex(certOrBytes);
  }
  if (certOrBytes is String) {
    final trimmed = certOrBytes.trim();
    if (RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(trimmed)) {
      return trimmed.toLowerCase();
    }
    return _sha256HexFromBytes(utf8.encode(certOrBytes));
  }
  throw ArgumentError.value(
      certOrBytes, 'cert', 'Unsupported certificate/fingerprint input');
}

/// Disk-persisted store for observed TLS certificate metadata.
class TlsStateStore {
  String? directoryOverride;
  final String Function()? directoryProvider;
  final Map<String, TlsCertRecord> _hosts = <String, TlsCertRecord>{};
  String? _loadedPath;

  TlsStateStore({
    String? cacheDir,
    String? directoryOverride,
    this.directoryProvider,
  }) : directoryOverride = cacheDir ?? directoryOverride;

  String get directoryPath {
    final override = directoryOverride;
    if (override != null && override.isNotEmpty) return override;
    final provider = directoryProvider;
    if (provider != null) {
      final value = provider();
      if (value.isNotEmpty) return value;
    }
    return defaultNetStateDirectory();
  }

  String get filePath => '${directoryPath}/tls_state.json';

  void _ensureLoaded() {
    final path = filePath;
    if (_loadedPath == path) return;
    _hosts.clear();
    _loadedPath = path;
    final file = File(path);
    try {
      if (!file.existsSync()) return;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return;
      final hostsRaw = decoded['hosts'];
      if (hostsRaw is! Map) return;
      hostsRaw.forEach((key, value) {
        final record = TlsCertRecord.fromJson(key.toString(), value);
        if (record != null) _hosts[record.host] = record;
      });
    } catch (_) {
      _hosts.clear();
      try {
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
    }
  }

  void _persist() {
    final path = filePath;
    final dir = Directory(directoryPath);
    try {
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final encoded = jsonEncode(<String, dynamic>{
        'version': 1,
        'hosts': <String, dynamic>{
          for (final entry in _hosts.entries) entry.key: entry.value.toJson(),
        },
      });
      final tmp = File('$path.${DateTime.now().microsecondsSinceEpoch}.tmp');
      tmp.writeAsStringSync(encoded, flush: true);
      tmp.renameSync(path);
    } catch (_) {
      // Metadata persistence is best-effort and must not break navigation.
    }
  }

  void _deleteFile() {
    final file = File(filePath);
    try {
      if (file.existsSync()) file.deleteSync();
    } catch (_) {}
    try {
      final dir = Directory(directoryPath);
      if (dir.existsSync()) {
        for (final entity in dir.listSync()) {
          if (entity is File && entity.path.endsWith('.tmp') &&
              entity.uri.pathSegments.last.startsWith('tls_state.json.')) {
            try {
              entity.deleteSync();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }

  /// Returns whether [certOrBytes] matches, differs from, or is newly observed
  /// for [host]. Does not mutate state.
  TlsCertStatus checkCertificateChange(String host, Object certOrBytes) {
    _ensureLoaded();
    final key = normalizeTlsStateHost(host);
    final fp = tlsFingerprintOf(certOrBytes);
    final existing = _hosts[key];
    if (existing == null || existing.fingerprint == null) {
      return TlsCertStatus.newCert;
    }
    return existing.fingerprint == fp
        ? TlsCertStatus.same
        : TlsCertStatus.changed;
  }

  /// Records an observed certificate for [host], updating first/last seen
  /// timestamps and rotation metadata, then persists state. Returns whether
  /// the fingerprint is the same, changed, or newly observed.
  TlsCertStatus recordTlsConnectionSync(
    String host,
    Object certOrBytes, {
    int? port,
    bool allowBadCert = false,
    DateTime? now,
  }) {
    _ensureLoaded();
    final key = normalizeTlsStateHost(host);
    if (key.isEmpty) return TlsCertStatus.newCert;
    final timestamp = now ?? DateTime.now();
    final fp = tlsFingerprintOf(certOrBytes);
    final existing = _hosts[key];
    TlsCertStatus status;
    TlsCertRecord updated;
    if (existing == null || existing.fingerprint == null) {
      status = TlsCertStatus.newCert;
      updated = TlsCertRecord(
        host: key,
        fingerprint: fp,
        firstSeen: timestamp,
        lastSeen: timestamp,
        port: port ?? existing?.port,
        allowBadCert: allowBadCert,
        lastError: existing?.lastError,
        lastErrorAt: existing?.lastErrorAt,
      );
    } else if (existing.fingerprint == fp) {
      status = TlsCertStatus.same;
      updated = TlsCertRecord(
        host: key,
        fingerprint: fp,
        previousFingerprint: existing.previousFingerprint,
        firstSeen: existing.firstSeen,
        lastSeen: timestamp,
        changedAt: existing.changedAt,
        port: port ?? existing.port,
        allowBadCert: allowBadCert,
        lastError: existing.lastError,
        lastErrorAt: existing.lastErrorAt,
      );
    } else {
      status = TlsCertStatus.changed;
      updated = TlsCertRecord(
        host: key,
        fingerprint: fp,
        previousFingerprint: existing.fingerprint,
        firstSeen: existing.firstSeen,
        lastSeen: timestamp,
        changedAt: timestamp,
        port: port ?? existing.port,
        allowBadCert: allowBadCert,
        lastError: existing.lastError,
        lastErrorAt: existing.lastErrorAt,
      );
    }
    _hosts[key] = updated;
    _persist();
    return status;
  }

  /// Async-friendly wrapper around [recordTlsConnectionSync].
  Future<TlsCertStatus> recordTlsConnection(
    String host,
    Object certOrBytes, {
    int? port,
    bool allowBadCert = false,
    DateTime? now,
  }) async =>
      recordTlsConnectionSync(host, certOrBytes,
          port: port, allowBadCert: allowBadCert, now: now);

  /// Records the most recent TLS error for [host] and persists state.
  void recordTlsErrorSync(
    String host,
    String error, {
    int? port,
    DateTime? at,
  }) {
    _ensureLoaded();
    final key = normalizeTlsStateHost(host);
    if (key.isEmpty) return;
    final timestamp = at ?? DateTime.now();
    final existing = _hosts[key];
    final updated = TlsCertRecord(
      host: key,
      fingerprint: existing?.fingerprint,
      previousFingerprint: existing?.previousFingerprint,
      firstSeen: existing?.firstSeen ?? timestamp,
      lastSeen: timestamp,
      changedAt: existing?.changedAt,
      port: port ?? existing?.port,
      allowBadCert: existing?.allowBadCert ?? false,
      lastError: error,
      lastErrorAt: timestamp,
    );
    _hosts[key] = updated;
    _persist();
  }

  Future<void> recordTlsError(
    String host,
    String error, {
    int? port,
    DateTime? at,
  }) async =>
      recordTlsErrorSync(host, error, port: port, at: at);

  TlsCertRecord? recordFor(String host) {
    _ensureLoaded();
    return _hosts[normalizeTlsStateHost(host)];
  }

  List<TlsCertRecord> get records {
    _ensureLoaded();
    return _hosts.values.toList(growable: false);
  }

  /// Drops in-memory state and deletes the persisted TLS state file.
  Future<void> clearTlsState() {
    _hosts.clear();
    _loadedPath = filePath;
    _deleteFile();
    return Future<void>.value();
  }

  void clearSync() {
    _hosts.clear();
    _loadedPath = filePath;
    _deleteFile();
  }
}
