#include "webview_gtk_plugin.h"

#include <cairo.h>
#include <dlfcn.h>
#include <gdk/gdkkeysyms.h>
#include <gio/gio.h>
#include <gtk/gtk.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <ctime>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

// FlPixelBufferTexture subclass used by the optional texture/offscreen
// embedding path. WebKitGTK snapshots are converted to straight RGBA on the
// GTK main loop and handed to the Flutter render thread through copy_pixels().
struct WebViewTextureState {
  std::mutex mutex;
  std::shared_ptr<std::vector<uint8_t>> latest;
  std::shared_ptr<std::vector<uint8_t>> render_hold;
  uint32_t width = 0;
  uint32_t height = 0;
};

struct OffscreenTexture {
  FlPixelBufferTexture parent_instance;
  WebViewTextureState* state;
};

struct OffscreenTextureClass {
  FlPixelBufferTextureClass parent_class;
};

G_DEFINE_TYPE(OffscreenTexture, offscreen_texture,
              fl_pixel_buffer_texture_get_type())

namespace {

void SetTextureFrame(OffscreenTexture* texture, std::vector<uint8_t>&& rgba,
                     uint32_t width, uint32_t height) {
  if (texture == nullptr || texture->state == nullptr || width == 0 ||
      height == 0) {
    return;
  }
  auto frame = std::make_shared<std::vector<uint8_t>>(std::move(rgba));
  std::lock_guard<std::mutex> lock(texture->state->mutex);
  texture->state->latest = std::move(frame);
  texture->state->width = width;
  texture->state->height = height;
}

}  // namespace

static gboolean offscreen_texture_copy_pixels(FlPixelBufferTexture* texture,
                                              const uint8_t** buffer,
                                              uint32_t* width, uint32_t* height,
                                              GError** error) {
  if (texture == nullptr || buffer == nullptr || width == nullptr ||
      height == nullptr) {
    return FALSE;
  }
  OffscreenTexture* self = reinterpret_cast<OffscreenTexture*>(texture);
  if (self->state == nullptr) {
    return FALSE;
  }
  std::lock_guard<std::mutex> lock(self->state->mutex);
  if (!self->state->latest || self->state->latest->empty() ||
      self->state->width == 0 || self->state->height == 0) {
    if (error != nullptr) {
      g_set_error(error, G_IO_ERROR, G_IO_ERROR_FAILED,
                  "No WebView texture frame available yet");
    }
    return FALSE;
  }
  self->state->render_hold = self->state->latest;
  *buffer = self->state->render_hold->data();
  *width = self->state->width;
  *height = self->state->height;
  return TRUE;
}

static void offscreen_texture_finalize(GObject* object) {
  OffscreenTexture* self = reinterpret_cast<OffscreenTexture*>(object);
  delete self->state;
  self->state = nullptr;
  G_OBJECT_CLASS(offscreen_texture_parent_class)->finalize(object);
}

static void offscreen_texture_class_init(OffscreenTextureClass* klass) {
  G_OBJECT_CLASS(klass)->finalize = offscreen_texture_finalize;
  FL_PIXEL_BUFFER_TEXTURE_CLASS(klass)->copy_pixels =
      offscreen_texture_copy_pixels;
}

static void offscreen_texture_init(OffscreenTexture* self) {
  self->state = new WebViewTextureState();
}

namespace {

constexpr char kPageBridgeShim[] =
    "(function(){"
    "if(!window.__rustBrowserSendMessage){"
    "window.__rustBrowserSendMessage=function(channel,payload){"
    "var json;try{json=JSON.stringify(payload===undefined?null:payload);}"
    "catch(e){json='null';}"
    "try{"
    "if(window.webkit&&window.webkit.messageHandlers&&"
    "window.webkit.messageHandlers.rustBrowser){"
    "window.webkit.messageHandlers.rustBrowser.postMessage("
    "String(channel)+'\\n'+json);"
    "}"
    "}catch(e){}"
    "};}"
    "})();";

typedef struct _WebKitWebView WebKitWebView;
typedef struct _WebKitUserContentManager WebKitUserContentManager;
typedef struct _WebKitWebContext WebKitWebContext;
typedef struct _WebKitCookieManager WebKitCookieManager;
typedef struct _JSCValue JSCValue;
typedef struct _SoupCookie SoupCookie;
typedef struct _SoupMessageHeaders SoupMessageHeaders;

enum WebKitLoadEvent {
  kWebKitLoadStarted = 0,
  kWebKitLoadRedirected = 1,
  kWebKitLoadCommitted = 2,
  kWebKitLoadFinished = 3,
};

enum WebKitPolicyDecisionType {
  kWebKitPolicyDecisionNavigationAction = 0,
  kWebKitPolicyDecisionNewWindowAction = 1,
  kWebKitPolicyDecisionResponse = 2,
};

template <typename T>
bool LoadSymbol(void* handle, const char* name, T* out) {
  static_assert(sizeof(T) == sizeof(void*),
                "Function pointer size must match void*");
  if (handle == nullptr || out == nullptr) {
    return false;
  }
  dlerror();
  void* symbol = dlsym(handle, name);
  if (symbol == nullptr) {
    return false;
  }
  std::memcpy(out, &symbol, sizeof(symbol));
  return true;
}

struct WebKitApi {
  void* handle = nullptr;
  void* soup_handle = nullptr;
  void* jsc_handle = nullptr;
  bool loaded = false;

  // Required WebKitGTK symbols.
  GtkWidget* (*web_view_new)() = nullptr;
  void (*web_view_load_uri)(WebKitWebView*, const gchar*) = nullptr;
  void (*web_view_run_javascript)(WebKitWebView*, const gchar*, GCancellable*,
                                  GAsyncReadyCallback, gpointer) = nullptr;
  gpointer (*web_view_run_javascript_finish)(WebKitWebView*, GAsyncResult*,
                                             GError**) = nullptr;
  void (*web_view_go_back)(WebKitWebView*) = nullptr;
  void (*web_view_go_forward)(WebKitWebView*) = nullptr;
  gboolean (*web_view_can_go_back)(WebKitWebView*) = nullptr;
  gboolean (*web_view_can_go_forward)(WebKitWebView*) = nullptr;
  void (*web_view_reload)(WebKitWebView*) = nullptr;
  const gchar* (*web_view_get_uri)(WebKitWebView*) = nullptr;
  const gchar* (*web_view_get_title)(WebKitWebView*) = nullptr;
  void (*web_view_stop_loading)(WebKitWebView*) = nullptr;

  // JavaScriptCore conversion (resolved from WebKitGTK or libjavascriptcore).
  gchar* (*jsc_value_to_string)(JSCValue*) = nullptr;

  // Optional WebKitGTK symbols (guarded before every use).
  GtkWidget* (*web_view_new_with_user_content_manager)(
      WebKitUserContentManager*) = nullptr;
  WebKitUserContentManager* (*user_content_manager_new)() = nullptr;
  gboolean (*user_content_manager_register_script_message_handler)(
      WebKitUserContentManager*, const gchar*) = nullptr;
  gboolean (*user_content_manager_add_script)(WebKitUserContentManager*,
                                               gpointer) = nullptr;
  gpointer (*user_script_new)(const gchar*, int, int, const gchar* const*,
                              const gchar* const*) = nullptr;
  void (*user_script_unref)(gpointer) = nullptr;
  gpointer (*javascript_result_get_js_value)(gpointer) = nullptr;
  void (*javascript_result_unref)(gpointer) = nullptr;

  gpointer (*web_view_get_settings)(WebKitWebView*) = nullptr;
  void (*settings_set_enable_javascript)(gpointer, gboolean) = nullptr;
  void (*settings_set_allow_file_access_from_file_urls)(gpointer,
                                                        gboolean) = nullptr;
  void (*settings_set_allow_universal_access_from_file_urls)(gpointer,
                                                             gboolean) = nullptr;
  void (*settings_set_allow_top_navigation_to_data_urls)(gpointer,
                                                         gboolean) = nullptr;
  void (*settings_set_enable_html5_local_storage)(gpointer, gboolean) = nullptr;
  void (*settings_set_enable_html5_database)(gpointer, gboolean) = nullptr;
  void (*settings_set_enable_developer_extras)(gpointer, gboolean) = nullptr;
  void (*settings_set_enable_java)(gpointer, gboolean) = nullptr;
  void (*settings_set_enable_plugins)(gpointer, gboolean) = nullptr;
  void (*settings_set_enable_javascript_markup)(gpointer, gboolean) = nullptr;
  void (*settings_set_javascript_can_open_windows_automatically)(
      gpointer, gboolean) = nullptr;
  void (*settings_set_javascript_can_access_clipboard)(gpointer,
                                                       gboolean) = nullptr;
  void (*settings_set_enable_page_cache)(gpointer, gboolean) = nullptr;
  void (*settings_set_enable_dns_prefetching)(gpointer, gboolean) = nullptr;
  void (*settings_set_enable_offline_web_application_cache)(gpointer,
                                                            gboolean) = nullptr;
  void (*settings_set_allow_modal_dialogs)(gpointer, gboolean) = nullptr;

  // Offscreen snapshot API (WebKit2GTK >= 2.8); optional because older or
  // stripped runtimes may not export it. Region/options are passed as ints to
  // avoid depending on WebKit headers.
  void (*web_view_get_snapshot)(WebKitWebView*, int, int, GCancellable*,
                                GAsyncReadyCallback, gpointer) = nullptr;
  gpointer (*web_view_get_snapshot_finish)(WebKitWebView*, GAsyncResult*,
                                           GError**) = nullptr;

  // Optional navigation policy symbols for blocking non-http(s) navigations.
  gpointer (*navigation_policy_decision_get_navigation_action)(gpointer) =
      nullptr;
  gpointer (*navigation_action_get_request)(gpointer) = nullptr;
  const gchar* (*uri_request_get_uri)(gpointer) = nullptr;
  void (*policy_decision_ignore)(gpointer) = nullptr;

  // Top-level request headers: WebKitURIRequest owns a mutable
  // SoupMessageHeaders returned by webkit_uri_request_get_http_headers().
  gpointer (*uri_request_new)(const gchar*) = nullptr;
  void (*web_view_load_request)(WebKitWebView*, gpointer) = nullptr;
  gpointer (*uri_request_get_http_headers)(gpointer) = nullptr;
  void (*soup_message_headers_replace)(gpointer, const gchar*,
                                       const gchar*) = nullptr;

  // Native cookie store via WebKitCookieManager + libsoup.
  gpointer (*web_view_get_context)(WebKitWebView*) = nullptr;
  gpointer (*web_context_get_cookie_manager)(gpointer) = nullptr;
  void (*cookie_manager_add_cookie)(gpointer, gpointer, GCancellable*,
                                    GAsyncReadyCallback, gpointer) = nullptr;
  gboolean (*cookie_manager_add_cookie_finish)(gpointer, GAsyncResult*,
                                               GError**) = nullptr;
  gpointer (*soup_cookie_new)(const gchar*, const gchar*, const gchar*,
                              const gchar*, gint) = nullptr;
  void (*soup_cookie_set_secure)(gpointer, gboolean) = nullptr;
  void (*soup_cookie_set_http_only)(gpointer, gboolean) = nullptr;
  void (*soup_cookie_set_same_site_policy)(gpointer, int) = nullptr;
  void (*soup_cookie_free)(gpointer) = nullptr;
};

struct CookieData {
  std::string name;
  std::string value;
  std::string domain;
  std::string path = "/";
  bool secure = false;
  bool http_only = false;
  std::string same_site = "Lax";
  long long expires_at = 0;
  bool has_expires = false;
};

struct WebViewEntry {
  WebViewGtkPlugin* plugin = nullptr;
  std::string view_id;
  // Fallback top-level window; null when embedded in the Flutter overlay.
  GtkWidget* window = nullptr;
  GtkWidget* webview = nullptr;
  WebKitUserContentManager* content_manager = nullptr;
  bool embedded = false;
  bool has_bounds = false;
  int bounds_x = 0;
  int bounds_y = 0;
  int bounds_w = 0;
  int bounds_h = 0;
  bool visible = true;
  bool cookie_manager_available = false;
  // Optional Flutter texture rendering (offscreen WebKitGTK + snapshots).
  bool texture_mode = false;
  GtkWidget* offscreen_window = nullptr;
  OffscreenTexture* texture = nullptr;
  int64_t texture_id = -1;
  guint snapshot_timer_id = 0;
  gint64 snapshot_started_us = 0;
  int snapshot_error_count = 0;
  std::shared_ptr<std::atomic<bool>> snapshot_in_flight;
  std::shared_ptr<std::atomic<bool>> texture_active;
  std::string current_url;
  std::string current_title;
  std::map<std::string, std::string> headers;
  std::vector<CookieData> cookies;
};

}  // namespace

