#include "gpu_surface_plugin.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <vector>

namespace {

constexpr char kChannelName[] = "rust_browser/gpu_surface";
constexpr int64_t kProtocolVersion = 1;
constexpr char kPlatformName[] = "linux";
constexpr char kBackendName[] = "fl_pixel_buffer_texture";

// Bounds. 4096x4096 straight RGBA is 64 MiB; at most 8 surfaces and 256 MiB
// of logical frame buffers may be live at once. All dimensions supplied by
// Dart are validated against these caps before any allocation.
constexpr uint32_t kMaxDimension = 4096;
constexpr size_t kMaxSurfaces = 8;
constexpr uint64_t kMaxSurfaceBytes = 64ull * 1024ull * 1024ull;
constexpr uint64_t kMaxTotalBufferBytes = 256ull * 1024ull * 1024ull;
constexpr size_t kMaxLabelBytes = 256;
constexpr size_t kMaxModeBytes = 64;
constexpr double kMaxScaleFactor = 16.0;
constexpr size_t kBytesPerPixel = 4;

}  // namespace

// Frame buffer shared between the platform thread (presentFrame/resize) and
// the Flutter render thread (copy_pixels). shared_ptr keeps render_hold alive
// across the render tick as required by FlPixelBufferTexture documentation.
struct GpuFrameBuffer {
  std::vector<uint8_t> data;
};

struct GpuTextureState {
  std::mutex mutex;
  std::shared_ptr<GpuFrameBuffer> latest;
  std::shared_ptr<GpuFrameBuffer> render_hold;
  uint32_t width = 0;
  uint32_t height = 0;
  uint64_t sequence = 0;
  uint64_t buffer_bytes = 0;
  bool has_frame = false;
  bool frame_pending = false;
  uint64_t last_sequence = 0;
  uint64_t frames_presented = 0;
  uint64_t frames_coalesced = 0;
  uint64_t frames_hidden = 0;
  uint64_t frames_rendered = 0;
  uint64_t frames_recovered = 0;
  uint64_t bytes_presented = 0;
};

struct GpuSurfaceTexture {
  FlPixelBufferTexture parent_instance;
  GpuTextureState* state;
};

struct GpuSurfaceTextureClass {
  FlPixelBufferTextureClass parent_class;
};

G_DEFINE_TYPE(GpuSurfaceTexture, gpu_surface_texture,
              fl_pixel_buffer_texture_get_type())

// Called by the Flutter engine's render thread. Only the state mutex is taken
// here (never the plugin mutex), and render_hold owns the returned buffer until
// the next copy_pixels call or texture finalization.
static gboolean gpu_surface_texture_copy_pixels(FlPixelBufferTexture* texture,
                                         const uint8_t** buffer,
                                         uint32_t* width, uint32_t* height,
                                         GError** error) {
  if (texture == nullptr || buffer == nullptr || width == nullptr ||
      height == nullptr) {
    return FALSE;
  }
  GpuSurfaceTexture* self = reinterpret_cast<GpuSurfaceTexture*>(texture);
  GpuTextureState* state = self->state;
  if (state == nullptr) {
    if (error != nullptr) {
      g_set_error(error, G_IO_ERROR, G_IO_ERROR_FAILED,
                  "GPU surface texture has no state");
    }
    return FALSE;
  }

  std::lock_guard<std::mutex> lock(state->mutex);
  if (!state->has_frame || !state->latest ||
      state->latest->data.empty() || state->width == 0 || state->height == 0) {
    if (error != nullptr) {
      g_set_error(error, G_IO_ERROR, G_IO_ERROR_FAILED,
                  "No GPU surface frame available yet");
    }
    return FALSE;
  }
  // Keep the previously returned buffer alive until this point, then hold the
  // newest frame for the render tick that follows.
  state->render_hold = state->latest;
  *buffer = state->render_hold->data.data();
  *width = state->width;
  *height = state->height;
  state->frame_pending = false;
  state->frames_rendered++;
  return TRUE;
}

static void gpu_surface_texture_finalize(GObject* object) {
  GpuSurfaceTexture* self = reinterpret_cast<GpuSurfaceTexture*>(object);
  delete self->state;
  self->state = nullptr;
  G_OBJECT_CLASS(gpu_surface_texture_parent_class)->finalize(object);
}

static void gpu_surface_texture_class_init(GpuSurfaceTextureClass* klass) {
  G_OBJECT_CLASS(klass)->finalize = gpu_surface_texture_finalize;
  FL_PIXEL_BUFFER_TEXTURE_CLASS(klass)->copy_pixels =
      gpu_surface_texture_copy_pixels;
}

static void gpu_surface_texture_init(GpuSurfaceTexture* self) {
  self->state = new GpuTextureState();
}

