# WebRTC Transport Layer (ICE / DTLS / SRTP)

This directory contains a self-contained, pure-Dart WebRTC transport stack
(`app/lib/net/webrtc/`). It adds zero pub dependencies and does not import the
HTTP/3 or page-loader code; all cryptographic primitives it needs (SHA-1,
SHA-256, HMAC-SHA-1/256, MD5, CRC-32/CRC-32c, AES-128, AES-256, AES-CTR,
AES-CBC, AES-GCM/GHASH) live in `webrtc_crypto.dart`.

## Files

| File | Contents |
| --- | --- |
| `webrtc_crypto.dart` | SHA-1/SHA-256, HMAC-SHA1/HMAC-SHA256, MD5 (STUN long-term key), CRC-32 and CRC-32c, AES-128/AES-256 block ciphers, raw AES-CTR, AES-128-CBC encrypt/decrypt, AES-GCM authenticated encryption/decryption + GHASH (RFC 5116), constant-time compare, byte helpers |
| `stun.dart` | RFC 5389/8489 header + TLV codec, magic cookie and transaction ID, MESSAGE-INTEGRITY (HMAC-SHA1), FINGERPRINT (CRC-32 XOR `0x5354554e`), XOR-MAPPED/MAPPED/XOR-PEER/XOR-RELAYED addresses (IPv4/IPv6), USERNAME, PRIORITY, ICE-CONTROLLING/ICE-CONTROLLED, USE-CANDIDATE, ERROR-CODE, REALM/NONCE, binding request/indication/success/error builders, TURN Allocate / Refresh / CreatePermission / ChannelBind / Send / Data builders and Allocate response parsing, short-term and long-term credential key helpers |
| `ice.dart` | RFC 8445 candidate model (host/srflx/prflx/relay), priority and foundation formulas, SDP candidate parse/serialize, candidate-pair checklist with priority ordering and per-foundation frozen/waiting/in-progress/succeeded/failed states, controlling/controlled agent, short-term STUN connectivity checks, role-conflict 487, retransmission/timeout budget, regular nomination (USE-CANDIDATE), peer-reflexive and srflx learning, injectable `IceDatagramTransport` and real `RawDatagramSocket` loopback/UDP transport |
| `sdp.dart` | RFC 4566 parser/serializer for `v/o/s/t/c/m/a` lines, ICE attributes (`ice-ufrag`, `ice-pwd`, `fingerprint`, `candidate`, `mid`, `setup`), `a=use_srtp` profile names/MKI parse+serialize and offer/answer profile negotiation, direction attributes, `rtpmap`/`fmtp`/static codec catalog, offer/answer skeleton with codec payload mapping and direction negotiation |
| `srtp.dart` | RFC 3711 AES-CM PRF key derivation (labels 0x00–0x05, AES-128/AES-256, 96-bit AEAD salt zero-padded to the 112-bit KDF salt, optional key derivation rate), `AES_CM_128_HMAC_SHA1_80` (0x0001) AES-128-CTR + HMAC-SHA1-80, `AEAD_AES_128_GCM` (0x0007) and `AEAD_AES_256_GCM` (0x0008) per RFC 7714 (RTP/SRTCP GCM nonce formation, RTP-header and SRTCP header+ESRTCP AAD, 16-byte tag verify, replay), implicit index / ROC / `s_l` across wrap, sliding-window replay, SRTCP E-bit / 31-bit index / clear mode, optional MKI |
| `dtls_record.dart` | DTLS 1.2 13-byte record encode/decode (multiple records per datagram), handshake header fragmentation and out-of-order reassembly with conflict detection, minimal ClientHello / ServerHello / HelloVerifyRequest build+parse, `use_srtp` extension, HMAC cookie helper, `DtlsHandshakeProvider` interface, RFC 5705 exporter hook and DTLS-SRTP (`EXTRACTOR-dtls_srtp`) key splitting for CBC and GCM profiles |
| `dtls_crypto.dart` | TLS 1.2 PRF (P_SHA256), P-256 (secp256r1) Jacobian arithmetic / ECDH / ECDSA-SHA256 sign+verify (ASN.1 DER signatures), minimal self-signed X.509 ECDSA P-256 certificate builder/parser, RSA `rsaEncryption` public-key parser and PKCS#1 v1.5 SHA-256 certificate signature verification, SDP fingerprint formatting/verification, pluggable certificate verifiers (fail-closed default, SHA-256 fingerprint pinning, explicit insecure test opt-in) |
| `dtls_handshake.dart` | Full DTLS 1.2 handshake engine (`DtlsHandshakeEngine implements DtlsHandshakeProvider`): cookie round-trip, ECDHE P-256, ECDSA certificate signatures, optional client CertificateRequest/CertificateVerify, ChangeCipherSpec, Finished transcript PRF, RFC 7627 extended master secret, AES-128-GCM (explicit nonce + seq/type/version/length AAD) and AES-128-CBC + HMAC-SHA256/SHA1 record protection with epoch/sequence input, PKCS#7 padding, per-epoch replay windows, fragmentation, flight retransmission timers/timeout, alerts, application data records, RFC 5705 exporter, `use_srtp` GCM/CBC negotiation (GCM preferred, CBC fallback), handshake stats/peer certificate/fingerprint/selected cipher, plus `DtlsSession` and injectable `DtlsDatagramTransport`/`DtlsInMemoryTransport` |
| `sctp.dart` | Minimal SCTP (RFC 4960) + DCEP (RFC 8832) + WebRTC DataChannel: CRC-32c, common header and chunk padding, INIT/INIT_ACK (state cookie parameter)/COOKIE_ECHO/COOKIE_ACK, DATA with B/E fragmentation and TSN/SSN tracking, reassembly, SACK gap blocks, HEARTBEAT/HEARTBEAT_ACK, SHUTDOWN/SHUTDOWN_ACK/SHUTDOWN_COMPLETE, ABORT, minimal RE-CONFIG stream reset request/response, DCEP DATA_CHANNEL_OPEN/ACK codec (channel type, priority, reliability, label, protocol), `DataChannel` send/receive/open/close callbacks and message stream, `SctpAssociation` with peer rwnd + in-flight cap + SACK-driven send queue |
| `peer_connection.dart` | RTCPeerConnection-compatible core: signaling/connection state (`new` → `connecting` → `connected` → `disconnected`/`closed`), `createOffer`/`createAnswer` over SDP (including optional `use_srtp` profiles), `setLocalDescription`/`setRemoteDescription`, `addIceCandidate`, trickle callbacks, real ICE agent integration over UDP, optional DTLS provider hook over the nominated pair, `remoteFingerprint`/`remoteSrtpProfiles` exposure, SRTP session construction from exported DTLS-SRTP material, and `createDataChannel`/`onDataChannel` wired over DTLS application data + SCTP/DCEP |