struct _WebViewGtkPlugin {
  FlBinaryMessenger* messenger = nullptr;
  FlMethodChannel* channel = nullptr;
  FlMethodCodec* codec = nullptr;
  GtkWindow* parent_window = nullptr;
  WebKitApi api;
  GtkWidget* overlay_layer = nullptr;
  gulong overlay_allocate_handler = 0;
  // Borrowed from FlEngine; an extra ref is held while set so texture
  // unregistration stays valid during teardown. Null unless the runner calls
  // webview_gtk_plugin_set_texture_registrar().
  FlTextureRegistrar* texture_registrar = nullptr;
  std::map<std::string, WebViewEntry*> views;
};

namespace {

bool IsHttpUrl(const std::string& raw) {
  std::string url = raw;
  size_t begin = url.find_first_not_of(" \t\r\n");
  if (begin == std::string::npos) {
    return false;
  }
  url = url.substr(begin);
  size_t end = url.find_last_not_of(" \t\r\n");
  if (end == std::string::npos) {
    return false;
  }
  url = url.substr(0, end + 1);
  if (url.empty()) {
    return false;
  }
  for (char c : url) {
    unsigned char uc = static_cast<unsigned char>(c);
    if (uc <= 0x20 || uc == 0x7F) {
      return false;
    }
  }
  std::string lower = url;
  std::transform(lower.begin(), lower.end(), lower.begin(),
                 [](unsigned char c) {
                   return static_cast<char>(g_ascii_tolower(c));
                 });
  bool http = lower.rfind("http://", 0) == 0;
  bool https = lower.rfind("https://", 0) == 0;
  if (!http && !https) {
    return false;
  }
  size_t host_start = lower.find("://") + 3;
  if (host_start >= lower.size()) {
    return false;
  }
  char host_first = lower[host_start];
  if (host_first == '/' || host_first == '?' || host_first == '#' ||
      host_first == ':') {
    return false;
  }
  return true;
}

std::string JsQuote(const std::string& value) {
  std::string out = "\"";
  for (unsigned char c : value) {
    switch (c) {
      case '"':
        out += "\\\"";
        break;
      case '\\':
        out += "\\\\";
        break;
      case '\n':
        out += "\\n";
        break;
      case '\r':
        out += "\\r";
        break;
      case '\t':
        out += "\\t";
        break;
      default:
        if (c < 0x20) {
          char buffer[8];
          g_snprintf(buffer, sizeof(buffer), "\\u%04x", c);
          out += buffer;
        } else {
          out += static_cast<char>(c);
        }
        break;
    }
  }
  out += "\"";
  return out;
}

bool LoadWebKitApi(WebKitApi* api) {
  if (api == nullptr) {
    return false;
  }
  const char* libraries[] = {
      "libwebkit2gtk-4.1.so.0",
      "libwebkit2gtk-4.0.so.0",
  };
  int selected = -1;
  for (int i = 0; i < 2; i++) {
    void* handle = dlopen(libraries[i], RTLD_NOW | RTLD_GLOBAL);
    if (handle != nullptr) {
      api->handle = handle;
      selected = i;
      break;
    }
  }
  if (api->handle == nullptr) {
    return false;
  }

  bool required_ok = true;
  required_ok &= LoadSymbol(api->handle, "webkit_web_view_new",
                            &api->web_view_new);
  required_ok &= LoadSymbol(api->handle, "webkit_web_view_load_uri",
                            &api->web_view_load_uri);
  required_ok &= LoadSymbol(api->handle, "webkit_web_view_run_javascript",
                            &api->web_view_run_javascript);
  required_ok &=
      LoadSymbol(api->handle, "webkit_web_view_run_javascript_finish",
                 &api->web_view_run_javascript_finish);
  required_ok &=
      LoadSymbol(api->handle, "webkit_web_view_go_back", &api->web_view_go_back);
  required_ok &= LoadSymbol(api->handle, "webkit_web_view_go_forward",
                            &api->web_view_go_forward);
  required_ok &= LoadSymbol(api->handle, "webkit_web_view_can_go_back",
                            &api->web_view_can_go_back);
  required_ok &= LoadSymbol(api->handle, "webkit_web_view_can_go_forward",
                            &api->web_view_can_go_forward);
  required_ok &=
      LoadSymbol(api->handle, "webkit_web_view_reload", &api->web_view_reload);
  required_ok &=
      LoadSymbol(api->handle, "webkit_web_view_get_uri", &api->web_view_get_uri);
  required_ok &= LoadSymbol(api->handle, "webkit_web_view_get_title",
                            &api->web_view_get_title);
  required_ok &= LoadSymbol(api->handle, "webkit_web_view_stop_loading",
                            &api->web_view_stop_loading);

  if (!required_ok) {
    dlclose(api->handle);
    api->handle = nullptr;
    return false;
  }

  if (!LoadSymbol(api->handle, "jsc_value_to_string",
                  &api->jsc_value_to_string)) {
    const char* jsc_libraries[] = {
        "libjavascriptcoregtk-4.1.so.0",
        "libjavascriptcoregtk-4.0.so.0",
    };
    for (const char* library : jsc_libraries) {
      void* jsc_handle = dlopen(library, RTLD_NOW | RTLD_GLOBAL);
      if (jsc_handle == nullptr) {
        continue;
      }
      if (LoadSymbol(jsc_handle, "jsc_value_to_string",
                     &api->jsc_value_to_string)) {
        api->jsc_handle = jsc_handle;
        break;
      }
      dlclose(jsc_handle);
    }
  }
  if (api->jsc_value_to_string == nullptr) {
    dlclose(api->handle);
    api->handle = nullptr;
    return false;
  }

  // libsoup ABI must match the loaded WebKitGTK: 4.1 uses libsoup-3.0 and
  // 4.0 uses libsoup-2.4. Only matching libraries are opened first; the other
  // name is a last-resort fallback if a distributor renames internals.
  const char* soup_primary =
      selected == 0 ? "libsoup-3.0.so.0" : "libsoup-2.4.so.2";
  const char* soup_secondary =
      selected == 0 ? "libsoup-2.4.so.2" : "libsoup-3.0.so.0";
  const char* soup_libraries[] = {soup_primary, soup_secondary};
  for (const char* library : soup_libraries) {
    void* soup_handle = dlopen(library, RTLD_NOW | RTLD_GLOBAL);
    if (soup_handle != nullptr) {
      api->soup_handle = soup_handle;
      break;
    }
  }

  LoadSymbol(api->handle,
             "webkit_web_view_new_with_user_content_manager",
             &api->web_view_new_with_user_content_manager);
  LoadSymbol(api->handle, "webkit_user_content_manager_new",
             &api->user_content_manager_new);
  LoadSymbol(api->handle,
             "webkit_user_content_manager_register_script_message_handler",
             &api->user_content_manager_register_script_message_handler);
  LoadSymbol(api->handle, "webkit_user_content_manager_add_script",
             &api->user_content_manager_add_script);
  LoadSymbol(api->handle, "webkit_user_script_new", &api->user_script_new);
  LoadSymbol(api->handle, "webkit_user_script_unref", &api->user_script_unref);
  LoadSymbol(api->handle, "webkit_javascript_result_get_js_value",
             &api->javascript_result_get_js_value);
  LoadSymbol(api->handle, "webkit_javascript_result_unref",
             &api->javascript_result_unref);

  LoadSymbol(api->handle, "webkit_web_view_get_settings",
             &api->web_view_get_settings);
  LoadSymbol(api->handle, "webkit_settings_set_enable_javascript",
             &api->settings_set_enable_javascript);
  LoadSymbol(api->handle,
             "webkit_settings_set_allow_file_access_from_file_urls",
             &api->settings_set_allow_file_access_from_file_urls);
  LoadSymbol(api->handle,
             "webkit_settings_set_allow_universal_access_from_file_urls",
             &api->settings_set_allow_universal_access_from_file_urls);
  LoadSymbol(api->handle,
             "webkit_settings_set_allow_top_navigation_to_data_urls",
             &api->settings_set_allow_top_navigation_to_data_urls);
  LoadSymbol(api->handle, "webkit_settings_set_enable_html5_local_storage",
             &api->settings_set_enable_html5_local_storage);
  LoadSymbol(api->handle, "webkit_settings_set_enable_html5_database",
             &api->settings_set_enable_html5_database);
  LoadSymbol(api->handle, "webkit_settings_set_enable_developer_extras",
             &api->settings_set_enable_developer_extras);
  LoadSymbol(api->handle, "webkit_settings_set_enable_java",
             &api->settings_set_enable_java);
  LoadSymbol(api->handle, "webkit_settings_set_enable_plugins",
             &api->settings_set_enable_plugins);
  LoadSymbol(api->handle, "webkit_settings_set_enable_javascript_markup",
             &api->settings_set_enable_javascript_markup);
  LoadSymbol(
      api->handle,
      "webkit_settings_set_javascript_can_open_windows_automatically",
      &api->settings_set_javascript_can_open_windows_automatically);
  LoadSymbol(api->handle,
             "webkit_settings_set_javascript_can_access_clipboard",
             &api->settings_set_javascript_can_access_clipboard);
  LoadSymbol(api->handle, "webkit_settings_set_enable_page_cache",
             &api->settings_set_enable_page_cache);
  LoadSymbol(api->handle, "webkit_settings_set_enable_dns_prefetching",
             &api->settings_set_enable_dns_prefetching);
  LoadSymbol(api->handle,
             "webkit_settings_set_enable_offline_web_application_cache",
             &api->settings_set_enable_offline_web_application_cache);
  LoadSymbol(api->handle, "webkit_settings_set_allow_modal_dialogs",
             &api->settings_set_allow_modal_dialogs);

  LoadSymbol(api->handle, "webkit_web_view_get_snapshot",
             &api->web_view_get_snapshot);
  LoadSymbol(api->handle, "webkit_web_view_get_snapshot_finish",
             &api->web_view_get_snapshot_finish);
  LoadSymbol(api->handle,
             "webkit_navigation_policy_decision_get_navigation_action",
             &api->navigation_policy_decision_get_navigation_action);
  LoadSymbol(api->handle, "webkit_navigation_action_get_request",
             &api->navigation_action_get_request);
  LoadSymbol(api->handle, "webkit_uri_request_get_uri",
             &api->uri_request_get_uri);
  LoadSymbol(api->handle, "webkit_policy_decision_ignore",
             &api->policy_decision_ignore);

  LoadSymbol(api->handle, "webkit_uri_request_new", &api->uri_request_new);
  LoadSymbol(api->handle, "webkit_web_view_load_request",
             &api->web_view_load_request);
  LoadSymbol(api->handle, "webkit_uri_request_get_http_headers",
             &api->uri_request_get_http_headers);
  LoadSymbol(api->handle, "webkit_web_view_get_context",
             &api->web_view_get_context);
  LoadSymbol(api->handle, "webkit_web_context_get_cookie_manager",
             &api->web_context_get_cookie_manager);
  LoadSymbol(api->handle, "webkit_cookie_manager_add_cookie",
             &api->cookie_manager_add_cookie);
  LoadSymbol(api->handle, "webkit_cookie_manager_add_cookie_finish",
             &api->cookie_manager_add_cookie_finish);

  if (api->soup_handle != nullptr) {
    LoadSymbol(api->soup_handle, "soup_message_headers_replace",
               &api->soup_message_headers_replace);
    LoadSymbol(api->soup_handle, "soup_cookie_new", &api->soup_cookie_new);
    LoadSymbol(api->soup_handle, "soup_cookie_set_secure",
               &api->soup_cookie_set_secure);
    LoadSymbol(api->soup_handle, "soup_cookie_set_http_only",
               &api->soup_cookie_set_http_only);
    LoadSymbol(api->soup_handle, "soup_cookie_set_same_site_policy",
               &api->soup_cookie_set_same_site_policy);
    LoadSymbol(api->soup_handle, "soup_cookie_free", &api->soup_cookie_free);
  }

  api->loaded = true;
  return true;
}

// The WebKitGTK ABI is loaded once per process and intentionally not dlclose'd:
// asynchronous JavaScript and cookie callbacks can still be pending when a
// plugin instance is disposed. The memory cost is one library handle.
WebKitApi& GetWebKitApi() {
  struct ApiHolder {
    WebKitApi api;
    ApiHolder() { LoadWebKitApi(&api); }
  };
  static ApiHolder holder;
  return holder.api;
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

bool FieldBool(FlValue* map, const char* key, bool fallback) {
  FlValue* value = LookupField(map, key);
  if (value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_BOOL) {
    return fl_value_get_bool(value);
  }
  return fallback;
}

long long FieldInt(FlValue* map, const char* key, long long fallback) {
  FlValue* value = LookupField(map, key);
  if (value == nullptr) {
    return fallback;
  }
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
  if (value == nullptr) {
    return fallback;
  }
  if (fl_value_get_type(value) == FL_VALUE_TYPE_FLOAT) {
    return fl_value_get_float(value);
  }
  if (fl_value_get_type(value) == FL_VALUE_TYPE_INT) {
    return static_cast<double>(fl_value_get_int(value));
  }
  return fallback;
}

std::map<std::string, std::string> ParseHeaders(FlValue* args,
                                                const char* key) {
  std::map<std::string, std::string> headers;
  FlValue* map = LookupField(args, key);
  if (map == nullptr || fl_value_get_type(map) != FL_VALUE_TYPE_MAP) {
    return headers;
  }
  size_t length = fl_value_get_length(map);
  for (size_t i = 0; i < length; i++) {
    FlValue* map_key = fl_value_get_map_key(map, i);
    FlValue* map_value = fl_value_get_map_value(map, i);
    if (fl_value_get_type(map_key) == FL_VALUE_TYPE_STRING &&
        fl_value_get_type(map_value) == FL_VALUE_TYPE_STRING) {
      headers[fl_value_get_string(map_key)] = fl_value_get_string(map_value);
    }
  }
  return headers;
}

std::vector<CookieData> ParseCookies(FlValue* args, const char* key) {
  std::vector<CookieData> cookies;
  FlValue* list = LookupField(args, key);
  if (list == nullptr || fl_value_get_type(list) != FL_VALUE_TYPE_LIST) {
    return cookies;
  }
  size_t length = fl_value_get_length(list);
  for (size_t i = 0; i < length; i++) {
    FlValue* item = fl_value_get_list_value(list, i);
    if (fl_value_get_type(item) != FL_VALUE_TYPE_MAP) {
      continue;
    }
    CookieData cookie;
    cookie.name = FieldString(item, "name");
    if (cookie.name.empty()) {
      continue;
    }
    cookie.value = FieldString(item, "value");
    cookie.domain = FieldString(item, "domain");
    cookie.path = FieldString(item, "path", "/");
    if (cookie.path.empty()) {
      cookie.path = "/";
    }
    cookie.secure = FieldBool(item, "secure", false);
    cookie.http_only = FieldBool(item, "httpOnly", false);
    cookie.same_site = FieldString(item, "sameSite", "Lax");
    FlValue* expires = LookupField(item, "expiresAt");
    if (expires != nullptr) {
      if (fl_value_get_type(expires) == FL_VALUE_TYPE_INT) {
        cookie.expires_at = static_cast<long long>(fl_value_get_int(expires));
        cookie.has_expires = true;
      } else if (fl_value_get_type(expires) == FL_VALUE_TYPE_FLOAT) {
        cookie.expires_at =
            static_cast<long long>(fl_value_get_float(expires));
        cookie.has_expires = true;
      }
    }
    cookies.push_back(cookie);
  }
  return cookies;
}

void MergeCookies(std::vector<CookieData>* target,
                  const std::vector<CookieData>& incoming) {
  if (target == nullptr) {
    return;
  }
  for (const CookieData& cookie : incoming) {
    bool replaced = false;
    for (CookieData& existing : *target) {
      if (existing.name == cookie.name && existing.domain == cookie.domain &&
          existing.path == cookie.path) {
        existing = cookie;
        replaced = true;
        break;
      }
    }
    if (!replaced) {
      target->push_back(cookie);
    }
  }
}

void RespondSuccess(FlMethodCall* call, FlValue* value) {
  GError* error = nullptr;
  if (!fl_method_call_respond_success(call, value, &error)) {
    if (error != nullptr) {
      g_warning("Failed to send WebView success response: %s", error->message);
      g_error_free(error);
    }
  }
  if (value != nullptr) {
    fl_value_unref(value);
  }
}

void RespondError(FlMethodCall* call, const char* code, const std::string& msg) {
  GError* error = nullptr;
  if (!fl_method_call_respond_error(call, code, msg.c_str(), nullptr, &error)) {
    if (error != nullptr) {
      g_warning("Failed to send WebView error response: %s", error->message);
      g_error_free(error);
    }
  }
}

void RespondAvailability(FlMethodCall* call, bool available,
                         const std::string& reason,
                         bool texture_embedding = false) {
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "available", fl_value_new_bool(available));
  fl_value_set_string_take(map, "textureEmbedding",
                           fl_value_new_bool(texture_embedding));
  fl_value_set_string_take(map, "embeddedTexture",
                           fl_value_new_bool(texture_embedding));
  if (!reason.empty()) {
    fl_value_set_string_take(map, "reason", fl_value_new_string(reason.c_str()));
  }
  RespondSuccess(call, map);
}

void EmitEvent(WebViewGtkPlugin* plugin, const char* method, FlValue* args) {
  if (plugin == nullptr || plugin->channel == nullptr) {
    if (args != nullptr) {
      fl_value_unref(args);
    }
    return;
  }
  fl_method_channel_invoke_method(plugin->channel, method, args, nullptr,
                                  nullptr, nullptr);
  if (args != nullptr) {
    fl_value_unref(args);
  }
}

void EmitPageEvent(WebViewEntry* entry, const char* method, const char* key,
                   const std::string& value) {
  if (entry == nullptr || entry->plugin == nullptr) {
    return;
  }
  FlValue* args = fl_value_new_map();
  fl_value_set_string_take(args, "viewId",
                           fl_value_new_string(entry->view_id.c_str()));
  fl_value_set_string_take(args, key, fl_value_new_string(value.c_str()));
  EmitEvent(entry->plugin, method, args);
}

void EmitError(WebViewEntry* entry, int code, const std::string& description,
               const std::string& url) {
  if (entry == nullptr || entry->plugin == nullptr) {
    return;
  }
  FlValue* args = fl_value_new_map();
  fl_value_set_string_take(args, "viewId",
                           fl_value_new_string(entry->view_id.c_str()));
  fl_value_set_string_take(args, "code", fl_value_new_int(code));
  fl_value_set_string_take(args, "description",
                           fl_value_new_string(description.c_str()));
  if (!url.empty()) {
    fl_value_set_string_take(args, "url", fl_value_new_string(url.c_str()));
  }
  fl_value_set_string_take(args, "isMainFrame", fl_value_new_bool(TRUE));
  EmitEvent(entry->plugin, "onError", args);
}

void EmitMessage(WebViewEntry* entry, const std::string& channel,
                 const std::string& payload) {
  if (entry == nullptr || entry->plugin == nullptr) {
    return;
  }
  FlValue* args = fl_value_new_map();
  fl_value_set_string_take(args, "viewId",
                           fl_value_new_string(entry->view_id.c_str()));
  fl_value_set_string_take(args, "channel",
                           fl_value_new_string(channel.c_str()));
  fl_value_set_string_take(args, "payload",
                           fl_value_new_string(payload.c_str()));
  if (!entry->current_url.empty()) {
    fl_value_set_string_take(args, "origin",
                             fl_value_new_string(entry->current_url.c_str()));
  }
  EmitEvent(entry->plugin, "onMessage", args);
}

gchar* JsResultToString(WebKitApi* api, gpointer result,
                        bool release_result) {
  if (api == nullptr || result == nullptr) {
    return nullptr;
  }
  if (api->javascript_result_get_js_value != nullptr &&
      api->javascript_result_unref != nullptr) {
    JSCValue* value =
        static_cast<JSCValue*>(api->javascript_result_get_js_value(result));
    gchar* text = nullptr;
    if (value != nullptr && api->jsc_value_to_string != nullptr) {
      text = api->jsc_value_to_string(value);
    }
    if (release_result) {
      api->javascript_result_unref(result);
    }
    return text;
  }
  gchar* text = nullptr;
  if (api->jsc_value_to_string != nullptr) {
    text = api->jsc_value_to_string(static_cast<JSCValue*>(result));
  }
  if (release_result) {
    g_object_unref(result);
  }
  return text;
}

struct EvalContext {
  FlMethodCall* call = nullptr;
};

void OnJavascriptFinished(GObject* source_object, GAsyncResult* result,
                          gpointer user_data) {
  EvalContext* context = static_cast<EvalContext*>(user_data);
  if (context == nullptr) {
    return;
  }
  WebKitApi& api = GetWebKitApi();
  FlMethodCall* call = context->call;
  GError* error = nullptr;
  gpointer js_result = nullptr;
  if (api.web_view_run_javascript_finish != nullptr) {
    js_result = api.web_view_run_javascript_finish(
        reinterpret_cast<WebKitWebView*>(source_object), result, &error);
  }
  if (error != nullptr || js_result == nullptr) {
    std::string message =
        error != nullptr ? std::string(error->message) : "JavaScript failed";
    RespondError(call, "WEBVIEW_ERROR", message);
  } else {
    gchar* text = JsResultToString(&api, js_result, true);
    if (text != nullptr) {
      FlValue* value = fl_value_new_string(text);
      RespondSuccess(call, value);
      g_free(text);
    } else {
      RespondSuccess(call, fl_value_new_null());
    }
  }
  if (error != nullptr) {
    g_error_free(error);
  }
  if (call != nullptr) {
    g_object_unref(call);
  }
  delete context;
}

void OnJavascriptIgnored(GObject* source_object, GAsyncResult* result,
                         gpointer user_data) {
  (void)user_data;
  WebKitApi& api = GetWebKitApi();
  if (api.web_view_run_javascript_finish == nullptr) {
    return;
  }
  GError* error = nullptr;
  gpointer value = api.web_view_run_javascript_finish(
      reinterpret_cast<WebKitWebView*>(source_object), result, &error);
  if (value != nullptr) {
    if (api.javascript_result_get_js_value != nullptr &&
        api.javascript_result_unref != nullptr) {
      api.javascript_result_unref(value);
    } else {
      g_object_unref(value);
    }
  }
  if (error != nullptr) {
    g_error_free(error);
  }
}

void RunJavascriptNoResult(WebViewEntry* entry, const std::string& script) {
  if (entry == nullptr || entry->plugin == nullptr ||
      entry->webview == nullptr) {
    return;
  }
  WebKitApi& api = entry->plugin->api;
  if (api.web_view_run_javascript == nullptr) {
    return;
  }
  api.web_view_run_javascript(reinterpret_cast<WebKitWebView*>(entry->webview),
                              script.c_str(), nullptr, OnJavascriptIgnored,
                              nullptr);
}

void InjectPageShim(WebViewEntry* entry) {
  RunJavascriptNoResult(entry, kPageBridgeShim);
}

bool IsSafeHeaderName(const std::string& name) {
  if (name.empty()) {
    return false;
  }
  for (unsigned char c : name) {
    bool ok = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') ||
              (c >= 'a' && c <= 'z') ||
              std::strchr("!#$%&'*+-.^_`|~", static_cast<int>(c)) != nullptr;
    if (!ok) {
      return false;
    }
  }
  return true;
}

bool IsSafeHeaderValue(const std::string& value) {
  for (unsigned char c : value) {
    if (c == '\r' || c == '\n' || c == '\0' || c == 0x7F) {
      return false;
    }
  }
  return true;
}

void LoadWebViewUrl(WebKitApi* api, WebKitWebView* webview,
                    const std::string& url,
                    const std::map<std::string, std::string>& headers) {
  if (api == nullptr || webview == nullptr) {
    return;
  }
  if (!headers.empty() && api->uri_request_new != nullptr &&
      api->uri_request_get_http_headers != nullptr &&
      api->soup_message_headers_replace != nullptr &&
      api->web_view_load_request != nullptr) {
    gpointer request = api->uri_request_new(url.c_str());
    if (request != nullptr) {
      gpointer message_headers = api->uri_request_get_http_headers(request);
      if (message_headers != nullptr) {
        for (const auto& pair : headers) {
          if (IsSafeHeaderName(pair.first) &&
              IsSafeHeaderValue(pair.second)) {
            api->soup_message_headers_replace(
                message_headers, pair.first.c_str(), pair.second.c_str());
          }
        }
      }
      api->web_view_load_request(webview, request);
      g_object_unref(request);
      return;
    }
  }
  if (api->web_view_load_uri != nullptr) {
    api->web_view_load_uri(webview, url.c_str());
  }
}

bool CanUseCookieManager(WebKitApi* api, WebKitWebView* webview) {
  if (api == nullptr || webview == nullptr) {
    return false;
  }
  if (api->web_view_get_context == nullptr ||
      api->web_context_get_cookie_manager == nullptr ||
      api->cookie_manager_add_cookie == nullptr ||
      api->cookie_manager_add_cookie_finish == nullptr ||
      api->soup_cookie_new == nullptr ||
      api->soup_cookie_set_secure == nullptr ||
      api->soup_cookie_set_http_only == nullptr) {
    return false;
  }
  gpointer context = api->web_view_get_context(webview);
  if (context == nullptr) {
    return false;
  }
  return api->web_context_get_cookie_manager(context) != nullptr;
}

std::string BuildCookieScript(const std::vector<CookieData>& cookies);

struct CookieBatch {
  WebKitWebView* webview = nullptr;
  FlMethodCall* call = nullptr;
  std::string load_url;
  std::map<std::string, std::string> headers;
  bool navigate = false;
  int pending = 0;
};

void FinishCookieBatch(CookieBatch* batch) {
  if (batch == nullptr) {
    return;
  }
  WebKitApi& api = GetWebKitApi();
  if (batch->navigate && batch->webview != nullptr &&
      !batch->load_url.empty()) {
    LoadWebViewUrl(&api, batch->webview, batch->load_url, batch->headers);
  }
  if (batch->call != nullptr) {
    RespondSuccess(batch->call, nullptr);
    g_object_unref(batch->call);
  }
  if (batch->webview != nullptr) {
    g_object_unref(batch->webview);
  }
  delete batch;
}

void OnCookieAdded(GObject* source_object, GAsyncResult* result,
                   gpointer user_data) {
  CookieBatch* batch = static_cast<CookieBatch*>(user_data);
  if (batch == nullptr) {
    return;
  }
  WebKitApi& api = GetWebKitApi();
  GError* error = nullptr;
  if (api.cookie_manager_add_cookie_finish != nullptr) {
    api.cookie_manager_add_cookie_finish(
        reinterpret_cast<gpointer>(source_object), result, &error);
  }
  if (error != nullptr) {
    g_warning("WebView cookie add failed: %s", error->message);
    g_error_free(error);
  }
  batch->pending--;
  if (batch->pending <= 0) {
    FinishCookieBatch(batch);
  }
}

int SameSitePolicyValue(const std::string& same_site) {
  std::string lower = same_site;
  std::transform(lower.begin(), lower.end(), lower.begin(),
                 [](unsigned char c) {
                   return static_cast<char>(g_ascii_tolower(c));
                 });
  if (lower == "strict") {
    return 2;
  }
  if (lower == "none") {
    return 0;
  }
  return 1;
}

// Queues cookies into the native WebKitCookieManager. Returns false when the
// native cookie-store symbols are unavailable so the caller can use the
// document.cookie fallback for non-HttpOnly cookies. On success ownership of
// |call_for_response| is consumed and its response is sent once all cookies
// (and the optional navigation) complete.
bool QueueCookies(WebViewGtkPlugin* plugin, WebViewEntry* entry,
                  const std::vector<CookieData>& cookies,
                  FlMethodCall* call_for_response,
                  const std::string& navigate_url, bool navigate) {
  if (plugin == nullptr || entry == nullptr || entry->webview == nullptr) {
    return false;
  }
  WebKitApi& api = GetWebKitApi();
  WebKitWebView* webview = reinterpret_cast<WebKitWebView*>(entry->webview);
  if (!CanUseCookieManager(&api, webview)) {
    return false;
  }
  gpointer context = api.web_view_get_context(webview);
  gpointer manager = api.web_context_get_cookie_manager(context);
  if (manager == nullptr) {
    return false;
  }

  CookieBatch* batch = new CookieBatch();
  batch->webview = reinterpret_cast<WebKitWebView*>(g_object_ref(entry->webview));
  batch->call = call_for_response != nullptr
                    ? FL_METHOD_CALL(g_object_ref(call_for_response))
                    : nullptr;
  batch->load_url = navigate_url;
  batch->headers = entry->headers;
  batch->navigate = navigate;

  for (const CookieData& cookie : cookies) {
    if (cookie.name.empty() || cookie.domain.empty()) {
      continue;
    }
    gint max_age = -1;
    if (cookie.has_expires && cookie.expires_at > 0) {
      long long now = static_cast<long long>(time(nullptr));
      long long remaining = cookie.expires_at - now;
      if (remaining <= 0) {
        continue;
      }
      max_age = remaining > 2147483647LL ? 2147483647
                                         : static_cast<gint>(remaining);
    }
    std::string path = cookie.path.empty() ? "/" : cookie.path;
    gpointer soup_cookie =
        api.soup_cookie_new(cookie.name.c_str(), cookie.value.c_str(),
                            cookie.domain.c_str(), path.c_str(), max_age);
    if (soup_cookie == nullptr) {
      continue;
    }
    api.soup_cookie_set_secure(soup_cookie, cookie.secure ? TRUE : FALSE);
    api.soup_cookie_set_http_only(soup_cookie, cookie.http_only ? TRUE : FALSE);
    if (api.soup_cookie_set_same_site_policy != nullptr) {
      api.soup_cookie_set_same_site_policy(
          soup_cookie, SameSitePolicyValue(cookie.same_site));
    }
    batch->pending++;
    // WebKitCookieManager takes ownership of the SoupCookie on success.
    api.cookie_manager_add_cookie(manager, soup_cookie, nullptr, OnCookieAdded,
                                  batch);
  }

  if (batch->pending == 0) {
    // No valid cookies were queued: still complete the navigation/response.
    FinishCookieBatch(batch);
  }
  return true;
}

std::string BuildCookieScript(const std::vector<CookieData>& cookies) {
  std::string script;
  for (const CookieData& cookie : cookies) {
    if (cookie.name.empty() || cookie.http_only) {
      // document.cookie cannot set HttpOnly cookies; skip rather than
      // downgrading an HttpOnly cookie to script-visible storage.
      continue;
    }
    std::string cookie_pair = cookie.name + "=" + cookie.value;
    cookie_pair += "; Path=" + (cookie.path.empty() ? "/" : cookie.path);
    if (!cookie.domain.empty()) {
      cookie_pair += "; Domain=" + cookie.domain;
    }
    if (cookie.secure) {
      cookie_pair += "; Secure";
    }
    if (!cookie.same_site.empty()) {
      cookie_pair += "; SameSite=" + cookie.same_site;
    }
    if (cookie.has_expires && cookie.expires_at > 0) {
      time_t expires = static_cast<time_t>(cookie.expires_at);
      struct tm utc;
      if (gmtime_r(&expires, &utc) != nullptr) {
        char buffer[64];
        if (strftime(buffer, sizeof(buffer), "%a, %d %b %Y %H:%M:%S GMT",
                     &utc) > 0) {
          cookie_pair += "; Expires=";
          cookie_pair += buffer;
        }
      }
    }
    std::string quoted = "\"";
    for (unsigned char c : cookie_pair) {
      switch (c) {
        case '"':
          quoted += "\\\"";
          break;
        case '\\':
          quoted += "\\\\";
          break;
        case '\n':
          quoted += "\\n";
          break;
        case '\r':
          quoted += "\\r";
          break;
        case '\t':
          quoted += "\\t";
          break;
        default:
          if (c < 0x20) {
            char buffer[8];
            g_snprintf(buffer, sizeof(buffer), "\\u%04x", c);
            quoted += buffer;
          } else {
            quoted += static_cast<char>(c);
          }
          break;
      }
    }
    quoted += "\"";
    script += "try{document.cookie=" + quoted + ";}catch(e){}\n";
  }
  return script;
}

void ApplyStoredCookies(WebViewEntry* entry) {
  if (entry == nullptr || entry->cookies.empty() ||
      entry->cookie_manager_available) {
    return;
  }
  std::string script = BuildCookieScript(entry->cookies);
  if (!script.empty()) {
    RunJavascriptNoResult(entry, script);
  }
}

void OnLoadChanged(WebKitWebView* webview, WebKitLoadEvent load_event,
                   gpointer user_data) {
  WebViewEntry* entry = static_cast<WebViewEntry*>(user_data);
  if (entry == nullptr || entry->plugin == nullptr) {
    return;
  }
  WebKitApi& api = entry->plugin->api;
  const gchar* uri =
      api.web_view_get_uri != nullptr ? api.web_view_get_uri(webview) : nullptr;
  std::string url = uri != nullptr ? std::string(uri) : std::string();
  if (load_event == kWebKitLoadStarted) {
    if (!url.empty()) {
      entry->current_url = url;
    }
    EmitPageEvent(entry, "onPageStarted", "url", url);
    EmitPageEvent(entry, "onUrlChanged", "url", url);
  } else if (load_event == kWebKitLoadCommitted) {
    if (!url.empty()) {
      entry->current_url = url;
    }
    InjectPageShim(entry);
    ApplyStoredCookies(entry);
  } else if (load_event == kWebKitLoadFinished) {
    if (!url.empty()) {
      entry->current_url = url;
    }
    InjectPageShim(entry);
    ApplyStoredCookies(entry);
    EmitPageEvent(entry, "onPageFinished", "url", url);
    const gchar* title = api.web_view_get_title != nullptr
                             ? api.web_view_get_title(webview)
                             : nullptr;
    if (title != nullptr && title[0] != '\0') {
      entry->current_title = title;
      EmitPageEvent(entry, "onTitleChanged", "title", entry->current_title);
    }
  }
}

void OnNotifyUri(GObject* object, GParamSpec* pspec, gpointer user_data) {
  (void)pspec;
  WebViewEntry* entry = static_cast<WebViewEntry*>(user_data);
  if (entry == nullptr || entry->plugin == nullptr ||
      entry->plugin->api.web_view_get_uri == nullptr) {
    return;
  }
  const gchar* uri = entry->plugin->api.web_view_get_uri(
      reinterpret_cast<WebKitWebView*>(object));
  if (uri == nullptr) {
    return;
  }
  std::string url(uri);
  if (url == entry->current_url) {
    return;
  }
  entry->current_url = url;
  EmitPageEvent(entry, "onUrlChanged", "url", url);
}

void OnNotifyTitle(GObject* object, GParamSpec* pspec, gpointer user_data) {
  (void)pspec;
  WebViewEntry* entry = static_cast<WebViewEntry*>(user_data);
  if (entry == nullptr || entry->plugin == nullptr ||
      entry->plugin->api.web_view_get_title == nullptr) {
    return;
  }
  const gchar* title = entry->plugin->api.web_view_get_title(
      reinterpret_cast<WebKitWebView*>(object));
  if (title == nullptr || title[0] == '\0') {
    return;
  }
  std::string text(title);
  if (text == entry->current_title) {
    return;
  }
  entry->current_title = text;
  EmitPageEvent(entry, "onTitleChanged", "title", text);
}

gboolean OnLoadFailed(WebKitWebView* webview, WebKitLoadEvent load_event,
                      const gchar* failing_uri, GError* error,
                      gpointer user_data) {
  (void)webview;
  (void)load_event;
  WebViewEntry* entry = static_cast<WebViewEntry*>(user_data);
  if (entry == nullptr) {
    return FALSE;
  }
  int code = error != nullptr ? error->code : -1;
  std::string message =
      error != nullptr ? std::string(error->message) : "Load failed";
  std::string url = failing_uri != nullptr ? std::string(failing_uri) : "";
  EmitError(entry, code, message, url);
  return FALSE;
}

gboolean OnLoadFailedWithTlsErrors(WebKitWebView* webview,
                                   const gchar* failing_uri,
                                   GTlsCertificate* certificate,
                                   GTlsCertificateFlags errors,
                                   gpointer user_data) {
  (void)webview;
  (void)failing_uri;
  (void)certificate;
  (void)errors;
  (void)user_data;
  // Explicitly reject TLS errors: returning FALSE makes WebKit cancel the load
  // (and emit load-failed, which reports onError with the failure details).
  return FALSE;
}

gboolean OnDecidePolicy(WebKitWebView* webview, gpointer decision,
                        int decision_type, gpointer user_data) {
  WebViewEntry* entry = static_cast<WebViewEntry*>(user_data);
  if (entry == nullptr || entry->plugin == nullptr || decision == nullptr) {
    return FALSE;
  }
  WebKitApi& api = entry->plugin->api;
  if (decision_type != kWebKitPolicyDecisionNavigationAction &&
      decision_type != kWebKitPolicyDecisionNewWindowAction) {
    return FALSE;
  }
  if (api.navigation_policy_decision_get_navigation_action == nullptr ||
      api.navigation_action_get_request == nullptr ||
      api.uri_request_get_uri == nullptr ||
      api.policy_decision_ignore == nullptr) {
    return FALSE;
  }
  gpointer action =
      api.navigation_policy_decision_get_navigation_action(decision);
  if (action == nullptr) {
    return FALSE;
  }
  gpointer request = api.navigation_action_get_request(action);
  if (request == nullptr) {
    return FALSE;
  }
  const gchar* uri = api.uri_request_get_uri(request);
  if (uri == nullptr) {
    return FALSE;
  }
  std::string url(uri);
  if (url == "about:blank") {
    return FALSE;
  }
  if (!IsHttpUrl(url)) {
    api.policy_decision_ignore(decision);
    EmitError(entry, -10, "Blocked non-http(s) navigation", url);
    return TRUE;
  }
  if (decision_type == kWebKitPolicyDecisionNewWindowAction) {
    // Keep target=_blank / window.open inside the same WebView instead of
    // letting WebKit create an unparented popup view.
    api.policy_decision_ignore(decision);
    if (webview != nullptr) {
      LoadWebViewUrl(&api, webview, url, entry->headers);
    }
    return TRUE;
  }
  return FALSE;
}

void OnWindowDelete(GtkWidget* widget, GdkEvent* event, gpointer user_data) {
  (void)event;
  (void)user_data;
  // Keep the WebView alive (state/history preserved) until dispose is called.
  gtk_widget_hide(widget);
}

void OnWebViewDestroyed(GtkWidget* widget, gpointer user_data) {
  (void)widget;
  WebViewEntry* entry = static_cast<WebViewEntry*>(user_data);
  if (entry != nullptr) {
    entry->webview = nullptr;
  }
}

void OnWindowDestroyed(GtkWidget* widget, gpointer user_data) {
  (void)widget;
  WebViewEntry* entry = static_cast<WebViewEntry*>(user_data);
  if (entry != nullptr) {
    entry->window = nullptr;
  }
}

void OnScriptMessageReceived(WebKitUserContentManager* manager, gpointer result,
                             gpointer user_data) {
  (void)manager;
  WebViewEntry* entry = static_cast<WebViewEntry*>(user_data);
  if (entry == nullptr || entry->plugin == nullptr) {
    return;
  }
  gchar* text = JsResultToString(&entry->plugin->api, result, false);
  if (text == nullptr) {
    return;
  }
  std::string message(text);
  g_free(text);
  size_t newline = message.find('\n');
  std::string channel = "default";
  std::string payload = message;
  if (newline != std::string::npos) {
    channel = message.substr(0, newline);
    payload = message.substr(newline + 1);
    if (channel.empty()) {
      channel = "default";
    }
  }
  EmitMessage(entry, channel, payload);
}

void ConfigureWebView(WebViewGtkPlugin* plugin, WebKitWebView* webview,
                      bool javascript_enabled) {
  WebKitApi& api = plugin->api;
  if (api.web_view_get_settings == nullptr) {
    return;
  }
  gpointer settings = api.web_view_get_settings(webview);
  if (settings == nullptr) {
    return;
  }
  auto set_bool = [settings](void (*fn)(gpointer, gboolean), gboolean value) {
    if (fn != nullptr) {
      fn(settings, value);
    }
  };
  set_bool(api.settings_set_enable_javascript,
           javascript_enabled ? TRUE : FALSE);
  set_bool(api.settings_set_enable_javascript_markup, FALSE);
  set_bool(api.settings_set_allow_file_access_from_file_urls, FALSE);
  set_bool(api.settings_set_allow_universal_access_from_file_urls, FALSE);
  set_bool(api.settings_set_allow_top_navigation_to_data_urls, FALSE);
  set_bool(api.settings_set_enable_html5_local_storage, TRUE);
  set_bool(api.settings_set_enable_html5_database, TRUE);
  set_bool(api.settings_set_enable_developer_extras, FALSE);
  set_bool(api.settings_set_enable_java, FALSE);
  set_bool(api.settings_set_enable_plugins, FALSE);
  set_bool(api.settings_set_javascript_can_open_windows_automatically, FALSE);
  set_bool(api.settings_set_javascript_can_access_clipboard, FALSE);
  set_bool(api.settings_set_enable_page_cache, TRUE);
  set_bool(api.settings_set_enable_dns_prefetching, FALSE);
  set_bool(api.settings_set_enable_offline_web_application_cache, FALSE);
  set_bool(api.settings_set_allow_modal_dialogs, FALSE);
}

void OnOverlaySizeAllocate(GtkWidget* widget, GdkRectangle* allocation,
                           gpointer user_data) {
  WebViewGtkPlugin* plugin = static_cast<WebViewGtkPlugin*>(user_data);
  if (plugin == nullptr || allocation == nullptr || widget == nullptr) {
    return;
  }
  int width = std::max(0, allocation->width);
  int height = std::max(0, allocation->height);
  if (width <= 0 || height <= 0) {
    return;
  }
  for (const auto& pair : plugin->views) {
    WebViewEntry* entry = pair.second;
    if (entry == nullptr || !entry->embedded || entry->has_bounds ||
        entry->webview == nullptr) {
      continue;
    }
    int current_w = -1;
    int current_h = -1;
    gtk_widget_get_size_request(entry->webview, &current_w, &current_h);
    if (current_w != width || current_h != height) {
      gtk_widget_set_size_request(entry->webview, width, height);
    }
    gtk_fixed_move(GTK_FIXED(widget), entry->webview, 0, 0);
  }
}

bool CanUseTextureEmbedding(WebViewGtkPlugin* plugin) {
  return plugin != nullptr && plugin->texture_registrar != nullptr &&
         plugin->api.web_view_get_snapshot != nullptr &&
         plugin->api.web_view_get_snapshot_finish != nullptr;
}

int TextureWidthForEntry(WebViewEntry* entry) {
  if (entry == nullptr) {
    return 0;
  }
  return entry->has_bounds ? entry->bounds_w : 800;
}

int TextureHeightForEntry(WebViewEntry* entry) {
  if (entry == nullptr) {
    return 0;
  }
  return entry->has_bounds ? entry->bounds_h : 600;
}

// Places |entry->webview| in the GtkFixed overlay layer above Flutter, or in
// a separate top-level GTK window when no overlay was attached by the runner.
void AttachViewToHost(WebViewGtkPlugin* plugin, WebViewEntry* entry) {
  if (plugin == nullptr || entry == nullptr || entry->webview == nullptr) {
    return;
  }
  if (plugin->overlay_layer != nullptr) {
    entry->embedded = true;
    gtk_fixed_put(GTK_FIXED(plugin->overlay_layer), entry->webview, 0, 0);
    int width = gtk_widget_get_allocated_width(plugin->overlay_layer);
    int height = gtk_widget_get_allocated_height(plugin->overlay_layer);
    if (width <= 0) {
      width = 1024;
    }
    if (height <= 0) {
      height = 768;
    }
    gtk_widget_set_size_request(entry->webview, width, height);
    gtk_fixed_move(GTK_FIXED(plugin->overlay_layer), entry->webview, 0, 0);
    gtk_widget_show(entry->webview);
    gtk_widget_set_visible(entry->webview, entry->visible ? TRUE : FALSE);
    entry->window = nullptr;
  } else {
    entry->embedded = false;
    GtkWidget* window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_title(GTK_WINDOW(window), "Rust Browser WebView");
    gtk_window_set_default_size(GTK_WINDOW(window), 1024, 768);
    if (plugin->parent_window != nullptr) {
      gtk_window_set_transient_for(GTK_WINDOW(window), plugin->parent_window);
      gtk_window_set_destroy_with_parent(GTK_WINDOW(window), TRUE);
    }
    gtk_container_add(GTK_CONTAINER(window), entry->webview);
    g_signal_connect(window, "delete-event", G_CALLBACK(OnWindowDelete), entry);
    g_signal_connect(window, "destroy", G_CALLBACK(OnWindowDestroyed), entry);
    entry->window = window;
    gtk_widget_show_all(window);
    gtk_widget_set_visible(window, entry->visible ? TRUE : FALSE);
  }
}

struct SnapshotRequest {
  // Strong references owned by the request until the async callback finishes.
  WebKitWebView* webview = nullptr;
  OffscreenTexture* texture = nullptr;
  FlTextureRegistrar* registrar = nullptr;
  // Only dereferenced while |active| is true; callbacks run on the GTK main
  // loop, the same thread that disposes/switches views.
  WebViewEntry* entry = nullptr;
  int width = 0;
  int height = 0;
  std::shared_ptr<std::atomic<bool>> in_flight;
  std::shared_ptr<std::atomic<bool>> active;
};

void DisableTextureMode(WebViewGtkPlugin* plugin, WebViewEntry* entry);
void ApplyViewBounds(WebViewGtkPlugin* plugin, WebViewEntry* entry);

bool ConvertSnapshotToRgba(cairo_surface_t* snapshot, int width, int height,
                           std::vector<uint8_t>* out) {
  if (snapshot == nullptr || out == nullptr || width <= 0 || height <= 0 ||
      width > 100000 || height > 100000) {
    return false;
  }
  cairo_surface_t* image = cairo_image_surface_create(
      CAIRO_FORMAT_ARGB32, width, height);
  if (cairo_surface_status(image) != CAIRO_STATUS_SUCCESS) {
    cairo_surface_destroy(image);
    return false;
  }
  cairo_t* cr = cairo_create(image);
  if (cairo_status(cr) != CAIRO_STATUS_SUCCESS) {
    cairo_destroy(cr);
    cairo_surface_destroy(image);
    return false;
  }
  cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
  cairo_set_source_surface(cr, snapshot, 0, 0);
  cairo_paint(cr);
  cairo_destroy(cr);
  cairo_surface_flush(image);
  unsigned char* data = cairo_image_surface_get_data(image);
  if (data == nullptr) {
    cairo_surface_destroy(image);
    return false;
  }
  int stride = cairo_image_surface_get_stride(image);
  out->resize(static_cast<size_t>(width) * static_cast<size_t>(height) * 4);
  for (int y = 0; y < height; y++) {
    const uint32_t* row =
        reinterpret_cast<const uint32_t*>(data + y * stride);
    uint8_t* dst = out->data() + static_cast<size_t>(y) * width * 4;
    for (int x = 0; x < width; x++) {
      uint32_t pixel = row[x];
      uint32_t a = (pixel >> 24) & 0xFF;
      uint32_t r = (pixel >> 16) & 0xFF;
      uint32_t g = (pixel >> 8) & 0xFF;
      uint32_t b = pixel & 0xFF;
      if (a == 0) {
        r = g = b = 0;
      } else if (a != 255) {
        r = std::min<uint32_t>(255, (r * 255 + a / 2) / a);
        g = std::min<uint32_t>(255, (g * 255 + a / 2) / a);
        b = std::min<uint32_t>(255, (b * 255 + a / 2) / a);
      }
      dst[x * 4] = static_cast<uint8_t>(r);
      dst[x * 4 + 1] = static_cast<uint8_t>(g);
      dst[x * 4 + 2] = static_cast<uint8_t>(b);
      dst[x * 4 + 3] = static_cast<uint8_t>(a);
    }
  }
  cairo_surface_destroy(image);
  return true;
}

void OnSnapshotReady(GObject* source_object, GAsyncResult* result,
                     gpointer user_data) {
  SnapshotRequest* request = static_cast<SnapshotRequest*>(user_data);
  if (request == nullptr) {
    return;
  }
  WebKitApi& api = GetWebKitApi();
  GError* error = nullptr;
  gpointer surface = nullptr;
  if (api.web_view_get_snapshot_finish != nullptr) {
    surface = api.web_view_get_snapshot_finish(
        reinterpret_cast<WebKitWebView*>(source_object), result, &error);
  }
  bool active = request->active && request->active->load();
  if (error != nullptr) {
    if (active && request->entry != nullptr) {
      request->entry->snapshot_error_count++;
      if (request->entry->snapshot_error_count == 1) {
        g_warning("WebView snapshot failed, falling back if persistent: %s",
                  error->message);
      }
      if (request->entry->snapshot_error_count >= 3 &&
          request->entry->texture_mode) {
        DisableTextureMode(request->entry->plugin, request->entry);
      }
    }
    g_error_free(error);
  } else if (surface != nullptr) {
    cairo_surface_t* snapshot = static_cast<cairo_surface_t*>(surface);
    if (active && request->entry != nullptr && request->entry->texture_mode &&
        request->texture != nullptr) {
      request->entry->snapshot_error_count = 0;
      std::vector<uint8_t> rgba;
      if (ConvertSnapshotToRgba(snapshot, request->width, request->height,
                                &rgba)) {
        SetTextureFrame(request->texture, std::move(rgba),
                        static_cast<uint32_t>(request->width),
                        static_cast<uint32_t>(request->height));
        if (request->registrar != nullptr && request->active->load()) {
          fl_texture_registrar_mark_texture_frame_available(
              request->registrar, FL_TEXTURE(request->texture));
        }
      }
    }
    cairo_surface_destroy(snapshot);
  }
  if (request->in_flight) {
    request->in_flight->store(false);
  }
  if (request->webview != nullptr) {
    g_object_unref(request->webview);
  }
  if (request->texture != nullptr) {
    g_object_unref(request->texture);
  }
  if (request->registrar != nullptr) {
    g_object_unref(request->registrar);
  }
  delete request;
}

gboolean OnSnapshotTimer(gpointer user_data) {
  WebViewEntry* entry = static_cast<WebViewEntry*>(user_data);
  if (entry == nullptr || entry->plugin == nullptr || !entry->texture_mode ||
      entry->webview == nullptr || entry->texture == nullptr) {
    if (entry != nullptr) {
      entry->snapshot_timer_id = 0;
    }
    return G_SOURCE_REMOVE;
  }
  WebKitApi& api = entry->plugin->api;
  if (api.web_view_get_snapshot == nullptr ||
      api.web_view_get_snapshot_finish == nullptr ||
      entry->plugin->texture_registrar == nullptr) {
    entry->snapshot_timer_id = 0;
    return G_SOURCE_REMOVE;
  }
  if (!entry->visible) {
    return G_SOURCE_CONTINUE;
  }
  int width = TextureWidthForEntry(entry);
  int height = TextureHeightForEntry(entry);
  if (width <= 0 || height <= 0) {
    return G_SOURCE_CONTINUE;
  }
  if (entry->snapshot_in_flight && entry->snapshot_in_flight->load()) {
    gint64 now = g_get_monotonic_time();
    if (entry->snapshot_started_us != 0 &&
        now - entry->snapshot_started_us < 5 * G_USEC_PER_SEC) {
      return G_SOURCE_CONTINUE;
    }
    // A snapshot callback has not arrived for 5 seconds; allow a new request
    // rather than stalling the texture pipeline permanently.
  }
  if (!entry->snapshot_in_flight || !entry->texture_active) {
    return G_SOURCE_CONTINUE;
  }
  entry->snapshot_in_flight->store(true);
  entry->snapshot_started_us = g_get_monotonic_time();
  SnapshotRequest* request = new SnapshotRequest();
  request->webview =
      reinterpret_cast<WebKitWebView*>(g_object_ref(entry->webview));
  request->texture =
      reinterpret_cast<OffscreenTexture*>(g_object_ref(entry->texture));
  request->registrar = FL_TEXTURE_REGISTRAR(
      g_object_ref(entry->plugin->texture_registrar));
  request->entry = entry;
  request->width = width;
  request->height = height;
  request->in_flight = entry->snapshot_in_flight;
  request->active = entry->texture_active;
  api.web_view_get_snapshot(reinterpret_cast<WebKitWebView*>(entry->webview),
                            0 /* WEBKIT_SNAPSHOT_REGION_VISIBLE */,
                            0 /* WEBKIT_SNAPSHOT_OPTIONS_NONE */, nullptr,
                            OnSnapshotReady, request);
  return G_SOURCE_CONTINUE;
}

void StopTexturePipeline(WebViewEntry* entry) {
  if (entry == nullptr) {
    return;
  }
  if (entry->snapshot_timer_id != 0) {
    g_source_remove(entry->snapshot_timer_id);
    entry->snapshot_timer_id = 0;
  }
  if (entry->texture_active) {
    entry->texture_active->store(false);
  }
  if (entry->texture != nullptr) {
    if (entry->plugin != nullptr && entry->plugin->texture_registrar != nullptr) {
      fl_texture_registrar_unregister_texture(
          entry->plugin->texture_registrar, FL_TEXTURE(entry->texture));
    }
    g_object_unref(entry->texture);
    entry->texture = nullptr;
  }
  entry->texture_id = -1;
  entry->snapshot_in_flight.reset();
  entry->texture_active.reset();
  entry->snapshot_started_us = 0;
}

bool EnableTextureMode(WebViewGtkPlugin* plugin, WebViewEntry* entry,
                       std::string* reason) {
  if (plugin == nullptr || entry == nullptr || entry->webview == nullptr) {
    if (reason != nullptr) {
      *reason = "No WebView to embed as a Flutter texture";
    }
    return false;
  }
  if (entry->texture_mode && entry->texture != nullptr) {
    return true;
  }
  if (plugin->texture_registrar == nullptr) {
    if (reason != nullptr) {
      *reason = "Flutter FlTextureRegistrar is unavailable (runner did not "
                "call webview_gtk_plugin_set_texture_registrar)";
    }
    return false;
  }
  if (plugin->api.web_view_get_snapshot == nullptr ||
      plugin->api.web_view_get_snapshot_finish == nullptr) {
    if (reason != nullptr) {
      *reason = "WebKitGTK snapshot symbols are unavailable in this runtime";
    }
    return false;
  }
  OffscreenTexture* texture = reinterpret_cast<OffscreenTexture*>(
      g_object_new(offscreen_texture_get_type(), nullptr));
  if (texture == nullptr) {
    if (reason != nullptr) {
      *reason = "Failed to allocate Flutter pixel-buffer texture";
    }
    return false;
  }
  if (!fl_texture_registrar_register_texture(plugin->texture_registrar,
                                             FL_TEXTURE(texture))) {
    g_object_unref(texture);
    if (reason != nullptr) {
      *reason = "Flutter engine rejected texture registration";
    }
    return false;
  }
  int64_t texture_id = fl_texture_get_id(FL_TEXTURE(texture));
  GtkWidget* offscreen = gtk_offscreen_window_new();
  int width = std::max(1, TextureWidthForEntry(entry));
  int height = std::max(1, TextureHeightForEntry(entry));
  gtk_widget_set_size_request(offscreen, width, height);

  // Move the existing WebKitGTK widget out of its overlay layer or separate
  // window into the offscreen container used for snapshot rendering.
  GtkWidget* webview = entry->webview;
  g_object_ref(webview);
  GtkWidget* parent = gtk_widget_get_parent(webview);
  if (parent != nullptr) {
    gtk_container_remove(GTK_CONTAINER(parent), webview);
  }
  GtkWidget* old_window = entry->window;
  entry->window = nullptr;
  GtkWidget* old_offscreen = entry->offscreen_window;
  entry->offscreen_window = nullptr;
  gtk_container_add(GTK_CONTAINER(offscreen), webview);
  g_object_unref(webview);
  if (old_window != nullptr) {
    gtk_widget_destroy(old_window);
  }
  if (old_offscreen != nullptr) {
    gtk_widget_destroy(old_offscreen);
  }
  gtk_widget_set_size_request(entry->webview, width, height);
  gtk_widget_show_all(offscreen);
  gtk_widget_set_visible(offscreen, entry->visible ? TRUE : FALSE);

  entry->offscreen_window = offscreen;
  entry->embedded = false;
  entry->texture = texture;
  entry->texture_id = texture_id;
  entry->texture_mode = true;
  entry->snapshot_error_count = 0;
  entry->texture_active = std::make_shared<std::atomic<bool>>(true);
  entry->snapshot_in_flight = std::make_shared<std::atomic<bool>>(false);
  entry->snapshot_started_us = 0;
  entry->snapshot_timer_id = g_timeout_add(33, OnSnapshotTimer, entry);
  return true;
}

void DisableTextureMode(WebViewGtkPlugin* plugin, WebViewEntry* entry) {
  if (plugin == nullptr || entry == nullptr || !entry->texture_mode) {
    return;
  }
  StopTexturePipeline(entry);
  entry->texture_mode = false;
  GtkWidget* offscreen = entry->offscreen_window;
  entry->offscreen_window = nullptr;
  if (entry->webview != nullptr) {
    GtkWidget* webview = entry->webview;
    g_object_ref(webview);
    if (offscreen != nullptr) {
      GtkWidget* parent = gtk_widget_get_parent(webview);
      if (parent != nullptr) {
        gtk_container_remove(GTK_CONTAINER(parent), webview);
      }
    }
    AttachViewToHost(plugin, entry);
    g_object_unref(webview);
  }
  if (offscreen != nullptr) {
    gtk_widget_destroy(offscreen);
  }
  ApplyViewBounds(plugin, entry);
}

void ApplyViewBounds(WebViewGtkPlugin* plugin, WebViewEntry* entry) {
  if (plugin == nullptr || entry == nullptr) {
    return;
  }
  if (entry->texture_mode) {
    if (entry->offscreen_window != nullptr) {
      int width = std::max(1, TextureWidthForEntry(entry));
      int height = std::max(1, TextureHeightForEntry(entry));
      if (entry->webview != nullptr) {
        gtk_widget_set_size_request(entry->webview, width, height);
      }
      gtk_widget_set_size_request(entry->offscreen_window, width, height);
      gtk_widget_set_visible(entry->offscreen_window,
                             entry->visible ? TRUE : FALSE);
    }
    return;
  }
  if (entry->embedded && plugin->overlay_layer != nullptr &&
      entry->webview != nullptr) {
    if (entry->has_bounds) {
      int width = std::max(0, entry->bounds_w);
      int height = std::max(0, entry->bounds_h);
      gtk_widget_set_size_request(entry->webview, width, height);
      gtk_fixed_move(GTK_FIXED(plugin->overlay_layer), entry->webview,
                     entry->bounds_x, entry->bounds_y);
    }
    gtk_widget_set_visible(entry->webview, entry->visible ? TRUE : FALSE);
  } else if (entry->window != nullptr) {
    if (entry->has_bounds) {
      gtk_window_resize(GTK_WINDOW(entry->window),
                        std::max(1, entry->bounds_w),
                        std::max(1, entry->bounds_h));
    }
    gtk_widget_set_visible(entry->window, entry->visible ? TRUE : FALSE);
  }
}

void DisposeView(WebViewGtkPlugin* plugin, const std::string& view_id) {
  if (plugin == nullptr) {
    return;
  }
  auto it = plugin->views.find(view_id);
  if (it == plugin->views.end()) {
    return;
  }
  WebViewEntry* entry = it->second;
  plugin->views.erase(it);
  if (entry->webview != nullptr &&
      plugin->api.web_view_stop_loading != nullptr) {
    plugin->api.web_view_stop_loading(
        reinterpret_cast<WebKitWebView*>(entry->webview));
  }
  if (entry->texture_mode) {
    StopTexturePipeline(entry);
    entry->texture_mode = false;
    if (entry->offscreen_window != nullptr) {
      gtk_widget_destroy(entry->offscreen_window);
      entry->offscreen_window = nullptr;
      entry->webview = nullptr;
    }
    if (entry->window != nullptr) {
      gtk_widget_destroy(entry->window);
      entry->window = nullptr;
    }
  } else if (entry->embedded) {
    if (entry->webview != nullptr) {
      gtk_widget_destroy(entry->webview);
    }
    entry->webview = nullptr;
  } else {
    entry->webview = nullptr;
    if (entry->window != nullptr) {
      gtk_widget_destroy(entry->window);
      entry->window = nullptr;
    }
  }
  if (entry->content_manager != nullptr) {
    g_object_unref(entry->content_manager);
    entry->content_manager = nullptr;
  }
  delete entry;
}

WebViewEntry* FindView(WebViewGtkPlugin* plugin, const std::string& view_id) {
  if (plugin == nullptr) {
    return nullptr;
  }
  auto it = plugin->views.find(view_id);
  if (it == plugin->views.end()) {
    return nullptr;
  }
  return it->second;
}

bool KindSupported(const std::string& kind, std::string* reason) {
  if (kind.empty() || kind == "linux_webkitgtk") {
    return true;
  }
  if (reason != nullptr) {
    if (kind == "linux_cef") {
      *reason = "Linux CEF is not bundled; only dynamic WebKitGTK is supported";
    } else {
      *reason = "Linux WebView plugin does not support kind '" + kind + "'";
    }
  }
  return false;
}

void HandleCreate(WebViewGtkPlugin* plugin, FlMethodCall* call, FlValue* args) {
  std::string reason;
  std::string kind = FieldString(args, "kind");
  if (!KindSupported(kind, &reason)) {
    RespondAvailability(call, false, reason);
    return;
  }
  if (plugin->api.handle == nullptr) {
    RespondAvailability(
        call, false,
        "WebKitGTK runtime not found (libwebkit2gtk-4.1.so.0 / 4.0.so.0)");
    return;
  }
  std::string view_id = FieldString(args, "viewId", "default");
  if (view_id.empty()) {
    view_id = "default";
  }
  DisposeView(plugin, view_id);

  WebViewEntry* entry = new WebViewEntry();
  entry->plugin = plugin;
  entry->view_id = view_id;
  entry->visible = FieldBool(args, "visible", true);

  GtkWidget* webview_widget = nullptr;
  WebKitUserContentManager* content_manager = nullptr;
  if (plugin->api.user_content_manager_new != nullptr &&
      plugin->api.user_content_manager_register_script_message_handler !=
          nullptr &&
      plugin->api.web_view_new_with_user_content_manager != nullptr) {
    content_manager = plugin->api.user_content_manager_new();
    if (content_manager != nullptr) {
      plugin->api.user_content_manager_register_script_message_handler(
          content_manager, "rustBrowser");
      g_signal_connect(content_manager, "script-message-received::rustBrowser",
                       G_CALLBACK(OnScriptMessageReceived), entry);
      if (plugin->api.user_script_new != nullptr &&
          plugin->api.user_content_manager_add_script != nullptr &&
          plugin->api.user_script_unref != nullptr) {
        gpointer script = plugin->api.user_script_new(
            kPageBridgeShim, 0, 0, nullptr, nullptr);
        if (script != nullptr) {
          plugin->api.user_content_manager_add_script(content_manager, script);
          plugin->api.user_script_unref(script);
        }
      }
      webview_widget =
          plugin->api.web_view_new_with_user_content_manager(content_manager);
    }
  }
  if (webview_widget == nullptr) {
    if (content_manager != nullptr) {
      g_object_unref(content_manager);
      content_manager = nullptr;
    }
    webview_widget = plugin->api.web_view_new();
  }
  if (webview_widget == nullptr) {
    delete entry;
    RespondAvailability(call, false,
                        "Failed to create WebKitGTK WebView widget");
    return;
  }
  entry->webview = webview_widget;
  entry->content_manager = content_manager;
  WebKitWebView* webview = reinterpret_cast<WebKitWebView*>(webview_widget);

  ConfigureWebView(plugin, webview, FieldBool(args, "javascriptEnabled", true));
  g_signal_connect(webview_widget, "destroy", G_CALLBACK(OnWebViewDestroyed),
                   entry);
  g_signal_connect(webview_widget, "load-changed", G_CALLBACK(OnLoadChanged),
                   entry);
  g_signal_connect(webview_widget, "notify::uri", G_CALLBACK(OnNotifyUri),
                   entry);
  g_signal_connect(webview_widget, "notify::title", G_CALLBACK(OnNotifyTitle),
                   entry);
  g_signal_connect(webview_widget, "load-failed", G_CALLBACK(OnLoadFailed),
                   entry);
  g_signal_connect(webview_widget, "load-failed-with-tls-errors",
                   G_CALLBACK(OnLoadFailedWithTlsErrors), entry);
  if (plugin->api.navigation_policy_decision_get_navigation_action != nullptr &&
      plugin->api.navigation_action_get_request != nullptr &&
      plugin->api.uri_request_get_uri != nullptr &&
      plugin->api.policy_decision_ignore != nullptr) {
    g_signal_connect(webview_widget, "decide-policy",
                     G_CALLBACK(OnDecidePolicy), entry);
  }

  bool texture_requested = FieldBool(args, "textureMode", false);
  std::string texture_reason;
  bool texture_active = false;
  if (texture_requested) {
    texture_active = EnableTextureMode(plugin, entry, &texture_reason);
  }
  if (!texture_active) {
    AttachViewToHost(plugin, entry);
  }

  entry->headers = ParseHeaders(args, "headers");
  entry->cookies = ParseCookies(args, "cookies");
  entry->cookie_manager_available =
      CanUseCookieManager(&plugin->api, webview);

  plugin->views[view_id] = entry;
  if (entry->cookie_manager_available && !entry->cookies.empty()) {
    QueueCookies(plugin, entry, entry->cookies, nullptr, "", false);
  }
  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "available", fl_value_new_bool(TRUE));
  fl_value_set_string_take(response, "textureEmbedding",
                           fl_value_new_bool(CanUseTextureEmbedding(plugin)));
  fl_value_set_string_take(response, "textureMode",
                           fl_value_new_bool(entry->texture_mode));
  fl_value_set_string_take(response, "embeddedTexture",
                           fl_value_new_bool(entry->texture_mode));
  if (entry->texture_mode && entry->texture_id >= 0) {
    fl_value_set_string_take(response, "textureId",
                             fl_value_new_int(entry->texture_id));
  }
  if (!texture_reason.empty()) {
    fl_value_set_string_take(response, "reason",
                             fl_value_new_string(texture_reason.c_str()));
  }
  RespondSuccess(call, response);
}

