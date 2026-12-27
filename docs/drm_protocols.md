# FairPlay / PlayReady protocol layer

This document covers the protocol-level Apple FairPlay Streaming and Microsoft
PlayReady license exchange codecs added in:

| File | Purpose |
| --- | --- |
| `app/lib/drm/license_protocols.dart` | Shared HTTP transport (`LicenseHttpTransport`, `IoSocketLicenseHttpTransport`), `LicenseProtocolException`, hex/base64/KID helpers, PlayReady GUID conversion, SHA-1 and AES-ECB primitives |
| `app/lib/drm/fairplay_binary.dart` | FairPlay SPC v1/v2 containers, TLLV blocks, CKC container + TLLV slabs + real anti-replay/session-key unwrap, SPCP envelope, `skd://` content-id helpers, synthetic fixture builders, `FairPlayKeyExchange` state machine, `FairPlayHttpLicenseTransport` |
| `app/lib/drm/playready_soap.dart` | PlayReady Object (PRO) LE + PIFF BE parsing/building, WRMHEADER v4.0–v4.3 XML, PSSH parsing, `PlayReadyKeyMessage` UTF-16/UTF-8, Challenge XML, SOAP 1.1/1.2 requests/responses, fault/HRESULT mapping, clear-key payload extraction, sealed XMR detection, `PlayReadyLicenseClient`, license/domain URL resolution |
| `app/lib/drm/mock_license_server.dart` | Local dev/test `HttpServer` for FairPlay/PlayReady/Widevine/ClearKey: challenge parsing, synthetic CKC/ClearKey-JSON/SOAP-clear-key responses, configurable keys/KIDs/policies/expiry/rotation/revocation/auth/delays/failure injection, CORS, metrics and request log |
| `app/lib/drm/license_service.dart` | High-level `DrmLicenseService` + `DrmLicenseGrant`: HTTP transport coordination for FairPlay/PlayReady/external-key ClearKey/Widevine, retries/backoff, auth headers, request signing hook, persistent cache/load/expire/renew/rotate/revoke/offline fallback, audit events, cancellation/dispose, EME/PlatformCdmAdapter integration |
| `app/test/drm_license_protocols_test.dart` | Synthetic binary/XML fixtures, malformed/truncated input tests, state machine/transport tests, local HTTP server tests |
| `app/test/drm_mock_license_e2e_test.dart` | End-to-end localhost mock-server tests across FairPlay/PlayReady/ClearKey/Widevine, cache/expiry/rotation/revocation/offline/retry/auth/signer, persistent file reload and EME bridge/`PlatformCdmAdapter` integration |
| Existing `fairplay.dart` / `playready.dart` | Untouched public APIs: external-key map, certificate DER/CMS validation, legacy PSSH/PRO helpers, CENC/CBCS fMP4 decrypt |

No external pub packages are used (`dart:io`, `dart:convert`, `dart:typed_data`
plus the existing pure-Dart AES code in `cenc_crypto.dart`).

## Honest boundary: protocol layer vs. device CDM

**Real in this layer**

* FairPlay SPC v1/v2 binary header parsing/validation, AES-CBC payload decrypt
  with an externally supplied SPCK, TLLV stream parsing/encoding.
* FairPlay CKC outer container parsing, anti-replay wrap-key derivation
  `AES-128-ECB(SHA1(R1)[:16], antiReplaySeed)`, AES-CBC payload decrypt, R1
  echo validation, 16-byte aligned TLLV slabs, `EncryptedCK` AES-ECB unwrap
  with the session key `SK`, `ExtendedCK` detection.
* SPCP envelope framing with version checks and typed error codes.
* PlayReady PRO framing (standard little-endian and older big-endian PIFF),
  UTF-16LE WRMHEADER parsing/building for v4.0/v4.1/v4.2/v4.3, PlayReady
  little-endian GUID ↔ CENC KID conversion, PlayReady PSSH parsing.
* `PlayReadyKeyMessage` XML (UTF-16LE/UTF-8) with Pro/Action/Headers,
  Challenge XML, SOAP 1.1/1.2 `AcquireLicense` request/response, SOAP faults,
  known PlayReady HRESULT mapping, Acknowledgement `TransactionID`, license
  nonce / response id / custom data / expiration fields.
* Real HTTP POST transport with hard timeout, body size cap, injected
  transport for tests, and local HTTP server coverage.

**Still external (requires platform/device certificates and a CDM)**

* **Apple FairPlay device CDM / Apple FPS certificate private key.** Producing
  a genuine SPC requires the FairPlay device CDM (or Apple FPS SDK) to wrap the
  ephemeral SPCK to the certificate's RSA public key (RSA-OAEP), sign/encrypt
  session materials, and run Apple's proprietary D-function / ASK derivation
  used to build `[SK..R1]`. A real KSM also needs Apple's server-side private
  key/crypto to open an SPC. This layer accepts a prebuilt SPC and its session
  materials from an adapter (`FairPlaySpcProvider`), and parses CKC responses.
* **PlayReady sealed CDM / device certificate.** A real PlayReady license
  request is an encrypted/signed XML `EncryptedData` challenge produced by the
  platform CDM (Windows Media Foundation/PlayReady, Android ExoPlayer/MediaDrm,
  PlayReady SDK). A real PlayReady license response contains an `XMR` binary
  license whose keys are sealed to the device certificate and cannot be
  decrypted in pure Dart. This layer parses the protocol envelopes, detects
  `XMR` (`playReadyLicenseBlobLooksSealed`), and extracts keys only from
  clear-key JSON/XML license payloads (mock servers/tests or external key
  tooling). Pass a platform-produced challenge through
  `PlayReadyLicenseClient.acquireLicense(platformChallenge: ...)`.

In short: **the wire formats, cryptography around CKC unwrap, XML/SOAP
exchange, HTTP transport and error/state handling are protocol-level and real;
the platform certificate private key, FairPlay D-function/SPC generation and
PlayReady sealed XMR CDM remain external injectable hooks.**