## Protocol notes

- **STUN**: `StunMessage.decode` enforces exact length, magic cookie,
  MESSAGE-INTEGRITY over the header with the length adjusted to end at
  MESSAGE-INTEGRITY. IPv4 and IPv6 XOR addresses are supported.
- **ICE**: only UDP and a single component are used by `IceAgent`, and one
  host candidate is auto-created from the bound transport. The checklist
  unfreezes one pair per foundation and walks next pairs when a pair fails.
  Regular nomination is used: the controlling agent sends a second
  USE-CANDIDATE check for the best succeeded pair; the controlled agent
  nominates upon receiving an authenticated USE-CANDIDATE request.
- **TURN**: wire builders and Allocate response parsing are implemented, but
  `IceAgent` does not automatically allocate a relay or run TURN permission /
  channel refresh state machines.
- **SDP**: only the subset needed for WebRTC transport signaling is modeled;
  `b=`, `i=`, `u=`, `e=`, `p=`, `z=`, `k=`, `r=` lines are accepted and
  ignored. Offer/answer covers one codec per payload type and simple direction
  negotiation; it does not generate SSRC groups, simulcast, RTX/FEC, or
  BUNDLE transport interleaving logic. Supplying `PeerConnectionConfig.localFingerprint`
  (for example a generated `DtlsCertificate.fingerprintSha256`) puts a real
  certificate fingerprint into the offer/answer.
- **SRTP/SRTCP**: `AES_CM_128_HMAC_SHA1_80` (`0x0001`),
  `AEAD_AES_128_GCM` (`0x0007`) and `AEAD_AES_256_GCM` (`0x0008`) are
  implemented. AEAD uses RFC 7714 nonce/AAD rules and full 16-byte GCM tags;
  the 96-bit AEAD salt is zero-padded to 112 bits for the RFC 3711/6188 CTR
  KDF. AES-GCM encryption verifies the tag before releasing plaintext and
  shares the implicit ROC/ROC-inference and replay-window machinery with
  CBC. `f8` and `HMAC_SHA1_32` are not implemented. `DtlsHandshakeConfig`
  offers GCM profiles first and falls back to `0x0001`; `a=use_srtp` is
  parsed/serialized/negotiated by `sdp.dart` and emitted when
  `PeerConnectionConfig.srtpProfiles` is supplied.
