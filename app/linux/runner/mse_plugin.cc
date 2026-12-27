#include "mse_plugin.h"

#include <dlfcn.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include <glib-object.h>

#include <algorithm>
#include <cerrno>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

namespace {

constexpr char kChannelName[] = "rust_browser/mse";
constexpr int kProtocolVersion = 1;
constexpr size_t kMaxAppendBytes = 8 * 1024 * 1024;
constexpr uint64_t kMaxSessionBytes = 64 * 1024 * 1024;
constexpr size_t kMaxSourceBuffers = 8;
constexpr size_t kMaxSessions = 8;
constexpr double kMaxDurationSeconds = 86400.0;
constexpr size_t kMaxVideoFrameBytes = 16 * 1024 * 1024;
constexpr int kMaxVideoFrameDimension = 8192;
constexpr guint kBusTimerIntervalMs = 50;
constexpr gint64 kPositionEventIntervalUs = 250000;
constexpr const char* kBackendName = "linux_gstreamer";
constexpr char kTempDirName[] = "rust_browser_mse";

// GstMessageType bit values (stable GStreamer 1.x ABI). Polled individually so
// we never need to inspect the opaque GstMessage struct layout.
constexpr uint32_t kGstMessageEos = 1u << 0;
constexpr uint32_t kGstMessageError = 1u << 1;
constexpr uint32_t kGstMessageStateChanged = 1u << 6;
constexpr uint32_t kGstMessageDurationChanged = 1u << 18;
constexpr uint32_t kGstMessageStreamStart = 1u << 28;
constexpr int kGstFormatTime = 3;

// GStreamer opaque ABI declarations (no GStreamer development headers needed).
// Only core libgstreamer-1.0.so.0 symbols are required for the playbin
// playback attempt; libgstapp/libgstpbutils are optional probes.
typedef void (*GstInitFn)(int*, char***);
typedef const gchar* (*GstVersionStringFn)();
typedef void* (*GstParseLaunchFn)(const gchar*, GError**);
typedef int (*GstElementSetStateFn)(void*, int);
typedef int (*GstElementGetStateFn)(void*, int*, int*, uint64_t);
typedef int (*GstElementQueryPositionFn)(void*, int, int64_t*);
typedef int (*GstElementQueryDurationFn)(void*, int, int64_t*);
typedef int (*GstElementSeekSimpleFn)(void*, int, int, int64_t);
typedef void (*GstObjectUnrefFn)(void*);
typedef gchar* (*GstFilenameToUriFn)(const gchar*, GError**);
typedef void* (*GstElementGetBusFn)(void*);
typedef void* (*GstBusTimedPopFilteredFn)(void*, uint64_t, uint32_t);
typedef void* (*GstBusPopFilteredFn)(void*, uint32_t);
typedef void (*GstBusSetFlushingFn)(void*, int);
typedef void (*GstMessageUnrefFn)(void*);
typedef void (*GstMessageParseErrorFn)(void*, GError**, gchar**);
typedef void (*GstMessageParseStateChangedFn)(void*, int*, int*, int*);
typedef void (*GstMessageParseDurationFn)(void*, int*, int64_t*);
typedef void* (*GstElementFactoryMakeFn)(const gchar*, const gchar*);
typedef void* (*GstSampleGetBufferFn)(void*);
typedef void* (*GstSampleGetCapsFn)(void*);
typedef void (*GstSampleUnrefFn)(void*);
typedef void* (*GstCapsGetStructureFn)(void*, uint32_t);
typedef int (*GstStructureGetIntFn)(const void*, const gchar*, int*);
typedef const gchar* (*GstStructureGetStringFn)(const void*, const gchar*);
typedef int (*GstBufferMapFn)(void*, void*, int);
typedef void (*GstBufferUnmapFn)(void*, void*);
typedef size_t (*GstBufferGetSizeFn)(void*);
typedef uint64_t (*GstBufferGetClockTimeFn)(void*);
typedef void* (*GstAppSinkTryPullSampleFn)(void*, uint64_t);
typedef void (*GstAppSinkSetUintFn)(void*, uint32_t);
typedef void (*GstAppSinkSetIntFn)(void*, int);

// GstMapInfo layout has been ABI-stable across GStreamer 1.x; only the leading
// fields are read, trailing user_data/_gst_reserved storage keeps the struct
// large enough for every 1.x release.
struct GstMapInfoCompat {
  void* memory;
  int flags;
  uint8_t* data;
  size_t size;
  size_t maxsize;
  void* user_data[4];
  void* reserved[4];
};

struct GStreamerApi {
  void* gst_handle = nullptr;
  void* gst_app_handle = nullptr;
  void* gst_pbutils_handle = nullptr;
  void* avcodec_handle = nullptr;

  GstInitFn gst_init = nullptr;
  GstVersionStringFn gst_version_string = nullptr;
  GstParseLaunchFn gst_parse_launch = nullptr;
  GstElementSetStateFn gst_element_set_state = nullptr;
  GstElementGetStateFn gst_element_get_state = nullptr;
  GstElementQueryPositionFn gst_element_query_position = nullptr;
  GstElementQueryDurationFn gst_element_query_duration = nullptr;
  GstElementSeekSimpleFn gst_element_seek_simple = nullptr;
  GstObjectUnrefFn gst_object_unref = nullptr;
  GstFilenameToUriFn gst_filename_to_uri = nullptr;

  // Bus/message event pump symbols.
  GstElementGetBusFn gst_element_get_bus = nullptr;
  GstBusTimedPopFilteredFn gst_bus_timed_pop_filtered = nullptr;
  GstBusPopFilteredFn gst_bus_pop_filtered = nullptr;
  GstBusSetFlushingFn gst_bus_set_flushing = nullptr;
  GstMessageUnrefFn gst_message_unref = nullptr;
  GstMessageParseErrorFn gst_message_parse_error = nullptr;
  GstMessageParseStateChangedFn gst_message_parse_state_changed = nullptr;
  GstMessageParseDurationFn gst_message_parse_duration = nullptr;

  // Appsink / sample frame bridge symbols.
  GstElementFactoryMakeFn gst_element_factory_make = nullptr;
  GstSampleGetBufferFn gst_sample_get_buffer = nullptr;
  GstSampleGetCapsFn gst_sample_get_caps = nullptr;
  GstSampleUnrefFn gst_sample_unref = nullptr;
  GstCapsGetStructureFn gst_caps_get_structure = nullptr;
  GstStructureGetIntFn gst_structure_get_int = nullptr;
  GstStructureGetStringFn gst_structure_get_string = nullptr;
  GstBufferMapFn gst_buffer_map = nullptr;
  GstBufferUnmapFn gst_buffer_unmap = nullptr;
  GstBufferGetSizeFn gst_buffer_get_size = nullptr;
  GstBufferGetClockTimeFn gst_buffer_get_pts = nullptr;
  GstBufferGetClockTimeFn gst_buffer_get_duration = nullptr;
  GstAppSinkTryPullSampleFn gst_app_sink_try_pull_sample = nullptr;
  GstAppSinkSetUintFn gst_app_sink_set_max_buffers = nullptr;
  GstAppSinkSetIntFn gst_app_sink_set_drop = nullptr;
  GstAppSinkSetIntFn gst_app_sink_set_emit_signals = nullptr;
  GstAppSinkSetIntFn gst_app_sink_set_sync = nullptr;

