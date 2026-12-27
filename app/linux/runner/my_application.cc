#include "my_application.h"

#include <flutter_linux/flutter_linux.h>

#include "mse_plugin.h"
#include "cdm_plugin.h"
#include "flutter/generated_plugin_registrant.h"
#include "gpu_surface_plugin.h"
#include "webview_gtk_plugin.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  WebViewGtkPlugin* webview_plugin;
  CdmPlugin* cdm_plugin;
  MsePlugin* mse_plugin;
  GpuSurfacePlugin* gpu_surface_plugin;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  gtk_window_set_default_size(window, 440, 900);

  // If you want to use a header bar, uncomment the following lines.
  // Header bars are commonly used in GNOME based desktop environments and
  // allow additional widgets to be added to the title bar.
  // See https://docs.gtk.org/gtk3/class.HeaderBar.html
  // GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
  // gtk_widget_show(GTK_WIDGET(header_bar));
  // gtk_header_bar_set_show_close_button(header_bar, TRUE);
  // gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));

  gtk_window_set_title(window, "Rust Browser");

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);

  // The embedder in this repository has no platform-view API. Wrap the
  // Flutter view in a GtkOverlay so the native WebView plugin can stack a
  // GtkFixed native layer above Flutter for child-window embedding. If the
  // overlay cannot be used the plugin falls back to a top-level GTK window.
  GtkWidget* overlay = gtk_overlay_new();
  gtk_container_add(GTK_CONTAINER(window), overlay);
  gtk_container_add(GTK_CONTAINER(overlay), GTK_WIDGET(view));
  gtk_widget_show(GTK_WIDGET(view));
  gtk_widget_show(overlay);

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  // Native WebView plugin (rust_browser/webview). WebKitGTK is loaded via
  // dlopen at runtime; when unavailable the plugin answers isAvailable=false.
  FlEngine* engine = fl_view_get_engine(view);
  FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(engine);
  self->webview_plugin = webview_gtk_plugin_new(messenger, window);
  if (self->webview_plugin != nullptr) {
    // Optional Flutter texture embedding: offscreen WebKitGTK snapshots are
    // registered as an FlPixelBufferTexture. If snapshot symbols are missing
    // at runtime the plugin reports textureEmbedding=false and keeps using the
    // GtkOverlay child-window path below.
    webview_gtk_plugin_set_texture_registrar(
        self->webview_plugin, fl_engine_get_texture_registrar(engine));
    webview_gtk_plugin_set_overlay(self->webview_plugin, GTK_OVERLAY(overlay));
  }
  // Native platform CDM plugin (rust_browser/cdm). GStreamer/FFmpeg are
  // probed via dlopen; no platform CDM plugin is bundled on Linux.
  self->cdm_plugin = cdm_plugin_new(messenger);
  // Native platform MSE plugin (rust_browser/mse). GStreamer runtime symbols
  // are loaded via dlopen for playbin playback and FFmpeg is probed for the
  // external-key fallback signal; appended bytes live in temp files under the
  // system temp directory's rust_browser_mse folder.
  self->mse_plugin = mse_plugin_new(messenger);
  // Native GPU surface presenter (rust_browser/gpu_surface). Registers
  // FlPixelBufferTexture instances with the engine's FlTextureRegistrar so
  // Dart can display RGBA frames via Flutter's Texture widget. This is a
  // readback-to-Flutter-texture bridge (not zero-copy GPU external memory);
  // capabilities reports that honestly.
  self->gpu_surface_plugin = gpu_surface_plugin_new(messenger, engine);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  // Perform any actions required at application shutdown. Unregister the GPU
  // surface textures while the Flutter engine/registrar is still alive.
  if (self->gpu_surface_plugin != nullptr) {
    gpu_surface_plugin_dispose(self->gpu_surface_plugin);
    self->gpu_surface_plugin = nullptr;
  }

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  if (self->webview_plugin != nullptr) {
    webview_gtk_plugin_dispose(self->webview_plugin);
    self->webview_plugin = nullptr;
  }
  if (self->cdm_plugin != nullptr) {
    cdm_plugin_dispose(self->cdm_plugin);
    self->cdm_plugin = nullptr;
  }
  if (self->mse_plugin != nullptr) {
    mse_plugin_dispose(self->mse_plugin);
    self->mse_plugin = nullptr;
  }
  if (self->gpu_surface_plugin != nullptr) {
    gpu_surface_plugin_dispose(self->gpu_surface_plugin);
    self->gpu_surface_plugin = nullptr;
  }
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {
  self->webview_plugin = nullptr;
  self->cdm_plugin = nullptr;
  self->mse_plugin = nullptr;
  self->gpu_surface_plugin = nullptr;
}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
