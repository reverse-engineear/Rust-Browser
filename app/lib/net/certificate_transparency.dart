// Pure-Dart RFC 6962 Certificate Transparency support:
//  - Parser for SignedCertificateTimestampList as carried in the X.509 SCT
//    extension or TLS extension (`SignedCertificateTimestampList`).
//  - SCT v1 DigitallySigned signature verification over x509_entry and
//    precert_entry inputs (SHA-256/384/512 with RSA PKCS#1 v1.5 or ECDSA
//    P-256/P-384, plus log-id = SHA-256(SPKI) verification).
//  - Merkle tree leaf/node hashing, root computation, inclusion proof
//    verification and consistency proof verification per RFC 6962 §2.1.
//
// Wire format:
//   SignedCertificateTimestampList:
//     uint16 list_length
//     repeated:
//       uint16 sct_length
//       SerializedSCT (version=0, 32-byte log id, uint64 timestamp,
//                      uint16 extensions, DigitallySigned signature)

import 'dart:convert';
import 'dart:typed_data';

import 'http3/certificate_verifier.dart';
import 'sha2.dart';

/// One parsed Certificate Transparency Signed Certificate Timestamp (v1).
class SignedCertificateTimestamp {
  /// SCT version (`0` for RFC 6962 v1).
  final int version;

  /// 32-byte log identifier.
  final Uint8List logId;

  /// Timestamp in milliseconds since the Unix epoch (UTC).
  final int timestampMs;

  /// Raw SCT extensions bytes.
  final Uint8List extensions;

  /// TLS hash algorithm id (for example 4 = sha256, 5 = sha384, 6 = sha512).
  final int hashAlgorithm;

  /// TLS signature algorithm id (for example 1 = rsa, 3 = ecdsa).
  final int signatureAlgorithm;

  /// Raw signature bytes.
  final Uint8List signature;

  SignedCertificateTimestamp({
    required this.version,
    required this.logId,
    required this.timestampMs,
    required this.extensions,
    required this.hashAlgorithm,
    required this.signatureAlgorithm,
    required this.signature,
  });

  /// UTC timestamp for [timestampMs].
  DateTime get timestamp =>
      DateTime.fromMillisecondsSinceEpoch(timestampMs, isUtc: true);

  /// Lower-case hexadecimal representation of [logId].
  String get logIdHex {
    final out = StringBuffer();
    for (final byte in logId) {
      out.write(byte.toRadixString(16).padLeft(2, '0'));
    }
    return out.toString();
  }

  String get hashAlgorithmName => switch (hashAlgorithm) {
        0 => 'none',
        1 => 'md5',
        2 => 'sha1',
        3 => 'sha224',
        4 => 'sha256',
        5 => 'sha384',
        6 => 'sha512',
        _ => 'unknown($hashAlgorithm)',
      };

  String get signatureAlgorithmName => switch (signatureAlgorithm) {
        0 => 'anonymous',
        1 => 'rsa',
        2 => 'dsa',
        3 => 'ecdsa',
        _ => 'unknown($signatureAlgorithm)',
      };

