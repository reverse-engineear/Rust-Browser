#ifndef RUNNER_KEYSTORE_PLUGIN_H_
#define RUNNER_KEYSTORE_PLUGIN_H_

#include <memory>

namespace flutter {
class FlutterEngine;
}

// Native Windows implementation of the `rust_browser/keystore` MethodChannel
// protocol version 1.
//
// Uses Windows DPAPI (`CryptProtectData`/`CryptUnprotectData`, CurrentUser
// scope, `CRYPTPROTECT_UI_FORBIDDEN`) with the alias bound as optional
// entropy. Every encryption produces a fresh DPAPI blob; the blob is returned
// as `ciphertext` with empty `nonce`/`mac` fields because DPAPI embeds its own
// integrity/authentication metadata.
//
// Honest caveat: DPAPI protects data using the current Windows user's
// credentials/profile, not a dedicated hardware keystore; `generateKey` does
// not create persistent per-alias key material (the alias only acts as
// entropy), and `hardwareBacked` is reported as false. A user who can decrypt
// data as the same Windows user (or an administrator with profile secrets) can
// decrypt the blob.
//
// Compiled only on Win32; non-Windows builds report `available: false`.
class KeystorePlugin {
 public:
  KeystorePlugin();
  ~KeystorePlugin();

  KeystorePlugin(const KeystorePlugin&) = delete;
  KeystorePlugin& operator=(const KeystorePlugin&) = delete;

  // Registers the MethodChannel handler on |engine|.
  bool Initialize(flutter::FlutterEngine* engine);

  // Unregisters the MethodChannel handler.
  void Dispose();

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_KEYSTORE_PLUGIN_H_
