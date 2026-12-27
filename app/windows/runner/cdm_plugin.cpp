#include "cdm_plugin.h"

#include <flutter/encodable_value.h>
#include <flutter/flutter_engine.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <windows.h>

#include <objbase.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <cwchar>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#if defined(__has_include)
#if __has_include(<mfcontentdecryptionmodule.h>) && \
    __has_include(<mfmediaengine.h>) && __has_include(<mfidl.h>) && \
    __has_include(<mfapi.h>) && __has_include(<propsys.h>) && \
    __has_include(<propvarutil.h>) && __has_include(<wrl/client.h>) && \
    __has_include(<wrl/implements.h>)
#define RUST_BROWSER_HAS_MF_CDM 1
#include <mfapi.h>
#include <mfcontentdecryptionmodule.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfmediaengine.h>
#include <oleauto.h>
#include <propsys.h>
#include <propvarutil.h>
#include <wrl/client.h>
#include <wrl/implements.h>
#endif
#endif
#ifndef RUST_BROWSER_HAS_MF_CDM
#define RUST_BROWSER_HAS_MF_CDM 0
#endif

namespace {

constexpr char kChannelName[] = "rust_browser/cdm";
constexpr char kProtocolVersion = 1;
constexpr size_t kMaxPayloadBytes = 8 * 1024 * 1024;

std::wstring Utf8ToWide(const std::string& value) {
  if (value.empty()) {
    return std::wstring();
  }
  int size = MultiByteToWideChar(CP_UTF8, 0, value.data(),
                                 static_cast<int>(value.size()), nullptr, 0);
  if (size <= 0) {
    return std::wstring();
  }
  std::wstring result(static_cast<size_t>(size), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, value.data(), static_cast<int>(value.size()),
                      &result[0], size);
  return result;
}

std::string WideToUtf8(const wchar_t* value) {
  if (value == nullptr || value[0] == L'\0') {
    return std::string();
  }
  int size = WideCharToMultiByte(CP_UTF8, 0, value, -1, nullptr, 0, nullptr,
                                 nullptr);
  if (size <= 1) {
    return std::string();
  }
  std::string result(static_cast<size_t>(size - 1), '\0');
  WideCharToMultiByte(CP_UTF8, 0, value, -1, &result[0], size - 1, nullptr,
                      nullptr);
  return result;
}

std::string WideToUtf8(const std::wstring& value) {
  return WideToUtf8(value.c_str());
}

std::string HrToString(HRESULT hr) {
  char buffer[32] = {0};
  std::snprintf(buffer, sizeof(buffer), "0x%08lx",
                static_cast<unsigned long>(hr));
  return std::string(buffer);
}

std::string EncodeHex(const uint8_t* data, size_t size) {
  static const char kHex[] = "0123456789abcdef";
  std::string out;
  out.reserve(size * 2);
  for (size_t i = 0; i < size; i++) {
    uint8_t value = data[i];
    out.push_back(kHex[value >> 4]);
    out.push_back(kHex[value & 0x0f]);
  }
  return out;
}

bool DecodeHexString(const std::string& raw, std::vector<uint8_t>* out) {
  if (out == nullptr) {
    return false;
  }
  out->clear();
  std::string clean;
  clean.reserve(raw.size());
  size_t start = 0;
  if (raw.size() >= 2 && raw[0] == '0' && (raw[1] == 'x' || raw[1] == 'X')) {
    start = 2;
  }
  for (size_t i = start; i < raw.size(); i++) {
    char c = raw[i];
    if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
      continue;
    }
    clean.push_back(c);
  }
  if (clean.empty()) {
    return true;
  }
  if (clean.size() % 2 == 1) {
    clean.insert(clean.begin(), '0');
  }
  if (clean.size() / 2 > kMaxPayloadBytes) {
    return false;
  }
  out->reserve(clean.size() / 2);
  auto hex_value = [](char c) -> int {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
  };
  for (size_t i = 0; i < clean.size(); i += 2) {
    int hi = hex_value(clean[i]);
    int lo = hex_value(clean[i + 1]);
    if (hi < 0 || lo < 0) {
      out->clear();
      return false;
    }
    out->push_back(static_cast<uint8_t>((hi << 4) | lo));
  }
  return true;
}

std::wstring ReadRegistryString(HKEY root, const wchar_t* subkey,
                                const wchar_t* value_name) {
  DWORD type = 0;
  DWORD size = 0;
  if (RegGetValueW(root, subkey, value_name, RRF_RT_REG_SZ, &type, nullptr,
                   &size) != ERROR_SUCCESS ||
      size == 0) {
    return std::wstring();
  }
  std::wstring result(size / sizeof(wchar_t), L'\0');
  if (RegGetValueW(root, subkey, value_name, RRF_RT_REG_SZ, &type, &result[0],
                   &size) != ERROR_SUCCESS) {
    return std::wstring();
  }
  while (!result.empty() && result.back() == L'\0') {
    result.pop_back();
  }
  return result;
}

bool RegistryKeyExists(HKEY root, const wchar_t* subkey) {
  HKEY key = nullptr;
  LONG result = RegOpenKeyExW(root, subkey, 0, KEY_READ, &key);
  if (result == ERROR_SUCCESS) {
    if (key != nullptr) {
      RegCloseKey(key);
    }
    return true;
  }
  return false;
}

std::wstring FindWebView2RuntimeVersionFromRegistry() {
  const wchar_t* subkeys[] = {
      L"SOFTWARE\\WOW6432Node\\Microsoft\\EdgeUpdate\\Clients\\"
      L"{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}",
      L"SOFTWARE\\Microsoft\\EdgeUpdate\\Clients\\"
      L"{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}",
  };
  for (const wchar_t* subkey : subkeys) {
    std::wstring version = ReadRegistryString(HKEY_LOCAL_MACHINE, subkey, L"pv");
    if (!version.empty() && version != L"0.0.0.0") {
      return version;
    }
    version = ReadRegistryString(HKEY_CURRENT_USER, subkey, L"pv");
    if (!version.empty() && version != L"0.0.0.0") {
      return version;
    }
  }
  return std::wstring();
}

