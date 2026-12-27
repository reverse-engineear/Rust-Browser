import Flutter
import UIKit
import WebKit

/// Native iOS WebView plugin implementing the `rust_browser/webview`
/// MethodChannel protocol version 1 on top of WKWebView.
///
/// The source is self-contained so it can be added directly to an iOS Runner
/// target. See README.md in this directory for registration and Xcode
/// integration steps.
public final class WebViewPlugin: NSObject, FlutterPlugin {
  private static let channelName = "rust_browser/webview"
  private static let protocolVersion = 1
  private static let supportedKind = "ios_wkwebview"

  private static let pageBridgeShim = """
  (function(){
  if(!window.__rustBrowserSendMessage){
  window.__rustBrowserSendMessage=function(channel,payload){
  var json;try{json=JSON.stringify(payload===undefined?null:payload);}catch(e){json='null';}
  try{if(window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.rustBrowser){window.webkit.messageHandlers.rustBrowser.postMessage(String(channel)+'\\n'+json);}}catch(e){}
  };}
  })();
  """

  private let channel: FlutterMethodChannel
  private weak var hostView: UIView?
  private var views: [String: WebViewEntry] = [:]
  private var viewIdsByWebView: [ObjectIdentifier: String] = [:]

  private struct CookieData {
    let name: String
    let value: String
    let domain: String
    let path: String
    let secure: Bool
    let httpOnly: Bool
    let sameSite: String
    let expiresAt: Double?
  }

  private final class WebViewEntry {
    let viewId: String
    let webView: WKWebView
    var headers: [String: String]
    var bounds: CGRect
    var visible: Bool
    var currentURL = ""
    var currentTitle = ""
    var titleObservation: NSKeyValueObservation?
    var urlObservation: NSKeyValueObservation?

    init(
      viewId: String,
      webView: WKWebView,
      headers: [String: String],
      bounds: CGRect,
      visible: Bool
    ) {
      self.viewId = viewId
      self.webView = webView
      self.headers = headers
      self.bounds = bounds
      self.visible = visible
    }
  }

  private final class ScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var plugin: WebViewPlugin?
    let viewId: String

    init(plugin: WebViewPlugin, viewId: String) {
      self.plugin = plugin
      self.viewId = viewId
    }

