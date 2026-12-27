#include "webview2_plugin.h"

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
#include <cwctype>
#include <map>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#ifdef __has_include
#if __has_include(<WebView2.h>)
#define RUST_BROWSER_HAS_WEBVIEW2_SDK 1
#include <WebView2.h>
#endif
#endif
#ifndef RUST_BROWSER_HAS_WEBVIEW2_SDK
#define RUST_BROWSER_HAS_WEBVIEW2_SDK 0
#endif

namespace {

constexpr char kChannelNameUtf8[] = "rust_browser/webview";
constexpr int kProtocolVersion = 1;

#if RUST_BROWSER_HAS_WEBVIEW2_SDK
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
#endif  // RUST_BROWSER_HAS_WEBVIEW2_SDK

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

std::wstring GetExecutableDirectory() {
  wchar_t path[MAX_PATH] = {0};
  DWORD length = GetModuleFileNameW(nullptr, path, MAX_PATH);
  if (length == 0 || length >= MAX_PATH) {
    return std::wstring();
  }
  std::wstring full(path, length);
  size_t slash = full.find_last_of(L"\\/");
  if (slash == std::wstring::npos) {
    return std::wstring();
  }
  return full.substr(0, slash + 1);
}

std::wstring FindWebView2LoaderPath() {
  std::wstring exe_dir = GetExecutableDirectory();
  if (!exe_dir.empty()) {
    std::wstring candidate = exe_dir + L"WebView2Loader.dll";
    if (GetFileAttributesW(candidate.c_str()) != INVALID_FILE_ATTRIBUTES) {
      return candidate;
    }
  }
  wchar_t windows_dir[MAX_PATH] = {0};
  if (GetSystemDirectoryW(windows_dir, MAX_PATH) > 0) {
    std::wstring candidate = std::wstring(windows_dir) + L"\\WebView2Loader.dll";
    if (GetFileAttributesW(candidate.c_str()) != INVALID_FILE_ATTRIBUTES) {
      return candidate;
    }
  }
  return std::wstring();
}

#if RUST_BROWSER_HAS_WEBVIEW2_SDK
bool IsHttpUrlWide(const std::wstring& url) {
  if (url.empty()) {
    return false;
  }
  std::wstring lower = url;
  std::transform(lower.begin(), lower.end(), lower.begin(),
                 [](wchar_t c) { return static_cast<wchar_t>(std::towlower(c)); });
  bool has_scheme =
      lower.rfind(L"http://", 0) == 0 || lower.rfind(L"https://", 0) == 0;
  if (!has_scheme) {
    return false;
  }
  size_t scheme_end = lower.find(L"://");
  if (scheme_end == std::wstring::npos) {
    return false;
  }
  size_t host_start = scheme_end + 3;
  if (host_start >= lower.size() || lower[host_start] == L'/') {
    return false;
  }
  return true;
}

std::wstring JsonEscapeWide(const std::wstring& value) {
  std::wstring out;
  out.reserve(value.size() + 8);
  for (wchar_t c : value) {
    switch (c) {
      case L'"':
        out += L"\\\"";
        break;
      case L'\\':
        out += L"\\\\";
        break;
      case L'\n':
        out += L"\\n";
        break;
      case L'\r':
        out += L"\\r";
        break;
      case L'\t':
        out += L"\\t";
        break;
      default:
        if (c < 0x20) {
          wchar_t buffer[8] = {0};
          swprintf_s(buffer, L"\\u%04x", static_cast<unsigned int>(c));
          out += buffer;
        } else {
          out += c;
        }
        break;
    }
  }
  return out;
}

const char kPageBridgeShim[] =
    "(function(){"
    "if(!window.__rustBrowserSendMessage){"
    "window.__rustBrowserSendMessage=function(channel,payload){"
    "var json;try{json=JSON.stringify(payload===undefined?null:payload);}"
    "catch(e){json='null';}"
    "try{window.chrome.webview.postMessage(String(channel)+'\\n'+json);}catch(e){}"
    "};}"
    "if(!window.__rustBrowserMessageHooked&&window.chrome&&window.chrome.webview){"
    "window.__rustBrowserMessageHooked=true;"
    "try{window.chrome.webview.addEventListener('message',function(e){"
    "var d=e.data||{};"
    "try{window.dispatchEvent(new CustomEvent('rust-browser-message',{detail:d}));}catch(err){}"
    "try{window.postMessage({source:'rust-browser',channel:d.channel,payload:d.payload},'*');}catch(err){}"
    "});}catch(err){}"
    "}"
    "})();";
#endif  // RUST_BROWSER_HAS_WEBVIEW2_SDK

#if RUST_BROWSER_HAS_WEBVIEW2_SDK
struct CookieData {
  std::string name;
  std::string value;
  std::string domain;
  std::string path = "/";
  bool secure = false;
  bool http_only = false;
  std::string same_site = "Lax";
  double expires_at = 0.0;
  bool has_expires = false;
};
#endif  // RUST_BROWSER_HAS_WEBVIEW2_SDK

using MethodResultPtr =
    std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>;

MethodResultPtr ShareResult(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  return MethodResultPtr(result.release());
}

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

#if RUST_BROWSER_HAS_WEBVIEW2_SDK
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
#endif  // RUST_BROWSER_HAS_WEBVIEW2_SDK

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

#if RUST_BROWSER_HAS_WEBVIEW2_SDK
const flutter::EncodableMap* MapField(const flutter::EncodableMap& map,
                                      const char* key) {
  const flutter::EncodableValue* value = FindMapValue(map, key);
  if (value == nullptr) {
    return nullptr;
  }
  return std::get_if<flutter::EncodableMap>(value);
}

const flutter::EncodableList* ListField(const flutter::EncodableMap& map,
                                        const char* key) {
  const flutter::EncodableValue* value = FindMapValue(map, key);
  if (value == nullptr) {
    return nullptr;
  }
  return std::get_if<flutter::EncodableList>(value);
}

std::map<std::string, std::string> ParseHeaders(const flutter::EncodableMap& map,
                                                const char* key) {
  std::map<std::string, std::string> headers;
  const flutter::EncodableMap* raw = MapField(map, key);
  if (raw == nullptr) {
    return headers;
  }
  for (const auto& entry : *raw) {
    const std::string* name = std::get_if<std::string>(&entry.first);
    const std::string* value = std::get_if<std::string>(&entry.second);
    if (name != nullptr && value != nullptr) {
      headers[*name] = *value;
    }
  }
  return headers;
}

std::vector<CookieData> ParseCookies(const flutter::EncodableMap& map,
                                     const char* key) {
  std::vector<CookieData> cookies;
  const flutter::EncodableList* list = ListField(map, key);
  if (list == nullptr) {
    return cookies;
  }
  for (const flutter::EncodableValue& item : *list) {
    const flutter::EncodableMap* raw = std::get_if<flutter::EncodableMap>(&item);
    if (raw == nullptr) {
      continue;
    }
    CookieData cookie;
    cookie.name = MapString(*raw, "name");
    if (cookie.name.empty()) {
      continue;
    }
    cookie.value = MapString(*raw, "value");
    cookie.domain = MapString(*raw, "domain");
    cookie.path = MapString(*raw, "path", "/");
    cookie.secure = MapBool(*raw, "secure", false);
    cookie.http_only = MapBool(*raw, "httpOnly", false);
    cookie.same_site = MapString(*raw, "sameSite", "Lax");
    const flutter::EncodableValue* expires = FindMapValue(*raw, "expiresAt");
    if (expires != nullptr) {
      if (const int32_t* i32 = std::get_if<int32_t>(expires)) {
        cookie.expires_at = static_cast<double>(*i32);
        cookie.has_expires = true;
      } else if (const int64_t* i64 = std::get_if<int64_t>(expires)) {
        cookie.expires_at = static_cast<double>(*i64);
        cookie.has_expires = true;
      } else if (const double* d = std::get_if<double>(expires)) {
        cookie.expires_at = *d;
        cookie.has_expires = true;
      }
    }
    cookies.push_back(cookie);
  }
  return cookies;
}

std::wstring SanitizeFolderName(const std::wstring& value) {
  std::wstring out;
  for (wchar_t c : value) {
    if ((c >= L'a' && c <= L'z') || (c >= L'A' && c <= L'Z') ||
        (c >= L'0' && c <= L'9') || c == L'_' || c == L'-') {
      out += c;
    } else {
      out += L'_';
    }
  }
  if (out.empty()) {
    out = L"default";
  }
  return out;
}

std::wstring UserDataFolderForView(const std::wstring& view_id) {
  wchar_t local_app_data[MAX_PATH] = {0};
  DWORD length = GetEnvironmentVariableW(L"LOCALAPPDATA", local_app_data,
                                         MAX_PATH);
  std::wstring base;
  if (length > 0 && length < MAX_PATH) {
    base = std::wstring(local_app_data, length);
  } else {
    base = GetExecutableDirectory();
  }
  std::wstring dir = base + L"\\RustBrowser\\WebView2\\" +
                     SanitizeFolderName(view_id);
  // Best effort creation; WebView2 also creates the directory.
  std::wstring parent = base + L"\\RustBrowser";
  CreateDirectoryW(parent.c_str(), nullptr);
  std::wstring parent2 = parent + L"\\WebView2";
  CreateDirectoryW(parent2.c_str(), nullptr);
  CreateDirectoryW(dir.c_str(), nullptr);
  return dir;
}
#endif  // RUST_BROWSER_HAS_WEBVIEW2_SDK

#if RUST_BROWSER_HAS_WEBVIEW2_SDK
template <typename Interface>
class ComCallbackBase : public Interface {
 public:
  virtual ~ComCallbackBase() = default;
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
    if (ppv == nullptr) {
      return E_POINTER;
    }
    if (riid == __uuidof(IUnknown) || riid == __uuidof(Interface)) {
      *ppv = static_cast<Interface*>(this);
      this->AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }
  ULONG STDMETHODCALLTYPE AddRef() override {
    return static_cast<ULONG>(InterlockedIncrement(&ref_count_));
  }
  ULONG STDMETHODCALLTYPE Release() override {
    LONG count = InterlockedDecrement(&ref_count_);
    if (count == 0) {
      delete this;
    }
    return static_cast<ULONG>(count);
  }

