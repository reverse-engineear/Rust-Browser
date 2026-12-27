#include "keystore_plugin.h"

#include <flutter/encodable_value.h>
#include <flutter/flutter_engine.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <dpapi.h>
#include <wincrypt.h>
#endif

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <memory>
#include <string>
#include <utility>
#include <vector>

namespace {

constexpr char kChannelName[] = "rust_browser/keystore";
constexpr int kProtocolVersion = 1;
constexpr size_t kMaxPayloadBytes = 16 * 1024 * 1024;
constexpr char kAlgorithm[] = "DPAPI";

bool ValidAlias(const std::string& raw, std::string* normalized) {
  if (normalized == nullptr) return false;
  size_t start = 0;
  size_t end = raw.size();
  while (start < end &&
         (raw[start] == ' ' || raw[start] == '\t' || raw[start] == '\r' ||
          raw[start] == '\n')) {
    start++;
  }
  while (end > start &&
         (raw[end - 1] == ' ' || raw[end - 1] == '\t' || raw[end - 1] == '\r' ||
          raw[end - 1] == '\n')) {
    end--;
  }
  if (start >= end || end - start > 128) return false;
  auto is_alnum = [](char c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
           (c >= '0' && c <= '9');
  };
  if (!is_alnum(raw[start])) return false;
  for (size_t i = start; i < end; i++) {
    char c = raw[i];
    bool ok = is_alnum(c) || c == '.' || c == '_' || c == '-' || c == ':';
    if (!ok) return false;
  }
  *normalized = raw.substr(start, end - start);
  return true;
}

const flutter::EncodableValue* FindArg(const flutter::EncodableMap& args,
                                       const std::string& key) {
  auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) return nullptr;
  return &it->second;
}

bool ReadStringArg(const flutter::EncodableMap& args, const std::string& key,
                   std::string* out) {
  const flutter::EncodableValue* value = FindArg(args, key);
  if (value == nullptr) return false;
  const std::string* str = std::get_if<std::string>(value);
  if (str == nullptr) return false;
  if (out != nullptr) *out = *str;
  return true;
}

bool ReadBytesArg(const flutter::EncodableMap& args, const std::string& base,
                  std::vector<uint8_t>* out);

bool DecodeBase64(const std::string& text, std::vector<uint8_t>* out) {
  if (out == nullptr) return false;
  if (text.empty()) {
    out->clear();
    return true;
  }
#if defined(_WIN32)
  DWORD bytes = 0;
  if (!CryptStringToBinaryA(text.c_str(), static_cast<DWORD>(text.size()),
                            CRYPT_STRING_BASE64, nullptr, &bytes, nullptr,
                            nullptr)) {
    return false;
  }
  out->resize(static_cast<size_t>(bytes));
  if (bytes == 0) return true;
  if (!CryptStringToBinaryA(text.c_str(), static_cast<DWORD>(text.size()),
                            CRYPT_STRING_BASE64, out->data(), &bytes, nullptr,
                            nullptr)) {
    out->clear();
    return false;
  }
  out->resize(static_cast<size_t>(bytes));
  return true;
#else
  return false;
#endif
}

