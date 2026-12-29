import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/net/certificate_transparency.dart';
import 'package:rust_browser/net/http3/certificate_verifier.dart';
import 'package:rust_browser/net/sha2.dart';

bool _opensslAvailable() {
  try {
    final r = Process.runSync('openssl', ['version']);
    return r.exitCode == 0;
  } catch (_) {
    return false;
  }
}

Future<void> _openssl(
  List<String> args, {
  required String workingDirectory,
}) async {
  final result = await Process.run(
    'openssl',
    args,
    workingDirectory: workingDirectory,
  );
  if (result.exitCode != 0) {
    throw StateError(
      'openssl ${args.join(' ')} failed (${result.exitCode}): '
      '${result.stderr}',
    );
  }
}

Future<Uint8List> _opensslSign(
  Directory dir,
  String keyFile,
  Uint8List data, {
  String digest = 'sha256',
}) async {
  final inputPath = '${dir.path}/input.bin';
  final sigPath = '${dir.path}/sig.bin';
  await File(inputPath).writeAsBytes(data);
  await _openssl(
    ['dgst', '-$digest', '-sign', keyFile, '-out', sigPath, inputPath],
    workingDirectory: dir.path,
  );
  return File(sigPath).readAsBytes();
}

Future<Directory> _generateFixture() async {
  final dir = await Directory.systemTemp.createTemp('rb_ct_fixture_');
  // CA + leaf certificate (RSA; the log key is ECDSA P-256 below).
  await _openssl([
    'req',
    '-x509',
    '-newkey',
    'rsa:2048',
    '-nodes',
    '-keyout',
    'ca.key',
    '-out',
    'ca.pem',
    '-days',
    '3',
    '-subj',
    '/CN=CT Test CA',
    '-addext',
    'basicConstraints=critical,CA:TRUE',
    '-addext',
    'keyUsage=critical,keyCertSign,cRLSign',
  ], workingDirectory: dir.path);
  await _openssl([
    'req',
    '-newkey',
    'rsa:2048',
    '-nodes',
    '-keyout',
    'leaf.key',
    '-out',
    'leaf.csr',
    '-subj',
    '/CN=leaf.example',
  ], workingDirectory: dir.path);
  await _openssl([
    'x509',
    '-req',
    '-in',
    'leaf.csr',
    '-CA',
    'ca.pem',
    '-CAkey',
    'ca.key',
    '-CAcreateserial',
    '-out',
    'leaf.pem',
    '-days',
    '2',
    '-set_serial',
    '0x1234',
  ], workingDirectory: dir.path);
  await _openssl([
    'x509',
    '-in',
    'ca.pem',
    '-outform',
    'DER',
    '-out',
    'ca.der',
  ], workingDirectory: dir.path);
  await _openssl([
    'x509',
    '-in',
    'leaf.pem',
    '-outform',
    'DER',
    '-out',
    'leaf.der',
  ], workingDirectory: dir.path);
  // CT log keys: ECDSA P-256 and RSA 2048, exported as SPKI DER.
  await _openssl([
    'ecparam',
    '-name',
    'prime256v1',
    '-genkey',
    '-noout',
    '-out',
    'log.key',
  ], workingDirectory: dir.path);
  await _openssl([
    'pkey',
    '-in',
    'log.key',
    '-pubout',
    '-outform',
    'DER',
    '-out',
    'log.spki.der',
  ], workingDirectory: dir.path);
  await _openssl([
    'genpkey',
    '-algorithm',
    'RSA',
    '-pkeyopt',
    'rsa_keygen_bits:2048',
    '-out',
    'rsa.key',
  ], workingDirectory: dir.path);
  await _openssl([
    'pkey',
    '-in',
    'rsa.key',
    '-pubout',
    '-outform',
    'DER',
    '-out',
    'rsa.spki.der',
  ], workingDirectory: dir.path);
  return dir;
}