 private:
  LONG ref_count_ = 1;
};
#endif  // RUST_BROWSER_HAS_WEBVIEW2_SDK

}  // namespace

struct WebView2Plugin::Impl {
  ~Impl() { alive->store(false); }

  std::shared_ptr<std::atomic<bool>> alive =
      std::make_shared<std::atomic<bool>>(true);
  HWND parent_window = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel;
  HMODULE loader_module = nullptr;

#if RUST_BROWSER_HAS_WEBVIEW2_SDK
  using CreateEnvironmentFn = HRESULT(STDAPICALLTYPE*)(
      PCWSTR, PCWSTR, ICoreWebView2EnvironmentOptions*,
      ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler*);
  CreateEnvironmentFn create_environment = nullptr;

  struct PendingCreate {
    MethodResultPtr result;
    std::atomic<bool> completed{false};

    void CompleteMap(bool available, const std::string& reason) {
      bool expected = false;
      if (!completed.compare_exchange_strong(expected, true)) {
        return;
      }
      if (result) {
        flutter::EncodableMap map;
        map[flutter::EncodableValue("available")] =
            flutter::EncodableValue(available);
        if (!reason.empty()) {
          map[flutter::EncodableValue("reason")] = flutter::EncodableValue(reason);
        }
        result->Success(flutter::EncodableValue(map));
      }
    }

    void CompleteBool(bool value) {
      bool expected = false;
      if (!completed.compare_exchange_strong(expected, true)) {
        return;
      }
      if (result) {
        result->Success(flutter::EncodableValue(value));
      }
    }

    void CompleteError(const std::string& code, const std::string& message) {
      bool expected = false;
      if (!completed.compare_exchange_strong(expected, true)) {
        return;
      }
      if (result) {
        result->Error(code, message);
      }
    }
  };