bool ReadBytesValue(const flutter::EncodableValue& value,
                    std::vector<uint8_t>* out) {
  if (out == nullptr) return false;
  if (const auto* bytes = std::get_if<std::vector<uint8_t>>(&value)) {
    *out = *bytes;
    return true;
  }
  if (const auto* str = std::get_if<std::string>(&value)) {
    if (DecodeBase64(*str, out)) return true;
    // Also accept an even-length hex string (optionally 0x-prefixed).
    std::string clean = *str;
    if (clean.size() >= 2 && clean[0] == '0' &&
        (clean[1] == 'x' || clean[1] == 'X')) {
      clean = clean.substr(2);
    }
    if (clean.empty()) {
      out->clear();
      return true;
    }
    if (clean.size() % 2 != 0) return false;
    std::vector<uint8_t> decoded;
    decoded.reserve(clean.size() / 2);
    auto nibble = [](char c) -> int {
      if (c >= '0' && c <= '9') return c - '0';
      if (c >= 'a' && c <= 'f') return c - 'a' + 10;
      if (c >= 'A' && c <= 'F') return c - 'A' + 10;
      return -1;
    };
    for (size_t i = 0; i < clean.size(); i += 2) {
      int hi = nibble(clean[i]);
      int lo = nibble(clean[i + 1]);
      if (hi < 0 || lo < 0) return false;
      decoded.push_back(static_cast<uint8_t>((hi << 4) | lo));
    }
    *out = std::move(decoded);
    return true;
  }
  if (const auto* list = std::get_if<flutter::EncodableList>(&value)) {
    std::vector<uint8_t> decoded;
    decoded.reserve(list->size());
    for (const auto& item : *list) {
      int32_t v = 0;
      if (const auto* i32 = std::get_if<int32_t>(&item)) {
        v = *i32;
      } else if (const auto* i64 = std::get_if<int64_t>(&item)) {
        if (*i64 < 0 || *i64 > 255) return false;
        v = static_cast<int32_t>(*i64);
      } else {
        return false;
      }
      if (v < 0 || v > 255) return false;
      decoded.push_back(static_cast<uint8_t>(v));
    }
    *out = std::move(decoded);
    return true;
  }
  return false;
}

bool ReadBytesArg(const flutter::EncodableMap& args, const std::string& base,
                  std::vector<uint8_t>* out) {
  if (out == nullptr) return false;
  const flutter::EncodableValue* direct =
      FindArg(args, base + "Bytes");
  if (direct == nullptr) direct = FindArg(args, base);
  if (direct != nullptr && ReadBytesValue(*direct, out)) return true;
  std::string b64;
  if (ReadStringArg(args, base + "Base64", &b64)) {
    return DecodeBase64(b64, out);
  }
  return false;
}

#if defined(_WIN32)
std::string Base64Encode(const std::vector<uint8_t>& data) {
  if (data.empty()) return std::string();
  DWORD chars = 0;
  DWORD flags = CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF;
  if (!CryptBinaryToStringA(data.data(), static_cast<DWORD>(data.size()), flags,
                            nullptr, &chars)) {
    return std::string();
  }
  std::string out(static_cast<size_t>(chars), '\0');
  if (!CryptBinaryToStringA(data.data(), static_cast<DWORD>(data.size()), flags,
                            out.empty() ? nullptr : &out[0], &chars)) {
    return std::string();
  }
  while (!out.empty() && out.back() == '\0') out.pop_back();
  return out;
}

void ZeroBytes(std::vector<uint8_t>* data) {
  if (data == nullptr || data->empty()) return;
  SecureZeroMemory(data->data(), data->size());
  data->clear();
}

bool ProtectWithDpapi(const std::vector<uint8_t>& plaintext,
                      const std::string& alias,
                      std::vector<uint8_t>* ciphertext) {
  if (ciphertext == nullptr) return false;
  DATA_BLOB in;
  in.cbData = static_cast<DWORD>(plaintext.size());
  in.pbData =
      plaintext.empty()
          ? nullptr
          : const_cast<BYTE*>(reinterpret_cast<const BYTE*>(plaintext.data()));
  DATA_BLOB entropy;
  entropy.cbData = static_cast<DWORD>(alias.size());
  entropy.pbData = alias.empty()
                       ? nullptr
                       : const_cast<BYTE*>(
                             reinterpret_cast<const BYTE*>(alias.data()));
  DATA_BLOB out;
  out.cbData = 0;
  out.pbData = nullptr;
  BOOL ok = CryptProtectData(&in, L"rust_browser DRM license store", &entropy,
                             nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN, &out);
  if (!ok) return false;
  ciphertext->assign(out.pbData, out.pbData + out.cbData);
  if (out.pbData != nullptr) {
    ZeroMemory(out.pbData, out.cbData);
    LocalFree(out.pbData);
  }
  return true;
}