SignedCertificateTimestamp _makeSct({
  required Uint8List logId,
  required Uint8List signature,
  int timestampMs = 1700000000123,
  List<int> extensions = const [],
  int hashAlgorithm = 4,
  int signatureAlgorithm = 3,
}) =>
    SignedCertificateTimestamp(
      version: 0,
      logId: logId,
      timestampMs: timestampMs,
      extensions: Uint8List.fromList(extensions),
      hashAlgorithm: hashAlgorithm,
      signatureAlgorithm: signatureAlgorithm,
      signature: signature,
    );


void main() {
  group('SCT signature verification (OpenSSL fixtures)', () {
    final skip = _opensslAvailable() ? null : 'openssl CLI unavailable';
    late Directory dir;
    late Uint8List caDer;
    late Uint8List leafDer;
    late X509Certificate caCert;
    late X509Certificate leafCert;
    late Uint8List logSpki;
    late X509PublicKey logKey;
    late Uint8List rsaSpki;
    late X509PublicKey rsaKey;

    setUpAll(() async {
      if (skip != null) return;
      dir = await _generateFixture();
      caDer = await File('${dir.path}/ca.der').readAsBytes();
      leafDer = await File('${dir.path}/leaf.der').readAsBytes();
      caCert = X509Certificate.parse(caDer);
      leafCert = X509Certificate.parse(leafDer);
      logSpki = await File('${dir.path}/log.spki.der').readAsBytes();
      logKey = parseX509PublicKeyFromSpki(logSpki);
      rsaSpki = await File('${dir.path}/rsa.spki.der').readAsBytes();
      rsaKey = parseX509PublicKeyFromSpki(rsaSpki);
    });

    tearDownAll(() async {
      if (skip == null) {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('verifies ECDSA P-256 x509_entry SCT signatures', () async {
      if (skip != null) {
        markTestSkipped(skip);
        return;
      }
      final logId = sha256(logSpki);
      final drafts = SignedCertificateTimestamp(
        version: 0,
        logId: logId,
        timestampMs: 1712345678901,
        extensions: Uint8List.fromList(const [1, 2, 3]),
        hashAlgorithm: 4,
        signatureAlgorithm: 3,
        signature: Uint8List(0),
      );
      final input = drafts.signatureInput(
        certificateDer: leafDer,
        );
      // Verify RFC 6962 wire layout of the signature input.
      expect(input.sublist(0, 2), [0, 0]);
      expect(input.sublist(2, 10),
          [0, 0, 1, 0x8e, 0xaf, 0xc1, 0x84, 0x35]);
      // Entry type x509_entry = 0, followed by 3-byte cert length.
      expect(input.sublist(10, 12), [0, 0]);
      expect(input[12], (leafDer.length >> 16) & 0xff);
      expect(input[13], (leafDer.length >> 8) & 0xff);
      expect(input[14], leafDer.length & 0xff);

      final sig = await _opensslSign(dir, 'log.key', input);
      final sct = _makeSct(
        logId: logId,
        signature: sig,
        timestampMs: 1712345678901,
        extensions: const [1, 2, 3],
        hashAlgorithm: 4,
        signatureAlgorithm: 3,
      );
      expect(sct.matchesLogPublicKey(logKey), isTrue);
      expect(sct.verifySignature(
        logPublicKey: logKey,
        certificateDer: leafDer,
      ), isTrue);
      expect(verifySctSignature(
        sct,
        logPublicKey: logKey,
        certificateDer: leafDer,
      ), isTrue);

      // Wrong leaf bytes, timestamp, extensions, signature or log key fail.
      final tamperedLeaf = Uint8List.fromList(leafDer)..[leafDer.length - 1] ^= 1;
      expect(sct.verifySignature(
        logPublicKey: logKey,
        certificateDer: tamperedLeaf,
      ), isFalse);
      final badSig = Uint8List.fromList(sig)..[sig.length - 1] ^= 1;
      expect(
        _makeSct(
          logId: logId,
          signature: badSig,
          timestampMs: 1712345678901,
          extensions: const [1, 2, 3],
          hashAlgorithm: 4,
          signatureAlgorithm: 3,
        ).verifySignature(logPublicKey: logKey, certificateDer: leafDer),
        isFalse,
      );
      expect(
        _makeSct(
          logId: logId,
          signature: sig,
          timestampMs: 1712345678901,
          extensions: const [9],
          hashAlgorithm: 4,
          signatureAlgorithm: 3,
        ).verifySignature(logPublicKey: logKey, certificateDer: leafDer),
        isFalse,
      );
      expect(sct.verifySignature(
        logPublicKey: rsaKey,
        certificateDer: leafDer,
      ), isFalse);

      // Log id mismatch fails with the check enabled but can be skipped.
      final wrongLogId = Uint8List.fromList(logId)..[0] ^= 1;
      final wrongIdSct = _makeSct(
        logId: wrongLogId,
        signature: sig,
        timestampMs: 1712345678901,
        extensions: const [1, 2, 3],
      );
      expect(wrongIdSct.matchesLogPublicKey(logKey), isFalse);
      expect(wrongIdSct.verifySignature(
        logPublicKey: logKey,
        certificateDer: leafDer,
      ), isFalse);
      expect(
        wrongIdSct.verifySignature(
          logPublicKey: logKey,
          certificateDer: leafDer,
          checkLogId: false,
        ),
        isTrue,
      );

      // Unsupported hash/signature combinations fail closed.
      expect(
        _makeSct(
          logId: logId,
          signature: sig,
          hashAlgorithm: 4,
          signatureAlgorithm: 2, // DSA unsupported
        ).verifySignature(logPublicKey: logKey, certificateDer: leafDer),
        isFalse,
      );
      expect(
        _makeSct(
          logId: logId,
          signature: sig,
          hashAlgorithm: 1, // md5 not allowed for CT v1
          signatureAlgorithm: 3,
        ).verifySignature(logPublicKey: logKey, certificateDer: leafDer),
        isFalse,
      );
    }, skip: skip);

    test('verifies RSA PKCS#1 SHA-256 and SHA-384 SCT signatures', () async {
      if (skip != null) {
        markTestSkipped(skip);
        return;
      }
      final logId = sha256(rsaSpki);
      for (final entry in [
        (hash: 4, digest: 'sha256'),
        (hash: 5, digest: 'sha384'),
      ]) {
        final sctForInput = _makeSct(
          logId: logId,
          signature: Uint8List(0),
          hashAlgorithm: entry.hash,
          signatureAlgorithm: 1,
        );
        final input = sctForInput.signatureInput(
          certificateDer: leafDer,
        );
        final sig = await _opensslSign(
          dir,
          'rsa.key',
          input,
          digest: entry.digest,
        );
        final sct = _makeSct(
          logId: logId,
          signature: sig,
          hashAlgorithm: entry.hash,
          signatureAlgorithm: 1,
        );
        expect(
          sct.verifySignature(logPublicKey: rsaKey, certificateDer: leafDer),
          isTrue,
          reason: 'RSA ${entry.digest} CT signature should verify',
        );
        final wrongHashSct = _makeSct(
          logId: logId,
          signature: sig,
          hashAlgorithm: entry.hash == 4 ? 5 : 4,
          signatureAlgorithm: 1,
        );
        expect(
          wrongHashSct.verifySignature(
            logPublicKey: rsaKey,
            certificateDer: leafDer,
          ),
          isFalse,
        );
      }
      // RSA key cannot verify an ECDSA ECDSA-style signature check.
      expect(
        _makeSct(logId: logId, signature: Uint8List(64), signatureAlgorithm: 3)
            .verifySignature(logPublicKey: rsaKey, certificateDer: leafDer),
        isFalse,
      );
    }, skip: skip);

    test('verifies precert_entry SCT input using issuer key hash', () async {
      if (skip != null) {
        markTestSkipped(skip);
        return;
      }
      // The fixture self-signs the leaf with the CA; use the CA as issuer.
      final issuerKeyHash = sha256(caCert.subjectPublicKeyInfo);
      final draft = _makeSct(
        logId: sha256(logSpki),
        signature: Uint8List(0),
        extensions: const [0xaa],
      );
      final viaCert = draft.signatureInput(
        certificateDer: leafDer,
        precertTbsCertificateDer: leafCert.tbsCertificate,
        issuerCertificateDer: caDer,
      );
      final viaHash = draft.signatureInput(
        certificateDer: leafDer,
        precertTbsCertificateDer: leafCert.tbsCertificate,
        issuerKeyHash: issuerKeyHash,
      );
      expect(viaCert, viaHash);
      // Entry type precert_entry = 1 at bytes 10..11.
      expect(viaCert.length, greaterThan(11));
      expect(viaCert[10], 0);
      expect(viaCert[11], 1);
      final sig = await _opensslSign(dir, 'log.key', viaCert);
      final sct = _makeSct(
        logId: sha256(logSpki),
        signature: sig,
        extensions: const [0xaa],
      );
      expect(
        sct.verifySignature(
          logPublicKey: logKey,
          certificateDer: leafDer,
          precertTbsCertificateDer: leafCert.tbsCertificate,
          issuerKeyHash: issuerKeyHash,
        ),
        isTrue,
      );
      expect(
        sct.verifySignature(
          logPublicKey: logKey,
          certificateDer: leafDer,
          precertTbsCertificateDer: leafCert.tbsCertificate,
          issuerCertificateDer: caDer,
        ),
        isTrue,
      );
      // Wrong issuer key hash fails.
      expect(
        sct.verifySignature(
          logPublicKey: logKey,
          certificateDer: leafDer,
          precertTbsCertificateDer: leafCert.tbsCertificate,
          issuerKeyHash: Uint8List(32),
        ),
        isFalse,
      );
      // Omitting both issuer key hash sources throws from signatureInput and
      // verifySignature catches it (fails closed).
      expect(
        () => draft.signatureInput(
          certificateDer: leafDer,
          precertTbsCertificateDer: leafCert.tbsCertificate,
        ),
        throwsArgumentError,
      );
      expect(
        sct.verifySignature(
          logPublicKey: logKey,
          certificateDer: leafDer,
          precertTbsCertificateDer: leafCert.tbsCertificate,
        ),
        isFalse,
      );
    }, skip: skip);
  });

  group('RFC 6962 Merkle tree proofs', () {
    test('leaf/node hashing matches RFC 6962 domain separation', () {
      final leaf = merkleLeafHash(const [1, 2, 3]);
      expect(leaf, sha256(const [0, 1, 2, 3]));
      expect(leaf, isNot(sha256(const [1, 2, 3])));
      final left = merkleLeafHash(const [1]);
      final right = merkleLeafHash(const [2]);
      expect(merkleNodeHash(left, right), sha256([1, ...left, ...right]));
      expect(merkleNodeHash(left, right).length, 32);
      expect(
        () => merkleNodeHash(const [1, 2], right),
        throwsArgumentError,
      );
      expect(computeMerkleRoot(const []), sha256(const []));
      expect(computeMerkleRoot(const [
        [1],
      ]), merkleLeafHash(const [1]));
    });

    test('computes roots for trees with 1..6 leaves', () {
      final entries = [
        [1],
        [2],
        [3],
        [4],
        [5],
        [6],
      ];
      final l = entries.map(merkleLeafHash).toList();
      expect(computeMerkleRoot(entries.sublist(0, 3)),
          merkleNodeHash(merkleNodeHash(l[0], l[1]), l[2]));
      expect(
        computeMerkleRoot(entries.sublist(0, 4)),
        merkleNodeHash(
          merkleNodeHash(l[0], l[1]),
          merkleNodeHash(l[2], l[3]),
        ),
      );
      expect(
        computeMerkleRoot(entries.sublist(0, 5)),
        merkleNodeHash(
          merkleNodeHash(
            merkleNodeHash(l[0], l[1]),
            merkleNodeHash(l[2], l[3]),
          ),
          l[4],
        ),
      );
      expect(
        computeMerkleRoot(entries.sublist(0, 6)),
        merkleNodeHash(
          merkleNodeHash(
            merkleNodeHash(l[0], l[1]),
            merkleNodeHash(l[2], l[3]),
          ),
          merkleNodeHash(l[4], l[5]),
        ),
      );
    });

    test('verifies inclusion proofs for all leaf indices and sizes 1..17', () {
      final entries = List.generate(17, (i) => [i, i + 1, i + 2]);
      final leaves = entries.map(merkleLeafHash).toList();
      for (var size = 1; size <= entries.length; size++) {
        final treeLeaves = leaves.sublist(0, size);
        final root = merkleRootFromLeafHashes(treeLeaves);
        for (var index = 0; index < size; index++) {
          final proof = buildMerkleInclusionProof(treeLeaves, index);
          expect(
            verifyMerkleInclusionProof(
              leafHash: treeLeaves[index],
              leafIndex: index,
              treeSize: size,
              rootHash: root,
              auditPath: proof,
            ),
            isTrue,
            reason: 'inclusion size=$size index=$index',
          );
          expect(
            verifyLeafInclusionProof(
              leafData: entries[index],
              leafIndex: index,
              treeSize: size,
              rootHash: root,
              auditPath: proof,
            ),
            isTrue,
          );

          // Each proof node is required: tampering any one fails.
          for (var p = 0; p < proof.length; p++) {
            final tampered = List<Uint8List>.from(proof);
            final bad = Uint8List.fromList(proof[p])..[0] ^= 1;
            tampered[p] = bad;
            expect(
              verifyMerkleInclusionProof(
                leafHash: treeLeaves[index],
                leafIndex: index,
                treeSize: size,
                rootHash: root,
                auditPath: tampered,
              ),
              isFalse,
            );
          }
          // Truncating or appending a node fails.
          if (proof.isNotEmpty) {
            expect(
              verifyInclusionProof(
                leafHash: treeLeaves[index],
                leafIndex: index,
                treeSize: size,
                rootHash: root,
                auditPath: proof.sublist(0, proof.length - 1),
              ),
              isFalse,
            );
          }
          expect(
            verifyInclusionProof(
              leafHash: treeLeaves[index],
              leafIndex: index,
              treeSize: size,
              rootHash: root,
              auditPath: [...proof, Uint8List(32)],
            ),
            isFalse,
          );
          final badRoot = Uint8List.fromList(root)..[5] ^= 1;
          expect(
            verifyInclusionProof(
              leafHash: treeLeaves[index],
              leafIndex: index,
              treeSize: size,
              rootHash: badRoot,
              auditPath: proof,
            ),
            isFalse,
          );
        }
      }
      expect(
        verifyInclusionProof(
          leafHash: leaves.first,
          leafIndex: -1,
          treeSize: 3,
          rootHash: Uint8List(32),
          auditPath: const [],
        ),
        isFalse,
      );
      expect(
        verifyInclusionProof(
          leafHash: leaves.first,
          leafIndex: 3,
          treeSize: 3,
          rootHash: Uint8List(32),
          auditPath: const [],
        ),
        isFalse,
      );
      expect(
        verifyInclusionProof(
          leafHash: const [1, 2],
          leafIndex: 0,
          treeSize: 1,
          rootHash: Uint8List(32),
          auditPath: const [],
        ),
        isFalse,
      );
    });

    test('verifies consistency proofs for all old/new sizes up to 16', () {
      final entries = List.generate(16, (i) => [i, i + 1]);
      final leaves = entries.map(merkleLeafHash).toList();
      for (var newSize = 1; newSize <= leaves.length; newSize++) {
        final fullLeaves = leaves.sublist(0, newSize);
        final newRoot = merkleRootFromLeafHashes(fullLeaves);
        for (var oldSize = 1; oldSize <= newSize; oldSize++) {
          final oldRoot =
              merkleRootFromLeafHashes(leaves.sublist(0, oldSize));
          final proof = buildMerkleConsistencyProof(fullLeaves, oldSize);
          expect(
            verifyMerkleConsistencyProof(
              oldSize: oldSize,
              newSize: newSize,
              oldRootHash: oldRoot,
              newRootHash: newRoot,
              proof: proof,
            ),
            isTrue,
            reason: 'consistency old=$oldSize new=$newSize',
          );
          expect(
            verifyConsistencyProof(
              oldSize: oldSize,
              newSize: newSize,
              oldRootHash: oldRoot,
              newRootHash: newRoot,
              proof: proof,
            ),
            isTrue,
          );
          for (var p = 0; p < proof.length; p++) {
            final tampered = List<Uint8List>.from(proof);
            tampered[p] = Uint8List.fromList(proof[p])..[0] ^= 1;
            expect(
              verifyMerkleConsistencyProof(
                oldSize: oldSize,
                newSize: newSize,
                oldRootHash: oldRoot,
                newRootHash: newRoot,
                proof: tampered,
              ),
              isFalse,
            );
          }
          if (proof.isNotEmpty) {
            expect(
              verifyMerkleConsistencyProof(
                oldSize: oldSize,
                newSize: newSize,
                oldRootHash: oldRoot,
                newRootHash: newRoot,
                proof: proof.sublist(0, proof.length - 1),
              ),
              isFalse,
            );
          }
          final badOld = Uint8List.fromList(oldRoot)..[0] ^= 1;
          expect(
            verifyMerkleConsistencyProof(
              oldSize: oldSize,
              newSize: newSize,
              oldRootHash: badOld,
              newRootHash: newRoot,
              proof: proof,
            ),
            isFalse,
          );
          final badNew = Uint8List.fromList(newRoot)..[0] ^= 1;
          expect(
            verifyMerkleConsistencyProof(
              oldSize: oldSize,
              newSize: newSize,
              oldRootHash: oldRoot,
              newRootHash: badNew,
              proof: proof,
            ),
            isFalse,
          );
        }
      }

      // Empty tree consistency.
      expect(
        verifyMerkleConsistencyProof(
          oldSize: 0,
          newSize: 5,
          oldRootHash: sha256(const []),
          newRootHash: merkleRootFromLeafHashes(leaves.sublist(0, 5)),
          proof: const [],
        ),
        isTrue,
      );
      expect(
        verifyMerkleConsistencyProof(
          oldSize: 0,
          newSize: 5,
          oldRootHash: Uint8List(32),
          newRootHash: merkleRootFromLeafHashes(leaves.sublist(0, 5)),
          proof: const [],
        ),
        isFalse,
      );
      expect(
        verifyMerkleConsistencyProof(
          oldSize: 0,
          newSize: 5,
          oldRootHash: sha256(const []),
          newRootHash: merkleRootFromLeafHashes(leaves.sublist(0, 5)),
          proof: [Uint8List(32)],
        ),
        isFalse,
      );
      expect(
        verifyMerkleConsistencyProof(
          oldSize: 5,
          newSize: 3,
          oldRootHash: Uint8List(32),
          newRootHash: Uint8List(32),
          proof: const [],
        ),
        isFalse,
      );
      expect(
        verifyMerkleConsistencyProof(
          oldSize: 3,
          newSize: 3,
          oldRootHash: merkleRootFromLeafHashes(leaves.sublist(0, 3)),
          newRootHash: merkleRootFromLeafHashes(leaves.sublist(0, 3)),
          proof: const [],
        ),
        isTrue,
      );
    });

    test('parses concatenated proof bytes', () {
      final bytes = Uint8List.fromList(List.generate(64, (i) => i));
      final proof = parseMerkleProofBytes(bytes);
      expect(proof, hasLength(2));
      expect(proof[0], List.generate(32, (i) => i));
      expect(proof[1], List.generate(32, (i) => i + 32));
      expect(() => parseMerkleProofBytes(const [1, 2, 3]),
          throwsFormatException);
    });
  });
}