  struct ViewEntry {
    std::wstring view_id;
    std::string view_id_utf8;
    HWND host_window = nullptr;
    ICoreWebView2Environment* environment = nullptr;
    ICoreWebView2Controller* controller = nullptr;
    ICoreWebView2* webview = nullptr;
    EventRegistrationToken navigation_starting_token = {};
    EventRegistrationToken navigation_completed_token = {};
    EventRegistrationToken document_title_token = {};
    EventRegistrationToken source_changed_token = {};
    EventRegistrationToken web_message_token = {};
    std::map<std::string, std::string> headers;
    std::vector<CookieData> pending_cookies;
    std::shared_ptr<PendingCreate> pending_create;
    bool events_registered = false;
  };

  std::map<std::wstring, std::unique_ptr<ViewEntry>> views;

  class ControllerCreatedHandler;
  void ConfigureWebView(ViewEntry* entry);
  void ApplyCookies(ViewEntry* entry, const std::vector<CookieData>& cookies);

  void EmitEvent(const std::string& method,
                 flutter::EncodableMap arguments) {
    if (!channel) {
      return;
    }
    channel->InvokeMethod(method,
                          std::make_unique<flutter::EncodableValue>(arguments));
  }

  void EmitError(const std::string& view_id, int code,
                 const std::string& description, const std::string& url,
                 bool is_main_frame) {
    flutter::EncodableMap args;
    args[flutter::EncodableValue("viewId")] = flutter::EncodableValue(view_id);
    args[flutter::EncodableValue("code")] = flutter::EncodableValue(code);
    args[flutter::EncodableValue("description")] =
        flutter::EncodableValue(description);
    if (!url.empty()) {
      args[flutter::EncodableValue("url")] = flutter::EncodableValue(url);
    }
    args[flutter::EncodableValue("isMainFrame")] =
        flutter::EncodableValue(is_main_frame);
    EmitEvent("onError", args);
  }

  class PageBridgeAddedHandler
      : public ComCallbackBase<
            ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler> {
   public:
    HRESULT STDMETHODCALLTYPE Invoke(HRESULT, LPCWSTR) override { return S_OK; }
  };

  class ExecuteScriptHandler
      : public ComCallbackBase<ICoreWebView2ExecuteScriptCompletedHandler> {
   public:
    explicit ExecuteScriptHandler(MethodResultPtr result)
        : result_(std::move(result)) {}
    HRESULT STDMETHODCALLTYPE Invoke(HRESULT error_code,
                                     LPCWSTR result_json) override {
      if (!result_) {
        return S_OK;
      }
      if (FAILED(error_code)) {
        result_->Error("WEBVIEW_ERROR", "evaluateJavascript failed");
        return S_OK;
      }
      if (result_json == nullptr) {
        result_->Success();
        return S_OK;
      }
      std::wstring json(result_json);
      if (json == L"null" || json == L"undefined") {
        result_->Success();
        return S_OK;
      }
      if (json.size() >= 2 && json.front() == L'"' && json.back() == L'"') {
        json = json.substr(1, json.size() - 2);
      }
      result_->Success(flutter::EncodableValue(WideToUtf8(json)));
      return S_OK;
    }

   private:
    MethodResultPtr result_;
  };

  class NavigationStartingHandler
      : public ComCallbackBase<ICoreWebView2NavigationStartingEventHandler> {
   public:
    NavigationStartingHandler(Impl* impl, std::wstring view_id,
                              std::shared_ptr<std::atomic<bool>> alive)
        : impl_(impl), view_id_(std::move(view_id)),
          alive_(std::move(alive)) {}
    HRESULT STDMETHODCALLTYPE Invoke(
        ICoreWebView2*,
        ICoreWebView2NavigationStartingEventArgs* args) override {
      if (impl_ == nullptr || !alive_ || !alive_->load() || args == nullptr) {
        return S_OK;
      }
      LPWSTR uri = nullptr;
      if (FAILED(args->get_Uri(&uri)) || uri == nullptr) {
        return S_OK;
      }
      std::wstring url(uri);
      CoTaskMemFree(uri);
      std::string view_id = WideToUtf8(view_id_);
      if (!IsHttpUrlWide(url)) {
        args->put_Cancel(TRUE);
        impl_->EmitError(view_id, -10, "Blocked non-http(s) navigation",
                         WideToUtf8(url), true);
        return S_OK;
      }
      flutter::EncodableMap args_map;
      args_map[flutter::EncodableValue("viewId")] =
          flutter::EncodableValue(view_id);
      args_map[flutter::EncodableValue("url")] =
          flutter::EncodableValue(WideToUtf8(url));
      impl_->EmitEvent("onPageStarted", args_map);
      impl_->EmitEvent("onUrlChanged", args_map);
      return S_OK;
    }

   private:
    Impl* impl_;
    std::wstring view_id_;
    std::shared_ptr<std::atomic<bool>> alive_;
  };

  class NavigationCompletedHandler
      : public ComCallbackBase<ICoreWebView2NavigationCompletedEventHandler> {
   public:
    NavigationCompletedHandler(Impl* impl, std::wstring view_id,
                               std::shared_ptr<std::atomic<bool>> alive)
        : impl_(impl), view_id_(std::move(view_id)),
          alive_(std::move(alive)) {}
    HRESULT STDMETHODCALLTYPE Invoke(
        ICoreWebView2* sender,
        ICoreWebView2NavigationCompletedEventArgs* args) override {
      if (impl_ == nullptr || !alive_ || !alive_->load()) {
        return S_OK;
      }
      BOOL success = FALSE;
      if (args != nullptr) {
        args->get_IsSuccess(&success);
      }
      std::string view_id = WideToUtf8(view_id_);
      std::string url;
      if (sender != nullptr) {
        LPWSTR source = nullptr;
        if (SUCCEEDED(sender->get_Source(&source)) && source != nullptr) {
          url = WideToUtf8(source);
          CoTaskMemFree(source);
        }
      }
      if (!success) {
        COREWEBVIEW2_WEB_ERROR_STATUS status =
            COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
        if (args != nullptr) {
          args->get_WebErrorStatus(&status);
        }
        impl_->EmitError(view_id, static_cast<int>(status),
                         "WebView2 navigation failed", url, true);
        return S_OK;
      }
      flutter::EncodableMap args_map;
      args_map[flutter::EncodableValue("viewId")] =
          flutter::EncodableValue(view_id);
      args_map[flutter::EncodableValue("url")] =
          flutter::EncodableValue(url);
      impl_->EmitEvent("onPageFinished", args_map);
      return S_OK;
    }

   private:
    Impl* impl_;
    std::wstring view_id_;
    std::shared_ptr<std::atomic<bool>> alive_;
  };