  /// Builds the RFC 6962 digitally-signed input for this SCT.
  ///
  /// For an X.509 entry pass [certificateDer]. For a precertificate entry pass
  /// [precertTbsCertificateDer] and either [issuerKeyHash] (SHA-256 of the
  /// issuer's DER SubjectPublicKeyInfo) or [issuerCertificateDer] from which
  /// the key hash is derived.
  Uint8List signatureInput({
    required List<int> certificateDer,
    List<int>? precertTbsCertificateDer,
    List<int>? issuerKeyHash,
    List<int>? issuerCertificateDer,
  }) {
    if (version != 0) {
      throw FormatException('Unsupported SCT version: $version');
    }
    final out = BytesBuilder(copy: false);
    // Version v1 (0) and SignatureType certificate_timestamp (0).
    out.addByte(version);
    out.addByte(0);
    final ts = timestampMs;
    final tsBytes = Uint8List(8);
    var v = ts;
    for (var i = 7; i >= 0; i--) {
      tsBytes[i] = v & 0xff;
      v >>= 8;
    }
    out.add(tsBytes);
    if (precertTbsCertificateDer != null) {
      Uint8List keyHash;
      if (issuerKeyHash != null) {
        if (issuerKeyHash.length != 32) {
          throw ArgumentError.value(
              issuerKeyHash.length, 'issuerKeyHash', 'must be 32 bytes');
        }
        keyHash = Uint8List.fromList(issuerKeyHash);
      } else if (issuerCertificateDer != null) {
        final issuer = X509Certificate.parse(issuerCertificateDer);
        keyHash = sha256(issuer.subjectPublicKeyInfo);
      } else {
        throw ArgumentError(
            'Precertificate SCT input requires issuerKeyHash or '
            'issuerCertificateDer');
      }
      // entry_type = precert_entry (1)
      out.addByte(0);
      out.addByte(1);
      out.add(keyHash);
      _addUint24(out, precertTbsCertificateDer.length);
      out.add(precertTbsCertificateDer);
    } else {
      // entry_type = x509_entry (0)
      out.addByte(0);
      out.addByte(0);
      _addUint24(out, certificateDer.length);
      out.add(certificateDer);
    }
    final extLen = extensions.length;
    out.addByte((extLen >> 8) & 0xff);
    out.addByte(extLen & 0xff);
    out.add(extensions);
    return out.takeBytes();
  }

  /// Whether [logPublicKey]'s SubjectPublicKeyInfo hashes to [logId].
  bool matchesLogPublicKey(X509PublicKey logPublicKey) {
    final spki = logPublicKey.spkiDer;
    if (spki == null) return false;
    final digest = sha256(spki);
    if (digest.length != logId.length) return false;
    var diff = 0;
    for (var i = 0; i < digest.length; i++) {
      diff |= digest[i] ^ logId[i];
    }
    return diff == 0;
  }

  /// Verifies this SCT's signature using the CT log's public key.
  ///
  /// Supports RFC 6962 v1 `DigitallySigned` signatures with SHA-256/384/512
  /// and RSA PKCS#1 v1.5 or ECDSA (P-256/P-384). When [checkLogId] is true the
  /// log key's SPKI hash must equal [logId].
  bool verifySignature({
    required X509PublicKey logPublicKey,
    required List<int> certificateDer,
    List<int>? precertTbsCertificateDer,
    List<int>? issuerKeyHash,
    List<int>? issuerCertificateDer,
    bool checkLogId = true,
  }) {
    if (version != 0) return false;
    if (checkLogId && !matchesLogPublicKey(logPublicKey)) return false;
    final algorithm = _sctSignatureAlgorithm(hashAlgorithm, signatureAlgorithm);
    if (algorithm == null) return false;
    try {
      final input = signatureInput(
        certificateDer: certificateDer,
        precertTbsCertificateDer: precertTbsCertificateDer,
        issuerKeyHash: issuerKeyHash,
        issuerCertificateDer: issuerCertificateDer,
      );
      return verifyX509SignatureWithAlgorithm(
        logPublicKey,
        algorithm,
        input,
        signature,
      );
    } catch (_) {
      return false;
    }
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'version': version,
        'logId': logIdHex,
        'timestampMs': timestampMs,
        'extensions': base64Encode(extensions),
        'hashAlgorithm': hashAlgorithmName,
        'signatureAlgorithm': signatureAlgorithmName,
        'signature': base64Encode(signature),
      };

  @override
  String toString() =>
      'SignedCertificateTimestamp(v$version, log=$logIdHex, '
      'timestamp=$timestampMs, $hashAlgorithmName/$signatureAlgorithmName)';
}

class _ByteReader {
  final Uint8List _bytes;
  int _offset = 0;

