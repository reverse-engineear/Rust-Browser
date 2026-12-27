#ifndef RUNNER_WEBVIEW_GTK_PLUGIN_H_
#define RUNNER_WEBVIEW_GTK_PLUGIN_H_

#include <gtk/gtk.h>

#include <flutter_linux/flutter_linux.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct _WebViewGtkPlugin WebViewGtkPlugin;

// Creates the `rust_browser/webview` MethodChannel handler on |messenger|.
//
// WebKitGTK is loaded lazily with dlopen("libwebkit2gtk-4.1.so.0" /
// "libwebkit2gtk-4.0.so.0") so the normal Linux build does not need WebKit
// development headers or pkg-config packages. When no WebKitGTK runtime is
// present the plugin still answers isAvailable/create with an honest
// unavailable map so the Dart side falls back to the system browser.
//
// The Flutter Linux embedder exposes no platform-view API, so the plugin
// supports three hosting modes:
//
// * Texture embedding (opt-in, optional): when the runner supplies the
//   engine's FlTextureRegistrar via webview_gtk_plugin_set_texture_registrar()
//   and the loaded WebKitGTK exports the snapshot API, a view created with
//   `textureMode: true` or switched with `setTextureMode` is hosted in a
//   GtkOffscreenWindow, periodically snapshotted on the GTK main loop and
//   converted to RGBA for a FlPixelBufferTexture. Dart displays the returned
//   `textureId` with a Texture widget and forwards input with `sendPointer` /
//   `sendKey`. `isAvailable` reports `textureEmbedding: true/false` honestly.
//   Without a registrar or snapshot symbols this mode is unavailable and the
//   plugin falls back to the overlay/window paths below.
// * Embedded overlay (default): call webview_gtk_plugin_set_overlay() with
//   the GtkOverlay that wraps the FlView. Each WebKitGTK widget is placed in
//   a GtkFixed layer stacked above the Flutter surface and positioned with
//   the optional `setBounds` / `setVisible` channel methods. This is native
//   GTK child-window stacking, not a Flutter platform view: Flutter cannot
//   draw over, clip or transform the embedded WebView.
// * Fallback: if no overlay is attached, each view opens in a separate
//   top-level GTK window (transient for |parent_window| when provided).
WebViewGtkPlugin* webview_gtk_plugin_new(FlBinaryMessenger* messenger,
                                         GtkWindow* parent_window);

// Attaches the plugin to |overlay|, a GtkOverlay whose main child is the
// Flutter FlView. Must be called before views are created to enable embedded
// hosting; views created before this call use the top-level window fallback.
void webview_gtk_plugin_set_overlay(WebViewGtkPlugin* plugin,
                                    GtkOverlay* overlay);

// Enables the optional Flutter texture embedding path. Pass the
// FlTextureRegistrar from fl_engine_get_texture_registrar(). When set and the
// loaded WebKitGTK exports the snapshot API, `isAvailable` reports
// `textureEmbedding: true`, `create` accepts `textureMode: true`, and the
// optional `setTextureMode` method can switch a view between the native
// overlay/window path and an offscreen WebKitGTK texture (the returned
// `textureId` can be displayed with Flutter's `Texture` widget). Without a
// registrar or snapshot symbols the plugin falls back to the GtkOverlay
// child-window path and reports `textureEmbedding: false`.
void webview_gtk_plugin_set_texture_registrar(
    WebViewGtkPlugin* plugin, FlTextureRegistrar* registrar);

void webview_gtk_plugin_dispose(WebViewGtkPlugin* plugin);

#ifdef __cplusplus
}
#endif

#endif  // RUNNER_WEBVIEW_GTK_PLUGIN_H_
