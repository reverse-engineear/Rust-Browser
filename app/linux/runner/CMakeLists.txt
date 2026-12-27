cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
#
# webview_gtk_plugin.cc uses only GTK3/GLib/cairo/Flutter-Linux headers plus
# dlopen()/dlsym() to load WebKitGTK and libsoup at runtime, so it builds
# whether or not WebKit development headers or a Flutter platform-view API are
# installed. The embedded overlay path relies only on GtkOverlay/GtkFixed
# (standard GTK3) and falls back to a top-level GTK window if no overlay is
# attached by my_application.cc. When the runner supplies the engine's
# FlTextureRegistrar (fl_engine_get_texture_registrar), views can optionally be
# rendered offscreen with WebKitGTK snapshots into an FlPixelBufferTexture;
# cairo is linked transitively by PkgConfig::GTK.
# gpu_surface_plugin.cc uses the same Flutter Linux embedder texture API
# (FlPixelBufferTexture + FlTextureRegistrar) to present bounded straight-RGBA
# frames copied from Dart into Flutter textures via rust_browser/gpu_surface.
add_executable(${BINARY_NAME}
  "cdm_plugin.cc"
  "gpu_surface_plugin.cc"
  "main.cc"
  "mse_plugin.cc"
  "my_application.cc"
  "webview_gtk_plugin.cc"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the application ID.
add_definitions(-DAPPLICATION_ID="${APPLICATION_ID}")

# Add dependency libraries. Add any application-specific dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter)
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::GTK)
target_link_libraries(${BINARY_NAME} PRIVATE ${CMAKE_DL_LIBS})

target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")