namespace {

struct SurfaceEntry {
  int64_t surface_id = 0;
  int64_t texture_id = 0;
  GpuSurfaceTexture* texture = nullptr;  // Owned reference from g_object_new.
  std::string label;
  std::string mode;
  double scale_factor = 1.0;
  bool visible = true;
  uint32_t width = 0;
  uint32_t height = 0;
  uint64_t buffer_bytes = 0;
};

struct GpuSurfaceStats {
  uint64_t surfaces_created = 0;
  uint64_t surfaces_disposed = 0;
  uint64_t frames_presented = 0;
  uint64_t frames_coalesced = 0;
  uint64_t frames_dropped = 0;
  uint64_t frames_rendered = 0;
  uint64_t bytes_presented = 0;
  uint64_t mark_failures = 0;
  uint64_t resizes = 0;
  uint64_t recoveries = 0;
  uint64_t invalid_calls = 0;
};

}  // namespace

struct _GpuSurfacePlugin {
  FlEngine* engine = nullptr;
  FlBinaryMessenger* messenger = nullptr;
  FlMethodCodec* codec = nullptr;
  FlMethodChannel* channel = nullptr;
  FlTextureRegistrar* texture_registrar = nullptr;
  std::mutex mutex;
  bool disposed = false;
  int64_t next_surface_id = 1;
  uint64_t total_buffer_bytes = 0;
  std::map<int64_t, std::unique_ptr<SurfaceEntry>> surfaces;
  GpuSurfaceStats stats;
};