- **DTLS 1.2**: `DtlsHandshakeEngine` implements a real cryptographic
  handshake and record layer:
  - HelloVerifyRequest stateless cookie round-trip (`DtlsCookie` HMAC-SHA1),
    ClientHello extensions (`use_srtp`, `extended_master_secret`,
    `renegotiation_info`, `signature_algorithms`, `supported_groups`,
    `ec_point_formats`), ServerHello/HelloVerifyRequest/ServerHelloDone.
  - ECDHE over P-256 with ephemeral key pairs, ServerKeyExchange ECDSA
    P-256/SHA-256 signature, X.509 Certificate message carrying a self-signed
    ECDSA P-256 certificate, optional CertificateRequest + client
    Certificate/CertificateVerify.
  - TLS 1.2 PRF-SHA256 master secret (RFC 7627 extended master secret when
    negotiated), key expansion, client/server Finished verify_data over the
    handshake transcript, ChangeCipherSpec, and record protection:
    `TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256` (`0xc02b`, preferred) with
    explicit 8-byte nonce, epoch/seq/type/version/length AAD and 16-byte tag;
    `TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA256` (`0xc023`) and
    `TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA` (`0xc009`) with explicit IV,
    HMAC-SHA256/SHA1 over epoch/48-bit sequence/header/length, PKCS#7
    padding and per-epoch replay windows. Server-side suite selection uses
    server preference order with GCM first and CBC fallback.
  - Handshake fragmentation/reassembly, duplicate-flight acknowledgement,
    flight retransmission timer with backoff and overall timeout, fatal
    alerts, per-connection stats, state/error/application-data callbacks and
    RFC 5705 `EXTRACTOR-dtls_srtp` exporter with profile-specific key/salt
    lengths (CBC 16+14, AES-128-GCM 16+12, AES-256-GCM 32+12).
  - `TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384` (`0xc02c`) and ECDHE_RSA
    suites (`0xc027`, `0xc013`, `0xc02f`) and RSA key exchange (`0x009c`)
    are recognized as constants but **not negotiated** (SHA-384 PRF and RSA
    signing are not implemented). RSA X.509 certificates (`rsaEncryption`)
    can be parsed and their PKCS#1 v1.5 SHA-256 self-signature verified;
    RSA key generation/signing is not implemented. There is no certificate
    chain/PKI path validation or validity-date check, no renegotiation, and
    no DTLS 1.3. Unknown/untrusted peer certificates are rejected by default
    (`DtlsRejectAllCertificateVerifier`); callers must supply a verifier
    such as `DtlsFingerprintCertificateVerifier` pinned to the remote SDP
    fingerprint (or explicitly opt into the test-only
    `DtlsInsecureAcceptAnyCertificateVerifier`).
  - `DtlsHandshakeProvider` remains the pluggable boundary; `PeerConnection`
    accepts a `DtlsHandshakeEngine` via `attachDtlsProvider` and must be given
    a local certificate and a verifier configured from the remote SDP
    fingerprint by the caller.
- **SCTP / DataChannel**: `sctp.dart` implements the subset needed for
  WebRTC data channels over DTLS application datagrams: CRC-32c, common
  header/chunk framing, INIT/INIT_ACK/COOKIE_ECHO/COOKIE_ACK, DATA
  fragmentation/reassembly, SACK gap blocks, HEARTBEAT/ACK, SHUTDOWN
  handshake, minimal RE-CONFIG stream reset for channel close, and DCEP
  OPEN/ACK. `SctpAssociation` tracks TSN/SSN, peer rwnd and a simple
  in-flight chunk cap with a SACK-driven send queue. `PeerConnection`
  `createDataChannel` works before or after DTLS completion; incoming DCEP
  channels surface via `onDataChannel`, and channels expose
  `onOpen`/`onMessage`/`onClose`, `send`/`sendString`/`sendBytes` and a
  `messages` stream. There is no full congestion control (cwnd/slow start),
  retransmission timer/fast retransmit, partial-reliability expiry, AUTH
  chunks, or stream scheduler.

## Not yet integrated

- No page JS / `RTCPeerConnection` bridge is wired to this Dart stack yet; the
  existing browser prelude's synthetic WebRTC API is unchanged.
- No capture, codec, RTP packetization/jitter buffer, media track, or
  audio/video rendering pipeline. Minimal SCTP/DataChannel messaging is wired
  through `PeerConnection` and DTLS application data, but there is no page-JS
  binding and no media-over-SRTP wiring in `PeerConnection` (callers construct
  `SrtpSession` via `createSrtpSession`).
- `PeerConnection` SDP fingerprints default to a deterministic placeholder
  (`sha-256` of fixed bytes) unless `PeerConnectionConfig.localFingerprint` is
  supplied; `remoteFingerprint` exposes the parsed remote SDP fingerprint, and
  verification happens in the attached DTLS engine's certificate verifier.
