import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var webViewPlugin: WebViewPlugin?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    webViewPlugin = WebViewPlugin.register(
      with: flutterViewController.engine.binaryMessenger,
      hostView: flutterViewController.view
    )

    super.awakeFromNib()
  }
}