  class DocumentTitleChangedHandler
      : public ComCallbackBase<ICoreWebView2DocumentTitleChangedEventHandler> {
   public:
    DocumentTitleChangedHandler(Impl* impl, std::wstring view_id,
                                std::shared_ptr<std::atomic<bool>> alive)
        : impl_(impl), view_id_(std::move(view_id)),
          alive_(std::move(alive)) {}
    HRESULT STDMETHODCALLTYPE Invoke(ICoreWebView2* sender,
                                     IUnknown*) override {
      if (impl_ == nullptr || !alive_ || !alive_->load() ||
          sender == nullptr) {
        return S_OK;
      }
      LPWSTR title = nullptr;
      if (FAILED(sender->get_DocumentTitle(&title)) || title == nullptr) {
        return S_OK;
      }
      std::string title_utf8 = WideToUtf8(title);
      CoTaskMemFree(title);
      flutter::EncodableMap args;
      args[flutter::EncodableValue("viewId")] =
          flutter::EncodableValue(WideToUtf8(view_id_));
      args[flutter::EncodableValue("title")] =
          flutter::EncodableValue(title_utf8);
      impl_->EmitEvent("onTitleChanged", args);
      return S_OK;
    }

   private:
    Impl* impl_;
    std::wstring view_id_;
    std::shared_ptr<std::atomic<bool>> alive_;
  };

  class SourceChangedHandler
      : public ComCallbackBase<ICoreWebView2SourceChangedEventHandler> {
   public:
    SourceChangedHandler(Impl* impl, std::wstring view_id,
                         std::shared_ptr<std::atomic<bool>> alive)
        : impl_(impl), view_id_(std::move(view_id)),
          alive_(std::move(alive)) {}
    HRESULT STDMETHODCALLTYPE Invoke(
        ICoreWebView2* sender,
        ICoreWebView2SourceChangedEventArgs*) override {
      if (impl_ == nullptr || !alive_ || !alive_->load() ||
          sender == nullptr) {
        return S_OK;
      }
      LPWSTR source = nullptr;
      if (FAILED(sender->get_Source(&source)) || source == nullptr) {
        return S_OK;
      }
      std::string url = WideToUtf8(source);
      CoTaskMemFree(source);
      flutter::EncodableMap args;
      args[flutter::EncodableValue("viewId")] =
          flutter::EncodableValue(WideToUtf8(view_id_));
      args[flutter::EncodableValue("url")] = flutter::EncodableValue(url);
      impl_->EmitEvent("onUrlChanged", args);
      return S_OK;
    }

   private:
    Impl* impl_;
    std::wstring view_id_;
    std::shared_ptr<std::atomic<bool>> alive_;
  };

  class WebMessageReceivedHandler
      : public ComCallbackBase<ICoreWebView2WebMessageReceivedEventHandler> {
   public:
    WebMessageReceivedHandler(Impl* impl, std::wstring view_id,
                              std::shared_ptr<std::atomic<bool>> alive)
        : impl_(impl), view_id_(std::move(view_id)),
          alive_(std::move(alive)) {}
    HRESULT STDMETHODCALLTYPE Invoke(
        ICoreWebView2* sender,
        ICoreWebView2WebMessageReceivedEventArgs* args) override {
      if (impl_ == nullptr || !alive_ || !alive_->load() || args == nullptr) {
        return S_OK;
      }
      LPWSTR message = nullptr;
      bool from_json = false;
      if (FAILED(args->TryGetWebMessageAsString(&message)) ||
          message == nullptr) {
        if (FAILED(args->get_WebMessageAsJson(&message)) || message == nullptr) {
          return S_OK;
        }
        from_json = true;
      }
      std::wstring raw(message);
      CoTaskMemFree(message);
      std::wstring channel = L"default";
      std::wstring payload = raw;
      if (!from_json) {
        size_t newline = raw.find(L'\n');
        if (newline != std::wstring::npos) {
          channel = raw.substr(0, newline);
          payload = raw.substr(newline + 1);
          if (channel.empty()) {
            channel = L"default";
          }
        }
      }
      std::string origin;
      if (sender != nullptr) {
        LPWSTR source = nullptr;
        if (SUCCEEDED(sender->get_Source(&source)) && source != nullptr) {
          origin = WideToUtf8(source);
          CoTaskMemFree(source);
        }
      }
      flutter::EncodableMap event_args;
      event_args[flutter::EncodableValue("viewId")] =
          flutter::EncodableValue(WideToUtf8(view_id_));
      event_args[flutter::EncodableValue("channel")] =
          flutter::EncodableValue(WideToUtf8(channel));
      event_args[flutter::EncodableValue("payload")] =
          flutter::EncodableValue(WideToUtf8(payload));
      if (!origin.empty()) {
        event_args[flutter::EncodableValue("origin")] =
            flutter::EncodableValue(origin);
      }
      impl_->EmitEvent("onMessage", event_args);
      return S_OK;
    }

   private:
    Impl* impl_;
    std::wstring view_id_;
    std::shared_ptr<std::atomic<bool>> alive_;
  };

