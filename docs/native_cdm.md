# Native Platform CDM Adapters

Status: **native platform CDM MethodChannel adapters are implemented for
Android MediaDrm, Windows Media Foundation/PlayReady (guarded by SDK headers),
and Linux GStreamer/FFmpeg probes; the Linux runner also registers the
`rust_browser/mse` GStreamer MSE plugin (`mse_plugin.h/.cc`) which attempts
`playbin` playback and reports FFmpeg external-key MSE fallback availability.
Only static/type checks and Dart mock tests have been run.** Actual CDM
binaries, device provisioning/certificates, license servers, Windows SDK builds
and real DRM playback remain external to this repository.

## Channel protocol

Channel: `rust_browser/cdm` (protocol version `1`, `StandardMethodCodec`).

Every Dart -> native call sends a map containing `protocolVersion: 1` plus the
method-specific fields below. Binary fields are accepted as uppercase/lowercase
hex (`*Hex`), `Uint8List`/`ByteArray`/`vector<uint8_t>` (`*Bytes`), or base64;
Dart sends both hex and byte forms where applicable.

| method | request args | response |
| --- | --- | --- |
| `probeCapabilities` | `{protocolVersion, forceRefresh?}` | capability map (see below) |
| `createSession` | `{protocolVersion, keySystem, initDataHex/initData, initDataType, mime, sessionType, sessionId?}` | session map or session id string |
| `openSession` | same as `createSession` | alias of `createSession` (Dart retries `createSession` on `NOT_IMPLEMENTED`) |
| `generateRequest` | `{protocolVersion, sessionId, initDataHex/initData, initDataType, mime, keyType?, scopeHex/scope?}` | `{sessionId, requestHex, requestBytes, requestType?, defaultUrl?}` |
| `updateLicense` | `{protocolVersion, sessionId, responseHex/responseBytes}` | `{ok, sessionId, keySetIdHex?, keyStatuses/keyStatusesMap, keys?}` |
| `getKeyStatus` | `{protocolVersion, sessionId}` | `{sessionId, keyStatuses/statuses, keys, state?}` |
| `closeSession` | `{protocolVersion, sessionId}` | `{ok, sessionId, closed?}` |
| `release` | `{protocolVersion}` | `{ok, released?}` or void |

Native -> Dart notifications are method calls on the same channel:

| event | args |
| --- | --- |
| `cdmEvents` | `{protocolVersion, type, sessionId?, keyIdHex?, status?, requestHex?, defaultUrl?, message?, code?}` |

Event `type` values are normalized by Dart to `keyStatus`, `keyMessage`,
`sessionCreated`, `sessionClosed`, `error`, and `event`. Native plugins pass
key status values using EME names (`usable`, `expired`, `output-not-allowed`,
`status-pending`, `internal-error`, `released`, `output-downscaled`,
`output-restricted`) and key ids as lowercase hex.

### Capability map

`probeCapabilities` returns a map with these normalized fields:

- `available` / `supportsPlatformCdm` / `platformCdm`: `true` only when a
  usable native platform CDM is actually present (Android `MediaDrm` scheme
  supported and instantiable; Windows SDK headers plus a created
  `IMFContentDecryptionModule`; Linux never claims a platform CDM).
- `platform`: `android`, `windows` or `linux`; `backend`:
  `android_mediadrm`, `windows_media_foundation` or `linux_gstreamer`.
- `platformDetected`: runtime/library/tool detection (not necessarily usable).
- `keySystems`: supported EME key-system ids in canonical form
  (`com.widevine.alpha`, `com.microsoft.playready`, `org.w3.clearkey`).
- `systems`: per-key-system `{available, securityLevel?, reason?}` map.
- `supportsExternalKeys` / `externalKeyFallback` / `supportsEncryptedMse`:
  fallback signals for the FFmpeg external-key path (`MseSession::add_key`).
