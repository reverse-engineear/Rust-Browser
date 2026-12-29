import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/net/http3/certificate_verifier.dart';
import 'package:rust_browser/net/pki/asn1.dart';
import 'package:rust_browser/net/pki/ocsp.dart';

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

Future<Directory> _generateCertificateFixture() async {
  final dir = await Directory.systemTemp.createTemp('rb_ocsp_fixture_');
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
    '/CN=Test OCSP CA',
    '-addext',
    'basicConstraints=critical,CA:TRUE',
    '-addext',
    'keyUsage=critical,keyCertSign,cRLSign',
  ], workingDirectory: dir.path);
  for (final entry in [
    ('leaf', '0x1234', '/CN=leaf.example'),
    ('revoked', '0x5678', '/CN=revoked.example'),
    ('other', '0x9abc', '/CN=other.example'),
  ]) {
    await _openssl([
      'req',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-keyout',
      '${entry.$1}.key',
      '-out',
      '${entry.$1}.csr',
      '-subj',
      entry.$3,
    ], workingDirectory: dir.path);
    await _openssl([
      'x509',
      '-req',
      '-in',
      '${entry.$1}.csr',
      '-CA',
      'ca.pem',
      '-CAkey',
      'ca.key',
      '-CAcreateserial',
      '-out',
      '${entry.$1}.pem',
      '-days',
      '2',
      '-set_serial',
      entry.$2,
    ], workingDirectory: dir.path);
  }
  // A delegated OCSP responder with id-kp-OCSPSigning.
  await _openssl([
    'req',
    '-newkey',
    'rsa:2048',
    '-nodes',
    '-keyout',
    'responder.key',
    '-out',
    'responder.csr',
    '-subj',
    '/CN=Delegated OCSP Responder',
  ], workingDirectory: dir.path);
  await File('${dir.path}/responder.ext').writeAsString(
    'basicConstraints=CA:FALSE\n'
    'keyUsage=digitalSignature\n'
    'extendedKeyUsage=OCSPSigning\n',
  );
  await _openssl([
    'x509',
    '-req',
    '-in',
    'responder.csr',
    '-CA',
    'ca.pem',
    '-CAkey',
    'ca.key',
    '-CAcreateserial',
    '-out',
    'responder.pem',
    '-days',
    '2',
    '-set_serial',
    '0x2222',
    '-extfile',
    'responder.ext',
  ], workingDirectory: dir.path);
  // An unauthorized responder (no OCSPSigning EKU).
  await _openssl([
    'req',
    '-newkey',
    'rsa:2048',
    '-nodes',
    '-keyout',
    'unauth.key',
    '-out',
    'unauth.csr',
    '-subj',
    '/CN=Unauthorized Responder',
  ], workingDirectory: dir.path);
  await _openssl([
    'x509',
    '-req',
    '-in',
    'unauth.csr',
    '-CA',
    'ca.pem',
    '-CAkey',
    'ca.key',
    '-CAcreateserial',
    '-out',
    'unauth.pem',
    '-days',
    '2',
    '-set_serial',
    '0x3333',
  ], workingDirectory: dir.path);

  await File('${dir.path}/index.txt').writeAsString(
    'V\t260101000000Z\t\t1234\tunknown\t/CN=leaf.example\n'
    'R\t260101000000Z\t260101000000Z\t5678\tunknown\t/CN=revoked.example\n'
    'V\t260101000000Z\t\t9ABC\tunknown\t/CN=other.example\n',
  );
  return dir;
}

Future<Uint8List> _opensslOcspResponse(
  Directory dir, {
  required Uint8List requestDer,
  String signerPem = 'ca.pem',
  String signerKey = 'ca.key',
}) async {
  final reqPath = '${dir.path}/req.der';
  final respPath = '${dir.path}/resp.der';
  await File(reqPath).writeAsBytes(requestDer);
  await _openssl([
    'ocsp',
    '-index',
    'index.txt',
    '-CA',
    'ca.pem',
    '-rsigner',
    signerPem,
    '-rkey',
    signerKey,
    '-reqin',
    'req.der',
    '-respout',
    'resp.der',
    '-ndays',
    '1',
  ], workingDirectory: dir.path);
  return File(respPath).readAsBytes();
}

