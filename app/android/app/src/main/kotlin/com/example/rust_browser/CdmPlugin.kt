package com.example.rust_browser

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/**
 * Native Android implementation of the `rust_browser/cdm` MethodChannel.
 *
 * Register from MainActivity.configureFlutterEngine:
 *
 *   CdmPlugin.register(flutterEngine)
 *
 * Methods: probeCapabilities, createSession/openSession, generateRequest,
 * updateLicense, getKeyStatus, closeSession, release. Native -> Dart events
 * are sent as `cdmEvents` method calls on the same channel.
 *
 * MediaDrm work runs on a dedicated single-thread executor; results and events
 * are delivered back on the Android main thread.
 */
class CdmPlugin private constructor(
  private val channel: MethodChannel,
) : MethodChannel.MethodCallHandler {
  private val mainHandler = Handler(Looper.getMainLooper())
  private val executor = Executors.newSingleThreadExecutor { runnable ->
    Thread(runnable, "rust-browser-cdm").apply { isDaemon = true }
  }
  @Volatile
  private var disposed = false
  private val controller = MediaDrmCdmController { event -> emitEvent(event) }

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    if (call.method !in METHODS) {
      result.notImplemented()
      return
    }
    val args = toStringKeyMap(call.arguments)
    try {
      executor.execute {
        try {
          val response = handleMethod(call.method, args)
          mainHandler.post {
            if (!disposed) {
              try {
                result.success(response)
              } catch (_: Throwable) {
              }
            }
          }
        } catch (e: CdmException) {
          mainHandler.post {
            if (!disposed) {
              try {
                result.error(e.code, e.message, e.details)
              } catch (_: Throwable) {
              }
            }
          }
        } catch (t: Throwable) {
          mainHandler.post {
            if (!disposed) {
              try {
                result.error(
                  "MEDIA_DRM_ERROR",
                  t.message ?: t.javaClass.simpleName,
                  mapOf("exception" to t.javaClass.simpleName),
                )
              } catch (_: Throwable) {
              }
            }
          }
        }
      }
    } catch (_: RejectedExecutionException) {
      try {
        result.error("DISPOSED", "CDM plugin is disposed", null)
      } catch (_: Throwable) {
      }
    }
  }

  private fun handleMethod(method: String, args: Map<String, Any?>): Any? {
    val protocol = (args["protocolVersion"] as? Number)?.toInt()
    if (protocol != null && protocol != PROTOCOL_VERSION) {
      throw CdmException(
        "UNSUPPORTED",
        "Unsupported protocolVersion $protocol (expected $PROTOCOL_VERSION)",
      )
    }
    return when (method) {
      "probeCapabilities" -> controller.probeCapabilities()
      "createSession", "openSession" -> controller.createSession(args)
      "generateRequest" -> controller.generateRequest(args)
      "updateLicense" -> controller.updateLicense(args)
      "getKeyStatus" -> controller.getKeyStatus(args)
      "closeSession" -> controller.closeSession(args)
      "release" -> controller.release()
      else -> throw CdmException("UNSUPPORTED", "Unsupported method '$method'")
    }
  }

  private fun emitEvent(event: Map<String, Any?>) {
    if (disposed) return
    mainHandler.post {
      if (disposed) return@post
      try {
        channel.invokeMethod("cdmEvents", event)
      } catch (_: Throwable) {
      }
    }
  }

  private fun toStringKeyMap(raw: Any?): Map<String, Any?> {
    if (raw !is Map<*, *>) return emptyMap()
    val out = LinkedHashMap<String, Any?>()
    for ((key, value) in raw) {
      if (key != null) out[key.toString()] = value
    }
    return out
  }

  fun dispose() {
    if (disposed) return
    disposed = true
    try {
      executor.execute {
        try {
          controller.release()
        } catch (_: Throwable) {
        }
      }
    } catch (_: Throwable) {
    }
    try {
      executor.shutdown()
    } catch (_: Throwable) {
    }
    try {
      channel.setMethodCallHandler(null)
    } catch (_: Throwable) {
    }
  }

  companion object {
    const val CHANNEL_NAME = "rust_browser/cdm"
    const val PROTOCOL_VERSION = 1

    private val METHODS = setOf(
      "probeCapabilities",
      "createSession",
      "openSession",
      "generateRequest",
      "updateLicense",
      "getKeyStatus",
      "closeSession",
      "release",
    )

    @JvmStatic
    fun register(flutterEngine: FlutterEngine): CdmPlugin {
      val channel = MethodChannel(
        flutterEngine.dartExecutor.binaryMessenger,
        CHANNEL_NAME,
      )
      val plugin = CdmPlugin(channel)
      channel.setMethodCallHandler(plugin)
      return plugin
    }
  }
}