namespace {

FlValue* LookupField(FlValue* map, const char* key) {
  if (map == nullptr || key == nullptr ||
      fl_value_get_type(map) != FL_VALUE_TYPE_MAP) {
    return nullptr;
  }
  return fl_value_lookup_string(map, key);
}

bool FieldHas(FlValue* map, const char* key) {
  return LookupField(map, key) != nullptr;
}

bool ReadIntField(FlValue* map, const char* key, int64_t* out) {
  if (out == nullptr) return false;
  FlValue* value = LookupField(map, key);
  if (value == nullptr) return false;
  FlValueType type = fl_value_get_type(value);
  if (type == FL_VALUE_TYPE_INT) {
    *out = fl_value_get_int(value);
    return true;
  }
  if (type == FL_VALUE_TYPE_FLOAT) {
    double number = fl_value_get_float(value);
    if (!std::isfinite(number) || std::floor(number) != number ||
        number < static_cast<double>(INT64_MIN) ||
        number > static_cast<double>(INT64_MAX)) {
      return false;
    }
    *out = static_cast<int64_t>(number);
    return true;
  }
  return false;
}

bool ReadNumberField(FlValue* map, const char* key, double* out) {
  if (out == nullptr) return false;
  FlValue* value = LookupField(map, key);
  if (value == nullptr) return false;
  FlValueType type = fl_value_get_type(value);
  if (type == FL_VALUE_TYPE_FLOAT) {
    *out = fl_value_get_float(value);
    return std::isfinite(*out);
  }
  if (type == FL_VALUE_TYPE_INT) {
    *out = static_cast<double>(fl_value_get_int(value));
    return std::isfinite(*out);
  }
  return false;
}

bool ReadBoolField(FlValue* map, const char* key, bool* out) {
  if (out == nullptr) return false;
  FlValue* value = LookupField(map, key);
  if (value == nullptr) return false;
  FlValueType type = fl_value_get_type(value);
  if (type == FL_VALUE_TYPE_BOOL) {
    *out = fl_value_get_bool(value);
    return true;
  }
  if (type == FL_VALUE_TYPE_INT) {
    *out = fl_value_get_int(value) != 0;
    return true;
  }
  if (type == FL_VALUE_TYPE_FLOAT) {
    double number = fl_value_get_float(value);
    if (!std::isfinite(number)) return false;
    *out = number != 0.0;
    return true;
  }
  return false;
}

bool ReadStringField(FlValue* map, const char* key, std::string* out,
                     size_t max_bytes) {
  if (out == nullptr) return false;
  FlValue* value = LookupField(map, key);
  if (value == nullptr) return false;
  if (fl_value_get_type(value) != FL_VALUE_TYPE_STRING) return false;
  const gchar* text = fl_value_get_string(value);
  if (text == nullptr) {
    out->clear();
    return true;
  }
  out->assign(text);
  if (out->size() > max_bytes) out->resize(max_bytes);
  return true;
}

bool ReadDimensionField(FlValue* map, const char* key, uint32_t* out) {
  int64_t value = 0;
  if (!ReadIntField(map, key, &value)) return false;
  if (value <= 0 || value > static_cast<int64_t>(kMaxDimension)) return false;
  *out = static_cast<uint32_t>(value);
  return true;
}

bool ReadScaleFactor(FlValue* map, double* out) {
  if (out == nullptr) return false;
  if (!FieldHas(map, "scaleFactor")) {
    *out = 1.0;
    return true;
  }
  double scale = 0.0;
  if (!ReadNumberField(map, "scaleFactor", &scale)) return false;
  if (!std::isfinite(scale) || scale <= 0.0 || scale > kMaxScaleFactor) {
    return false;
  }
  *out = scale;
  return true;
}

bool ReadSurfaceId(FlValue* args, int64_t* id) {
  if (id == nullptr) return false;
  int64_t value = 0;
  if (FieldHas(args, "id")) {
    if (!ReadIntField(args, "id", &value)) return false;
  } else if (FieldHas(args, "surfaceId")) {
    if (!ReadIntField(args, "surfaceId", &value)) return false;
  } else {
    return false;
  }
  if (value <= 0) return false;
  *id = value;
  return true;
}

bool IsIntegralSequence(FlValue* map, uint64_t* out) {
  if (out == nullptr) return false;
  if (!FieldHas(map, "sequence")) {
    *out = 0;
    return true;
  }
  int64_t value = 0;
  if (!ReadIntField(map, "sequence", &value) || value < 0) return false;
  *out = static_cast<uint64_t>(value);
  return true;
}

std::string LowerAscii(std::string text) {
  for (char& c : text) {
    if (c >= 'A' && c <= 'Z') {
      c = static_cast<char>(c - 'A' + 'a');
    }
  }
  return text;
}

bool IsStraightRgbaFormat(const std::string& raw_format) {
  const std::string format = LowerAscii(raw_format);
  return format == "rgba8888" || format == "rgba8" || format == "rgba" ||
         format == "rgba_8888" || format == "rgba8888straight" ||
         format == "rgba8888_straight";
}

bool ReadFormat(FlValue* map, std::string* out) {
  if (out == nullptr) return false;
  if (!FieldHas(map, "format")) {
    *out = "rgba8888";
    return true;
  }
  std::string format;
  if (!ReadStringField(map, "format", &format, 64)) return false;
  if (!IsStraightRgbaFormat(format)) return false;
  *out = format;
  return true;
}

bool ValidProtocolVersion(FlValue* args, std::string* error) {
  if (!FieldHas(args, "protocolVersion")) return true;
  int64_t version = 0;
  if (!ReadIntField(args, "protocolVersion", &version)) {
    if (error != nullptr) *error = "protocolVersion must be an integer";
    return false;
  }
  if (version != kProtocolVersion) {
    if (error != nullptr) {
      *error = "Unsupported protocolVersion " + std::to_string(version);
    }
    return false;
  }
  return true;
}

std::shared_ptr<GpuFrameBuffer> AllocateZeroFrame(size_t bytes) {
  std::shared_ptr<GpuFrameBuffer> frame = std::make_shared<GpuFrameBuffer>();
  frame->data.assign(bytes, 0);
  return frame;
}

bool CopyFrameBytes(FlValue* args, size_t expected_bytes, uint32_t width,
                    uint32_t height, std::shared_ptr<GpuFrameBuffer>* out,
                    std::string* error) {
  FlValue* bytes = LookupField(args, "bytes");
  if (bytes == nullptr) {
    if (error != nullptr) *error = "presentFrame requires bytes";
    return false;
  }
  FlValueType type = fl_value_get_type(bytes);
  size_t length = 0;
  const uint8_t* data = nullptr;
  if (type == FL_VALUE_TYPE_UINT8_LIST) {
    length = fl_value_get_length(bytes);
    data = fl_value_get_uint8_list(bytes);
    if (length > 0 && data == nullptr) {
      if (error != nullptr) *error = "bytes payload is invalid";
      return false;
    }
    if (length != expected_bytes) {
      if (error != nullptr) {
        *error = "bytes length " + std::to_string(length) +
                 " does not match width*height*4 (" +
                 std::to_string(expected_bytes) + ") for " +
                 std::to_string(width) + "x" + std::to_string(height);
      }
      return false;
    }
  } else if (type == FL_VALUE_TYPE_LIST) {
    length = fl_value_get_length(bytes);
    if (length != expected_bytes) {
      if (error != nullptr) {
        *error = "bytes length " + std::to_string(length) +
                 " does not match width*height*4 (" +
                 std::to_string(expected_bytes) + ") for " +
                 std::to_string(width) + "x" + std::to_string(height);
      }
      return false;
    }
  } else {
    if (error != nullptr) *error = "bytes must be a Uint8List";
    return false;
  }

  try {
    std::shared_ptr<GpuFrameBuffer> frame =
        std::make_shared<GpuFrameBuffer>();
    frame->data.resize(expected_bytes);
    if (type == FL_VALUE_TYPE_UINT8_LIST) {
      if (expected_bytes > 0) {
        std::memcpy(frame->data.data(), data, expected_bytes);
      }
    } else {
      for (size_t i = 0; i < expected_bytes; i++) {
        FlValue* item = fl_value_get_list_value(bytes, i);
        if (item == nullptr) {
          if (error != nullptr) *error = "bytes list has an invalid element";
          return false;
        }
        FlValueType item_type = fl_value_get_type(item);
        int64_t value = 0;
        if (item_type == FL_VALUE_TYPE_INT) {
          value = fl_value_get_int(item);
        } else if (item_type == FL_VALUE_TYPE_FLOAT) {
          double number = fl_value_get_float(item);
          if (!std::isfinite(number) || std::floor(number) != number) {
            if (error != nullptr) {
              *error = "bytes list elements must be integers";
            }
            return false;
          }
          value = static_cast<int64_t>(number);
        } else {
          if (error != nullptr) *error = "bytes list elements must be integers";
          return false;
        }
        if (value < 0 || value > 255) {
          if (error != nullptr) *error = "bytes list elements must be 0..255";
          return false;
        }
        frame->data[i] = static_cast<uint8_t>(value);
      }
    }
    *out = std::move(frame);
    return true;
  } catch (const std::bad_alloc&) {
    if (error != nullptr) *error = "Out of memory copying frame bytes";
    return false;
  }
}

void RespondSuccess(FlMethodCall* call, FlValue* value) {
  GError* error = nullptr;
  if (!fl_method_call_respond_success(call, value, &error)) {
    if (error != nullptr) {
      g_warning("Failed to send GPU surface success response: %s",
                error->message);
      g_error_free(error);
    }
  }
  if (value != nullptr) fl_value_unref(value);
}

void RespondError(FlMethodCall* call, const char* code,
                  const std::string& message) {
  GError* error = nullptr;
  if (!fl_method_call_respond_error(call, code, message.c_str(), nullptr,
                                    &error)) {
    if (error != nullptr) {
      g_warning("Failed to send GPU surface error response: %s",
                error->message);
      g_error_free(error);
    }
  }
}

void RespondBool(FlMethodCall* call, bool value) {
  RespondSuccess(call, fl_value_new_bool(value ? TRUE : FALSE));
}

void MarkAvailable(GpuSurfacePlugin* plugin, SurfaceEntry* entry,
                   bool* marked) {
  if (marked != nullptr) *marked = false;
  if (plugin == nullptr || entry == nullptr || entry->texture == nullptr ||
      plugin->texture_registrar == nullptr) {
    return;
  }
  gboolean result = fl_texture_registrar_mark_texture_frame_available(
      plugin->texture_registrar, FL_TEXTURE(entry->texture));
  if (result == TRUE) {
    if (marked != nullptr) *marked = true;
  } else {
    plugin->stats.mark_failures++;
  }
}

void ClearPendingOnMarkFailure(SurfaceEntry* entry, bool marked) {
  if (entry == nullptr || entry->texture == nullptr ||
      entry->texture->state == nullptr || marked) {
    return;
  }
  std::lock_guard<std::mutex> state_lock(entry->texture->state->mutex);
  entry->texture->state->frame_pending = false;
}

void UnregisterAndFreeTexture(GpuSurfacePlugin* plugin, SurfaceEntry* entry) {
  if (plugin == nullptr || entry == nullptr) return;
  GpuSurfaceTexture* texture = entry->texture;
  entry->texture = nullptr;
  if (texture == nullptr) return;
  if (plugin->texture_registrar != nullptr) {
    fl_texture_registrar_unregister_texture(plugin->texture_registrar,
                                            FL_TEXTURE(texture));
  }
  g_object_unref(texture);
}

FlValue* BuildCapabilities(GpuSurfacePlugin* plugin) {
  const bool available = plugin != nullptr &&
                         plugin->texture_registrar != nullptr;
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "available",
                           fl_value_new_bool(available ? TRUE : FALSE));
  fl_value_set_string_take(map, "textureEmbedding",
                           fl_value_new_bool(available ? TRUE : FALSE));
  // Readback-to-Flutter-texture bridge only; no GPU zero-copy claim.
  fl_value_set_string_take(map, "zeroCopy", fl_value_new_bool(FALSE));
  fl_value_set_string_take(map, "platform",
                           fl_value_new_string(kPlatformName));
  fl_value_set_string_take(map, "backend",
                           fl_value_new_string(kBackendName));
  fl_value_set_string_take(
      map, "reason",
      fl_value_new_string(available
                              ? ""
                              : "Flutter FlTextureRegistrar is unavailable"));
  fl_value_set_string_take(map, "maxDimension",
                           fl_value_new_int(kMaxDimension));
  return map;
}