- Platform extras: Android reports Widevine/PlayReady/ClearKey scheme probes
  and L1/L3 `securityLevel` where available; Windows reports
  `sdkHeaders`, `playReadyRuntime`, `mediaFoundationRuntime`,
  `webView2Runtime`, `widevineRuntime`; Linux reports `gstreamerAvailable`,
  `gstreamerLaunch`, `ffmpegAvailable`, `ffmpegExternalKeys`,
  `gstreamerDecryptor`, plus MSE cross-channel consistency fields
  `gstreamerMse`, `mseChannel: "rust_browser/mse"`,
  `gstreamerMseBackend: "linux_gstreamer"|"unavailable"` and
  `mseExternalKeyFallback`.
- `notes` / `reason`: human-readable honest status.

### Dart integration

- `NativeCdmChannel` (`app/lib/media/native_cdm_channel.dart`) wraps the
  channel safely: `MissingPluginException` and `PlatformException` during
  probing normalize to `NativeCdmCapabilities.unavailable(...)` with
  `missingPlugin`; session methods throw `NativeCdmException` with a stable
  `code`, `details`, `missingPlugin` and `fallbackAvailable` signal.
- `NativePlatformCdmAdapter` (`app/lib/media/platform_cdm.dart`) now exposes
  session operations (`createSession`, `openSession`, `generateRequest`,
  `updateLicense`, `getKeyStatus`, `closeSession`, `release`, `events`) and
  drives a native session during `acquireLicense` when a responder supplies
  license bytes. It keeps the existing `ExternalKeyCdmAdapter` /
  `NoPlatformCdmAdapter` fallback paths.
- `PlatformCdmRegistry.probeNativeCapabilities`, `describeAllNative`,
  `selectNative` and `currentNative` query the real native channel and feed
  the result into matching platform adapters. Synchronous
  `androidAdapter`/`windowsAdapter`/`gstreamerAdapter`/`describeAll`/`select`
  preserve the historical descriptor-only defaults unless a
  `NativeCdmCapabilities` (`nativeProbe`) is passed.

## EME/MSE bridge wiring

`EmeMsePlaybackBridge` (`app/lib/media/eme_mse_bridge.dart`) connects the JS EME
queue to the native platform CDM adapter layer end-to-end:

- **Native license flow**: when the injected/default `cdmAdapter` is a
  `NativePlatformCdmAdapter` whose capabilities advertise a usable platform CDM
  and the request's key system is supported (after alias normalization), the
  bridge drives the native session through the adapter:
  `openSession` (falling back to `createSession` on `NOT_IMPLEMENTED`/
  `MISSING_PLUGIN`/`UNSUPPORTED`), `generateRequest` with the JS init data,
  `updateLicense` with the license bytes resolved from the callback/transport,
  and `getKeyStatus`. The resulting key statuses are emitted via
  `jsEmeKeyStatus`/`jsEmeKeystorechange`, host messages via `jsEmeMessage`, and
  any external content keys returned alongside the native session are installed
  into `MsePlayerController.addKey` so the FFmpeg CENC decrypt path can consume
  the same license/fallback material.
- **License transport/provider layer** (`app/lib/media/cdm_playback_session.dart`):
  `EmeLicenseTransport` is the async provider interface;
  `HttpEmeLicenseTransport` posts the EME request (`initDataHex`/`dataHex` or a
  custom body) with configurable headers and timeout, maps `2xx` JSON
  license/key/message responses or raw license bytes, and maps non-`2xx`/
  network/timeout failures to honest `EmeLicenseResponse.error(...)` values.
  `CallbackEmeLicenseTransport` adapts a sync or async `onLicenseRequest`
  callback. Precedence is documented and deterministic: `onLicenseRequest`/
  `licenseResponder` > injected `EmeLicenseTransport` > static
  `externalKeys`/`externalKeyProvider`/`keyMap`. External keys and key-map
  entries are always merged for the FFmpeg addKey path when supplied.
- **Native event stream**: the bridge subscribes to
  `NativePlatformCdmAdapter.events` (`NativeCdmChannel.events`) and routes
  `keyStatus` (including key rotation/new key ids), `keyMessage`,
  `licenseRenewal`, `sessionClosed`, `sessionCreated` and `error` events into
  `jsEmeKeyStatus`/`jsEmeMessage`/`jsEmeError`/`jsEmeKeystorechange`, updating
  the per-session key status map. Events emitted while a native session is in
  flight are routed to the in-flight EME session. The subscription is cancelled
  on `dispose`.