void HandleSetBounds(WebViewGtkPlugin* plugin, WebViewEntry* entry,
                     FlMethodCall* call, FlValue* args) {
  double x = FieldDouble(args, "x", 0.0);
  double y = FieldDouble(args, "y", 0.0);
  double width = FieldDouble(args, "width", 0.0);
  double height = FieldDouble(args, "height", 0.0);
  if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(width) ||
      !std::isfinite(height)) {
    RespondError(call, "INVALID_ARGS", "setBounds requires finite numbers");
    return;
  }
  width = std::min(100000.0, std::max(0.0, width));
  height = std::min(100000.0, std::max(0.0, height));
  x = std::min(100000.0, std::max(-100000.0, x));
  y = std::min(100000.0, std::max(-100000.0, y));
  entry->has_bounds = true;
  entry->bounds_x = static_cast<int>(std::llround(x));
  entry->bounds_y = static_cast<int>(std::llround(y));
  entry->bounds_w = static_cast<int>(std::llround(width));
  entry->bounds_h = static_cast<int>(std::llround(height));
  if (LookupField(args, "visible") != nullptr) {
    entry->visible = FieldBool(args, "visible", entry->visible);
  }
  ApplyViewBounds(plugin, entry);
  RespondSuccess(call, fl_value_new_bool(TRUE));
}

