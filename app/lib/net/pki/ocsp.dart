// Pure-Dart OCSP (RFC 6960) request/response wire parsing, request encoding
// and response validation.
//
// Supported:
//  - OCSPRequest parsing (version, requestList/CertID, extensions) and
//    building DER requests with optional nonce.
//  - OCSPResponse parsing: response status, BasicOCSPResponse, ResponseData,
//    ResponderID (byName / byKey), SingleResponse with good/revoked/unknown
//    certStatus, thisUpdate/nextUpdate, responder certificates and signature
//    AlgorithmIdentifier.
//  - Signature verification against the responder certificate or issuer key,
//    CertID matching (issuer name hash + public key hash + serial) using
//    SHA-1/SHA-256/SHA-384/SHA-512, delegated responder authorization
//    (issuer signature + id-kp-OCSPSigning EKU when present), and freshness.

import 'dart:typed_data';

import '../http3/certificate_verifier.dart';
import '../sha2.dart';
import '../webrtc/webrtc_crypto.dart' show sha1;
import 'asn1.dart';

const String oidOcspBasic = '1.3.6.1.5.5.7.48.1.1';
const String oidOcspNonce = '1.3.6.1.5.5.7.48.1.2';
const String oidOcspSigning = '1.3.6.1.5.5.7.3.9';

class OcspHashAlgorithm {
  final String oid;
  final String name;

  const OcspHashAlgorithm(this.oid, this.name);

  static const sha1Algorithm =
      OcspHashAlgorithm('1.3.14.3.2.26', 'sha1');
  static const sha256Algorithm =
      OcspHashAlgorithm('2.16.840.1.101.3.4.2.1', 'sha256');
  static const sha384Algorithm =
      OcspHashAlgorithm('2.16.840.1.101.3.4.2.2', 'sha384');
  static const sha512Algorithm =
      OcspHashAlgorithm('2.16.840.1.101.3.4.2.3', 'sha512');

  static OcspHashAlgorithm fromOid(String oid) {
    switch (oid) {
      case '1.3.14.3.2.26':
        return sha1Algorithm;
      case '2.16.840.1.101.3.4.2.1':
        return sha256Algorithm;
      case '2.16.840.1.101.3.4.2.2':
        return sha384Algorithm;
      case '2.16.840.1.101.3.4.2.3':
        return sha512Algorithm;
      default:
        throw FormatException('Unsupported OCSP hash algorithm OID: $oid');
    }
  }

  static OcspHashAlgorithm fromName(String name) {
    switch (name.toLowerCase()) {
      case 'sha1':
      case 'sha-1':
        return sha1Algorithm;
      case 'sha256':
      case 'sha-256':
        return sha256Algorithm;
      case 'sha384':
      case 'sha-384':
        return sha384Algorithm;
      case 'sha512':
      case 'sha-512':
        return sha512Algorithm;
      default:
        throw FormatException('Unsupported OCSP hash algorithm: $name');
    }
  }
}