## FairPlay protocol details

### `skd://` / content id

`parseFairPlayContentIdentifier('skd://asset?kid=<hex>')` wraps the existing
`parseSkdUri` and exposes `assetId`, `contentId`, optional `keyId` (32-hex from
`kid`/`keyid`/`key_id`/`id` or a 32-hex asset id), `uri` and `assetIdBytes`.
`fairPlaySkdUriForContentId` builds a canonical `skd://` URI.

### SPC container (v1/v2)

Big-endian layout parsed by `FairPlaySpcContainer.parse`:

| Field | Size | Notes |
| --- | --- | --- |
| version | u32 BE | `1` (RSA-1024 wrapped key) or `2` (RSA-2048 wrapped key) |
| reserved | u32 BE | |
| dataIv | 16 bytes | AES-CBC IV of the TLLV payload |
| wrappedKey | 128 (v1) / 256 (v2) bytes | opaque RSA-wrapped SPCK |
| certHash | 20 bytes | SHA-1 of the leaf certificate DER |
| payloadLength | u32 BE | must be a positive multiple of 16 and exactly match remaining bytes |
| payload | payloadLength | AES-128-CBC ciphertext of TLLV stream |

`decryptPayload(spck)` decrypts with an external 16-byte SPCK (no padding) and
`parsePayloadTllvs(spck)` parses the TLLV stream. Supported TLLV tags include
`AssetID` (`0x1bf7f53f5d5d5a1f`), `AntiReplaySeed` (`0x89c90f12204106b2`),
`[SK..R1]` (`0x3d1a10b8bffac2ec`), integrity (`0xb349d4809e910687`), `R2`,
`TransactionID`, protocol version and playback state. `FairPlaySpcTllvInfo`
exposes them.

`buildSyntheticFairPlaySpc` and `FairPlaySpcArtifact.synthetic` build wire-format
fixtures encrypted with a supplied SPCK; `wrappedKey` is an explicit opaque
placeholder because RSA-OAEP wrapping to Apple's certificate is not performed.

### CKC container + unwrap

`FairPlayCkcMessage.parse`:

| Field | Size |
| --- | --- |
| version | u32 BE (`1`) |
| reserved | u32 BE |
| iv | 16 bytes |
| payloadLength | u32 BE (positive multiple of 16, exact match required) |
| payload | AES-128-CBC ciphertext of TLLV slabs |

`unwrapFairPlayCkc(ckcBytes, r1:, antiReplaySeed:, sessionKey:, kid:, assetId:)`:

1. Parses the CKC outer container.
2. Computes `wrapKey = AES-128-ECB(key=SHA1(R1)[:16], block=antiReplaySeed)`.
3. AES-CBC decrypts the payload with `CKC.iv` and parses 16-byte-aligned TLLV
   slabs (tag u64 BE, blockLength u32 BE, valueLength u32 BE, value + padding).
4. Validates the `R1` echo slab (`0xea74c4645d5efee9`) byte-for-byte.
5. Reads `EncryptedCK` (`0x58b38165af0e3d5a`) = 16-byte content IV + 16-byte
   AES-ECB encrypted content key; decrypts the key with the 16-byte `sessionKey`
   and returns `FairPlayCkcUnwrapResult` with a `DrmKey(kid, keyHex, 'CONTENT')`.
6. Recognizes `ExtendedCK` (`0x657f8b8da628ef83`) and fails with
   `fairplay.unsupportedKeyFormat` (Apple video-key derivation/external keys
   required).

`buildSyntheticFairPlayCkc` builds a real-layout CKC using the same crypto, for
tests/offline fixtures. `fairPlayCkcWrapKey` and `decryptFairPlayCkcPayload`
are exposed for tooling.

### SPCP envelope

`FairPlaySpcpMessage` is a small framing envelope used by injected
FairPlay transports/servers that need explicit versioning and error codes
(it wraps SPC/CKC bytes; it is separate from the Apple SPC header above):

```
magic "SPCP" [4] | version u16 BE | type u8 | flags u8 | requestId u32 BE |
errorCode u16 BE | reserved u16 BE | payloadLength u32 BE | payload
```

Types: `certificateRequest(1)`, `certificateResponse(2)`, `keyRequest(3)`,
`licenseResponse(4)`, `error(5)`. Versions 1 and 2 are accepted; others fail
with `fairplay.unsupportedSpcpVersion`. Error codes (`FairPlaySpcpErrorCode`)
cover invalid request, unsupported version, certificate required/invalid,
asset/key not found, SPC/CKC parse failure, expired, unauthorized, transport,
timeout, sealed CDM required and internal errors.

### `FairPlayKeyExchange`

States: `idle → certRequest → keyRequest → licenseReceived → keysReady`, with
any failure going to `error`. History and optional `onStateChanged` callback
record every transition.

Injection points:

* `certificate` or `FairPlayCertificateProvider.obtainCertificate(keyRequest)`
  returns the Apple FPS certificate DER/CMS; validated with
  `parseFairPlayCertificate`.
* `FairPlaySpcProvider.createSpc(keyRequest:, certificate:)` returns
  `FairPlaySpcArtifact`:
  * `spc`: SPC bytes from the platform CDM;
  * optional `r1`, `antiReplaySeed`, `sessionKey`: session materials retained
    by the CDM/server for this single transaction.
* `FairPlayLicenseTransport.sendKeyRequest(FairPlayKeyExchangeRequest)` returns
  CKC bytes or a response wrapper. `FairPlayHttpLicenseTransport` supports raw
  SPC POST (`application/octet-stream`) and JSON `{"spc":"<base64>"}` POST.
* The state machine decodes raw CKC, base64 text, JSON `{"ckc":"..."}` (or
  `{"error":...}`) and SPCP envelopes (including typed SPCP errors).