  class EnvironmentCreatedHandler
      : public ComCallbackBase<
            ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler> {
   public:
    EnvironmentCreatedHandler(Impl* impl, std::wstring view_id,
                              std::shared_ptr<PendingCreate> pending,
                              std::shared_ptr<std::atomic<bool>> alive)
        : impl_(impl), view_id_(std::move(view_id)),
          pending_(std::move(pending)), alive_(std::move(alive)) {}
    HRESULT STDMETHODCALLTYPE Invoke(
        HRESULT error_code, ICoreWebView2Environment* environment) override {
      if (impl_ == nullptr || !alive_ || !alive_->load()) {
        if (pending_) {
          pending_->CompleteMap(false, "Windows WebView2 plugin disposed");
        }
        return S_OK;
      }
      if (FAILED(error_code) || environment == nullptr) {
        if (pending_) {
          pending_->CompleteMap(
              false, "Failed to create WebView2 environment (HRESULT " +
                         std::to_string(static_cast<long>(error_code)) + ")");
        }
        return S_OK;
      }
      auto it = impl_->views.find(view_id_);
      if (it == impl_->views.end()) {
        if (pending_) {
          pending_->CompleteMap(false, "WebView2 view was disposed");
        }
        return S_OK;
      }
      ViewEntry* entry = it->second.get();
      environment->AddRef();
      entry->environment = environment;
      if (entry->host_window == nullptr) {
        if (pending_) {
          pending_->CompleteMap(false, "WebView2 host window unavailable");
        }
        return S_OK;
      }
      auto* controller_handler =
          new ControllerCreatedHandler(impl_, view_id_, pending_, alive_);
      HRESULT hr = environment->CreateCoreWebView2Controller(
          entry->host_window, controller_handler);
      controller_handler->Release();
      if (FAILED(hr) && pending_) {
        pending_->CompleteMap(false, "CreateCoreWebView2Controller failed");
      }
      return S_OK;
    }

   private:
    Impl* impl_;
    std::wstring view_id_;
    std::shared_ptr<PendingCreate> pending_;
    std::shared_ptr<std::atomic<bool>> alive_;
  };

  class ControllerCreatedHandler
      : public ComCallbackBase<
            ICoreWebView2CreateCoreWebView2ControllerCompletedHandler> {
   public:
    ControllerCreatedHandler(Impl* impl, std::wstring view_id,
                             std::shared_ptr<PendingCreate> pending,
                             std::shared_ptr<std::atomic<bool>> alive)
        : impl_(impl), view_id_(std::move(view_id)),
          pending_(std::move(pending)), alive_(std::move(alive)) {}
    HRESULT STDMETHODCALLTYPE Invoke(
        HRESULT error_code, ICoreWebView2Controller* controller) override {
      if (impl_ == nullptr || !alive_ || !alive_->load()) {
        if (pending_) {
          pending_->CompleteMap(false, "Windows WebView2 plugin disposed");
        }
        return S_OK;
      }
      if (FAILED(error_code) || controller == nullptr) {
        if (pending_) {
          pending_->CompleteMap(
              false, "Failed to create WebView2 controller (HRESULT " +
                         std::to_string(static_cast<long>(error_code)) + ")");
        }
        return S_OK;
      }
      auto it = impl_->views.find(view_id_);
      if (it == impl_->views.end()) {
        controller->Close();
        if (pending_) {
          pending_->CompleteMap(false, "WebView2 view was disposed");
        }
        return S_OK;
      }
      ViewEntry* entry = it->second.get();
      controller->AddRef();
      entry->controller = controller;
      controller->put_IsVisible(TRUE);
      RECT rect = {0, 0, 0, 0};
      if (entry->host_window != nullptr &&
          GetClientRect(entry->host_window, &rect)) {
        controller->put_Bounds(rect);
      }
      ICoreWebView2* webview = nullptr;
      if (FAILED(controller->get_CoreWebView2(&webview)) || webview == nullptr) {
        if (pending_) {
          pending_->CompleteMap(false, "WebView2 CoreWebView2 unavailable");
        }
        return S_OK;
      }
      entry->webview = webview;  // get_CoreWebView2 returns an owned reference.
      impl_->ConfigureWebView(entry);
      if (!entry->pending_cookies.empty()) {
        impl_->ApplyCookies(entry, entry->pending_cookies);
        entry->pending_cookies.clear();
      }
      if (pending_) {
        pending_->CompleteBool(true);
      }
      return S_OK;
    }

   private:
    Impl* impl_;
    std::wstring view_id_;
    std::shared_ptr<PendingCreate> pending_;
    std::shared_ptr<std::atomic<bool>> alive_;
  };

  void NavigateWithHeaders(ViewEntry* entry, const std::string& url,
                           const std::map<std::string, std::string>& headers) {
    if (entry == nullptr || entry->webview == nullptr) {
      return;
    }
    std::wstring wide_url = Utf8ToWide(url);
    if (headers.empty() || entry->environment == nullptr) {
      entry->webview->Navigate(wide_url.c_str());
      return;
    }
    std::wstring header_string;
    for (const auto& header : headers) {
      header_string += Utf8ToWide(header.first);
      header_string += L": ";
      header_string += Utf8ToWide(header.second);
      header_string += L"\r\n";
    }
    ICoreWebView2Environment2* environment2 = nullptr;
    if (SUCCEEDED(entry->environment->QueryInterface(
            __uuidof(ICoreWebView2Environment2),
            reinterpret_cast<void**>(&environment2))) &&
        environment2 != nullptr) {
      ICoreWebView2WebResourceRequest* request = nullptr;
      HRESULT hr = environment2->CreateWebResourceRequest(
          wide_url.c_str(), L"GET", nullptr, header_string.c_str(), &request);
      environment2->Release();
      if (SUCCEEDED(hr) && request != nullptr) {
        ICoreWebView2_2* webview2 = nullptr;
        if (SUCCEEDED(entry->webview->QueryInterface(
                __uuidof(ICoreWebView2_2),
                reinterpret_cast<void**>(&webview2))) &&
            webview2 != nullptr) {
          webview2->NavigateWithWebResourceRequest(request);
          webview2->Release();
          request->Release();
          return;
        }
        request->Release();
      }
    }
    entry->webview->Navigate(wide_url.c_str());
  }