    func userContentController(
      _ userContentController: WKUserContentController,
      didReceive message: WKScriptMessage
    ) {
      plugin?.handleScriptMessage(viewId: viewId, message: message)
    }
  }

  /// Standard Flutter plugin registration path (for example from a generated
  /// registrant). Uses the registrar's Flutter view controller view as the
  /// host view when available.
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: WebViewPlugin.channelName,
      binaryMessenger: registrar.messenger()
    )
    let host = registrar.viewController?.view
    let instance = WebViewPlugin(channel: channel, hostView: host)
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  /// Runner-level registration for apps without a generated registrant.
  /// Call this from AppDelegate.didInitializeImplicitFlutterEngine and keep
  /// the returned instance alive. When `hostView` is nil, the plugin resolves
  /// the key window / FlutterViewController view lazily from UIKit when
  /// `create` is called.
  @discardableResult
  public static func register(
    with messenger: FlutterBinaryMessenger,
    hostView: UIView?
  ) -> WebViewPlugin {
    let channel = FlutterMethodChannel(
      name: WebViewPlugin.channelName,
      binaryMessenger: messenger
    )
    let instance = WebViewPlugin(channel: channel, hostView: hostView)
    channel.setMethodCallHandler { call, result in
      instance.handle(call, result: result)
    }
    return instance
  }

  private init(channel: FlutterMethodChannel, hostView: UIView?) {
    self.channel = channel
    self.hostView = hostView
    super.init()
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let protocolVersion = intValue(args["protocolVersion"]) ?? 0
    if protocolVersion != 0 && protocolVersion != WebViewPlugin.protocolVersion {
      result(FlutterError(
        code: "UNSUPPORTED",
        message: "Unsupported protocolVersion",
        details: nil
      ))
      return
    }
    let kind = args["kind"] as? String ?? ""
    var viewId = args["viewId"] as? String ?? "default"
    if viewId.isEmpty {
      viewId = "default"
    }
    let kindReason = unsupportedKindReason(kind)

    switch call.method {
    case "isAvailable":
      if let reason = kindReason {
        result(["available": false, "reason": reason])
        return
      }
      result([
        "available": true,
        "reason": "WKWebView (WebKit) available",
        "embedded": resolveHostView() != nil,
      ])
      return
    default:
      break
    }

    if let reason = kindReason {
      result(FlutterError(code: "UNSUPPORTED", message: reason, details: nil))
      return
    }

    switch call.method {
    case "create":
      handleCreate(viewId: viewId, args: args, result: result)
    case "loadUrl":
      handleLoadUrl(viewId: viewId, args: args, result: result)
    case "evaluateJavascript":
      handleEvaluateJavascript(viewId: viewId, args: args, result: result)
    case "goBack":
      handleHistory(viewId: viewId, forward: false, result: result)
    case "goForward":
      handleHistory(viewId: viewId, forward: true, result: result)
    case "reload":
      guard let entry = views[viewId] else {
        result(noViewError(viewId))
        return
      }
      entry.webView.reload()
      result(nil)
    case "dispose":
      disposeView(viewId)
      result(nil)
    case "postMessage":
      handlePostMessage(viewId: viewId, args: args, result: result)
    case "injectCookies":
      handleInjectCookies(viewId: viewId, args: args, result: result)
    case "setHeaders":
      guard let entry = views[viewId] else {
        result(noViewError(viewId))
        return
      }
      entry.headers = parseHeaders(args["headers"])
      result(nil)
    case "setBounds":
      handleSetBounds(viewId: viewId, args: args, result: result)
    case "setVisible":
      handleSetVisible(viewId: viewId, args: args, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Method handlers

  private func handleCreate(
    viewId: String,
    args: [String: Any],
    result: @escaping FlutterResult
  ) {
    disposeView(viewId)
    guard let host = resolveHostView() else {
      result([
        "available": false,
        "reason": "No UIKit host view is available to embed the WKWebView",
      ])
      return
    }
    let javaScriptEnabled = boolValue(args["javascriptEnabled"], fallback: true)
    let headers = parseHeaders(args["headers"])
    let cookies = parseCookies(args["cookies"])
    let configuration = WKWebViewConfiguration()

    configuration.defaultWebpagePreferences.allowsContentJavaScript =
      javaScriptEnabled
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    if #available(iOS 13.0, *) {
      configuration.preferences.isFraudulentWebsiteWarningEnabled = true
    }

    let messageHandler = ScriptMessageHandler(plugin: self, viewId: viewId)
    configuration.userContentController.add(messageHandler, name: "rustBrowser")
    configuration.userContentController.addUserScript(WKUserScript(
      source: WebViewPlugin.pageBridgeShim,
      injectionTime: .atDocumentStart,
      forMainFrameOnly: false
    ))

    let webView = WKWebView(frame: .zero, configuration: configuration)
    webView.navigationDelegate = self
    webView.uiDelegate = self
    webView.allowsBackForwardNavigationGestures = false
    webView.allowsLinkPreview = false
    if #available(iOS 16.4, *) {
      webView.isInspectable = false
    }

    let hostBounds = host.bounds
    let defaultBounds: CGRect
    if hostBounds.width > 0 && hostBounds.height > 0 {
      defaultBounds = hostBounds
    } else {
      let screenBounds = UIScreen.main.bounds
      if screenBounds.width > 0 && screenBounds.height > 0 {
        defaultBounds = screenBounds
      } else {
        defaultBounds = CGRect(x: 0, y: 0, width: 390, height: 844)
      }
    }
    let entry = WebViewEntry(
      viewId: viewId,
      webView: webView,
      headers: headers,
      bounds: defaultBounds,
      visible: boolValue(args["visible"], fallback: true)
    )
    views[viewId] = entry
    viewIdsByWebView[ObjectIdentifier(webView)] = viewId

    webView.autoresizingMask = []
    host.addSubview(webView)
    applyBounds(entry)
    webView.isHidden = !entry.visible
    observe(entry)

    if !cookies.isEmpty {
      addCookies(cookies, to: webView) {}
    }
    result(true)
  }

  private func handleLoadUrl(
    viewId: String,
    args: [String: Any],
    result: @escaping FlutterResult
  ) {
    guard let entry = views[viewId] else {
      result(noViewError(viewId))
      return
    }
    guard let rawUrl = args["url"] as? String,
          isHttpURL(rawUrl),
          let url = URL(string: rawUrl)
    else {
      result(FlutterError(
        code: "INVALID_URL",
        message: "Only http/https URLs with a host are supported",
        details: nil
      ))
      return
    }
    if let rawHeaders = args["headers"] {
      entry.headers = parseHeaders(rawHeaders)
    }
    let cookies = parseCookies(args["cookies"])
    addCookies(cookies, to: entry.webView) { [weak self] in
      guard let self = self, let liveEntry = self.views[viewId] else {
        result(nil)
        return
      }
      var request = URLRequest(
        url: url,
        cachePolicy: .useProtocolCachePolicy,
        timeoutInterval: 60
      )
      for (name, value) in liveEntry.headers {
        if self.isSafeHeaderName(name) && self.isSafeHeaderValue(value) {
          request.setValue(value, forHTTPHeaderField: name)
        }
      }
      liveEntry.webView.load(request)
      result(nil)
    }
  }

  private func handleEvaluateJavascript(
    viewId: String,
    args: [String: Any],
    result: @escaping FlutterResult
  ) {
    guard let entry = views[viewId] else {
      result(noViewError(viewId))
      return
    }
    let script = args["script"] as? String ?? ""
    entry.webView.evaluateJavaScript(script) { [weak self] value, error in
      if let error = error {
        result(FlutterError(
          code: "WEBVIEW_ERROR",
          message: error.localizedDescription,
          details: nil
        ))
        return
      }
      guard let self = self else {
        result(nil)
        return
      }
      if let value = value, !(value is NSNull) {
        result(self.javascriptResultToString(value))
      } else {
        result(nil)
      }
    }
  }

  private func handleHistory(
    viewId: String,
    forward: Bool,
    result: @escaping FlutterResult
  ) {
    guard let entry = views[viewId] else {
      result(noViewError(viewId))
      return
    }
    if forward {
      let can = entry.webView.canGoForward
      if can {
        entry.webView.goForward()
      }
      result(can)
    } else {
      let can = entry.webView.canGoBack
      if can {
        entry.webView.goBack()
      }
      result(can)
    }
  }

  private func handlePostMessage(
    viewId: String,
    args: [String: Any],
    result: @escaping FlutterResult
  ) {
    guard let entry = views[viewId] else {
      result(noViewError(viewId))
      return
    }
    let channelName = args["channel"] as? String ?? "default"
    let rawPayload = args["payload"] as? String ?? "null"
    let payload = rawPayload.isEmpty ? "null" : rawPayload
    let script = """
    (function(){var p;try{p=JSON.parse(\(jsStringLiteral(payload)));}\
    catch(e){p=\(jsStringLiteral(payload));}\
    var d={channel:\(jsStringLiteral(channelName)),payload:p};\
    try{window.dispatchEvent(new CustomEvent('rust-browser-message',\
    {detail:d}));}catch(e){}\
    try{window.postMessage({source:'rust-browser',channel:d.channel,\
    payload:d.payload},'*');}catch(e){}})();
    """
    entry.webView.evaluateJavaScript(script, completionHandler: nil)
    result(nil)
  }

  private func handleInjectCookies(
    viewId: String,
    args: [String: Any],
    result: @escaping FlutterResult
  ) {
    guard let entry = views[viewId] else {
      result(noViewError(viewId))
      return
    }
    let cookies = parseCookies(args["cookies"])
    addCookies(cookies, to: entry.webView) {
      result(nil)
    }
  }

  private func handleSetBounds(
    viewId: String,
    args: [String: Any],
    result: @escaping FlutterResult
  ) {
    guard let entry = views[viewId] else {
      result(noViewError(viewId))
      return
    }
    guard let rawX = doubleValue(args["x"]),
          let rawY = doubleValue(args["y"]),
          let rawWidth = doubleValue(args["width"]),
          let rawHeight = doubleValue(args["height"]),
          rawX.isFinite,
          rawY.isFinite,
          rawWidth.isFinite,
          rawHeight.isFinite
    else {
      result(FlutterError(
        code: "INVALID_ARGS",
        message: "setBounds requires finite numbers",
        details: nil
      ))
      return
    }
    if rawWidth < 0 || rawHeight < 0 {
      result(FlutterError(
        code: "INVALID_ARGS",
        message: "setBounds width and height must be non-negative",
        details: nil
      ))
      return
    }
    let width = min(100000.0, rawWidth)
    let height = min(100000.0, rawHeight)
    let x = min(100000.0, max(-100000.0, rawX))
    let y = min(100000.0, max(-100000.0, rawY))
    entry.bounds = CGRect(x: x, y: y, width: width, height: height)
    if args["visible"] != nil {
      entry.visible = boolValue(args["visible"], fallback: entry.visible)
    }
    applyBounds(entry)
    entry.webView.isHidden = !entry.visible
    result(true)
  }

  private func handleSetVisible(
    viewId: String,
    args: [String: Any],
    result: @escaping FlutterResult
  ) {
    guard let entry = views[viewId] else {
      result(noViewError(viewId))
      return
    }
    entry.visible = boolValue(args["visible"], fallback: true)
    entry.webView.isHidden = !entry.visible
    result(true)
  }

  // MARK: - Geometry / disposal / observations

  private func resolveHostView() -> UIView? {
    if let host = hostView, host.window != nil || host.superview != nil {
      return host
    }
    if let host = hostView {
      return host
    }
    let scenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
    for scene in scenes {
      if let keyWindow = scene.windows.first(where: { $0.isKeyWindow }) {
        return keyWindow.rootViewController?.view ?? keyWindow
      }
    }
    for scene in scenes {
      if let window = scene.windows.first {
        return window.rootViewController?.view ?? window
      }
    }
    return nil
  }

  private func applyBounds(_ entry: WebViewEntry) {
    guard entry.webView.superview != nil else { return }
    // UIKit views use top-left coordinates, which match the Flutter logical
    // bounds passed over the MethodChannel.
    entry.webView.frame = CGRect(
      x: entry.bounds.origin.x,
      y: entry.bounds.origin.y,
      width: entry.bounds.width,
      height: entry.bounds.height
    )
  }

  private func observe(_ entry: WebViewEntry) {
    entry.titleObservation = entry.webView.observe(
      \.title,
      options: [.new]
    ) { [weak self, weak entry] _, change in
      guard let self = self, let entry = entry else { return }
      guard let title = change.newValue ?? nil else { return }
      if title != entry.currentTitle {
        entry.currentTitle = title
        self.emit("onTitleChanged", viewId: entry.viewId, args: ["title": title])
      }
    }
    entry.urlObservation = entry.webView.observe(
      \.url,
      options: [.new]
    ) { [weak self, weak entry] _, change in
      guard let self = self, let entry = entry else { return }
      guard let url = change.newValue ?? nil else { return }
      let value = url.absoluteString
      if !value.isEmpty && value != entry.currentURL {
        entry.currentURL = value
        self.emit("onUrlChanged", viewId: entry.viewId, args: ["url": value])
      }
    }
  }

  private func disposeView(_ viewId: String) {
    guard let entry = views.removeValue(forKey: viewId) else { return }
    viewIdsByWebView.removeValue(forKey: ObjectIdentifier(entry.webView))
    entry.titleObservation?.invalidate()
    entry.urlObservation?.invalidate()
    entry.webView.stopLoading()
    entry.webView.navigationDelegate = nil
    entry.webView.uiDelegate = nil
    entry.webView.configuration.userContentController
      .removeScriptMessageHandler(forName: "rustBrowser")
    entry.webView.configuration.userContentController.removeAllUserScripts()
    entry.webView.removeFromSuperview()
  }

  // MARK: - Events

  fileprivate func handleScriptMessage(
    viewId: String,
    message: WKScriptMessage
  ) {
    guard views[viewId] != nil else { return }
    var body = "default\nnull"
    if let text = message.body as? String {
      body = text
    } else if let raw = message.body,
              JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let text = String(data: data, encoding: .utf8) {
      body = "default\n\(text)"
    } else if let raw = message.body {
      body = "default\n\(raw)"
    }
    var channelName = "default"
    var payload = body
    if let newline = body.firstIndex(of: "\n") {
      channelName = String(body[..<newline])
      payload = String(body[body.index(after: newline)...])
      if channelName.isEmpty {
        channelName = "default"
      }
    }
    var args: [String: Any] = [
      "channel": channelName,
      "payload": payload,
    ]
    let origin = originString(for: message)
    if !origin.isEmpty {
      args["origin"] = origin
    }
    emit("onMessage", viewId: viewId, args: args)
  }

  private func originString(for message: WKScriptMessage) -> String {
    let origin = message.frameInfo.securityOrigin
    let scheme = origin.`protocol`
    if scheme.isEmpty && origin.host.isEmpty {
      return ""
    }
    var value = "\(scheme)://\(origin.host)"
    let port = origin.port
    if port != 0 &&
        !((scheme == "https" && port == 443) ||
          (scheme == "http" && port == 80)) {
      value += ":\(port)"
    }
    return value
  }

  private func emit(_ method: String, viewId: String, args: [String: Any]) {
    var payload = args
    payload["viewId"] = viewId
    DispatchQueue.main.async { [weak self] in
      self?.channel.invokeMethod(method, arguments: payload)
    }
  }

  private func entryForWebView(_ webView: WKWebView) -> WebViewEntry? {
    guard let viewId = viewIdsByWebView[ObjectIdentifier(webView)] else {
      return nil
    }
    return views[viewId]
  }

  private func handleNavigationError(_ webView: WKWebView, _ error: Error) {
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain &&
        nsError.code == NSURLErrorCancelled {
      return
    }
    guard let entry = entryForWebView(webView) else { return }
    let url = (nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String)
      ?? webView.url?.absoluteString
      ?? ""
    emit("onError", viewId: entry.viewId, args: [
      "code": nsError.code,
      "description": error.localizedDescription,
      "url": url,
      "isMainFrame": true,
    ])
  }

  // MARK: - Cookies / helpers

  private func addCookies(
    _ cookies: [CookieData],
    to webView: WKWebView,
    completion: @escaping () -> Void
  ) {
    if cookies.isEmpty {
      completion()
      return
    }
    let store = webView.configuration.websiteDataStore.httpCookieStore
    var pending = cookies.count
    for cookie in cookies {
      guard let httpCookie = makeHTTPCookie(cookie) else {
        pending -= 1
        continue
      }
      store.setCookie(httpCookie) {
        DispatchQueue.main.async {
          pending -= 1
          if pending == 0 {
            completion()
          }
        }
      }
    }
    if pending == 0 {
      completion()
    }
  }

  private func makeHTTPCookie(_ cookie: CookieData) -> HTTPCookie? {
    if cookie.name.isEmpty || cookie.domain.isEmpty {
      return nil
    }
    var properties: [HTTPCookiePropertyKey: Any] = [
      .name: cookie.name,
      .value: cookie.value,
      .domain: cookie.domain,
      .path: cookie.path.isEmpty ? "/" : cookie.path,
      .secure: cookie.secure ? "TRUE" : "FALSE",
    ]
    if cookie.httpOnly {
      properties[HTTPCookiePropertyKey(rawValue: "HttpOnly")] = "TRUE"
    }
    properties[HTTPCookiePropertyKey(rawValue: "SameSite")] =
      normalizedSameSite(cookie.sameSite)
    if let expiresAt = cookie.expiresAt {
      let date = Date(timeIntervalSince1970: expiresAt)
      if date.timeIntervalSinceNow <= 0 {
        return nil
      }
      properties[.expires] = date
    }
    return HTTPCookie(properties: properties)
  }

  private func normalizedSameSite(_ raw: String) -> String {
    switch raw.lowercased() {
    case "strict":
      return "Strict"
    case "none":
      return "None"
    default:
      return "Lax"
    }
  }

  private func parseHeaders(_ raw: Any?) -> [String: String] {
    guard let map = raw as? [String: Any] else { return [:] }
    var headers: [String: String] = [:]
    for (name, value) in map {
      guard let stringValue = value as? String else { continue }
      if isSafeHeaderName(name) && isSafeHeaderValue(stringValue) {
        headers[name] = stringValue
      }
    }
    return headers
  }

  private func parseCookies(_ raw: Any?) -> [CookieData] {
    guard let list = raw as? [[String: Any]] else { return [] }
    var cookies: [CookieData] = []
    for item in list {
      guard let name = item["name"] as? String, !name.isEmpty else {
        continue
      }
      let rawPath = item["path"] as? String ?? "/"
      let cookie = CookieData(
        name: name,
        value: item["value"] as? String ?? "",
        domain: item["domain"] as? String ?? "",
        path: rawPath.isEmpty ? "/" : rawPath,
        secure: boolValue(item["secure"], fallback: false),
        httpOnly: boolValue(item["httpOnly"], fallback: false),
        sameSite: item["sameSite"] as? String ?? "Lax",
        expiresAt: doubleValue(item["expiresAt"])
      )
      cookies.append(cookie)
    }
    return cookies
  }

  private func unsupportedKindReason(_ kind: String) -> String? {
    if kind.isEmpty || kind == WebViewPlugin.supportedKind {
      return nil
    }
    return "iOS WebView plugin only supports kind '\(WebViewPlugin.supportedKind)' (got '\(kind)')"
  }

  private func noViewError(_ viewId: String) -> FlutterError {
    FlutterError(
      code: "NO_VIEW",
      message: "No WebView exists for viewId '\(viewId)'",
      details: nil
    )
  }

  private func isHttpURL(_ raw: String) -> Bool {
    if raw.isEmpty {
      return false
    }
    for scalar in raw.unicodeScalars {
      if scalar.value <= 0x20 || scalar.value == 0x7F {
        return false
      }
    }
    guard let components = URLComponents(string: raw),
          let scheme = components.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          let host = components.host,
          !host.isEmpty
    else {
      return false
    }
    return true
  }

  private func isSafeHeaderName(_ name: String) -> Bool {
    if name.isEmpty {
      return false
    }
    let allowed = "!#$%&'*+-.^_`|~"
    for scalar in name.unicodeScalars {
      let value = scalar.value
      let isAlphaNumeric =
        (value >= 0x30 && value <= 0x39) ||
        (value >= 0x41 && value <= 0x5A) ||
        (value >= 0x61 && value <= 0x7A)
      if !isAlphaNumeric && !allowed.unicodeScalars.contains(scalar) {
        return false
      }
    }
    return true
  }

  private func isSafeHeaderValue(_ value: String) -> Bool {
    for scalar in value.unicodeScalars {
      if scalar.value == 0x0D || scalar.value == 0x0A ||
          scalar.value == 0x00 || scalar.value == 0x7F {
        return false
      }
    }
    return true
  }

  private func javascriptResultToString(_ value: Any) -> String? {
    if let string = value as? String {
      return string
    }
    if let number = value as? NSNumber {
      return number.stringValue
    }
    if JSONSerialization.isValidJSONObject(value),
       let data = try? JSONSerialization.data(withJSONObject: value),
       let text = String(data: data, encoding: .utf8) {
      return text
    }
    return "\(value)"
  }

  private func jsStringLiteral(_ value: String) -> String {
    var out = "\""
    for scalar in value.unicodeScalars {
      switch scalar.value {
      case 0x22:
        out += "\\\""
      case 0x5C:
        out += "\\\\"
      case 0x0A:
        out += "\\n"
      case 0x0D:
        out += "\\r"
      case 0x09:
        out += "\\t"
      case 0x00...0x1F:
        out += String(format: "\\u%04x", scalar.value)
      default:
        out.unicodeScalars.append(scalar)
      }
    }
    out += "\""
    return out
  }

  private func intValue(_ value: Any?) -> Int? {
    if let number = value as? NSNumber {
      return number.intValue
    }
    if let integer = value as? Int {
      return integer
    }
    return nil
  }

  private func doubleValue(_ value: Any?) -> Double? {
    if let number = value as? NSNumber {
      return number.doubleValue
    }
    if let double = value as? Double {
      return double
    }
    if let integer = value as? Int {
      return Double(integer)
    }
    return nil
  }

  private func boolValue(_ value: Any?, fallback defaultValue: Bool) -> Bool {
    if let number = value as? NSNumber {
      return number.boolValue
    }
    if let boolean = value as? Bool {
      return boolean
    }
    return defaultValue
  }
}