* Key resolution order: if the artifact has all three session materials, the
  CKC is unwrapped for real; otherwise if `externalKeys`
  (`FairPlayExternalKeyProvider`) is non-empty it resolves keys by
  `kid`/asset/bare fallback; otherwise it fails with
  `fairplay.sealedCdmRequired`.

Failures use `LicenseProtocolException` codes such as
`fairplay.certificateRequired`, `fairplay.certificateInvalid`,
`fairplay.spcProviderFailed`, `fairplay.sealedCdmRequired`,
`fairplay.timeout`, `fairplay.transportError`, `fairplay.ckcParseFailed`,
`fairplay.r1Mismatch`, `fairplay.unsupportedKeyFormat`, `fairplay.assetNotFound`.

### Wiring FairPlay

```dart
final exchange = FairPlayKeyExchange(
  keyRequest: FairPlayKeyRequest.fromSkdUri(skdUri),
  certificateProvider: myCertProvider, // or pass `certificate:`
  spcProvider: myPlatformCdmAdapter,   // returns FairPlaySpcArtifact(spc, r1, antiReplaySeed, sessionKey)
  licenseTransport: FairPlayHttpLicenseTransport(
    endpoint: Uri.parse(licenseServerUrl),
    jsonBody: true, // false for raw application/octet-stream SPC
  ),
  // Optional: when the platform CDM cannot expose session materials.
  externalKeys: FairPlayExternalKeyProvider.fromText('assetId:keyHex'),
);
final List<DrmKey> keys = await exchange.exchange();
```

If the platform CDM gives you the SPC bytes and materials separately (for
example through a channel/plugin), implement `FairPlaySpcProvider` to call it
and return a `FairPlaySpcArtifact`. If you only have `kid:key`/`assetId:key`
external keys, skip the exchange and keep using `FairPlayExternalKeyProvider`
directly with the existing fMP4 decrypt pipeline.

## PlayReady protocol details

### PRO / PIFF binary framing

`parsePlayReadyPro` validates and parses:

* Standard little-endian PlayReady Object: `u32 LE total length`, `u16 LE record
  count`, records `u16 LE type | u16 LE length | value`.
* Older big-endian PIFF variant: same fields in big-endian (auto-detected by
  exact length match and record bounds validation).

Record types: `1` PlayReady Header (PRH) as UTF-16LE XML (BOM or no BOM, trailing
NUL tolerated), `2` license server URL (UTF-16LE), `3` embedded license store.
`buildPlayReadyPro` builds LE or BE PROs from WRMHEADER XML and an optional
license-server URL.

### WRMHEADER XML v4.0/v4.1/v4.2/v4.3

`parsePlayReadyWrmHeaderXml` / `parsePlayReadyWrmHeaderBytes`:
* v4.0: `<PROTECTINFO><ALGID>..</ALGID><KEYLEN>..</KEYLEN>` and `<KID>base64</KID>`.
* v4.1: `<PROTECTINFO><KID ALGID CHECKSUM VALUE/></PROTECTINFO>`.
* v4.2/v4.3: `<KIDS>` with multiple `<KID ... VALUE="..."/>` and
  `LICENSEREQUESTED` on `PROTECTINFO`.
* Extracts `LA_URL`, `LUI_URL`, `DS_ID`, `CUSTOMATTRIBUTES`,
  `DECRYPTORSETUP`, checksums; ignores `KID` elements inside
  `CUSTOMATTRIBUTES`.
* **KID byte order:** PlayReady `KID VALUE` / v4.0 `<KID>` is base64 of a GUID
  in little-endian `(DWORD, WORD, WORD, 8-byte array)` order. The parser
  converts it to canonical CENC KID hex using `playReadyGuidToKidBytes`;
  `buildPlayReadyWrmHeaderXml` performs the inverse via
  `kidBytesToPlayReadyGuid`. `PlayReadyWrmHeader.kids` retains raw GUID bytes and
  base64 as well.

`parsePlayReadyPsshBox` accepts PlayReady PSSH boxes with v0 PRO init data
(extracting keys via the PRO parser above) or v1 KID fallback; malformed boxes
or non-PlayReady system IDs raise `playready.invalidPssh`.

### License request: Pro/Action/Headers + SOAP

* `PlayReadyKeyMessage`: Edge/IE `PlayReadyKeyMessage` XML wrapper with
  `<LicenseAcquisition Version="1">`, optional `<Pro encoding="base64encoded">`,
  optional `<Action>`, base64 `<Challenge>`, `<HttpHeaders>` (also accepts
  `<Headers>` aliases) and optional `<CustomData>`. Supports UTF-16LE with/without
  BOM and UTF-8; `toUtf16LeBytes` builds EME-style key messages.
* `PlayReadyChallengeXml`: `<Challenge><LA Id="SignedData">` with `Version`,
  `ContentHeader` containing WRMHEADER XML, `CLIENTINFO`, `CustomData`,
  `LicenseNonce`, `ClientTime`, and optional platform-supplied opaque
  `EncryptedData` XML (`encryptedDataXml` hook).
* `buildPlayReadySoapRequest`: SOAP 1.1 (`text/xml; charset=utf-8` +
  `SOAPAction: "http://schemas.microsoft.com/DRM/2007/03/protocols/AcquireLicense"`)
  or SOAP 1.2 (`application/soap+xml; charset=utf-8; action="..."`) with
  `<AcquireLicense><challenge>...</challenge></AcquireLicense>`.
* `buildPlayReadyLicenseRequest`: combines Pro bytes, Challenge XML, SOAP
  request and the `PlayReadyKeyMessage` wrapper + Action/Headers into a
  `PlayReadyLicenseRequestEnvelope`.

### Response, ACK, errors, clear-key extraction

`PlayReadySoapResponse.parse` handles:
* SOAP 1.1/1.2 nested `AcquireLicenseResponse/AcquireLicenseResult/Response/
  LicenseResponse/Licenses/License` with base64 blobs.