void HandleCapabilities(GpuSurfacePlugin* plugin, FlMethodCall* call) {
  RespondSuccess(call, BuildCapabilities(plugin));
}

void HandleCreateSurface(GpuSurfacePlugin* plugin, FlValue* args,
                         FlMethodCall* call) {
  if (plugin->texture_registrar == nullptr) {
    RespondError(call, "UNAVAILABLE",
                 "Flutter FlTextureRegistrar is unavailable");
    return;
  }
  uint32_t width = 0;
  uint32_t height = 0;
  if (!ReadDimensionField(args, "width", &width) ||
      !ReadDimensionField(args, "height", &height)) {
    plugin->stats.invalid_calls++;
    RespondError(call, "INVALID_ARGS",
                 "width and height must be integers in 1.." +
                     std::to_string(kMaxDimension));
    return;
  }
  double scale_factor = 1.0;
  if (!ReadScaleFactor(args, &scale_factor)) {
    plugin->stats.invalid_calls++;
    RespondError(call, "INVALID_ARGS",
                 "scaleFactor must be a finite number in (0, 16]");
    return;
  }
  std::string label;
  if (FieldHas(args, "label") &&
      !ReadStringField(args, "label", &label, kMaxLabelBytes)) {
    plugin->stats.invalid_calls++;
    RespondError(call, "INVALID_ARGS", "label must be a string");
    return;
  }
  std::string mode = "rgba";
  if (FieldHas(args, "mode") &&
      !ReadStringField(args, "mode", &mode, kMaxModeBytes)) {
    plugin->stats.invalid_calls++;
    RespondError(call, "INVALID_ARGS", "mode must be a string");
    return;
  }
  const uint64_t bytes =
      static_cast<uint64_t>(width) * height * kBytesPerPixel;
  if (bytes > kMaxSurfaceBytes) {
    plugin->stats.invalid_calls++;
    RespondError(call, "LIMIT_EXCEEDED",
                 "Surface exceeds maximum buffer size");
    return;
  }
  if (plugin->surfaces.size() >= kMaxSurfaces) {
    plugin->stats.invalid_calls++;
    RespondError(call, "LIMIT_EXCEEDED",
                 "Maximum number of GPU surfaces reached");
    return;
  }
  if (plugin->total_buffer_bytes + bytes > kMaxTotalBufferBytes) {
    plugin->stats.invalid_calls++;
    RespondError(call, "LIMIT_EXCEEDED",
                 "Total GPU surface buffer budget exceeded");
    return;
  }

  std::shared_ptr<GpuFrameBuffer> initial;
  try {
    initial = AllocateZeroFrame(static_cast<size_t>(bytes));
  } catch (const std::bad_alloc&) {
    RespondError(call, "OUT_OF_MEMORY",
                 "Out of memory allocating surface buffer");
    return;
  }

  GpuSurfaceTexture* texture = reinterpret_cast<GpuSurfaceTexture*>(
      g_object_new(gpu_surface_texture_get_type(), nullptr));
  if (texture == nullptr || texture->state == nullptr) {
    if (texture != nullptr) g_object_unref(texture);
    RespondError(call, "INTERNAL_ERROR",
                 "Failed to allocate FlPixelBufferTexture");
    return;
  }
  {
    std::lock_guard<std::mutex> state_lock(texture->state->mutex);
    texture->state->latest = initial;
    texture->state->render_hold.reset();
    texture->state->width = width;
    texture->state->height = height;
    texture->state->buffer_bytes = bytes;
    texture->state->sequence = 0;
    texture->state->last_sequence = 0;
    texture->state->has_frame = true;
    texture->state->frame_pending = true;
  }

  if (!fl_texture_registrar_register_texture(plugin->texture_registrar,
                                             FL_TEXTURE(texture))) {
    g_object_unref(texture);
    RespondError(call, "REGISTRATION_FAILED",
                 "Flutter engine rejected texture registration");
    return;
  }

  int64_t surface_id = plugin->next_surface_id++;
  if (surface_id <= 0) {
    surface_id = 1;
    plugin->next_surface_id = 2;
  }
  while (plugin->surfaces.find(surface_id) != plugin->surfaces.end()) {
    surface_id = plugin->next_surface_id++;
  }
  std::unique_ptr<SurfaceEntry> entry(new SurfaceEntry());
  entry->surface_id = surface_id;
  entry->texture = texture;
  entry->texture_id = fl_texture_get_id(FL_TEXTURE(texture));
  entry->label = label;
  entry->mode = mode;
  entry->scale_factor = scale_factor;
  entry->visible = true;
  entry->width = width;
  entry->height = height;
  entry->buffer_bytes = bytes;
  SurfaceEntry* entry_ptr = entry.get();
  plugin->surfaces.emplace(surface_id, std::move(entry));
  plugin->total_buffer_bytes += bytes;
  plugin->stats.surfaces_created++;

  bool marked = false;
  MarkAvailable(plugin, entry_ptr, &marked);
  ClearPendingOnMarkFailure(entry_ptr, marked);

  FlValue* result = fl_value_new_map();
  fl_value_set_string_take(result, "surfaceId",
                           fl_value_new_int(surface_id));
  fl_value_set_string_take(result, "textureId",
                           fl_value_new_int(entry_ptr->texture_id));
  RespondSuccess(call, result);
}