bool DetectWebView2Runtime() {
  return !FindWebView2RuntimeVersionFromRegistry().empty();
}

bool DetectPlayReadyRuntime() {
  const wchar_t* keys[] = {
      L"SOFTWARE\\Microsoft\\PlayReady",
      L"SOFTWARE\\WOW6432Node\\Microsoft\\PlayReady",
      L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\PlayReady",
  };
  for (const wchar_t* key : keys) {
    if (RegistryKeyExists(HKEY_LOCAL_MACHINE, key) ||
        RegistryKeyExists(HKEY_CURRENT_USER, key)) {
      return true;
    }
  }
  wchar_t system_dir[MAX_PATH] = {0};
  if (GetSystemDirectoryW(system_dir, MAX_PATH) > 0) {
    std::wstring candidate =
        std::wstring(system_dir) + L"\\PlayReady\\PlayReady.dll";
    if (GetFileAttributesW(candidate.c_str()) != INVALID_FILE_ATTRIBUTES) {
      return true;
    }
  }
  return false;
}

bool DetectMediaFoundationRuntime() {
  HMODULE mfplat = LoadLibraryW(L"mfplat.dll");
  if (mfplat == nullptr) {
    return false;
  }
  bool has_startup = GetProcAddress(mfplat, "MFStartup") != nullptr;
  FreeLibrary(mfplat);
  return has_startup;
}

bool DetectWidevineRuntime() {
  const wchar_t* keys[] = {
      L"SOFTWARE\\Google\\Widevine",
      L"SOFTWARE\\WOW6432Node\\Google\\Widevine",
  };
  for (const wchar_t* key : keys) {
    if (RegistryKeyExists(HKEY_LOCAL_MACHINE, key) ||
        RegistryKeyExists(HKEY_CURRENT_USER, key)) {
      return true;
    }
  }
  wchar_t module_path[MAX_PATH] = {0};
  DWORD length = GetModuleFileNameW(nullptr, module_path, MAX_PATH);
  if (length > 0 && length < MAX_PATH) {
    std::wstring full(module_path, length);
    size_t slash = full.find_last_of(L"\\/");
    if (slash != std::wstring::npos) {
      std::wstring candidate =
          full.substr(0, slash + 1) + L"widevinecdm.dll";
      if (GetFileAttributesW(candidate.c_str()) != INVALID_FILE_ATTRIBUTES) {
        return true;
      }
    }
  }
  return false;
}

struct RuntimeInfo {
  bool has_sdk = false;
  bool playready_runtime = false;
  bool media_foundation_runtime = false;
  bool webview2_runtime = false;
  bool widevine_runtime = false;
  bool cdm_available = false;
  std::string cdm_error;
};

const flutter::EncodableValue* FindMapValue(const flutter::EncodableMap& map,
                                            const char* key) {
  auto it = map.find(flutter::EncodableValue(std::string(key)));
  if (it == map.end()) {
    return nullptr;
  }
  return &it->second;
}

std::string MapString(const flutter::EncodableMap& map, const char* key,
                      const std::string& fallback = std::string()) {
  const flutter::EncodableValue* value = FindMapValue(map, key);
  if (value == nullptr) {
    return fallback;
  }
  if (const std::string* str = std::get_if<std::string>(value)) {
    return *str;
  }
  return fallback;
}

bool MapBool(const flutter::EncodableMap& map, const char* key,
             bool fallback) {
  const flutter::EncodableValue* value = FindMapValue(map, key);
  if (value == nullptr) {
    return fallback;
  }
  if (const bool* flag = std::get_if<bool>(value)) {
    return *flag;
  }
  return fallback;
}

int64_t MapInt(const flutter::EncodableMap& map, const char* key,
               int64_t fallback) {
  const flutter::EncodableValue* value = FindMapValue(map, key);
  if (value == nullptr) {
    return fallback;
  }
  if (const int32_t* i32 = std::get_if<int32_t>(value)) {
    return *i32;
  }
  if (const int64_t* i64 = std::get_if<int64_t>(value)) {
    return *i64;
  }
  if (const double* d = std::get_if<double>(value)) {
    return static_cast<int64_t>(*d);
  }
  return fallback;
}

// Parses a byte payload from either a bytes field (Uint8List/vector<uint8_t>)
// or a hex string field. Returns false only when a present payload is invalid.
bool ParseByteField(const flutter::EncodableMap& args, const char* bytes_key,
                    const char* hex_key, std::vector<uint8_t>* out,
                    bool* present, std::string* error) {
  if (present != nullptr) *present = false;
  if (out != nullptr) out->clear();
  if (error != nullptr) error->clear();
  const flutter::EncodableValue* hex_value =
      hex_key != nullptr ? FindMapValue(args, hex_key) : nullptr;
  if (hex_value != nullptr) {
    if (const std::string* hex = std::get_if<std::string>(hex_value)) {
      if (!hex->empty()) {
        std::vector<uint8_t> decoded;
        if (!DecodeHexString(*hex, &decoded)) {
          if (error != nullptr) {
            *error = std::string("Invalid hex payload in ") + hex_key;
          }
          return false;
        }
        if (out != nullptr) *out = decoded;
        if (present != nullptr) *present = true;
        return true;
      }
    }
  }
  const flutter::EncodableValue* bytes_value =
      bytes_key != nullptr ? FindMapValue(args, bytes_key) : nullptr;
  if (bytes_value == nullptr) {
    return true;
  }
  if (const std::vector<uint8_t>* bytes =
          std::get_if<std::vector<uint8_t>>(bytes_value)) {
    if (bytes->size() > kMaxPayloadBytes) {
      if (error != nullptr) *error = "Payload too large";
      return false;
    }
    if (out != nullptr) *out = *bytes;
    if (present != nullptr) *present = true;
    return true;
  }
  if (const std::string* str = std::get_if<std::string>(bytes_value)) {
    std::vector<uint8_t> decoded;
    if (!DecodeHexString(*str, &decoded)) {
      if (error != nullptr) {
        *error = std::string("Invalid payload in ") + bytes_key;
      }
      return false;
    }
    if (out != nullptr) *out = decoded;
    if (present != nullptr) *present = true;
    return true;
  }
  if (error != nullptr) {
    *error = std::string("Unsupported payload type in ") + bytes_key;
  }
  return false;
}