Uint8List ocspDigest(String algorithmName, List<int> data) {
  switch (algorithmName.toLowerCase()) {
    case 'sha1':
    case 'sha-1':
      return sha1(data);
    case 'sha256':
    case 'sha-256':
      return sha256(data);
    case 'sha384':
    case 'sha-384':
      return sha384(data);
    case 'sha512':
    case 'sha-512':
      return sha512(data);
    default:
      throw FormatException('Unsupported OCSP hash algorithm: $algorithmName');
  }
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

BigInt _serialToBigInt(List<int> serialBytes) {
  var value = BigInt.zero;
  for (final byte in serialBytes) {
    value = (value << 8) | BigInt.from(byte);
  }
  return value;
}

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

class OcspExtension {
  final String oid;
  final bool critical;
  final Uint8List value;

  const OcspExtension({
    required this.oid,
    this.critical = false,
    required this.value,
  });

  static OcspExtension parse(Asn1Element element) {
    if (element.tag != 0x30) {
      throw const FormatException('OCSP extension is not a SEQUENCE');
    }
    final r = element.reader;
    final oidEl = r.readElement();
    if (oidEl.tag != 0x06) {
      throw const FormatException('OCSP extension OID missing');
    }
    final oid = decodeAsn1Oid(oidEl.value);
    var critical = false;
    var next = r.readElement();
    if (next.tag == 0x01) {
      critical = decodeAsn1Boolean(next);
      next = r.readElement();
    }
    if (next.tag != 0x04) {
      throw const FormatException('OCSP extension value is not OCTET STRING');
    }
    r.expectDone();
    return OcspExtension(
      oid: oid,
      critical: critical,
      value: Uint8List.fromList(next.value),
    );
  }

  Uint8List toDer() => encodeAsn1Sequence([
        encodeAsn1Oid(oid),
        if (critical) encodeAsn1Boolean(true),
        encodeAsn1OctetString(value),
      ]);
}

List<OcspExtension> _parseExtensionsElement(Asn1Element element) {
  if (element.tag != 0x30) {
    throw const FormatException('OCSP Extensions is not a SEQUENCE');
  }
  final r = element.reader;
  final out = <OcspExtension>[];
  while (!r.isDone) {
    out.add(OcspExtension.parse(r.readElement()));
  }
  return out;
}

/// OCSP CertID identifying a certificate by issuer name hash, issuer key hash
/// and serial number.
class OcspCertId {
  final String hashAlgorithmOid;
  final String hashAlgorithmName;
  final Uint8List issuerNameHash;
  final Uint8List issuerKeyHash;
  final BigInt serialNumber;

  OcspCertId({
    required this.hashAlgorithmOid,
    required this.hashAlgorithmName,
    required List<int> issuerNameHash,
    required List<int> issuerKeyHash,
    required this.serialNumber,
  })  : issuerNameHash = Uint8List.fromList(issuerNameHash),
        issuerKeyHash = Uint8List.fromList(issuerKeyHash);

  /// Builds a CertID for [certificate] issued by [issuer].
  factory OcspCertId.forCertificate({
    required X509Certificate issuer,
    required X509Certificate certificate,
    String hashAlgorithm = 'sha1',
  }) {
    final alg = OcspHashAlgorithm.fromName(hashAlgorithm);
    final nameHash = ocspDigest(alg.name, issuer.subject.raw);
    final keyHash = ocspDigest(alg.name, issuer.subjectPublicKey);
    return OcspCertId(
      hashAlgorithmOid: alg.oid,
      hashAlgorithmName: alg.name,
      issuerNameHash: nameHash,
      issuerKeyHash: keyHash,
      serialNumber: _serialToBigInt(certificate.serialNumber),
    );
  }

  String get serialNumberHex => serialNumber.toRadixString(16);

  List<int> get serialNumberBytes {
    if (serialNumber == BigInt.zero) return const [0];
    final out = <int>[];
    var value = serialNumber;
    while (value > BigInt.zero) {
      out.insert(0, (value & BigInt.from(0xff)).toInt());
      value >>= 8;
    }
    return out;
  }

  static OcspCertId parse(Asn1Element element) {
    if (element.tag != 0x30) {
      throw const FormatException('OCSP CertID is not a SEQUENCE');
    }
    final r = element.reader;
    final algEl = r.readElement();
    if (algEl.tag != 0x30) {
      throw const FormatException('OCSP CertID hashAlgorithm is not SEQUENCE');
    }
    final ar = algEl.reader;
    final oidEl = ar.readElement();
    if (oidEl.tag != 0x06) {
      throw const FormatException('OCSP CertID hashAlgorithm OID missing');
    }
    final alg = OcspHashAlgorithm.fromOid(decodeAsn1Oid(oidEl.value));
    if (!ar.isDone) {
      // Optional parameters (typically NULL) are ignored.
      ar.readElement();
    }
    ar.expectDone();
    final nameHashEl = r.readElement();
    if (nameHashEl.tag != 0x04) {
      throw const FormatException('OCSP issuerNameHash is not OCTET STRING');
    }
    final keyHashEl = r.readElement();
    if (keyHashEl.tag != 0x04) {
      throw const FormatException('OCSP issuerKeyHash is not OCTET STRING');
    }
    final serialEl = r.readElement();
    final serial = decodeAsn1Integer(serialEl);
    r.expectDone();
    return OcspCertId(
      hashAlgorithmOid: alg.oid,
      hashAlgorithmName: alg.name,
      issuerNameHash: nameHashEl.value,
      issuerKeyHash: keyHashEl.value,
      serialNumber: serial,
    );
  }

  Uint8List toDer() => encodeAsn1Sequence([
        encodeAsn1Sequence([
          encodeAsn1Oid(hashAlgorithmOid),
          encodeAsn1Null(),
        ]),
        encodeAsn1OctetString(issuerNameHash),
        encodeAsn1OctetString(issuerKeyHash),
        encodeAsn1UnsignedIntegerBytes(serialNumberBytes),
      ]);

  bool matchesIssuer(X509Certificate issuer) {
    final nameHash = ocspDigest(hashAlgorithmName, issuer.subject.raw);
    if (!_bytesEqual(nameHash, issuerNameHash)) return false;
    final keyHash = ocspDigest(hashAlgorithmName, issuer.subjectPublicKey);
    return _bytesEqual(keyHash, issuerKeyHash);
  }

  bool matchesCertificate(X509Certificate certificate) {
    return _serialToBigInt(certificate.serialNumber) == serialNumber;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'hashAlgorithm': hashAlgorithmName,
        'issuerNameHash': _hex(issuerNameHash),
        'issuerKeyHash': _hex(issuerKeyHash),
        'serialNumber': serialNumberHex,
      };
}

/// Parsed OCSPRequest (tbsRequest requestList). The optional request signature
/// is preserved as raw DER bytes when present.
class OcspRequest {
  final int version;
  final List<OcspCertId> requestList;
  final List<OcspExtension> extensions;
  final Uint8List? signatureDer;
  final Uint8List raw;

  OcspRequest({
    this.version = 1,
    required List<OcspCertId> requestList,
    List<OcspExtension> extensions = const [],
    this.signatureDer,
    required List<int> raw,
  })  : requestList = List<OcspCertId>.unmodifiable(requestList),
        extensions = List<OcspExtension>.unmodifiable(extensions),
        raw = Uint8List.fromList(raw);

  static OcspRequest parse(List<int> derBytes) {
    final top = decodeDer(derBytes);
    if (top.tag != 0x30) {
      throw const FormatException('OCSPRequest is not a SEQUENCE');
    }
    final r = top.reader;
    final tbsEl = r.readElement();
    if (tbsEl.tag != 0x30) {
      throw const FormatException('OCSP TBSRequest is not a SEQUENCE');
    }
    Uint8List? signatureDer;
    if (!r.isDone) {
      final sigEl = r.readElement();
      if (sigEl.tag != 0xa0) {
        throw const FormatException(
            'OCSPRequest optionalSignature must be [0] EXPLICIT');
      }
      signatureDer = Uint8List.fromList(sigEl.raw);
    }
    r.expectDone();

    final tr = tbsEl.reader;
    var version = 1;
    if (tr.peekTag == 0xa0) {
      final vEl = tr.readElement();
      final vr = vEl.reader;
      final inner = vr.readElement();
      version = decodeAsn1Integer(inner).toInt();
      vr.expectDone();
    }
    if (tr.peekTag == 0xa1) {
      // requestorName GeneralName (not needed for validation).
      tr.readElement();
    }
    final listEl = tr.readElement();
    if (listEl.tag != 0x30) {
      throw const FormatException('OCSP requestList is not a SEQUENCE');
    }
    final listReader = listEl.reader;
    final requestList = <OcspCertId>[];
    while (!listReader.isDone) {
      final reqEl = listReader.readElement();
      if (reqEl.tag != 0x30) {
        throw const FormatException('OCSP Request is not a SEQUENCE');
      }
      final rr = reqEl.reader;
      final certIdEl = rr.readElement();
      requestList.add(OcspCertId.parse(certIdEl));
      if (!rr.isDone) {
        final extWrapper = rr.readElement();
        if (extWrapper.tag != 0xa0) {
          throw const FormatException(
              'OCSP singleRequestExtensions must be [0] EXPLICIT');
        }
        // Optional extensions are validated but not retained per-request.
      }
      rr.expectDone();
    }
    final extensions = <OcspExtension>[];
    if (!tr.isDone) {
      final extEl = tr.readElement();
      if (extEl.tag != 0xa2) {
        throw const FormatException(
            'OCSP requestExtensions must be [2] EXPLICIT');
      }
      final er = extEl.reader;
      extensions.addAll(_parseExtensionsElement(er.readElement()));
      er.expectDone();
    }
    tr.expectDone();
    return OcspRequest(
      version: version,
      requestList: requestList,
      extensions: extensions,
      signatureDer: signatureDer,
      raw: derBytes,
    );
  }

  /// Builds a DER-encoded OCSPRequest for [certIds] with an optional nonce.
  static Uint8List build(
    List<OcspCertId> certIds, {
    int version = 1,
    List<int>? nonce,
  }) {
    if (certIds.isEmpty) {
      throw ArgumentError.value(certIds, 'certIds', 'must not be empty');
    }
    final requests = <List<int>>[];
    for (final certId in certIds) {
      requests.add(encodeAsn1Sequence([certId.toDer()]));
    }
    final requestList = encodeAsn1Sequence(requests);
    final extensions = <OcspExtension>[];
    if (nonce != null) {
      extensions.add(OcspExtension(
        oid: oidOcspNonce,
        value: encodeAsn1OctetString(nonce),
      ));
    }
    final tbsParts = <List<int>>[
      if (version != 1)
        encodeAsn1Explicit(0, encodeAsn1Integer(BigInt.from(version))),
      requestList,
      if (extensions.isNotEmpty)
        encodeAsn1Explicit(
          2,
          encodeAsn1Sequence(extensions.map((e) => e.toDer())),
        ),
    ];
    final tbsRequest = encodeAsn1Sequence(tbsParts);
    return encodeAsn1Sequence([tbsRequest]);
  }

  Uint8List? get nonce {
    for (final ext in extensions) {
      if (ext.oid == oidOcspNonce) {
        // Nonce is OCTET STRING wrapped in extension OCTET STRING.
        try {
          final el = decodeDer(ext.value);
          if (el.tag == 0x04) return Uint8List.fromList(el.value);
        } catch (_) {
          // Some peers carry raw nonce bytes without the inner OCTET STRING.
          return Uint8List.fromList(ext.value);
        }
        return Uint8List.fromList(ext.value);
      }
    }
    return null;
  }
}

enum OcspCertificateStatus { good, revoked, unknown }

class OcspSingleResponse {
  final OcspCertId certId;
  final OcspCertificateStatus status;
  final DateTime? revocationTime;
  final int? revocationReason;
  final DateTime thisUpdate;
  final DateTime? nextUpdate;
  final List<OcspExtension> extensions;

  OcspSingleResponse({
    required this.certId,
    required this.status,
    this.revocationTime,
    this.revocationReason,
    required this.thisUpdate,
    this.nextUpdate,
    List<OcspExtension> extensions = const [],
  }) : extensions = List<OcspExtension>.unmodifiable(extensions);

  static OcspSingleResponse parse(Asn1Element element) {
    if (element.tag != 0x30) {
      throw const FormatException('OCSP SingleResponse is not a SEQUENCE');
    }
    final r = element.reader;
    final certIdEl = r.readElement();
    final certId = OcspCertId.parse(certIdEl);

    final statusEl = r.readElement();
    final statusTag = statusEl.tag & 0x1f;
    OcspCertificateStatus status;
    DateTime? revocationTime;
    int? revocationReason;
    if (statusTag == 0) {
      if (statusEl.value.isNotEmpty) {
        throw const FormatException('OCSP good status must be NULL');
      }
      status = OcspCertificateStatus.good;
    } else if (statusTag == 1) {
      status = OcspCertificateStatus.revoked;
      final rr = statusEl.reader;
      final timeEl = rr.readElement();
      revocationTime = decodeAsn1Time(timeEl);
      if (!rr.isDone) {
        final reasonWrapper = rr.readElement();
        if (reasonWrapper.tag != 0xa0) {
          throw const FormatException(
              'OCSP revocationReason must be [0] EXPLICIT');
        }
        final wr = reasonWrapper.reader;
        final reasonEl = wr.readElement();
        if (reasonEl.tag != 0x0a || reasonEl.value.isEmpty) {
          throw const FormatException('OCSP revocationReason is not ENUMERATED');
        }
        revocationReason = reasonEl.value.first;
        wr.expectDone();
      }
      rr.expectDone();
    } else if (statusTag == 2) {
      if (statusEl.value.isNotEmpty) {
        throw const FormatException('OCSP unknown status must be NULL');
      }
      status = OcspCertificateStatus.unknown;
    } else {
      throw FormatException('Unknown OCSP certStatus tag: ${statusEl.tag}');
    }

    final thisUpdateEl = r.readElement();
    final thisUpdate = decodeAsn1Time(thisUpdateEl);
    DateTime? nextUpdate;
    if (r.peekTag == 0xa0) {
      final nextWrapper = r.readElement();
      final nr = nextWrapper.reader;
      nextUpdate = decodeAsn1Time(nr.readElement());
      nr.expectDone();
    }
    final extensions = <OcspExtension>[];
    if (!r.isDone) {
      final extWrapper = r.readElement();
      if (extWrapper.tag != 0xa1) {
        throw const FormatException(
            'OCSP singleExtensions must be [1] EXPLICIT');
      }
      final er = extWrapper.reader;
      extensions.addAll(_parseExtensionsElement(er.readElement()));
      er.expectDone();
    }
    r.expectDone();
    return OcspSingleResponse(
      certId: certId,
      status: status,
      revocationTime: revocationTime,
      revocationReason: revocationReason,
      thisUpdate: thisUpdate,
      nextUpdate: nextUpdate,
      extensions: extensions,
    );
  }
}

class OcspBasicResponse {
  final Uint8List tbsResponseData;
  final int version;
  final Uint8List? responderNameDer;
  final Uint8List? responderKeyHash;
  final DateTime producedAt;
  final List<OcspSingleResponse> responses;
  final List<OcspExtension> extensions;
  final String signatureAlgorithmOid;
  final String signatureAlgorithmName;
  final Uint8List signature;
  final List<X509Certificate> certificates;
  final Uint8List raw;

  OcspBasicResponse({
    required List<int> tbsResponseData,
    this.version = 1,
    this.responderNameDer,
    this.responderKeyHash,
    required this.producedAt,
    required List<OcspSingleResponse> responses,
    List<OcspExtension> extensions = const [],
    required this.signatureAlgorithmOid,
    required this.signatureAlgorithmName,
    required List<int> signature,
    List<X509Certificate> certificates = const [],
    required List<int> raw,
  })  : tbsResponseData = Uint8List.fromList(tbsResponseData),
        responses = List<OcspSingleResponse>.unmodifiable(responses),
        extensions = List<OcspExtension>.unmodifiable(extensions),
        signature = Uint8List.fromList(signature),
        certificates = List<X509Certificate>.unmodifiable(certificates),
        raw = Uint8List.fromList(raw);

  static OcspBasicResponse parse(List<int> derBytes) {
    final top = decodeDer(derBytes);
    if (top.tag != 0x30) {
      throw const FormatException('BasicOCSPResponse is not a SEQUENCE');
    }
    final r = top.reader;
    final tbsEl = r.readElement();
    if (tbsEl.tag != 0x30) {
      throw const FormatException('ResponseData is not a SEQUENCE');
    }
    final algEl = r.readElement();
    if (algEl.tag != 0x30) {
      throw const FormatException('OCSP signatureAlgorithm is not a SEQUENCE');
    }
    final ar = algEl.reader;
    final algOidEl = ar.readElement();
    if (algOidEl.tag != 0x06) {
      throw const FormatException('OCSP signatureAlgorithm OID missing');
    }
    final algOid = decodeAsn1Oid(algOidEl.value);
    if (!ar.isDone) {
      ar.readElement(); // optional parameters
    }
    ar.expectDone();
    final sigEl = r.readElement();
    if (sigEl.tag != 0x03 || sigEl.value.isEmpty) {
      throw const FormatException('OCSP signature is not a BIT STRING');
    }
    final signature = decodeAsn1BitString(sigEl);
    if (signature.isEmpty) {
      throw const FormatException('OCSP signature is empty');
    }
    final certificates = <X509Certificate>[];
    if (!r.isDone) {
      final certsWrapper = r.readElement();
      if (certsWrapper.tag != 0xa0) {
        throw const FormatException(
            'BasicOCSPResponse certs must be [0] EXPLICIT');
      }
      final wr = certsWrapper.reader;
      final seqEl = wr.readElement();
      if (seqEl.tag != 0x30) {
        throw const FormatException('OCSP certs is not a SEQUENCE');
      }
      final cr = seqEl.reader;
      while (!cr.isDone) {
        final certEl = cr.readElement();
        if (certEl.tag != 0x30) {
          throw const FormatException('OCSP certificate is not a SEQUENCE');
        }
        certificates.add(X509Certificate.parse(certEl.raw));
      }
      wr.expectDone();
    }
    r.expectDone();

    final tr = tbsEl.reader;
    var version = 1;
    if (tr.peekTag == 0xa0) {
      final vEl = tr.readElement();
      final vr = vEl.reader;
      final inner = vr.readElement();
      version = decodeAsn1Integer(inner).toInt();
      vr.expectDone();
    }
    final responderEl = tr.readElement();
    Uint8List? responderNameDer;
    Uint8List? responderKeyHash;
    if (responderEl.tag == 0xa1) {
      final rr = responderEl.reader;
      final nameEl = rr.readElement();
      if (nameEl.tag != 0x30) {
        throw const FormatException('OCSP responder byName is not a Name');
      }
      responderNameDer = Uint8List.fromList(nameEl.raw);
      rr.expectDone();
    } else if (responderEl.tag == 0xa2) {
      final rr = responderEl.reader;
      final keyHashEl = rr.readElement();
      if (keyHashEl.tag != 0x04) {
        throw const FormatException('OCSP responder byKey is not OCTET STRING');
      }
      responderKeyHash = Uint8List.fromList(keyHashEl.value);
      rr.expectDone();
    } else if (responderEl.tag == 0x82) {
      responderKeyHash = Uint8List.fromList(responderEl.value);
    } else {
      throw const FormatException(
          'OCSP ResponderID must be byName [1] or byKey [2]');
    }
    final producedAt = decodeAsn1Time(tr.readElement());
    final responsesEl = tr.readElement();
    if (responsesEl.tag != 0x30) {
      throw const FormatException('OCSP responses is not a SEQUENCE');
    }
    final rr = responsesEl.reader;
    final responses = <OcspSingleResponse>[];
    while (!rr.isDone) {
      responses.add(OcspSingleResponse.parse(rr.readElement()));
    }
    final extensions = <OcspExtension>[];
    if (!tr.isDone) {
      final extWrapper = tr.readElement();
      if (extWrapper.tag != 0xa1) {
        throw const FormatException(
            'OCSP responseExtensions must be [1] EXPLICIT');
      }
      final er = extWrapper.reader;
      extensions.addAll(_parseExtensionsElement(er.readElement()));
      er.expectDone();
    }
    tr.expectDone();

    return OcspBasicResponse(
      tbsResponseData: tbsEl.raw,
      version: version,
      responderNameDer: responderNameDer,
      responderKeyHash: responderKeyHash,
      producedAt: producedAt,
      responses: responses,
      extensions: extensions,
      signatureAlgorithmOid: algOid,
      signatureAlgorithmName: algOid,
      signature: signature,
      certificates: certificates,
      raw: derBytes,
    );
  }

  /// Returns the certificate from this response (or [issuer]) that produced a
  /// cryptographically valid signature over the ResponseData, or null.
  X509Certificate? verifyAndGetSigner({X509Certificate? issuer}) {
    final candidates = certificates.isNotEmpty
        ? certificates
        : (issuer == null ? const <X509Certificate>[] : <X509Certificate>[issuer]);
    for (final cert in candidates) {
      if (responderKeyHash != null) {
        final hash = sha1(cert.subjectPublicKey);
        if (!_bytesEqual(hash, responderKeyHash!)) continue;
      }
      if (responderNameDer != null) {
        if (!_bytesEqual(cert.subject.raw, responderNameDer!)) continue;
      }
      if (verifyX509Signature(
        cert.publicKey,
        signatureAlgorithmOid,
        tbsResponseData,
        signature,
      )) {
        return cert;
      }
    }
    return null;
  }

  bool verifySignature({X509Certificate? issuer}) =>
      verifyAndGetSigner(issuer: issuer) != null;
}

class OcspResponse {
  final int status;
  final String statusName;
  final OcspBasicResponse? basicResponse;
  final Uint8List raw;

  OcspResponse({
    required this.status,
    required this.statusName,
    this.basicResponse,
    required List<int> raw,
  }) : raw = Uint8List.fromList(raw);

  static String statusNameFor(int status) {
    switch (status) {
      case 0:
        return 'successful';
      case 1:
        return 'malformedRequest';
      case 2:
        return 'internalError';
      case 3:
        return 'tryLater';
      case 5:
        return 'sigRequired';
      case 6:
        return 'unauthorized';
      default:
        return 'unknown($status)';
    }
  }

  static OcspResponse parse(List<int> derBytes) {
    final top = decodeDer(derBytes);
    if (top.tag != 0x30) {
      throw const FormatException('OCSPResponse is not a SEQUENCE');
    }
    final r = top.reader;
    final statusEl = r.readElement();
    if (statusEl.tag != 0x0a || statusEl.value.isEmpty) {
      throw const FormatException('OCSP responseStatus is not ENUMERATED');
    }
    if (statusEl.value.length != 1) {
      throw const FormatException('OCSP responseStatus is malformed');
    }
    final status = statusEl.value[0];
    OcspBasicResponse? basic;
    if (!r.isDone) {
      final rbWrapper = r.readElement();
      if (rbWrapper.tag != 0xa0) {
        throw const FormatException(
            'OCSP responseBytes must be [0] EXPLICIT');
      }
      final wr = rbWrapper.reader;
      final rbSeqEl = wr.readElement();
      if (rbSeqEl.tag != 0x30) {
        throw const FormatException('OCSP ResponseBytes is not a SEQUENCE');
      }
      final br = rbSeqEl.reader;
      final typeEl = br.readElement();
      if (typeEl.tag != 0x06) {
        throw const FormatException('OCSP responseType OID missing');
      }
      final responseType = decodeAsn1Oid(typeEl.value);
      final responseEl = br.readElement();
      if (responseEl.tag != 0x04) {
        throw const FormatException(
            'OCSP response OCTET STRING missing');
      }
      br.expectDone();
      wr.expectDone();
      if (responseType == oidOcspBasic) {
        basic = OcspBasicResponse.parse(responseEl.value);
      } else {
        throw FormatException(
            'Unsupported OCSP responseType OID: $responseType');
      }
    }
    r.expectDone();
    if (status == 0 && basic == null) {
      throw const FormatException(
          'Successful OCSPResponse is missing BasicOCSPResponse');
    }
    return OcspResponse(
      status: status,
      statusName: statusNameFor(status),
      basicResponse: basic,
      raw: derBytes,
    );
  }

  bool verifySignature({X509Certificate? issuer}) =>
      basicResponse?.verifySignature(issuer: issuer) ?? false;

  bool verifySignerAuthorized({
    X509Certificate? signer,
    required X509Certificate issuer,
    DateTime? at,
  }) {
    if (signer == null) return false;
    if (_bytesEqual(signer.der, issuer.der)) return true;
    final time = (at ?? DateTime.now()).toUtc();
    if (!signer.isValidAt(time)) return false;
    // Delegated responders must carry id-kp-OCSPSigning (RFC 6960 §4.2.2.2).
    if (!signer.extendedKeyUsage.contains(oidOcspSigning)) return false;
    return signer.verifySignatureBy(issuer);
  }

  /// Validates this OCSP response for [certificate] under [issuer].
  ///
  /// Checks response status, CertID matching (issuer name/key hash + serial),
  /// signature over ResponseData by an authorized responder, freshness windows
  /// and revocation status. Never throws for protocol/validation failures;
  /// inspect [OcspValidationResult.errors] and [OcspValidationResult.isValid].
  OcspValidationResult validate({
    required X509Certificate issuer,
    required X509Certificate certificate,
    DateTime? now,
    Duration maxClockSkew = const Duration(minutes: 5),
    bool requireNextUpdate = false,
  }) {
    final errors = <String>[];
    if (status != 0) {
      errors.add('OCSP response status is $statusName ($status)');
      return OcspValidationResult(
        status: null,
        signatureValid: false,
        signerAuthorized: false,
        certIdMatches: false,
        timeValid: false,
        errors: errors,
      );
    }
    final basic = basicResponse;
    if (basic == null) {
      errors.add('Missing BasicOCSPResponse');
      return OcspValidationResult(
        status: null,
        signatureValid: false,
        signerAuthorized: false,
        certIdMatches: false,
        timeValid: false,
        errors: errors,
      );
    }
    final signer = basic.verifyAndGetSigner(issuer: issuer);
    final signatureValid = signer != null;
    if (!signatureValid) {
      errors.add('OCSP response signature verification failed');
    }
    final signerAuthorized = signer != null &&
        verifySignerAuthorized(
          signer: signer,
          issuer: issuer,
          at: now,
        );
    if (signatureValid && !signerAuthorized) {
      errors.add('OCSP responder certificate is not authorized by issuer');
    }

    OcspSingleResponse? match;
    for (final response in basic.responses) {
      if (response.certId.matchesIssuer(issuer) &&
          response.certId.matchesCertificate(certificate)) {
        match = response;
        break;
      }
    }
    final certIdMatches = match != null;
    if (!certIdMatches) {
      errors.add('No OCSP SingleResponse matches certificate/issuer CertID');
    }
    final time = (now ?? DateTime.now()).toUtc();
    var timeValid = true;
    if (match != null) {
      if (match.thisUpdate.isAfter(time.add(maxClockSkew))) {
        timeValid = false;
        errors.add('OCSP thisUpdate is in the future');
      }
      if (match.nextUpdate != null) {
        if (match.nextUpdate!.isBefore(time.subtract(maxClockSkew))) {
          timeValid = false;
          errors.add('OCSP nextUpdate has expired');
        }
      } else if (requireNextUpdate) {
        timeValid = false;
        errors.add('OCSP response is missing nextUpdate');
      }
    }
    if (basic.producedAt.isAfter(time.add(maxClockSkew))) {
      timeValid = false;
      errors.add('OCSP producedAt is in the future');
    }
    return OcspValidationResult(
      status: match?.status,
      signatureValid: signatureValid,
      signerAuthorized: signerAuthorized,
      certIdMatches: certIdMatches,
      timeValid: timeValid,
      revocationTime: match?.revocationTime,
      revocationReason: match?.revocationReason,
      thisUpdate: match?.thisUpdate,
      nextUpdate: match?.nextUpdate,
      singleResponse: match,
      errors: errors,
    );
  }
}

class OcspValidationResult {
  final OcspCertificateStatus? status;
  final bool signatureValid;
  final bool signerAuthorized;
  final bool certIdMatches;
  final bool timeValid;
  final DateTime? revocationTime;
  final int? revocationReason;
  final DateTime? thisUpdate;
  final DateTime? nextUpdate;
  final OcspSingleResponse? singleResponse;
  final List<String> errors;

  OcspValidationResult({
    required this.status,
    required this.signatureValid,
    required this.signerAuthorized,
    required this.certIdMatches,
    required this.timeValid,
    this.revocationTime,
    this.revocationReason,
    this.thisUpdate,
    this.nextUpdate,
    this.singleResponse,
    List<String> errors = const [],
  }) : errors = List<String>.unmodifiable(errors);

  bool get isValid =>
      errors.isEmpty &&
      signatureValid &&
      signerAuthorized &&
      certIdMatches &&
      timeValid &&
      status == OcspCertificateStatus.good;

  bool get isRevoked =>
      signatureValid &&
      signerAuthorized &&
      certIdMatches &&
      status == OcspCertificateStatus.revoked;

  String get statusName => status?.name ?? 'none';

  @override
  String toString() =>
      'OcspValidationResult(status=$statusName, sig=$signatureValid, '
      'authorized=$signerAuthorized, certId=$certIdMatches, '
      'time=$timeValid, errors=$errors)';
}