void HandleResizeSurface(GpuSurfacePlugin* plugin, FlValue* args,
                         FlMethodCall* call) {
  int64_t surface_id = 0;
  if (!ReadSurfaceId(args, &surface_id)) {
    plugin->stats.invalid_calls++;
    RespondError(call, "INVALID_ARGS",
                 "resizeSurface requires an integer id/surfaceId");
    return;
  }
  auto it = plugin->surfaces.find(surface_id);
  if (it == plugin->surfaces.end()) {
    plugin->stats.invalid_calls++;
    RespondError(call, "UNKNOWN_SURFACE",
                 "Unknown surface id " + std::to_string(surface_id));
    return;
  }
  uint32_t width = 0;
  uint32_t height = 0;
  if (!ReadDimensionField(args, "width", &width) ||
      !ReadDimensionField(args, "height", &height)) {
    plugin->stats.invalid_calls++;
    RespondError(call, "INVALID_ARGS",
                 "width and height must be integers in 1.." +
                     std::to_string(kMaxDimension));
    return;
  }
  double scale_factor = it->second->scale_factor;
  if (FieldHas(args, "scaleFactor") &&
      !ReadScaleFactor(args, &scale_factor)) {
    plugin->stats.invalid_calls++;
    RespondError(call, "INVALID_ARGS",
                 "scaleFactor must be a finite number in (0, 16]");
    return;
  }
  const uint64_t bytes =
      static_cast<uint64_t>(width) * height * kBytesPerPixel;
  const uint64_t other_bytes =
      plugin->total_buffer_bytes - it->second->buffer_bytes;
  if (bytes > kMaxSurfaceBytes ||
      other_bytes + bytes > kMaxTotalBufferBytes) {
    plugin->stats.invalid_calls++;
    RespondError(call, "LIMIT_EXCEEDED",
                 "Resize exceeds GPU surface buffer budget");
    return;
  }

  std::shared_ptr<GpuFrameBuffer> zeroed;
  try {
    zeroed = AllocateZeroFrame(static_cast<size_t>(bytes));
  } catch (const std::bad_alloc&) {
    RespondError(call, "OUT_OF_MEMORY",
                 "Out of memory allocating resized surface buffer");
    return;
  }

  SurfaceEntry* entry = it->second.get();
  GpuTextureState* state = entry->texture->state;
  {
    std::lock_guard<std::mutex> state_lock(state->mutex);
    state->latest = zeroed;
    // Keep render_hold alive until the next render tick.
    state->width = width;
    state->height = height;
    state->buffer_bytes = bytes;
    state->sequence = 0;
    state->last_sequence = 0;
    state->has_frame = true;
    state->frame_pending = true;
  }
  plugin->total_buffer_bytes = other_bytes + bytes;
  entry->width = width;
  entry->height = height;
  entry->buffer_bytes = bytes;
  entry->scale_factor = scale_factor;
  plugin->stats.resizes++;

  bool marked = false;
  MarkAvailable(plugin, entry, &marked);
  ClearPendingOnMarkFailure(entry, marked);
  RespondBool(call, true);
}