bool UnprotectWithDpapi(const std::vector<uint8_t>& ciphertext,
                        const std::string& alias,
                        std::vector<uint8_t>* plaintext) {
  if (plaintext == nullptr || ciphertext.empty()) return false;
  DATA_BLOB in;
  in.cbData = static_cast<DWORD>(ciphertext.size());
  in.pbData =
      const_cast<BYTE*>(reinterpret_cast<const BYTE*>(ciphertext.data()));
  DATA_BLOB entropy;
  entropy.cbData = static_cast<DWORD>(alias.size());
  entropy.pbData = alias.empty()
                       ? nullptr
                       : const_cast<BYTE*>(
                             reinterpret_cast<const BYTE*>(alias.data()));
  DATA_BLOB out;
  out.cbData = 0;
  out.pbData = nullptr;
  BOOL ok = CryptUnprotectData(&in, nullptr, &entropy, nullptr, nullptr,
                               CRYPTPROTECT_UI_FORBIDDEN, &out);
  if (!ok) return false;
  plaintext->assign(out.pbData, out.pbData + out.cbData);
  if (out.pbData != nullptr) {
    ZeroMemory(out.pbData, out.cbData);
    LocalFree(out.pbData);
  }
  return true;
}
#endif

flutter::EncodableMap AvailabilityMap() {
  flutter::EncodableMap out;
  out[flutter::EncodableValue("protocolVersion")] =
      flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
  out[flutter::EncodableValue("platform")] = flutter::EncodableValue("windows");
  out[flutter::EncodableValue("backend")] =
      flutter::EncodableValue("windows_dpapi");
  out[flutter::EncodableValue("algorithm")] =
      flutter::EncodableValue(kAlgorithm);
  out[flutter::EncodableValue("hardwareBacked")] = flutter::EncodableValue(false);
  out[flutter::EncodableValue("secureEnclave")] = flutter::EncodableValue(false);
#if defined(_WIN32)
  out[flutter::EncodableValue("available")] = flutter::EncodableValue(true);
  out[flutter::EncodableValue("keyProtection")] =
      flutter::EncodableValue("Windows DPAPI (CurrentUser scope)");
  out[flutter::EncodableValue("reason")] = flutter::EncodableValue(
      "Windows DPAPI user-scope encryption with alias as optional entropy; "
      "tied to the current Windows user profile, not a hardware keystore");
#else
  out[flutter::EncodableValue("available")] = flutter::EncodableValue(false);
  out[flutter::EncodableValue("code")] =
      flutter::EncodableValue("UNSUPPORTED");
  out[flutter::EncodableValue("reason")] =
      flutter::EncodableValue("Windows DPAPI plugin requires Win32");
#endif
  return out;
}

}  // namespace

struct KeystorePlugin::Impl {
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel;
  bool disposed = false;

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    const std::string& method = call.method_name();
    const flutter::EncodableMap* args = nullptr;
    if (call.arguments() != nullptr) {
      args = std::get_if<flutter::EncodableMap>(call.arguments());
    }
    static const flutter::EncodableMap kEmptyArgs;
    if (args == nullptr) args = &kEmptyArgs;

    int protocol = kProtocolVersion;
    if (const flutter::EncodableValue* pv =
            FindArg(*args, "protocolVersion")) {
      if (const auto* i32 = std::get_if<int32_t>(pv)) {
        protocol = *i32;
      } else if (const auto* i64 = std::get_if<int64_t>(pv)) {
        protocol = static_cast<int>(*i64);
      }
    }
    if (protocol != kProtocolVersion) {
      result->Error("UNSUPPORTED_PROTOCOL",
                    "Unsupported protocolVersion " + std::to_string(protocol));
      return;
    }