  _ByteReader(List<int> bytes)
      : _bytes = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);

  int get remaining => _bytes.length - _offset;
  bool get isDone => _offset >= _bytes.length;

  int readUint8(String what) {
    if (remaining < 1) {
      throw FormatException('Truncated SCT $what');
    }
    return _bytes[_offset++];
  }

  Uint8List readBytes(int length, String what) {
    if (length < 0 || remaining < length) {
      throw FormatException('Truncated SCT $what');
    }
    final out = Uint8List.sublistView(_bytes, _offset, _offset + length);
    _offset += length;
    return Uint8List.fromList(out);
  }

  int readUint16(String what) {
    if (remaining < 2) {
      throw FormatException('Truncated SCT $what');
    }
    final value = (_bytes[_offset] << 8) | _bytes[_offset + 1];
    _offset += 2;
    return value;
  }

  int readUint64(String what) {
    if (remaining < 8) {
      throw FormatException('Truncated SCT $what');
    }
    var value = 0;
    for (var i = 0; i < 8; i++) {
      value = (value << 8) | _bytes[_offset + i];
    }
    _offset += 8;
    return value;
  }
}

/// Parses a serialized RFC 6962 `SignedCertificateTimestampList`.
///
/// Throws [FormatException] for malformed/truncated input, invalid list
/// lengths, unknown SCT versions, invalid log ids or algorithm identifiers.
List<SignedCertificateTimestamp> parseSctList(List<int> bytes) {
  final reader = _ByteReader(bytes);
  if (reader.remaining == 0) {
    throw const FormatException('Empty SCT list');
  }
  final listLength = reader.readUint16('list length');
  if (listLength != reader.remaining) {
    throw FormatException(
      'Invalid SCT list length: declared $listLength, '
      'remaining ${reader.remaining}',
    );
  }
  if (listLength == 0) return const <SignedCertificateTimestamp>[];
  final listReader = _ByteReader(reader.readBytes(listLength, 'list body'));
  final out = <SignedCertificateTimestamp>[];
  while (!listReader.isDone) {
    final sctLength = listReader.readUint16('entry length');
    if (sctLength == 0) {
      throw const FormatException('Empty SCT entry');
    }
    final entryBytes = listReader.readBytes(sctLength, 'entry body');
    out.add(_parseSingleSct(entryBytes));
  }
  return List<SignedCertificateTimestamp>.unmodifiable(out);
}

/// Alias with a descriptive name for extension callers.
List<SignedCertificateTimestamp> parseCertificateTransparencySctList(
  List<int> bytes,
) =>
    parseSctList(bytes);

/// Parses a base64-encoded SCT list (standard or URL-safe base64).
List<SignedCertificateTimestamp> parseSctListBase64(String base64Text) {
  final trimmed = base64Text.trim();
  if (trimmed.isEmpty) {
    throw const FormatException('Empty base64 SCT list');
  }
  final normalized = base64.normalize(trimmed);
  return parseSctList(base64.decode(normalized));
}

SignedCertificateTimestamp _parseSingleSct(Uint8List bytes) {
  final reader = _ByteReader(bytes);
  final version = reader.readUint8('version');
  if (version != 0) {
    throw FormatException('Unsupported SCT version: $version');
  }
  final logId = reader.readBytes(32, 'log id');
  if (logId.every((b) => b == 0)) {
    throw const FormatException('Invalid all-zero SCT log id');
  }
  final timestampMs = reader.readUint64('timestamp');
  final extensionsLength = reader.readUint16('extensions length');
  final extensions = reader.readBytes(extensionsLength, 'extensions');
  final hashAlgorithm = reader.readUint8('hash algorithm');
  if (hashAlgorithm > 6) {
    throw FormatException('Unsupported SCT hash algorithm: $hashAlgorithm');
  }
  final signatureAlgorithm = reader.readUint8('signature algorithm');
  if (signatureAlgorithm > 3) {
    throw FormatException(
      'Unsupported SCT signature algorithm: $signatureAlgorithm',
    );
  }
  final signatureLength = reader.readUint16('signature length');
  if (signatureLength == 0) {
    throw const FormatException('Empty SCT signature');
  }
  final signature = reader.readBytes(signatureLength, 'signature');
  if (!reader.isDone) {
    throw FormatException(
      'Trailing bytes after SCT entry: ${reader.remaining}',
    );
  }
  return SignedCertificateTimestamp(
    version: version,
    logId: logId,
    timestampMs: timestampMs,
    extensions: extensions,
    hashAlgorithm: hashAlgorithm,
    signatureAlgorithm: signatureAlgorithm,
    signature: signature,
  );
}