void HandlePresentFrame(GpuSurfacePlugin* plugin, FlValue* args,
                        FlMethodCall* call) {
  int64_t surface_id = 0;
  if (!ReadSurfaceId(args, &surface_id)) {
    plugin->stats.invalid_calls++;
    plugin->stats.frames_dropped++;
    RespondError(call, "INVALID_ARGS",
                 "presentFrame requires an integer id/surfaceId");
    return;
  }
  auto it = plugin->surfaces.find(surface_id);
  if (it == plugin->surfaces.end()) {
    plugin->stats.invalid_calls++;
    plugin->stats.frames_dropped++;
    RespondError(call, "UNKNOWN_SURFACE",
                 "Unknown surface id " + std::to_string(surface_id));
    return;
  }
  uint32_t width = 0;
  uint32_t height = 0;
  if (!ReadDimensionField(args, "width", &width) ||
      !ReadDimensionField(args, "height", &height)) {
    plugin->stats.invalid_calls++;
    plugin->stats.frames_dropped++;
    RespondError(call, "INVALID_ARGS",
                 "width and height must be integers in 1.." +
                     std::to_string(kMaxDimension));
    return;
  }
  const uint64_t bytes =
      static_cast<uint64_t>(width) * height * kBytesPerPixel;
  if (bytes > kMaxSurfaceBytes) {
    plugin->stats.invalid_calls++;
    plugin->stats.frames_dropped++;
    RespondError(call, "LIMIT_EXCEEDED",
                 "Frame exceeds maximum surface buffer size");
    return;
  }
  SurfaceEntry* entry = it->second.get();
  const uint64_t other_bytes =
      plugin->total_buffer_bytes - entry->buffer_bytes;
  if (other_bytes + bytes > kMaxTotalBufferBytes) {
    plugin->stats.invalid_calls++;
    plugin->stats.frames_dropped++;
    RespondError(call, "LIMIT_EXCEEDED",
                 "Frame exceeds total GPU surface buffer budget");
    return;
  }
  std::string format;
  if (!ReadFormat(args, &format)) {
    plugin->stats.invalid_calls++;
    plugin->stats.frames_dropped++;
    RespondError(call, "UNSUPPORTED_FORMAT",
                 "format must be straight RGBA (rgba8888)");
    return;
  }
  uint64_t sequence = 0;
  if (!IsIntegralSequence(args, &sequence)) {
    plugin->stats.invalid_calls++;
    plugin->stats.frames_dropped++;
    RespondError(call, "INVALID_ARGS",
                 "sequence must be a non-negative integer");
    return;
  }

  std::shared_ptr<GpuFrameBuffer> frame;
  std::string copy_error;
  if (!CopyFrameBytes(args, static_cast<size_t>(bytes), width, height, &frame,
                      &copy_error)) {
    plugin->stats.invalid_calls++;
    plugin->stats.frames_dropped++;
    RespondError(call, "INVALID_ARGS", copy_error);
    return;
  }

  GpuTextureState* state = entry->texture->state;
  bool should_mark = false;
  bool coalesced = false;
  {
    std::lock_guard<std::mutex> state_lock(state->mutex);
    // Coalesce: if Flutter has not consumed the previous marked frame yet,
    // replace it with the newest frame and skip a redundant mark call. The
    // already-pending render will read the newest buffer from `latest`.
    const bool was_pending = state->frame_pending;
    state->latest = std::move(frame);
    state->width = width;
    state->height = height;
    state->buffer_bytes = bytes;
    state->sequence = sequence;
    state->last_sequence = sequence;
    state->has_frame = true;
    state->frames_presented++;
    state->bytes_presented += bytes;
    if (!entry->visible) {
      state->frames_hidden++;
      if (was_pending) state->frames_coalesced++;
    } else if (was_pending) {
      coalesced = true;
      state->frames_coalesced++;
      // Keep frame_pending true; the pending render will consume `latest`.
    } else {
      state->frame_pending = true;
      should_mark = true;
    }
  }
  plugin->total_buffer_bytes = other_bytes + bytes;
  entry->width = width;
  entry->height = height;
  entry->buffer_bytes = bytes;
  plugin->stats.frames_presented++;
  plugin->stats.bytes_presented += bytes;

  if (coalesced) {
    plugin->stats.frames_coalesced++;
    // The overwritten pending frame is coalesced into the newest one.
    plugin->stats.frames_dropped++;
  }

  if (should_mark) {
    bool marked = false;
    MarkAvailable(plugin, entry, &marked);
    if (!marked) ClearPendingOnMarkFailure(entry, marked);
  }
  RespondBool(call, true);
}