void main() {
  final opensslSkip = _opensslAvailable() ? null : 'openssl CLI unavailable';

  group('OCSP wire parsing and request building', () {
    test('builds, parses and matches CertIDs with SHA-1/SHA-256', () {
      // Synthetic certificates are generated in the fixture test below; here
      // we validate ASN.1 request round-tripping with a synthetic CertID.
      final certId = OcspCertId(
        hashAlgorithmOid: OcspHashAlgorithm.sha1Algorithm.oid,
        hashAlgorithmName: 'sha1',
        issuerNameHash: List<int>.filled(20, 0x11),
        issuerKeyHash: List<int>.filled(20, 0x22),
        serialNumber: BigInt.parse('1234', radix: 16),
      );
      final requestDer = OcspRequest.build(
        [certId],
        nonce: const [1, 2, 3, 4, 5, 6, 7, 8],
      );
      final parsed = OcspRequest.parse(requestDer);
      expect(parsed.version, 1);
      expect(parsed.raw, requestDer);
      expect(parsed.requestList, hasLength(1));
      final parsedId = parsed.requestList.single;
      expect(parsedId.hashAlgorithmName, 'sha1');
      expect(parsedId.hashAlgorithmOid, '1.3.14.3.2.26');
      expect(parsedId.issuerNameHash, List<int>.filled(20, 0x11));
      expect(parsedId.issuerKeyHash, List<int>.filled(20, 0x22));
      expect(parsedId.serialNumber, BigInt.parse('1234', radix: 16));
      expect(parsedId.serialNumberHex, '1234');
      expect(parsedId.serialNumberBytes, [0x12, 0x34]);
      expect(parsedId.toJson()['serialNumber'], '1234');
      expect(parsed.nonce, [1, 2, 3, 4, 5, 6, 7, 8]);
      expect(parsed.extensions.single.oid, oidOcspNonce);

      expect(
        () => OcspRequest.build([certId], version: 2),
        returnsNormally,
      );
      final v2 = OcspRequest.parse(
        OcspRequest.build([certId], version: 2),
      );
      expect(v2.version, 2);

      expect(() => OcspRequest.parse(const [0x30, 0x00]), throwsFormatException);
      expect(() => OcspRequest.parse(const []), throwsFormatException);
      expect(() => OcspRequest.build(const []), throwsArgumentError);
    });

    test('parses certificate response status and error responses', () {
      final tryLater = OcspResponse.parse(
        encodeAsn1Sequence([encodeAsn1Enumerated(3)]),
      );
      expect(tryLater.status, 3);
      expect(tryLater.statusName, 'tryLater');
      expect(tryLater.basicResponse, isNull);
      expect(tryLater.verifySignature(), isFalse);

      final unauthorized = OcspResponse.parse(
        encodeAsn1Sequence([encodeAsn1Enumerated(6)]),
      );
      expect(unauthorized.statusName, 'unauthorized');

      // Successful status without responseBytes is malformed.
      expect(
        () => OcspResponse.parse(
          encodeAsn1Sequence([encodeAsn1Enumerated(0)]),
        ),
        throwsFormatException,
      );
      expect(
        () => OcspResponse.parse(const [0x30, 0x01, 0x0a]),
        throwsFormatException,
      );
    });
  });

  group('OpenSSL OCSP fixtures', () {
    late Directory dir;
    late X509Certificate issuer;
    late X509Certificate leaf;
    late X509Certificate revoked;
    late X509Certificate other;

    setUpAll(() async {
      if (opensslSkip != null) return;
      dir = await _generateCertificateFixture();
      issuer = X509Certificate.parsePem(
        await File('${dir.path}/ca.pem').readAsString(),
      ).single;
      leaf = X509Certificate.parsePem(
        await File('${dir.path}/leaf.pem').readAsString(),
      ).single;
      revoked = X509Certificate.parsePem(
        await File('${dir.path}/revoked.pem').readAsString(),
      ).single;
      other = X509Certificate.parsePem(
        await File('${dir.path}/other.pem').readAsString(),
      ).single;
    });

    tearDownAll(() async {
      if (opensslSkip == null) {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      }
    });

    test('parses an OpenSSL request and matches CertID hashes', () async {
      if (opensslSkip != null) {
        markTestSkipped(opensslSkip);
        return;
      }
      await _openssl([
        'ocsp',
        '-issuer',
        'ca.pem',
        '-cert',
        'leaf.pem',
        '-no_nonce',
        '-reqout',
        'openssl_req.der',
      ], workingDirectory: dir.path);
      final der = await File('${dir.path}/openssl_req.der').readAsBytes();
      final parsed = OcspRequest.parse(der);
      final parsedId = parsed.requestList.single;
      expect(parsedId.hashAlgorithmName, 'sha1');
      expect(parsedId.issuerNameHash, hasLength(20));
      expect(parsedId.issuerKeyHash, hasLength(20));
      expect(parsedId.serialNumber, BigInt.parse('1234', radix: 16));
      final expected = OcspCertId.forCertificate(
        issuer: issuer,
        certificate: leaf,
      );
      expect(parsedId.issuerNameHash, expected.issuerNameHash);
      expect(parsedId.issuerKeyHash, expected.issuerKeyHash);
      expect(parsedId.serialNumber, expected.serialNumber);
      expect(parsedId.matchesIssuer(issuer), isTrue);
      expect(parsedId.matchesCertificate(leaf), isTrue);
      expect(parsedId.matchesIssuer(leaf), isFalse);
      expect(parsedId.matchesCertificate(other), isFalse);

      final sha256Id = OcspCertId.forCertificate(
        issuer: issuer,
        certificate: leaf,
        hashAlgorithm: 'sha256',
      );
      expect(sha256Id.hashAlgorithmName, 'sha256');
      expect(sha256Id.issuerNameHash, hasLength(32));
      expect(sha256Id.issuerKeyHash, hasLength(32));
      expect(sha256Id.matchesIssuer(issuer), isTrue);
      expect(sha256Id.matchesCertificate(leaf), isTrue);
      // Our built request can be consumed by OpenSSL's parser.
      final ourReq = OcspRequest.build([expected]);
      await File('${dir.path}/our_req.der').writeAsBytes(ourReq);
      await _openssl([
        'ocsp',
        '-reqin',
        'our_req.der',
        '-text',
        '-noverify',
      ], workingDirectory: dir.path);
    }, skip: opensslSkip);

    test('parses and validates a good OCSP response with issuer signature',
        () async {
      if (opensslSkip != null) {
        markTestSkipped(opensslSkip);
        return;
      }
      final certId = OcspCertId.forCertificate(
        issuer: issuer,
        certificate: leaf,
      );
      final responseDer = await _opensslOcspResponse(
        dir,
        requestDer: OcspRequest.build([certId]),
      );
      final response = OcspResponse.parse(responseDer);
      expect(response.status, 0);
      expect(response.statusName, 'successful');
      final basic = response.basicResponse!;
      expect(basic.version, 1);
      expect(basic.responderNameDer, isNotNull);
      expect(basic.responderKeyHash, isNull);
      expect(basic.producedAt.isUtc, isTrue);
      expect(basic.signatureAlgorithmOid, '1.2.840.113549.1.1.11');
      expect(basic.signature, isNotEmpty);
      expect(basic.responses, hasLength(1));
      expect(basic.certificates, isNotEmpty);

      final single = basic.responses.single;
      expect(single.status, OcspCertificateStatus.good);
      expect(single.thisUpdate.isUtc, isTrue);
      expect(single.nextUpdate, isNotNull);
      expect(single.nextUpdate!.isAfter(single.thisUpdate), isTrue);
      expect(single.certId.matchesIssuer(issuer), isTrue);
      expect(single.certId.matchesCertificate(leaf), isTrue);
      expect(single.certId.serialNumber, BigInt.parse('1234', radix: 16));

      expect(response.verifySignature(issuer: issuer), isTrue);
      expect(response.verifySignature(), isTrue);
      final validation = response.validate(
        issuer: issuer,
        certificate: leaf,
        now: DateTime.now().toUtc(),
      );
      expect(validation.isValid, isTrue, reason: validation.toString());
      expect(validation.status, OcspCertificateStatus.good);
      expect(validation.signatureValid, isTrue);
      expect(validation.signerAuthorized, isTrue);
      expect(validation.certIdMatches, isTrue);
      expect(validation.timeValid, isTrue);
      expect(validation.errors, isEmpty);

      // Wrong leaf serial is rejected.
      final wrongCert = response.validate(
        issuer: issuer,
        certificate: other,
        now: DateTime.now().toUtc(),
      );
      expect(wrongCert.isValid, isFalse);
      expect(wrongCert.certIdMatches, isFalse);

      // Wrong issuer is rejected.
      final wrongIssuer = response.validate(
        issuer: leaf,
        certificate: leaf,
        now: DateTime.now().toUtc(),
      );
      expect(wrongIssuer.isValid, isFalse);

      // Stale response (far future clock) is rejected.
      final stale = response.validate(
        issuer: issuer,
        certificate: leaf,
        now: DateTime.now().toUtc().add(const Duration(days: 30)),
        requireNextUpdate: true,
      );
      expect(stale.isValid, isFalse);
      expect(stale.timeValid, isFalse);
      expect(stale.errors.join(' '), contains('nextUpdate'));

      // Error response status validation reports the failure cleanly.
      final tryLater = OcspResponse.parse(
        encodeAsn1Sequence([encodeAsn1Enumerated(3)]),
      );
      final errorResult = tryLater.validate(
        issuer: issuer,
        certificate: leaf,
        now: DateTime.now().toUtc(),
      );
      expect(errorResult.isValid, isFalse);
      expect(errorResult.errors.single, contains('tryLater'));

      // Tampered signature fails verification.
      final basicRaw = Uint8List.fromList(basic.raw);
      final sigOffset = _indexOfBytes(basicRaw, basic.signature);
      expect(sigOffset, greaterThanOrEqualTo(0));
      basicRaw[sigOffset] ^= 0x01;
      final tampered = OcspBasicResponse.parse(basicRaw);
      expect(tampered.verifySignature(issuer: issuer), isFalse);
      expect(tampered.verifySignature(), isFalse);
    }, skip: opensslSkip);

    test('parses revoked certificate status', () async {
      if (opensslSkip != null) {
        markTestSkipped(opensslSkip);
        return;
      }
      final certId = OcspCertId.forCertificate(
        issuer: issuer,
        certificate: revoked,
      );
      final response = OcspResponse.parse(
        await _opensslOcspResponse(
          dir,
          requestDer: OcspRequest.build([certId]),
        ),
      );
      final single = response.basicResponse!.responses.single;
      expect(single.status, OcspCertificateStatus.revoked);
      expect(single.revocationTime, isNotNull);
      // OpenSSL omits revocationReason when the index entry has none. Accept
      // either null or the parsed CRLReason value.
      expect(single.revocationReason == null || single.revocationReason! >= 0,
          isTrue);
      final validation = response.validate(
        issuer: issuer,
        certificate: revoked,
        now: DateTime.now().toUtc(),
      );
      expect(validation.isRevoked, isTrue, reason: validation.toString());
      expect(validation.isValid, isFalse);
      expect(validation.status, OcspCertificateStatus.revoked);
      expect(validation.revocationTime, isNotNull);
    }, skip: opensslSkip);

    test('validates delegated responder authorization and rejects unauthorized',
        () async {
      if (opensslSkip != null) {
        markTestSkipped(opensslSkip);
        return;
      }
      final certId = OcspCertId.forCertificate(
        issuer: issuer,
        certificate: leaf,
      );
      final requestDer = OcspRequest.build([certId]);

      final delegatedDer = await _opensslOcspResponse(
        dir,
        requestDer: requestDer,
        signerPem: 'responder.pem',
        signerKey: 'responder.key',
      );
      final delegated = OcspResponse.parse(delegatedDer);
      final signer =
          delegated.basicResponse!.verifyAndGetSigner(issuer: issuer);
      expect(signer, isNotNull);
      expect(signer!.subject.commonName, 'Delegated OCSP Responder');
      expect(signer.extendedKeyUsage, contains(oidOcspSigning));
      final delegatedResult = delegated.validate(
        issuer: issuer,
        certificate: leaf,
        now: DateTime.now().toUtc(),
      );
      expect(delegatedResult.isValid, isTrue, reason: '$delegatedResult');
      expect(delegatedResult.signerAuthorized, isTrue);

      final unauthorizedDer = await _opensslOcspResponse(
        dir,
        requestDer: requestDer,
        signerPem: 'unauth.pem',
        signerKey: 'unauth.key',
      );
      final unauthorized = OcspResponse.parse(unauthorizedDer);
      final unauthorizedResult = unauthorized.validate(
        issuer: issuer,
        certificate: leaf,
        now: DateTime.now().toUtc(),
      );
      expect(unauthorizedResult.signatureValid, isTrue);
      expect(unauthorizedResult.signerAuthorized, isFalse);
      expect(unauthorizedResult.isValid, isFalse);
      expect(unauthorizedResult.errors.join(' '), contains('authorized'));
    }, skip: opensslSkip);
  });
}

int _indexOfBytes(List<int> haystack, List<int> needle) {
  if (needle.isEmpty) return 0;
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var match = true;
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        match = false;
        break;
      }
    }
    if (match) return i;
  }
  return -1;
}