  void DisposeView(const std::wstring& view_id) {
    auto it = views.find(view_id);
    if (it == views.end()) {
      return;
    }
    ViewEntry* entry = it->second.get();
    if (entry->pending_create) {
      entry->pending_create->CompleteMap(false, "WebView2 view disposed");
    }
    if (entry->webview != nullptr) {
      if (entry->events_registered) {
        entry->webview->remove_NavigationStarting(
            entry->navigation_starting_token);
      }
      entry->webview->remove_NavigationCompleted(
          entry->navigation_completed_token);
      entry->webview->remove_DocumentTitleChanged(entry->document_title_token);
      entry->webview->remove_SourceChanged(entry->source_changed_token);
      entry->webview->remove_WebMessageReceived(entry->web_message_token);
    }
    if (entry->controller != nullptr) {
      entry->controller->Close();
      entry->controller->Release();
      entry->controller = nullptr;
    }
    if (entry->webview != nullptr) {
      entry->webview->Release();
      entry->webview = nullptr;
    }
    if (entry->environment != nullptr) {
      entry->environment->Release();
      entry->environment = nullptr;
    }
    if (entry->host_window != nullptr) {
      DestroyWindow(entry->host_window);
      entry->host_window = nullptr;
    }
    views.erase(it);
  }

  void DisposeAllViews() {
    std::vector<std::wstring> ids;
    for (const auto& entry : views) {
      ids.push_back(entry.first);
    }
    for (const std::wstring& id : ids) {
      DisposeView(id);
    }
  }

  std::pair<bool, std::string> Availability() {
    std::wstring version = FindWebView2RuntimeVersionFromRegistry();
    if (version.empty() && loader_module != nullptr) {
      using VersionFn = HRESULT(STDAPICALLTYPE*)(PCWSTR, LPWSTR*);
      auto version_fn = reinterpret_cast<VersionFn>(
          GetProcAddress(loader_module,
                         "GetAvailableCoreWebView2BrowserVersionString"));
      if (version_fn != nullptr) {
        LPWSTR info = nullptr;
        if (SUCCEEDED(version_fn(nullptr, &info)) && info != nullptr) {
          version = info;
          CoTaskMemFree(info);
        }
      }
    }
    if (version.empty()) {
      return {false, "WebView2 Runtime is not installed"};
    }
    std::string version_utf8 = WideToUtf8(version);
    if (create_environment == nullptr || loader_module == nullptr) {
      return {false,
              "WebView2 Runtime " + version_utf8 +
                  " found, but WebView2Loader.dll or <WebView2.h> SDK headers "
                  "were not available at build time"};
    }
    return {true, "WebView2 Runtime " + version_utf8};
  }
#else  // !RUST_BROWSER_HAS_WEBVIEW2_SDK
  std::pair<bool, std::string> Availability() {
    std::wstring version = FindWebView2RuntimeVersionFromRegistry();
    if (version.empty()) {
      using VersionFn = HRESULT(STDAPICALLTYPE*)(PCWSTR, LPWSTR*);
      if (loader_module != nullptr) {
        auto version_fn = reinterpret_cast<VersionFn>(
            GetProcAddress(loader_module,
                           "GetAvailableCoreWebView2BrowserVersionString"));
        if (version_fn != nullptr) {
          LPWSTR info = nullptr;
          if (SUCCEEDED(version_fn(nullptr, &info)) && info != nullptr) {
            version = info;
            CoTaskMemFree(info);
          }
        }
      }
    }
    if (version.empty()) {
      return {false,
              "WebView2 Runtime not detected (registry/WebView2Loader.dll)"};
    }
    return {false,
            "WebView2 Runtime " + WideToUtf8(version) +
                " detected, but this build was compiled without <WebView2.h>; "
                "add the WebView2 SDK headers to enable native WebView2"};
  }
#endif  // RUST_BROWSER_HAS_WEBVIEW2_SDK