* `<Acknowledgement><TransactionID>` (license ACK), `LicenseNonce`,
  `ResponseID`, `CustomData`, expiration tags.
* SOAP Fault (`faultcode`, `faultstring`, SOAP 1.2 `Code/Value`/`Text`),
  `<ErrorCode>`/`<ErrorMessage>` elements, and embedded PlayReady HRESULTs
  (`0x8004C6xx` etc.). `PlayReadyErrorCodes` maps known names and protocol
  codes; `PlayReadySoapResponse.toException(httpStatus:)` returns a
  `LicenseProtocolException` with numeric code and retryability
  (`0x8004C600`/`0x8004C609` retryable).
* Empty/garbage/truncated non-XML responses throw `playready.invalidResponse`.

`parsePlayReadyLicenseBlob`:
* `XMR` blobs (ASCII `XMR`/base64 `WE1S`) are flagged `sealedCdm: true` with no
  keys and an honest note (`playReadySealedCdmLimitation`).
* Clear-key JSON payloads are parsed (`keys` array/map, `keyIds`, per-key
  `kid`/`key`/`type`, `expiration`, `customData`; hex or base64 values, with
  base64 KIDs treated as PlayReady little-endian GUIDs).
* Clear-key XML payloads are parsed (`<Key KID= KEY=>`, `<LicenseKey>`,
  `<ContentKey>`, or paired `<KID>`/`<KEY>` elements, plus `Expiration` and
  `CustomData`).
* Unrecognized binary blobs return no keys plus a note instead of pretending
  decryption succeeded.

### `PlayReadyLicenseClient`

* Default transport `IoSocketLicenseHttpTransport` POSTs SOAP with hard timeout,
  connection/TLS error mapping, and a 16 MiB response cap; `httpTransport` can
  be injected (`LicenseHttpTransport`).
* Request headers merge `defaultHeaders`, SOAP headers, platform key-message
  headers and `extraHeaders` case-insensitively.
* `platformChallenge` accepts a prebuilt `PlayReadyKeyMessage` (UTF-16LE/UTF-8)
  or SOAP XML produced by a sealed-CDM/platform adapter; the client unpacks it
  and honours its HTTP headers/action.
* HTTP non-2xx maps 400/401/403/404/408/429/5xx to playready error codes,
  first attempting to parse a SOAP fault/HRESULT body for precise mapping.
* HTTP 2xx responses parse faults/errors, extract clear keys to `DrmKey`,
  deduplicate keys/key IDs, surface transaction/nonce/response IDs, custom
  data and expiration.
* Sealed-only responses throw `playready.sealedCdmRequired` when
  `requireKeys: true` (default). Pass `requireKeys: false` to inspect
  `sealedCdmDetected` and raw blobs without keys.

`PlayReadyLicenseUrlResolver.resolve` precedence:
`overrideUrl` → WRMHEADER `LA_URL` → PRO record type 2 → manifest URL.
Relative URLs resolve against `manifestUri`; only `http`/`https` are accepted.
It also validates an optional `domainServiceUrl` and exposes the header
`DS_ID` for domain services.

### Wiring PlayReady

```dart
final pro = parsePlayReadyPro(proBytes); // from MPD mspr:pro/cenc:pssh/PSSH
final resolved = PlayReadyLicenseUrlResolver.resolve(
  overrideUrl: manualLicenseUrl,
  pro: pro,
  manifestLicenseUrl: manifestLaUrl,
  manifestUri: manifestUri,
);
final client = PlayReadyLicenseClient(
  licenseUrl: resolved.requireLicenseUrl(),
  soapAction: playReadySoapActionAcquireLicense,
  defaultHeaders: {'X-AxDRM-Message': token},
  timeout: const Duration(seconds: 20),
);
final result = await client.acquireLicense(
  pro: pro,
  customData: customData,
);
final keys = result.keys; // clear-key/external-key path
```

With a real sealed CDM, produce the challenge with the platform API and pass it
as `platformChallenge:`; the response will normally contain an `XMR` license
that the platform CDM must process—this Dart layer will detect and report it
rather than attempting to decrypt it.

## Tests

`app/test/drm_license_protocols_test.dart` (17 tests) covers:

* `skd://` content-id parsing/URI roundtrip, TLLV bounds, SPC v1/v2 parse/decrypt
  and malformed inputs, synthetic CKC full unwrap + R1 echo mismatch + wrong
  seed + missing R1 + truncated/bad version + ExtendedCK detection, SPCP
  framing/version/errors.
* `FairPlayKeyExchange` state history with injected certificate provider, SPC
  provider, SPCP transport and real synthetic CKC unwrap; external-key fallback;
  missing CDM; SPCP error; timeout; reset; local HTTP JSON CKC transport.
* PlayReady WRMHEADER v4.0–v4.3 build/parse with LE GUID KID conversion,
  `CUSTOMATTRIBUTES` KID exclusion, malformed/unsupported headers; PRO LE/BE
  PIFF/BOM/truncation/bad count/length; PlayReady PSSH v0/v1; KeyMessage +
  Challenge + SOAP 1.1/1.2 roundtrips incl. UTF-16LE; SOAP response + JSON/XML
  clear-key extraction + sealed XMR detection + malformed payloads; SOAP
  fault/HRESULT mapping and ACK fields; URL/domain resolution; injected
  transport + platform challenge; local HTTP server success/fault/HTTP 403/404/
  timeout.

Run targeted (no pub):

```bash
cd app
dart analyze lib/drm/license_protocols.dart lib/drm/fairplay_binary.dart lib/drm/playready_soap.dart test/drm_license_protocols_test.dart
flutter test test/drm_license_protocols_test.dart test/media_cdm_codec_test.dart --no-pub
```

## Persistent license/key storage

