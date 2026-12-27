#include "mse_plugin.h"

#include <flutter/encodable_value.h>
#include <flutter/flutter_engine.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <windows.h>

#include <objbase.h>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <cwchar>
#include <map>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#if defined(__has_include)
#if __has_include(<mfapi.h>) && __has_include(<mfidl.h>) && \
    __has_include(<mfreadwrite.h>) && __has_include(<mferror.h>) && \
    __has_include(<wrl/client.h>)
#define RUST_BROWSER_HAS_MF_MSE 1
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <wrl/client.h>
#endif
#endif
#ifndef RUST_BROWSER_HAS_MF_MSE
#define RUST_BROWSER_HAS_MF_MSE 0
#endif

namespace {

constexpr char kChannelName[] = "rust_browser/mse";
constexpr char kProtocolVersion = 1;
constexpr size_t kMaxAppendBytes = 8 * 1024 * 1024;
constexpr uint64_t kMaxSessionBytes = 64 * 1024 * 1024;
constexpr size_t kMaxSourceBuffers = 8;
constexpr size_t kMaxSessions = 8;
constexpr double kMaxDurationSeconds = 86400.0;

std::string HrToString(HRESULT hr) {
  char buffer[32] = {0};
  std::snprintf(buffer, sizeof(buffer), "0x%08lx",
                static_cast<unsigned long>(hr));
  return std::string(buffer);
}

std::wstring Utf8ToWide(const std::string& value) {
  if (value.empty()) return std::wstring();
  int size = MultiByteToWideChar(CP_UTF8, 0, value.data(),
                                 static_cast<int>(value.size()), nullptr, 0);
  if (size <= 0) return std::wstring();
  std::wstring result(static_cast<size_t>(size), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, value.data(), static_cast<int>(value.size()),
                      &result[0], size);
  return result;
}

std::string Trim(const std::string& value) {
  size_t start = 0;
  while (start < value.size() &&
         std::isspace(static_cast<unsigned char>(value[start]))) {
    start++;
  }
  size_t end = value.size();
  while (end > start &&
         std::isspace(static_cast<unsigned char>(value[end - 1]))) {
    end--;
  }
  return value.substr(start, end - start);
}

std::string Lower(std::string value) {
  for (char& c : value) {
    c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  }
  return value;
}

bool ValidSessionId(const std::string& id) {
  if (id.empty() || id.size() > 64) return false;
  for (char c : id) {
    bool ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
              (c >= '0' && c <= '9') || c == '_' || c == '-';
    if (!ok) return false;
  }
  return true;
}

bool AllowedContainer(const std::string& container) {
  return container == "video/mp4" || container == "audio/mp4" ||
         container == "video/webm" || container == "audio/webm";
}

bool AllowedCodec(const std::string& codec) {
  static const char* kPrefixes[] = {
      "avc1", "avc3", "hvc1", "hev1", "vp8",  "vp9", "vp09",
      "av01", "mp4a", "opus", "vorbis", "flac", "ac-3", "ec-3", "aac",
  };
  for (const char* prefix : kPrefixes) {
    std::string p(prefix);
    if (codec == p || codec.rfind(p + ".", 0) == 0) return true;
  }
  return false;
}

std::string ContainerOf(const std::string& mime) {
  size_t semi = mime.find(';');
  std::string container = semi == std::string::npos ? mime : mime.substr(0, semi);
  return Lower(Trim(container));
}

// Strict MSE MIME allowlist; rejects unknown containers/codecs and oversized or
// malformed codec lists. Mirrors ExoPlayerMseController.validateMime.
bool ValidateMime(const std::string& raw, std::string* error) {
  std::string mime = Trim(raw);
  if (mime.empty() || mime.size() > 256) {
    if (error) *error = "Missing or oversized MIME type";
    return false;
  }
  size_t semi = mime.find(';');
  std::string container = ContainerOf(mime);
  if (!AllowedContainer(container)) {
    if (error) {
      *error = "Unsupported MSE container '" + container +
               "' (allowed: video/mp4, audio/mp4, video/webm, audio/webm)";
    }
    return false;
  }
  if (semi != std::string::npos) {
    std::string param = Trim(mime.substr(semi + 1));
    size_t eq = param.find('=');
    if (eq == std::string::npos ||
        Lower(Trim(param.substr(0, eq))) != "codecs") {
      if (error) *error = "Malformed codecs parameter in MIME '" + mime + "'";
      return false;
    }
    std::string value = Trim(param.substr(eq + 1));
    if (value.size() < 2 || value.front() != '"' || value.back() != '"') {
      if (error) *error = "Codecs parameter must be quoted in MIME '" + mime + "'";
      return false;
    }
    std::string inner = value.substr(1, value.size() - 2);
    std::vector<std::string> codecs;
    size_t pos = 0;
    while (pos <= inner.size()) {
      size_t comma = inner.find(',', pos);
      std::string token = Lower(
          Trim(inner.substr(pos, comma == std::string::npos ? std::string::npos
                                                             : comma - pos)));
      if (!token.empty()) codecs.push_back(token);
      if (comma == std::string::npos) break;
      pos = comma + 1;
    }
    if (codecs.empty() || codecs.size() > 4) {
      if (error) *error = "Invalid codec list in MIME '" + mime + "'";
      return false;
    }
    for (const std::string& codec : codecs) {
      if (codec.size() > 64) {
        if (error) *error = "Invalid codec '" + codec + "'";
        return false;
      }
      for (char c : codec) {
        bool ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
                  c == '.' || c == '+' || c == '-';
        if (!ok) {
          if (error) *error = "Invalid codec '" + codec + "'";
          return false;
        }
      }
      if (!AllowedCodec(codec)) {
        if (error) *error = "Unsupported codec '" + codec + "'";
        return false;
      }
    }
  }
  return true;
}

bool NormalizeHex(const std::string& raw, const std::vector<size_t>& byte_lengths,
                  std::string* out, std::string* error, const char* name) {
  std::string value = Trim(raw);
  if (value.size() >= 2 && value[0] == '0' &&
      (value[1] == 'x' || value[1] == 'X')) {
    value = value.substr(2);
  }
  std::string clean;
  clean.reserve(value.size());
  for (char c : value) {
    if (c == ' ' || c == '\t' || c == '\r' || c == '\n') continue;
    clean.push_back(c);
  }
  if (clean.empty() || clean.size() % 2 != 0) {
    if (error) *error = std::string(name) + " must be hexadecimal";
    return false;
  }
  for (char c : clean) {
    bool hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
               (c >= 'A' && c <= 'F');
    if (!hex) {
      if (error) *error = std::string(name) + " must be hexadecimal";
      return false;
    }
  }
  size_t bytes = clean.size() / 2;
  if (!byte_lengths.empty() &&
      std::find(byte_lengths.begin(), byte_lengths.end(), bytes) ==
          byte_lengths.end()) {
    if (error) {
      std::string expected;
      for (size_t i = 0; i < byte_lengths.size(); i++) {
        if (i > 0) expected += "/";
        expected += std::to_string(byte_lengths[i]);
      }
      *error = std::string(name) + " must be " + expected + " bytes";
    }
    return false;
  }
  if (out) *out = Lower(clean);
  return true;
}

int HexNibble(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

bool Base64Decode(const std::string& raw, std::vector<uint8_t>* out,
                  std::string* error) {
  static const char kAlphabet[] =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  int table[256];
  for (int i = 0; i < 256; i++) table[i] = -1;
  for (int i = 0; i < 64; i++) {
    table[static_cast<unsigned char>(kAlphabet[i])] = i;
  }
  std::string clean;
  clean.reserve(raw.size());
  for (char c : raw) {
    if (c == ' ' || c == '\t' || c == '\r' || c == '\n') continue;
    clean.push_back(c);
  }
  if (clean.empty()) {
    if (out) out->clear();
    return true;
  }
  if (clean.size() % 4 != 0) {
    if (error) *error = "Invalid base64 length";
    return false;
  }
  if (clean.size() > ((kMaxAppendBytes + 2) / 3) * 4 + 1024) {
    if (error) *error = "Payload too large";
    return false;
  }
  std::vector<uint8_t> result;
  result.reserve(clean.size() / 4 * 3);
  for (size_t i = 0; i < clean.size(); i += 4) {
    int values[4] = {0, 0, 0, 0};
    int padding = 0;
    for (int j = 0; j < 4; j++) {
      char c = clean[i + j];
      if (c == '=') {
        if (j < 2 || i + 4 != clean.size()) {
          if (error) *error = "Invalid base64 padding";
          return false;
        }
        padding++;
        values[j] = 0;
      } else {
        if (padding > 0) {
          if (error) *error = "Invalid base64 padding";
          return false;
        }
        unsigned char uc = static_cast<unsigned char>(c);
        if (table[uc] < 0) {
          if (error) *error = "Invalid base64 character";
          return false;
        }
        values[j] = table[uc];
      }
    }
    uint32_t triple = (static_cast<uint32_t>(values[0]) << 18) |
                      (static_cast<uint32_t>(values[1]) << 12) |
                      (static_cast<uint32_t>(values[2]) << 6) |
                      static_cast<uint32_t>(values[3]);
    result.push_back(static_cast<uint8_t>((triple >> 16) & 0xff));
    if (padding < 2) {
      result.push_back(static_cast<uint8_t>((triple >> 8) & 0xff));
    }
    if (padding < 1) {
      result.push_back(static_cast<uint8_t>(triple & 0xff));
    }
  }
  if (out) *out = std::move(result);
  return true;
}

bool ParseBytes(const flutter::EncodableMap& args, std::vector<uint8_t>* out,
                std::string* error) {
  auto bytes_it = args.find(flutter::EncodableValue("bytes"));
  if (bytes_it != args.end()) {
    if (const auto* vec =
            std::get_if<std::vector<uint8_t>>(&bytes_it->second)) {
      if (vec->size() > kMaxAppendBytes) {
        if (error) *error = "Payload too large";
        return false;
      }
      *out = *vec;
      return true;
    }
    if (const auto* list =
            std::get_if<flutter::EncodableList>(&bytes_it->second)) {
      if (list->size() > kMaxAppendBytes) {
        if (error) *error = "Payload too large";
        return false;
      }
      out->clear();
      out->reserve(list->size());
      for (const auto& item : *list) {
        int64_t value = 0;
        if (const auto* i32 = std::get_if<int32_t>(&item)) {
          value = *i32;
        } else if (const auto* i64 = std::get_if<int64_t>(&item)) {
          value = *i64;
        } else if (const auto* num = std::get_if<double>(&item)) {
          value = static_cast<int64_t>(*num);
        } else {
          if (error) *error = "Unsupported byte list element";
          return false;
        }
        out->push_back(static_cast<uint8_t>(value & 0xff));
      }
      return true;
    }
    if (const auto* str = std::get_if<std::string>(&bytes_it->second)) {
      if (!str->empty()) {
        return Base64Decode(*str, out, error);
      }
    }
  }
  const char* string_keys[] = {"base64", "base64Data", "data"};
  for (const char* key : string_keys) {
    auto it = args.find(flutter::EncodableValue(key));
    if (it == args.end()) continue;
    const auto* str = std::get_if<std::string>(&it->second);
    if (str == nullptr || str->empty()) continue;
    return Base64Decode(*str, out, error);
  }
  if (error) *error = "appendBuffer requires bytes or base64";
  return false;
}

const flutter::EncodableValue* FindMapValue(const flutter::EncodableMap& map,
                                            const char* key) {
  auto it = map.find(flutter::EncodableValue(std::string(key)));
  if (it == map.end()) return nullptr;
  return &it->second;
}

std::string MapString(const flutter::EncodableMap& map, const char* key,
                      const std::string& fallback = std::string()) {
  const flutter::EncodableValue* value = FindMapValue(map, key);
  if (value == nullptr) return fallback;
  if (const auto* str = std::get_if<std::string>(value)) return *str;
  return fallback;
}

bool MapBool(const flutter::EncodableMap& map, const char* key, bool fallback) {
  const flutter::EncodableValue* value = FindMapValue(map, key);
  if (value == nullptr) return fallback;
  if (const auto* flag = std::get_if<bool>(value)) return *flag;
  if (const auto* num = std::get_if<int32_t>(value)) return *num != 0;
  if (const auto* num64 = std::get_if<int64_t>(value)) return *num64 != 0;
  return fallback;
}

int64_t MapInt(const flutter::EncodableMap& map, const char* key,
               int64_t fallback) {
  const flutter::EncodableValue* value = FindMapValue(map, key);
  if (value == nullptr) return fallback;
  if (const auto* i32 = std::get_if<int32_t>(value)) return *i32;
  if (const auto* i64 = std::get_if<int64_t>(value)) return *i64;
  if (const auto* d = std::get_if<double>(value)) {
    return std::isfinite(*d) ? static_cast<int64_t>(*d) : fallback;
  }
  return fallback;
}

double MapDouble(const flutter::EncodableMap& map, const char* key,
                 double fallback) {
  const flutter::EncodableValue* value = FindMapValue(map, key);
  if (value == nullptr) return fallback;
  if (const auto* d = std::get_if<double>(value)) return *d;
  if (const auto* i32 = std::get_if<int32_t>(value)) return *i32;
  if (const auto* i64 = std::get_if<int64_t>(value)) return *i64;
  return fallback;
}

struct RuntimeInfo {
  bool has_sdk = false;
  bool mfplat_runtime = false;
  bool mfreadwrite_runtime = false;
  bool mf_started = false;
  bool available = false;
  std::string error;
};

std::string RuntimeNotes(const RuntimeInfo& info) {
  if (info.available) {
    return "Windows Media Foundation MSE skeleton available (temp file "
           "accumulation + IMFSourceReader lifecycle); playback state is "
           "tracked without an audio/video renderer or Flutter surface; "
           "encrypted MSE uses the FFmpeg external-key fallback";
  }
  std::string notes = "Windows native MSE backend unavailable";
  if (!info.has_sdk) {
    notes += " (Media Foundation MSE SDK headers not available at build time)";
  } else if (!info.mf_started) {
    notes += " (MFStartup failed)";
  } else if (!info.mfreadwrite_runtime) {
    notes += " (mfreadwrite.dll!MFCreateSourceReaderFromURL not detected)";
  } else if (!info.error.empty()) {
    notes += " (" + info.error + ")";
  }
  notes += "; FFmpeg MSE fallback applies";
  return notes;
}

flutter::EncodableMap FallbackDetails(const RuntimeInfo& info) {
  flutter::EncodableMap details;
  details[flutter::EncodableValue("fallback")] =
      flutter::EncodableValue("ffmpeg_external_keys");
  details[flutter::EncodableValue("ffmpegExternalKeys")] =
      flutter::EncodableValue(true);
  details[flutter::EncodableValue("externalKeyFallback")] =
      flutter::EncodableValue(true);
  details[flutter::EncodableValue("fallbackAvailable")] =
      flutter::EncodableValue(true);
  details[flutter::EncodableValue("ffmpegFallback")] =
      flutter::EncodableValue(true);
  details[flutter::EncodableValue("nativeMseFallback")] =
      flutter::EncodableValue(true);
  details[flutter::EncodableValue("sdkHeaders")] =
      flutter::EncodableValue(info.has_sdk);
  details[flutter::EncodableValue("mediaFoundationRuntime")] =
      flutter::EncodableValue(info.mfplat_runtime);
  details[flutter::EncodableValue("sourceReaderRuntime")] =
      flutter::EncodableValue(info.mfreadwrite_runtime);
  return details;
}

struct SourceBufferEntry {
  int id = 0;
  std::string mime;
  bool encrypted = false;
  uint64_t bytes_written = 0;
  uint64_t chunks = 0;
  bool removed = false;
  bool updating = false;
};

struct SessionEntry {
  std::string session_id;
  std::string mime;
  std::wstring temp_path;
  std::string ready_state = "open";
  std::string playback_state = "idle";
  std::string error;
  std::string reader_error;
  bool encrypted = false;
  bool ended = false;
  bool closed = false;
  bool playing = false;
  bool want_playing = false;
  int key_count = 0;
  int width = 0;
  int height = 0;
  uint64_t bytes_written = 0;
  uint64_t chunks = 0;
  double duration_ms = 0.0;
  double position_ms = 0.0;
  std::map<int, SourceBufferEntry> source_buffers;
  std::vector<std::pair<double, double>> buffered;
#if RUST_BROWSER_HAS_MF_MSE
  Microsoft::WRL::ComPtr<IMFSourceReader> reader;
  bool reader_created = false;
#endif
};

}  // namespace

struct MsePlugin::Impl {
  using MethodResultPtr =
      std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel;
  bool com_initialized = false;
  bool mf_started = false;
  bool disposed = false;
  bool probed = false;
  RuntimeInfo info;
  std::wstring temp_dir;
  bool temp_dir_ready = false;
  std::map<std::string, std::unique_ptr<SessionEntry>> sessions;
  uint64_t next_session_id = 1;
  uint64_t temp_counter = 1;
#if RUST_BROWSER_HAS_MF_MSE
  HMODULE mfreadwrite_module = nullptr;
  HRESULT(STDAPICALLTYPE* create_source_reader)(LPCWSTR, IMFAttributes*,
                                                IMFSourceReader**) = nullptr;
#endif