void _addUint24(BytesBuilder out, int value) {
  out.addByte((value >> 16) & 0xff);
  out.addByte((value >> 8) & 0xff);
  out.addByte(value & 0xff);
}

X509SignatureAlgorithm? _sctSignatureAlgorithm(int hash, int signature) {
  // TLS HashAlgorithm: 4=sha256, 5=sha384, 6=sha512.
  // TLS SignatureAlgorithm: 1=rsa (PKCS#1 v1.5), 3=ecdsa.
  if (signature == 1) {
    switch (hash) {
      case 4:
        return X509SignatureAlgorithm.rsaPkcs1Sha256;
      case 5:
        return X509SignatureAlgorithm.rsaPkcs1Sha384;
      case 6:
        return X509SignatureAlgorithm.rsaPkcs1Sha512;
    }
  } else if (signature == 3) {
    switch (hash) {
      case 4:
        return X509SignatureAlgorithm.ecdsaSha256;
      case 5:
        return X509SignatureAlgorithm.ecdsaSha384;
      case 6:
        return X509SignatureAlgorithm.ecdsaSha512;
    }
  }
  return null;
}

/// Verifies an SCT signature using [logPublicKey]. See
/// [SignedCertificateTimestamp.verifySignature].
bool verifySctSignature(
  SignedCertificateTimestamp sct, {
  required X509PublicKey logPublicKey,
  required List<int> certificateDer,
  List<int>? precertTbsCertificateDer,
  List<int>? issuerKeyHash,
  List<int>? issuerCertificateDer,
  bool checkLogId = true,
}) =>
    sct.verifySignature(
      logPublicKey: logPublicKey,
      certificateDer: certificateDer,
      precertTbsCertificateDer: precertTbsCertificateDer,
      issuerKeyHash: issuerKeyHash,
      issuerCertificateDer: issuerCertificateDer,
      checkLogId: checkLogId,
    );

// ---------------------------------------------------------------------------
// RFC 6962 Merkle tree hashing / inclusion / consistency proofs
// ---------------------------------------------------------------------------

bool _hashEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

int _largestPowerOfTwoLessThan(int n) {
  var k = 1;
  while ((k << 1) < n) {
    k <<= 1;
  }
  return k;
}

/// RFC 6962 leaf hash `SHA256(0x00 || leafData)`.
Uint8List merkleLeafHash(List<int> leafData) {
  final buf = Uint8List(1 + leafData.length);
  buf[0] = 0x00;
  buf.setRange(1, buf.length, leafData);
  return sha256(buf);
}

/// RFC 6962 interior node hash `SHA256(0x01 || left || right)`.
Uint8List merkleNodeHash(List<int> left, List<int> right) {
  if (left.length != 32 || right.length != 32) {
    throw ArgumentError('Merkle node children must be 32-byte hashes');
  }
  final buf = Uint8List(1 + 32 + 32);
  buf[0] = 0x01;
  buf.setRange(1, 33, left);
  buf.setRange(33, 65, right);
  return sha256(buf);
}

/// RFC 6962 Merkle Tree Hash over already-hashed leaves.
Uint8List merkleRootFromLeafHashes(List<Uint8List> leafHashes) {
  final n = leafHashes.length;
  if (n == 0) return sha256(const []);
  if (n == 1) {
    if (leafHashes.first.length != 32) {
      throw ArgumentError('Leaf hashes must be 32 bytes');
    }
    return Uint8List.fromList(leafHashes.first);
  }
  final k = _largestPowerOfTwoLessThan(n);
  final left = merkleRootFromLeafHashes(leafHashes.sublist(0, k));
  final right = merkleRootFromLeafHashes(leafHashes.sublist(k));
  return merkleNodeHash(left, right);
}