`app/lib/drm/persistent_license_store.dart` adds optional offline
persistent-license storage across FairPlay, PlayReady, EME and native CDM
flows:

- **Model**: `StoredLicense` (schema version `1`) records `id`, canonical
  `keySystem`, `sessionId`, `keySetId`, `serverUrl`/`origin`,
  `licenseType` (`persistent`/`temporary`), `keys` (`kid`, `key`, `iv`,
  `type`), `StoredLicensePolicy` (`expiresAt`, playback/rental durations,
  renewal delay, output protection, persistable flag), `issuedAt`/
  `updatedAt`/`lastUsedAt`, usage/renewal counters, revocation `status`/
  `revokedAt`/`revocationReason`, `metadata` and opaque license bytes
  (`opaqueLicenseBase64` in JSON).
- **Backends**: pluggable `LicenseStoreBackend`
  (`FileLicenseStoreBackend`/`MemoryLicenseStoreBackend`). File writes are
  serialized, flushed via a same-directory temp file and atomic rename, and
  set mode `0600` on POSIX before/after rename. Writes can be debounced with
  `writeDebounce`, forced with `flush()`, or cancelled with
  `cancelPendingWrite()`/`close(flush: false)`.
- **Operations and checks**: per-key-system/origin/session lookup, KID
  matching (`findMatching`), list/get/remove/removeBySession/clear,
  expiration and revocation checks, `pruneExpired`, usage tracking
  (`markUsed`), key rotation merge (`updateKeys`) and renewal (`renew`,
  clears revocation/expiry, increments `renewalCount`), corrupt/incompatible
  file quarantine (`<path>.corrupt.<timestamp>`) with fresh recovery
  document, and bounded caps (`maxEntries`, `maxTotalBytes`,
  `maxOpaqueLicenseBytes`, `maxKeysPerLicense`).
- **Codec helpers**: `app/lib/drm/persistent_license_codecs.dart` provides
  `FairPlayPersistentLicenseAdapter` (stores CKC-derived keys/content IV/opaque
  CKC under `com.apple.fps`) and `PlayReadyPersistentLicenseAdapter` (stores
  SOAP clear-key/PlayReady result keys, expiration, transaction metadata and
  opaque blob under `com.microsoft.playready`). Sealed XMR-only responses are
  stored honestly with no fabricated keys.
- **Security caveat (plaintext default)**: by default this store is **not**
  hardware-backed, **not** encrypted at rest, and only relies on regular-file
  `0600` permissions on POSIX. A compromised user account/process with the
  same privileges can read stored content keys. Use
  `PersistentLicenseStore.file(filePath: ..., secure: true)` /
  `SecureLicenseStore.open(...)` below for platform-keystore-encrypted
  persistence; do not represent the plaintext file store as secure keystore
  storage.
- **Limits**: default caps are 128 entries, 4 MiB total JSON, 1 MiB opaque
  license bytes per entry and 64 keys per license; entry/opaque/size cap
  violations throw `LicenseStoreLimitException` without mutating persisted
  state. Expired/revoked entries never load as usable licenses; callers can
  prune or renew them explicitly.

## Platform-keystore encrypted license store (`platform_keystore.dart`, `secure_license_store.dart`)

`PlatformKeystore` wraps the `rust_browser/keystore` MethodChannel protocol
version 1 and normalizes byte/base64/hex responses across platforms:

| method | args | response |
| --- | --- | --- |
| `isAvailable` | `{protocolVersion: 1}` | `{available, platform, backend, algorithm, hardwareBacked, reason?, code?}` |
| `generateKey` | `{protocolVersion, alias}` | `{ok, alias, created?}` (idempotent; never overwrites an existing key) |
| `encrypt` | `{protocolVersion, alias, plaintextBytes, plaintextBase64}` | `{ciphertextBase64, nonceBase64, macBase64, algorithm}` (bytes/hex variants accepted by Dart) |
| `decrypt` | `{protocolVersion, alias, ciphertext*, nonce*, mac*}` | `{plaintextBase64}` or raw bytes |
| `deleteKey` | `{protocolVersion, alias}` | `{ok, deleted}` |
| `getInfo` | `{protocolVersion, alias?}` | availability map plus `alias`, `aliasExists`, `algorithm`, `keyProtection` |

Missing plugin (`MissingPluginException`) and platform errors normalize to an
honest `available: false` / `MISSING_PLUGIN` result; mutating calls throw
`KeystoreUnavailableException` / `KeystoreException` with stable codes
(`KEY_NOT_FOUND`, `AUTH_FAILED`, `DECRYPT_FAILED`, `INVALID_ARGS`, ...).

Native backends:

- **Android** (`app/android/app/src/main/kotlin/com/example/rust_browser/KeystorePlugin.kt`, registered in `MainActivity.kt`): non-exportable AES-256 keys in `AndroidKeyStore` (`KeyGenParameterSpec`, `PURPOSE_ENCRYPT | PURPOSE_DECRYPT`, `BLOCK_MODE_GCM`, `ENCRYPTION_PADDING_NONE`, randomized IV per encryption, API 23+ guard). Tags are split from ciphertext (16-byte tag, 12-byte nonce). Reports `hardwareBacked: false` because TEE/StrongBox backing depends on the device.
- **iOS** (`app/ios/Runner/KeystorePlugin.swift`, registered in `AppDelegate.swift`): random 32-byte key stored in the Keychain (`kSecClassGenericPassword`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, device-only/not synced) and CryptoKit `AES.GCM` with fresh random nonce per encryption. Secure Enclave is not claimed for symmetric keys.
- **Windows** (`app/windows/runner/keystore_plugin.{h,cpp}`, registered in `flutter_window.{h,cpp}` + CMake, linked with `crypt32.lib`): DPAPI `CryptProtectData` / `CryptUnprotectData` (CurrentUser scope, `CRYPTPROTECT_UI_FORBIDDEN`, alias bound as optional entropy). `generateKey` does not persist per-alias key material; the alias is entropy and `deleteKey` reports `deleted: false`. The returned blob is stored as `ciphertext` with empty `nonce`/`mac` because DPAPI carries its own integrity data.
- **Linux/other**: no native keystore plugin is registered; Dart probes honestly report unavailable and only an explicit plaintext fallback path is available.