flutter::EncodableMap FallbackDetails(const RuntimeInfo& info) {
  flutter::EncodableMap details;
  details[flutter::EncodableValue("fallback")] =
      flutter::EncodableValue("ffmpeg_external_keys");
  details[flutter::EncodableValue("ffmpegExternalKeys")] =
      flutter::EncodableValue(true);
  details[flutter::EncodableValue("externalKeyFallback")] =
      flutter::EncodableValue(true);
  details[flutter::EncodableValue("sdkHeaders")] =
      flutter::EncodableValue(info.has_sdk);
  details[flutter::EncodableValue("playReadyRuntime")] =
      flutter::EncodableValue(info.playready_runtime);
  details[flutter::EncodableValue("mediaFoundationRuntime")] =
      flutter::EncodableValue(info.media_foundation_runtime);
  details[flutter::EncodableValue("webView2Runtime")] =
      flutter::EncodableValue(info.webview2_runtime);
  return details;
}

std::string RuntimeNotes(const RuntimeInfo& info) {
  if (info.cdm_available) {
    return "Windows Media Foundation/PlayReady CDM available via "
           "IMFContentDecryptionModule; license server/session policy remain "
           "external";
  }
  std::string notes = "Windows Media Foundation platform CDM unavailable";
  if (!info.has_sdk) {
    notes += " (<mfcontentdecryptionmodule.h> SDK headers not available at "
             "build time)";
  } else if (!info.cdm_error.empty()) {
    notes += " (" + info.cdm_error + ")";
  }
  if (!info.playready_runtime) {
    notes += "; PlayReady runtime registry/file not detected";
  }
  if (!info.media_foundation_runtime) {
    notes += "; Media Foundation runtime (mfplat!MFStartup) not detected";
  }
  if (info.webview2_runtime) {
    notes += "; WebView2 Runtime detected";
  }
  notes += "; FFmpeg external-key fallback applies";
  return notes;
}

#if RUST_BROWSER_HAS_MF_CDM
using Microsoft::WRL::ComPtr;

class CdmSessionCallbacks
    : public Microsoft::WRL::RuntimeClass<
          Microsoft::WRL::RuntimeClassFlags<Microsoft::WRL::ClassicCom>,
          IMFContentDecryptionModuleSessionCallbacks> {
 public:
  using Callback = std::function<void(const std::string& event_type,
                                      const std::vector<uint8_t>& data,
                                      const std::string& destination_url)>;

  CdmSessionCallbacks(std::string session_id, Callback callback)
      : session_id_(std::move(session_id)), callback_(std::move(callback)) {}

  STDMETHODIMP KeyMessage(MF_MEDIAKEYSESSION_MESSAGETYPE message_type,
                          const BYTE* message, DWORD message_size,
                          LPCWSTR destination_url) override {
    std::vector<uint8_t> bytes;
    if (message != nullptr && message_size > 0) {
      bytes.assign(message, message + message_size);
    }
    std::string destination =
        destination_url != nullptr ? WideToUtf8(destination_url) : "";
    {
      std::lock_guard<std::mutex> lock(mutex_);
      last_message_ = bytes;
      last_destination_url_ = destination;
      last_message_type_ = static_cast<int>(message_type);
    }
    if (callback_) {
      callback_("keyMessage", bytes, destination);
    }
    return S_OK;
  }

  STDMETHODIMP KeyStatusChanged() override {
    if (callback_) {
      callback_("keyStatus", std::vector<uint8_t>(), std::string());
    }
    return S_OK;
  }

  std::vector<uint8_t> TakeLastMessage(std::string* destination_url,
                                       int* message_type) {
    std::lock_guard<std::mutex> lock(mutex_);
    std::vector<uint8_t> out = last_message_;
    if (destination_url != nullptr) *destination_url = last_destination_url_;
    if (message_type != nullptr) *message_type = last_message_type_;
    last_message_.clear();
    last_destination_url_.clear();
    last_message_type_ = 0;
    return out;
  }

  const std::string& session_id() const { return session_id_; }

 private:
  std::string session_id_;
  Callback callback_;
  std::mutex mutex_;
  std::vector<uint8_t> last_message_;
  std::string last_destination_url_;
  int last_message_type_ = 0;
};