  void HandleMethodCall(const flutter::MethodCall<flutter::EncodableValue>& call,
                        std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                            result_ptr) {
    MethodResultPtr result = ShareResult(std::move(result_ptr));
    const flutter::EncodableMap* args =
        std::get_if<flutter::EncodableMap>(call.arguments());
    static const flutter::EncodableMap kEmptyMap;
    const flutter::EncodableMap& safe_args = args != nullptr ? *args : kEmptyMap;

    int64_t protocol_version = MapInt(safe_args, "protocolVersion", 0);
    if (protocol_version != 0 && protocol_version != kProtocolVersion) {
      result->Error("UNSUPPORTED", "Unsupported protocolVersion");
      return;
    }

    const std::string method = call.method_name();
    const std::string kind = MapString(safe_args, "kind");
    const std::string view_id = MapString(safe_args, "viewId", "default");

    auto availability = Availability();
    auto send_unavailable = [&result](const std::string& reason) {
      flutter::EncodableMap map;
      map[flutter::EncodableValue("available")] = flutter::EncodableValue(false);
      map[flutter::EncodableValue("reason")] = flutter::EncodableValue(reason);
      result->Success(flutter::EncodableValue(map));
    };

    if (method == "isAvailable") {
      if (!kind.empty() && kind != "windows_webview2") {
        send_unavailable("Windows WebView2 plugin does not support kind '" +
                         kind + "'");
        return;
      }
      flutter::EncodableMap map;
      map[flutter::EncodableValue("available")] =
          flutter::EncodableValue(availability.first);
      map[flutter::EncodableValue("reason")] =
          flutter::EncodableValue(availability.second);
      result->Success(flutter::EncodableValue(map));
      return;
    }

    if (!kind.empty() && kind != "windows_webview2") {
      result->Error("UNSUPPORTED",
                    "Windows WebView2 plugin does not support kind '" + kind +
                        "'");
      return;
    }

#if RUST_BROWSER_HAS_WEBVIEW2_SDK
    if (method == "create") {
      if (!availability.first) {
        send_unavailable(availability.second);
        return;
      }
      if (views.find(Utf8ToWide(view_id)) != views.end()) {
        DisposeView(Utf8ToWide(view_id));
      }
      auto entry = std::make_unique<ViewEntry>();
      entry->view_id = Utf8ToWide(view_id);
      entry->view_id_utf8 = view_id;
      entry->headers = ParseHeaders(safe_args, "headers");
      entry->pending_cookies = ParseCookies(safe_args, "cookies");
      RECT parent_rect = {0, 0, 800, 600};
      if (parent_window != nullptr) {
        GetClientRect(parent_window, &parent_rect);
      }
      int width = std::max<int>(1, parent_rect.right - parent_rect.left);
      int height = std::max<int>(1, parent_rect.bottom - parent_rect.top);
      entry->host_window = CreateWindowExW(
          0, L"STATIC", L"", WS_CHILD | WS_VISIBLE | WS_CLIPCHILDREN, 0, 0,
          width, height, parent_window, nullptr, GetModuleHandleW(nullptr),
          nullptr);
      if (entry->host_window == nullptr) {
        send_unavailable("Failed to create WebView2 host child window");
        return;
      }
      auto pending = std::make_shared<PendingCreate>();
      pending->result = result;
      entry->pending_create = pending;
      ViewEntry* raw_entry = entry.get();
      views[entry->view_id] = std::move(entry);
      std::wstring user_data = UserDataFolderForView(raw_entry->view_id);
      auto* environment_handler = new EnvironmentCreatedHandler(
          this, raw_entry->view_id, pending, alive);
      HRESULT hr = create_environment(nullptr, user_data.c_str(), nullptr,
                                      environment_handler);
      environment_handler->Release();
      if (FAILED(hr)) {
        pending->CompleteMap(false, "CreateCoreWebView2Environment failed");
        DisposeView(raw_entry->view_id);
      }
      return;
    }
#else
    if (method == "create") {
      send_unavailable(availability.second);
      return;
    }
#endif

#if RUST_BROWSER_HAS_WEBVIEW2_SDK
    if (method == "dispose") {
      DisposeView(Utf8ToWide(view_id));
      result->Success();
      return;
    }

    auto it = views.find(Utf8ToWide(view_id));
    if (it == views.end() || it->second->webview == nullptr) {
      result->Error("NO_VIEW", "No WebView exists for viewId '" + view_id + "'");
      return;
    }
    ViewEntry* entry = it->second.get();

    if (method == "loadUrl") {
      std::string url = MapString(safe_args, "url");
      if (!IsHttpUrlWide(Utf8ToWide(url))) {
        result->Error("INVALID_URL",
                      "Only http/https URLs with a host are supported");
        return;
      }
      auto headers = ParseHeaders(safe_args, "headers");
      if (!headers.empty() || MapField(safe_args, "headers") != nullptr) {
        entry->headers = headers;
      } else {
        headers = entry->headers;
      }
      std::vector<CookieData> cookies = ParseCookies(safe_args, "cookies");
      if (!cookies.empty()) {
        ApplyCookies(entry, cookies);
      }
      NavigateWithHeaders(entry, url, headers);
      result->Success();
      return;
    }

    if (method == "evaluateJavascript") {
      std::string script = MapString(safe_args, "script");
      auto* handler = new ExecuteScriptHandler(result);
      HRESULT hr = entry->webview->ExecuteScript(Utf8ToWide(script).c_str(),
                                                 handler);
      handler->Release();
      if (FAILED(hr)) {
        result->Error("WEBVIEW_ERROR", "ExecuteScript failed");
      }
      return;
    }

    if (method == "goBack" || method == "goForward") {
      BOOL can = FALSE;
      if (method == "goBack") {
        entry->webview->get_CanGoBack(&can);
        if (can) {
          entry->webview->GoBack();
        }
      } else {
        entry->webview->get_CanGoForward(&can);
        if (can) {
          entry->webview->GoForward();
        }
      }
      result->Success(flutter::EncodableValue(can != FALSE));
      return;
    }

    if (method == "reload") {
      entry->webview->Reload();
      result->Success();
      return;
    }

    if (method == "postMessage") {
      std::string channel_name = MapString(safe_args, "channel", "default");
      std::string payload = MapString(safe_args, "payload", "null");
      if (payload.empty()) {
        payload = "null";
      }
      // payload is already a JSON-encoded string from Dart; insert it raw so
      // the page receives the original JSON value.
      std::wstring json = L"{\"channel\":\"" +
                          JsonEscapeWide(Utf8ToWide(channel_name)) +
                          L"\",\"payload\":" + Utf8ToWide(payload) + L"}";
      HRESULT hr = entry->webview->PostWebMessageAsJson(json.c_str());
      if (FAILED(hr)) {
        result->Error("POST_MESSAGE_FAILED", "PostWebMessageAsJson failed");
        return;
      }
      result->Success();
      return;
    }

    if (method == "injectCookies") {
      ApplyCookies(entry, ParseCookies(safe_args, "cookies"));
      result->Success();
      return;
    }

    if (method == "setHeaders") {
      entry->headers = ParseHeaders(safe_args, "headers");
      result->Success();
      return;
    }
    result->NotImplemented();
#else
    if (method == "dispose") {
      result->Success();
      return;
    }
    result->Error("UNAVAILABLE", availability.second);
#endif
  }
};

#if RUST_BROWSER_HAS_WEBVIEW2_SDK
void WebView2Plugin::Impl::ConfigureWebView(ViewEntry* entry) {
    ICoreWebView2* webview = entry->webview;
    if (webview == nullptr) {
      return;
    }
    ICoreWebView2Settings* settings = nullptr;
    if (SUCCEEDED(webview->get_Settings(&settings)) && settings != nullptr) {
      settings->put_IsScriptEnabled(TRUE);
      settings->put_IsWebMessageEnabled(TRUE);
      settings->put_AreDefaultScriptDialogsEnabled(TRUE);
      settings->put_AreDevToolsEnabled(FALSE);
      settings->put_IsStatusBarEnabled(FALSE);
      settings->put_IsBuiltInErrorPageEnabled(TRUE);
      settings->put_IsZoomControlEnabled(FALSE);
      settings->put_AreDefaultContextMenusEnabled(TRUE);
      settings->Release();
    }
    auto* bridge_added = new PageBridgeAddedHandler();
    webview->AddScriptToExecuteOnDocumentCreated(
        Utf8ToWide(kPageBridgeShim).c_str(), bridge_added);
    bridge_added->Release();

    auto* navigation_starting =
        new NavigationStartingHandler(this, entry->view_id, alive);
    if (SUCCEEDED(webview->add_NavigationStarting(
            navigation_starting, &entry->navigation_starting_token))) {
      entry->events_registered = true;
    }
    navigation_starting->Release();

    auto* navigation_completed =
        new NavigationCompletedHandler(this, entry->view_id, alive);
    webview->add_NavigationCompleted(navigation_completed,
                                     &entry->navigation_completed_token);
    navigation_completed->Release();

    auto* title_handler = new DocumentTitleChangedHandler(this, entry->view_id, alive);
    webview->add_DocumentTitleChanged(title_handler, &entry->document_title_token);
    title_handler->Release();

    auto* source_handler = new SourceChangedHandler(this, entry->view_id, alive);
    webview->add_SourceChanged(source_handler, &entry->source_changed_token);
    source_handler->Release();

    auto* message_handler = new WebMessageReceivedHandler(this, entry->view_id, alive);
    webview->add_WebMessageReceived(message_handler, &entry->web_message_token);
    message_handler->Release();
  }