void HandleSetVisible(GpuSurfacePlugin* plugin, FlValue* args,
                      FlMethodCall* call) {
  int64_t surface_id = 0;
  if (!ReadSurfaceId(args, &surface_id)) {
    plugin->stats.invalid_calls++;
    RespondError(call, "INVALID_ARGS",
                 "setVisible requires an integer id/surfaceId");
    return;
  }
  auto it = plugin->surfaces.find(surface_id);
  if (it == plugin->surfaces.end()) {
    plugin->stats.invalid_calls++;
    RespondError(call, "UNKNOWN_SURFACE",
                 "Unknown surface id " + std::to_string(surface_id));
    return;
  }
  bool visible = true;
  if (!FieldHas(args, "visible") ||
      !ReadBoolField(args, "visible", &visible)) {
    plugin->stats.invalid_calls++;
    RespondError(call, "INVALID_ARGS", "visible must be a boolean");
    return;
  }
  SurfaceEntry* entry = it->second.get();
  entry->visible = visible;
  if (visible) {
    GpuTextureState* state = entry->texture->state;
    bool has_frame = false;
    {
      std::lock_guard<std::mutex> state_lock(state->mutex);
      has_frame = state->has_frame;
      if (has_frame) state->frame_pending = true;
    }
    if (has_frame) {
      bool marked = false;
      MarkAvailable(plugin, entry, &marked);
      ClearPendingOnMarkFailure(entry, marked);
    }
  }
  RespondBool(call, true);
}

void HandleRecoverDevice(GpuSurfacePlugin* plugin, FlMethodCall* call) {
  for (auto& pair : plugin->surfaces) {
    SurfaceEntry* entry = pair.second.get();
    if (entry == nullptr || entry->texture == nullptr) continue;
    GpuTextureState* state = entry->texture->state;
    const size_t bytes = static_cast<size_t>(entry->buffer_bytes);
    std::shared_ptr<GpuFrameBuffer> zeroed;
    try {
      zeroed = AllocateZeroFrame(bytes);
    } catch (const std::bad_alloc&) {
      plugin->stats.frames_dropped++;
      continue;
    }
    {
      std::lock_guard<std::mutex> state_lock(state->mutex);
      // Reset state and replace the latest buffer with zeroed pixels. Keep
      // render_hold intact so a buffer already handed to Flutter stays valid
      // until the next render tick.
      state->latest = zeroed;
      state->width = entry->width;
      state->height = entry->height;
      state->buffer_bytes = bytes;
      state->sequence = 0;
      state->last_sequence = 0;
      state->has_frame = true;
      state->frame_pending = true;
      state->frames_recovered++;
    }
    bool marked = false;
    MarkAvailable(plugin, entry, &marked);
    ClearPendingOnMarkFailure(entry, marked);
  }
  plugin->stats.recoveries++;
  RespondBool(call, true);
}