HRESULT CreateMediaFoundationCdm(const std::wstring& key_system,
                                 ComPtr<IMFContentDecryptionModule>* out_cdm,
                                 std::string* error) {
  if (out_cdm == nullptr) {
    return E_POINTER;
  }
  out_cdm->Reset();
  ComPtr<IMFMediaEngineClassFactory4> class_factory;
  HRESULT hr = CoCreateInstance(CLSID_MFMediaEngineClassFactory, nullptr,
                                CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(class_factory.GetAddressOf()));
  if (FAILED(hr) || !class_factory) {
    if (error != nullptr) {
      *error = "CoCreateInstance(CLSID_MFMediaEngineClassFactory) failed " +
               HrToString(hr);
    }
    return FAILED(hr) ? hr : E_FAIL;
  }
  ComPtr<IMFContentDecryptionModuleFactory> cdm_factory;
  hr = class_factory->CreateContentDecryptionModuleFactory(
      key_system.c_str(), IID_PPV_ARGS(cdm_factory.GetAddressOf()));
  if (FAILED(hr) || !cdm_factory) {
    if (error != nullptr) {
      *error = "CreateContentDecryptionModuleFactory failed " + HrToString(hr);
    }
    return FAILED(hr) ? hr : E_FAIL;
  }
  if (!cdm_factory->IsTypeSupported(key_system.c_str(), nullptr)) {
    if (error != nullptr) {
      *error = "Media Foundation CDM factory does not support key system";
    }
    return E_FAIL;
  }
  ComPtr<IPropertyStore> access_config;
  hr = PSCreateMemoryPropertyStore(IID_PPV_ARGS(access_config.GetAddressOf()));
  if (FAILED(hr) || !access_config) {
    if (error != nullptr) {
      *error = "PSCreateMemoryPropertyStore(access) failed " + HrToString(hr);
    }
    return FAILED(hr) ? hr : E_FAIL;
  }
  BSTR* init_types = static_cast<BSTR*>(CoTaskMemAlloc(sizeof(BSTR)));
  if (init_types == nullptr) {
    return E_OUTOFMEMORY;
  }
  init_types[0] = SysAllocString(L"cenc");
  PROPVARIANT pv;
  PropVariantInit(&pv);
  pv.vt = VT_VECTOR | VT_BSTR;
  pv.cabstr.cElems = 1;
  pv.cabstr.pElems = init_types;
  hr = access_config->SetValue(MF_EME_INITDATATYPES, pv);
  PropVariantClear(&pv);
  if (FAILED(hr)) {
    if (error != nullptr) {
      *error = "SetValue(MF_EME_INITDATATYPES) failed " + HrToString(hr);
    }
    return hr;
  }
  IPropertyStore* configs[] = {access_config.Get()};
  ComPtr<IMFContentDecryptionModuleAccess> access;
  hr = cdm_factory->CreateContentDecryptionModuleAccess(
      key_system.c_str(), configs, 1, access.GetAddressOf());
  if (FAILED(hr) || !access) {
    if (error != nullptr) {
      *error = "CreateContentDecryptionModuleAccess failed " + HrToString(hr);
    }
    return FAILED(hr) ? hr : E_FAIL;
  }
  ComPtr<IPropertyStore> cdm_props;
  hr = PSCreateMemoryPropertyStore(IID_PPV_ARGS(cdm_props.GetAddressOf()));
  if (FAILED(hr) || !cdm_props) {
    if (error != nullptr) {
      *error = "PSCreateMemoryPropertyStore(cdm) failed " + HrToString(hr);
    }
    return FAILED(hr) ? hr : E_FAIL;
  }
  hr = access->CreateContentDecryptionModule(cdm_props.Get(),
                                          out_cdm->GetAddressOf());
  if (FAILED(hr) || !*out_cdm) {
    if (error != nullptr) {
      *error = "CreateContentDecryptionModule failed " + HrToString(hr);
    }
    return FAILED(hr) ? hr : E_FAIL;
  }
  return S_OK;
}

MF_MEDIAKEYSESSION_TYPE SessionTypeFromString(const std::string& value) {
  if (value == "persistent-license") {
    return MF_MEDIAKEYSESSION_TYPE_PERSISTENT_LICENSE;
  }
  if (value == "persistent-usage-record") {
    return MF_MEDIAKEYSESSION_TYPE_PERSISTENT_USAGE_RECORD;
  }
  return MF_MEDIAKEYSESSION_TYPE_TEMPORARY;
}

std::string MediaKeyStatusToString(MF_MEDIAKEY_STATUS status) {
  switch (status) {
    case MF_MEDIAKEY_STATUS_USABLE:
      return "usable";
    case MF_MEDIAKEY_STATUS_EXPIRED:
      return "expired";
    case MF_MEDIAKEY_STATUS_OUTPUT_DOWNSCALED:
      return "output-downscaled";
    case MF_MEDIAKEY_STATUS_OUTPUT_NOT_ALLOWED:
      return "output-not-allowed";
    case MF_MEDIAKEY_STATUS_STATUS_PENDING:
      return "status-pending";
    case MF_MEDIAKEY_STATUS_INTERNAL_ERROR:
      return "internal-error";
    case MF_MEDIAKEY_STATUS_RELEASED:
      return "released";
    case MF_MEDIAKEY_STATUS_OUTPUT_RESTRICTED:
      return "output-restricted";
    default:
      return "unknown";
  }
}
#endif  // RUST_BROWSER_HAS_MF_CDM

struct SessionEntry {
  std::string session_id;
  std::string key_system;
  std::string mime = "video/mp4";
  std::string session_type = "temporary";
  std::string state = "created";
#if RUST_BROWSER_HAS_MF_CDM
  ComPtr<IMFContentDecryptionModule> cdm;
  ComPtr<IMFContentDecryptionModuleSession> session;
  ComPtr<CdmSessionCallbacks> callbacks;
#endif
};

}  // namespace

struct CdmPlugin::Impl {
  using MethodResultPtr =
      std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel;
  bool com_initialized = false;
  bool mf_started = false;
  bool disposed = false;
  bool probed = false;
  RuntimeInfo info;
  std::map<std::string, std::unique_ptr<SessionEntry>> sessions;
  std::atomic<uint64_t> next_session_id{1};

  ~Impl() { alive->store(false); }

  std::shared_ptr<std::atomic<bool>> alive =
      std::make_shared<std::atomic<bool>>(true);