  ~Impl() = default;

  void EnsureTempDir(std::string* error) {
    if (temp_dir_ready) return;
    wchar_t buffer[MAX_PATH] = {0};
    DWORD length = GetTempPathW(MAX_PATH, buffer);
    if (length == 0 || length >= MAX_PATH) {
      if (error) *error = "GetTempPathW failed";
      return;
    }
    std::wstring base(buffer, length);
    if (!base.empty() && base.back() != L'\\' && base.back() != L'/') {
      base.push_back(L'\\');
    }
    temp_dir = base + L"rust_browser_mse";
    if (!CreateDirectoryW(temp_dir.c_str(), nullptr)) {
      DWORD last_error = GetLastError();
      if (last_error != ERROR_ALREADY_EXISTS) {
        if (error) {
          *error = "Failed to create MSE temp cache directory (error " +
                   std::to_string(last_error) + ")";
        }
        return;
      }
    }
    temp_dir_ready = true;
  }

  void CleanupTempDirIfEmpty() {
    if (!temp_dir_ready || temp_dir.empty()) return;
    RemoveDirectoryW(temp_dir.c_str());
  }

  RuntimeInfo ProbeRuntime(bool force) {
    if (probed && !force) return info;
    RuntimeInfo result;
    result.has_sdk = RUST_BROWSER_HAS_MF_MSE != 0;
    HMODULE mfplat = LoadLibraryW(L"mfplat.dll");
    if (mfplat != nullptr) {
      result.mfplat_runtime = GetProcAddress(mfplat, "MFStartup") != nullptr;
      FreeLibrary(mfplat);
    }
    HMODULE mfreadwrite = LoadLibraryW(L"mfreadwrite.dll");
    if (mfreadwrite != nullptr) {
      result.mfreadwrite_runtime =
          GetProcAddress(mfreadwrite, "MFCreateSourceReaderFromURL") != nullptr;
      FreeLibrary(mfreadwrite);
    }
#if RUST_BROWSER_HAS_MF_MSE
    if (!result.has_sdk) {
      result.error =
          "Media Foundation MSE SDK headers not available at build time";
    } else if (!result.mfplat_runtime) {
      result.error = "mfplat.dll!MFStartup not detected";
    } else {
      if (!mf_started) {
        HRESULT start_hr = MFStartup(MF_VERSION, MFSTARTUP_LITE);
        mf_started = SUCCEEDED(start_hr);
        if (!mf_started) {
          result.error = "MFStartup failed " + HrToString(start_hr);
        }
      }
      result.mf_started = mf_started;
      if (mf_started) {
        if (mfreadwrite_module == nullptr) {
          mfreadwrite_module = LoadLibraryW(L"mfreadwrite.dll");
          if (mfreadwrite_module != nullptr) {
            create_source_reader = reinterpret_cast<
                HRESULT(STDAPICALLTYPE*)(LPCWSTR, IMFAttributes*,
                                         IMFSourceReader**)>(GetProcAddress(
                mfreadwrite_module, "MFCreateSourceReaderFromURL"));
          }
        }
        result.mfreadwrite_runtime =
            result.mfreadwrite_runtime && create_source_reader != nullptr;
        if (create_source_reader == nullptr) {
          result.error =
              "mfreadwrite.dll!MFCreateSourceReaderFromURL not available";
        } else {
          result.available = true;
        }
      }
    }
#else
    result.error =
        "Media Foundation MSE SDK headers (<mfapi.h>/<mfidl.h>/"
        "<mfreadwrite.h>) not available at build time";
#endif
    info = result;
    probed = true;
    return result;
  }

#if RUST_BROWSER_HAS_MF_MSE
  void EnsureSourceReader(SessionEntry* session) {
    if (session == nullptr) return;
    if (session->reader && session->reader_created) return;
    if (create_source_reader == nullptr) {
      session->reader_error =
          "MFCreateSourceReaderFromURL is not available at runtime";
      return;
    }
    IMFSourceReader* raw = nullptr;
    HRESULT hr =
        create_source_reader(session->temp_path.c_str(), nullptr, &raw);
    if (SUCCEEDED(hr) && raw != nullptr) {
      session->reader.Attach(raw);
      session->reader_created = true;
      session->reader_error.clear();
    } else {
      if (raw != nullptr) raw->Release();
      session->reader.Reset();
      session->reader_created = false;
      session->reader_error =
          "MFCreateSourceReaderFromURL failed " + HrToString(hr);
    }
  }
#endif