    if (method == "isAvailable") {
      result->Success(flutter::EncodableValue(AvailabilityMap()));
      return;
    }
    if (method == "getInfo") {
      HandleGetInfo(*args, std::move(result));
      return;
    }
    if (method == "generateKey") {
      HandleGenerateKey(*args, std::move(result));
      return;
    }
    if (method == "encrypt") {
      HandleEncrypt(*args, std::move(result));
      return;
    }
    if (method == "decrypt") {
      HandleDecrypt(*args, std::move(result));
      return;
    }
    if (method == "deleteKey") {
      HandleDeleteKey(*args, std::move(result));
      return;
    }
    result->NotImplemented();
  }

  bool RequireAlias(const flutter::EncodableMap& args, std::string* alias,
                    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>&
                        result) {
    std::string raw;
    if (!ReadStringArg(args, "alias", &raw)) {
      result->Error("INVALID_ARGS", "Missing alias");
      return false;
    }
    if (!ValidAlias(raw, alias)) {
      result->Error("INVALID_ARGS", "Invalid keystore alias");
      return false;
    }
    return true;
  }

  void HandleGetInfo(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    flutter::EncodableMap out = AvailabilityMap();
    std::string raw;
    if (ReadStringArg(args, "alias", &raw) && !raw.empty()) {
      std::string alias;
      if (!ValidAlias(raw, &alias)) {
        result->Error("INVALID_ARGS", "Invalid keystore alias");
        return;
      }
      out[flutter::EncodableValue("alias")] = flutter::EncodableValue(alias);
#if defined(_WIN32)
      out[flutter::EncodableValue("aliasExists")] =
          flutter::EncodableValue(true);
      out[flutter::EncodableValue("aliasKeyPersistent")] =
          flutter::EncodableValue(false);
      out[flutter::EncodableValue("note")] = flutter::EncodableValue(
          "DPAPI derives protection from the current Windows user profile; "
          "the alias is bound as optional entropy and no per-alias key is "
          "persisted");
#else
      out[flutter::EncodableValue("aliasExists")] =
          flutter::EncodableValue(false);
#endif
    }
    result->Success(flutter::EncodableValue(out));
  }

  void HandleGenerateKey(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string alias;
    if (!RequireAlias(args, &alias, result)) return;
    flutter::EncodableMap out;
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("alias")] = flutter::EncodableValue(alias);
    out[flutter::EncodableValue("created")] = flutter::EncodableValue(false);
    out[flutter::EncodableValue("persisted")] = flutter::EncodableValue(false);
    out[flutter::EncodableValue("algorithm")] =
        flutter::EncodableValue(kAlgorithm);
    out[flutter::EncodableValue("hardwareBacked")] =
        flutter::EncodableValue(false);
    out[flutter::EncodableValue("note")] = flutter::EncodableValue(
        "DPAPI uses Windows user credentials; alias is bound as optional "
        "entropy on each encrypt/decrypt");
    result->Success(flutter::EncodableValue(out));
  }

  void HandleDeleteKey(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string alias;
    if (!RequireAlias(args, &alias, result)) return;
    flutter::EncodableMap out;
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("alias")] = flutter::EncodableValue(alias);
    out[flutter::EncodableValue("deleted")] = flutter::EncodableValue(false);
    out[flutter::EncodableValue("persisted")] = flutter::EncodableValue(false);
    out[flutter::EncodableValue("note")] = flutter::EncodableValue(
        "DPAPI manages user-scope master keys; no per-alias key material is "
        "stored or deleted");
    result->Success(flutter::EncodableValue(out));
  }

  void HandleEncrypt(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string alias;
    if (!RequireAlias(args, &alias, result)) return;
    std::vector<uint8_t> plaintext;
    if (!ReadBytesArg(args, "plaintext", &plaintext)) {
      result->Error("INVALID_ARGS", "Missing plaintext bytes");
      return;
    }
    if (plaintext.size() > kMaxPayloadBytes) {
      ZeroBytes(&plaintext);
      result->Error("PAYLOAD_TOO_LARGE",
                    "Plaintext exceeds maximum payload size");
      return;
    }
#if defined(_WIN32)
    std::vector<uint8_t> ciphertext;
    bool ok = ProtectWithDpapi(plaintext, alias, &ciphertext);
    ZeroBytes(&plaintext);
    if (!ok) {
      result->Error("ENCRYPT_FAILED", "Windows DPAPI encryption failed");
      return;
    }
    std::string ciphertext_b64 = Base64Encode(ciphertext);
    if (ciphertext_b64.empty() && !ciphertext.empty()) {
      result->Error("ENCRYPT_FAILED", "Failed to encode DPAPI ciphertext");
      return;
    }
    flutter::EncodableMap out;
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("alias")] = flutter::EncodableValue(alias);
    out[flutter::EncodableValue("algorithm")] =
        flutter::EncodableValue(kAlgorithm);
    out[flutter::EncodableValue("ciphertextBase64")] =
        flutter::EncodableValue(ciphertext_b64);
    out[flutter::EncodableValue("nonceBase64")] =
        flutter::EncodableValue("");
    out[flutter::EncodableValue("macBase64")] = flutter::EncodableValue("");
    out[flutter::EncodableValue("ciphertextLength")] =
        flutter::EncodableValue(static_cast<int32_t>(ciphertext.size()));
    result->Success(flutter::EncodableValue(out));
