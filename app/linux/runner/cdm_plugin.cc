#include "cdm_plugin.h"

#include <dlfcn.h>
#include <unistd.h>

#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <vector>

namespace {

constexpr char kChannelName[] = "rust_browser/cdm";
constexpr int kProtocolVersion = 1;

struct GStreamerApi {
  void* gst_handle = nullptr;
  void* avcodec_handle = nullptr;
  bool gstreamer_available = false;
  bool ffmpeg_available = false;
  bool gst_launch_found = false;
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
  static const char* const gst_names[] = {
      "libgstreamer-1.0.so.0",
      "libgstreamer-1.0.so",
  };
  void* gst_symbol = TryOpenLibrary(
      gst_names, sizeof(gst_names) / sizeof(gst_names[0]), "gst_init",
      &api->gst_handle);
  if (gst_symbol != nullptr && api->gst_handle != nullptr) {
    api->gstreamer_available = true;
    typedef const gchar* (*GstVersionStringFn)();
    GstVersionStringFn version_fn = nullptr;
    void* sym = dlsym(api->gst_handle, "gst_version_string");
    if (sym != nullptr) {
      std::memcpy(&version_fn, &sym, sizeof(sym));
      const gchar* version = version_fn != nullptr ? version_fn() : nullptr;
      if (version != nullptr) api->gst_version = version;
    }
  }
  static const char* const av_names[] = {
      "libavcodec.so.62", "libavcodec.so.61", "libavcodec.so.60",
      "libavcodec.so.59", "libavcodec.so.58", "libavcodec.so",
  };
  void* av_symbol = TryOpenLibrary(
      av_names, sizeof(av_names) / sizeof(av_names[0]), "avcodec_version",
      &api->avcodec_handle);
  if (av_symbol != nullptr && api->avcodec_handle != nullptr) {
    api->ffmpeg_available = true;
  }
  api->gst_launch_found = IsExecutableInPath("gst-launch-1.0");
}

void UnloadGStreamerApi(GStreamerApi* api) {
  if (api == nullptr) return;
  if (api->avcodec_handle != nullptr) {
    dlclose(api->avcodec_handle);
    api->avcodec_handle = nullptr;
  }
  if (api->gst_handle != nullptr) {
    dlclose(api->gst_handle);
    api->gst_handle = nullptr;
  }
  api->gstreamer_available = false;
  api->ffmpeg_available = false;
  api->gst_launch_found = false;
}

FlValue* LookupField(FlValue* map, const char* key) {
  if (map == nullptr || fl_value_get_type(map) != FL_VALUE_TYPE_MAP) {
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

void RespondSuccess(FlMethodCall* call, FlValue* value) {
  GError* error = nullptr;
  if (!fl_method_call_respond_success(call, value, &error)) {
    if (error != nullptr) {
      g_warning("Failed to send CDM success response: %s", error->message);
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
      g_warning("Failed to send CDM error response: %s", error->message);
      g_error_free(error);
    }
  }
  if (details != nullptr) {
    fl_value_unref(details);
  }
}

void EmitEvent(CdmPlugin* plugin, const char* method, FlValue* args);

FlValue* BuildFallbackDetails(const GStreamerApi& api) {
  FlValue* details = fl_value_new_map();
  fl_value_set_string_take(details, "fallback",
                           fl_value_new_string("ffmpeg_external_keys"));
  fl_value_set_string_take(details, "ffmpegExternalKeys",
                           fl_value_new_bool(api.ffmpeg_available ? TRUE : FALSE));
  fl_value_set_string_take(details, "externalKeyFallback",
                           fl_value_new_bool(api.ffmpeg_available ? TRUE : FALSE));
  fl_value_set_string_take(details, "gstreamerAvailable",
                           fl_value_new_bool(api.gstreamer_available ? TRUE : FALSE));
  fl_value_set_string_take(details, "gstreamerLaunch",
                           fl_value_new_bool(api.gst_launch_found ? TRUE : FALSE));
  fl_value_set_string_take(details, "mseChannel",
                           fl_value_new_string("rust_browser/mse"));
  fl_value_set_string_take(
      details, "gstreamerMse",
      fl_value_new_bool(api.gstreamer_available ? TRUE : FALSE));
  fl_value_set_string_take(
      details, "mseExternalKeyFallback",
      fl_value_new_bool(api.ffmpeg_available ? TRUE : FALSE));
  return details;
}

std::string BuildProbeNotes(const GStreamerApi& api) {
  std::string notes = "Linux native CDM unavailable: no bundled GStreamer CDM "
                      "decryptor/license plugin";
  if (api.gstreamer_available) {
    notes += "; GStreamer runtime loaded via dlopen";
    if (!api.gst_version.empty()) {
      notes += " (" + api.gst_version + ")";
    }
    notes +=
        "; GStreamer MSE plugin (rust_browser/mse) can attempt playbin "
        "playback of temp-file SourceBuffers";
  } else {
    notes += "; GStreamer runtime not found (libgstreamer-1.0.so.0)";
  }
  if (api.gst_launch_found) {
    notes += "; gst-launch-1.0 found on PATH";
  }
  if (api.ffmpeg_available) {
    notes +=
        "; FFmpeg libavcodec detected for external-key CDM/MSE fallback "
        "(ffmpeg_external_keys)";
  } else {
    notes += "; FFmpeg libavcodec not found";
  }
  return notes;
}

FlValue* BuildProbeCapabilities(const GStreamerApi& api) {
  const bool detected = api.gstreamer_available || api.ffmpeg_available;
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "protocolVersion",
                           fl_value_new_int(kProtocolVersion));
  fl_value_set_string_take(map, "platform", fl_value_new_string("linux"));
  fl_value_set_string_take(map, "backend",
                           fl_value_new_string("linux_gstreamer"));
  fl_value_set_string_take(map, "available", fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "platformDetected",
                           fl_value_new_bool(detected ? TRUE : FALSE));
  fl_value_set_string_take(map, "platformCdm", fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "supportsPlatformCdm",
                           fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "keySystems", fl_value_new_list());

  FlValue* systems = fl_value_new_map();
  for (const char* key_system :
       {"com.widevine.alpha", "com.microsoft.playready", "org.w3.clearkey"}) {
    FlValue* entry = fl_value_new_map();
    fl_value_set_string_take(entry, "available", fl_value_new_bool(FALSE));
    fl_value_set_string_take(
        entry, "reason",
        fl_value_new_string(
            "No platform CDM plugin/decryptor is bundled in the Linux runner"));
    fl_value_set_string_take(systems, key_system, entry);
  }
  fl_value_set_string_take(map, "systems", systems);

  fl_value_set_string_take(map, "supportsExternalKeys",
                           fl_value_new_bool(api.ffmpeg_available ? TRUE : FALSE));
  fl_value_set_string_take(
      map, "externalKeyFallback",
      fl_value_new_bool(api.ffmpeg_available ? TRUE : FALSE));
  fl_value_set_string_take(
      map, "supportsEncryptedMse",
      fl_value_new_bool(api.ffmpeg_available ? TRUE : FALSE));
  fl_value_set_string_take(
      map, "gstreamerAvailable",
      fl_value_new_bool(api.gstreamer_available ? TRUE : FALSE));
  fl_value_set_string_take(
      map, "gstreamerLaunch",
      fl_value_new_bool(api.gst_launch_found ? TRUE : FALSE));
  fl_value_set_string_take(
      map, "ffmpegAvailable",
      fl_value_new_bool(api.ffmpeg_available ? TRUE : FALSE));
  fl_value_set_string_take(
      map, "ffmpegExternalKeys",
      fl_value_new_bool(api.ffmpeg_available ? TRUE : FALSE));
  fl_value_set_string_take(map, "gstreamerDecryptor",
                           fl_value_new_bool(FALSE));
  fl_value_set_string_take(
      map, "gstreamerMse",
      fl_value_new_bool(api.gstreamer_available ? TRUE : FALSE));
  fl_value_set_string_take(map, "mseChannel",
                           fl_value_new_string("rust_browser/mse"));
  fl_value_set_string_take(
      map, "gstreamerMseBackend",
      fl_value_new_string(api.gstreamer_available ? "linux_gstreamer"
                                                  : "unavailable"));
  fl_value_set_string_take(
      map, "mseExternalKeyFallback",
      fl_value_new_bool(api.ffmpeg_available ? TRUE : FALSE));
  if (!api.gst_version.empty()) {
    fl_value_set_string_take(map, "runtimeVersion",
                             fl_value_new_string(api.gst_version.c_str()));
  }
  std::string notes = BuildProbeNotes(api);
  fl_value_set_string_take(map, "notes", fl_value_new_string(notes.c_str()));
  fl_value_set_string_take(map, "reason", fl_value_new_string(notes.c_str()));
  return map;
}

void RespondUnsupportedSession(FlMethodCall* method_call,
                               const GStreamerApi& api,
                               const std::string& operation) {
  FlValue* details = BuildFallbackDetails(api);
  fl_value_set_string_take(details, "operation",
                           fl_value_new_string(operation.c_str()));
  std::string message =
      "Linux native CDM " + operation +
      " is unsupported: no bundled GStreamer CDM session/decryptor plugin; " +
      BuildProbeNotes(api);
  RespondError(method_call, "UNSUPPORTED", message, details);
}

}  // namespace

struct _CdmPlugin {
  FlBinaryMessenger* messenger = nullptr;
  FlMethodCodec* codec = nullptr;
  FlMethodChannel* channel = nullptr;
  GStreamerApi api;
  std::map<std::string, std::string> sessions;
  bool disposed = false;
};

namespace {

void EmitEvent(CdmPlugin* plugin, const char* method, FlValue* args) {
  if (plugin == nullptr || plugin->channel == nullptr || plugin->disposed) {
    if (args != nullptr) fl_value_unref(args);
    return;
  }
  fl_method_channel_invoke_method(plugin->channel, method, args, nullptr,
                                  nullptr, nullptr);
  if (args != nullptr) fl_value_unref(args);
}

void HandleMethodCall(FlMethodChannel* channel, FlMethodCall* method_call,
                      gpointer user_data) {
  (void)channel;
  CdmPlugin* plugin = static_cast<CdmPlugin*>(user_data);
  const gchar* method_name = fl_method_call_get_name(method_call);
  if (plugin == nullptr || method_name == nullptr) {
    fl_method_call_respond_not_implemented(method_call, nullptr);
    return;
  }
  const std::string method(method_name);
  FlValue* args = fl_method_call_get_args(method_call);
  long long protocol = FieldInt(args, "protocolVersion", kProtocolVersion);
  if (protocol != kProtocolVersion && protocol != 0) {
    RespondError(method_call, "UNSUPPORTED", "Unsupported protocolVersion");
    return;
  }

  if (method == "probeCapabilities") {
    RespondSuccess(method_call, BuildProbeCapabilities(plugin->api));
    return;
  }
  if (method == "release") {
    size_t released = plugin->sessions.size();
    plugin->sessions.clear();
    FlValue* response = fl_value_new_map();
    fl_value_set_string_take(response, "ok", fl_value_new_bool(TRUE));
    fl_value_set_string_take(response, "released",
                             fl_value_new_int(static_cast<int64_t>(released)));
    RespondSuccess(method_call, response);
    FlValue* event = fl_value_new_map();
    fl_value_set_string_take(event, "protocolVersion",
                             fl_value_new_int(kProtocolVersion));
    fl_value_set_string_take(event, "type", fl_value_new_string("released"));
    EmitEvent(plugin, "cdmEvents", event);
    return;
  }
  if (method == "closeSession") {
    std::string session_id = FieldString(args, "sessionId");
    if (session_id.empty()) {
      RespondError(method_call, "INVALID_ARGS", "Missing sessionId");
      return;
    }
    bool closed = plugin->sessions.erase(session_id) > 0;
    FlValue* response = fl_value_new_map();
    fl_value_set_string_take(response, "ok", fl_value_new_bool(TRUE));
    fl_value_set_string_take(response, "sessionId",
                             fl_value_new_string(session_id.c_str()));
    fl_value_set_string_take(response, "closed",
                             fl_value_new_bool(closed ? TRUE : FALSE));
    RespondSuccess(method_call, response);
    return;
  }
  if (method == "createSession" || method == "openSession" ||
      method == "generateRequest" || method == "updateLicense" ||
      method == "getKeyStatus") {
    RespondUnsupportedSession(method_call, plugin->api, method);
    return;
  }
  fl_method_call_respond_not_implemented(method_call, nullptr);
}

}  // namespace

extern "C" CdmPlugin* cdm_plugin_new(FlBinaryMessenger* messenger) {
  if (messenger == nullptr) {
    return nullptr;
  }
  CdmPlugin* plugin = new CdmPlugin();
  plugin->messenger = messenger;
  LoadGStreamerApi(&plugin->api);
  plugin->codec = FL_METHOD_CODEC(fl_standard_method_codec_new());
  plugin->channel = fl_method_channel_new(messenger, kChannelName,
                                          plugin->codec);
  fl_method_channel_set_method_call_handler(plugin->channel, HandleMethodCall,
                                            plugin, nullptr);
  return plugin;
}

extern "C" void cdm_plugin_dispose(CdmPlugin* plugin) {
  if (plugin == nullptr) {
    return;
  }
  plugin->disposed = true;
  plugin->sessions.clear();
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