  RuntimeInfo ProbeRuntime(bool force) {
    if (probed && !force) {
      return info;
    }
    RuntimeInfo result;
    result.has_sdk = RUST_BROWSER_HAS_MF_CDM != 0;
    result.playready_runtime = DetectPlayReadyRuntime();
    result.media_foundation_runtime = DetectMediaFoundationRuntime();
    result.webview2_runtime = DetectWebView2Runtime();
    result.widevine_runtime = DetectWidevineRuntime();
#if RUST_BROWSER_HAS_MF_CDM
    if (result.has_sdk) {
      if (!mf_started) {
        HRESULT start_hr = MFStartup(MF_VERSION, MFSTARTUP_LITE);
        mf_started = SUCCEEDED(start_hr);
        if (!mf_started) {
          result.cdm_error = "MFStartup failed " + HrToString(start_hr);
        }
      }
      if (mf_started) {
        ComPtr<IMFContentDecryptionModule> cdm;
        std::string error;
        HRESULT hr = CreateMediaFoundationCdm(L"com.microsoft.playready",
                                              &cdm, &error);
        if (SUCCEEDED(hr) && cdm) {
          result.cdm_available = true;
        } else if (!error.empty()) {
          result.cdm_error = error;
        }
      }
    } else {
      result.cdm_error =
          "Media Foundation CDM SDK headers not available at build time";
    }
#else
    result.cdm_error =
        "Media Foundation CDM SDK headers not available at build time";
#endif
    info = result;
    probed = true;
    return result;
  }

  flutter::EncodableMap ProbeCapabilitiesMap(bool force) {
    RuntimeInfo runtime = ProbeRuntime(force);
    flutter::EncodableMap systems;
    flutter::EncodableMap playready;
    playready[flutter::EncodableValue("available")] =
        flutter::EncodableValue(runtime.cdm_available);
    if (!runtime.cdm_available && !runtime.cdm_error.empty()) {
      playready[flutter::EncodableValue("reason")] =
          flutter::EncodableValue(runtime.cdm_error);
    }
    systems[flutter::EncodableValue("com.microsoft.playready")] =
        flutter::EncodableValue(playready);
    flutter::EncodableMap widevine;
    widevine[flutter::EncodableValue("available")] =
        flutter::EncodableValue(false);
    widevine[flutter::EncodableValue("reason")] =
        flutter::EncodableValue(
            "Widevine Windows Media Foundation CDM integration is not "
            "implemented; use PlayReady or FFmpeg external keys");
    systems[flutter::EncodableValue("com.widevine.alpha")] =
        flutter::EncodableValue(widevine);
    flutter::EncodableList key_systems;
    if (runtime.cdm_available) {
      key_systems.push_back(
          flutter::EncodableValue("com.microsoft.playready"));
    }
    flutter::EncodableMap map;
    map[flutter::EncodableValue("protocolVersion")] =
        flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
    map[flutter::EncodableValue("platform")] =
        flutter::EncodableValue("windows");
    map[flutter::EncodableValue("backend")] =
        flutter::EncodableValue("windows_media_foundation");
    map[flutter::EncodableValue("available")] =
        flutter::EncodableValue(runtime.cdm_available);
    map[flutter::EncodableValue("platformDetected")] =
        flutter::EncodableValue(runtime.has_sdk ||
                                runtime.playready_runtime ||
                                runtime.media_foundation_runtime ||
                                runtime.webview2_runtime);
    map[flutter::EncodableValue("platformCdm")] =
        flutter::EncodableValue(runtime.cdm_available);
    map[flutter::EncodableValue("supportsPlatformCdm")] =
        flutter::EncodableValue(runtime.cdm_available);
    map[flutter::EncodableValue("keySystems")] =
        flutter::EncodableValue(key_systems);
    map[flutter::EncodableValue("systems")] =
        flutter::EncodableValue(systems);
    map[flutter::EncodableValue("supportsExternalKeys")] =
        flutter::EncodableValue(false);
    map[flutter::EncodableValue("externalKeyFallback")] =
        flutter::EncodableValue(true);
    map[flutter::EncodableValue("supportsEncryptedMse")] =
        flutter::EncodableValue(runtime.cdm_available);
    map[flutter::EncodableValue("sdkHeaders")] =
        flutter::EncodableValue(runtime.has_sdk);
    map[flutter::EncodableValue("playReadyRuntime")] =
        flutter::EncodableValue(runtime.playready_runtime);
    map[flutter::EncodableValue("mediaFoundationRuntime")] =
        flutter::EncodableValue(runtime.media_foundation_runtime);
    map[flutter::EncodableValue("webView2Runtime")] =
        flutter::EncodableValue(runtime.webview2_runtime);
    map[flutter::EncodableValue("widevineRuntime")] =
        flutter::EncodableValue(runtime.widevine_runtime);
    map[flutter::EncodableValue("notes")] =
        flutter::EncodableValue(RuntimeNotes(runtime));
    if (!runtime.cdm_error.empty()) {
      map[flutter::EncodableValue("reason")] =
          flutter::EncodableValue(runtime.cdm_error);
    }
    return map;
  }

  void EmitEvent(const std::string& method, flutter::EncodableMap args) {
    if (!channel || disposed) {
      return;
    }
    if (FindMapValue(args, "protocolVersion") == nullptr) {
      args[flutter::EncodableValue("protocolVersion")] =
          flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
    }
    channel->InvokeMethod(
        method, std::make_unique<flutter::EncodableValue>(args));
  }

  void EmitCdmEvent(const std::string& type, const std::string& session_id,
                    flutter::EncodableMap extra = flutter::EncodableMap()) {
    flutter::EncodableMap event;
    event[flutter::EncodableValue("type")] = flutter::EncodableValue(type);
    event[flutter::EncodableValue("eventType")] =
        flutter::EncodableValue(type);
    if (!session_id.empty()) {
      event[flutter::EncodableValue("sessionId")] =
          flutter::EncodableValue(session_id);
    }
    for (auto& entry : extra) {
      event[entry.first] = entry.second;
    }
    EmitEvent("cdmEvents", std::move(event));
  }