- **Multiple sessions and lifecycle**: EME sessions are tracked per session id,
  each mapped to its native session id. `generateRequest` can open multiple
  native sessions; `update` forwards license bytes to the bound native session;
  `load` opens/creates a persistent-license session and queries key status;
  `remove`/`close` close the native session and release key statuses. Native
  session closes and transport `close()` are also issued best-effort on
  `dispose`.
- **Failures and fallback**: if the native adapter is unavailable/unsupported
  for the request key system, or a native session operation fails with
  `UNSUPPORTED`/`UNAVAILABLE`/`MISSING_PLUGIN`/`NOT_IMPLEMENTED` (or the
  adapter throws `UnsupportedError`), the bridge transparently resolves the
  request through the external-key/FFmpeg path (`resolveExternalLicense`),
  installs any available external keys via `addKey`, and records
  `EmeStatusSnapshot.fallbackUsed`/`fallbackReason` with backend `external`.
  If no fallback key material exists, the error is surfaced honestly via
  `jsEmeError` and the snapshot enters `error`; nothing reports usable keys or
  a native session that did not happen.
- **Persistent licenses**: optional `PersistentLicenseStore` injection
  (`EmeMsePlaybackBridge(licenseStore: ...)` or adapter `licenseStore`) saves
  `persistent-license` responses (keys, opaque license bytes, policy/expiry,
  server origin) after native/external license acquisition and `update()`,
  loads a stored usable license on `generateRequest`/`load()` (reopening the
  persisted native key-set id/session id and re-injecting stored keys via
  `addKey`), emits a `license-renewal` message when the stored policy renewal
  delay/expiry window is due, and deletes stored records on `remove()`.
  Native key-status expiration updates the stored status; expired/revoked
  entries are never reused. `EmeStatusSnapshot` exposes
  `persistentSessionId`/`persistentLicenseId`.
- **Persistent storage security/limits** (`app/lib/drm/persistent_license_store.dart`,
  `platform_keystore.dart`, `secure_license_store.dart`): by default licenses
  are stored as JSON with atomic temp+rename writes and `0600` POSIX file
  permissions. This default is **not** hardware-backed or encrypted at rest.
  `PersistentLicenseStore.file(filePath: ..., secure: true)` /
  `SecureLicenseStore.open(...)` wrap the same JSON document in a
  platform-keystore-authenticated envelope (`RBLSTORE` header, version 1,
  algorithm, alias, nonce, mac/tag, ciphertext) using Android Keystore
  AES-256-GCM (`KeystorePlugin.kt`), iOS Keychain + CryptoKit AES-GCM
  (`KeystorePlugin.swift`) or Windows DPAPI (`keystore_plugin.cpp`) over the
  `rust_browser/keystore` channel. Explicit `allowInsecurePlaintextFallback:
  true` keeps an honest `0600` plaintext fallback with a warning; plaintext
  migration requires `migratePlaintext: true`; key rotation, re-encryption and
  corrupt-file quarantine/recovery are supported. Caps bound entries/size/
  opaque payloads/keys; corrupt files are quarantined as
  `.corrupt.<timestamp>` and recovered to an empty store. See
  `drm_protocols.md` for the envelope/protocol details and honest caveats
  (Android hardware backing depends on device; iOS symmetric keys are Keychain
  protected, not Secure Enclave; Windows uses DPAPI CurrentUser + alias
  entropy, not a dedicated hardware keystore).
- **Status snapshot**: `EmeStatusSnapshot` remains additive and now exposes
  `backend` (`native`, `external` or `clear`), `nativeSessionId`,
  `fallbackUsed`, `fallbackReason`, and `hasNativeBackend`/
  `hasExternalBackend`/`hasClearBackend`. `EmeKeyStatusEntry` also carries the
  backend that produced it. ClearKey/external-key sessions classify as
  `clear` when no native platform CDM session was used.

## Capability matrix