// MARK: - WKNavigationDelegate

extension WebViewPlugin: WKNavigationDelegate {
  public func webView(
    _ webView: WKWebView,
    didStartProvisionalNavigation navigation: WKNavigation!
  ) {
    guard let entry = entryForWebView(webView) else { return }
    let url = webView.url?.absoluteString ?? entry.currentURL
    if !url.isEmpty {
      entry.currentURL = url
    }
    emit("onPageStarted", viewId: entry.viewId, args: ["url": url])
    emit("onUrlChanged", viewId: entry.viewId, args: ["url": url])
  }

  public func webView(
    _ webView: WKWebView,
    didCommit navigation: WKNavigation!
  ) {
    guard let entry = entryForWebView(webView) else { return }
    let url = webView.url?.absoluteString ?? entry.currentURL
    if !url.isEmpty && url != entry.currentURL {
      entry.currentURL = url
      emit("onUrlChanged", viewId: entry.viewId, args: ["url": url])
    }
  }

  public func webView(
    _ webView: WKWebView,
    didFinish navigation: WKNavigation!
  ) {
    guard let entry = entryForWebView(webView) else { return }
    let url = webView.url?.absoluteString ?? entry.currentURL
    if !url.isEmpty {
      entry.currentURL = url
    }
    emit("onPageFinished", viewId: entry.viewId, args: ["url": url])
    if let title = webView.title, !title.isEmpty,
       title != entry.currentTitle {
      entry.currentTitle = title
      emit("onTitleChanged", viewId: entry.viewId, args: ["title": title])
    }
  }

