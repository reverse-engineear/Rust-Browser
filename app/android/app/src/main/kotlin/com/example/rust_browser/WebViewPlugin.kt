package com.example.rust_browser

import android.app.Activity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Native Android implementation of the `rust_browser/webview` MethodChannel.
 *
 * Register from MainActivity.configureFlutterEngine:
 *
 *   WebViewPlugin.register(flutterEngine, this)
 *
 * A Dart side AndroidView with viewType `rust_browser/webview` also works via
 * the registered PlatformViewFactory, but the MethodChannel contract alone
 * creates and manages the WebView (attached as a full-size child of the
 * Activity content root when the Dart side does not embed an AndroidView).
 *
 * Optional GeckoView: GeckoView requires the org.mozilla.geckoview Maven
 * dependency, which this project intentionally does not add. The
 * `android_geckoview` kind reports unavailable with an explanatory reason so
 * the Dart HybridEngineHost falls back to the system browser.
 */
class WebViewPlugin private constructor(
  private val controller: WebViewController,
  private val channel: MethodChannel,
) : MethodChannel.MethodCallHandler {

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    controller.runOnMain {
      try {
        handleMethodCall(call, result)
      } catch (e: Throwable) {
        result.error(
          "WEBVIEW_ERROR",
          e.message ?: e.javaClass.simpleName,
          null,
        )
      }
    }
  }

  private fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
    val args = arguments(call)
    val protocolVersion = (args["protocolVersion"] as? Number)?.toInt()
    if (protocolVersion != null && protocolVersion != PROTOCOL_VERSION) {
      result.error(
        "UNSUPPORTED",
        "Unsupported protocolVersion $protocolVersion (expected $PROTOCOL_VERSION)",
        null,
      )
      return
    }

    val kind = args["kind"]?.toString()
    if (call.method == "isAvailable") {
      handleIsAvailable(kind, result)
      return
    }

    val unsupported = unavailableReason(kind)
    if (unsupported != null) {
      result.error("UNSUPPORTED", unsupported, null)
      return
    }

    when (call.method) {
      "create" -> handleCreate(call, result)
      "loadUrl" -> handleLoadUrl(call, result)
      "evaluateJavascript" -> handleEvaluateJavascript(call, result)
      "goBack" -> handleGoBack(call, result)
      "goForward" -> handleGoForward(call, result)
      "reload" -> handleReload(call, result)
      "dispose" -> handleDispose(call, result)
      "postMessage" -> handlePostMessage(call, result)
      "injectCookies" -> handleInjectCookies(call, result)
      "setHeaders" -> handleSetHeaders(call, result)
      else -> result.notImplemented()
    }
  }

  private fun handleIsAvailable(kind: String?, result: MethodChannel.Result) {
    val reason = unavailableReason(kind)
    if (reason != null) {
      result.success(mapOf("available" to false, "reason" to reason))
      return
    }
    result.success(true)
  }

  private fun handleCreate(call: MethodCall, result: MethodChannel.Result) {
    val args = arguments(call)
    val viewId = viewId(call)
    val javascriptEnabled = (args["javascriptEnabled"] as? Boolean) ?: true
    val headers = toStringMap(args["headers"])
    val cookies = toCookieList(args["cookies"])
    try {
      controller.create(viewId, javascriptEnabled, headers, cookies)
      result.success(true)
    } catch (e: Throwable) {
      result.success(
        mapOf(
          "available" to false,
          "reason" to "Failed to create Android WebView: ${e.message ?: e.javaClass.simpleName}",
        ),
      )
    }
  }

  private fun handleLoadUrl(call: MethodCall, result: MethodChannel.Result) {
    val args = arguments(call)
    val id = viewId(call)
    if (!requireView(id, result)) return
    val url = args["url"]?.toString()
    if (url.isNullOrBlank()) {
      result.error("INVALID_URL", "Missing url", null)
      return
    }
    if (!WebViewController.isAllowedHttpUrl(url)) {
      result.error("INVALID_URL", "Only http/https URLs with a host are supported", null)
      return
    }
    val headers = toStringMap(args["headers"])
    val cookies = toCookieList(args["cookies"])
    try {
      controller.loadUrl(id, url, headers, cookies)
      result.success(null)
    } catch (e: Throwable) {
      result.error("LOAD_FAILED", e.message ?: "Failed to load URL", null)
    }
  }

  private fun handleEvaluateJavascript(call: MethodCall, result: MethodChannel.Result) {
    val id = viewId(call)
    if (!requireView(id, result)) return
    val script = arguments(call)["script"]?.toString() ?: ""
    controller.evaluateJavascript(id, script) { value ->
      result.success(value)
    }
  }

  private fun handleGoBack(call: MethodCall, result: MethodChannel.Result) {
    val id = viewId(call)
    if (!requireView(id, result)) return
    result.success(controller.goBack(id))
  }

  private fun handleGoForward(call: MethodCall, result: MethodChannel.Result) {
    val id = viewId(call)
    if (!requireView(id, result)) return
    result.success(controller.goForward(id))
  }

  private fun handleReload(call: MethodCall, result: MethodChannel.Result) {
    val id = viewId(call)
    if (!requireView(id, result)) return
    controller.reload(id)
    result.success(null)
  }

  private fun handleDispose(call: MethodCall, result: MethodChannel.Result) {
    controller.dispose(viewId(call))
    result.success(null)
  }

  private fun handlePostMessage(call: MethodCall, result: MethodChannel.Result) {
    val args = arguments(call)
    val id = viewId(call)
    if (!requireView(id, result)) return
    val channelName = args["channel"]?.toString() ?: "default"
    val payload = args["payload"]?.toString() ?: "null"
    controller.postMessage(id, channelName, payload)
    result.success(null)
  }

  private fun handleInjectCookies(call: MethodCall, result: MethodChannel.Result) {
    val id = viewId(call)
    if (!requireView(id, result)) return
    val cookies = toCookieList(arguments(call)["cookies"])
    controller.injectCookies(id, cookies)
    result.success(null)
  }

  private fun handleSetHeaders(call: MethodCall, result: MethodChannel.Result) {
    val id = viewId(call)
    if (!requireView(id, result)) return
    val headers = toStringMap(arguments(call)["headers"])
    controller.setHeaders(id, headers)
    result.success(null)
  }

  private fun requireView(viewId: String, result: MethodChannel.Result): Boolean {
    if (!controller.hasView(viewId)) {
      result.error("NO_VIEW", "No WebView exists for viewId '$viewId'", null)
      return false
    }
    return true
  }

  private fun viewId(call: MethodCall): String {
    return arguments(call)["viewId"]?.toString()?.takeIf { it.isNotBlank() } ?: "default"
  }

  private fun arguments(call: MethodCall): Map<*, *> {
    return call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
  }

  private fun toStringMap(raw: Any?): Map<String, String> {
    val map = raw as? Map<*, *> ?: return emptyMap()
    val out = LinkedHashMap<String, String>()
    for ((key, value) in map) {
      if (key != null && value != null) {
        out[key.toString()] = value.toString()
      }
    }
    return out
  }

  private fun toCookieList(raw: Any?): List<Map<String, Any?>> {
    val list = raw as? List<*> ?: return emptyList()
    val out = ArrayList<Map<String, Any?>>(list.size)
    for (item in list) {
      val map = item as? Map<*, *> ?: continue
      val cookie = LinkedHashMap<String, Any?>()
      for ((key, value) in map) {
        if (key != null) cookie[key.toString()] = value
      }
      out.add(cookie)
    }
    return out
  }

  private fun unavailableReason(kind: String?): String? {
    if (kind == null || kind == KIND_ANDROID_WEBVIEW) return null
    if (kind == KIND_ANDROID_GECKOVIEW) {
      return "GeckoView is not bundled (no org.mozilla.geckoview dependency); " +
        "using Android System WebView or system browser fallback"
    }
    return "Android WebView plugin does not support kind '$kind'"
  }

  fun dispose() {
    controller.runOnMain {
      controller.disposeAll()
      channel.setMethodCallHandler(null)
    }
  }

  companion object {
    const val CHANNEL_NAME = "rust_browser/webview"
    const val VIEW_TYPE = "rust_browser/webview"
    const val PROTOCOL_VERSION = 1
    const val KIND_ANDROID_WEBVIEW = "android_webview"
    const val KIND_ANDROID_GECKOVIEW = "android_geckoview"

    @JvmStatic
    fun register(flutterEngine: FlutterEngine, activity: Activity): WebViewPlugin {
      val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_NAME)
      val controller = WebViewController(activity) { method, args ->
        channel.invokeMethod(method, args)
      }
      val plugin = WebViewPlugin(controller, channel)
      channel.setMethodCallHandler(plugin)
      flutterEngine.platformViewsController.registry.registerViewFactory(
        VIEW_TYPE,
        WebViewController.WebViewPlatformViewFactory(controller),
      )
      return plugin
    }
  }
}