| platform | backend | probe source | platform CDM available when | fallback |
| --- | --- | --- | --- | --- |
| Android | `android_mediadrm` | `MediaDrm.isCryptoSchemeSupported` for Widevine `edef8ba9-79d6-4ace-a3c8-27dcd51d21ed`, PlayReady `9a04f079-9840-4286-ab92-e65be0885f95`, ClearKey `e2719d58-a985-b3c9-781a-b030af78d30e`; `MediaDrm(uuid)` + `PROPERTY_SECURITY_LEVEL` probe | scheme supported and `MediaDrm` instance succeeds | FFmpeg external keys |
| Windows | `windows_media_foundation` | registry `PlayReady` keys, `mfplat.dll!MFStartup`, WebView2 Runtime registry, optional `widevinecdm.dll`, compile-time `<mfcontentdecryptionmodule.h>` | SDK headers present AND `CoCreateInstance(CLSID_MFMediaEngineClassFactory)` -> `CreateContentDecryptionModuleFactory` -> `CreateContentDecryptionModuleAccess` -> `CreateContentDecryptionModule` succeeds | FFmpeg external keys |
| Linux | `linux_gstreamer` | `dlopen` `libgstreamer-1.0.so.0` + `gst_init`/`gst_version_string`; `dlopen` `libavcodec.so.{62,61,60,59,58}`/`libavcodec.so` + `avcodec_version`; `access(X_OK)` lookup of `gst-launch-1.0` on `PATH`; reports sibling MSE channel fields (`mseChannel: "rust_browser/mse"`, `gstreamerMse`, `gstreamerMseBackend`, `mseExternalKeyFallback`) | never claims platform CDM (no standard GStreamer CDM decryptor/license plugin bundled) | FFmpeg external keys (`ffmpeg_external_keys`) when `libavcodec`/`ffmpeg` found; shared with `mse_plugin.cc` `addKey` fallback signal |

## Per-platform implementation

### Android (`CdmPlugin.kt`, `MediaDrmCdmController.kt`)

- `CdmPlugin.register(flutterEngine)` creates the `rust_browser/cdm`
  MethodChannel and is called from `MainActivity.configureFlutterEngine`
  alongside the existing `WebViewPlugin.register`; `cleanUpFlutterEngine`
  disposes both plugins.
- MediaDrm work runs on a dedicated single-thread executor, results/events
  posted to the Android main thread.
- `createSession`/`openSession` validate the key-system allowlist, MIME type,
  session type and session id, create `MediaDrm(uuid)`, call
  `openSession()`, attach an API 23+ key-status listener and store sessions by
  string session id.
- `generateRequest` calls `MediaDrm.getKeyRequest(scope, initData, mime,
  keyType, null)` and returns `requestHex`, `requestBytes`, `requestType` and
  `defaultUrl`.
- `updateLicense` calls `MediaDrm.provideKeyResponse(sessionIdBytes,
  response)`, stores optional key set ids, queries `queryKeyStatus` and emits
  `cdmEvents` (`keyStatus`).
- `getKeyStatus` uses `queryKeyStatus`, `closeSession` calls
  `closeSession` + `release`/`close`, `release` releases all sessions.
- Security: fixed key-system UUID allowlist, MIME/session-id validation,
  8 MiB payload limit, no filesystem access, all `MediaDrm`/platform
  exceptions mapped to stable error codes (`UNSUPPORTED_KEY_SYSTEM`,
  `NOT_PROVISIONED`, `DENIED_BY_SERVER`, `RESOURCE_BUSY`, `MEDIA_DRM_ERROR`,
  `NO_SESSION`, `INVALID_ARGS`, `INVALID_MIME`, `INVALID_DATA`).
- Real license server URLs, provisioning challenges and device CDM
  certificates are not bundled; the Dart responder must supply license bytes.

### Windows (`cdm_plugin.h`, `cdm_plugin.cpp`)

- `CdmPlugin` is created in `FlutterWindow::OnCreate` after
  `RegisterPlugins`, using the Flutter engine messenger, and disposed in
  `OnDestroy`. `runner/CMakeLists.txt` adds `cdm_plugin.cpp` and links
  `ole32.lib`, `oleaut32.lib`, `propsys.lib`, `mfplat.lib`, `mfuuid.lib`.
