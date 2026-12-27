package com.example.rust_browser

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var webViewPlugin: WebViewPlugin? = null
    private var cdmPlugin: CdmPlugin? = null
    private var msePlugin: MsePlugin? = null
    private var keystorePlugin: KeystorePlugin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        webViewPlugin = WebViewPlugin.register(flutterEngine, this)
        cdmPlugin = CdmPlugin.register(flutterEngine)
        msePlugin = MsePlugin.register(flutterEngine, this)
        keystorePlugin = KeystorePlugin.register(flutterEngine)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        keystorePlugin?.dispose()
        keystorePlugin = null
        msePlugin?.dispose()
        msePlugin = null
        cdmPlugin?.dispose()
        cdmPlugin = null
        webViewPlugin?.dispose()
        webViewPlugin = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