  public func webView(
    _ webView: WKWebView,
    didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    handleNavigationError(webView, error)
  }

  public func webView(
    _ webView: WKWebView,
    didFail navigation: WKNavigation!,
    withError error: Error
  ) {
    handleNavigationError(webView, error)
  }

  public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    guard let entry = entryForWebView(webView) else { return }
    emit("onError", viewId: entry.viewId, args: [
      "code": -12,
      "description": "Web content process terminated",
      "url": webView.url?.absoluteString ?? entry.currentURL,
      "isMainFrame": true,
    ])
  }

  public func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    let url = navigationAction.request.url?.absoluteString ?? ""
    if url == "about:blank" || isHttpURL(url) {
      decisionHandler(.allow)
      return
    }
    if let entry = entryForWebView(webView) {
      emit("onError", viewId: entry.viewId, args: [
        "code": -10,
        "description": "Blocked non-http(s) navigation",
        "url": url,
        "isMainFrame": navigationAction.targetFrame?.isMainFrame ?? true,
      ])
    }
    decisionHandler(.cancel)
  }
}

// MARK: - WKUIDelegate

extension WebViewPlugin: WKUIDelegate {
  public func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    // Popups are disabled; report the blocked request to Dart.
    if let entry = entryForWebView(webView) {
      let url = navigationAction.request.url?.absoluteString ?? ""
      emit("onError", viewId: entry.viewId, args: [
        "code": -11,
        "description": "Blocked popup window",
        "url": url,
        "isMainFrame": false,
      ])
    }
    return nil
  }
}