- Compile-time guard: `#if __has_include(<mfcontentdecryptionmodule.h>)` plus
  `mfmediaengine.h`, `mfidl.h`, `mfapi.h`, `propsys.h`, `propvarutil.h` and
  WRL headers enables `RUST_BROWSER_HAS_MF_CDM`. Only this branch uses
  `IMFMediaEngineClassFactory4::CreateContentDecryptionModuleFactory`,
  `IMFContentDecryptionModuleFactory`, `IMFContentDecryptionModuleAccess`,
  `IMFContentDecryptionModule::CreateSession`,
  `IMFContentDecryptionModuleSession::GenerateRequest/Update/GetKeyStatuses/Close`,
  and an `IMFContentDecryptionModuleSessionCallbacks` implementation that emits
  `cdmEvents` (`keyMessage`, `keyStatus`, `sessionCreated`, `sessionClosed`).
- Without SDK headers, the plugin still compiles and registers the channel,
  detects PlayReady/Media Foundation/WebView2/Widevine runtime presence, and
  honestly reports `available: false` with `sdkHeaders: false`, an explanatory
  note and FFmpeg external-key fallback details. `createSession` etc. return
  `UNAVAILABLE` with `{fallback: "ffmpeg_external_keys", ffmpegExternalKeys:
  true}`.
- Even with headers, `available` stays `false` unless a real
  `IMFContentDecryptionModule` is created at runtime from the PlayReady
  runtime; Widevine Windows integration is not implemented.
- Build requirements for the full path: Windows 10 SDK 2004+ headers/libraries
  (Media Foundation CDM + WRL + propsys), a PlayReady-capable Windows runtime,
  and a license server/PlayReady certificate in the host/responder. No
  persistent storage path is configured by this skeleton.

### Linux (`cdm_plugin.h`, `cdm_plugin.cc`)

- `cdm_plugin_new(messenger)` is created in `my_application_activate` after
  `webview_gtk_plugin_new` and disposed in `my_application_dispose`;
  `runner/CMakeLists.txt` adds `cdm_plugin.cc` (already links
  `${CMAKE_DL_LIBS}`).
- `probeCapabilities` dynamically loads GStreamer and FFmpeg libraries with
  `dlopen` (no dev headers required) and checks for `gst-launch-1.0` on
  `PATH` with `access(X_OK)`. It reports `available: false`,
  `platformDetected` based on libraries found, `gstreamerAvailable`,
  `ffmpegAvailable`/`ffmpegExternalKeys`, and `supportsExternalKeys` only when
  `libavcodec` exists. It also reports cross-channel MSE consistency fields:
  `gstreamerMse` (GStreamer runtime present), `mseChannel:
  "rust_browser/mse"`, `gstreamerMseBackend` (`linux_gstreamer` when
  GStreamer loads, otherwise `unavailable`) and `mseExternalKeyFallback`
  (`libavcodec` present), and its notes mention the Linux GStreamer MSE
  plugin's temp-file SourceBuffer/`playbin` playback attempt and shared FFmpeg
  external-key fallback.
- Session operations (`createSession`/`openSession`/`generateRequest`/
  `updateLicense`/`getKeyStatus`) return a clear `UNSUPPORTED`
  `PlatformException` with details
  `{fallback: "ffmpeg_external_keys", ffmpegExternalKeys, externalKeyFallback,
  gstreamerAvailable, gstreamerLaunch, mseChannel: "rust_browser/mse",
  gstreamerMse, mseExternalKeyFallback}`; `closeSession`/`release` respond
  normally and `release` emits a `cdmEvents` event. No platform GStreamer CDM
  decryptor/license plugin is bundled; the FFmpeg external-key path remains
  the decrypt fallback. The sibling `mse_plugin.cc` plugin is registered in
  `my_application.cc`/CMake and advertises `supportsEncrypted: false` with the
  same `ffmpeg_external_keys` fallback signal for `addKey`.

## Security model