  bool AppendTempFile(const std::wstring& path,
                      const std::vector<uint8_t>& data, std::string* error) {
    HANDLE file = CreateFileW(
        path.c_str(), GENERIC_WRITE,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
      if (error) {
        *error = "Failed to open MSE temp file (error " +
                 std::to_string(GetLastError()) + ")";
      }
      return false;
    }
    LARGE_INTEGER zero;
    zero.QuadPart = 0;
    if (!SetFilePointerEx(file, zero, nullptr, FILE_END)) {
      DWORD last_error = GetLastError();
      CloseHandle(file);
      if (error) {
        *error = "Failed to seek MSE temp file (error " +
                 std::to_string(last_error) + ")";
      }
      return false;
    }
    size_t written_total = 0;
    while (written_total < data.size()) {
      DWORD chunk = static_cast<DWORD>(std::min<size_t>(
          data.size() - written_total, 1024 * 1024));
      DWORD written = 0;
      if (!WriteFile(file, data.data() + written_total, chunk, &written,
                     nullptr) ||
          written == 0) {
        DWORD last_error = GetLastError();
        CloseHandle(file);
        if (error) {
          *error = "Failed to write MSE temp file (error " +
                   std::to_string(last_error) + ")";
        }
        return false;
      }
      written_total += written;
    }
    CloseHandle(file);
    return true;
  }

  void DeleteSessionFile(SessionEntry* entry) {
    if (entry == nullptr || entry->temp_path.empty()) return;
#if RUST_BROWSER_HAS_MF_MSE
    entry->reader.Reset();
    entry->reader_created = false;
#endif
    DeleteFileW(entry->temp_path.c_str());
  }

  void CloseEntry(SessionEntry* entry, bool emit_event) {
    if (entry == nullptr) return;
    entry->closed = true;
    entry->ready_state = "closed";
    entry->playing = false;
    entry->want_playing = false;
    entry->playback_state = "closed";
    DeleteSessionFile(entry);
    CleanupTempDirIfEmpty();
    if (emit_event) {
      flutter::EncodableMap extra;
      extra[flutter::EncodableValue("readyState")] =
          flutter::EncodableValue("closed");
      extra[flutter::EncodableValue("closed")] =
          flutter::EncodableValue(true);
      EmitMseEvent("stateChanged", entry->session_id, std::move(extra));
    }
  }