void HandleSetVisible(WebViewGtkPlugin* plugin, WebViewEntry* entry,
                      FlMethodCall* call, FlValue* args) {
  entry->visible = FieldBool(args, "visible", true);
  ApplyViewBounds(plugin, entry);
  RespondSuccess(call, fl_value_new_bool(TRUE));
}

GdkModifierType ModifiersToGdk(int modifiers) {
  GdkModifierType state = static_cast<GdkModifierType>(0);
  if ((modifiers & 1) != 0) state = static_cast<GdkModifierType>(state | GDK_SHIFT_MASK);
  if ((modifiers & 2) != 0) state = static_cast<GdkModifierType>(state | GDK_CONTROL_MASK);
  if ((modifiers & 4) != 0) state = static_cast<GdkModifierType>(state | GDK_MOD1_MASK);
  if ((modifiers & 8) != 0) state = static_cast<GdkModifierType>(state | GDK_SUPER_MASK);
  return state;
}

GdkDevice* GetPointerDevice() {
  GdkDisplay* display = gdk_display_get_default();
  if (display == nullptr) return nullptr;
  GdkSeat* seat = gdk_display_get_default_seat(display);
  return seat != nullptr ? gdk_seat_get_pointer(seat) : nullptr;
}

GdkDevice* GetKeyboardDevice() {
  GdkDisplay* display = gdk_display_get_default();
  if (display == nullptr) return nullptr;
  GdkSeat* seat = gdk_display_get_default_seat(display);
  return seat != nullptr ? gdk_seat_get_keyboard(seat) : nullptr;
}