  bool gstreamer_loaded = false;
  bool gstreamer_playback_ready = false;
  bool gstreamer_app_available = false;
  bool gstreamer_pbutils_available = false;
  bool gstreamer_bus_events = false;
  bool appsink_available = false;
  bool gst_launch_found = false;
  bool libavcodec_available = false;
  bool ffmpeg_cli_found = false;
  bool ffplay_cli_found = false;
  bool ffmpeg_external_available = false;
  bool gst_initialized = false;
  std::string gst_version;
};

void* TryOpenLibrary(const char* const* names, size_t count, const char* symbol,
                     void** out_handle) {
  for (size_t i = 0; i < count; i++) {
    void* handle = dlopen(names[i], RTLD_LAZY | RTLD_LOCAL);
    if (handle == nullptr) {
      continue;
    }
    dlerror();
    void* resolved = dlsym(handle, symbol);
    if (resolved != nullptr) {
      if (out_handle != nullptr) *out_handle = handle;
      return resolved;
    }
    dlclose(handle);
  }
  return nullptr;
}

template <typename T>
bool ResolveSymbol(void* handle, const char* name, T* out) {
  if (handle == nullptr || name == nullptr || out == nullptr) return false;
  void* sym = dlsym(handle, name);
  if (sym == nullptr) return false;
  static_assert(sizeof(T) == sizeof(void*), "function pointer size");
  std::memcpy(out, &sym, sizeof(sym));
  return true;
}

bool IsExecutableInPath(const char* name) {
  const char* path_env = std::getenv("PATH");
  if (path_env == nullptr || name == nullptr) return false;
  std::string paths(path_env);
  size_t start = 0;
  while (start <= paths.size()) {
    size_t end = paths.find(':', start);
    if (end == std::string::npos) end = paths.size();
    std::string dir = paths.substr(start, end - start);
    if (dir.empty()) dir = ".";
    std::string candidate = dir + "/" + name;
    if (access(candidate.c_str(), X_OK) == 0) {
      return true;
    }
    if (end == paths.size()) break;
    start = end + 1;
  }
  return false;
}

void LoadGStreamerApi(GStreamerApi* api) {
  if (api == nullptr) return;
  *api = GStreamerApi();

  static const char* const gst_names[] = {
      "libgstreamer-1.0.so.0",
      "libgstreamer-1.0.so",
  };
  void* gst_symbol = TryOpenLibrary(
      gst_names, sizeof(gst_names) / sizeof(gst_names[0]), "gst_init",
      &api->gst_handle);
  if (gst_symbol != nullptr && api->gst_handle != nullptr) {
    api->gstreamer_loaded = true;
    ResolveSymbol(api->gst_handle, "gst_init", &api->gst_init);
    ResolveSymbol(api->gst_handle, "gst_version_string",
                  &api->gst_version_string);
    ResolveSymbol(api->gst_handle, "gst_parse_launch",
                  &api->gst_parse_launch);
    ResolveSymbol(api->gst_handle, "gst_element_set_state",
                  &api->gst_element_set_state);
    ResolveSymbol(api->gst_handle, "gst_element_get_state",
                  &api->gst_element_get_state);
    ResolveSymbol(api->gst_handle, "gst_element_query_position",
                  &api->gst_element_query_position);
    ResolveSymbol(api->gst_handle, "gst_element_query_duration",
                  &api->gst_element_query_duration);
    ResolveSymbol(api->gst_handle, "gst_element_seek_simple",
                  &api->gst_element_seek_simple);
    ResolveSymbol(api->gst_handle, "gst_object_unref",
                  &api->gst_object_unref);
    ResolveSymbol(api->gst_handle, "gst_filename_to_uri",
                  &api->gst_filename_to_uri);
    ResolveSymbol(api->gst_handle, "gst_element_get_bus",
                  &api->gst_element_get_bus);
    ResolveSymbol(api->gst_handle, "gst_bus_timed_pop_filtered",
                  &api->gst_bus_timed_pop_filtered);
    ResolveSymbol(api->gst_handle, "gst_bus_pop_filtered",
                  &api->gst_bus_pop_filtered);
    ResolveSymbol(api->gst_handle, "gst_bus_set_flushing",
                  &api->gst_bus_set_flushing);
    ResolveSymbol(api->gst_handle, "gst_message_unref",
                  &api->gst_message_unref);
    ResolveSymbol(api->gst_handle, "gst_message_parse_error",
                  &api->gst_message_parse_error);
    ResolveSymbol(api->gst_handle, "gst_message_parse_state_changed",
                  &api->gst_message_parse_state_changed);
    ResolveSymbol(api->gst_handle, "gst_message_parse_duration",
                  &api->gst_message_parse_duration);
    ResolveSymbol(api->gst_handle, "gst_element_factory_make",
                  &api->gst_element_factory_make);
    ResolveSymbol(api->gst_handle, "gst_sample_get_buffer",
                  &api->gst_sample_get_buffer);
    ResolveSymbol(api->gst_handle, "gst_sample_get_caps",
                  &api->gst_sample_get_caps);
    ResolveSymbol(api->gst_handle, "gst_sample_unref",
                  &api->gst_sample_unref);
    ResolveSymbol(api->gst_handle, "gst_caps_get_structure",
                  &api->gst_caps_get_structure);
    ResolveSymbol(api->gst_handle, "gst_structure_get_int",
                  &api->gst_structure_get_int);
    ResolveSymbol(api->gst_handle, "gst_structure_get_string",
                  &api->gst_structure_get_string);
    ResolveSymbol(api->gst_handle, "gst_buffer_map", &api->gst_buffer_map);
    ResolveSymbol(api->gst_handle, "gst_buffer_unmap",
                  &api->gst_buffer_unmap);
    ResolveSymbol(api->gst_handle, "gst_buffer_get_size",
                  &api->gst_buffer_get_size);
    ResolveSymbol(api->gst_handle, "gst_buffer_get_pts",
                  &api->gst_buffer_get_pts);
    ResolveSymbol(api->gst_handle, "gst_buffer_get_duration",
                  &api->gst_buffer_get_duration);
    api->gstreamer_playback_ready =
        api->gst_init != nullptr && api->gst_parse_launch != nullptr &&
        api->gst_element_set_state != nullptr &&
        api->gst_element_get_state != nullptr &&
        api->gst_element_query_position != nullptr &&
        api->gst_element_query_duration != nullptr &&
        api->gst_element_seek_simple != nullptr &&
        api->gst_object_unref != nullptr;
    api->gstreamer_bus_events =
        api->gstreamer_playback_ready &&
        api->gst_element_get_bus != nullptr &&
        (api->gst_bus_timed_pop_filtered != nullptr ||
         api->gst_bus_pop_filtered != nullptr) &&
        api->gst_message_unref != nullptr &&
        api->gst_message_parse_error != nullptr &&
        api->gst_message_parse_state_changed != nullptr &&
        api->gst_message_parse_duration != nullptr;
    if (api->gst_version_string != nullptr) {
      const gchar* version = api->gst_version_string();
      if (version != nullptr) api->gst_version = version;
    }
  }

  static const char* const app_names[] = {
      "libgstapp-1.0.so.0",
      "libgstapp-1.0.so",
  };
  void* app_symbol = TryOpenLibrary(
      app_names, sizeof(app_names) / sizeof(app_names[0]),
      "gst_app_src_push_buffer", &api->gst_app_handle);
  api->gstreamer_app_available =
      app_symbol != nullptr && api->gst_app_handle != nullptr;
  if (!api->gstreamer_app_available && api->gst_app_handle != nullptr) {
    dlclose(api->gst_app_handle);
    api->gst_app_handle = nullptr;
  }
  if (api->gst_app_handle != nullptr) {
    ResolveSymbol(api->gst_app_handle, "gst_app_sink_try_pull_sample",
                  &api->gst_app_sink_try_pull_sample);
    ResolveSymbol(api->gst_app_handle, "gst_app_sink_set_max_buffers",
                  &api->gst_app_sink_set_max_buffers);
    ResolveSymbol(api->gst_app_handle, "gst_app_sink_set_drop",
                  &api->gst_app_sink_set_drop);
    ResolveSymbol(api->gst_app_handle, "gst_app_sink_set_emit_signals",
                  &api->gst_app_sink_set_emit_signals);
    ResolveSymbol(api->gst_app_handle, "gst_app_sink_set_sync",
                  &api->gst_app_sink_set_sync);
  }
  api->appsink_available =
      api->gstreamer_playback_ready && api->gstreamer_app_available &&
      api->gst_app_sink_try_pull_sample != nullptr &&
      api->gst_app_sink_set_max_buffers != nullptr &&
      api->gst_app_sink_set_drop != nullptr &&
      api->gst_app_sink_set_emit_signals != nullptr &&
      api->gst_app_sink_set_sync != nullptr &&
      api->gst_element_factory_make != nullptr &&
      api->gst_sample_get_buffer != nullptr &&
      api->gst_sample_get_caps != nullptr &&
      api->gst_sample_unref != nullptr &&
      api->gst_caps_get_structure != nullptr &&
      api->gst_structure_get_int != nullptr &&
      api->gst_structure_get_string != nullptr &&
      api->gst_buffer_map != nullptr && api->gst_buffer_unmap != nullptr;

  static const char* const pbutils_names[] = {
      "libgstpbutils-1.0.so.0",
      "libgstpbutils-1.0.so",
  };
  void* pbutils_symbol = TryOpenLibrary(
      pbutils_names, sizeof(pbutils_names) / sizeof(pbutils_names[0]),
      "gst_pb_utils_init", &api->gst_pbutils_handle);
  if (pbutils_symbol == nullptr && api->gst_pbutils_handle != nullptr) {
    dlclose(api->gst_pbutils_handle);
    api->gst_pbutils_handle = nullptr;
  }
  api->gstreamer_pbutils_available =
      pbutils_symbol != nullptr && api->gst_pbutils_handle != nullptr;

  static const char* const av_names[] = {
      "libavcodec.so.62", "libavcodec.so.61", "libavcodec.so.60",
      "libavcodec.so.59", "libavcodec.so.58", "libavcodec.so",
  };
  void* av_symbol = TryOpenLibrary(
      av_names, sizeof(av_names) / sizeof(av_names[0]), "avcodec_version",
      &api->avcodec_handle);
  api->libavcodec_available =
      av_symbol != nullptr && api->avcodec_handle != nullptr;
  api->gst_launch_found = IsExecutableInPath("gst-launch-1.0");
  api->ffmpeg_cli_found = IsExecutableInPath("ffmpeg");
  api->ffplay_cli_found = IsExecutableInPath("ffplay");
  api->ffmpeg_external_available =
      api->libavcodec_available || api->ffmpeg_cli_found ||
      api->ffplay_cli_found;
}

void UnloadGStreamerApi(GStreamerApi* api) {
  if (api == nullptr) return;
  if (api->avcodec_handle != nullptr) {
    dlclose(api->avcodec_handle);
    api->avcodec_handle = nullptr;
  }
  if (api->gst_pbutils_handle != nullptr) {
    dlclose(api->gst_pbutils_handle);
    api->gst_pbutils_handle = nullptr;
  }
  if (api->gst_app_handle != nullptr) {
    dlclose(api->gst_app_handle);
    api->gst_app_handle = nullptr;
  }
  if (api->gst_handle != nullptr) {
    dlclose(api->gst_handle);
    api->gst_handle = nullptr;
  }
  *api = GStreamerApi();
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

std::string Upper(std::string value) {
  for (char& c : value) {
    c = static_cast<char>(std::toupper(static_cast<unsigned char>(c)));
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
// malformed codec lists. Mirrors the Android/Windows plugins.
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
      if (error) {
        *error = "Codecs parameter must be quoted in MIME '" + mime + "'";
      }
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

bool Base64Encode(const uint8_t* data, size_t length, std::string* out) {
  if (out == nullptr) return false;
  static const char kAlphabet[] =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  out->clear();
  out->reserve(((length + 2) / 3) * 4);
  size_t i = 0;
  while (i + 2 < length) {
    uint32_t triple = (static_cast<uint32_t>(data[i]) << 16) |
                      (static_cast<uint32_t>(data[i + 1]) << 8) |
                      static_cast<uint32_t>(data[i + 2]);
    out->push_back(kAlphabet[(triple >> 18) & 0x3f]);
    out->push_back(kAlphabet[(triple >> 12) & 0x3f]);
    out->push_back(kAlphabet[(triple >> 6) & 0x3f]);
    out->push_back(kAlphabet[triple & 0x3f]);
    i += 3;
  }
  if (i < length) {
    uint32_t a = static_cast<uint32_t>(data[i]);
    uint32_t b = (i + 1 < length) ? static_cast<uint32_t>(data[i + 1]) : 0;
    uint32_t triple = (a << 16) | (b << 8);
    out->push_back(kAlphabet[(triple >> 18) & 0x3f]);
    out->push_back(kAlphabet[(triple >> 12) & 0x3f]);
    out->push_back((i + 1 < length) ? kAlphabet[(triple >> 6) & 0x3f] : '=');
    out->push_back('=');
  }
  return true;
}

FlValue* LookupField(FlValue* map, const char* key) {
  if (map == nullptr || key == nullptr ||
      fl_value_get_type(map) != FL_VALUE_TYPE_MAP) {
    return nullptr;
  }
  return fl_value_lookup_string(map, key);
}

std::string FieldString(FlValue* map, const char* key,
                        const std::string& fallback = std::string()) {
  FlValue* value = LookupField(map, key);
  if (value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING) {
    return std::string(fl_value_get_string(value));
  }
  return fallback;
}

long long FieldInt(FlValue* map, const char* key, long long fallback) {
  FlValue* value = LookupField(map, key);
  if (value == nullptr) return fallback;
  if (fl_value_get_type(value) == FL_VALUE_TYPE_INT) {
    return static_cast<long long>(fl_value_get_int(value));
  }
  if (fl_value_get_type(value) == FL_VALUE_TYPE_FLOAT) {
    return static_cast<long long>(fl_value_get_float(value));
  }
  return fallback;
}

double FieldDouble(FlValue* map, const char* key, double fallback) {
  FlValue* value = LookupField(map, key);
  if (value == nullptr) return fallback;
  if (fl_value_get_type(value) == FL_VALUE_TYPE_FLOAT) {
    return fl_value_get_float(value);
  }
  if (fl_value_get_type(value) == FL_VALUE_TYPE_INT) {
    return static_cast<double>(fl_value_get_int(value));
  }
  if (fl_value_get_type(value) == FL_VALUE_TYPE_STRING) {
    const gchar* text = fl_value_get_string(value);
    if (text != nullptr && text[0] != '\0') {
      char* end = nullptr;
      double parsed = std::strtod(text, &end);
      if (end != text && *end == '\0' && std::isfinite(parsed)) return parsed;
    }
  }
  return fallback;
}

bool FieldBool(FlValue* map, const char* key, bool fallback) {
  FlValue* value = LookupField(map, key);
  if (value == nullptr) return fallback;
  if (fl_value_get_type(value) == FL_VALUE_TYPE_BOOL) {
    return fl_value_get_bool(value);
  }
  if (fl_value_get_type(value) == FL_VALUE_TYPE_INT) {
    return fl_value_get_int(value) != 0;
  }
  if (fl_value_get_type(value) == FL_VALUE_TYPE_FLOAT) {
    return fl_value_get_float(value) != 0.0;
  }
  return fallback;
}

bool ParseBytes(FlValue* args, std::vector<uint8_t>* out, std::string* error) {
  FlValue* bytes = LookupField(args, "bytes");
  if (bytes != nullptr) {
    FlValueType type = fl_value_get_type(bytes);
    if (type == FL_VALUE_TYPE_UINT8_LIST) {
      size_t len = fl_value_get_length(bytes);
      if (len > kMaxAppendBytes) {
        if (error) *error = "Payload too large";
        return false;
      }
      const uint8_t* data = fl_value_get_uint8_list(bytes);
      if (len > 0 && data == nullptr) {
        if (error) *error = "Invalid byte payload";
        return false;
      }
      out->assign(data, data + len);
      return true;
    }
    if (type == FL_VALUE_TYPE_LIST) {
      size_t len = fl_value_get_length(bytes);
      if (len > kMaxAppendBytes) {
        if (error) *error = "Payload too large";
        return false;
      }
      out->clear();
      out->reserve(len);
      for (size_t i = 0; i < len; i++) {
        FlValue* item = fl_value_get_list_value(bytes, i);
        if (item == nullptr) {
          if (error) *error = "Unsupported byte list element";
          return false;
        }
        FlValueType item_type = fl_value_get_type(item);
        int64_t value = 0;
        if (item_type == FL_VALUE_TYPE_INT) {
          value = fl_value_get_int(item);
        } else if (item_type == FL_VALUE_TYPE_FLOAT) {
          value = static_cast<int64_t>(fl_value_get_float(item));
        } else {
          if (error) *error = "Unsupported byte list element";
          return false;
        }
        out->push_back(static_cast<uint8_t>(value & 0xff));
      }
      return true;
    }
    if (type == FL_VALUE_TYPE_STRING) {
      const gchar* text = fl_value_get_string(bytes);
      if (text != nullptr && text[0] != '\0') {
        return Base64Decode(std::string(text), out, error);
      }
    }
  }
  static const char* const kStringKeys[] = {"base64", "base64Data", "data"};
  for (const char* key : kStringKeys) {
    FlValue* value = LookupField(args, key);
    if (value == nullptr) continue;
    if (fl_value_get_type(value) != FL_VALUE_TYPE_STRING) continue;
    const gchar* text = fl_value_get_string(value);
    if (text == nullptr || text[0] == '\0') continue;
    return Base64Decode(std::string(text), out, error);
  }
  if (error) *error = "appendBuffer requires bytes or base64";
  return false;
}

void RespondSuccess(FlMethodCall* call, FlValue* value) {
  GError* error = nullptr;
  if (!fl_method_call_respond_success(call, value, &error)) {
    if (error != nullptr) {
      g_warning("Failed to send MSE success response: %s", error->message);
      g_error_free(error);
    }
  }
  if (value != nullptr) {
    fl_value_unref(value);
  }
}

void RespondError(FlMethodCall* call, const char* code,
                  const std::string& message, FlValue* details = nullptr) {
  GError* error = nullptr;
  if (!fl_method_call_respond_error(call, code, message.c_str(), details,
                                    &error)) {
    if (error != nullptr) {
      g_warning("Failed to send MSE error response: %s", error->message);
      g_error_free(error);
    }
  }
  if (details != nullptr) {
    fl_value_unref(details);
  }
}

struct KeyEntry {
  std::string key_hex;
  std::string iv_hex;
  bool has_iv = false;
};

struct SourceBufferEntry {
  int id = 0;
  std::string mime;
  bool encrypted = false;
  uint64_t bytes_written = 0;
  uint64_t chunks = 0;
  bool removed = false;
  bool updating = false;
};

struct VideoFrameEntry {
  bool valid = false;
  int width = 0;
  int height = 0;
  std::string format;
  uint64_t pts_ns = 0;
  uint64_t duration_ns = 0;
  uint64_t serial = 0;
  std::vector<uint8_t> bytes;
};

struct SessionEntry {
  std::string session_id;
  std::string mime;
  std::string temp_path;
  int temp_fd = -1;
  std::string ready_state = "open";
  std::string playback_state = "idle";
  std::string error;
  std::string playback_error;
  std::string pipeline_state = "unavailable";
  std::string pipeline_uri;
  bool encrypted = false;
  bool ended = false;
  bool closed = false;
  bool playing = false;
  bool want_playing = false;
  bool bus_error_reported = false;
  bool eos_emitted = false;
  bool frame_bridge_active = false;
  bool muted = false;
  int key_count = 0;
  int last_bus_state = -1;
  int width = 0;
  int height = 0;
  uint64_t bytes_written = 0;
  uint64_t chunks = 0;
  uint64_t frame_serial = 0;
  double duration_ms = 0.0;
  double position_ms = 0.0;
  double volume = 1.0;
  gint64 last_position_event_us = 0;
  std::map<int, SourceBufferEntry> source_buffers;
  std::map<std::string, KeyEntry> keys;
  std::vector<std::pair<double, double>> buffered;
  void* pipeline = nullptr;
  void* bus = nullptr;
  void* video_sink = nullptr;
  VideoFrameEntry latest_frame;
};

}  // namespace

struct _MsePlugin {
  FlBinaryMessenger* messenger = nullptr;
  FlMethodCodec* codec = nullptr;
  FlMethodChannel* channel = nullptr;
  GStreamerApi api;
  std::map<std::string, std::unique_ptr<SessionEntry>> sessions;
  uint64_t next_session_id = 1;
  uint64_t temp_counter = 1;
  std::string temp_dir;
  bool temp_dir_ready = false;
  bool disposed = false;
  std::mutex mutex;
  guint timer_source_id = 0;
};

namespace {

std::string GstStateName(int state) {
  switch (state) {
    case 0:
      return "null";
    case 1:
      return "ready";
    case 2:
      return "paused";
    case 3:
      return "playing";
    default:
      return "unknown";
  }
}

void EmitMseEvent(MsePlugin* plugin, const char* type,
                  const std::string& session_id, FlValue* extra = nullptr) {
  if (plugin == nullptr || plugin->channel == nullptr || plugin->disposed) {
    if (extra != nullptr) fl_value_unref(extra);
    return;
  }
  FlValue* event = fl_value_new_map();
  fl_value_set_string_take(event, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(event, "type", fl_value_new_string(type));
  fl_value_set_string_take(event, "eventType", fl_value_new_string(type));
  if (!session_id.empty()) {
    fl_value_set_string_take(event, "sessionId",
                             fl_value_new_string(session_id.c_str()));
  }
  if (extra != nullptr) {
    if (fl_value_get_type(extra) == FL_VALUE_TYPE_MAP) {
      size_t length = fl_value_get_length(extra);
      for (size_t i = 0; i < length; i++) {
        FlValue* key = fl_value_get_map_key(extra, i);
        FlValue* value = fl_value_get_map_value(extra, i);
        fl_value_set_take(event, fl_value_ref(key), fl_value_ref(value));
      }
    }
    fl_value_unref(extra);
  }
  fl_method_channel_invoke_method(plugin->channel, "mseEvents", event, nullptr,
                                  nullptr, nullptr);
  fl_value_unref(event);
}

FlValue* FallbackDetails(const GStreamerApi& api, const std::string& operation,
                         const char* fallback_name = "ffmpeg") {
  FlValue* details = fl_value_new_map();
  fl_value_set_string_take(details, "fallback",
                           fl_value_new_string(fallback_name));
  fl_value_set_string_take(details, "fallbackAvailable",
                           fl_value_new_bool(TRUE));
  fl_value_set_string_take(details, "ffmpegFallback",
                           fl_value_new_bool(TRUE));
  fl_value_set_string_take(details, "externalKeyFallback",
                           fl_value_new_bool(TRUE));
  fl_value_set_string_take(
      details, "ffmpegExternalKeys",
      fl_value_new_bool(api.ffmpeg_external_available ? TRUE : FALSE));
  fl_value_set_string_take(details, "ffmpegAvailable",
                           fl_value_new_bool(api.ffmpeg_external_available
                                                 ? TRUE
                                                 : FALSE));
  fl_value_set_string_take(details, "gstreamerAvailable",
                           fl_value_new_bool(api.gstreamer_loaded ? TRUE
                                                                  : FALSE));
  fl_value_set_string_take(details, "gstreamerPlayback",
                           fl_value_new_bool(api.gstreamer_playback_ready
                                                 ? TRUE
                                                 : FALSE));
  fl_value_set_string_take(details, "gstreamerDecryptor",
                           fl_value_new_bool(FALSE));
  fl_value_set_string_take(
      details, "gstreamerFrameBridge",
      fl_value_new_bool(api.appsink_available ? TRUE : FALSE));
  fl_value_set_string_take(
      details, "eventPump",
      fl_value_new_bool(api.gstreamer_bus_events ? TRUE : FALSE));
  fl_value_set_string_take(details, "operation",
                           fl_value_new_string(operation.c_str()));
  return details;
}

std::string ProbeNotes(const GStreamerApi& api) {
  std::string notes;
  if (api.gstreamer_playback_ready) {
    notes =
        "Linux GStreamer MSE backend available: temp-file SourceBuffer "
        "storage + playbin pipeline playback attempted via dlopen";
    if (!api.gst_version.empty()) {
      notes += " (GStreamer " + api.gst_version + ")";
    }
  } else {
    notes =
        "Linux GStreamer MSE playback unavailable: libgstreamer-1.0.so.0 "
        "playbin symbols not found";
  }
  if (api.gstreamer_app_available) {
    notes += "; libgstapp detected";
  }
  if (api.gstreamer_pbutils_available) {
    notes += "; libgstpbutils detected";
  }
  if (api.gstreamer_playback_ready) {
    notes += api.gstreamer_bus_events ? "; GStreamer bus event pump ready"
                                      : "; GStreamer bus event pump unavailable";
    notes += api.appsink_available
                 ? "; appsink frame bridge available (video-sink=appsink)"
                 : "; appsink frame bridge unavailable (frameBridge=false)";
  }
  if (api.gst_launch_found) {
    notes += "; gst-launch-1.0 found on PATH";
  }
  notes += api.ffmpeg_external_available
               ? "; FFmpeg external-key MSE fallback detected"
               : "; FFmpeg external-key MSE fallback not detected (Dart FFmpeg "
                 "fallback still applies)";
  notes += "; no GStreamer CDM decryptor bundled";
  return notes;
}

FlValue* BuildProbeCapabilities(const GStreamerApi& api) {
  const bool available = api.gstreamer_playback_ready;
  const bool detected = api.gstreamer_loaded || api.gstreamer_app_available ||
                        api.gstreamer_pbutils_available ||
                        api.libavcodec_available || api.gst_launch_found ||
                        api.ffmpeg_cli_found || api.ffplay_cli_found;
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(map, "platform", fl_value_new_string("linux"));
  fl_value_set_string_take(map, "backend",
                           fl_value_new_string(kBackendName));
  fl_value_set_string_take(map, "available",
                           fl_value_new_bool(available ? TRUE : FALSE));
  fl_value_set_string_take(map, "platformDetected",
                           fl_value_new_bool(detected ? TRUE : FALSE));
  fl_value_set_string_take(map, "supportsSourceBuffer",
                           fl_value_new_bool(available ? TRUE : FALSE));
  fl_value_set_string_take(map, "supportsPlayback",
                           fl_value_new_bool(available ? TRUE : FALSE));
  fl_value_set_string_take(map, "supportsSeek",
                           fl_value_new_bool(available ? TRUE : FALSE));
  fl_value_set_string_take(map, "supportsPositionEvents",
                           fl_value_new_bool(available ? TRUE : FALSE));
  fl_value_set_string_take(map, "supportsEncrypted", fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "encryptedFallback", fl_value_new_bool(TRUE));
  fl_value_set_string_take(map, "externalKeyFallback",
                           fl_value_new_bool(TRUE));
  fl_value_set_string_take(map, "fallbackAvailable", fl_value_new_bool(TRUE));
  fl_value_set_string_take(
      map, "supportsExternalKeys",
      fl_value_new_bool(api.ffmpeg_external_available ? TRUE : FALSE));
  fl_value_set_string_take(map, "supportsEncryptedMse",
                           fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "supportsMediaDrm",
                           fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "supportsVideoSurface",
                           fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "media3Available", fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "exoPlayerAvailable",
                           fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "maxAppendBytes",
                           fl_value_new_int(static_cast<int64_t>(
                               kMaxAppendBytes)));
  fl_value_set_string_take(map, "maxSessionBytes",
                           fl_value_new_int(static_cast<int64_t>(
                               kMaxSessionBytes)));
  fl_value_set_string_take(map, "maxSourceBuffers",
                           fl_value_new_int(static_cast<int64_t>(
                               kMaxSourceBuffers)));
  fl_value_set_string_take(map, "maxSessions",
                           fl_value_new_int(static_cast<int64_t>(
                               kMaxSessions)));

  FlValue* mime_types = fl_value_new_list();
  if (available) {
    const char* const kMimes[] = {
        "video/mp4; codecs=\"avc1.42E01E\"",
        "video/mp4; codecs=\"avc1.42E01E, mp4a.40.2\"",
        "audio/mp4; codecs=\"mp4a.40.2\"",
        "video/webm; codecs=\"vp9\"",
        "video/webm; codecs=\"vp9, opus\"",
        "audio/webm; codecs=\"opus\"",
    };
    for (const char* mime : kMimes) {
      fl_value_append_take(mime_types, fl_value_new_string(mime));
    }
  }
  fl_value_set_string_take(map, "supportedMimeTypes", mime_types);

  FlValue* codecs = fl_value_new_map();
  fl_value_set_string_take(codecs, "video.h264",
                           fl_value_new_bool(available ? TRUE : FALSE));
  fl_value_set_string_take(codecs, "video.vp9",
                           fl_value_new_bool(available ? TRUE : FALSE));
  fl_value_set_string_take(codecs, "audio.aac",
                           fl_value_new_bool(available ? TRUE : FALSE));
  fl_value_set_string_take(codecs, "audio.opus",
                           fl_value_new_bool(available ? TRUE : FALSE));
  fl_value_set_string_take(map, "codecs", codecs);

  fl_value_set_string_take(map, "gstreamerAvailable",
                           fl_value_new_bool(api.gstreamer_loaded ? TRUE
                                                                  : FALSE));
  fl_value_set_string_take(map, "gstreamerPlayback",
                           fl_value_new_bool(api.gstreamer_playback_ready
                                                 ? TRUE
                                                 : FALSE));
  fl_value_set_string_take(map, "gstreamerAppAvailable",
                           fl_value_new_bool(api.gstreamer_app_available
                                                 ? TRUE
                                                 : FALSE));
  fl_value_set_string_take(map, "gstreamerPbUtilsAvailable",
                           fl_value_new_bool(api.gstreamer_pbutils_available
                                                 ? TRUE
                                                 : FALSE));
  fl_value_set_string_take(map, "gstreamerLaunch",
                           fl_value_new_bool(api.gst_launch_found ? TRUE
                                                                  : FALSE));
  fl_value_set_string_take(map, "gstreamerDecryptor",
                           fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "frameBridge",
                           fl_value_new_bool(api.appsink_available ? TRUE
                                                                   : FALSE));
  fl_value_set_string_take(
      map, "supportsVideoFrameBridge",
      fl_value_new_bool(api.appsink_available ? TRUE : FALSE));
  fl_value_set_string_take(
      map, "videoSink",
      fl_value_new_string(api.appsink_available ? "appsink" : "none"));
  fl_value_set_string_take(map, "gstreamerAppsink",
                           fl_value_new_bool(api.appsink_available ? TRUE
                                                                   : FALSE));
  fl_value_set_string_take(
      map, "eventPump",
      fl_value_new_bool(api.gstreamer_bus_events ? TRUE : FALSE));
  fl_value_set_string_take(
      map, "supportsVolume",
      fl_value_new_bool(available ? TRUE : FALSE));
  if (api.appsink_available) {
    fl_value_set_string_take(
        map, "maxVideoFrameBytes",
        fl_value_new_int(static_cast<int64_t>(kMaxVideoFrameBytes)));
  }
  fl_value_set_string_take(map, "ffmpegAvailable",
                           fl_value_new_bool(api.ffmpeg_external_available
                                                 ? TRUE
                                                 : FALSE));
  fl_value_set_string_take(map, "libavcodecAvailable",
                           fl_value_new_bool(api.libavcodec_available ? TRUE
                                                                      : FALSE));
  fl_value_set_string_take(map, "ffmpegCli",
                           fl_value_new_bool(api.ffmpeg_cli_found ? TRUE
                                                                  : FALSE));
  fl_value_set_string_take(map, "ffplayCli",
                           fl_value_new_bool(api.ffplay_cli_found ? TRUE
                                                                  : FALSE));
  fl_value_set_string_take(
      map, "ffmpegExternalKeys",
      fl_value_new_bool(api.ffmpeg_external_available ? TRUE : FALSE));
  fl_value_set_string_take(map, "tempFileAccumulation", fl_value_new_bool(TRUE));
  fl_value_set_string_take(map, "appsrcAvailable",
                           fl_value_new_bool(api.gstreamer_app_available
                                                 ? TRUE
                                                 : FALSE));
  fl_value_set_string_take(map, "playbackSurfaceAttached",
                           fl_value_new_bool(FALSE));
  if (!api.gst_version.empty()) {
    fl_value_set_string_take(map, "runtimeVersion",
                             fl_value_new_string(api.gst_version.c_str()));
  }
  std::string notes = ProbeNotes(api);
  fl_value_set_string_take(map, "notes", fl_value_new_string(notes.c_str()));
  if (!available) {
    fl_value_set_string_take(map, "reason",
                             fl_value_new_string(notes.c_str()));
  }
  return map;
}

bool EnsureTempDir(MsePlugin* plugin, std::string* error) {
  if (plugin == nullptr) return false;
  if (plugin->temp_dir_ready && !plugin->temp_dir.empty()) return true;
  const gchar* base = g_get_tmp_dir();
  std::string root = (base != nullptr && base[0] == '/') ? std::string(base)
                                                         : std::string("/tmp");
  while (root.size() > 1 && root.back() == '/') root.pop_back();
  std::string dir = root + "/" + kTempDirName;
  if (mkdir(dir.c_str(), 0700) != 0 && errno != EEXIST) {
    if (error) {
      *error = "Failed to create MSE temp directory (errno " +
               std::to_string(errno) + ")";
    }
    return false;
  }
  struct stat st;
  if (stat(dir.c_str(), &st) != 0 || !S_ISDIR(st.st_mode)) {
    if (error) *error = "MSE temp path is not a directory";
    return false;
  }
  plugin->temp_dir = dir;
  plugin->temp_dir_ready = true;
  return true;
}

void CleanupTempDirIfEmpty(MsePlugin* plugin) {
  if (plugin == nullptr || !plugin->temp_dir_ready || plugin->temp_dir.empty()) {
    return;
  }
  rmdir(plugin->temp_dir.c_str());
}

bool WriteAll(int fd, const uint8_t* data, size_t length, std::string* error) {
  size_t written = 0;
  while (written < length) {
    ssize_t result = write(fd, data + written, length - written);
    if (result < 0) {
      if (errno == EINTR) continue;
      if (error) {
        *error = "Failed to write MSE temp file (errno " +
                 std::to_string(errno) + ")";
      }
      return false;
    }
    if (result == 0) {
      if (error) *error = "Failed to write MSE temp file";
      return false;
    }
    written += static_cast<size_t>(result);
  }
  return true;
}

void ClosePipeline(MsePlugin* plugin, SessionEntry* session) {
  if (session == nullptr) return;
  if (session->pipeline != nullptr &&
      plugin != nullptr && plugin->api.gst_element_set_state != nullptr) {
    plugin->api.gst_element_set_state(session->pipeline, 0);
  }
  if (session->bus != nullptr) {
    if (plugin != nullptr && plugin->api.gst_bus_set_flushing != nullptr) {
      plugin->api.gst_bus_set_flushing(session->bus, 1);
    }
    if (plugin != nullptr && plugin->api.gst_object_unref != nullptr) {
      plugin->api.gst_object_unref(session->bus);
    }
    session->bus = nullptr;
  }
  if (session->pipeline != nullptr) {
    if (plugin != nullptr && plugin->api.gst_object_unref != nullptr) {
      plugin->api.gst_object_unref(session->pipeline);
    }
    session->pipeline = nullptr;
  }
  if (session->video_sink != nullptr) {
    if (plugin != nullptr && plugin->api.gst_object_unref != nullptr) {
      plugin->api.gst_object_unref(session->video_sink);
    }
    session->video_sink = nullptr;
  }
  session->frame_bridge_active = false;
  session->latest_frame = VideoFrameEntry();
  session->pipeline_state = "unavailable";
  session->pipeline_uri.clear();
  session->eos_emitted = false;
  session->bus_error_reported = false;
  session->last_bus_state = -1;
}

void CloseSessionResources(MsePlugin* plugin, SessionEntry* session) {
  if (session == nullptr) return;
  session->closed = true;
  session->ready_state = "closed";
  session->playing = false;
  session->want_playing = false;
  session->playback_state = "closed";
  ClosePipeline(plugin, session);
  if (session->temp_fd >= 0) {
    close(session->temp_fd);
    session->temp_fd = -1;
  }
  if (!session->temp_path.empty()) {
    unlink(session->temp_path.c_str());
    session->temp_path.clear();
  }
  session->keys.clear();
  session->key_count = 0;
  CleanupTempDirIfEmpty(plugin);
}

bool EnsurePipeline(MsePlugin* plugin, SessionEntry* session, std::string* error) {
  if (plugin == nullptr || session == nullptr) return false;
  if (session->pipeline != nullptr) return true;
  if (!plugin->api.gstreamer_playback_ready) {
    if (error) {
      *error =
          "GStreamer playbin runtime unavailable (libgstreamer-1.0.so.0 "
          "playbin symbols not found); use FFmpeg MSE fallback";
    }
    return false;
  }
  if (!plugin->api.gst_initialized && plugin->api.gst_init != nullptr) {
    plugin->api.gst_init(nullptr, nullptr);
    plugin->api.gst_initialized = true;
  }
  GError* gerror = nullptr;
  gchar* uri = nullptr;
  if (plugin->api.gst_filename_to_uri != nullptr) {
    uri = plugin->api.gst_filename_to_uri(session->temp_path.c_str(), &gerror);
  } else {
    uri = g_strdup(("file://" + session->temp_path).c_str());
  }
  if (gerror != nullptr) {
    if (error) *error = std::string("Failed to build MSE file URI: ") +
                        (gerror->message != nullptr ? gerror->message : "");
    g_error_free(gerror);
    if (uri != nullptr) g_free(uri);
    return false;
  }
  if (uri == nullptr) {
    if (error) *error = "Failed to build MSE temp file URI";
    return false;
  }
  std::string description = "playbin uri=\"";
  description += uri;
  description += "\"";
  g_free(uri);
  gerror = nullptr;
  void* pipeline = plugin->api.gst_parse_launch(description.c_str(), &gerror);
  if (gerror != nullptr) {
    if (error) {
      *error = std::string("GStreamer pipeline creation failed: ") +
               (gerror->message != nullptr ? gerror->message : "");
    }
    g_error_free(gerror);
    if (pipeline != nullptr && plugin->api.gst_object_unref != nullptr) {
      plugin->api.gst_object_unref(pipeline);
    }
    return false;
  }
  if (pipeline == nullptr) {
    if (error) *error = "GStreamer pipeline creation failed";
    return false;
  }
  session->pipeline = pipeline;
  session->pipeline_state = "null";
  session->pipeline_uri = description;
  session->playback_error.clear();
  session->eos_emitted = false;
  session->bus_error_reported = false;
  session->last_position_event_us = 0;
  session->latest_frame = VideoFrameEntry();
  session->frame_bridge_active = false;
  if (plugin->api.gstreamer_bus_events &&
      plugin->api.gst_element_get_bus != nullptr) {
    session->bus = plugin->api.gst_element_get_bus(pipeline);
  }
  if (plugin->api.appsink_available &&
      plugin->api.gst_element_factory_make != nullptr) {
    void* sink = plugin->api.gst_element_factory_make("appsink", nullptr);
    if (sink != nullptr) {
      plugin->api.gst_app_sink_set_sync(sink, 0);
      plugin->api.gst_app_sink_set_emit_signals(sink, 0);
      plugin->api.gst_app_sink_set_max_buffers(sink, 2);
      plugin->api.gst_app_sink_set_drop(sink, 1);
      // playbin takes its own reference to the sink; keep ours until close so
      // takeVideoFrame/PollVideoFrame can safely reference it.
      g_object_set(pipeline, "video-sink", sink, nullptr);
      session->video_sink = sink;
      session->frame_bridge_active = true;
    }
  }
  // autoaudiosink remains playbin's default audio sink; video is routed to the
  // appsink above when available so no X11/GL surface is required.
  g_object_set(pipeline, "volume",
               static_cast<gdouble>(session->volume), "mute",
               session->muted ? TRUE : FALSE, nullptr);
  return true;
}

bool SetPipelineState(MsePlugin* plugin, SessionEntry* session, int state,
                      std::string* error) {
  if (!EnsurePipeline(plugin, session, error)) return false;
  if (plugin->api.gst_element_set_state == nullptr) {
    if (error) *error = "GStreamer gst_element_set_state unavailable";
    return false;
  }
  int result = plugin->api.gst_element_set_state(session->pipeline, state);
  // GstStateChangeReturn: 0 = FAILURE, 1 = SUCCESS, 2 = ASYNC, 3 = NO_PREROLL.
  if (result == 0) {
    if (error) {
      *error = "GStreamer playbin failed to change state to " +
               GstStateName(state);
    }
    session->playback_error = error != nullptr ? *error : "GStreamer state change failed";
    return false;
  }
  session->pipeline_state = GstStateName(state);
  return true;
}

void RefreshPlaybackMetrics(MsePlugin* plugin, SessionEntry* session) {
  if (plugin == nullptr || session == nullptr || session->pipeline == nullptr) {
    return;
  }
  if (plugin->api.gst_element_get_state != nullptr) {
    int gst_state = -1;
    int pending = -1;
    int result = plugin->api.gst_element_get_state(
        session->pipeline, &gst_state, &pending, 0);
    (void)pending;
    if (result != 0 && gst_state >= 0) {
      session->pipeline_state = GstStateName(gst_state);
    }
  }
  if (plugin->api.gst_element_query_position != nullptr) {
    int64_t position = -1;
    // GstFormat 3 == GST_FORMAT_TIME; values are nanoseconds.
    if (plugin->api.gst_element_query_position(session->pipeline, 3,
                                               &position) &&
        position >= 0) {
      session->position_ms = static_cast<double>(position) / 1000000.0;
    }
  }
  if (plugin->api.gst_element_query_duration != nullptr) {
    int64_t duration = -1;
    if (plugin->api.gst_element_query_duration(session->pipeline, 3,
                                               &duration) &&
        duration > 0) {
      session->duration_ms = static_cast<double>(duration) / 1000000.0;
    }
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

bool FrameFormatExpectedBytes(const std::string& format, int width, int height,
                              size_t* expected) {
  if (width <= 0 || height <= 0 || width > kMaxVideoFrameDimension ||
      height > kMaxVideoFrameDimension) {
    return false;
  }
  uint64_t pixels = static_cast<uint64_t>(width) *
                    static_cast<uint64_t>(height);
  uint64_t bytes = 0;
  if (format == "RGBA" || format == "BGRA" || format == "ARGB" ||
      format == "ABGR") {
    bytes = pixels * 4;
  } else if (format == "I420" || format == "YV12" || format == "NV12") {
    if ((width % 2) != 0 || (height % 2) != 0) return false;
    bytes = pixels + (pixels / 2);
  } else {
    return false;
  }
  if (bytes == 0 || bytes > kMaxVideoFrameBytes) return false;
  if (expected != nullptr) *expected = static_cast<size_t>(bytes);
  return true;
}

uint64_t BufferClockTime(const GStreamerApi& api, void* buffer,
                         size_t layout_offset,
                         GstBufferGetClockTimeFn symbol) {
  if (buffer == nullptr) return 0;
  uint64_t value = 0;
  if (symbol != nullptr) {
    value = symbol(buffer);
  } else {
    // GstBuffer leading layout is ABI-stable within 64-bit GStreamer 1.x:
    // mini_object (48 bytes), pool pointer, then pts (offset 56), dts (64),
    // duration (72). On other pointer sizes we report 0 rather than guessing.
    if (sizeof(void*) != 8) return 0;
    std::memcpy(&value,
                static_cast<const uint8_t*>(buffer) + layout_offset,
                sizeof(value));
  }
  return value == ~static_cast<uint64_t>(0) ? 0 : value;
}

void CaptureVideoSample(const GStreamerApi& api, SessionEntry* session,
                        void* sample) {
  if (session == nullptr || sample == nullptr) return;
  void* buffer = api.gst_sample_get_buffer(sample);
  void* caps = api.gst_sample_get_caps(sample);
  if (buffer == nullptr || caps == nullptr) return;
  void* structure = api.gst_caps_get_structure(caps, 0);
  if (structure == nullptr) return;
  int width = 0;
  int height = 0;
  if (!api.gst_structure_get_int(structure, "width", &width) ||
      !api.gst_structure_get_int(structure, "height", &height)) {
    return;
  }
  const gchar* raw_format =
      api.gst_structure_get_string(structure, "format");
  if (raw_format == nullptr) return;
  std::string format = Upper(std::string(raw_format));
  size_t expected = 0;
  if (!FrameFormatExpectedBytes(format, width, height, &expected)) return;
  GstMapInfoCompat map;
  std::memset(&map, 0, sizeof(map));
  if (!api.gst_buffer_map(buffer, &map, 1)) return;
  if (map.data == nullptr || map.size < expected) {
    api.gst_buffer_unmap(buffer, &map);
    return;
  }
  VideoFrameEntry frame;
  frame.valid = true;
  frame.width = width;
  frame.height = height;
  frame.format = format;
  frame.bytes.assign(map.data, map.data + expected);
  api.gst_buffer_unmap(buffer, &map);
  frame.pts_ns = BufferClockTime(api, buffer, 56, api.gst_buffer_get_pts);
  frame.duration_ns =
      BufferClockTime(api, buffer, 72, api.gst_buffer_get_duration);
  frame.serial = ++session->frame_serial;
  session->latest_frame = std::move(frame);
  session->width = width;
  session->height = height;
}

void PollVideoFrames(MsePlugin* plugin, SessionEntry* session) {
  if (plugin == nullptr || session == nullptr || session->video_sink == nullptr) {
    return;
  }
  const GStreamerApi& api = plugin->api;
  if (!api.appsink_available ||
      api.gst_app_sink_try_pull_sample == nullptr ||
      api.gst_sample_unref == nullptr) {
    return;
  }
  for (int i = 0; i < 4; i++) {
    void* sample = api.gst_app_sink_try_pull_sample(session->video_sink, 0);
    if (sample == nullptr) break;
    CaptureVideoSample(api, session, sample);
    api.gst_sample_unref(sample);
  }
}

void* PopBusMessage(const GStreamerApi& api, void* bus, uint32_t mask) {
  if (bus == nullptr) return nullptr;
  if (api.gst_bus_timed_pop_filtered != nullptr) {
    return api.gst_bus_timed_pop_filtered(bus, 0, mask);
  }
  if (api.gst_bus_pop_filtered != nullptr) {
    return api.gst_bus_pop_filtered(bus, mask);
  }
  return nullptr;
}

void HandleBusError(MsePlugin* plugin, SessionEntry* session, void* message) {
  const GStreamerApi& api = plugin->api;
  GError* gerror = nullptr;
  gchar* debug = nullptr;
  if (api.gst_message_parse_error != nullptr) {
    api.gst_message_parse_error(message, &gerror, &debug);
  }
  std::string text = "GStreamer playback error";
  if (gerror != nullptr && gerror->message != nullptr &&
      gerror->message[0] != '\0') {
    text = gerror->message;
  }
  if (gerror != nullptr) g_error_free(gerror);
  if (debug != nullptr) g_free(debug);
  session->playback_error = text;
  session->error = text;
  session->ready_state = "error";
  session->playback_state = "error";
  session->playing = false;
  session->want_playing = false;
  if (session->bus_error_reported) return;
  session->bus_error_reported = true;
  FlValue* extra = fl_value_new_map();
  fl_value_set_string_take(extra, "code",
                           fl_value_new_string("GSTREAMER_ERROR"));
  fl_value_set_string_take(extra, "message",
                           fl_value_new_string(text.c_str()));
  fl_value_set_string_take(extra, "error",
                           fl_value_new_string(text.c_str()));
  fl_value_set_string_take(extra, "readyState",
                           fl_value_new_string("error"));
  fl_value_set_string_take(extra, "state", fl_value_new_string("error"));
  fl_value_set_string_take(extra, "playbackState",
                           fl_value_new_string("error"));
  fl_value_set_string_take(extra, "playing", fl_value_new_bool(FALSE));
  EmitMseEvent(plugin, "error", session->session_id, extra);
}

void HandleBusEos(MsePlugin* plugin, SessionEntry* session) {
  session->ended = true;
  session->eos_emitted = true;
  if (session->ready_state != "closed") session->ready_state = "ended";
  session->playing = false;
  session->want_playing = false;
  session->playback_state = "ended";
  RefreshPlaybackMetrics(plugin, session);
  FlValue* extra = fl_value_new_map();
  fl_value_set_string_take(extra, "ended", fl_value_new_bool(TRUE));
  fl_value_set_string_take(extra, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  fl_value_set_string_take(extra, "state", fl_value_new_string("ended"));
  fl_value_set_string_take(extra, "playbackState",
                           fl_value_new_string("ended"));
  fl_value_set_string_take(extra, "playing", fl_value_new_bool(FALSE));
  fl_value_set_string_take(extra, "positionMs",
                           fl_value_new_float(session->position_ms));
  fl_value_set_string_take(extra, "durationMs",
                           fl_value_new_float(session->duration_ms));
  EmitMseEvent(plugin, "ended", session->session_id, extra);
}

void HandleBusStateChanged(MsePlugin* plugin, SessionEntry* session,
                           void* message) {
  const GStreamerApi& api = plugin->api;
  int old_state = -1;
  int new_state = -1;
  int pending = -1;
  if (api.gst_message_parse_state_changed == nullptr) return;
  api.gst_message_parse_state_changed(message, &old_state, &new_state,
                                      &pending);
  (void)old_state;
  (void)pending;
  if (new_state < 0 || new_state > 3) return;
  if (session->last_bus_state == new_state &&
      session->pipeline_state == GstStateName(new_state)) {
    return;
  }
  session->last_bus_state = new_state;
  session->pipeline_state = GstStateName(new_state);
  if (new_state == 3) {
    session->playing = session->want_playing;
  } else if (new_state == 2) {
    session->playing = false;
    if (session->playback_state == "playing") {
      session->playback_state = "paused";
    }
  } else {
    session->playing = false;
  }
  FlValue* extra = fl_value_new_map();
  fl_value_set_string_take(
      extra, "pipelineState",
      fl_value_new_string(session->pipeline_state.c_str()));
  fl_value_set_string_take(
      extra, "state",
      fl_value_new_string(session->playback_state.c_str()));
  fl_value_set_string_take(
      extra, "playbackState",
      fl_value_new_string(session->playback_state.c_str()));
  fl_value_set_string_take(extra, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  fl_value_set_string_take(
      extra, "playing",
      fl_value_new_bool(session->playing ? TRUE : FALSE));
  fl_value_set_string_take(extra, "positionMs",
                           fl_value_new_float(session->position_ms));
  fl_value_set_string_take(extra, "durationMs",
                           fl_value_new_float(session->duration_ms));
  EmitMseEvent(plugin, "stateChanged", session->session_id, extra);
}

void HandleBusDurationChanged(MsePlugin* plugin, SessionEntry* session,
                              void* message) {
  const GStreamerApi& api = plugin->api;
  int format = -1;
  int64_t duration = -1;
  if (api.gst_message_parse_duration == nullptr) return;
  api.gst_message_parse_duration(message, &format, &duration);
  if (format != kGstFormatTime || duration <= 0) return;
  double duration_ms = static_cast<double>(duration) / 1000000.0;
  if (!std::isfinite(duration_ms) || duration_ms <= 0.0 ||
      duration_ms > kMaxDurationSeconds * 1000.0) {
    return;
  }
  session->duration_ms = duration_ms;
  UpdateBuffered(session);
  FlValue* extra = fl_value_new_map();
  fl_value_set_string_take(extra, "duration",
                           fl_value_new_float(duration_ms / 1000.0));
  fl_value_set_string_take(extra, "durationMs",
                           fl_value_new_float(duration_ms));
  fl_value_set_string_take(extra, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  EmitMseEvent(plugin, "durationChanged", session->session_id, extra);
}

void HandleBusStreamStart(MsePlugin* plugin, SessionEntry* session) {
  FlValue* extra = fl_value_new_map();
  fl_value_set_string_take(extra, "streamStart", fl_value_new_bool(TRUE));
  fl_value_set_string_take(extra, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  fl_value_set_string_take(
      extra, "pipelineState",
      fl_value_new_string(session->pipeline_state.c_str()));
  fl_value_set_string_take(extra, "positionMs",
                           fl_value_new_float(session->position_ms));
  fl_value_set_string_take(extra, "durationMs",
                           fl_value_new_float(session->duration_ms));
  EmitMseEvent(plugin, "stateChanged", session->session_id, extra);
}

void PollSessionBus(MsePlugin* plugin, SessionEntry* session) {
  if (plugin == nullptr || session == nullptr || session->bus == nullptr ||
      session->closed) {
    return;
  }
  const GStreamerApi& api = plugin->api;
  if (!api.gstreamer_bus_events || api.gst_message_unref == nullptr) return;
  int handled = 0;
  for (int round = 0; round < 8 && handled < 16; round++) {
    bool got_any = false;
    void* message =
        PopBusMessage(api, session->bus, kGstMessageError);
    if (message != nullptr) {
      got_any = true;
      HandleBusError(plugin, session, message);
      api.gst_message_unref(message);
      handled++;
      if (session->closed) return;
    }
    message = PopBusMessage(api, session->bus, kGstMessageEos);
    if (message != nullptr) {
      got_any = true;
      if (!session->eos_emitted) HandleBusEos(plugin, session);
      api.gst_message_unref(message);
      handled++;
    }
    message = PopBusMessage(api, session->bus, kGstMessageDurationChanged);
    if (message != nullptr) {
      got_any = true;
      HandleBusDurationChanged(plugin, session, message);
      api.gst_message_unref(message);
      handled++;
    }
    message = PopBusMessage(api, session->bus, kGstMessageStateChanged);
    if (message != nullptr) {
      got_any = true;
      HandleBusStateChanged(plugin, session, message);
      api.gst_message_unref(message);
      handled++;
    }
    message = PopBusMessage(api, session->bus, kGstMessageStreamStart);
    if (message != nullptr) {
      got_any = true;
      HandleBusStreamStart(plugin, session);
      api.gst_message_unref(message);
      handled++;
    }
    if (!got_any) break;
  }
}

gboolean MseTimerTick(gpointer user_data) {
  MsePlugin* plugin = static_cast<MsePlugin*>(user_data);
  if (plugin == nullptr) return G_SOURCE_REMOVE;
  std::lock_guard<std::mutex> lock(plugin->mutex);
  if (plugin->disposed) {
    plugin->timer_source_id = 0;
    return G_SOURCE_REMOVE;
  }
  if (!plugin->api.gstreamer_playback_ready) return G_SOURCE_CONTINUE;
  const gint64 now_us = g_get_monotonic_time();
  for (auto& pair : plugin->sessions) {
    SessionEntry* session = pair.second.get();
    if (session == nullptr || session->closed) continue;
    if (session->bus != nullptr && plugin->api.gstreamer_bus_events) {
      PollSessionBus(plugin, session);
    }
    if (session->video_sink != nullptr &&
        plugin->api.appsink_available) {
      PollVideoFrames(plugin, session);
    }
    if (session->pipeline != nullptr && session->playing &&
        session->ready_state == "open" && !session->ended) {
      RefreshPlaybackMetrics(plugin, session);
      if (now_us - session->last_position_event_us >=
          kPositionEventIntervalUs) {
        session->last_position_event_us = now_us;
        FlValue* extra = fl_value_new_map();
        fl_value_set_string_take(extra, "positionMs",
                                 fl_value_new_float(session->position_ms));
        fl_value_set_string_take(extra, "durationMs",
                                 fl_value_new_float(session->duration_ms));
        fl_value_set_string_take(
            extra, "readyState",
            fl_value_new_string(session->ready_state.c_str()));
        fl_value_set_string_take(
            extra, "playing", fl_value_new_bool(TRUE));
        fl_value_set_string_take(
            extra, "state",
            fl_value_new_string(session->playback_state.c_str()));
        fl_value_set_string_take(
            extra, "pipelineState",
            fl_value_new_string(session->pipeline_state.c_str()));
        EmitMseEvent(plugin, "position", session->session_id, extra);
      }
    }
  }
  return G_SOURCE_CONTINUE;
}

FlValue* BufferedList(SessionEntry* session) {
  FlValue* list = fl_value_new_list();
  for (const auto& range : session->buffered) {
    FlValue* pair = fl_value_new_list();
    fl_value_append_take(pair, fl_value_new_float(range.first));
    fl_value_append_take(pair, fl_value_new_float(range.second));
    fl_value_append_take(list, pair);
  }
  return list;
}

FlValue* StateMap(MsePlugin* plugin, SessionEntry* session,
                  bool include_protocol) {
  FlValue* map = fl_value_new_map();
  if (include_protocol) {
    fl_value_set_string_take(map, "protocolVersion",
                             fl_value_new_int(kProtocolVersion));
  }
  fl_value_set_string_take(map, "ok", fl_value_new_bool(TRUE));
  fl_value_set_string_take(map, "backend", fl_value_new_string(kBackendName));
  fl_value_set_string_take(map, "sessionId",
                           fl_value_new_string(session->session_id.c_str()));
  fl_value_set_string_take(map, "mime",
                           fl_value_new_string(session->mime.c_str()));
  fl_value_set_string_take(map, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  fl_value_set_string_take(map, "duration",
                           fl_value_new_float(session->duration_ms / 1000.0));
  fl_value_set_string_take(map, "durationMs",
                           fl_value_new_float(session->duration_ms));
  if (session->error.empty()) {
    fl_value_set_string_take(map, "error", fl_value_new_null());
  } else {
    fl_value_set_string_take(map, "error",
                             fl_value_new_string(session->error.c_str()));
  }
  fl_value_set_string_take(map, "encrypted",
                           fl_value_new_bool(session->encrypted ? TRUE : FALSE));
  fl_value_set_string_take(map, "keyCount",
                           fl_value_new_int(static_cast<int64_t>(
                               session->keys.size())));
  fl_value_set_string_take(map, "decrypted", fl_value_new_bool(FALSE));
  fl_value_set_string_take(
      map, "decoding",
      fl_value_new_bool((session->playing &&
                         session->playback_state == "playing")
                            ? TRUE
                            : FALSE));
  fl_value_set_string_take(
      map, "width",
      fl_value_new_int(static_cast<int64_t>(session->width)));
  fl_value_set_string_take(
      map, "height",
      fl_value_new_int(static_cast<int64_t>(session->height)));
  fl_value_set_string_take(
      map, "volume", fl_value_new_float(session->volume));
  fl_value_set_string_take(
      map, "muted", fl_value_new_bool(session->muted ? TRUE : FALSE));
  fl_value_set_string_take(
      map, "frameBridge",
      fl_value_new_bool(plugin != nullptr && plugin->api.appsink_available &&
                                session->frame_bridge_active
                            ? TRUE
                            : FALSE));
  fl_value_set_string_take(
      map, "hasVideoFrame",
      fl_value_new_bool(session->latest_frame.valid ? TRUE : FALSE));
  fl_value_set_string_take(
      map, "frameSerial",
      fl_value_new_int(static_cast<int64_t>(session->frame_serial)));
  fl_value_set_string_take(
      map, "bytesWritten",
      fl_value_new_int(static_cast<int64_t>(session->bytes_written)));
  fl_value_set_string_take(
      map, "chunks", fl_value_new_int(static_cast<int64_t>(session->chunks)));
  fl_value_set_string_take(map, "buffered", BufferedList(session));
  FlValue* source_buffers = fl_value_new_list();
  for (const auto& pair : session->source_buffers) {
    const SourceBufferEntry& sb = pair.second;
    FlValue* entry = fl_value_new_map();
    fl_value_set_string_take(entry, "id",
                             fl_value_new_int(static_cast<int64_t>(sb.id)));
    fl_value_set_string_take(entry, "mime",
                             fl_value_new_string(sb.mime.c_str()));
    fl_value_set_string_take(entry, "path", fl_value_new_string(""));
    fl_value_set_string_take(
        entry, "bytes",
        fl_value_new_int(static_cast<int64_t>(sb.bytes_written)));
    fl_value_set_string_take(
        entry, "chunks",
        fl_value_new_int(static_cast<int64_t>(sb.chunks)));
    fl_value_set_string_take(entry, "removed",
                             fl_value_new_bool(sb.removed ? TRUE : FALSE));
    fl_value_set_string_take(entry, "updating",
                             fl_value_new_bool(sb.updating ? TRUE : FALSE));
    fl_value_set_string_take(entry, "encrypted",
                             fl_value_new_bool(sb.encrypted ? TRUE : FALSE));
    fl_value_append_take(source_buffers, entry);
  }
  fl_value_set_string_take(map, "sourceBuffers", source_buffers);
  fl_value_set_string_take(
      map, "ended",
      fl_value_new_bool((session->ready_state == "ended" || session->ended)
                            ? TRUE
                            : FALSE));
  fl_value_set_string_take(
      map, "closed",
      fl_value_new_bool((session->closed || session->ready_state == "closed")
                            ? TRUE
                            : FALSE));
  fl_value_set_string_take(
      map, "state", fl_value_new_string(session->playback_state.c_str()));
  fl_value_set_string_take(
      map, "playbackState",
      fl_value_new_string(session->playback_state.c_str()));
  fl_value_set_string_take(map, "playing",
                           fl_value_new_bool(session->playing ? TRUE : FALSE));
  fl_value_set_string_take(map, "positionMs",
                           fl_value_new_float(session->position_ms));
  fl_value_set_string_take(map, "tempPath", fl_value_new_string(""));
  fl_value_set_string_take(
      map, "pipelineState",
      fl_value_new_string(session->pipeline != nullptr
                              ? session->pipeline_state.c_str()
                              : "unavailable"));
  fl_value_set_string_take(
      map, "playbackAvailable",
      fl_value_new_bool(plugin != nullptr &&
                                plugin->api.gstreamer_playback_ready
                            ? TRUE
                            : FALSE));
  fl_value_set_string_take(
      map, "gstreamerDecryptor", fl_value_new_bool(FALSE));
  fl_value_set_string_take(
      map, "ffmpegExternalKeys",
      fl_value_new_bool(plugin != nullptr &&
                                plugin->api.ffmpeg_external_available
                            ? TRUE
                            : FALSE));
  if (!session->playback_error.empty()) {
    fl_value_set_string_take(
        map, "playbackError",
        fl_value_new_string(session->playback_error.c_str()));
  }
  return map;
}

SessionEntry* FindSession(MsePlugin* plugin, FlValue* args,
                          std::string* session_id) {
  std::string id = Trim(FieldString(args, "sessionId"));
  if (id.empty()) id = Trim(FieldString(args, "session_id"));
  if (session_id != nullptr) *session_id = id;
  if (plugin == nullptr || id.empty()) return nullptr;
  auto it = plugin->sessions.find(id);
  if (it == plugin->sessions.end()) return nullptr;
  return it->second.get();
}

void RespondSessionLookupError(FlMethodCall* method_call,
                               const std::string& session_id,
                               SessionEntry* session) {
  if (session_id.empty()) {
    RespondError(method_call, "INVALID_ARGS", "Missing sessionId");
  } else if (session == nullptr) {
    RespondError(method_call, "NO_SESSION",
                 "No MSE session '" + session_id + "'");
  }
}

void HandleCreateSession(MsePlugin* plugin, FlValue* args,
                         FlMethodCall* method_call) {
  std::string mime = Trim(FieldString(args, "mime"));
  if (mime.empty()) mime = "video/mp4";
  std::string mime_error;
  if (!ValidateMime(mime, &mime_error)) {
    RespondError(method_call, "INVALID_MIME", mime_error);
    return;
  }
  std::string session_id = Trim(FieldString(args, "sessionId"));
  if (session_id.empty()) session_id = Trim(FieldString(args, "session_id"));
  if (!session_id.empty() && !ValidSessionId(session_id)) {
    RespondError(method_call, "INVALID_ARGS",
                 "Invalid sessionId (expected 1..64 chars of [A-Za-z0-9_-])");
    return;
  }
  if (session_id.empty()) {
    session_id = "mse-linux-" + std::to_string(plugin->next_session_id++);
  }
  auto existing = plugin->sessions.find(session_id);
  if (existing == plugin->sessions.end() &&
      plugin->sessions.size() >= kMaxSessions) {
    RespondError(method_call, "SESSION_LIMIT",
                 "At most " + std::to_string(kMaxSessions) +
                     " concurrent MSE sessions are supported");
    return;
  }
  if (existing != plugin->sessions.end()) {
    CloseSessionResources(plugin, existing->second.get());
    plugin->sessions.erase(existing);
  }
  std::string temp_error;
  if (!EnsureTempDir(plugin, &temp_error)) {
    RespondError(method_call, "IO_ERROR", temp_error);
    return;
  }
  std::string container = ContainerOf(mime);
  bool webm = container == "video/webm" || container == "audio/webm";
  std::string path;
  int fd = -1;
  for (int attempt = 0; attempt < 8; attempt++) {
    std::string filename =
        "session-" + session_id + "-" + std::to_string(getpid()) + "-" +
        std::to_string(plugin->temp_counter++) + (webm ? ".webm" : ".mp4");
    path = plugin->temp_dir + "/" + filename;
    fd = open(path.c_str(), O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd >= 0 || errno != EEXIST) break;
  }
  if (fd < 0) {
    RespondError(method_call, "IO_ERROR",
                 "Failed to create session temp file (errno " +
                     std::to_string(errno) + ")");
    return;
  }
  auto entry = std::unique_ptr<SessionEntry>(new SessionEntry());
  entry->session_id = session_id;
  entry->mime = mime;
  entry->temp_path = path;
  entry->temp_fd = fd;
  entry->ready_state = "open";
  entry->playback_state = "idle";
  SessionEntry* entry_ptr = entry.get();
  plugin->sessions[session_id] = std::move(entry);

  FlValue* event_extra = fl_value_new_map();
  fl_value_set_string_take(event_extra, "readyState",
                           fl_value_new_string("open"));
  fl_value_set_string_take(event_extra, "mime",
                           fl_value_new_string(mime.c_str()));
  EmitMseEvent(plugin, "sourceopen", session_id, event_extra);

  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(response, "ok", fl_value_new_bool(TRUE));
  fl_value_set_string_take(
      response, "sessionId",
      fl_value_new_string(entry_ptr->session_id.c_str()));
  fl_value_set_string_take(response, "mime",
                           fl_value_new_string(entry_ptr->mime.c_str()));
  fl_value_set_string_take(response, "state", fl_value_new_string("open"));
  fl_value_set_string_take(response, "readyState",
                           fl_value_new_string("open"));
  fl_value_set_string_take(response, "backend",
                           fl_value_new_string(kBackendName));
  fl_value_set_string_take(
      response, "playbackAvailable",
      fl_value_new_bool(plugin->api.gstreamer_playback_ready ? TRUE : FALSE));
  fl_value_set_string_take(
      response, "ffmpegExternalKeys",
      fl_value_new_bool(plugin->api.ffmpeg_external_available ? TRUE : FALSE));
  RespondSuccess(method_call, response);
}

void HandleCreateSourceBuffer(MsePlugin* plugin, FlValue* args,
                              FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  if (session->closed) {
    RespondError(method_call, "SESSION_CLOSED", "MSE session is closed");
    return;
  }
  std::string mime = Trim(FieldString(args, "mime"));
  std::string mime_error;
  if (!ValidateMime(mime, &mime_error)) {
    RespondError(method_call, "INVALID_MIME", mime_error);
    return;
  }
  if (session->source_buffers.size() >= kMaxSourceBuffers) {
    RespondError(method_call, "SOURCE_BUFFER_LIMIT",
                 "At most " + std::to_string(kMaxSourceBuffers) +
                     " SourceBuffers per session are supported");
    return;
  }
  long long requested = FieldInt(args, "sourceBufferId",
                                 FieldInt(args, "sbId", 0));
  int sb_id = static_cast<int>(requested);
  if (sb_id <= 0) {
    sb_id = 1;
    for (const auto& pair : session->source_buffers) {
      if (pair.first >= sb_id) sb_id = pair.first + 1;
    }
  }
  if (sb_id <= 0 || sb_id > 1024) {
    RespondError(method_call, "INVALID_ARGS", "Invalid sourceBufferId");
    return;
  }
  if (session->source_buffers.find(sb_id) != session->source_buffers.end()) {
    RespondError(method_call, "INVALID_ARGS",
                 "SourceBuffer " + std::to_string(sb_id) + " already exists");
    return;
  }
  bool encrypted = FieldBool(args, "encrypted", false);
  SourceBufferEntry sb;
  sb.id = sb_id;
  sb.mime = mime;
  sb.encrypted = encrypted;
  session->source_buffers[sb_id] = sb;
  if (encrypted) session->encrypted = true;

  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(response, "ok", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "sessionId",
                           fl_value_new_string(session_id.c_str()));
  fl_value_set_string_take(
      response, "sourceBufferId",
      fl_value_new_int(static_cast<int64_t>(sb_id)));
  fl_value_set_string_take(response, "sbId",
                           fl_value_new_int(static_cast<int64_t>(sb_id)));
  fl_value_set_string_take(response, "mime",
                           fl_value_new_string(mime.c_str()));
  fl_value_set_string_take(response, "encrypted",
                           fl_value_new_bool(encrypted ? TRUE : FALSE));
  RespondSuccess(method_call, response);
}

void HandleAppendBuffer(MsePlugin* plugin, FlValue* args,
                        FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  if (session->closed) {
    RespondError(method_call, "SESSION_CLOSED", "MSE session is closed");
    return;
  }
  long long sb_id64 = FieldInt(args, "sourceBufferId",
                               FieldInt(args, "sbId", 0));
  if (sb_id64 <= 0) {
    RespondError(method_call, "INVALID_ARGS",
                 "Missing or invalid sourceBufferId");
    return;
  }
  int sb_id = static_cast<int>(sb_id64);
  auto sb_it = session->source_buffers.find(sb_id);
  if (sb_it == session->source_buffers.end()) {
    RespondError(method_call, "NO_SOURCE_BUFFER",
                 "No SourceBuffer " + std::to_string(sb_id) +
                     " in session '" + session_id + "'");
    return;
  }
  SourceBufferEntry& sb = sb_it->second;
  std::vector<uint8_t> data;
  std::string parse_error;
  if (!ParseBytes(args, &data, &parse_error)) {
    std::string code =
        parse_error == "Payload too large"
            ? "PAYLOAD_TOO_LARGE"
            : (parse_error.find("requires") != std::string::npos
                   ? "INVALID_ARGS"
                   : "INVALID_DATA");
    RespondError(method_call, code.c_str(), parse_error);
    return;
  }
  if (data.empty()) {
    RespondError(method_call, "INVALID_DATA", "appendBuffer payload is empty");
    return;
  }
  if (data.size() > kMaxAppendBytes) {
    RespondError(method_call, "PAYLOAD_TOO_LARGE",
                 "appendBuffer payload " + std::to_string(data.size()) +
                     " bytes exceeds cap " + std::to_string(kMaxAppendBytes));
    return;
  }
  if (session->bytes_written + data.size() > kMaxSessionBytes) {
    RespondError(method_call, "SESSION_BYTES_EXCEEDED",
                 "Session bytes exceed cap " +
                     std::to_string(kMaxSessionBytes));
    return;
  }
  std::string mime_override = Trim(FieldString(args, "mime"));
  if (!mime_override.empty()) {
    std::string override_error;
    if (!ValidateMime(mime_override, &override_error)) {
      RespondError(method_call, "INVALID_MIME", override_error);
      return;
    }
    if (ContainerOf(mime_override) != ContainerOf(sb.mime)) {
      RespondError(method_call, "INVALID_MIME",
                   "appendBuffer mime '" + mime_override +
                       "' does not match SourceBuffer '" + sb.mime + "'");
      return;
    }
  }
  if (session->temp_fd < 0) {
    RespondError(method_call, "IO_ERROR", "MSE session temp file is closed");
    return;
  }
  sb.updating = true;
  std::string io_error;
  if (!WriteAll(session->temp_fd, data.data(), data.size(), &io_error)) {
    sb.updating = false;
    RespondError(method_call, "IO_ERROR", io_error);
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

  FlValue* event_extra = fl_value_new_map();
  fl_value_set_string_take(
      event_extra, "sourceBufferId",
      fl_value_new_int(static_cast<int64_t>(sb_id)));
  fl_value_set_string_take(
      event_extra, "bytesWritten",
      fl_value_new_int(static_cast<int64_t>(sb.bytes_written)));
  fl_value_set_string_take(
      event_extra, "sessionBytesWritten",
      fl_value_new_int(static_cast<int64_t>(session->bytes_written)));
  fl_value_set_string_take(
      event_extra, "chunks",
      fl_value_new_int(static_cast<int64_t>(session->chunks)));
  fl_value_set_string_take(
      event_extra, "readyState",
      fl_value_new_string(session->ready_state.c_str()));
  fl_value_set_string_take(event_extra, "durationMs",
                           fl_value_new_float(session->duration_ms));
  EmitMseEvent(plugin, "updateend", session_id, event_extra);

  FlValue* response = StateMap(plugin, session, true);
  fl_value_set_string_take(
      response, "sourceBufferId",
      fl_value_new_int(static_cast<int64_t>(sb_id)));
  fl_value_set_string_take(
      response, "bytesWritten",
      fl_value_new_int(static_cast<int64_t>(sb.bytes_written)));
  fl_value_set_string_take(
      response, "chunks",
      fl_value_new_int(static_cast<int64_t>(session->chunks)));
  RespondSuccess(method_call, response);
}

void HandleAddKey(MsePlugin* plugin, FlValue* args,
                  FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  if (session->closed) {
    RespondError(method_call, "SESSION_CLOSED", "MSE session is closed");
    return;
  }
  std::string kid_hex;
  std::string key_hex;
  std::string error;
  std::string kid_raw = FieldString(args, "keyIdHex");
  if (kid_raw.empty()) kid_raw = FieldString(args, "kidHex");
  if (!NormalizeHex(kid_raw, {16}, &kid_hex, &error, "keyIdHex") ||
      !NormalizeHex(FieldString(args, "keyHex"), {16}, &key_hex, &error,
                    "keyHex")) {
    RespondError(method_call, "INVALID_ARGS", error);
    return;
  }
  std::string iv_raw = Trim(FieldString(args, "ivHex"));
  std::string iv_hex;
  bool has_iv = false;
  if (!iv_raw.empty()) {
    if (!NormalizeHex(iv_raw, {8, 16}, &iv_hex, &error, "ivHex")) {
      RespondError(method_call, "INVALID_ARGS", error);
      return;
    }
    has_iv = true;
  }
  KeyEntry entry;
  entry.key_hex = key_hex;
  entry.iv_hex = iv_hex;
  entry.has_iv = has_iv;
  session->keys[kid_hex] = entry;
  session->encrypted = true;
  session->key_count = static_cast<int>(session->keys.size());

  FlValue* extra = fl_value_new_map();
  fl_value_set_string_take(extra, "encrypted", fl_value_new_bool(TRUE));
  fl_value_set_string_take(
      extra, "keyCount",
      fl_value_new_int(static_cast<int64_t>(session->keys.size())));
  EmitMseEvent(plugin, "stateChanged", session_id, extra);

  // Keys are validated and stored per session, but no GStreamer CDM decryptor
  // is bundled: return an explicit FFmpeg external-key fallback signal rather
  // than claiming content decryption succeeded. Key material is never logged.
  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(response, "ok", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "stored", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "injected", fl_value_new_bool(FALSE));
  fl_value_set_string_take(response, "encrypted", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "decrypted", fl_value_new_bool(FALSE));
  fl_value_set_string_take(response, "decryptorAvailable",
                           fl_value_new_bool(FALSE));
  fl_value_set_string_take(
      response, "keyCount",
      fl_value_new_int(static_cast<int64_t>(session->keys.size())));
  fl_value_set_string_take(response, "fallback",
                           fl_value_new_string("ffmpeg_external_keys"));
  fl_value_set_string_take(
      response, "ffmpegExternalKeys",
      fl_value_new_bool(plugin->api.ffmpeg_external_available ? TRUE : FALSE));
  fl_value_set_string_take(response, "externalKeyFallback",
                           fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "fallbackAvailable",
                           fl_value_new_bool(TRUE));
  fl_value_set_string_take(
      response, "reason",
      fl_value_new_string(
          "GStreamer CDM decryptor unavailable; parsed key stored for "
          "FFmpeg external-key MSE fallback"));
  fl_value_set_string_take(
      response, "message",
      fl_value_new_string(
          "Linux GStreamer MSE cannot decrypt content keys directly; use the "
          "FFmpeg external-key MSE fallback"));
  RespondSuccess(method_call, response);
}

void HandleRemoveRange(MsePlugin* plugin, FlValue* args,
                       FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  if (session->closed) {
    RespondError(method_call, "SESSION_CLOSED", "MSE session is closed");
    return;
  }
  double start_sec =
      FieldDouble(args, "startSec", FieldDouble(args, "start", NAN));
  double end_sec = FieldDouble(args, "endSec", FieldDouble(args, "end", NAN));
  if (!std::isfinite(start_sec) || !std::isfinite(end_sec) || start_sec < 0.0 ||
      end_sec <= start_sec) {
    RespondError(method_call, "INVALID_ARGS",
                 "removeRange requires finite 0 <= startSec < endSec");
    return;
  }
  long long sb_id = FieldInt(args, "sourceBufferId", FieldInt(args, "sbId", 0));
  if (sb_id > 0 &&
      session->source_buffers.find(static_cast<int>(sb_id)) ==
          session->source_buffers.end()) {
    RespondError(method_call, "NO_SOURCE_BUFFER",
                 "No SourceBuffer " + std::to_string(sb_id) +
                     " in session '" + session_id + "'");
    return;
  }
  std::vector<std::pair<double, double>> remaining;
  for (const auto& range : session->buffered) {
    if (end_sec <= range.first || start_sec >= range.second) {
      remaining.push_back(range);
    } else {
      if (start_sec > range.first) remaining.emplace_back(range.first, start_sec);
      if (end_sec < range.second) remaining.emplace_back(end_sec, range.second);
    }
  }
  session->buffered = remaining;
  for (auto& pair : session->source_buffers) {
    if (sb_id <= 0 || pair.first == static_cast<int>(sb_id)) {
      pair.second.removed = true;
    }
  }
  FlValue* extra = fl_value_new_map();
  fl_value_set_string_take(extra, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  EmitMseEvent(plugin, "stateChanged", session_id, extra);
  RespondSuccess(method_call, StateMap(plugin, session, true));
}

void HandleSetDuration(MsePlugin* plugin, FlValue* args,
                       FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  if (session->closed) {
    RespondError(method_call, "SESSION_CLOSED", "MSE session is closed");
    return;
  }
  double seconds = NAN;
  if (LookupField(args, "duration") != nullptr) {
    seconds = FieldDouble(args, "duration", seconds);
  } else if (LookupField(args, "durationSeconds") != nullptr) {
    seconds = FieldDouble(args, "durationSeconds", seconds);
  } else if (LookupField(args, "durationMs") != nullptr) {
    seconds = FieldDouble(args, "durationMs", seconds) / 1000.0;
  }
  if (!std::isfinite(seconds) || seconds < 0.0 ||
      seconds > kMaxDurationSeconds) {
    RespondError(method_call, "INVALID_ARGS",
                 "duration must be finite and in [0, 86400] seconds");
    return;
  }
  session->duration_ms = seconds * 1000.0;
  UpdateBuffered(session);
  FlValue* extra = fl_value_new_map();
  fl_value_set_string_take(extra, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  fl_value_set_string_take(extra, "durationMs",
                           fl_value_new_float(session->duration_ms));
  EmitMseEvent(plugin, "stateChanged", session_id, extra);
  RespondSuccess(method_call, StateMap(plugin, session, true));
}

void HandleEndOfStream(MsePlugin* plugin, FlValue* args,
                       FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  if (session->closed) {
    RespondError(method_call, "SESSION_CLOSED", "MSE session is closed");
    return;
  }
  std::string error_text = Trim(FieldString(args, "error"));
  if (!error_text.empty()) {
    session->error = error_text;
    session->ready_state = "error";
    session->playback_state = "error";
    session->playing = false;
    session->want_playing = false;
    FlValue* extra = fl_value_new_map();
    fl_value_set_string_take(extra, "code",
                             fl_value_new_string("END_OF_STREAM_ERROR"));
    fl_value_set_string_take(extra, "message",
                             fl_value_new_string(error_text.c_str()));
    fl_value_set_string_take(extra, "readyState",
                             fl_value_new_string("error"));
    EmitMseEvent(plugin, "error", session_id, extra);
  } else {
    session->ended = true;
    if (session->ready_state != "closed") session->ready_state = "ended";
    FlValue* extra = fl_value_new_map();
    fl_value_set_string_take(extra, "readyState",
                             fl_value_new_string(session->ready_state.c_str()));
    fl_value_set_string_take(extra, "durationMs",
                             fl_value_new_float(session->duration_ms));
    EmitMseEvent(plugin, "stateChanged", session_id, extra);
  }
  RespondSuccess(method_call, StateMap(plugin, session, true));
}

void HandlePlay(MsePlugin* plugin, FlValue* args,
                FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  if (session->closed) {
    RespondError(method_call, "SESSION_CLOSED", "MSE session is closed");
    return;
  }
  std::string playback_error;
  if (!SetPipelineState(plugin, session, 3, &playback_error)) {
    session->want_playing = false;
    session->playing = false;
    session->playback_state = "unavailable";
    session->playback_error = playback_error;
    FlValue* details = FallbackDetails(plugin->api, "play");
    fl_value_set_string_take(
        details, "reason",
        fl_value_new_string(playback_error.c_str()));
    RespondError(method_call, "UNAVAILABLE", playback_error, details);
    return;
  }
  session->want_playing = true;
  session->playing = true;
  session->playback_state = "playing";
  session->ended = false;
  session->eos_emitted = false;
  session->bus_error_reported = false;
  session->last_position_event_us = 0;
  if (session->ready_state == "ended") session->ready_state = "open";
  RefreshPlaybackMetrics(plugin, session);
  FlValue* extra = fl_value_new_map();
  fl_value_set_string_take(extra, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  fl_value_set_string_take(extra, "playing", fl_value_new_bool(TRUE));
  fl_value_set_string_take(extra, "positionMs",
                           fl_value_new_float(session->position_ms));
  fl_value_set_string_take(extra, "durationMs",
                           fl_value_new_float(session->duration_ms));
  EmitMseEvent(plugin, "stateChanged", session_id, extra);

  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(response, "ok", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "backend",
                           fl_value_new_string(kBackendName));
  fl_value_set_string_take(response, "sessionId",
                           fl_value_new_string(session_id.c_str()));
  fl_value_set_string_take(response, "playing", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "playbackState",
                           fl_value_new_string("playing"));
  fl_value_set_string_take(response, "state", fl_value_new_string("playing"));
  fl_value_set_string_take(response, "positionMs",
                           fl_value_new_float(session->position_ms));
  fl_value_set_string_take(response, "durationMs",
                           fl_value_new_float(session->duration_ms));
  fl_value_set_string_take(response, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  fl_value_set_string_take(
      response, "pipelineState",
      fl_value_new_string(session->pipeline_state.c_str()));
  fl_value_set_string_take(response, "playbackAvailable",
                           fl_value_new_bool(TRUE));
  RespondSuccess(method_call, response);
}

void HandlePause(MsePlugin* plugin, FlValue* args,
                 FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  if (session->closed) {
    RespondError(method_call, "SESSION_CLOSED", "MSE session is closed");
    return;
  }
  session->want_playing = false;
  session->playing = false;
  if (session->pipeline != nullptr) {
    std::string pause_error;
    if (!SetPipelineState(plugin, session, 2, &pause_error)) {
      session->playback_error = pause_error;
    } else {
      RefreshPlaybackMetrics(plugin, session);
    }
  }
  if (session->playback_state != "error") {
    session->playback_state = "paused";
  }
  FlValue* extra = fl_value_new_map();
  fl_value_set_string_take(extra, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  fl_value_set_string_take(extra, "playing", fl_value_new_bool(FALSE));
  fl_value_set_string_take(extra, "positionMs",
                           fl_value_new_float(session->position_ms));
  EmitMseEvent(plugin, "stateChanged", session_id, extra);

  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(response, "ok", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "backend",
                           fl_value_new_string(kBackendName));
  fl_value_set_string_take(response, "sessionId",
                           fl_value_new_string(session_id.c_str()));
  fl_value_set_string_take(response, "playing", fl_value_new_bool(FALSE));
  fl_value_set_string_take(
      response, "playbackState",
      fl_value_new_string(session->playback_state.c_str()));
  fl_value_set_string_take(
      response, "state",
      fl_value_new_string(session->playback_state.c_str()));
  fl_value_set_string_take(response, "positionMs",
                           fl_value_new_float(session->position_ms));
  fl_value_set_string_take(response, "durationMs",
                           fl_value_new_float(session->duration_ms));
  fl_value_set_string_take(response, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  RespondSuccess(method_call, response);
}

void HandleSeek(MsePlugin* plugin, FlValue* args,
                FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  if (session->closed) {
    RespondError(method_call, "SESSION_CLOSED", "MSE session is closed");
    return;
  }
  double ms = NAN;
  if (LookupField(args, "positionMs") != nullptr) {
    ms = FieldDouble(args, "positionMs", ms);
  } else if (LookupField(args, "seekMs") != nullptr) {
    ms = FieldDouble(args, "seekMs", ms);
  } else if (LookupField(args, "positionSeconds") != nullptr) {
    ms = FieldDouble(args, "positionSeconds", ms) * 1000.0;
  }
  if (!std::isfinite(ms) || ms < 0.0) {
    RespondError(method_call, "INVALID_ARGS",
                 "seek requires a finite non-negative positionMs");
    return;
  }
  if (session->duration_ms > 0.0 && ms > session->duration_ms) {
    ms = session->duration_ms;
  }
  session->position_ms = ms;
  session->last_position_event_us = g_get_monotonic_time();
  bool seek_applied = false;
  if (session->pipeline != nullptr &&
      plugin->api.gst_element_seek_simple != nullptr) {
    int64_t target_ns = static_cast<int64_t>(ms * 1000000.0);
    // GstFormat 3 == GST_FORMAT_TIME; flags FLUSH (1) | ACCURATE (2).
    seek_applied = plugin->api.gst_element_seek_simple(
                       session->pipeline, 3, 3, target_ns) != 0;
    if (!seek_applied) {
      session->playback_error = "GStreamer seek_simple failed";
    } else {
      session->playback_error.clear();
      RefreshPlaybackMetrics(plugin, session);
      // Preserve the requested seek position when immediate querying reports
      // no progress yet; later getPosition probes report actual GStreamer time.
      if (session->position_ms <= 0.0 && ms > 0.0) session->position_ms = ms;
    }
  }
  FlValue* extra = fl_value_new_map();
  fl_value_set_string_take(extra, "positionMs",
                           fl_value_new_float(session->position_ms));
  fl_value_set_string_take(extra, "durationMs",
                           fl_value_new_float(session->duration_ms));
  fl_value_set_string_take(extra, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  EmitMseEvent(plugin, "position", session_id, extra);

  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(response, "ok", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "backend",
                           fl_value_new_string(kBackendName));
  fl_value_set_string_take(response, "sessionId",
                           fl_value_new_string(session_id.c_str()));
  fl_value_set_string_take(response, "positionMs",
                           fl_value_new_float(session->position_ms));
  fl_value_set_string_take(response, "durationMs",
                           fl_value_new_float(session->duration_ms));
  fl_value_set_string_take(response, "playing",
                           fl_value_new_bool(session->playing ? TRUE : FALSE));
  fl_value_set_string_take(
      response, "playbackState",
      fl_value_new_string(session->playback_state.c_str()));
  fl_value_set_string_take(
      response, "state",
      fl_value_new_string(session->playback_state.c_str()));
  fl_value_set_string_take(response, "seekApplied",
                           fl_value_new_bool(seek_applied ? TRUE : FALSE));
  fl_value_set_string_take(
      response, "playbackAvailable",
      fl_value_new_bool(session->pipeline != nullptr ? TRUE : FALSE));
  RespondSuccess(method_call, response);
}

void HandleGetPosition(MsePlugin* plugin, FlValue* args,
                       FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  RefreshPlaybackMetrics(plugin, session);
  FlValue* extra = fl_value_new_map();
  fl_value_set_string_take(extra, "positionMs",
                           fl_value_new_float(session->position_ms));
  fl_value_set_string_take(extra, "durationMs",
                           fl_value_new_float(session->duration_ms));
  fl_value_set_string_take(extra, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  fl_value_set_string_take(
      extra, "state",
      fl_value_new_string(session->playback_state.c_str()));
  EmitMseEvent(plugin, "position", session_id, extra);

  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(response, "ok", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "backend",
                           fl_value_new_string(kBackendName));
  fl_value_set_string_take(response, "sessionId",
                           fl_value_new_string(session_id.c_str()));
  fl_value_set_string_take(response, "positionMs",
                           fl_value_new_float(session->position_ms));
  fl_value_set_string_take(response, "durationMs",
                           fl_value_new_float(session->duration_ms));
  fl_value_set_string_take(response, "playing",
                           fl_value_new_bool(session->playing ? TRUE : FALSE));
  fl_value_set_string_take(
      response, "state",
      fl_value_new_string(session->playback_state.c_str()));
  fl_value_set_string_take(
      response, "playbackState",
      fl_value_new_string(session->playback_state.c_str()));
  fl_value_set_string_take(response, "readyState",
                           fl_value_new_string(session->ready_state.c_str()));
  fl_value_set_string_take(
      response, "pipelineState",
      fl_value_new_string(session->pipeline != nullptr
                              ? session->pipeline_state.c_str()
                              : "unavailable"));
  fl_value_set_string_take(
      response, "playbackAvailable",
      fl_value_new_bool(plugin->api.gstreamer_playback_ready ? TRUE : FALSE));
  RespondSuccess(method_call, response);
}

void HandleGetState(MsePlugin* plugin, FlValue* args,
                    FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  RefreshPlaybackMetrics(plugin, session);
  RespondSuccess(method_call, StateMap(plugin, session, true));
}

void HandleCloseSession(MsePlugin* plugin, FlValue* args,
                        FlMethodCall* method_call) {
  std::string session_id = Trim(FieldString(args, "sessionId"));
  if (session_id.empty()) session_id = Trim(FieldString(args, "session_id"));
  if (session_id.empty()) {
    RespondError(method_call, "INVALID_ARGS", "Missing sessionId");
    return;
  }
  if (!ValidSessionId(session_id)) {
    RespondError(method_call,
                 "INVALID_ARGS",
                 "Invalid sessionId (expected 1..64 chars of [A-Za-z0-9_-])");
    return;
  }
  bool closed = false;
  auto it = plugin->sessions.find(session_id);
  if (it != plugin->sessions.end()) {
    CloseSessionResources(plugin, it->second.get());
    plugin->sessions.erase(it);
    closed = true;
    FlValue* extra = fl_value_new_map();
    fl_value_set_string_take(extra, "readyState",
                             fl_value_new_string("closed"));
    fl_value_set_string_take(extra, "closed", fl_value_new_bool(TRUE));
    EmitMseEvent(plugin, "stateChanged", session_id, extra);
  }
  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(response, "ok", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "sessionId",
                           fl_value_new_string(session_id.c_str()));
  fl_value_set_string_take(response, "closed",
                           fl_value_new_bool(closed ? TRUE : FALSE));
  RespondSuccess(method_call, response);
}

void HandleRelease(MsePlugin* plugin, FlMethodCall* method_call) {
  size_t released = plugin->sessions.size();
  for (auto& pair : plugin->sessions) {
    CloseSessionResources(plugin, pair.second.get());
  }
  plugin->sessions.clear();
  CleanupTempDirIfEmpty(plugin);
  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(response, "ok", fl_value_new_bool(TRUE));
  fl_value_set_string_take(
      response, "released",
      fl_value_new_int(static_cast<int64_t>(released)));
  RespondSuccess(method_call, response);
}

void HandleTakeVideoFrame(MsePlugin* plugin, FlValue* args,
                          FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  if (session->closed) {
    RespondError(method_call, "SESSION_CLOSED", "MSE session is closed");
    return;
  }
  const bool consume = FieldBool(args, "consume", true);
  if (session->video_sink != nullptr &&
      plugin->api.appsink_available) {
    PollVideoFrames(plugin, session);
  }
  const bool bridge_active =
      plugin->api.appsink_available && session->video_sink != nullptr &&
      session->frame_bridge_active;
  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(response, "ok", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "sessionId",
                           fl_value_new_string(session_id.c_str()));
  fl_value_set_string_take(response, "frameBridge",
                           fl_value_new_bool(bridge_active ? TRUE : FALSE));
  if (!bridge_active || !session->latest_frame.valid) {
    fl_value_set_string_take(response, "available", fl_value_new_bool(FALSE));
    fl_value_set_string_take(response, "hasFrame", fl_value_new_bool(FALSE));
    const char* reason =
        !plugin->api.appsink_available
            ? "GStreamer appsink symbols unavailable; frame bridge disabled"
            : (!bridge_active
                   ? "GStreamer appsink video sink is not attached to the "
                     "pipeline"
                   : "No decoded video frame available yet");
    fl_value_set_string_take(response, "reason",
                             fl_value_new_string(reason));
    RespondSuccess(method_call, response);
    return;
  }
  VideoFrameEntry frame = session->latest_frame;
  if (consume) session->latest_frame = VideoFrameEntry();
  if (frame.bytes.empty() || frame.bytes.size() > kMaxVideoFrameBytes) {
    fl_value_set_string_take(response, "available", fl_value_new_bool(FALSE));
    fl_value_set_string_take(response, "hasFrame", fl_value_new_bool(FALSE));
    fl_value_set_string_take(
        response, "reason",
        fl_value_new_string("Decoded frame exceeds bounded frame cap"));
    RespondSuccess(method_call, response);
    return;
  }
  std::string encoded;
  if (!Base64Encode(frame.bytes.data(), frame.bytes.size(), &encoded)) {
    fl_value_set_string_take(response, "available", fl_value_new_bool(FALSE));
    fl_value_set_string_take(response, "hasFrame", fl_value_new_bool(FALSE));
    fl_value_set_string_take(
        response, "reason", fl_value_new_string("Failed to encode video frame"));
    RespondSuccess(method_call, response);
    return;
  }
  fl_value_set_string_take(response, "available", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "hasFrame", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "width",
                           fl_value_new_int(static_cast<int64_t>(frame.width)));
  fl_value_set_string_take(
      response, "height",
      fl_value_new_int(static_cast<int64_t>(frame.height)));
  fl_value_set_string_take(response, "format",
                           fl_value_new_string(frame.format.c_str()));
  fl_value_set_string_take(
      response, "byteLength",
      fl_value_new_int(static_cast<int64_t>(frame.bytes.size())));
  fl_value_set_string_take(
      response, "bytesBase64",
      fl_value_new_string_sized(encoded.data(), encoded.size()));
  fl_value_set_string_take(
      response, "ptsMs",
      fl_value_new_float(static_cast<double>(frame.pts_ns) / 1000000.0));
  fl_value_set_string_take(
      response, "durationMs",
      fl_value_new_float(static_cast<double>(frame.duration_ns) / 1000000.0));
  fl_value_set_string_take(
      response, "frameSerial",
      fl_value_new_int(static_cast<int64_t>(frame.serial)));
  RespondSuccess(method_call, response);
}

void HandleSetVolume(MsePlugin* plugin, FlValue* args,
                     FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  if (session->closed) {
    RespondError(method_call, "SESSION_CLOSED", "MSE session is closed");
    return;
  }
  double volume = NAN;
  if (LookupField(args, "volume") != nullptr) {
    volume = FieldDouble(args, "volume", NAN);
  } else if (LookupField(args, "value") != nullptr) {
    volume = FieldDouble(args, "value", NAN);
  }
  if (!std::isfinite(volume) || volume < 0.0 || volume > 1.0) {
    RespondError(method_call, "INVALID_ARGS",
                 "volume must be finite and in [0, 1]");
    return;
  }
  session->volume = volume;
  if (session->pipeline != nullptr &&
      plugin->api.gstreamer_playback_ready) {
    g_object_set(session->pipeline, "volume",
                 static_cast<gdouble>(volume), nullptr);
  }
  RespondSuccess(method_call, StateMap(plugin, session, true));
}

void HandleMute(MsePlugin* plugin, FlValue* args, FlMethodCall* method_call) {
  std::string session_id;
  SessionEntry* session = FindSession(plugin, args, &session_id);
  if (session == nullptr) {
    RespondSessionLookupError(method_call, session_id, session);
    return;
  }
  if (session->closed) {
    RespondError(method_call, "SESSION_CLOSED", "MSE session is closed");
    return;
  }
  bool has_muted = LookupField(args, "muted") != nullptr ||
                   LookupField(args, "mute") != nullptr ||
                   LookupField(args, "value") != nullptr;
  if (!has_muted) {
    RespondError(method_call, "INVALID_ARGS",
                 "mute requires a boolean muted field");
    return;
  }
  bool muted = false;
  if (LookupField(args, "muted") != nullptr) {
    muted = FieldBool(args, "muted", false);
  } else if (LookupField(args, "mute") != nullptr) {
    muted = FieldBool(args, "mute", false);
  } else {
    muted = FieldBool(args, "value", false);
  }
  session->muted = muted;
  if (session->pipeline != nullptr &&
      plugin->api.gstreamer_playback_ready) {
    g_object_set(session->pipeline, "mute", muted ? TRUE : FALSE, nullptr);
  }
  RespondSuccess(method_call, StateMap(plugin, session, true));
}

void HandleMethodCall(FlMethodChannel* channel, FlMethodCall* method_call,
                      gpointer user_data) {
  (void)channel;
  MsePlugin* plugin = static_cast<MsePlugin*>(user_data);
  const gchar* method_name = fl_method_call_get_name(method_call);
  if (plugin == nullptr || method_name == nullptr) {
    fl_method_call_respond_not_implemented(method_call, nullptr);
    return;
  }
  std::lock_guard<std::mutex> lock(plugin->mutex);
  if (plugin->disposed) {
    RespondError(method_call, "DISPOSED", "MSE plugin is disposed");
    return;
  }
  const std::string method(method_name);
  FlValue* args = fl_method_call_get_args(method_call);
  long long protocol = FieldInt(args, "protocolVersion", kProtocolVersion);
  if (protocol != kProtocolVersion) {
    RespondError(method_call, "UNSUPPORTED",
                 "Unsupported protocolVersion " + std::to_string(protocol));
    return;
  }
  if (method == "probeCapabilities") {
    bool force = FieldBool(args, "forceRefresh", false);
    if (force && plugin->sessions.empty()) {
      UnloadGStreamerApi(&plugin->api);
      LoadGStreamerApi(&plugin->api);
    }
    RespondSuccess(method_call, BuildProbeCapabilities(plugin->api));
    return;
  }
  if (method == "release") {
    HandleRelease(plugin, method_call);
    return;
  }
  if (method == "createSession") {
    HandleCreateSession(plugin, args, method_call);
    return;
  }
  if (method == "createSourceBuffer") {
    HandleCreateSourceBuffer(plugin, args, method_call);
    return;
  }
  if (method == "appendBuffer") {
    HandleAppendBuffer(plugin, args, method_call);
    return;
  }
  if (method == "addKey") {
    HandleAddKey(plugin, args, method_call);
    return;
  }
  if (method == "removeRange") {
    HandleRemoveRange(plugin, args, method_call);
    return;
  }
  if (method == "setDuration") {
    HandleSetDuration(plugin, args, method_call);
    return;
  }
  if (method == "endOfStream") {
    HandleEndOfStream(plugin, args, method_call);
    return;
  }
  if (method == "play") {
    HandlePlay(plugin, args, method_call);
    return;
  }
  if (method == "pause") {
    HandlePause(plugin, args, method_call);
    return;
  }
  if (method == "seek") {
    HandleSeek(plugin, args, method_call);
    return;
  }
  if (method == "getPosition") {
    HandleGetPosition(plugin, args, method_call);
    return;
  }
  if (method == "getState") {
    HandleGetState(plugin, args, method_call);
    return;
  }
  if (method == "takeVideoFrame") {
    HandleTakeVideoFrame(plugin, args, method_call);
    return;
  }
  if (method == "setVolume") {
    HandleSetVolume(plugin, args, method_call);
    return;
  }
  if (method == "mute" || method == "setMuted") {
    HandleMute(plugin, args, method_call);
    return;
  }
  if (method == "closeSession") {
    HandleCloseSession(plugin, args, method_call);
    return;
  }
  fl_method_call_respond_not_implemented(method_call, nullptr);
}

}  // namespace

extern "C" MsePlugin* mse_plugin_new(FlBinaryMessenger* messenger) {
  if (messenger == nullptr) return nullptr;
  MsePlugin* plugin = new MsePlugin();
  plugin->messenger = messenger;
  LoadGStreamerApi(&plugin->api);
  plugin->codec = FL_METHOD_CODEC(fl_standard_method_codec_new());
  plugin->channel = fl_method_channel_new(messenger, kChannelName,
                                          plugin->codec);
  fl_method_channel_set_method_call_handler(plugin->channel, HandleMethodCall,
                                            plugin, nullptr);
  plugin->timer_source_id = g_timeout_add(kBusTimerIntervalMs, MseTimerTick,
                                          plugin);
  return plugin;
}

extern "C" void mse_plugin_dispose(MsePlugin* plugin) {
  if (plugin == nullptr) return;
  if (plugin->timer_source_id != 0) {
    g_source_remove(plugin->timer_source_id);
    plugin->timer_source_id = 0;
  }
  {
    std::lock_guard<std::mutex> lock(plugin->mutex);
    plugin->disposed = true;
    for (auto& pair : plugin->sessions) {
      CloseSessionResources(plugin, pair.second.get());
    }
    plugin->sessions.clear();
    CleanupTempDirIfEmpty(plugin);
  }
  if (plugin->channel != nullptr) {
    fl_method_channel_set_method_call_handler(plugin->channel, nullptr, nullptr,
                                              nullptr);
    g_object_unref(plugin->channel);
    plugin->channel = nullptr;
  }
  if (plugin->codec != nullptr) {
    g_object_unref(plugin->codec);
    plugin->codec = nullptr;
  }
  UnloadGStreamerApi(&plugin->api);
  delete plugin;
}