  void UpdateBuffered(SessionEntry* session) {
    session->buffered.clear();
    double duration = session->duration_ms > 0.0
                          ? session->duration_ms / 1000.0
                          : static_cast<double>(session->bytes_written) / 16000.0;
    if (duration <= 0.0) return;
    session->buffered.emplace_back(0.0, duration);
  }

  void EmitMseEvent(const std::string& type, const std::string& session_id,
                    flutter::EncodableMap extra = flutter::EncodableMap()) {
    if (!channel || disposed) return;
    flutter::EncodableMap event;
    event[flutter::EncodableValue("protocolVersion")] =
        flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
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
    channel->InvokeMethod("mseEvents",
                          std::make_unique<flutter::EncodableValue>(event));
  }

  void SendError(
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
      const std::string& code, const std::string& message,
      const flutter::EncodableMap* details = nullptr) {
    if (!result) return;
    if (details != nullptr) {
      result->Error(code, message, flutter::EncodableValue(*details));
    } else {
      result->Error(code, message);
    }
  }

  flutter::EncodableList BufferedList(SessionEntry* session) {
    flutter::EncodableList list;
    for (const auto& range : session->buffered) {
      flutter::EncodableList pair;
      pair.push_back(flutter::EncodableValue(range.first));
      pair.push_back(flutter::EncodableValue(range.second));
      list.push_back(flutter::EncodableValue(pair));
    }
    return list;
  }

