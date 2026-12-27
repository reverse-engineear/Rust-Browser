# HTTP/3 + QUIC v1 (pure Dart)

This stack implements a self-contained, dependency-free HTTP/3 client for the
Flutter shell:

| File | Contents |
| --- | --- |
| `app/lib/net/http3/quic_crypto.dart` | SHA-256, HMAC-SHA-256, HKDF / HKDF-Expand-Label, AES-128 (ECB block), AES-128-GCM, AES header-protection mask, ChaCha20, Poly1305, ChaCha20-Poly1305, ChaCha20 header-protection mask, constant-time compare |
| `app/lib/net/http3/quic_packet.dart` | QUIC v1 varints, connection IDs, long/short headers, packet-number encode/decode, Initial secrets + keys, packet protection + header protection, Retry integrity tag, version negotiation, QUIC frames |
| `app/lib/net/http3/qpack.dart` | QPACK RFC 9204 static table (0..99), prefixed integers, field-section prefix, indexed/literal field lines (incl. never-index and Huffman via RFC 7541 table), strict decoder errors |
| `app/lib/net/http3/http3_frames.dart` | HTTP/3 frame codec/parser, SETTINGS codec, stream types, error codes, request/response header validation |
| `app/lib/net/http3/quic_connection.dart` | QUIC connection state machine over abstract datagrams, real UDP transport (`RawDatagramSocket`), loopback transport, stream reassembly/send chunking, ACK generation/processing, congestion control, Initial + Handshake packet protection, CRYPTO/STREAM send tracking with ACK-based loss detection and PTO retransmission timers/`poll()`, RFC 9001 1-RTT key updates (Key Phase bit + `quic ku` secret derivation), pluggable handshake provider |
| `app/lib/net/http3/http3_client.dart` | `Http3Client`: control/QPACK streams, SETTINGS exchange, request/response over bidirectional streams, informational responses, trailers, timeouts/cancellation, request event-loop `poll()` integration, `initiateKeyUpdate()`, optional `serverName` override for Alt-Svc connections |
| `app/lib/net/http3/alt_svc_h3.dart` | `AltSvcH3Cache`: RFC 7838 `Alt-Svc: h3="host:port"` parsing, `ma` expiry, `clear`, in-memory cache snapshot, `chooseProtocol(uri, altSvc)` routing |
| `app/lib/net/http3/tls13_client.dart` | Pure-Dart TLS 1.3 client handshake (RFC 8446) for QUIC (RFC 9001): X25519 RFC 7748, key schedule, transcript SHA-256, Finished MAC, ClientHello/ServerHello/EncryptedExtensions/Certificate/CertificateVerify/Finished, QUIC transport parameters, TLS record cipher helpers, pluggable certificate/signature verifiers with built-in default, `Tls13QuicHandshakeProvider`/`Tls13QuicHandshakeSession` |
| `app/lib/net/http3/certificate_verifier.dart` | Pure-Dart DER reader + X.509 parser (version, serial, signature OID/algorithm, issuer/subject, validity, RSA/ECDSA P-256/P-384/Ed25519 SPKI, basicConstraints/pathLen, keyUsage, extKeyUsage, SAN DNS/IP, SKI/AKI), SHA-384/SHA-512, RSA PKCS#1 v1.5 (SHA-256/384/512), RSA-PSS SHA-256, ECDSA P-256/P-384, Ed25519, `X509TrustStore` (system PEM bundle or injected roots), chain building and hostname checks, `TlsCertificateVerifier`/`SystemCertificateVerifier` |
| `app/lib/net/http3/http3_route_manager.dart` | `Http3RouteManager` (Alt-Svc h3 cache + persisted failure backoff + routing decisions), `Http3RouteClient` abstraction (with `isClosed` for pooling) and default UDP/loopback client factory for PageLoader/tests |
| `app/lib/net/page_loader.dart` | PageLoader HTTP/3 opt-in routing: parses `Alt-Svc` headers into both caches, routes eligible direct HTTPS requests over `Http3Client` when enabled + provider supplied, cookies/headers/body handling, bounded keep-alive pool reusing established h3 route clients, fallback to HTTP/2/HTTP/1.1 on h3 failure with per-origin backoff |
| `app/test/http3_quic_test.dart` | Crypto/QUIC/QPACK/HTTP3/Alt-Svc unit vectors, fake-handshake end-to-end tests (in-memory + real UDP loopback), dropped-packet PTO retransmission/timeout tests, bidirectional key-update tests |
| `app/test/http3_tls_integration_test.dart` | X25519 RFC 7748 vectors, TLS key schedule/transcript/Finished known answers, ClientHello parse, transport parameter validation, deterministic mock TLS 1.3 peer handshake, OpenSSL-generated RSA/ECDSA/Ed25519 X.509 chain and CertificateVerify verification tests (positive/negative), real-certificate TLS 1.3 handshake + HTTP/3 loopback exchange, RouteManager and PageLoader Alt-Svc routing/fallback/pooling tests |