/// Computes the RFC 6962 Merkle Tree Hash for [entries].
Uint8List computeMerkleRoot(List<List<int>> entries) =>
    merkleRootFromLeafHashes(entries.map(merkleLeafHash).toList());

List<Uint8List> _buildInclusionPath(
  List<Uint8List> leafHashes,
  int index,
) {
  final n = leafHashes.length;
  if (n <= 1) return <Uint8List>[];
  final k = _largestPowerOfTwoLessThan(n);
  if (index < k) {
    final path = _buildInclusionPath(leafHashes.sublist(0, k), index);
    path.add(merkleRootFromLeafHashes(leafHashes.sublist(k)));
    return path;
  }
  final path =
      _buildInclusionPath(leafHashes.sublist(k), index - k);
  path.add(merkleRootFromLeafHashes(leafHashes.sublist(0, k)));
  return path;
}

/// Builds an RFC 6962 audit path for [leafIndex] in [leafHashes].
List<Uint8List> buildMerkleInclusionProof(
  List<Uint8List> leafHashes,
  int leafIndex,
) {
  if (leafIndex < 0 || leafIndex >= leafHashes.length) {
    throw RangeError.range(leafIndex, 0, leafHashes.length - 1, 'leafIndex');
  }
  return _buildInclusionPath(leafHashes, leafIndex);
}

/// Verifies an RFC 6962 Merkle inclusion proof.
bool verifyMerkleInclusionProof({
  required List<int> leafHash,
  required int leafIndex,
  required int treeSize,
  required List<int> rootHash,
  required List<Uint8List> auditPath,
}) {
  if (treeSize <= 0 || leafIndex < 0 || leafIndex >= treeSize) return false;
  if (leafHash.length != 32 || rootHash.length != 32) return false;
  for (final node in auditPath) {
    if (node.length != 32) return false;
  }
  var hash = Uint8List.fromList(leafHash);
  var fn = leafIndex;
  var sn = treeSize - 1;
  for (final sibling in auditPath) {
    if (sn == 0) return false;
    if ((fn & 1) == 1 || fn == sn) {
      hash = merkleNodeHash(sibling, hash);
      while ((fn & 1) == 0 && fn != 0) {
        fn >>= 1;
        sn >>= 1;
      }
    } else {
      hash = merkleNodeHash(hash, sibling);
    }
    fn >>= 1;
    sn >>= 1;
  }
  return sn == 0 && _hashEquals(hash, rootHash);
}

/// Convenience wrapper that hashes [leafData] with RFC 6962 leaf hashing.
bool verifyLeafInclusionProof({
  required List<int> leafData,
  required int leafIndex,
  required int treeSize,
  required List<int> rootHash,
  required List<Uint8List> auditPath,
}) =>
    verifyMerkleInclusionProof(
      leafHash: merkleLeafHash(leafData),
      leafIndex: leafIndex,
      treeSize: treeSize,
      rootHash: rootHash,
      auditPath: auditPath,
    );

/// Aliases for callers using the shorter conventional names.
bool verifyInclusionProof({
  required List<int> leafHash,
  required int leafIndex,
  required int treeSize,
  required List<int> rootHash,
  required List<Uint8List> auditPath,
}) =>
    verifyMerkleInclusionProof(
      leafHash: leafHash,
      leafIndex: leafIndex,
      treeSize: treeSize,
      rootHash: rootHash,
      auditPath: auditPath,
    );

List<Uint8List> _buildConsistencySubproof(
  int m,
  List<Uint8List> leafHashes,
  bool b,
) {
  final n = leafHashes.length;
  if (m == n) {
    if (b) return <Uint8List>[];
    return <Uint8List>[merkleRootFromLeafHashes(leafHashes)];
  }
  final k = _largestPowerOfTwoLessThan(n);
  if (m <= k) {
    final left = _buildConsistencySubproof(
      m,
      leafHashes.sublist(0, k),
      b,
    );
    return <Uint8List>[
      ...left,
      merkleRootFromLeafHashes(leafHashes.sublist(k)),
    ];
  }
  final right = _buildConsistencySubproof(
    m - k,
    leafHashes.sublist(k),
    false,
  );
  return <Uint8List>[
    ...right,
    merkleRootFromLeafHashes(leafHashes.sublist(0, k)),
  ];
}