bool SendSyntheticPointerEvent(WebViewEntry* entry, const std::string& type,
                               double x, double y, int button, double delta_x,
                               double delta_y, int modifiers) {
  if (entry == nullptr || entry->webview == nullptr ||
      !entry->texture_mode) {
    return false;
  }
  GdkWindow* gdk_window = gtk_widget_get_window(entry->webview);
  if (gdk_window == nullptr) {
    return false;
  }
  GdkEventType event_type = GDK_MOTION_NOTIFY;
  if (type == "down") {
    event_type = GDK_BUTTON_PRESS;
  } else if (type == "up") {
    event_type = GDK_BUTTON_RELEASE;
  } else if (type == "wheel") {
    event_type = GDK_SCROLL;
  } else if (type != "move") {
    return false;
  }
  if (event_type == GDK_BUTTON_PRESS) {
    gtk_widget_grab_focus(entry->webview);
  }
  GdkModifierType state = ModifiersToGdk(modifiers);
  GdkEvent* event = gdk_event_new(event_type);
  event->any.window = GDK_WINDOW(g_object_ref(gdk_window));
  event->any.send_event = TRUE;
  GdkDevice* device = GetPointerDevice();
  if (device != nullptr) {
    gdk_event_set_device(event, device);
  }
  bool sent = false;
  if (event_type == GDK_BUTTON_PRESS || event_type == GDK_BUTTON_RELEASE) {
    GdkEventButton* button_event = reinterpret_cast<GdkEventButton*>(event);
    button_event->time = GDK_CURRENT_TIME;
    button_event->x = x;
    button_event->y = y;
    button_event->x_root = x;
    button_event->y_root = y;
    button_event->state = state;
    button_event->button = static_cast<guint>(button > 0 ? button : 1);
    sent = gtk_widget_event(entry->webview, event) != FALSE;
  } else if (event_type == GDK_MOTION_NOTIFY) {
    GdkEventMotion* motion = reinterpret_cast<GdkEventMotion*>(event);
    motion->time = GDK_CURRENT_TIME;
    motion->x = x;
    motion->y = y;
    motion->x_root = x;
    motion->y_root = y;
    motion->state = state;
    motion->is_hint = TRUE;
    sent = gtk_widget_event(entry->webview, event) != FALSE;
  } else {
    GdkEventScroll* scroll = reinterpret_cast<GdkEventScroll*>(event);
    scroll->time = GDK_CURRENT_TIME;
    scroll->x = x;
    scroll->y = y;
    scroll->x_root = x;
    scroll->y_root = y;
    scroll->state = state;
    scroll->direction = GDK_SCROLL_SMOOTH;
    scroll->delta_x = delta_x;
    scroll->delta_y = delta_y;
    scroll->is_stop = FALSE;
    sent = gtk_widget_event(entry->webview, event) != FALSE;
  }
  gdk_event_free(event);
  return sent;
}