`EncryptedLicenseFileBackend` encrypts the entire JSON license-store document
(Option A: direct platform AEAD for the blob, no Dart-exported data key). File
envelope (big-endian length prefixes):

```
magic "RBLSTORE" (8B) | version u8 (1) | alg len u16 + utf8 | alias len u16 + utf8
| nonce len u16 + bytes | mac/tag len u16 + bytes | ciphertext len u32 + bytes
```

Writes use same-directory temp file + flush + atomic rename + POSIX `0600`
(like the plaintext backend). `SecureLicenseStore.open(...)` /
`PersistentLicenseStore.file(filePath: ..., secure: true)`:

- **Fallback honesty**: if the keystore is unavailable, opening fails unless
  `allowInsecurePlaintextFallback: true` is explicitly set; then the backend
  writes the legacy `0600` plaintext file and exposes an explicit warning
  (`encryptionActive: false`, warning mentions plaintext / not encrypted).
  If an encrypted file already exists, plaintext fallback is refused so the
  keystore-unavailable case never quarantines/destroys encrypted data.
- **Migration**: a valid plaintext store found at the path throws
  `LicenseStoreMigrationRequiredException` unless `migratePlaintext: true`;
  with opt-in the existing JSON is validated, encrypted in place atomically
  (replacing the plaintext path), and loaded. Old plaintext disk blocks are not
  guaranteed securely erased by filesystem rename.
- **Rotation/re-encryption**: `rotateKey(newAlias:, deleteOldKey:)` generates
  the new alias key, decrypts with the header alias, re-encrypts with a fresh
  nonce, atomically replaces the file, and optionally deletes the old keystore
  alias only after success; `reencrypt()` refreshes the nonce under the same
  alias.
- **Recovery/corruption**: format/header/tag/decryption failures map to
  `LicenseStoreEncryptionException`; `PersistentLicenseStore` quarantines the
  file as `.corrupt.<timestamp>` and writes a fresh encrypted empty store
  (regenerating the alias key if it was lost). Keystore-unavailable and
  migration-required failures are rethrown without quarantine. Limits and
  atomic writes are preserved; tampered or corrupt stores never leak plaintext
  into quarantine files.
- **Tests**: `app/test/secure_license_store_test.dart` covers fake-channel
  encrypt/decrypt roundtrip and byte/base64 normalization, missing-plugin
  fallback honesty, real-filesystem encrypted save/load across instances,
  tamper/truncation/garbage recovery, missing-key recovery, plaintext
  migration opt-in, factory lazy probing, no-downgrade protection, rotation and
  re-encryption, envelope validation, deletion and limits. Natives are checked
  statically by `scripts/check_keystore_plugins.sh`; real Gradle/Xcode/MSVC
  builds and device keystore/DPAPI behavior remain external.

## Local mock license server (`mock_license_server.dart`)

`MockLicenseServer` is a real `dart:io` `HttpServer` helper for dev/tests. It
does **not** represent a production KSM/CDM: FairPlay responses are synthetic
CKCs built with `buildSyntheticFairPlayCkc` using a configured synthetic SPCK
+ session key; PlayReady responses are real SOAP `AcquireLicense` envelopes
carrying clear-key JSON license blobs; Widevine/ClearKey responses are
clear-key JSON external-key payloads. See the honest boundary above: real
Apple certificates/SPC generation, PlayReady sealed XMR and the Widevine CDM
remain external.

```dart
final server = await MockLicenseServer.launch(
  keys: [
    MockLicenseKey(
      kid: kidHex,
      key: keyHex,
      assetId: 'asset-1',
      policy: const MockLicensePolicy(
        ttl: Duration(hours: 2),
        renewalDelay: Duration(minutes: 30),
        persistable: true,
      ),
    ),
  ],
  requiredBearerToken: 'dev-token',
  responseDelay: Duration.zero,
  clock: () => now,
);
print(server.fairPlayUrl); // /fairplay, /playready, /widevine, /clearkey, /license
```

* **Endpoints**: `POST /license` (auto-detects JSON SPC/PlayReady SOAP or
  KeyMessage/Widevine or ClearKey JSON/raw PSSH/keyids), plus explicit
  `/fairplay` (also `/fps`, `/fp`), `/playready` (`/pr`), `/widevine` (`/wv`),
  `/clearkey` (`/ck`). `GET /health`, `GET /metrics`, `GET /requests` and
  `OPTIONS` CORS preflight are available (all responses include CORS
  `Access-Control-Allow-Origin`/methods/headers, `Cache-Control: no-store`,
  `X-Mock-License-Server: synthetic` and key-system/key-version headers).
* **Request parsing**:
  * FairPlay: JSON `{"spc":"<base64>","asset_id","kid","r1","anti_replay_seed","session_key","format"}` or raw SPC bytes. The server parses the
    real SPC container + decrypts synthetic TLLVs with its configured
    `fairPlaySpck` to recover asset id/R1/anti-replay seed; explicit JSON
    session fields can supply them for opaque SPCs. Responses default to JSON
    `{"ckc":"<base64>","kid","expires_at","policy","key_version"}`; `format` in
    the body/query/`X-Mock-Response-Format` can select `raw` CKC bytes or an
    `spcp` `licenseResponse` envelope.
  * PlayReady: SOAP 1.1/1.2 AcquireLicense XML (UTF-8/UTF-16), Edge/IE
    `PlayReadyKeyMessage` (including UTF-16LE), direct Challenge XML, PRO/PSSH
    or JSON convenience requests. Extracts the WRMHEADER/KID, echoes
    `LicenseNonce`/`CustomData`, returns SOAP ACK
    (`Acknowledgement/TransactionID`, `ResponseID`) + a base64 clear-key JSON
    `<License>` blob. Revocation returns a SOAP fault with HRESULT
    `0x8004C065` (`DRM_E_DEVCERT_REVOKED`) and HTTP 403.
  * Widevine/ClearKey: JSON `{"key_system","session_id","kids","init_data_hex"/"init_data"}` or standard ClearKey `{"kids":["<base64url>"]}`/raw
    16-byte KID lists/PSSH. Returns JSON with `keys` (`kty:"oct"` + base64url
    `kid`/`k` for ClearKey; hex `kid`/`key` + base64url variants for
    Widevine), `keyMap`, `keyIds`, `key_version`, `expires_at` and `policy`.