/// Builds an RFC 6962 consistency proof between the tree prefix of [oldSize]
/// leaves and the full [leafHashes] list.
List<Uint8List> buildMerkleConsistencyProof(
  List<Uint8List> leafHashes,
  int oldSize,
) {
  if (oldSize <= 0 || oldSize > leafHashes.length) {
    throw RangeError.range(oldSize, 1, leafHashes.length, 'oldSize');
  }
  return _buildConsistencySubproof(oldSize, leafHashes, true);
}

/// Verifies an RFC 6962 consistency proof between tree sizes [oldSize] and
/// [newSize].
bool verifyMerkleConsistencyProof({
  required int oldSize,
  required int newSize,
  required List<int> oldRootHash,
  required List<int> newRootHash,
  required List<Uint8List> proof,
}) {
  if (oldSize < 0 || newSize < 0 || oldSize > newSize) return false;
  if (oldRootHash.length != 32 || newRootHash.length != 32) return false;
  for (final node in proof) {
    if (node.length != 32) return false;
  }
  if (oldSize == 0) {
    return proof.isEmpty &&
        _hashEquals(oldRootHash, sha256(const <int>[]));
  }
  if (oldSize == newSize) {
    return proof.isEmpty && _hashEquals(oldRootHash, newRootHash);
  }
  var index = proof.length - 1;

  Uint8List pop() {
    if (index < 0) {
      throw const FormatException('Insufficient consistency proof nodes');
    }
    return proof[index--];
  }

  ({Uint8List oldRoot, Uint8List newRoot}) reconstruct(
    int m,
    int n,
    bool b,
  ) {
    if (m == n) {
      if (b) {
        final root = Uint8List.fromList(oldRootHash);
        return (oldRoot: root, newRoot: root);
      }
      final hash = pop();
      return (oldRoot: hash, newRoot: hash);
    }
    final k = _largestPowerOfTwoLessThan(n);
    if (m <= k) {
      final right = pop();
      final left = reconstruct(m, k, b);
      return (
        oldRoot: left.oldRoot,
        newRoot: merkleNodeHash(left.newRoot, right),
      );
    }
    final leftSibling = pop();
    final right = reconstruct(m - k, n - k, false);
    return (
      oldRoot: merkleNodeHash(leftSibling, right.oldRoot),
      newRoot: merkleNodeHash(leftSibling, right.newRoot),
    );
  }

  try {
    final roots = reconstruct(oldSize, newSize, true);
    if (index != -1) return false;
    return _hashEquals(roots.oldRoot, oldRootHash) &&
        _hashEquals(roots.newRoot, newRootHash);
  } catch (_) {
    return false;
  }
}

/// Alias for [verifyMerkleConsistencyProof] with the conventional name.
bool verifyConsistencyProof({
  required int oldSize,
  required int newSize,
  required List<int> oldRootHash,
  required List<int> newRootHash,
  required List<Uint8List> proof,
}) =>
    verifyMerkleConsistencyProof(
      oldSize: oldSize,
      newSize: newSize,
      oldRootHash: oldRootHash,
      newRootHash: newRootHash,
      proof: proof,
    );

/// Splits a concatenated sequence of 32-byte hashes (for example an RFC 6962
/// inclusion/consistency proof serialized as `Proof` opcodes' hash list).
List<Uint8List> parseMerkleProofBytes(List<int> bytes) {
  if (bytes.length % 32 != 0) {
    throw FormatException(
        'Merkle proof byte length ${bytes.length} is not a multiple of 32');
  }
  final out = <Uint8List>[];
  for (var i = 0; i < bytes.length; i += 32) {
    out.add(Uint8List.fromList(bytes.sublist(i, i + 32)));
  }
  return List<Uint8List>.unmodifiable(out);
}