guint KeyvalForName(const std::string& key) {
  if (key.empty()) {
    return 0;
  }
  gsize length = 0;
  gunichar single = g_utf8_get_char_validated(key.c_str(), -1);
  length = g_utf8_strlen(key.c_str(), -1);
  if (length == 1 && single != static_cast<gunichar>(-1) &&
      single != static_cast<gunichar>(-2) && single >= 0x20 &&
      single != 0x7F) {
    return gdk_unicode_to_keyval(single);
  }
  std::string name = key;
  if (name == "Enter") {
    name = "Return";
  } else if (name == "Backspace") {
    name = "BackSpace";
  } else if (name == "Esc") {
    name = "Escape";
  } else if (name == "ArrowLeft") {
    name = "Left";
  } else if (name == "ArrowRight") {
    name = "Right";
  } else if (name == "ArrowUp") {
    name = "Up";
  } else if (name == "ArrowDown") {
    name = "Down";
  } else if (name == "Space" || name == " ") {
    name = "space";
  } else if (name == "PageUp") {
    name = "Page_Up";
  } else if (name == "PageDown") {
    name = "Page_Down";
  }
  guint keyval = gdk_keyval_from_name(name.c_str());
  return keyval == GDK_KEY_VoidSymbol ? 0 : keyval;
}

