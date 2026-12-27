package com.example.rust_browser

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.Color
import android.net.Uri
import android.net.http.SslError
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.JavascriptInterface
import android.webkit.SslErrorHandler
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.plugin.platform.PlatformView
import org.json.JSONObject
import org.json.JSONTokener
import java.util.LinkedHashMap
import java.util.Locale

/**
 * Owns Android system WebView instances created through the
 * `rust_browser/webview` MethodChannel or the Flutter AndroidView factory.
 *
 * Security defaults:
 *  - JavaScript and DOM storage are enabled per the channel contract.
 *  - File/content access and universal file URL access are disabled.
 *  - Mixed content is never allowed and Safe Browsing is enabled when present.
 *  - Only http:// and https:// top-level navigations are accepted.
 *  - SSL errors are always cancelled and reported as `onError`.
 *  - No reflective JavaScript bridge is used. A single, minimal
 *    `addJavascriptInterface` object exposes only `postMessage(channel, json)`
 *    for the page -> host bridge; Android API 17+ requires @JavascriptInterface.
 */
internal class WebViewController(
  private val activity: Activity,
  private val eventSink: (String, Map<String, Any?>) -> Unit,
) {
  private val mainHandler = Handler(Looper.getMainLooper())
  private val views = LinkedHashMap<String, ManagedWebView>()

  internal class ManagedWebView(
    val viewId: String,
    val webView: WebView,
    val bridge: WebViewBridge,
  ) {
    var headers: Map<String, String> = emptyMap()
    var cookies: List<Map<String, Any?>> = emptyList()
    var attachedToActivity: Boolean = false
  }

  internal class WebViewBridge(
    private val controller: WebViewController,
    private val viewId: String,
  ) {
    /**
     * Minimal page -> native bridge. The JavaScript shim calls this with a
     * channel name and a JSON-encoded payload string. No other methods are
     * exposed to page JavaScript.
     */
    @JavascriptInterface
    fun postMessage(channel: String?, payload: String?) {
      controller.onBridgeMessage(
        viewId = viewId,
        channel = channel?.takeIf { it.isNotBlank() } ?: "default",
        payload = payload ?: "null",
      )
    }
  }

  fun runOnMain(block: () -> Unit) {
    if (Looper.myLooper() == Looper.getMainLooper()) {
      block()
    } else {
      mainHandler.post(block)
    }
  }

  fun hasView(viewId: String): Boolean = views.containsKey(viewId)

  fun create(
    viewId: String,
    javascriptEnabled: Boolean,
    headers: Map<String, String>,
    cookies: List<Map<String, Any?>>,
  ): WebView {
    dispose(viewId)
    val managed = createManaged(
      viewId = viewId,
      javascriptEnabled = javascriptEnabled,
      headers = headers,
      cookies = cookies,
      attachToActivity = true,
    )
    return managed.webView
  }

  private fun createManaged(
    viewId: String,
    javascriptEnabled: Boolean,
    headers: Map<String, String>,
    cookies: List<Map<String, Any?>>,
    attachToActivity: Boolean,
  ): ManagedWebView {
    val webView = WebView(activity)
    val bridge = WebViewBridge(this, viewId)
    val managed = ManagedWebView(viewId, webView, bridge)
    managed.headers = LinkedHashMap(headers)

    configureWebView(managed, javascriptEnabled)
    installCallbacks(managed)
    views[viewId] = managed

    if (headers.isNotEmpty()) {
      // Headers are applied to the next loadUrl() call; Android WebView does
      // not support a persistent custom header map for later navigations.
      managed.headers = LinkedHashMap(headers)
    }
    if (cookies.isNotEmpty()) {
      injectCookiesInternal(managed, cookies)
    }
    if (attachToActivity) {
      attachToActivityRoot(managed)
    }
    return managed
  }

  @Suppress("DEPRECATION")
  private fun configureWebView(managed: ManagedWebView, javascriptEnabled: Boolean) {
    val webView = managed.webView
    val settings = webView.settings
    settings.javaScriptEnabled = javascriptEnabled
    settings.domStorageEnabled = true
    settings.databaseEnabled = false
    settings.allowFileAccess = false
    settings.allowContentAccess = false
    settings.allowFileAccessFromFileURLs = false
    settings.allowUniversalAccessFromFileURLs = false
    settings.javaScriptCanOpenWindowsAutomatically = false
    settings.setSupportMultipleWindows(false)
    settings.mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
    settings.mediaPlaybackRequiresUserGesture = true
    settings.builtInZoomControls = false
    settings.displayZoomControls = false
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      settings.safeBrowsingEnabled = true
    }
    try {
      val cookies = CookieManager.getInstance()
      cookies.setAcceptCookie(true)
      cookies.setAcceptThirdPartyCookies(webView, false)
    } catch (_: Throwable) {
      // CookieManager can be unavailable on stripped-down WebView builds.
    }
    webView.setBackgroundColor(Color.WHITE)
    webView.addJavascriptInterface(managed.bridge, JS_BRIDGE_NAME)
  }

  private fun installCallbacks(managed: ManagedWebView) {
    val viewId = managed.viewId
    managed.webView.webViewClient = object : WebViewClient() {
      override fun onPageStarted(view: WebView?, url: String?, favicon: Bitmap?) {
        super.onPageStarted(view, url, favicon)
        val safeUrl = url ?: return
        emit("onPageStarted", mapOf("viewId" to viewId, "url" to safeUrl))
        emit("onUrlChanged", mapOf("viewId" to viewId, "url" to safeUrl))
      }

      override fun onPageFinished(view: WebView?, url: String?) {
        super.onPageFinished(view, url)
        val safeUrl = url ?: return
        emit("onPageFinished", mapOf("viewId" to viewId, "url" to safeUrl))
        injectPageShim(viewId)
      }

      override fun doUpdateVisitedHistory(view: WebView?, url: String?, isReload: Boolean) {
        super.doUpdateVisitedHistory(view, url, isReload)
        if (!url.isNullOrBlank()) {
          emit("onUrlChanged", mapOf("viewId" to viewId, "url" to url))
        }
      }

      override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
        val url = request?.url?.toString()
        if (url == null || !isAllowedHttpUrl(url)) {
          if (url != null) {
            emit(
              "onError",
              mapOf(
                "viewId" to viewId,
                "code" to -10,
                "description" to "Blocked non-http(s) navigation",
                "url" to url,
                "isMainFrame" to request.isForMainFrame,
              ),
            )
          }
          return true
        }
        return false
      }

      @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
      override fun shouldOverrideUrlLoading(view: WebView?, url: String?): Boolean {
        if (url == null || !isAllowedHttpUrl(url)) {
          if (url != null) {
            emit(
              "onError",
              mapOf(
                "viewId" to viewId,
                "code" to -10,
                "description" to "Blocked non-http(s) navigation",
                "url" to url,
                "isMainFrame" to true,
              ),
            )
          }
          return true
        }
        return false
      }

      override fun onReceivedError(
        view: WebView?,
        request: WebResourceRequest?,
        error: WebResourceError?,
      ) {
        super.onReceivedError(view, request, error)
        val url = request?.url?.toString() ?: view?.url
        emit(
          "onError",
          mapOf(
            "viewId" to viewId,
            "code" to (error?.errorCode ?: -1),
            "description" to (error?.description?.toString() ?: "Unknown WebView error"),
            "url" to url,
            "isMainFrame" to (request?.isForMainFrame ?: true),
          ),
        )
      }

      override fun onReceivedHttpError(
        view: WebView?,
        request: WebResourceRequest?,
        errorResponse: WebResourceResponse?,
      ) {
        super.onReceivedHttpError(view, request, errorResponse)
        val status = errorResponse?.statusCode ?: return
        if (request?.isForMainFrame == true && status >= 400) {
          val reason = errorResponse.reasonPhrase ?: ""
          emit(
            "onError",
            mapOf(
              "viewId" to viewId,
              "code" to -status,
              "description" to "HTTP $status $reason".trim(),
              "url" to request.url?.toString(),
              "isMainFrame" to true,
            ),
          )
        }
      }

      @Suppress("DEPRECATION")
      override fun onReceivedSslError(
        view: WebView?,
        handler: SslErrorHandler?,
        error: SslError?,
      ) {
        handler?.cancel()
        emit(
          "onError",
          mapOf(
            "viewId" to viewId,
            "code" to -11,
            "description" to "SSL error: ${error?.primaryError ?: -1}",
            "url" to (error?.url ?: view?.url),
            "isMainFrame" to true,
          ),
        )
      }
    }

    managed.webView.webChromeClient = object : WebChromeClient() {
      override fun onReceivedTitle(view: WebView?, title: String?) {
        super.onReceivedTitle(view, title)
        if (!title.isNullOrEmpty()) {
          emit("onTitleChanged", mapOf("viewId" to viewId, "title" to title))
        }
      }
    }
  }

  private fun attachToActivityRoot(managed: ManagedWebView) {
    val root = activity.findViewById<ViewGroup>(android.R.id.content) ?: return
    val webView = managed.webView
    val existingParent = webView.parent
    if (existingParent is ViewGroup) {
      existingParent.removeView(webView)
    }
    val params = ViewGroup.LayoutParams(
      ViewGroup.LayoutParams.MATCH_PARENT,
      ViewGroup.LayoutParams.MATCH_PARENT,
    )
    root.addView(webView, params)
    managed.attachedToActivity = true
    webView.bringToFront()
  }

  /**
   * Returns an existing WebView for a Flutter AndroidView platform view, or
   * creates one without attaching it to the Activity root (Flutter embeds it).
   */
  fun obtainForPlatformView(platformViewId: Int, args: Any?, javascriptEnabled: Boolean = true): WebView {
    val key = platformViewKey(platformViewId, args)
    val existing = views[key]
    if (existing != null) {
      val parent = existing.webView.parent
      if (parent is ViewGroup) {
        parent.removeView(existing.webView)
      }
      existing.attachedToActivity = false
      return existing.webView
    }
    return createManaged(
      viewId = key,
      javascriptEnabled = javascriptEnabled,
      headers = emptyMap(),
      cookies = emptyList(),
      attachToActivity = false,
    ).webView
  }

  fun platformViewKey(platformViewId: Int, args: Any?): String {
    val map = args as? Map<*, *>
    val fromArgs = map?.get("viewId")?.toString()
    if (!fromArgs.isNullOrBlank()) return fromArgs
    return "platform_view_$platformViewId"
  }

  fun loadUrl(
    viewId: String,
    url: String,
    headers: Map<String, String>,
    cookies: List<Map<String, Any?>>,
  ) {
    val managed = requireView(viewId)
    if (!isAllowedHttpUrl(url)) {
      throw IllegalArgumentException("Only http/https URLs with a host are supported")
    }
    if (headers.isNotEmpty()) {
      managed.headers = LinkedHashMap(headers)
    }
    if (cookies.isNotEmpty()) {
      injectCookiesInternal(managed, cookies)
    }
    if (managed.headers.isNotEmpty()) {
      managed.webView.loadUrl(url, LinkedHashMap(managed.headers))
    } else {
      managed.webView.loadUrl(url)
    }
  }

  fun evaluateJavascript(viewId: String, script: String, callback: (String?) -> Unit) {
    val managed = requireView(viewId)
    managed.webView.evaluateJavascript(script) { raw ->
      callback(decodeJsResult(raw))
    }
  }

  fun goBack(viewId: String): Boolean {
    val webView = requireView(viewId).webView
    if (!webView.canGoBack()) return false
    webView.goBack()
    return true
  }

  fun goForward(viewId: String): Boolean {
    val webView = requireView(viewId).webView
    if (!webView.canGoForward()) return false
    webView.goForward()
    return true
  }

  fun reload(viewId: String) {
    requireView(viewId).webView.reload()
  }

  fun postMessage(viewId: String, channel: String, payloadJson: String) {
    val managed = requireView(viewId)
    val channelLiteral = JSONObject.quote(channel)
    val payloadLiteral = JSONObject.quote(payloadJson)
    val script = "(function(){var p;try{p=JSON.parse($payloadLiteral);}catch(e){p=$payloadLiteral;}" +
      "var d={channel:$channelLiteral,payload:p};" +
      "try{window.dispatchEvent(new CustomEvent('rust-browser-message',{detail:d}));}catch(e){}" +
      "try{window.postMessage({source:'rust-browser',channel:d.channel,payload:d.payload},'*');}catch(e){}" +
      "})();"
    managed.webView.evaluateJavascript(script, null)
  }

  fun setHeaders(viewId: String, headers: Map<String, String>) {
    requireView(viewId).headers = LinkedHashMap(headers)
  }

  fun injectCookies(viewId: String, cookies: List<Map<String, Any?>>) {
    val managed = requireView(viewId)
    managed.cookies = managed.cookies + cookies
    injectCookiesInternal(managed, cookies)
  }

  private fun injectCookiesInternal(managed: ManagedWebView, cookies: List<Map<String, Any?>>) {
    val manager = CookieManager.getInstance()
    for (cookie in cookies) {
      val name = cookie["name"]?.toString()?.takeIf { it.isNotBlank() } ?: continue
      val value = cookie["value"]?.toString() ?: ""
      val domain = cookie["domain"]?.toString()?.trim()?.removePrefix(".") ?: ""
      val path = cookie["path"]?.toString()?.takeIf { it.isNotBlank() } ?: "/"
      val secure = cookie["secure"] == true
      val httpOnly = cookie["httpOnly"] == true
      val sameSite = normalizeSameSite(cookie["sameSite"]?.toString())
      val expiresAt = (cookie["expiresAt"] as? Number)?.toLong()
      val cookieUrl = cookieUrlFor(domain, secure, managed.webView.url) ?: continue
      val builder = StringBuilder()
      builder.append(name).append('=').append(value)
      if (domain.isNotEmpty()) builder.append("; Domain=").append(domain)
      builder.append("; Path=").append(path)
      if (expiresAt != null) {
        val maxAge = (expiresAt - System.currentTimeMillis() / 1000L).coerceAtLeast(0L)
        builder.append("; Max-Age=").append(maxAge)
      }
      if (secure) builder.append("; Secure")
      if (httpOnly) builder.append("; HttpOnly")
      if (sameSite != null) builder.append("; SameSite=").append(sameSite)
      try {
        manager.setCookie(cookieUrl, builder.toString())
      } catch (_: Throwable) {
        // Ignore malformed cookie entries rather than crashing the WebView.
      }
    }
    try {
      manager.flush()
    } catch (_: Throwable) {
      // Flush is best-effort.
    }
  }

  private fun cookieUrlFor(domain: String, secure: Boolean, currentUrl: String?): String? {
    if (domain.isNotEmpty()) {
      val scheme = if (secure) "https" else "http"
      return "$scheme://$domain/"
    }
    val parsed = currentUrl?.let { Uri.parse(it) }
    val host = parsed?.host ?: return null
    val scheme = parsed.scheme ?: if (secure) "https" else "http"
    return "$scheme://$host/"
  }

  private fun normalizeSameSite(raw: String?): String? {
    return when (raw?.trim()?.lowercase(Locale.US)) {
      null, "", "lax" -> "Lax"
      "strict" -> "Strict"
      "none", "no_restriction" -> "None"
      else -> "Lax"
    }
  }

  fun dispose(viewId: String) {
    val managed = views.remove(viewId) ?: return
    val webView = managed.webView
    try {
      webView.stopLoading()
    } catch (_: Throwable) {
    }
    try {
      webView.removeJavascriptInterface(JS_BRIDGE_NAME)
    } catch (_: Throwable) {
    }
    val parent = webView.parent
    if (parent is ViewGroup) {
      parent.removeView(webView)
    }
    try {
      webView.removeAllViews()
      webView.destroy()
    } catch (_: Throwable) {
    }
    managed.attachedToActivity = false
  }

  fun disposeAll() {
    val ids = views.keys.toList()
    for (id in ids) {
      dispose(id)
    }
  }

  private fun requireView(viewId: String): ManagedWebView {
    return views[viewId]
      ?: throw IllegalStateException("No WebView exists for viewId '$viewId'")
  }

  private fun injectPageShim(viewId: String) {
    val managed = views[viewId] ?: return
    val script = """
      (function() {
        window.__rustBrowserSendMessage = function(channel, payload) {
          try {
            var json;
            try { json = JSON.stringify(payload === undefined ? null : payload); }
            catch (e) { json = 'null'; }
            if (window.__rustBrowserNative && window.__rustBrowserNative.postMessage) {
              window.__rustBrowserNative.postMessage(String(channel), json);
            }
          } catch (e) {}
        };
      })();
    """.trimIndent()
    managed.webView.evaluateJavascript(script, null)
  }

  private fun onBridgeMessage(viewId: String, channel: String, payload: String) {
    runOnMain {
      val managed = views[viewId] ?: return@runOnMain
      emit(
        "onMessage",
        mapOf(
          "viewId" to viewId,
          "channel" to channel,
          "payload" to payload,
          "origin" to managed.webView.url,
        ),
      )
    }
  }

  private fun emit(method: String, args: Map<String, Any?>) {
    if (Looper.myLooper() == Looper.getMainLooper()) {
      eventSink(method, args)
    } else {
      mainHandler.post { eventSink(method, args) }
    }
  }

  private fun decodeJsResult(raw: String?): String? {
    if (raw == null || raw == "null") return null
    return try {
      val parsed = JSONTokener(raw).nextValue()
      when (parsed) {
        null -> null
        is String -> parsed
        else -> parsed.toString()
      }
    } catch (_: Throwable) {
      raw
    }
  }

  companion object {
    const val JS_BRIDGE_NAME = "__rustBrowserNative"

    fun isAllowedHttpUrl(url: String): Boolean {
      val trimmed = url.trim()
      if (trimmed.isEmpty()) return false
      if (trimmed.any { it.isWhitespace() || it.code < 0x20 || it.code == 0x7F }) return false
      val uri = Uri.parse(trimmed)
      val scheme = uri.scheme?.lowercase(Locale.US)
      if (scheme != "http" && scheme != "https") return false
      return !uri.host.isNullOrEmpty()
    }
  }

  /**
   * Wraps a managed WebView as a Flutter PlatformView so a future Dart
   * AndroidView(type: 'rust_browser/webview') can embed it directly.
   */
  internal class WebViewPlatformView(
    private val controller: WebViewController,
    private val key: String,
    private val platformViewId: Int,
    private val args: Any?,
  ) : PlatformView {
    private val webView: WebView = controller.obtainForPlatformView(platformViewId, args)

    override fun getView(): View = webView

    override fun dispose() {
      controller.dispose(key)
    }
  }

  internal class WebViewPlatformViewFactory(
    private val controller: WebViewController,
  ) : io.flutter.plugin.platform.PlatformViewFactory(
    io.flutter.plugin.common.StandardMessageCodec.INSTANCE,
  ) {
    override fun create(
      context: android.content.Context,
      viewId: Int,
      args: Any?,
    ): PlatformView {
      return WebViewPlatformView(
        controller = controller,
        key = controller.platformViewKey(viewId, args),
        platformViewId = viewId,
        args = args,
      )
    }
  }
}