* **Configuration**: `setKey`, `addKeys`, `removeKey`, `clearKeys`,
  `rotateKey({kidOrAsset,newKey,newKid?})` (increments `keyVersion`, aliases old
  KID), `revokeKey`/`unrevokeKey`, default/per-key `MockLicensePolicy` (`ttl`,
  `expiresAt`, `renewalDelay`, playback/rental durations, `persistable`,
  `outputProtection`), `requiredBearerToken`, `requiredHeaders`,
  `responseDelay`, `failNextRequests(...)`, `failAllRequests(...)`,
  `clearFailures()`.
* **Observability/cleanup**: `metrics` (`MockLicenseServerMetrics`: total,
  per-system, success/fail, unauthorized, revoked, retried, delayed, key-not-
  found), `requestLog` (`MockLicenseRequestRecord` with headers, bodies,
  status, KID/asset/version/error), `lastRequest`, `resetMetrics`,
  `clearRequestLog`, `close()`/`dispose()`.

## High-level license service (`license_service.dart`)

`DrmLicenseService` coordinates the protocol clients/transports with a
[`PersistentLicenseStore`] and exposes immutable `DrmLicenseGrant` results
(`keys` as `DrmKey`, `mediaKeys` as `MediaDrmKey`, `licenseBytes`/`licenseHex`,
`policy`, `issuedAt`/`expiresAt`, `serverUrl`, `keySetId`, `fromCache`,
`offlineFallback`, `renewalDeferred`, `renewed`, `keyRotated`/`replacedKeys`,
and `toEmeResponse()`).

```dart
final store = PersistentLicenseStore(filePath: '/tmp/licenses.json');
await store.init();
final service = DrmLicenseService(
  store: store,
  licenseUrls: {'com.widevine.alpha': server.widevineUrl.toString()},
  authToken: 'dev-token',
  signer: (ctx) => {'X-Signature': signBody(ctx.body, ctx.timestamp)},
  fairPlayCertificateBytes: certDer,
  fairPlaySpcProvider: myPlatformSpcProvider, // or synthetic provider for mock
  clock: () => now,
  maxAttempts: 3,
  retryBaseDelay: const Duration(milliseconds: 50),
  offlineFallback: true,
);
final grant = await service.acquireFairPlay(
  keyRequest: FairPlayKeyRequest.fromSkdUri('skd://asset?kid=...'),
  sessionId: 'session-1',
);
final wv = await service.acquireWidevine(
  sessionId: 'session-1',
  keyIds: [kidHex],
);
final pr = await service.acquirePlayReady(pro: pro, sessionId: 'pr-1');
```

* **Acquire paths**:
  * `acquireFairPlay(...)`: runs `FairPlayKeyExchange` with the configured
    certificate/SPC provider and `_ServiceFairPlayTransport` (`POST` JSON SPC
    with auth/signer headers), unwraps the CKC through the injected CDM
    session materials, parses JSON policy/expiry/key version and stores
    CKC metadata/opaque bytes.
  * `acquirePlayReady(...)`: runs `PlayReadyLicenseClient` over a signing HTTP
    transport using `pro`/`proBytes`/`wrmHeaderXml`/`platformChallenge`;
    parses clear-key JSON license blobs, SOAP ACK metadata and policy into the
    store (sealed-XMR-only responses map to `license.sealedCdmRequired`).
  * `acquireExternal(...)` / `acquireClearKey(...)` / `acquireWidevine(...)`:
    posts JSON `key_system`/`session_id`/`kids`/`init_data`; normalizes
    ClearKey W3C-style (`kty:oct`, base64url `kid`/`k`) and hex key JSON
    (`keys` list/map, `keyMap`, nested `license`) into `DrmKey`; preserves
    opaque response bytes, policy/expiry and key version.
  * `acquireForEme(...)`, `requestLicense(...)` and `requestEmeLicense(...)`:
    EME bridge/adapter entry points. Dispatches FairPlay (`skd://`/asset),
    PlayReady (`dataHex` challenge/SOAP/KeyMessage, PlayReady PSSH/PRO or
    synthetic WRMHEADER for clear-key mock servers), and Widevine/ClearKey
    JSON (with optional `emeBodyBuilder` hook).
* **Caching/expiry/rotation/revocation/offline**: cached records matching
  key-system + session/KID/asset are loaded and marked used without touching
  the server. A due-renewal record is refreshed from the server, or served as
  an offline fallback when the server fails with a retryable/network error
  (`offlineFallback: true` by default, `renewalDeferred: true`). An expired
  cached record is marked expired and refreshed; if offline, `license.expired`
  is thrown instead of returning stale keys. Revoked records (stored or
  reported by the server) are deleted and produce `license.revoked`. Fresh
  keys replace changed material in the same record (merge-by-KID) and
  `keyRotated`/`replacedKeys` report rotation. `forceRefresh: true` bypasses a
  valid cache hit while keeping it as offline fallback; `renew(previous)`
  re-fetches; `getCachedLicense`/`removeStoredLicense` expose cache helpers.