bool SendSyntheticKeyEvent(WebViewEntry* entry, const std::string& key,
                           bool pressed, int modifiers) {
  if (entry == nullptr || entry->webview == nullptr ||
      !entry->texture_mode) {
    return false;
  }
  if (pressed) {
    gtk_widget_grab_focus(entry->webview);
  }
  guint keyval = KeyvalForName(key);
  if (keyval == 0) {
    return false;
  }
  GdkWindow* gdk_window = gtk_widget_get_window(entry->webview);
  if (gdk_window == nullptr) {
    return false;
  }
  GdkEvent* event =
      gdk_event_new(pressed ? GDK_KEY_PRESS : GDK_KEY_RELEASE);
  event->any.window = GDK_WINDOW(g_object_ref(gdk_window));
  event->any.send_event = TRUE;
  GdkDevice* device = GetKeyboardDevice();
  if (device != nullptr) {
    gdk_event_set_device(event, device);
  }
  GdkEventKey* key_event = reinterpret_cast<GdkEventKey*>(event);
  key_event->time = GDK_CURRENT_TIME;
  key_event->state = ModifiersToGdk(modifiers);
  key_event->keyval = keyval;
  key_event->hardware_keycode = 0;
  key_event->group = 0;
  key_event->is_modifier = 0;
  bool sent = gtk_widget_event(entry->webview, event) != FALSE;
  gdk_event_free(event);
  return sent;
}

void HandleSetTextureMode(WebViewGtkPlugin* plugin, WebViewEntry* entry,
                          FlMethodCall* call, FlValue* args) {
  bool enabled = FieldBool(args, "enabled", true);
  std::string reason;
  bool ok = true;
  if (enabled) {
    if (entry->texture_mode) {
      ok = true;
    } else {
      ok = EnableTextureMode(plugin, entry, &reason);
      if (ok) {
        ApplyViewBounds(plugin, entry);
      }
    }
  } else {
    if (entry->texture_mode) {
      DisableTextureMode(plugin, entry);
    }
    ok = !entry->texture_mode;
  }
  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "enabled",
                           fl_value_new_bool(enabled && ok));
  fl_value_set_string_take(
      response, "textureEmbedding",
      fl_value_new_bool(CanUseTextureEmbedding(plugin)));
  fl_value_set_string_take(response, "textureMode",
                           fl_value_new_bool(entry->texture_mode));
  fl_value_set_string_take(response, "embeddedTexture",
                           fl_value_new_bool(entry->texture_mode));
  if (enabled && ok && entry->texture_mode && entry->texture_id >= 0) {
    fl_value_set_string_take(response, "textureId",
                             fl_value_new_int(entry->texture_id));
  }
  if (!reason.empty()) {
    fl_value_set_string_take(response, "reason",
                             fl_value_new_string(reason.c_str()));
  }
  RespondSuccess(call, response);
}