  void SendError(const std::unique_ptr<flutter::MethodResult<
                     flutter::EncodableValue>>& result,
                 const std::string& code, const std::string& message,
                 const flutter::EncodableMap* details = nullptr) {
    if (!result) return;
    if (details != nullptr) {
      result->Error(code, message, flutter::EncodableValue(*details));
    } else {
      result->Error(code, message);
    }
  }

  void SendUnavailable(
      const std::unique_ptr<flutter::MethodResult<
          flutter::EncodableValue>>& result,
      const std::string& operation) {
    RuntimeInfo runtime = ProbeRuntime(false);
    flutter::EncodableMap details = FallbackDetails(runtime);
    details[flutter::EncodableValue("operation")] =
        flutter::EncodableValue(operation);
    SendError(result, "UNAVAILABLE",
              "Windows platform CDM unavailable for " + operation + ": " +
                  RuntimeNotes(runtime),
              &details);
  }

  void CloseEntry(SessionEntry* entry, bool emit_event) {
    if (entry == nullptr) return;
#if RUST_BROWSER_HAS_MF_CDM
    if (entry->session) {
      entry->session->Close();
    }
    entry->session.Reset();
    entry->callbacks.Reset();
    entry->cdm.Reset();
#endif
    entry->state = "closed";
    if (emit_event) {
      EmitCdmEvent("sessionClosed", entry->session_id);
    }
  }

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    const flutter::EncodableMap empty_args;
    const flutter::EncodableMap* args = &empty_args;
    if (call.arguments() != nullptr) {
      const flutter::EncodableMap* map =
          std::get_if<flutter::EncodableMap>(call.arguments());
      if (map != nullptr) args = map;
    }
    const std::string method = call.method_name();
    int64_t protocol = MapInt(*args, "protocolVersion", kProtocolVersion);
    if (protocol != kProtocolVersion) {
      SendError(result, "UNSUPPORTED",
                "Unsupported protocolVersion " + std::to_string(protocol));
      return;
    }
    if (method == "probeCapabilities") {
      bool force = MapBool(*args, "forceRefresh", false);
      result->Success(
          flutter::EncodableValue(ProbeCapabilitiesMap(force)));
      return;
    }
    if (method == "release") {
      size_t count = sessions.size();
      for (auto& pair : sessions) {
        CloseEntry(pair.second.get(), true);
      }
      sessions.clear();
      flutter::EncodableMap response;
      response[flutter::EncodableValue("ok")] =
          flutter::EncodableValue(true);
      response[flutter::EncodableValue("released")] =
          flutter::EncodableValue(static_cast<int32_t>(count));
      result->Success(flutter::EncodableValue(response));
      return;
    }
    if (method == "createSession" || method == "openSession") {
      HandleCreateSession(*args, std::move(result), method);
      return;
    }
    if (method == "generateRequest") {
      HandleGenerateRequest(*args, std::move(result));
      return;
    }
    if (method == "updateLicense") {
      HandleUpdateLicense(*args, std::move(result));
      return;
    }
    if (method == "getKeyStatus") {
      HandleGetKeyStatus(*args, std::move(result));
      return;
    }
    if (method == "closeSession") {
      HandleCloseSession(*args, std::move(result));
      return;
    }
    result->NotImplemented();
  }

  void HandleCreateSession(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
      const std::string& operation) {
    RuntimeInfo runtime = ProbeRuntime(false);
    if (!runtime.cdm_available) {
      SendUnavailable(std::move(result), operation);
      return;
    }
    std::string key_system = MapString(args, "keySystem");
    if (key_system.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing keySystem");
      return;
    }
    if (key_system == "playready" ||
        key_system == "com.microsoft.playready.recommendation") {
      key_system = "com.microsoft.playready";
    }
    if (key_system != "com.microsoft.playready") {
      flutter::EncodableMap details = FallbackDetails(runtime);
      SendError(std::move(result), "UNSUPPORTED_KEY_SYSTEM",
                "Unsupported Windows key system '" + key_system +
                    "' (supported: com.microsoft.playready)",
                &details);
      return;
    }
    std::string mime = MapString(args, "mime", "video/mp4");
    if (mime.empty()) mime = "video/mp4";
    std::string session_type =
        MapString(args, "sessionType", "temporary");
    if (session_type != "temporary" &&
        session_type != "persistent-license" &&
        session_type != "persistent-usage-record") {
      SendError(std::move(result), "INVALID_ARGS",
                "Unsupported sessionType '" + session_type + "'");
      return;
    }
    std::string session_id = MapString(args, "sessionId");
    if (session_id.empty()) {
      session_id = "mf-session-" +
                   std::to_string(next_session_id.fetch_add(1));
    }
    if (sessions.find(session_id) != sessions.end()) {
      CloseEntry(sessions[session_id].get(), false);
      sessions.erase(session_id);
    }
    auto entry = std::make_unique<SessionEntry>();
    entry->session_id = session_id;
    entry->key_system = key_system;
    entry->mime = mime;
    entry->session_type = session_type;
    entry->state = "created";
#if RUST_BROWSER_HAS_MF_CDM
    ComPtr<IMFContentDecryptionModule> cdm;
    std::string error;
    HRESULT hr = CreateMediaFoundationCdm(L"com.microsoft.playready", &cdm,
                                          &error);
    if (FAILED(hr) || !cdm) {
      flutter::EncodableMap details = FallbackDetails(runtime);
      details[flutter::EncodableValue("error")] =
          flutter::EncodableValue(error);
      SendError(std::move(result), "CDM_CREATE_FAILED",
                "Failed to create Media Foundation CDM: " + error,
                &details);
      return;
    }
    std::shared_ptr<std::atomic<bool>> alive_ref = alive;
    Impl* self = this;
    auto callbacks = Microsoft::WRL::Make<CdmSessionCallbacks>(
        session_id,
        [self, alive_ref, session_id](
            const std::string& event_type,
            const std::vector<uint8_t>& data,
            const std::string& destination_url) {
          if (!alive_ref->load()) return;
          flutter::EncodableMap extra;
          if (event_type == "keyMessage") {
            extra[flutter::EncodableValue("requestHex")] =
                flutter::EncodableValue(EncodeHex(data.data(), data.size()));
            if (!destination_url.empty()) {
              extra[flutter::EncodableValue("defaultUrl")] =
                  flutter::EncodableValue(destination_url);
            }
          }
          self->EmitCdmEvent(event_type, session_id, std::move(extra));
        });
    ComPtr<IMFContentDecryptionModuleSession> mf_session;
    hr = cdm->CreateSession(SessionTypeFromString(session_type),
                            callbacks.Get(), mf_session.GetAddressOf());
    if (FAILED(hr) || !mf_session) {
      flutter::EncodableMap details = FallbackDetails(runtime);
      SendError(std::move(result), "SESSION_CREATE_FAILED",
                "IMFContentDecryptionModule::CreateSession failed " +
                    HrToString(hr),
                &details);
      return;
    }
    entry->cdm = cdm;
    entry->session = mf_session;
    entry->callbacks = callbacks;
#endif
    SessionEntry* entry_ptr = entry.get();
    sessions[session_id] = std::move(entry);
    EmitCdmEvent("sessionCreated", session_id);
    flutter::EncodableMap response;
    response[flutter::EncodableValue("sessionId")] =
        flutter::EncodableValue(session_id);
    response[flutter::EncodableValue("keySystem")] =
        flutter::EncodableValue(key_system);
    response[flutter::EncodableValue("sessionType")] =
        flutter::EncodableValue(session_type);
    response[flutter::EncodableValue("state")] =
        flutter::EncodableValue(entry_ptr->state);
    response[flutter::EncodableValue("mime")] =
        flutter::EncodableValue(mime);
    result->Success(flutter::EncodableValue(response));
  }

  SessionEntry* FindSession(const flutter::EncodableMap& args,
                            std::string* session_id) {
    std::string id = MapString(args, "sessionId");
    if (session_id != nullptr) *session_id = id;
    if (id.empty()) return nullptr;
    auto it = sessions.find(id);
    if (it == sessions.end()) return nullptr;
    return it->second.get();
  }

  void HandleGenerateRequest(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* entry = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (entry == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No CDM session '" + session_id + "'");
      return;
    }
    RuntimeInfo runtime = ProbeRuntime(false);
#if RUST_BROWSER_HAS_MF_CDM
    if (entry->session) {
      std::vector<uint8_t> init_data;
      bool present = false;
      std::string parse_error;
      if (!ParseByteField(args, "initData", "initDataHex", &init_data,
                          &present, &parse_error)) {
        SendError(std::move(result), "INVALID_DATA", parse_error);
        return;
      }
      std::string init_type = MapString(args, "initDataType", "cenc");
      if (init_type.empty()) init_type = "cenc";
      std::wstring wide_type = Utf8ToWide(init_type);
      HRESULT hr = entry->session->GenerateRequest(
          wide_type.c_str(), init_data.empty() ? nullptr : init_data.data(),
          static_cast<DWORD>(init_data.size()));
      if (FAILED(hr)) {
        flutter::EncodableMap details = FallbackDetails(runtime);
        SendError(std::move(result), "GENERATE_REQUEST_FAILED",
                  "IMFContentDecryptionModuleSession::GenerateRequest failed " +
                      HrToString(hr),
                  &details);
        return;
      }
      std::string destination;
      int message_type = 0;
      std::vector<uint8_t> request =
          entry->callbacks
              ? entry->callbacks->TakeLastMessage(&destination, &message_type)
              : std::vector<uint8_t>();
      entry->state = "request";
      flutter::EncodableMap response;
      response[flutter::EncodableValue("sessionId")] =
          flutter::EncodableValue(session_id);
      response[flutter::EncodableValue("keySystem")] =
          flutter::EncodableValue(entry->key_system);
      response[flutter::EncodableValue("requestHex")] =
          flutter::EncodableValue(
              EncodeHex(request.data(), request.size()));
      response[flutter::EncodableValue("requestBytes")] =
          flutter::EncodableValue(request);
      response[flutter::EncodableValue("requestType")] =
          flutter::EncodableValue(static_cast<int32_t>(message_type));
      response[flutter::EncodableValue("defaultUrl")] =
          flutter::EncodableValue(destination);
      response[flutter::EncodableValue("state")] =
          flutter::EncodableValue(entry->state);
      result->Success(flutter::EncodableValue(response));
      return;
    }
#endif
    SendUnavailable(std::move(result), "generateRequest");
  }