* **Transport policy**: canonical endpoints (`licenseUrl`,
  `licenseUrls[keySystem]`, per-call `licenseUrl`/`serverUrl`); header
  precedence `defaultHeaders` < per-call headers < token
  (`authToken`/`tokenProvider`, `Bearer` default) and then
  `DrmLicenseRequestSigner` returning extra headers (e.g. HMAC signature) over
  the final method/URL/headers/body/session/KID/attempt/timestamp. Retries use
  exponential backoff for retryable errors only (HTTP 408/429/5xx, network,
  timeout, retryable PlayReady HRESULT/FairPlay code); 401/403/revoked/404 are
  not retried.
* **Errors, audit, lifecycle**: `DrmLicenseException` carries canonical
  `code` (`license.unauthorized`, `license.revoked`, `license.expired`,
  `license.network`, `license.timeout`, `license.rateLimited`,
  `license.serverError`, `license.notFound`, `license.invalidResponse`,
  `license.sealedCdmRequired`, `license.signingFailed`, `license.cancelled`,
  `license.disposed`, ...), `protocolCode`, `httpStatus`, `retryable`,
  `revoked`. `auditEvents` + `events` stream + `onAudit` emit typed events
  (`request`, `response`, `retry`, `cacheHit`, `cacheExpired`, `cacheRevoked`,
  `revoked`, `removed`, `persisted`, `renewed`, `rotated`, `offlineFallback`,
  `grant`, `error`, `cancelled`, `disposed`). Per-call
  `DrmLicenseCancellationToken`, `cancelPending()`, and `dispose()`/`close()`
  cancel in-flight work promptly (`license.cancelled`/`license.disposed`).
* **EME/Platform CDM integration**: `DrmLicenseService` implements
  `EmeLicenseTransport` and `EmeLicenseServiceLike`.
  `EmeMsePlaybackBridge(licenseService: service, ...)` uses it as the license
  responder (explicit `onLicenseRequest` stays highest precedence), integrates
  with persistent/native CDM flows, lets the service refresh a stored license
  when renewal is due, and removes stored records on EME `remove()`. Every
  `PlatformCdmAdapter` (`ExternalKeyCdmAdapter`, `NoPlatformCdmAdapter`,
  `NativePlatformCdmAdapter`) and `PlatformCdmRegistry` selection/description
  methods accept `licenseService:` as a fallback responder while preserving
  injected responders, native CDM sessions and external-key fallback.
  Native CDM paths still persist/update native sessions; ClearKey/Widevine
  external-key JSON responses flow back through `EmeLicenseResponse.keys` into
  `MseControllerLike.addKey` / FFmpeg CENC decryption.

### Mock end-to-end tests

`app/test/drm_mock_license_e2e_test.dart` (9 tests) runs real localhost HTTP
exchanges against `MockLicenseServer`:

* FairPlay JSON SPC -> synthetic CKC unwrap -> stored keys/policy -> cache hit
  across a new store/service instance.
* PlayReady SOAP clear-key license + ACK/transaction metadata, cache hit, and
  server-side revocation (SOAP HRESULT 0x8004C065) removing stored keys.
* ClearKey base64url and Widevine hex external-key normalization, policy
  parsing, `toEmeResponse()`, cache hit, unknown-KID mapping.
* Expiry refresh/renewal, key rotation (`keyRotated`/`replacedKeys`), 503
  offline fallback with retry backoff, retry-after-500, expired+offline
  failure, Bearer auth + request signing hook + signing/auth error mapping.
* Cancellation/disposal, CORS OPTIONS, health/metrics/requests endpoints.
* Persistent JSON file reload across new store/service instances plus cache
  lookup/removal.
* EME bridge `generateRequest -> licenseService -> keys -> addKey` with
  persistent cache, `update()` JSON key rotation/persistence, renewal through
  the service after advancing the clock, and `remove()` cleanup; direct
  `PlatformCdmAdapter(licenseService: ...)` usage.
* Raw/SPCP FairPlay formats, UTF-16LE `PlayReadyKeyMessage`, standard ClearKey
  JSON and raw 16-byte Widevine KID request parsing.

Run:

```bash
cd app
flutter analyze lib/drm/mock_license_server.dart lib/drm/license_service.dart \
  lib/media/platform_cdm.dart lib/media/eme_mse_bridge.dart \
  test/drm_mock_license_e2e_test.dart
flutter test test/drm_mock_license_e2e_test.dart \
  test/drm_persistent_store_test.dart test/drm_license_protocols_test.dart \
  test/eme_mse_bridge_test.dart --no-pub
```

## Remaining platform work

1. **FairPlay:** implement a platform adapter that calls the Apple FairPlay CDM
   / AVContentKeySession (or an FPS-capable host) with the certificate and
   `skd://` content id, returning SPC bytes and per-request `R1`,
   `antiReplaySeed`, `sk`; then feed that into `FairPlaySpcProvider` and the
   CKC unwrap path. For Apple ExtendedCK video keys, supply external keys or
   platform derivation.
2. **PlayReady:** implement a platform adapter that calls Windows
   Media Foundation/PlayReady, Android MediaDrm/ExoPlayer or the PlayReady SDK
   to generate the signed/encrypted challenge and to process the returned XMR
   license into keys; pass the challenge via `platformChallenge` and use
   `PlayReadyLicenseClient` / `DrmLicenseService.acquirePlayReady` if the
   platform exposes clear keys, or hand the opaque license to the native CDM.
3. **Widevine:** a real Widevine license exchange and device provisioning
   (OEM certificate/WVD/CDM) remain external; `DrmLicenseService` handles
   clear-key/external-key JSON responses and the EME/native CDM plumbing.
4. All platform adapters should live behind the injected interfaces here so
   protocol tests and the pure-Dart external-key pipeline stay independent of
   platform SDKs. The mock server and JSON/TLLV/SOAP paths are explicitly
   synthetic and must not be presented as production device certificates or
   sealed-CDM security.