- Android: no file access; key systems restricted to the three canonical UUIDs;
  MIME/session ids validated; payload size bounded; all `MediaDrm` exceptions
  caught and mapped; no raw page input reaches `MediaDrm` without validation.
- Windows: registry/file probes are read-only detection; session creation uses
  only the allowlisted PlayReady key system; no license URLs are fetched by
  the native layer (license response bytes come from Dart responder).
- Linux: `dlopen` probing only; never executes `gst-launch-1.0` or external
  commands; session requests fail closed with an explicit unsupported error.
  The sibling `mse_plugin.cc` (`rust_browser/mse`) creates only plugin-owned
  temp files under the system temp `rust_browser_mse` folder and executes no
  shell commands (GStreamer `playbin` is created in-process via `dlopen`).
- Dart: native protocol responses are normalized defensively; malformed
  payloads/hex are rejected with `NativeCdmException`; missing plugins never
  throw from `probeCapabilities` and fall back to FFmpeg external keys.

## Verification and limitations

- `scripts/check_cdm_plugins.sh` statically verifies files, channel name,
  protocol version, method/event coverage, registration and security markers
  across Dart, Android Kotlin, Windows C++ and Linux C++.
- `app/test/native_cdm_channel_test.dart` exercises mocked MethodChannel
  probe/session/license/key-status/close/error/missing-plugin paths, native
  event normalization, registry selection (native vs external-key fallback)
  and adapter license wiring. Existing media CDM tests remain unchanged.
- `app/test/eme_native_cdm_wiring_test.dart` covers native license flow
  (`openSession`/`generateRequest`/`updateLicense`/`getKeyStatus`), external
  key mapping into `addKey`, license transport/callback precedence, mocked
  `rust_browser/cdm` MethodChannel registry selection into the bridge, native
  event stream routing (`keyStatus`/rotation, `keyMessage`, `licenseRenewal`,
  `error`, `sessionClosed`), `UNSUPPORTED`/unavailable fallback with honest
  status, `load`/`update`/multiple sessions/`remove`/`close`, ClearKey backend
  classification, `dispose` cleanup, and HTTP transport header/body/JSON/error
  mapping. Existing `eme_mse_bridge_test.dart`,
  `native_cdm_channel_test.dart` and `media_cdm_codec_test.dart` also pass.
- Static checks only: Android Kotlin was compiled to temporary class files with
  the Gradle-cached `kotlin-compiler-embeddable` against `android-36/android.jar`
  and the cached Flutter embedding jar; Linux `cdm_plugin.cc`,
  `mse_plugin.cc`, and `my_application.cc` were syntax-checked with
  `g++ -std=c++14 -Wall -Werror -fsyntax-only` against Flutter Linux headers
  and GTK3; Windows `cdm_plugin.cpp` fallback branch (no Media Foundation SDK
  headers) was syntax-checked with `g++ -std=c++17` against Flutter C++ wrapper
  headers and temporary Win32 stubs. `scripts/check_cdm_plugins.sh` and
  `scripts/check_mse_plugins.sh` verify channel/method/registration/docs
  consistency. The Windows SDK-enabled (`RUST_BROWSER_HAS_MF_CDM`) branch was
  not compiled with the real Windows SDK/MSVC.
- No Android/Gradle release build, Windows/MSVC build, Linux release build, or
  real-device DRM playback was run. Limitations: actual Widevine/PlayReady/
  ClearKey binaries, device provisioning, L1/L3 certificates, license servers,
  persistent-license storage policy, and Linux GStreamer `playbin` playback
  verification remain external; Windows Widevine and Linux GStreamer platform
  CDM session/decryptor plugins are not bundled; the EME bridge now drives
  native CDM sessions/key status and routes events, but Android/GStreamer
  native CDM decryption output is not yet wired into the Rust MSE rendering
  pipeline (the bundled decrypt path remains FFmpeg external `addKey`, plus
  the Linux MSE `playbin`/temp-file adapter with explicit external-key
  fallback). Native `load` maps to `openSession` with `persistent-license`;
  native key-set persistence itself depends on the platform plugin and is not
  provided by the Dart bridge.
