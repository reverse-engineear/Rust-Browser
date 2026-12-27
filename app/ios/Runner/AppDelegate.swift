import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var webViewPlugin: WebViewPlugin?
  private var keystorePlugin: KeystorePlugin?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    // Runner-local native WebView plugin. The host view is resolved lazily
    // from the key window / FlutterViewController when `create` is called.
    webViewPlugin = WebViewPlugin.register(
      with: engineBridge.applicationRegistrar.messenger(),
      hostView: nil
    )
    keystorePlugin = KeystorePlugin.register(
      with: engineBridge.applicationRegistrar.messenger()
    )
  }
}