void HandleDisposeSurface(GpuSurfacePlugin* plugin, FlValue* args,
                          FlMethodCall* call) {
  int64_t surface_id = 0;
  if (!ReadSurfaceId(args, &surface_id)) {
    plugin->stats.invalid_calls++;
    RespondError(call, "INVALID_ARGS",
                 "disposeSurface requires an integer id/surfaceId");
    return;
  }
  auto it = plugin->surfaces.find(surface_id);
  if (it == plugin->surfaces.end()) {
    plugin->stats.invalid_calls++;
    RespondError(call, "UNKNOWN_SURFACE",
                 "Unknown surface id " + std::to_string(surface_id));
    return;
  }
  SurfaceEntry* entry = it->second.get();
  plugin->total_buffer_bytes -= entry->buffer_bytes;
  UnregisterAndFreeTexture(plugin, entry);
  plugin->surfaces.erase(it);
  plugin->stats.surfaces_disposed++;
  RespondBool(call, true);
}

void HandleMethodCall(FlMethodChannel* channel, FlMethodCall* method_call,
                      gpointer user_data) {
  (void)channel;
  GpuSurfacePlugin* plugin = static_cast<GpuSurfacePlugin*>(user_data);
  const gchar* method_name = fl_method_call_get_name(method_call);
  if (plugin == nullptr || method_name == nullptr) {
    fl_method_call_respond_not_implemented(method_call, nullptr);
    return;
  }
  std::lock_guard<std::mutex> lock(plugin->mutex);
  if (plugin->disposed) {
    RespondError(method_call, "DISPOSED", "GPU surface plugin is disposed");
    return;
  }
  const std::string method(method_name);
  FlValue* args = fl_method_call_get_args(method_call);
  std::string protocol_error;
  if (!ValidProtocolVersion(args, &protocol_error)) {
    plugin->stats.invalid_calls++;
    RespondError(method_call, "UNSUPPORTED", protocol_error);
    return;
  }
  if (method == "capabilities") {
    HandleCapabilities(plugin, method_call);
    return;
  }
  if (method == "createSurface") {
    HandleCreateSurface(plugin, args, method_call);
    return;
  }
  if (method == "resizeSurface") {
    HandleResizeSurface(plugin, args, method_call);
    return;
  }
  if (method == "presentFrame") {
    HandlePresentFrame(plugin, args, method_call);
    return;
  }
  if (method == "setVisible") {
    HandleSetVisible(plugin, args, method_call);
    return;
  }
  if (method == "recoverDevice") {
    HandleRecoverDevice(plugin, method_call);
    return;
  }
  if (method == "disposeSurface") {
    HandleDisposeSurface(plugin, args, method_call);
    return;
  }
  fl_method_call_respond_not_implemented(method_call, nullptr);
}

}  // namespace

extern "C" GpuSurfacePlugin* gpu_surface_plugin_new(
    FlBinaryMessenger* messenger, FlEngine* engine) {
  if (messenger == nullptr) return nullptr;
  FlTextureRegistrar* registrar =
      engine != nullptr ? fl_engine_get_texture_registrar(engine) : nullptr;
  GpuSurfacePlugin* plugin = new (std::nothrow) GpuSurfacePlugin();
  if (plugin == nullptr) return nullptr;
  plugin->engine = engine;
  plugin->messenger = messenger;
  if (registrar != nullptr) {
    plugin->texture_registrar =
        FL_TEXTURE_REGISTRAR(g_object_ref(registrar));
  }
  plugin->codec = FL_METHOD_CODEC(fl_standard_method_codec_new());
  if (plugin->codec == nullptr) {
    if (plugin->texture_registrar != nullptr) {
      g_object_unref(plugin->texture_registrar);
    }
    delete plugin;
    return nullptr;
  }
  plugin->channel =
      fl_method_channel_new(messenger, kChannelName, plugin->codec);
  if (plugin->channel == nullptr) {
    g_object_unref(plugin->codec);
    if (plugin->texture_registrar != nullptr) {
      g_object_unref(plugin->texture_registrar);
    }
    delete plugin;
    return nullptr;
  }
  fl_method_channel_set_method_call_handler(plugin->channel, HandleMethodCall,
                                            plugin, nullptr);
  return plugin;
}

extern "C" void gpu_surface_plugin_dispose(GpuSurfacePlugin* plugin) {
  if (plugin == nullptr) return;
  if (plugin->channel != nullptr) {
    fl_method_channel_set_method_call_handler(plugin->channel, nullptr, nullptr,
                                              nullptr);
  }
  {
    std::lock_guard<std::mutex> lock(plugin->mutex);
    plugin->disposed = true;
    for (auto& pair : plugin->surfaces) {
      UnregisterAndFreeTexture(plugin, pair.second.get());
    }
    plugin->surfaces.clear();
    plugin->total_buffer_bytes = 0;
  }
  if (plugin->channel != nullptr) {
    g_object_unref(plugin->channel);
    plugin->channel = nullptr;
  }
  if (plugin->codec != nullptr) {
    g_object_unref(plugin->codec);
    plugin->codec = nullptr;
  }
  if (plugin->texture_registrar != nullptr) {
    g_object_unref(plugin->texture_registrar);
    plugin->texture_registrar = nullptr;
  }
  delete plugin;
}