- ICE consent freshness / keepalive, ICE restart, multiple components/BUNDLE
  demultiplexing, TCP candidates, and TURN client allocation automation are
  not implemented. The shared UDP socket demultiplexes STUN vs non-STUN by the
  magic cookie in bytes 4..7; DTLS records and application data are passed to
  the `onNonStunDatagram` / provider hook.
- `PeerConnection` provides the DTLS hook, `createSrtpSession`, and
  `createDataChannel`. SRTP media encryption/decryption is still caller-driven
  (it does not automatically encrypt/decrypt media); DTLS application data is
  wired to SCTP data channels when a `DtlsHandshakeEngine` is attached.

## Tests

`app/test/webrtc_transport_test.dart` covers:

- SHA-1/HMAC-SHA1/MD5/CRC-32/AES-128 vectors and RFC 3711 B.2/B.3 SRTP
  keystream/key-derivation vectors
- STUN RFC 5769 header and XOR-MAPPED-ADDRESS byte vector, IPv4/IPv6 XOR
  codecs, MESSAGE-INTEGRITY/FINGERPRINT tamper rejection, ERROR-CODE,
  long-term key derivation, TURN Allocate/permission/channel/data builders
- ICE candidate priority/foundation formulas, SDP candidate roundtrip,
  pair-priority formula, checklist ordering and unfreezing
- SDP parse/serialize, codec extraction, malformed input rejection,
  direction negotiation and offer/answer negotiation
- SRTP protect/unprotect roundtrip, tamper/replay/wrong-key rejection,
  sequence rollover ROC, replay window behavior, SRTCP E-bit/index/clear mode,
  MKI placement
- DTLS record batching, fragmentation/reassembly (out-of-order + conflict
  rejection), hello messages, `use_srtp`, cookie verification, exporter
  splitting, fake `DtlsHandshakeProvider` peer
- Real UDP loopback STUN auth exchange, two `IceAgent`s reaching a nominated
  pair, and two `PeerConnection`s completing offer/answer/ICE, exchanging fake
  DTLS records, exporting SRTP keys over the nominated pair, then closing

`app/test/dtls_handshake_test.dart` covers:

- SHA-256/HMAC-SHA256 RFC vectors, AES-128 decrypt/AES-CBC NIST SP 800-38A
  vector, TLS 1.2 PRF, RFC 6979 P-256 public-key vector, ECDH agreement,
  ECDSA sign/verify tamper rejection, self-signed X.509 parse and verifiers
- AES-128-GCM/CBC DTLS record encrypt/decrypt, ciphertext/MAC/padding/tag
  tamper, wrong sequence/epoch/content-type/key rejection, replay window
  semantics
- Full in-memory two-peer DTLS 1.2 handshake with cookie roundtrip, extension
  negotiation, EMS, SRTP exporter key equality, encrypted application data,
  fragmentation, mutual CertificateRequest/CertificateVerify, retransmission
  recovery after a dropped flight, timeout failure, default fail-closed
  verifier, tampered ServerKeyExchange/Finished rejection, engine-level replay
  rejection and no-mutual-cipher failure
- `DtlsSession` over in-memory datagrams with SRTP keying, real UDP loopback
  `PeerConnection` DTLS+SRTP keying with SDP fingerprint verification on both
  peers, and fingerprint-mismatch rejection

`app/test/webrtc_profiles_test.dart` covers:

- AES-128/256 block vectors, NIST SP 800-38D GCM vector, RFC 7714 Section 16
  SRTP AEAD AES-128/256-GCM vectors, Section 17 SRTCP GCM encrypted and
  tagging-only vectors, RFC 6188 AES-256 CM PRF vector, DTLS-SRTP exporter
  key/salt split lengths, SrtpSession GCM RTP/SRTCP roundtrip, tamper, replay
  and MKI handling, profile ID/SDP name mapping
- DTLS AES-128-GCM record cipher roundtrip/tamper, two-peer GCM handshake with
  exporter and SRTP keying, CBC/SHA1-80 fallback negotiation, RSA X.509
  parsing + PKCS#1 self-signature verification, SDP `a=use_srtp`
  serialization/offer-answer negotiation
- CRC-32c vector, SCTP packet/chunk codec and malformed packet rejection,
  DCEP OPEN/ACK codec, two-association loopback handshake, DCEP open/ack,
  small/empty/fragmented large messages, SACK flow-control draining, channel
  close and shutdown, and `PeerConnection` data-channel roundtrip over real
  UDP loopback ICE + DTLS/SCTP (string, large binary, reply, close)

Run:

```sh
dart analyze lib/net/webrtc test/webrtc_transport_test.dart \
  test/dtls_handshake_test.dart test/webrtc_profiles_test.dart
flutter test test/webrtc_transport_test.dart test/dtls_handshake_test.dart \
  test/webrtc_profiles_test.dart --no-pub
```