void WebView2Plugin::Impl::ApplyCookies(ViewEntry* entry,
                                        const std::vector<CookieData>& cookies) {
    if (entry == nullptr || entry->webview == nullptr || cookies.empty()) {
      return;
    }
    ICoreWebView2_2* webview2 = nullptr;
    if (FAILED(entry->webview->QueryInterface(
            __uuidof(ICoreWebView2_2),
            reinterpret_cast<void**>(&webview2))) ||
        webview2 == nullptr) {
      return;
    }
    ICoreWebView2CookieManager* manager = nullptr;
    if (FAILED(webview2->get_CookieManager(&manager)) || manager == nullptr) {
      webview2->Release();
      return;
    }
    for (const CookieData& cookie : cookies) {
      std::wstring name = Utf8ToWide(cookie.name);
      std::wstring value = Utf8ToWide(cookie.value);
      std::wstring domain = Utf8ToWide(cookie.domain);
      std::wstring path = Utf8ToWide(cookie.path.empty() ? "/" : cookie.path);
      if (domain.empty()) {
        // WebView2 requires a domain; skip entries without one rather than
        // applying a cookie to an unintended origin.
        continue;
      }
      ICoreWebView2Cookie* native_cookie = nullptr;
      if (FAILED(manager->CreateCookie(name.c_str(), value.c_str(),
                                       domain.c_str(), path.c_str(),
                                       &native_cookie)) ||
          native_cookie == nullptr) {
        continue;
      }
      native_cookie->put_IsSecure(cookie.secure ? TRUE : FALSE);
      native_cookie->put_IsHttpOnly(cookie.http_only ? TRUE : FALSE);
      std::wstring same_site = Utf8ToWide(cookie.same_site);
      if (_wcsicmp(same_site.c_str(), L"Strict") == 0) {
        native_cookie->put_SameSite(
            COREWEBVIEW2_COOKIE_SAME_SITE_KIND_STRICT);
      } else if (_wcsicmp(same_site.c_str(), L"None") == 0) {
        native_cookie->put_SameSite(COREWEBVIEW2_COOKIE_SAME_SITE_KIND_NONE);
      } else {
        native_cookie->put_SameSite(COREWEBVIEW2_COOKIE_SAME_SITE_KIND_LAX);
      }
      if (cookie.has_expires && cookie.expires_at > 0.0) {
        native_cookie->put_Expires(cookie.expires_at);
      }
      manager->AddOrUpdateCookie(native_cookie);
      native_cookie->Release();
    }
    manager->Release();
    webview2->Release();
  }
#endif  // RUST_BROWSER_HAS_WEBVIEW2_SDK

WebView2Plugin::WebView2Plugin() : impl_(std::make_unique<Impl>()) {}

WebView2Plugin::~WebView2Plugin() { Dispose(); }

bool WebView2Plugin::Initialize(flutter::FlutterEngine* engine,
                                HWND parent_window) {
  if (engine == nullptr) {
    return false;
  }
  impl_->parent_window = parent_window;
  std::wstring loader_path = FindWebView2LoaderPath();
  if (!loader_path.empty()) {
    impl_->loader_module = LoadLibraryW(loader_path.c_str());
  }
  if (impl_->loader_module == nullptr) {
    impl_->loader_module = LoadLibraryW(L"WebView2Loader.dll");
  }
#if RUST_BROWSER_HAS_WEBVIEW2_SDK
  if (impl_->loader_module != nullptr) {
    impl_->create_environment = reinterpret_cast<
        Impl::CreateEnvironmentFn>(
        GetProcAddress(impl_->loader_module,
                       "CreateCoreWebView2EnvironmentWithOptions"));
  }
#endif
  impl_->channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          engine->messenger(), kChannelNameUtf8,
          &flutter::StandardMethodCodec::GetInstance());
  impl_->channel->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { impl_->HandleMethodCall(call, std::move(result)); });
  return true;
}

void WebView2Plugin::ResizeViews() {
  if (!impl_ || impl_->parent_window == nullptr) {
    return;
  }
#if RUST_BROWSER_HAS_WEBVIEW2_SDK
  RECT rect = {0, 0, 0, 0};
  if (!GetClientRect(impl_->parent_window, &rect)) {
    return;
  }
  int width = std::max<int>(1, rect.right - rect.left);
  int height = std::max<int>(1, rect.bottom - rect.top);
  for (auto& pair : impl_->views) {
    Impl::ViewEntry* entry = pair.second.get();
    if (entry->host_window != nullptr) {
      MoveWindow(entry->host_window, 0, 0, width, height, TRUE);
    }
    if (entry->controller != nullptr) {
      RECT bounds = {0, 0, width, height};
      entry->controller->put_Bounds(bounds);
    }
  }
#endif
}

void WebView2Plugin::Dispose() {
  if (!impl_) {
    return;
  }
  if (impl_->alive) {
    impl_->alive->store(false);
  }
  if (impl_->channel) {
    impl_->channel->SetMethodCallHandler(nullptr);
    impl_->channel.reset();
  }
#if RUST_BROWSER_HAS_WEBVIEW2_SDK
  impl_->DisposeAllViews();
#endif
  if (impl_->loader_module != nullptr) {
    FreeLibrary(impl_->loader_module);
    impl_->loader_module = nullptr;
  }
}
