#!/usr/bin/env bash
# Static consistency checks for the `rust_browser/keystore` MethodChannel
# protocol v1 across Dart, Android Kotlin, iOS Swift and Windows C++.
# This script only inspects source text; it does not compile native code.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/app"
DART="$APP/lib/drm/platform_keystore.dart"
SECURE="$APP/lib/drm/secure_license_store.dart"
ANDROID="$APP/android/app/src/main/kotlin/com/example/rust_browser/KeystorePlugin.kt"
MAIN_ACTIVITY="$APP/android/app/src/main/kotlin/com/example/rust_browser/MainActivity.kt"
IOS="$APP/ios/Runner/KeystorePlugin.swift"
APP_DELEGATE="$APP/ios/Runner/AppDelegate.swift"
WIN_H="$APP/windows/runner/keystore_plugin.h"
WIN_CPP="$APP/windows/runner/keystore_plugin.cpp"
WIN_WINDOW_H="$APP/windows/runner/flutter_window.h"
WIN_WINDOW_CPP="$APP/windows/runner/flutter_window.cpp"
WIN_CMAKE="$APP/windows/runner/CMakeLists.txt"

failures=0
ok() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; failures=$((failures + 1)); }

require_file() {
  if [[ -f "$1" ]]; then ok "file exists: ${1#$ROOT/}"; else fail "missing file: ${1#$ROOT/}"; fi
}

require_pattern() {
  local file="$1" pattern="$2" label="$3"
  if grep -Eq -- "$pattern" "$file"; then
    ok "$label"
  else
    fail "$label (pattern not found in ${file#$ROOT/}: $pattern)"
  fi
}

for f in "$DART" "$SECURE" "$ANDROID" "$MAIN_ACTIVITY" "$IOS" \
         "$APP_DELEGATE" "$WIN_H" "$WIN_CPP" "$WIN_WINDOW_H" \
         "$WIN_WINDOW_CPP" "$WIN_CMAKE"; do
  require_file "$f"
done

METHODS=(isAvailable generateKey encrypt decrypt deleteKey getInfo)

for file in "$DART" "$ANDROID" "$IOS" "$WIN_CPP"; do
  require_pattern "$file" 'rust_browser/keystore' "channel name in ${file#$ROOT/}"
  for m in "${METHODS[@]}"; do
    require_pattern "$file" "\"$m\"|'$m'" "method '$m' in ${file#$ROOT/}"
  done
done

require_pattern "$DART" 'platformKeystoreProtocolVersion\s*=\s*1' 'Dart protocol version 1'
require_pattern "$DART" 'MissingPluginException' 'Dart missing-plugin handling'
require_pattern "$DART" 'decodeKeystoreBytes' 'Dart byte/base64 normalization'
require_pattern "$SECURE" 'secureLicenseStoreMagic' 'encrypted store magic'
require_pattern "$SECURE" 'secureLicenseStoreFormatVersion' 'encrypted store version'
require_pattern "$SECURE" 'EncryptedLicenseFileBackend' 'encrypted file backend'
require_pattern "$SECURE" 'migratePlaintext' 'plaintext migration option'
require_pattern "$SECURE" 'allowInsecurePlaintextFallback' 'explicit fallback flag'
require_pattern "$SECURE" 'rotateKey' 'key rotation support'
require_pattern "$SECURE" 'PLAINTEXT license store - NOT encrypted at rest' 'honest fallback warning'