  flutter::EncodableMap StateMap(SessionEntry* session,
                                 bool include_protocol) {
    flutter::EncodableMap map;
    if (include_protocol) {
      map[flutter::EncodableValue("protocolVersion")] =
          flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
    }
    map[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    map[flutter::EncodableValue("sessionId")] =
        flutter::EncodableValue(session->session_id);
    map[flutter::EncodableValue("mime")] =
        flutter::EncodableValue(session->mime);
    map[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue(session->ready_state);
    map[flutter::EncodableValue("duration")] =
        flutter::EncodableValue(session->duration_ms / 1000.0);
    map[flutter::EncodableValue("durationMs")] =
        flutter::EncodableValue(session->duration_ms);
    if (session->error.empty()) {
      map[flutter::EncodableValue("error")] = flutter::EncodableValue();
    } else {
      map[flutter::EncodableValue("error")] =
          flutter::EncodableValue(session->error);
    }
    map[flutter::EncodableValue("encrypted")] =
        flutter::EncodableValue(session->encrypted);
    map[flutter::EncodableValue("keyCount")] =
        flutter::EncodableValue(static_cast<int32_t>(session->key_count));
    map[flutter::EncodableValue("decrypted")] =
        flutter::EncodableValue(false);
    map[flutter::EncodableValue("decoding")] =
        flutter::EncodableValue(session->playing &&
                                session->playback_state == "playing");
    map[flutter::EncodableValue("width")] =
        flutter::EncodableValue(static_cast<int32_t>(session->width));
    map[flutter::EncodableValue("height")] =
        flutter::EncodableValue(static_cast<int32_t>(session->height));
    map[flutter::EncodableValue("bytesWritten")] =
        flutter::EncodableValue(static_cast<int64_t>(session->bytes_written));
    map[flutter::EncodableValue("chunks")] =
        flutter::EncodableValue(static_cast<int64_t>(session->chunks));
    map[flutter::EncodableValue("buffered")] =
        flutter::EncodableValue(BufferedList(session));
    flutter::EncodableList source_buffers;
    for (const auto& pair : session->source_buffers) {
      const SourceBufferEntry& sb = pair.second;
      flutter::EncodableMap entry;
      entry[flutter::EncodableValue("id")] =
          flutter::EncodableValue(static_cast<int32_t>(sb.id));
      entry[flutter::EncodableValue("mime")] =
          flutter::EncodableValue(sb.mime);
      entry[flutter::EncodableValue("path")] =
          flutter::EncodableValue("");
      entry[flutter::EncodableValue("bytes")] =
          flutter::EncodableValue(static_cast<int64_t>(sb.bytes_written));
      entry[flutter::EncodableValue("chunks")] =
          flutter::EncodableValue(static_cast<int64_t>(sb.chunks));
      entry[flutter::EncodableValue("removed")] =
          flutter::EncodableValue(sb.removed);
      entry[flutter::EncodableValue("updating")] =
          flutter::EncodableValue(sb.updating);
      entry[flutter::EncodableValue("encrypted")] =
          flutter::EncodableValue(sb.encrypted);
      source_buffers.push_back(flutter::EncodableValue(entry));
    }
    map[flutter::EncodableValue("sourceBuffers")] =
        flutter::EncodableValue(source_buffers);
    map[flutter::EncodableValue("ended")] =
        flutter::EncodableValue(session->ready_state == "ended" ||
                                session->ended);
    map[flutter::EncodableValue("closed")] =
        flutter::EncodableValue(session->closed ||
                                session->ready_state == "closed");
    map[flutter::EncodableValue("state")] =
        flutter::EncodableValue(session->playback_state);
    map[flutter::EncodableValue("playbackState")] =
        flutter::EncodableValue(session->playback_state);
    map[flutter::EncodableValue("playing")] =
        flutter::EncodableValue(session->playing);
    map[flutter::EncodableValue("positionMs")] =
        flutter::EncodableValue(session->position_ms);
    map[flutter::EncodableValue("tempPath")] =
        flutter::EncodableValue("");
#if RUST_BROWSER_HAS_MF_MSE
    map[flutter::EncodableValue("sourceReaderCreated")] =
        flutter::EncodableValue(session->reader_created);
    if (!session->reader_error.empty()) {
      map[flutter::EncodableValue("sourceReaderError")] =
          flutter::EncodableValue(session->reader_error);
    }
#endif
    return map;
  }

  SessionEntry* FindSession(const flutter::EncodableMap& args,
                            std::string* session_id) {
    std::string id = Trim(MapString(args, "sessionId"));
    if (session_id) *session_id = id;
    if (id.empty()) return nullptr;
    auto it = sessions.find(id);
    if (it == sessions.end()) return nullptr;
    return it->second.get();
  }

  void SendUnavailable(
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
      const std::string& operation, const RuntimeInfo& runtime) {
    flutter::EncodableMap details = FallbackDetails(runtime);
    details[flutter::EncodableValue("operation")] =
        flutter::EncodableValue(operation);
    SendError(std::move(result), "UNAVAILABLE",
              "Windows native MSE unavailable for " + operation + ": " +
                  RuntimeNotes(runtime),
              &details);
  }

  flutter::EncodableMap ProbeCapabilitiesMap(bool force) {
    RuntimeInfo runtime = ProbeRuntime(force);
    flutter::EncodableMap map;
    map[flutter::EncodableValue("protocolVersion")] =
        flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
    map[flutter::EncodableValue("platform")] =
        flutter::EncodableValue("windows");
    map[flutter::EncodableValue("backend")] =
        flutter::EncodableValue("windows_media_foundation");
    map[flutter::EncodableValue("available")] =
        flutter::EncodableValue(runtime.available);
    map[flutter::EncodableValue("platformDetected")] =
        flutter::EncodableValue(runtime.has_sdk || runtime.mfplat_runtime ||
                                runtime.mfreadwrite_runtime);
    map[flutter::EncodableValue("supportsSourceBuffer")] =
        flutter::EncodableValue(runtime.available);
    map[flutter::EncodableValue("supportsPlayback")] =
        flutter::EncodableValue(runtime.available);
    map[flutter::EncodableValue("supportsSeek")] =
        flutter::EncodableValue(runtime.available);
    map[flutter::EncodableValue("supportsPositionEvents")] =
        flutter::EncodableValue(runtime.available);
    map[flutter::EncodableValue("supportsEncrypted")] =
        flutter::EncodableValue(false);
    map[flutter::EncodableValue("encryptedFallback")] =
        flutter::EncodableValue(true);
    map[flutter::EncodableValue("externalKeyFallback")] =
        flutter::EncodableValue(true);
    map[flutter::EncodableValue("fallbackAvailable")] =
        flutter::EncodableValue(true);
    map[flutter::EncodableValue("supportsMediaDrm")] =
        flutter::EncodableValue(false);
    map[flutter::EncodableValue("supportsVideoSurface")] =
        flutter::EncodableValue(false);
    map[flutter::EncodableValue("media3Available")] =
        flutter::EncodableValue(false);
    map[flutter::EncodableValue("exoPlayerAvailable")] =
        flutter::EncodableValue(false);
    map[flutter::EncodableValue("maxAppendBytes")] =
        flutter::EncodableValue(static_cast<int64_t>(kMaxAppendBytes));
    map[flutter::EncodableValue("maxSessionBytes")] =
        flutter::EncodableValue(static_cast<int64_t>(kMaxSessionBytes));
    map[flutter::EncodableValue("maxSourceBuffers")] =
        flutter::EncodableValue(static_cast<int32_t>(kMaxSourceBuffers));
    flutter::EncodableList mime_types;
    if (runtime.available) {
      const char* mimes[] = {
          "video/mp4; codecs=\"avc1.42E01E\"",
          "video/mp4; codecs=\"avc1.42E01E, mp4a.40.2\"",
          "audio/mp4; codecs=\"mp4a.40.2\"",
          "video/webm; codecs=\"vp9\"",
          "video/webm; codecs=\"vp9, opus\"",
          "audio/webm; codecs=\"opus\"",
      };
      for (const char* mime : mimes) {
        mime_types.push_back(flutter::EncodableValue(mime));
      }
    }
    map[flutter::EncodableValue("supportedMimeTypes")] =
        flutter::EncodableValue(mime_types);
    flutter::EncodableMap codecs;
    codecs[flutter::EncodableValue("video.h264")] =
        flutter::EncodableValue(runtime.available);
    codecs[flutter::EncodableValue("audio.aac")] =
        flutter::EncodableValue(runtime.available);
    codecs[flutter::EncodableValue("video.vp9")] =
        flutter::EncodableValue(runtime.available);
    codecs[flutter::EncodableValue("audio.opus")] =
        flutter::EncodableValue(runtime.available);
    map[flutter::EncodableValue("codecs")] =
        flutter::EncodableValue(codecs);
    map[flutter::EncodableValue("sdkHeaders")] =
        flutter::EncodableValue(runtime.has_sdk);
    map[flutter::EncodableValue("mediaFoundationRuntime")] =
        flutter::EncodableValue(runtime.mfplat_runtime);
    map[flutter::EncodableValue("sourceReaderRuntime")] =
        flutter::EncodableValue(runtime.mfreadwrite_runtime);
    map[flutter::EncodableValue("mfStartup")] =
        flutter::EncodableValue(runtime.mf_started);
    map[flutter::EncodableValue("tempFileAccumulation")] =
        flutter::EncodableValue(runtime.available);
    map[flutter::EncodableValue("sourceReaderLifecycle")] =
        flutter::EncodableValue(runtime.available);
    map[flutter::EncodableValue("playbackSurfaceAttached")] =
        flutter::EncodableValue(false);
    map[flutter::EncodableValue("notes")] =
        flutter::EncodableValue(RuntimeNotes(runtime));
    if (!runtime.available && !runtime.error.empty()) {
      map[flutter::EncodableValue("reason")] =
          flutter::EncodableValue(runtime.error);
    }
    return map;
  }

  void HandleCreateSession(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string mime = Trim(MapString(args, "mime"));
    if (mime.empty()) mime = "video/mp4";
    std::string mime_error;
    if (!ValidateMime(mime, &mime_error)) {
      SendError(std::move(result), "INVALID_MIME", mime_error);
      return;
    }
    std::string session_id = Trim(MapString(args, "sessionId"));
    if (!session_id.empty() && !ValidSessionId(session_id)) {
      SendError(std::move(result), "INVALID_ARGS",
                "Invalid sessionId (expected 1..64 chars of [A-Za-z0-9_-])");
      return;
    }
    if (session_id.empty()) {
      session_id = "mse-win-" + std::to_string(next_session_id++);
    }
    if (sessions.size() >= kMaxSessions &&
        sessions.find(session_id) == sessions.end()) {
      SendError(std::move(result), "SESSION_LIMIT",
                "At most " + std::to_string(kMaxSessions) +
                    " concurrent MSE sessions are supported");
      return;
    }
    auto existing = sessions.find(session_id);
    if (existing != sessions.end()) {
      CloseEntry(existing->second.get(), false);
      sessions.erase(existing);
    }
    std::string temp_error;
    EnsureTempDir(&temp_error);
    if (!temp_dir_ready) {
      SendError(std::move(result), "IO_ERROR",
                temp_error.empty() ? "Failed to create MSE temp cache directory"
                                   : temp_error);
      return;
    }
    std::string container = ContainerOf(mime);
    bool webm = container == "video/webm" || container == "audio/webm";
    std::wstring file_name =
        L"session-" + Utf8ToWide(session_id) + L"-" +
        std::to_wstring(GetTickCount64()) + L"-" +
        std::to_wstring(temp_counter++) + (webm ? L".webm" : L".mp4");
    std::wstring path = temp_dir + L"\\" + file_name;
    HANDLE file = CreateFileW(
        path.c_str(), GENERIC_WRITE,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
      SendError(std::move(result), "IO_ERROR",
                "Failed to create session temp file (error " +
                    std::to_string(GetLastError()) + ")");
      return;
    }
    CloseHandle(file);
    auto entry = std::make_unique<SessionEntry>();
    entry->session_id = session_id;
    entry->mime = mime;
    entry->temp_path = path;
    entry->ready_state = "open";
    entry->playback_state = "idle";
    SessionEntry* entry_ptr = entry.get();
    sessions[session_id] = std::move(entry);
    flutter::EncodableMap event_extra;
    event_extra[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue("open");
    event_extra[flutter::EncodableValue("mime")] =
        flutter::EncodableValue(mime);
    EmitMseEvent("sourceopen", session_id, std::move(event_extra));
    flutter::EncodableMap response;
    response[flutter::EncodableValue("protocolVersion")] =
        flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
    response[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    response[flutter::EncodableValue("sessionId")] =
        flutter::EncodableValue(entry_ptr->session_id);
    response[flutter::EncodableValue("mime")] =
        flutter::EncodableValue(entry_ptr->mime);
    response[flutter::EncodableValue("state")] =
        flutter::EncodableValue("open");
    response[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue("open");
    response[flutter::EncodableValue("backend")] =
        flutter::EncodableValue("windows_media_foundation");
    result->Success(flutter::EncodableValue(response));
  }

  void HandleCreateSourceBuffer(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* session = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (session == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No MSE session '" + session_id + "'");
      return;
    }
    if (session->closed) {
      SendError(std::move(result), "SESSION_CLOSED", "MSE session is closed");
      return;
    }
    std::string mime = Trim(MapString(args, "mime"));
    std::string mime_error;
    if (!ValidateMime(mime, &mime_error)) {
      SendError(std::move(result), "INVALID_MIME", mime_error);
      return;
    }
    if (session->source_buffers.size() >= kMaxSourceBuffers) {
      SendError(std::move(result), "SOURCE_BUFFER_LIMIT",
                "At most " + std::to_string(kMaxSourceBuffers) +
                    " SourceBuffers per session are supported");
      return;
    }
    int64_t requested = MapInt(args, "sourceBufferId",
                               MapInt(args, "sbId", 0));
    int sb_id = static_cast<int>(requested);
    if (sb_id <= 0) {
      sb_id = 1;
      for (const auto& pair : session->source_buffers) {
        if (pair.first >= sb_id) sb_id = pair.first + 1;
      }
    }
    if (sb_id <= 0 || sb_id > 1024) {
      SendError(std::move(result), "INVALID_ARGS", "Invalid sourceBufferId");
      return;
    }
    if (session->source_buffers.find(sb_id) != session->source_buffers.end()) {
      SendError(std::move(result), "INVALID_ARGS",
                "SourceBuffer " + std::to_string(sb_id) + " already exists");
      return;
    }
    bool encrypted = MapBool(args, "encrypted", false);
    SourceBufferEntry sb;
    sb.id = sb_id;
    sb.mime = mime;
    sb.encrypted = encrypted;
    session->source_buffers[sb_id] = sb;
    if (encrypted) session->encrypted = true;
    flutter::EncodableMap response;
    response[flutter::EncodableValue("protocolVersion")] =
        flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
    response[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    response[flutter::EncodableValue("sessionId")] =
        flutter::EncodableValue(session_id);
    response[flutter::EncodableValue("sourceBufferId")] =
        flutter::EncodableValue(static_cast<int32_t>(sb_id));
    response[flutter::EncodableValue("sbId")] =
        flutter::EncodableValue(static_cast<int32_t>(sb_id));
    response[flutter::EncodableValue("mime")] =
        flutter::EncodableValue(mime);
    response[flutter::EncodableValue("encrypted")] =
        flutter::EncodableValue(encrypted);
    result->Success(flutter::EncodableValue(response));
  }

  void HandleAppendBuffer(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* session = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (session == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No MSE session '" + session_id + "'");
      return;
    }
    if (session->closed) {
      SendError(std::move(result), "SESSION_CLOSED", "MSE session is closed");
      return;
    }
    int64_t sb_id64 = MapInt(args, "sourceBufferId", MapInt(args, "sbId", 0));
    if (sb_id64 <= 0) {
      SendError(std::move(result), "INVALID_ARGS",
                "Missing or invalid sourceBufferId");
      return;
    }
    int sb_id = static_cast<int>(sb_id64);
    auto sb_it = session->source_buffers.find(sb_id);
    if (sb_it == session->source_buffers.end()) {
      SendError(std::move(result), "NO_SOURCE_BUFFER",
                "No SourceBuffer " + std::to_string(sb_id) +
                    " in session '" + session_id + "'");
      return;
    }
    SourceBufferEntry& sb = sb_it->second;
    std::vector<uint8_t> data;
    std::string parse_error;
    if (!ParseBytes(args, &data, &parse_error)) {
      std::string code = parse_error == "Payload too large"
                             ? "PAYLOAD_TOO_LARGE"
                             : (parse_error.find("requires") != std::string::npos
                                    ? "INVALID_ARGS"
                                    : "INVALID_DATA");
      SendError(std::move(result), code, parse_error);
      return;
    }
    if (data.empty()) {
      SendError(std::move(result), "INVALID_DATA",
                "appendBuffer payload is empty");
      return;
    }
    if (data.size() > kMaxAppendBytes) {
      SendError(std::move(result), "PAYLOAD_TOO_LARGE",
                "appendBuffer payload " + std::to_string(data.size()) +
                    " bytes exceeds cap " + std::to_string(kMaxAppendBytes));
      return;
    }
    if (session->bytes_written + data.size() > kMaxSessionBytes) {
      SendError(std::move(result), "SESSION_BYTES_EXCEEDED",
                "Session bytes exceed cap " +
                    std::to_string(kMaxSessionBytes));
      return;
    }
    std::string mime_override = Trim(MapString(args, "mime"));
    if (!mime_override.empty()) {
      std::string override_error;
      if (!ValidateMime(mime_override, &override_error)) {
        SendError(std::move(result), "INVALID_MIME", override_error);
        return;
      }
      if (ContainerOf(mime_override) != ContainerOf(sb.mime)) {
        SendError(std::move(result), "INVALID_MIME",
                  "appendBuffer mime '" + mime_override +
                      "' does not match SourceBuffer '" + sb.mime + "'");
        return;
      }
    }
    sb.updating = true;
    std::string io_error;
    if (!AppendTempFile(session->temp_path, data, &io_error)) {
      sb.updating = false;
      SendError(std::move(result), "IO_ERROR", io_error);
      return;
    }
    sb.updating = false;
    sb.bytes_written += data.size();
    sb.chunks += 1;
    session->bytes_written += data.size();
    session->chunks += 1;
    if (session->ready_state == "closed") session->ready_state = "open";
    if (session->ready_state == "ended") {
      session->ready_state = "open";
      session->ended = false;
    }
    session->error.clear();
    UpdateBuffered(session);
#if RUST_BROWSER_HAS_MF_MSE
    EnsureSourceReader(session);
#endif
    flutter::EncodableMap event_extra;
    event_extra[flutter::EncodableValue("sourceBufferId")] =
        flutter::EncodableValue(static_cast<int32_t>(sb_id));
    event_extra[flutter::EncodableValue("bytesWritten")] =
        flutter::EncodableValue(static_cast<int64_t>(sb.bytes_written));
    event_extra[flutter::EncodableValue("sessionBytesWritten")] =
        flutter::EncodableValue(static_cast<int64_t>(session->bytes_written));
    event_extra[flutter::EncodableValue("chunks")] =
        flutter::EncodableValue(static_cast<int64_t>(session->chunks));
    event_extra[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue(session->ready_state);
    event_extra[flutter::EncodableValue("durationMs")] =
        flutter::EncodableValue(session->duration_ms);
    EmitMseEvent("updateend", session_id, std::move(event_extra));
    flutter::EncodableMap response = StateMap(session, true);
    response[flutter::EncodableValue("sourceBufferId")] =
        flutter::EncodableValue(static_cast<int32_t>(sb_id));
    response[flutter::EncodableValue("bytesWritten")] =
        flutter::EncodableValue(static_cast<int64_t>(sb.bytes_written));
    response[flutter::EncodableValue("chunks")] =
        flutter::EncodableValue(static_cast<int64_t>(session->chunks));
    response[flutter::EncodableValue("state")] =
        flutter::EncodableValue(StateMap(session, false));
    result->Success(flutter::EncodableValue(response));
  }

  void HandleAddKey(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* session = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (session == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No MSE session '" + session_id + "'");
      return;
    }
    if (session->closed) {
      SendError(std::move(result), "SESSION_CLOSED", "MSE session is closed");
      return;
    }
    std::string kid_hex;
    std::string key_hex;
    std::string error;
    std::string kid_raw = MapString(args, "keyIdHex");
    if (kid_raw.empty()) kid_raw = MapString(args, "kidHex");
    if (!NormalizeHex(kid_raw, {16}, &kid_hex, &error, "keyIdHex") ||
        !NormalizeHex(MapString(args, "keyHex"), {16}, &key_hex, &error,
                      "keyHex")) {
      SendError(std::move(result), "INVALID_ARGS", error);
      return;
    }
    std::string iv_raw = Trim(MapString(args, "ivHex"));
    if (!iv_raw.empty()) {
      std::string iv_hex;
      if (!NormalizeHex(iv_raw, {8, 16}, &iv_hex, &error, "ivHex")) {
        SendError(std::move(result), "INVALID_ARGS", error);
        return;
      }
    }
    RuntimeInfo runtime = ProbeRuntime(false);
    flutter::EncodableMap details = FallbackDetails(runtime);
    details[flutter::EncodableValue("injected")] =
        flutter::EncodableValue(false);
    details[flutter::EncodableValue("keyIdHex")] =
        flutter::EncodableValue(kid_hex);
    details[flutter::EncodableValue("reason")] =
        flutter::EncodableValue(
            "Windows native MSE skeleton does not implement encrypted "
            "content key injection; use FFmpeg external keys");
    session->encrypted = true;
    SendError(std::move(result), "KEY_INJECTION_UNSUPPORTED",
              "Windows native MSE cannot inject content keys; use FFmpeg "
              "external-key MSE fallback",
              &details);
  }

  void HandleRemoveRange(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* session = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (session == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No MSE session '" + session_id + "'");
      return;
    }
    if (session->closed) {
      SendError(std::move(result), "SESSION_CLOSED", "MSE session is closed");
      return;
    }
    double start_sec = MapDouble(args, "startSec",
                                 MapDouble(args, "start",
                                           std::nan("")));
    double end_sec = MapDouble(args, "endSec",
                               MapDouble(args, "end", std::nan("")));
    if (!std::isfinite(start_sec) || !std::isfinite(end_sec) ||
        start_sec < 0.0 || end_sec <= start_sec) {
      SendError(std::move(result), "INVALID_ARGS",
                "removeRange requires finite 0 <= startSec < endSec");
      return;
    }
    int64_t sb_id = MapInt(args, "sourceBufferId", MapInt(args, "sbId", 0));
    if (sb_id > 0 &&
        session->source_buffers.find(static_cast<int>(sb_id)) ==
            session->source_buffers.end()) {
      SendError(std::move(result), "NO_SOURCE_BUFFER",
                "No SourceBuffer " + std::to_string(sb_id) +
                    " in session '" + session_id + "'");
      return;
    }
    std::vector<std::pair<double, double>> remaining;
    for (const auto& range : session->buffered) {
      if (end_sec <= range.first || start_sec >= range.second) {
        remaining.push_back(range);
      } else {
        if (start_sec > range.first) {
          remaining.emplace_back(range.first, start_sec);
        }
        if (end_sec < range.second) {
          remaining.emplace_back(end_sec, range.second);
        }
      }
    }
    session->buffered = remaining;
    for (auto& pair : session->source_buffers) {
      if (sb_id <= 0 || pair.first == static_cast<int>(sb_id)) {
        pair.second.removed = true;
      }
    }
    flutter::EncodableMap extra;
    extra[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue(session->ready_state);
    extra[flutter::EncodableValue("state")] =
        flutter::EncodableValue(StateMap(session, false));
    EmitMseEvent("stateChanged", session_id, std::move(extra));
    result->Success(flutter::EncodableValue(StateMap(session, true)));
  }

  void HandleSetDuration(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* session = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (session == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No MSE session '" + session_id + "'");
      return;
    }
    if (session->closed) {
      SendError(std::move(result), "SESSION_CLOSED", "MSE session is closed");
      return;
    }
    double seconds = std::nan("");
    if (FindMapValue(args, "duration") != nullptr) {
      seconds = MapDouble(args, "duration", seconds);
    } else if (FindMapValue(args, "durationSeconds") != nullptr) {
      seconds = MapDouble(args, "durationSeconds", seconds);
    } else if (FindMapValue(args, "durationMs") != nullptr) {
      seconds = MapDouble(args, "durationMs", seconds) / 1000.0;
    }
    if (!std::isfinite(seconds) || seconds < 0.0 ||
        seconds > kMaxDurationSeconds) {
      SendError(std::move(result), "INVALID_ARGS",
                "duration must be finite and in [0, 86400] seconds");
      return;
    }
    session->duration_ms = seconds * 1000.0;
    UpdateBuffered(session);
    flutter::EncodableMap extra;
    extra[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue(session->ready_state);
    extra[flutter::EncodableValue("durationMs")] =
        flutter::EncodableValue(session->duration_ms);
    extra[flutter::EncodableValue("state")] =
        flutter::EncodableValue(StateMap(session, false));
    EmitMseEvent("stateChanged", session_id, std::move(extra));
    result->Success(flutter::EncodableValue(StateMap(session, true)));
  }

  void HandleEndOfStream(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* session = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (session == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No MSE session '" + session_id + "'");
      return;
    }
    if (session->closed) {
      SendError(std::move(result), "SESSION_CLOSED", "MSE session is closed");
      return;
    }
    std::string error_text = Trim(MapString(args, "error"));
    if (!error_text.empty()) {
      session->error = error_text;
      session->ready_state = "error";
      session->playback_state = "error";
      session->playing = false;
      session->want_playing = false;
      flutter::EncodableMap extra;
      extra[flutter::EncodableValue("code")] =
          flutter::EncodableValue("END_OF_STREAM_ERROR");
      extra[flutter::EncodableValue("message")] =
          flutter::EncodableValue(error_text);
      extra[flutter::EncodableValue("readyState")] =
          flutter::EncodableValue("error");
      EmitMseEvent("error", session_id, std::move(extra));
    } else {
      session->ended = true;
      if (session->ready_state != "closed") session->ready_state = "ended";
      flutter::EncodableMap extra;
      extra[flutter::EncodableValue("readyState")] =
          flutter::EncodableValue(session->ready_state);
      extra[flutter::EncodableValue("durationMs")] =
          flutter::EncodableValue(session->duration_ms);
      extra[flutter::EncodableValue("state")] =
          flutter::EncodableValue(StateMap(session, false));
      EmitMseEvent("stateChanged", session_id, std::move(extra));
    }
    result->Success(flutter::EncodableValue(StateMap(session, true)));
  }

  void HandlePlay(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* session = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (session == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No MSE session '" + session_id + "'");
      return;
    }
    if (session->closed) {
      SendError(std::move(result), "SESSION_CLOSED", "MSE session is closed");
      return;
    }
    session->want_playing = true;
    session->playing = true;
    session->playback_state = "playing";
    session->ended = false;
    if (session->ready_state == "ended") session->ready_state = "open";
    flutter::EncodableMap extra;
    extra[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue(session->ready_state);
    extra[flutter::EncodableValue("playing")] =
        flutter::EncodableValue(true);
    extra[flutter::EncodableValue("positionMs")] =
        flutter::EncodableValue(session->position_ms);
    extra[flutter::EncodableValue("durationMs")] =
        flutter::EncodableValue(session->duration_ms);
    extra[flutter::EncodableValue("state")] =
        flutter::EncodableValue(StateMap(session, false));
    EmitMseEvent("stateChanged", session_id, std::move(extra));
    flutter::EncodableMap response;
    response[flutter::EncodableValue("protocolVersion")] =
        flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
    response[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    response[flutter::EncodableValue("sessionId")] =
        flutter::EncodableValue(session_id);
    response[flutter::EncodableValue("playing")] =
        flutter::EncodableValue(true);
    response[flutter::EncodableValue("playbackState")] =
        flutter::EncodableValue("playing");
    response[flutter::EncodableValue("state")] =
        flutter::EncodableValue("playing");
    response[flutter::EncodableValue("positionMs")] =
        flutter::EncodableValue(session->position_ms);
    response[flutter::EncodableValue("durationMs")] =
        flutter::EncodableValue(session->duration_ms);
    response[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue(session->ready_state);
    result->Success(flutter::EncodableValue(response));
  }

  void HandlePause(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* session = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (session == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No MSE session '" + session_id + "'");
      return;
    }
    if (session->closed) {
      SendError(std::move(result), "SESSION_CLOSED", "MSE session is closed");
      return;
    }
    session->want_playing = false;
    session->playing = false;
    if (session->playback_state != "error") {
      session->playback_state = "paused";
    }
    flutter::EncodableMap extra;
    extra[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue(session->ready_state);
    extra[flutter::EncodableValue("playing")] =
        flutter::EncodableValue(false);
    extra[flutter::EncodableValue("positionMs")] =
        flutter::EncodableValue(session->position_ms);
    extra[flutter::EncodableValue("state")] =
        flutter::EncodableValue(StateMap(session, false));
    EmitMseEvent("stateChanged", session_id, std::move(extra));
    flutter::EncodableMap response;
    response[flutter::EncodableValue("protocolVersion")] =
        flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
    response[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    response[flutter::EncodableValue("sessionId")] =
        flutter::EncodableValue(session_id);
    response[flutter::EncodableValue("playing")] =
        flutter::EncodableValue(false);
    response[flutter::EncodableValue("playbackState")] =
        flutter::EncodableValue(session->playback_state);
    response[flutter::EncodableValue("state")] =
        flutter::EncodableValue(session->playback_state);
    response[flutter::EncodableValue("positionMs")] =
        flutter::EncodableValue(session->position_ms);
    response[flutter::EncodableValue("durationMs")] =
        flutter::EncodableValue(session->duration_ms);
    response[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue(session->ready_state);
    result->Success(flutter::EncodableValue(response));
  }

  void HandleSeek(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* session = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (session == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No MSE session '" + session_id + "'");
      return;
    }
    if (session->closed) {
      SendError(std::move(result), "SESSION_CLOSED", "MSE session is closed");
      return;
    }
    double ms = std::nan("");
    if (FindMapValue(args, "positionMs") != nullptr) {
      ms = MapDouble(args, "positionMs", ms);
    } else if (FindMapValue(args, "seekMs") != nullptr) {
      ms = MapDouble(args, "seekMs", ms);
    } else if (FindMapValue(args, "positionSeconds") != nullptr) {
      ms = MapDouble(args, "positionSeconds", ms) * 1000.0;
    }
    if (!std::isfinite(ms) || ms < 0.0) {
      SendError(std::move(result), "INVALID_ARGS",
                "seek requires a finite non-negative positionMs");
      return;
    }
    if (session->duration_ms > 0.0 && ms > session->duration_ms) {
      ms = session->duration_ms;
    }
    session->position_ms = ms;
    flutter::EncodableMap extra;
    extra[flutter::EncodableValue("positionMs")] =
        flutter::EncodableValue(session->position_ms);
    extra[flutter::EncodableValue("durationMs")] =
        flutter::EncodableValue(session->duration_ms);
    extra[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue(session->ready_state);
    EmitMseEvent("position", session_id, std::move(extra));
    flutter::EncodableMap response;
    response[flutter::EncodableValue("protocolVersion")] =
        flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
    response[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    response[flutter::EncodableValue("sessionId")] =
        flutter::EncodableValue(session_id);
    response[flutter::EncodableValue("positionMs")] =
        flutter::EncodableValue(session->position_ms);
    response[flutter::EncodableValue("durationMs")] =
        flutter::EncodableValue(session->duration_ms);
    response[flutter::EncodableValue("playing")] =
        flutter::EncodableValue(session->playing);
    response[flutter::EncodableValue("playbackState")] =
        flutter::EncodableValue(session->playback_state);
    response[flutter::EncodableValue("state")] =
        flutter::EncodableValue(session->playback_state);
    result->Success(flutter::EncodableValue(response));
  }

  void HandleGetPosition(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* session = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (session == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No MSE session '" + session_id + "'");
      return;
    }
    flutter::EncodableMap extra;
    extra[flutter::EncodableValue("positionMs")] =
        flutter::EncodableValue(session->position_ms);
    extra[flutter::EncodableValue("durationMs")] =
        flutter::EncodableValue(session->duration_ms);
    extra[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue(session->ready_state);
    extra[flutter::EncodableValue("state")] =
        flutter::EncodableValue(session->playback_state);
    EmitMseEvent("position", session_id, std::move(extra));
    flutter::EncodableMap response;
    response[flutter::EncodableValue("protocolVersion")] =
        flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
    response[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    response[flutter::EncodableValue("sessionId")] =
        flutter::EncodableValue(session_id);
    response[flutter::EncodableValue("positionMs")] =
        flutter::EncodableValue(session->position_ms);
    response[flutter::EncodableValue("durationMs")] =
        flutter::EncodableValue(session->duration_ms);
    response[flutter::EncodableValue("playing")] =
        flutter::EncodableValue(session->playing);
    response[flutter::EncodableValue("state")] =
        flutter::EncodableValue(session->playback_state);
    response[flutter::EncodableValue("playbackState")] =
        flutter::EncodableValue(session->playback_state);
    response[flutter::EncodableValue("readyState")] =
        flutter::EncodableValue(session->ready_state);
    result->Success(flutter::EncodableValue(response));
  }

  void HandleGetState(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id;
    SessionEntry* session = FindSession(args, &session_id);
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (session == nullptr) {
      SendError(std::move(result), "NO_SESSION",
                "No MSE session '" + session_id + "'");
      return;
    }
    result->Success(flutter::EncodableValue(StateMap(session, true)));
  }

  void HandleCloseSession(
      const flutter::EncodableMap& args,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    std::string session_id = Trim(MapString(args, "sessionId"));
    if (session_id.empty()) {
      SendError(std::move(result), "INVALID_ARGS", "Missing sessionId");
      return;
    }
    if (!ValidSessionId(session_id)) {
      SendError(std::move(result), "INVALID_ARGS",
                "Invalid sessionId (expected 1..64 chars of [A-Za-z0-9_-])");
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
    response[flutter::EncodableValue("protocolVersion")] =
        flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
    response[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
    response[flutter::EncodableValue("sessionId")] =
        flutter::EncodableValue(session_id);
    response[flutter::EncodableValue("closed")] =
        flutter::EncodableValue(closed);
    result->Success(flutter::EncodableValue(response));
  }

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    if (disposed) {
      SendError(std::move(result), "DISPOSED", "MSE plugin is disposed");
      return;
    }
    const flutter::EncodableMap empty_args;
    const flutter::EncodableMap* args = &empty_args;
    if (call.arguments() != nullptr) {
      if (const auto* map =
              std::get_if<flutter::EncodableMap>(call.arguments())) {
        args = map;
      }
    }
    const std::string method = call.method_name();
    int64_t protocol = MapInt(*args, "protocolVersion", kProtocolVersion);
    if (protocol != kProtocolVersion) {
      SendError(std::move(result), "UNSUPPORTED",
                "Unsupported protocolVersion " + std::to_string(protocol));
      return;
    }
    if (method == "probeCapabilities") {
      bool force = MapBool(*args, "forceRefresh", false);
      result->Success(flutter::EncodableValue(ProbeCapabilitiesMap(force)));
      return;
    }
    if (method == "release") {
      size_t released = sessions.size();
      for (auto& pair : sessions) {
        CloseEntry(pair.second.get(), false);
      }
      sessions.clear();
      CleanupTempDirIfEmpty();
      flutter::EncodableMap response;
      response[flutter::EncodableValue("protocolVersion")] =
          flutter::EncodableValue(static_cast<int32_t>(kProtocolVersion));
      response[flutter::EncodableValue("ok")] = flutter::EncodableValue(true);
      response[flutter::EncodableValue("released")] =
          flutter::EncodableValue(static_cast<int32_t>(released));
      result->Success(flutter::EncodableValue(response));
      return;
    }
    RuntimeInfo runtime = ProbeRuntime(false);
    if (!runtime.available) {
      SendUnavailable(std::move(result), method, runtime);
      return;
    }
    if (method == "createSession") {
      HandleCreateSession(*args, std::move(result));
      return;
    }
    if (method == "createSourceBuffer") {
      HandleCreateSourceBuffer(*args, std::move(result));
      return;
    }
    if (method == "appendBuffer") {
      HandleAppendBuffer(*args, std::move(result));
      return;
    }
    if (method == "addKey") {
      HandleAddKey(*args, std::move(result));
      return;
    }
    if (method == "removeRange") {
      HandleRemoveRange(*args, std::move(result));
      return;
    }
    if (method == "setDuration") {
      HandleSetDuration(*args, std::move(result));
      return;
    }
    if (method == "endOfStream") {
      HandleEndOfStream(*args, std::move(result));
      return;
    }
    if (method == "play") {
      HandlePlay(*args, std::move(result));
      return;
    }
    if (method == "pause") {
      HandlePause(*args, std::move(result));
      return;
    }
    if (method == "seek") {
      HandleSeek(*args, std::move(result));
      return;
    }
    if (method == "getPosition") {
      HandleGetPosition(*args, std::move(result));
      return;
    }
    if (method == "getState") {
      HandleGetState(*args, std::move(result));
      return;
    }
    if (method == "closeSession") {
      HandleCloseSession(*args, std::move(result));
      return;
    }
    result->NotImplemented();
  }
};

MsePlugin::MsePlugin() = default;

MsePlugin::~MsePlugin() { Dispose(); }

bool MsePlugin::Initialize(flutter::FlutterEngine* engine) {
  if (engine == nullptr) return false;
  impl_ = std::make_unique<Impl>();
#if RUST_BROWSER_HAS_MF_MSE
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

void MsePlugin::Dispose() {
  if (!impl_) return;
  impl_->disposed = true;
  for (auto& pair : impl_->sessions) {
    impl_->CloseEntry(pair.second.get(), false);
  }
  impl_->sessions.clear();
  if (impl_->channel) {
    impl_->channel->SetMethodCallHandler(nullptr);
    impl_->channel.reset();
  }
#if RUST_BROWSER_HAS_MF_MSE
  if (impl_->create_source_reader != nullptr) {
    impl_->create_source_reader = nullptr;
  }
  if (impl_->mfreadwrite_module != nullptr) {
    FreeLibrary(impl_->mfreadwrite_module);
    impl_->mfreadwrite_module = nullptr;
  }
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