#if RUST_BROWSER_HAS_MF_CDM
  void CollectKeyStatuses(IMFContentDecryptionModuleSession* session,
                          flutter::EncodableMap* response,
                          std::string* error) {
#if RUST_BROWSER_HAS_MF_CDM
    if (session == nullptr || response == nullptr) return;
    MFMediaKeyStatus* statuses = nullptr;
    UINT count = 0;
    HRESULT hr = session->GetKeyStatuses(&statuses, &count);
    if (FAILED(hr)) {
      if (error != nullptr) {
        *error = "GetKeyStatuses failed " + HrToString(hr);
      }
      return;
    }
    flutter::EncodableMap status_map;
    flutter::EncodableList keys_list;
    if (statuses != nullptr) {
      for (UINT i = 0; i < count; i++) {
        const MFMediaKeyStatus& item = statuses[i];
        std::string kid = EncodeHex(item.pbKeyId, item.cbKeyId);
        if (kid.empty()) continue;
        std::string status = MediaKeyStatusToString(item.eMediaKeyStatus);
        status_map[flutter::EncodableValue(kid)] =
            flutter::EncodableValue(status);
        flutter::EncodableMap key_entry;
        key_entry[flutter::EncodableValue("keyIdHex")] =
            flutter::EncodableValue(kid);
        key_entry[flutter::EncodableValue("status")] =
            flutter::EncodableValue(status);
        keys_list.push_back(flutter::EncodableValue(key_entry));
      }
      for (UINT i = 0; i < count; i++) {
        if (statuses[i].pbKeyId != nullptr) {
          CoTaskMemFree(statuses[i].pbKeyId);
        }
      }
      CoTaskMemFree(statuses);
    }
    (*response)[flutter::EncodableValue("keyStatuses")] =
        flutter::EncodableValue(status_map);
    (*response)[flutter::EncodableValue("keys")] =
        flutter::EncodableValue(keys_list);
#else
    (void)session;
    (void)response;
    (void)error;
#endif
  }