No external pub packages are used.

## What is real end-to-end

- **Crypto primitives** are real implementations checked against NIST/RFC
  vectors: SHA-256, HMAC-SHA-256, HKDF RFC 5869 test case 1, AES-128 FIPS-197,
  AES-128-GCM NIST cases, ChaCha20/Poly1305/ChaCha20-Poly1305 RFC 8439 vectors,
  and X25519 scalar multiplication / Diffie-Hellman RFC 7748 Section 5.2/6.1
  vectors (plus RFC 8448 zero-PSK Early Secret and derived secret). SHA-384 and
  SHA-512 (including empty-message and "abc" NIST vectors) power certificate
  ECDSA-P384 and Ed25519 verification.
- **QUIC v1 packet layer** matches RFC 9001 Appendix A known values for Initial
  secrets/keys/IV/HP keys and the Retry integrity tag. Long/short packet
  protection and header protection are exercised for AES-128-GCM and
  ChaCha20-Poly1305. Handshake packets are protected/decrypted with client and
  server handshake traffic keys as soon as the TLS provider derives them from
  ServerHello; CRYPTO frames are reassembled per encryption level.
- **TLS 1.3 client handshake** (`tls13_client.dart`):
  - X25519 key generation/shared secret (pure Dart BigInt field arithmetic).
  - RFC 8446 key schedule: early/handshake/master secrets, client/server
    handshake traffic secrets, application traffic secrets, finished keys,
    traffic key/IV derivation, transcript SHA-256.
  - ClientHello with SNI, ALPN (`h3`), `supported_versions` TLS 1.3,
    `supported_groups` X25519, `signature_algorithms`, X25519 `key_share`, and
    the `quic_transport_parameters` extension (client parameters include
    initial source CID and flow-control/stream limits).
  - ServerHello, EncryptedExtensions, Certificate, CertificateVerify and
    Finished parsing; transcript checks; server Finished MAC verification;
    client Finished generation; ALPN negotiation validation.
  - QUIC transport parameters encode/parse with basic RFC 9000 validation
    (duplicate rejection, server ODCID/ISCID requirements, client forbidden
    params, min UDP payload size, ack delay bounds, active CID limit,
    ODCID match against the client's original DCID), mapping to peer flow
    control limits.
  - TLS 1.3 record protection (`Tls13RecordCipher`, `Tls13RecordReader`) for
    handshake/application data levels (AES-128-GCM and ChaCha20-Poly1305),
    sequence numbers, inner content type and tamper rejection. QUIC mode skips
    the TLS record layer as required by RFC 9001 and carries raw handshake
    messages in CRYPTO frames.
  - CertificateVerify signed content uses the TLS 1.3 server context string
    (`64 * 0x20 || "TLS 1.3, server CertificateVerify" || 0x00 ||
    transcript_hash`) and is passed to the signature verifier hook.
  - `Tls13QuicHandshakeProvider` returns `QuicHandshakeResult` with ALPN,
    application traffic secrets and peer flow-control limits, and exposes
    handshake traffic keys to `QuicConnection` for Handshake packet
    protection.
- **Built-in pure-Dart X.509 / certificate verification**:
  - `certificate_verifier.dart` parses DER X.509 certificates (v1/v3) with
    explicit bounds checks: version, serial, signature algorithm OID, issuer
    and subject names, UTCTime/GeneralizedTime validity, SubjectPublicKeyInfo
    (RSA modulus/exponent, ECDSA P-256/P-384 uncompressed point, Ed25519 raw
    key), and extensions basicConstraints (CA flag + pathLen), keyUsage,
    extKeyUsage (serverAuth check), subjectAltName DNS/IP, SKI and AKI.
    Certificates without SAN fail hostname verification (CN fallback is not
    used for TLS server identity).
  - Signature verification: RSA PKCS#1 v1.5 with SHA-256/384/512, RSA-PSS
    RSAE with SHA-256 (MGF1), ECDSA P-256 (and P-384) with SHA-256/384/512
    using BigInt curve point arithmetic, and Ed25519 (RFC 8032) using BigInt
    Edwards curve arithmetic. The same primitives verify both X.509
    certificate chain signatures and TLS 1.3 CertificateVerify signatures
    (schemes `ecdsa_secp256r1_sha256`, `rsa_pss_rsae_sha256`,
    `rsa_pkcs1_sha256`, `ed25519`).
  - `X509TrustStore` loads PEM roots (default
    `/etc/ssl/certs/ca-certificates.crt`) or injected certificate DER/roots.
  - `TlsCertificateVerifier` / `SystemCertificateVerifier` validates SAN DNS
    (single left-most wildcard label only) or IP addresses, certificate
    validity windows with injectable clock and skew, leaf keyUsage
    (`digitalSignature`) and extKeyUsage (`serverAuth` or
    `anyExtendedKeyUsage`), issuer/AKI-SKI matching, issuer CA
    basicConstraints + `keyCertSign` + pathLenConstraint, signature checks,
    maximum chain depth and trust-anchor DER matching. Any failure throws
    `Tls13CertificateException` (fail closed); malformed DER, missing
    intermediate, wrong CA, expired cert, wrong host, wrong EKU and tampered
    signatures are rejected.
  - `Tls13QuicHandshakeProvider()` wires `SystemCertificateVerifier` as the
    default `certificateVerifier` (and default handlers for
    `certificateValidator` / `signatureVerifier`). Callers can inject a
    custom `TlsCertificateVerifier`/roots, supply explicit callbacks, or pass
    `enableBuiltInVerification: false` to restore fail-closed rejection.
    `Tls13QuicHandshakeProvider.insecure(...)` remains explicit test-only and
    skips certificate/CertificateVerify verification (Finished MAC and
    transcript checks are always enforced).
- **QUIC connection reliability**:
  - Ack-eliciting sends record their retransmittable frames (CRYPTO, STREAM,
    PING, flow-control/control frames). ACKs remove acknowledged packets from
    the unacked set; packets below `largestAcked - 3` are declared lost and
    their frames are requeued/resent with new packet numbers.
  - PTO loss recovery: `QuicTransportConfig.ptoBaseDelay` (default 200 ms) and
    `maxPtoDelay` (default 2 s) drive an exponential-backoff PTO timer. On
    timeout (or manual `connection.poll()`), unacknowledged packets in
    Initial/Handshake/1-RTT are retransmitted. Initial/Handshake spaces are
    discarded when 1-RTT keys are installed. `Http3Client.send` runs a
    periodic event-loop `poll()` while awaiting a response.
  - Key update (RFC 9001 Section 6): `QuicConnection.initiateKeyUpdate()` /
    `Http3Client.initiateKeyUpdate()` derive the next application traffic
    secret with `HKDF-Expand-Label(secret, "quic ku", "", 32)`, install new
    key/IV/HP keys, toggle the local Key Phase bit and send an ack-eliciting
    PING. Incoming short-header packets are tried with the current, next and
    previous receive keys; a successful packet with the next key phase
    updates the receive secret/protection and retains the previous key for
    in-flight packets. Note: RFC 9000/9001 has no wire `KEY_UPDATE` frame;
    key updates are signalled solely by the Key Phase bit on 1-RTT packets.
- **QUIC connection layer** exchanges real Initial packets padded to 1200
  bytes, ServerHello/Initial and encrypted Handshake flights, client Finished,
  installs 1-RTT AES-GCM/ChaCha20-Poly1305 short packets from application
  secrets, opens streams, chunks `STREAM` frames, reassembles out-of-order
  streams, honors flow control, acknowledges ack-eliciting packets and handles
  ACKs with a simple NewReno-like controller.
- **QPACK** matches the RFC 9204 Appendix B.1 request example and rejects
  dynamic-table references (capacity 0 advertised).
- **HTTP/3 client** performs control/QPACK streams, SETTINGS, request/response
  streams, 1xx/trailers, unknown extensions, body/section limits and timeout
  cancellation.
- **Alt-Svc h3** parsing/cache/expiry/clear, persisted `alt_svc_h3.json` route
  cache and failure backoff in `Http3RouteManager`. PageLoader parses `Alt-Svc`
  on HTTP/1.1/2/3 responses into both the legacy `AltSvcCache` and the h3 route
  manager. When `PageLoader.http3Enabled = true` and
  `PageLoader.http3HandshakeProvider` is set, direct HTTPS requests with a
  live h3 alternative are sent via `Http3Client` (custom `serverName` is the
  origin host while UDP connects to the Alt-Svc authority), with the normal
  PageLoader cookie/UA/Accept-Language/Referer/body handling and CSP/mixed
  content checks happening before `_request`. Established h3 route clients are
  kept in a bounded LRU keep-alive pool (`PageLoader._http3ClientPool`, max 4)
  keyed by connect URI, origin, body limit, factory and handshake provider;
  failed clients are evicted/closed, and `PageLoader.closeHttpClients()` /
  `clearHttp3ConnectionPool()` close pooled clients. H3 failures mark a 30s per-origin backoff and fall back to the
  existing HTTP/2 or HTTP/1.1 path; proxies/SOCKS and plain `http://` never
  route to h3. `Alt-Svc: clear` and expiry remove routes.
  `ProtocolCapabilities.http3Supported` remains false in
  `lib/net/protocol_capabilities.dart` (outside this task's owned file scope;
  PageLoader h3 is an explicit opt-in and the capability flag can be set when
  that file is next touched).

## Handshake / verification limitations (honest scope)

- The built-in verifier covers the common Web PKI algorithms listed above
  (RSA PKCS#1 SHA-256/384/512, RSA-PSS RSAE SHA-256, ECDSA P-256/P-384,
  Ed25519). It does **not** implement RSA-PSS-signed X.509 certificates
  (OID `1.2.840.113549.1.1.10` with parameters), DSA, EC P-521, Ed448, SHA-1
  certificate signatures, name constraints, policy constraints,
  CRL/OCSP revocation checking or certificate transparency; unknown critical
  extensions are parsed/stored but not enforced beyond the listed extensions.
  Unsupported algorithms fail closed (signature verification returns false).
  System trust loading parses the Debian/Ubuntu PEM bundle
  `/etc/ssl/certs/ca-certificates.crt`; per-directory hashed CA layouts are
  not scanned automatically, though any PEM path or root list can be injected.
- The deterministic handshake tests use a mock TLS 1.3 peer built from the same
  primitives, with OpenSSL-generated CA/leaf certificates and real OpenSSL
  CertificateVerify signatures (guarded to skip when the `openssl` CLI is not
  available). No live external HTTP/3 server or `openssl s_server`
  interoperability test is included.
- No TLS 1.3 PSK/resumption/0-RTT/early data, no HelloRetryRequest, no
  post-handshake NewSessionTicket handling, no QUIC v2. Only X25519 key
  exchange and TLS_AES_128_GCM_SHA256 / TLS_CHACHA20_POLY1305_SHA256 are
  supported.
- No certificate compression, OCSP/CRL or connection migration. PageLoader
  pools one `Http3Client` per route (bounded LRU) and reuses it for sequential
  or concurrent requests; closed/failed clients are evicted.
- Loss recovery is a pragmatic subset: frame-level retransmission on PTO and
  packet-threshold ACK loss with exponential backoff, but no fine-grained RTT
  estimation, explicit per-range ACK loss timer, pacing, or stream retransmit
  priority. Connection-level failure/close still handles unrecoverable loss;
  PageLoader falls back to HTTP/2/1.1 after an h3 failure. Key update has no
  separate handshake-level key update and does not enforce a limit on
  consecutive peer updates (RFC permits treating them as `KEY_UPDATE_ERROR`).
- No connection migration/path validation, PMTU discovery, server push, or
  coalesced multiple long-header packets in one datagram. Handshake packets
  use one CRYPTO stream per level with simple contiguous reassembly.
- QPACK dynamic table insertion/eviction is not implemented (capacity 0).
- HTTP/3 request/response bodies are fully buffered in memory with a
  configurable `maxBodySize` (default 8 MiB in the client, PageLoader passes
  its per-request document/resource limit).
- `Http3Client` still has no built-in certificate metadata bridge to
  PageLoader's `TlsStateStore`; h3 TLS trust decisions live in the injected
  provider verifier. PageLoader h3 route/failure state is persisted in
  `alt_svc_h3.json` under the net cache directory (separate from legacy
  `alt_svc.json`).

## API sketch

```dart
import 'package:rust_browser/net/http3/http3_client.dart';
import 'package:rust_browser/net/http3/tls13_client.dart';
import 'package:rust_browser/net/http3/http3_route_manager.dart';
import 'package:rust_browser/net/page_loader.dart';

// 1. Default provider uses the built-in pure-Dart system trust verifier.
final provider = Tls13QuicHandshakeProvider();

// Or inject a custom root store / CA bundle for private PKI/tests:
final verifier = SystemCertificateVerifier(
  trustStore: X509TrustStore.fromPem(caBundlePem),
  // clock: () => fixedTime,
  // maxChainDepth: 8,
);
final customProvider =
    Tls13QuicHandshakeProvider(certificateVerifier: verifier);

// Provide explicit callbacks or disable built-in verification (fail closed):
final callbacksProvider = Tls13QuicHandshakeProvider(
  certificateValidator: (info) async { /* ... */ },
  signatureVerifier: (info) async { /* ... */ },
);
final failClosedProvider =
    Tls13QuicHandshakeProvider(enableBuiltInVerification: false);

final client = await Http3Client.connect(
  Uri.parse('https://example.com/'),
  handshakeProvider: provider,
);
try {
  final response = await client.get(Uri.parse('https://example.com/hello'));
  print('${response.statusCode} ${response.bodyText}');
  await client.initiateKeyUpdate();
} finally {
  await client.close();
}

// Direct verifier use:
final verifier2 = TlsCertificateVerifier(
  trustStore: X509TrustStore.system(),
);
final leaf = verifier2.validateChain('example.com', certificateChainDer);
final ok = verifier2.verifySignature(
  signatureScheme: Tls13Constants.signatureEcdsaSecp256r1Sha256,
  signature: cvSignature,
  signedContent: cvSignedContent,
  leafCertificateDer: leaf.der,
);

// 2. Opt-in PageLoader Alt-Svc h3 routing (direct UDP only, pooled keep-alive).
PageLoader.http3Enabled = true;
PageLoader.http3HandshakeProvider = provider;
final loaded = await PageLoader.fetch(engine, 'https://example.com/');
PageLoader.clearHttp3ConnectionPool(); // optional explicit pool cleanup

// 3. Alt-Svc routing helper directly:
final routes = Http3RouteManager();
routes.applyAltSvcHeader(
  Uri.parse('https://example.com/'),
  'h3="alt.example.com:8443"; ma=3600; persist=1',
);
final decision = routes.decide(
  Uri.parse('https://example.com/page'),
  enabled: true,
  direct: true,
  hasHandshakeProvider: true,
);
// decision.useHttp3 == true; decision.connectUri == https://alt.example.com:8443
// decision.serverName == 'example.com'
```

Tests can inject a custom `Http3RouteClientFactory` into
`PageLoader.http3ClientFactory` (for fake/loopback transports) and can use
`Tls13QuicHandshakeProvider.insecure(...)` for deterministic loopback tests.
For local fakes, inject any `QuicDatagramTransport` (including
`LoopbackQuicTransport.pair()`) and a `QuicHandshakeProvider` into
`Http3Client.withTransport` / `Http3Client.connect`. PTO timing can be tuned
with `QuicTransportConfig(ptoBaseDelay: ..., maxPtoDelay: ...)` for tests.

## Tests

Run targeted:

```bash
cd app
dart analyze lib/net/http3 lib/net/page_loader.dart \
  test/http3_tls_integration_test.dart test/http3_quic_test.dart
timeout -s KILL 300s flutter test \
  test/http3_quic_test.dart \
  test/http3_tls_integration_test.dart \
  test/page_loader_test.dart --no-pub
```

`http3_quic_test.dart` has 31 deterministic tests (28 original + PTO dropped
Initial/1-RTT retransmission, repeated-drop timeout/backoff, bidirectional
key update); `http3_tls_integration_test.dart` has 23 tests (14 original + 9
OpenSSL-PKI tests covering DER/X.509 parsing, chain building/hostname/IP/wildcard
matching, expiry/wrong-host/wrong-CA/wrong-EKU/tampered-signature failures,
RSA PKCS#1/PSS + ECDSA P-256 + Ed25519 CertificateVerify verification, real
CertificateVerify TLS 1.3 mock handshakes, default `SystemCertificateVerifier`
wiring/fail-closed behavior, real-certificate QUIC/HTTP/3 loopback exchange and
PageLoader h3 client pooling); `page_loader_test.dart` adds the existing 4
PageLoader routing/cache tests. OpenSSL-dependent tests automatically skip
when the `openssl` CLI is unavailable.