# Android: AndroidKeyStore AES/GCM key generation and registration.
require_pattern "$ANDROID" 'AndroidKeyStore' 'Android Keystore provider'
require_pattern "$ANDROID" 'KeyGenParameterSpec\.Builder' 'Android KeyGenParameterSpec'
require_pattern "$ANDROID" 'PURPOSE_ENCRYPT or KeyProperties\.PURPOSE_DECRYPT' 'Android purposes'
require_pattern "$ANDROID" 'BLOCK_MODE_GCM' 'Android GCM block mode'
require_pattern "$ANDROID" 'ENCRYPTION_PADDING_NONE' 'Android no padding'
require_pattern "$ANDROID" 'setRandomizedEncryptionRequired\(true\)' 'Android randomized IV'
require_pattern "$ANDROID" 'TRANSFORMATION = "AES/GCM/NoPadding"' 'Android cipher transformation'
require_pattern "$ANDROID" 'Cipher\.getInstance\(TRANSFORMATION\)' 'Android cipher'
require_pattern "$ANDROID" 'fun register\(flutterEngine: FlutterEngine\)' 'Android register helper'
require_pattern "$MAIN_ACTIVITY" 'KeystorePlugin\.register\(flutterEngine\)' 'MainActivity plugin registration'
require_pattern "$MAIN_ACTIVITY" 'keystorePlugin\?\.dispose\(\)' 'MainActivity plugin disposal'

# iOS: Keychain + CryptoKit AES-GCM and AppDelegate registration.
require_pattern "$IOS" 'import CryptoKit' 'iOS CryptoKit import'
require_pattern "$IOS" 'AES\.GCM\.seal' 'iOS AES-GCM seal'
require_pattern "$IOS" 'AES\.GCM\.open' 'iOS AES-GCM open'
require_pattern "$IOS" 'AES\.GCM\.Nonce\(\)' 'iOS randomized nonce'
require_pattern "$IOS" 'kSecClassGenericPassword' 'iOS Keychain generic password'
require_pattern "$IOS" 'kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly' 'iOS Keychain accessibility'
require_pattern "$IOS" 'SecRandomCopyBytes' 'iOS secure random key generation'
require_pattern "$IOS" 'SecItemAdd|SecItemCopyMatching|SecItemDelete' 'iOS Keychain operations'
require_pattern "$APP_DELEGATE" 'KeystorePlugin\.register' 'AppDelegate plugin registration'

# Windows: DPAPI + CMake/FlutterWindow registration.
require_pattern "$WIN_H" 'class KeystorePlugin' 'Windows plugin header'
require_pattern "$WIN_CPP" 'CryptProtectData' 'Windows DPAPI protect'
require_pattern "$WIN_CPP" 'CryptUnprotectData' 'Windows DPAPI unprotect'
require_pattern "$WIN_CPP" 'CRYPTPROTECT_UI_FORBIDDEN' 'Windows DPAPI no UI prompt'
require_pattern "$WIN_CPP" '#if defined\(_WIN32\)' 'Windows Win32 guard'
require_pattern "$WIN_CMAKE" '"keystore_plugin\.cpp"' 'CMake plugin source'
require_pattern "$WIN_CMAKE" '"crypt32\.lib"' 'CMake crypt32 link'
require_pattern "$WIN_WINDOW_H" 'KeystorePlugin' 'FlutterWindow header member'
require_pattern "$WIN_WINDOW_CPP" 'keystore_plugin_->Initialize' 'FlutterWindow plugin initialize'
require_pattern "$WIN_WINDOW_CPP" 'keystore_plugin_->Dispose' 'FlutterWindow plugin dispose'

# No secret logging: native keystore code must not use console/log APIs.
for file in "$ANDROID" "$IOS" "$WIN_CPP" "$DART" "$SECURE"; do
  if grep -Eq '(^|[^A-Za-z0-9_])(Log\.[dvwe]|println\(|NSLog\(|print\(|fprintf\(|printf\(|std::cout|std::cerr)' "$file"; then
    fail "unexpected logging call in ${file#$ROOT/}"
  else
    ok "no logging calls in ${file#$ROOT/}"
  fi
done

if [[ "$failures" -ne 0 ]]; then
  printf '\n%s static keystore check(s) failed\n' "$failures" >&2
  exit 1
fi
printf '\nAll static keystore plugin checks passed.\n'
