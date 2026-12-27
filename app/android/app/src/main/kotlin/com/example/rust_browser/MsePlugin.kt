package com.example.rust_browser

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/**
 * Native Android implementation of the `rust_browser/mse` MethodChannel.
 *
 * Register from MainActivity.configureFlutterEngine:
 *
 *   MsePlugin.register(flutterEngine, this)
 *
 * Methods: probeCapabilities, createSession, createSourceBuffer, appendBuffer,
 * addKey, removeRange, setDuration, endOfStream, play, pause, seek,
 * getPosition, getState, closeSession, release. Native -> Dart events are sent
 * as `mseEvents` method calls on the same channel.
 *
 * Session/file work runs on a dedicated single-thread executor; playback
 * (MediaPlayer) and event delivery run on the Android main thread.
 */
class MsePlugin private constructor(
  private val channel: MethodChannel,
  context: Context,
) : MethodChannel.MethodCallHandler {
  private val mainHandler = Handler(Looper.getMainLooper())
  private val executor = Executors.newSingleThreadExecutor { runnable ->
    Thread(runnable, "rust-browser-mse").apply { isDaemon = true }
  }
  @Volatile
  private var disposed = false
  private val controller = ExoPlayerMseController(context) { event -> emitEvent(event) }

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
        } catch (e: MseException) {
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
                  "MSE_ERROR",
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
        result.error("DISPOSED", "MSE plugin is disposed", null)
      } catch (_: Throwable) {
      }
    }
  }

  private fun handleMethod(method: String, args: Map<String, Any?>): Any? {
    val protocol = (args["protocolVersion"] as? Number)?.toInt()
    if (protocol != null && protocol != PROTOCOL_VERSION) {
      throw MseException(
        "UNSUPPORTED",
        "Unsupported protocolVersion $protocol (expected $PROTOCOL_VERSION)",
      )
    }
    return when (method) {
      "probeCapabilities" -> controller.probeCapabilities()
      "createSession" -> controller.createSession(args)
      "createSourceBuffer" -> controller.createSourceBuffer(args)
      "appendBuffer" -> controller.appendBuffer(args)
      "addKey" -> controller.addKey(args)
      "removeRange" -> controller.removeRange(args)
      "setDuration" -> controller.setDuration(args)
      "endOfStream" -> controller.endOfStream(args)
      "play" -> controller.play(args)
      "pause" -> controller.pause(args)
      "seek" -> controller.seek(args)
      "getPosition" -> controller.getPosition(args)
      "getState" -> controller.getState(args)
      "closeSession" -> controller.closeSession(args)
      "release" -> controller.release()
      else -> throw MseException("UNSUPPORTED", "Unsupported method '$method'")
    }
  }

  private fun emitEvent(event: Map<String, Any?>) {
    if (disposed) return
    mainHandler.post {
      if (disposed) return@post
      try {
        channel.invokeMethod("mseEvents", event)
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
    const val CHANNEL_NAME = "rust_browser/mse"
    const val PROTOCOL_VERSION = 1

    private val METHODS = setOf(
      "probeCapabilities",
      "createSession",
      "createSourceBuffer",
      "appendBuffer",
      "addKey",
      "removeRange",
      "setDuration",
      "endOfStream",
      "play",
      "pause",
      "seek",
      "getPosition",
      "getState",
      "closeSession",
      "release",
    )

    @JvmStatic
    fun register(flutterEngine: FlutterEngine, context: Context): MsePlugin {
      val channel = MethodChannel(
        flutterEngine.dartExecutor.binaryMessenger,
        CHANNEL_NAME,
      )
      val plugin = MsePlugin(channel, context.applicationContext)
      channel.setMethodCallHandler(plugin)
      return plugin
    }
  }
}