void HandleSendPointer(WebViewEntry* entry, FlMethodCall* call, FlValue* args) {
  std::string type = FieldString(args, "type");
  double x = FieldDouble(args, "x", 0.0);
  double y = FieldDouble(args, "y", 0.0);
  double delta_x = FieldDouble(args, "deltaX", 0.0);
  double delta_y = FieldDouble(args, "deltaY", 0.0);
  int button = static_cast<int>(FieldInt(args, "button", 1));
  int modifiers = static_cast<int>(FieldInt(args, "modifiers", 0));
  if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(delta_x) ||
      !std::isfinite(delta_y)) {
    RespondError(call, "INVALID_ARGS", "sendPointer requires finite numbers");
    return;
  }
  if (type != "down" && type != "up" && type != "move" && type != "wheel") {
    RespondError(call, "INVALID_ARGS",
                 "sendPointer type must be down/up/move/wheel");
    return;
  }
  if (button <= 0) {
    RespondError(call, "INVALID_ARGS", "sendPointer button must be positive");
    return;
  }
  bool sent = SendSyntheticPointerEvent(entry, type, x, y, button, delta_x,
                                        delta_y, modifiers);
  RespondSuccess(call, fl_value_new_bool(sent));
}

void HandleSendKey(WebViewEntry* entry, FlMethodCall* call, FlValue* args) {
  std::string key = FieldString(args, "key");
  std::string type = FieldString(args, "type", "down");
  int modifiers = static_cast<int>(FieldInt(args, "modifiers", 0));
  if (key.empty()) {
    RespondError(call, "INVALID_ARGS", "sendKey requires a non-empty key");
    return;
  }
  if (type != "down" && type != "up") {
    RespondError(call, "INVALID_ARGS", "sendKey type must be down or up");
    return;
  }
  bool sent = SendSyntheticKeyEvent(entry, key, type == "down", modifiers);
  RespondSuccess(call, fl_value_new_bool(sent));
}

void HandleMethodCall(FlMethodChannel* channel, FlMethodCall* method_call,
                      gpointer user_data) {
  (void)channel;
  WebViewGtkPlugin* plugin = static_cast<WebViewGtkPlugin*>(user_data);
  const gchar* method_name = fl_method_call_get_name(method_call);
  if (plugin == nullptr || method_name == nullptr) {
    fl_method_call_respond_not_implemented(method_call, nullptr);
    return;
  }
  std::string method(method_name);
  FlValue* args = fl_method_call_get_args(method_call);
  long long protocol_version = FieldInt(args, "protocolVersion", 0);
  if (protocol_version != 0 && protocol_version != 1) {
    RespondError(method_call, "UNSUPPORTED", "Unsupported protocolVersion");
    return;
  }
  std::string kind = FieldString(args, "kind");
  std::string view_id = FieldString(args, "viewId", "default");
  if (view_id.empty()) {
    view_id = "default";
  }

  std::string kind_reason;
  bool kind_ok = KindSupported(kind, &kind_reason);

  if (method == "isAvailable") {
    if (!kind_ok) {
      RespondAvailability(method_call, false, kind_reason);
      return;
    }
    bool available = plugin->api.handle != nullptr;
    std::string reason = available
                             ? "WebKitGTK loaded via dlopen"
                             : "WebKitGTK runtime not found "
                               "(libwebkit2gtk-4.1.so.0 / 4.0.so.0)";
    RespondAvailability(method_call, available, reason,
                        CanUseTextureEmbedding(plugin));
    return;
  }

  if (!kind_ok) {
    RespondError(method_call, "UNSUPPORTED", kind_reason);
    return;
  }
  if (plugin->api.handle == nullptr) {
    if (method == "create") {
      RespondAvailability(
          method_call, false,
          "WebKitGTK runtime not found "
          "(libwebkit2gtk-4.1.so.0 / 4.0.so.0)");
      return;
    }
    RespondError(method_call, "UNAVAILABLE",
                 "WebKitGTK runtime not found");
    return;
  }

  if (method == "create") {
    HandleCreate(plugin, method_call, args);
    return;
  }

  if (method == "dispose") {
    DisposeView(plugin, view_id);
    RespondSuccess(method_call, nullptr);
    return;
  }

  WebViewEntry* entry = FindView(plugin, view_id);
  if (entry == nullptr || entry->webview == nullptr) {
    RespondError(method_call, "NO_VIEW",
                 "No WebView exists for viewId '" + view_id + "'");
    return;
  }

  if (method == "setBounds") {
    HandleSetBounds(plugin, entry, method_call, args);
    return;
  }

  if (method == "setVisible") {
    HandleSetVisible(plugin, entry, method_call, args);
    return;
  }

  if (method == "setTextureMode") {
    HandleSetTextureMode(plugin, entry, method_call, args);
    return;
  }

  if (method == "sendPointer") {
    HandleSendPointer(entry, method_call, args);
    return;
  }

  if (method == "sendKey") {
    HandleSendKey(entry, method_call, args);
    return;
  }

  if (method == "loadUrl") {
    std::string url = FieldString(args, "url");
    if (!IsHttpUrl(url)) {
      RespondError(method_call, "INVALID_URL",
                   "Only http/https URLs with a host are supported");
      return;
    }
    if (LookupField(args, "headers") != nullptr) {
      entry->headers = ParseHeaders(args, "headers");
    }
    std::vector<CookieData> cookies = ParseCookies(args, "cookies");
    if (!cookies.empty()) {
      MergeCookies(&entry->cookies, cookies);
    }
    WebKitWebView* webview =
        reinterpret_cast<WebKitWebView*>(entry->webview);
    if (entry->cookie_manager_available && !entry->cookies.empty()) {
      if (QueueCookies(plugin, entry, entry->cookies, method_call, url, true)) {
        return;
      }
    }
    LoadWebViewUrl(&plugin->api, webview, url, entry->headers);
    RespondSuccess(method_call, nullptr);
    return;
  }

  if (method == "evaluateJavascript") {
    std::string script = FieldString(args, "script");
    if (plugin->api.web_view_run_javascript == nullptr) {
      RespondError(method_call, "UNAVAILABLE",
                   "WebKitGTK run_javascript is unavailable");
      return;
    }
    EvalContext* context = new EvalContext();
    context->call = FL_METHOD_CALL(g_object_ref(method_call));
    plugin->api.web_view_run_javascript(
        reinterpret_cast<WebKitWebView*>(entry->webview), script.c_str(),
        nullptr, OnJavascriptFinished, context);
    return;
  }

  if (method == "goBack" || method == "goForward") {
    WebKitWebView* webview =
        reinterpret_cast<WebKitWebView*>(entry->webview);
    gboolean can = FALSE;
    if (method == "goBack") {
      if (plugin->api.web_view_can_go_back != nullptr) {
        can = plugin->api.web_view_can_go_back(webview);
      }
      if (can) {
        plugin->api.web_view_go_back(webview);
      }
    } else {
      if (plugin->api.web_view_can_go_forward != nullptr) {
        can = plugin->api.web_view_can_go_forward(webview);
      }
      if (can) {
        plugin->api.web_view_go_forward(webview);
      }
    }
    RespondSuccess(method_call, fl_value_new_bool(can != FALSE));
    return;
  }

  if (method == "reload") {
    plugin->api.web_view_reload(
        reinterpret_cast<WebKitWebView*>(entry->webview));
    RespondSuccess(method_call, nullptr);
    return;
  }

  if (method == "postMessage") {
    std::string channel_name = FieldString(args, "channel", "default");
    std::string payload = FieldString(args, "payload", "null");
    if (payload.empty()) {
      payload = "null";
    }
    std::string script =
        "(function(){var p;try{p=JSON.parse(" + JsQuote(payload) +
        ");}catch(e){p=" + JsQuote(payload) +
        ";}var d={channel:" + JsQuote(channel_name) +
        ",payload:p};"
        "try{window.dispatchEvent(new CustomEvent('rust-browser-message',"
        "{detail:d}));}catch(e){}"
        "try{window.postMessage({source:'rust-browser',channel:d.channel,"
        "payload:d.payload},'*');}catch(e){}"
        "})();";
    RunJavascriptNoResult(entry, script);
    RespondSuccess(method_call, nullptr);
    return;
  }

  if (method == "injectCookies") {
    std::vector<CookieData> cookies = ParseCookies(args, "cookies");
    MergeCookies(&entry->cookies, cookies);
    if (entry->cookie_manager_available &&
        QueueCookies(plugin, entry, cookies, method_call, "", false)) {
      return;
    }
    std::string script = BuildCookieScript(cookies);
    if (!script.empty()) {
      RunJavascriptNoResult(entry, script);
    }
    RespondSuccess(method_call, nullptr);
    return;
  }

  if (method == "setHeaders") {
    entry->headers = ParseHeaders(args, "headers");
    RespondSuccess(method_call, nullptr);
    return;
  }

  fl_method_call_respond_not_implemented(method_call, nullptr);
}

}  // namespace

extern "C" WebViewGtkPlugin* webview_gtk_plugin_new(FlBinaryMessenger* messenger,
                                                   GtkWindow* parent_window) {
  if (messenger == nullptr) {
    return nullptr;
  }
  WebViewGtkPlugin* plugin = new WebViewGtkPlugin();
  plugin->messenger = messenger;
  plugin->parent_window = parent_window;
  plugin->api = GetWebKitApi();

  plugin->codec = FL_METHOD_CODEC(fl_standard_method_codec_new());
  plugin->channel = fl_method_channel_new(messenger, "rust_browser/webview",
                                           plugin->codec);
  fl_method_channel_set_method_call_handler(
      plugin->channel, HandleMethodCall, plugin, nullptr);
  return plugin;
}

extern "C" void webview_gtk_plugin_set_overlay(WebViewGtkPlugin* plugin,
                                               GtkOverlay* overlay) {
  if (plugin == nullptr || overlay == nullptr ||
      plugin->overlay_layer != nullptr || plugin->channel == nullptr) {
    return;
  }
  GtkWidget* layer = gtk_fixed_new();
  gtk_widget_set_halign(layer, GTK_ALIGN_FILL);
  gtk_widget_set_valign(layer, GTK_ALIGN_FILL);
  gtk_widget_set_hexpand(layer, TRUE);
  gtk_widget_set_vexpand(layer, TRUE);
  gtk_overlay_add_overlay(overlay, layer);
  gtk_widget_show(layer);
  plugin->overlay_layer = GTK_WIDGET(g_object_ref(layer));
  plugin->overlay_allocate_handler = g_signal_connect(
      layer, "size-allocate", G_CALLBACK(OnOverlaySizeAllocate), plugin);
}

extern "C" void webview_gtk_plugin_set_texture_registrar(
    WebViewGtkPlugin* plugin, FlTextureRegistrar* registrar) {
  if (plugin == nullptr) {
    return;
  }
  if (plugin->texture_registrar == registrar) {
    return;
  }
  if (plugin->texture_registrar != nullptr) {
    g_object_unref(plugin->texture_registrar);
    plugin->texture_registrar = nullptr;
  }
  if (registrar != nullptr) {
    plugin->texture_registrar =
        FL_TEXTURE_REGISTRAR(g_object_ref(registrar));
  }
}

extern "C" void webview_gtk_plugin_dispose(WebViewGtkPlugin* plugin) {
  if (plugin == nullptr) {
    return;
  }
  std::vector<std::string> ids;
  for (const auto& pair : plugin->views) {
    ids.push_back(pair.first);
  }
  for (const std::string& id : ids) {
    DisposeView(plugin, id);
  }
  if (plugin->overlay_layer != nullptr) {
    if (plugin->overlay_allocate_handler != 0) {
      g_signal_handler_disconnect(plugin->overlay_layer,
                                  plugin->overlay_allocate_handler);
      plugin->overlay_allocate_handler = 0;
    }
    g_object_unref(plugin->overlay_layer);
    plugin->overlay_layer = nullptr;
  }
  if (plugin->texture_registrar != nullptr) {
    g_object_unref(plugin->texture_registrar);
    plugin->texture_registrar = nullptr;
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
  // WebKitGTK is loaded once process-wide (see GetWebKitApi) and is not
  // dlclose'd here because async JavaScript/cookie callbacks may still run.
  delete plugin;
}