#else
    ZeroBytes(&plaintext);
    result->Error("KEYSTORE_UNAVAILABLE",
                  "Windows DPAPI plugin requires Win32");
#endif
  }

  void HandleDecrypt(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string alias;
    if (!RequireAlias(args, &alias, result)) return;
    std::vector<uint8_t> ciphertext;
    if (!ReadBytesArg(args, "ciphertext", &ciphertext)) {
      result->Error("INVALID_ARGS", "Missing ciphertext bytes");
      return;
    }
    if (ciphertext.empty() || ciphertext.size() > kMaxPayloadBytes + 4096) {
      result->Error("INVALID_ARGS", "Invalid ciphertext size");
      return;
    }
#if defined(_WIN32)
    std::vector<uint8_t> plaintext;
    if (!UnprotectWithDpapi(ciphertext, alias, &plaintext)) {
      result->Error(
          "AUTH_FAILED",
          "Windows DPAPI decryption/authentication failed (wrong user, "
          "tampered data or alias)");
      return;
    }
    if (plaintext.size() > kMaxPayloadBytes) {
      ZeroBytes(&plaintext);
      result->Error("PAYLOAD_TOO_LARGE",
                    "Decrypted payload exceeds maximum size");
      return;
    }
    std::string plaintext_b64 = Base64Encode(plaintext);
    size_t plaintext_len = plaintext.size();
    ZeroBytes(&plaintext);
    flutter::EncodableMap out;
    out[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    out[flutter::EncodableValue("alias")] = flutter::EncodableValue(alias);
    out[flutter::EncodableValue("algorithm")] =
        flutter::EncodableValue(kAlgorithm);
    out[flutter::EncodableValue("plaintextBase64")] =
        flutter::EncodableValue(plaintext_b64);
    out[flutter::EncodableValue("plaintextLength")] =
        flutter::EncodableValue(static_cast<int32_t>(plaintext_len));
    result->Success(flutter::EncodableValue(out));
#else
    result->Error("KEYSTORE_UNAVAILABLE",
                  "Windows DPAPI plugin requires Win32");
#endif
  }
};

KeystorePlugin::KeystorePlugin() = default;

KeystorePlugin::~KeystorePlugin() { Dispose(); }

bool KeystorePlugin::Initialize(flutter::FlutterEngine* engine) {
  if (engine == nullptr) return false;
  impl_ = std::make_unique<Impl>();
  impl_->channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          engine->messenger(), kChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  impl_->channel->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (impl_) impl_->HandleMethodCall(call, std::move(result));
      });
  return true;
}

void KeystorePlugin::Dispose() {
  if (!impl_) return;
  impl_->disposed = true;
  if (impl_->channel) {
    impl_->channel->SetMethodCallHandler(nullptr);
    impl_->channel.reset();
  }
  impl_.reset();
}