#endif  // RUST_BROWSER_HAS_MF_CDM

  void HandleUpdateLicense(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* entry = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (entry == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No CDM session '" + session_id + "'");
      return;
    }
    RuntimeInfo runtime = ProbeRuntime(false);
    std::vector<uint8_t> response_bytes;
    bool present = false;
    std::string parse_error;
    if (!ParseByteField(args, "responseBytes", "responseHex", &response_bytes,
                        &present, &parse_error)) {
      SendError(std::move(result), "INVALID_DATA", parse_error);
      return;
    }
    if (!present) {
      if (!ParseByteField(args, "response", "licenseHex", &response_bytes,
                          &present, &parse_error)) {
        SendError(std::move(result), "INVALID_DATA", parse_error);
        return;
      }
    }
    if (!present || response_bytes.empty()) {
      SendError(std::move(result), "INVALID_ARGS",
                "Missing license response bytes");
      return;
    }
#if RUST_BROWSER_HAS_MF_CDM
    if (entry->session) {
      HRESULT hr = entry->session->Update(
          response_bytes.data(),
          static_cast<DWORD>(response_bytes.size()));
      if (FAILED(hr)) {
        flutter::EncodableMap details = FallbackDetails(runtime);
        SendError(std::move(result), "LICENSE_REJECTED",
                  "IMFContentDecryptionModuleSession::Update failed " +
                      HrToString(hr),
                  &details);
        return;
      }
      entry->state = "license-acquired";
      flutter::EncodableMap response;
      response[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
      response[flutter::EncodableValue("sessionId")] =
          flutter::EncodableValue(session_id);
      response[flutter::EncodableValue("state")] =
          flutter::EncodableValue(entry->state);
      std::string status_error;
      CollectKeyStatuses(entry->session.Get(), &response, &status_error);
      if (!status_error.empty()) {
        response[flutter::EncodableValue("notes")] =
            flutter::EncodableValue(status_error);
      }
      EmitCdmEvent("keyStatus", session_id);
      result->Success(flutter::EncodableValue(response));
      return;
    }
#endif
    SendUnavailable(std::move(result), "updateLicense");
  }

  void HandleGetKeyStatus(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* entry = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (entry == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No CDM session '" + session_id + "'");
      return;
    }
    RuntimeInfo runtime = ProbeRuntime(false);
#if RUST_BROWSER_HAS_MF_CDM
    if (entry->session) {
      flutter::EncodableMap response;
      response[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
      response[flutter::EncodableValue("sessionId")] =
          flutter::EncodableValue(session_id);
      response[flutter::EncodableValue("keySystem")] =
          flutter::EncodableValue(entry->key_system);
      response[flutter::EncodableValue("state")] =
          flutter::EncodableValue(entry->state);
      std::string status_error;
      CollectKeyStatuses(entry->session.Get(), &response, &status_error);
      if (!status_error.empty()) {
        SendError(std::move(result), "KEY_STATUS_FAILED", status_error);
        return;
      }
      result->Success(flutter::EncodableValue(response));
      return;
    }
#endif
    (void)runtime;
    SendUnavailable(std::move(result), "getKeyStatus");
  }

  void HandleCloseSession(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id = MapString(args, "sessionId");
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    bool closed = false;
    auto it = sessions.find(session_id);
    if (it != sessions.end()) {
      CloseEntry(it->second.get(), true);
      sessions.erase(it);
      closed = true;
    }
    flutter::EncodableMap response;
    response[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    response[flutter::EncodableValue("sessionId")] =
        flutter::EncodableValue(session_id);
    response[flutter::EncodableValue("closed")] =
        flutter::EncodableValue(closed);
    result->Success(flutter::EncodableValue(response));
  }
};

CdmPlugin::CdmPlugin() = default;

CdmPlugin::~CdmPlugin() { Dispose(); }

bool CdmPlugin::Initialize(flutter::FlutterEngine* engine) {
  if (engine == nullptr) {
    return false;
  }
  impl_ = std::make_unique<Impl>();
#if RUST_BROWSER_HAS_MF_CDM
  HRESULT com_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  impl_->com_initialized = SUCCEEDED(com_hr);
#endif
  impl_->channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          engine->messenger(), kChannelName,
          &flutter::StandardMethodCodec::GetInstance());
  impl_->channel->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { impl_->HandleMethodCall(call, std::move(result)); });
  return true;
}

void CdmPlugin::Dispose() {
  if (!impl_) {
    return;
  }
  impl_->disposed = true;
  for (auto& pair : impl_->sessions) {
    impl_->CloseEntry(pair.second.get(), false);
  }
  impl_->sessions.clear();
  if (impl_->channel) {
    impl_->channel->SetMethodCallHandler(nullptr);
    impl_->channel.reset();
  }
#if RUST_BROWSER_HAS_MF_CDM
  if (impl_->mf_started) {
    MFShutdown();
    impl_->mf_started = false;
  }
  if (impl_->com_initialized) {
    CoUninitialize();
    impl_->com_initialized = false;
  }
#endif
  impl_.reset();
}
