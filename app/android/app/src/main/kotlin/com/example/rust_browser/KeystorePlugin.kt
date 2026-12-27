package com.example.rust_browser

import android.os.Build
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Native Android implementation of the `rust_browser/keystore` MethodChannel
 * protocol version 1.
 *
 * Keys are non-exportable AES-256 keys generated in the Android Keystore
 * (`AndroidKeyStore`) with `PURPOSE_ENCRYPT | PURPOSE_DECRYPT`,
 * `BLOCK_MODE_GCM`, `ENCRYPTION_PADDING_NONE` and randomized IVs. Each
 * encryption returns a fresh 12-byte GCM nonce and the 16-byte authentication
 * tag separated from the ciphertext.
 *
 * Honest caveat: Android Keystore keys are hardware-backed only when the device
 * provides a TEE/StrongBox implementation for AES-GCM; this plugin never
 * claims `hardwareBacked: true` because it cannot guarantee that across
 * devices. Plaintext and key material are never logged.
 *
 * Register from MainActivity.configureFlutterEngine:
 *
 *   KeystorePlugin.register(flutterEngine)
 */
class KeystorePlugin private constructor(
  private val channel: MethodChannel,
) : MethodChannel.MethodCallHandler {
  private val mainHandler = Handler(Looper.getMainLooper())
  private val executor = Executors.newSingleThreadExecutor { runnable ->
    Thread(runnable, "rust-browser-keystore").apply { isDaemon = true }
  }

  @Volatile
  private var disposed = false

  private class KeystoreOpException(
    val code: String,
    override val message: String,
  ) : Exception(message)

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    if (call.method !in METHODS) {
      result.notImplemented()
      return
    }
    val args = toStringKeyMap(call.arguments)
    val protocol = (args["protocolVersion"] as? Number)?.toInt()
    if (protocol != null && protocol != PROTOCOL_VERSION) {
      result.error("UNSUPPORTED_PROTOCOL", "Unsupported protocolVersion $protocol", null)
      return
    }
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
        } catch (e: KeystoreOpException) {
          mainHandler.post {
            if (!disposed) {
              try {
                result.error(e.code, e.message, null)
              } catch (_: Throwable) {
              }
            }
          }
        } catch (t: Throwable) {
          mainHandler.post {
            if (!disposed) {
              try {
                result.error(
                  "KEYSTORE_ERROR",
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
        result.error("DISPOSED", "Keystore plugin is disposed", null)
      } catch (_: Throwable) {
      }
    }
  }

  private fun handleMethod(method: String, args: Map<String, Any?>): Any? {
    return when (method) {
      "isAvailable" -> availabilityMap()
      "getInfo" -> getInfo(args)
      "generateKey" -> generateKey(requireAlias(args))
      "encrypt" -> encrypt(args)
      "decrypt" -> decrypt(args)
      "deleteKey" -> deleteKey(requireAlias(args))
      else -> throw KeystoreOpException("UNKNOWN_METHOD", "Unknown method $method")
    }
  }

  private fun apiSupported(): Boolean = Build.VERSION.SDK_INT >= Build.VERSION_CODES.M

  private fun loadKeyStore(): KeyStore {
    if (!apiSupported()) {
      throw KeystoreOpException(
        "KEYSTORE_UNAVAILABLE",
        "Android Keystore AES/GCM requires API 23+ (device API ${Build.VERSION.SDK_INT})",
      )
    }
    return try {
      KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
    } catch (t: Throwable) {
      throw KeystoreOpException(
        "KEYSTORE_UNAVAILABLE",
        "Android Keystore is unavailable: ${t.javaClass.simpleName}",
      )
    }
  }

  private fun availabilityMap(): Map<String, Any?> {
    if (!apiSupported()) {
      return mapOf(
        "protocolVersion" to PROTOCOL_VERSION,
        "available" to false,
        "platform" to "android",
        "backend" to "android_keystore",
        "code" to "UNSUPPORTED",
        "reason" to "Android Keystore AES/GCM requires API 23+ (device API ${Build.VERSION.SDK_INT})",
        "algorithm" to ALGORITHM,
        "hardwareBacked" to false,
      )
    }
    return try {
      KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
      mapOf(
        "protocolVersion" to PROTOCOL_VERSION,
        "available" to true,
        "platform" to "android",
        "backend" to "android_keystore",
        "algorithm" to ALGORITHM,
        "hardwareBacked" to false,
        "keyProtection" to "AndroidKeyStore (TEE/StrongBox backing depends on device)",
        "reason" to "Android Keystore AES-256/GCM; keys are non-exportable, hardware backing depends on device",
      )
    } catch (t: Throwable) {
      mapOf(
        "protocolVersion" to PROTOCOL_VERSION,
        "available" to false,
        "platform" to "android",
        "backend" to "android_keystore",
        "code" to "KEYSTORE_UNAVAILABLE",
        "reason" to "Android Keystore is unavailable: ${t.javaClass.simpleName}",
        "algorithm" to ALGORITHM,
        "hardwareBacked" to false,
      )
    }
  }

  private fun getInfo(args: Map<String, Any?>): Map<String, Any?> {
    val out = availabilityMap().toMutableMap()
    val aliasRaw = args["alias"] as? String
    if (!aliasRaw.isNullOrBlank()) {
      val alias = validAlias(aliasRaw)
      val available = out["available"] == true
      if (available) {
        val store = loadKeyStore()
        val exists = store.containsAlias(alias)
        out["alias"] = alias
        out["aliasExists"] = exists
        if (exists) {
          out["keyAlgorithm"] = store.getKey(alias, null)?.algorithm ?: ""
        }
      } else {
        out["alias"] = alias
        out["aliasExists"] = false
      }
    }
    return out
  }

  private fun generateKey(alias: String): Map<String, Any?> {
    val store = loadKeyStore()
    if (store.containsAlias(alias)) {
      val existing = store.getKey(alias, null)
      if (existing is SecretKey) {
        return mapOf(
          "ok" to true,
          "alias" to alias,
          "created" to false,
          "algorithm" to ALGORITHM,
          "hardwareBacked" to false,
        )
      }
      throw KeystoreOpException(
        "KEY_EXISTS_INVALID",
        "Keystore alias exists but is not an AES SecretKey",
      )
    }
    try {
      val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
      val spec = KeyGenParameterSpec.Builder(
        alias,
        KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
      )
        .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
        .setKeySize(256)
        .setRandomizedEncryptionRequired(true)
        .build()
      generator.init(spec)
      generator.generateKey()
      return mapOf(
        "ok" to true,
        "alias" to alias,
        "created" to true,
        "algorithm" to ALGORITHM,
        "hardwareBacked" to false,
      )
    } catch (e: KeystoreOpException) {
      throw e
    } catch (t: Throwable) {
      throw KeystoreOpException(
        "KEY_GENERATE_FAILED",
        "Failed to generate Android Keystore key: ${t.javaClass.simpleName}",
      )
    }
  }

  private fun encrypt(args: Map<String, Any?>): Map<String, Any?> {
    val alias = requireAlias(args)
    val plaintext = bytesArg(args, "plaintext")
      ?: throw KeystoreOpException("INVALID_ARGS", "Missing plaintext bytes")
    if (plaintext.size > MAX_PAYLOAD_BYTES) {
      throw KeystoreOpException("PAYLOAD_TOO_LARGE", "Plaintext exceeds $MAX_PAYLOAD_BYTES bytes")
    }
    val key = requireSecretKey(alias)
    return try {
      val cipher = Cipher.getInstance(TRANSFORMATION)
      cipher.init(Cipher.ENCRYPT_MODE, key)
      val nonce = cipher.iv
      val combined = cipher.doFinal(plaintext)
      if (combined.size < TAG_LENGTH_BYTES) {
        throw KeystoreOpException("ENCRYPT_FAILED", "AES-GCM output shorter than tag")
      }
      val ciphertext = combined.copyOfRange(0, combined.size - TAG_LENGTH_BYTES)
      val mac = combined.copyOfRange(combined.size - TAG_LENGTH_BYTES, combined.size)
      mapOf(
        "ok" to true,
        "alias" to alias,
        "algorithm" to ALGORITHM,
        "ciphertextBase64" to Base64.encodeToString(ciphertext, Base64.NO_WRAP),
        "nonceBase64" to Base64.encodeToString(nonce, Base64.NO_WRAP),
        "macBase64" to Base64.encodeToString(mac, Base64.NO_WRAP),
        "ciphertextLength" to ciphertext.size,
        "nonceLength" to nonce.size,
      )
    } catch (e: KeystoreOpException) {
      throw e
    } catch (t: Throwable) {
      throw KeystoreOpException(
        "ENCRYPT_FAILED",
        "Android Keystore encryption failed: ${t.javaClass.simpleName}",
      )
    }
  }

  private fun decrypt(args: Map<String, Any?>): Map<String, Any?> {
    val alias = requireAlias(args)
    val ciphertext = bytesArg(args, "ciphertext")
      ?: throw KeystoreOpException("INVALID_ARGS", "Missing ciphertext bytes")
    val nonce = bytesArg(args, "nonce")
      ?: throw KeystoreOpException("INVALID_ARGS", "Missing nonce bytes")
    val mac = bytesArg(args, "mac")
      ?: throw KeystoreOpException("INVALID_ARGS", "Missing mac/tag bytes")
    if (ciphertext.size > MAX_PAYLOAD_BYTES) {
      throw KeystoreOpException("PAYLOAD_TOO_LARGE", "Ciphertext exceeds $MAX_PAYLOAD_BYTES bytes")
    }
    if (nonce.size < 12 || nonce.size > 16) {
      throw KeystoreOpException("INVALID_ARGS", "Invalid GCM nonce length ${nonce.size}")
    }
    if (mac.size != TAG_LENGTH_BYTES) {
      throw KeystoreOpException("INVALID_ARGS", "Invalid GCM tag length ${mac.size}")
    }
    val key = requireSecretKey(alias)
    val combined = ByteArray(ciphertext.size + mac.size)
    System.arraycopy(ciphertext, 0, combined, 0, ciphertext.size)
    System.arraycopy(mac, 0, combined, ciphertext.size, mac.size)
    return try {
      val cipher = Cipher.getInstance(TRANSFORMATION)
      cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(TAG_LENGTH_BYTES * 8, nonce))
      val plaintext = cipher.doFinal(combined)
      mapOf(
        "ok" to true,
        "alias" to alias,
        "algorithm" to ALGORITHM,
        "plaintextBase64" to Base64.encodeToString(plaintext, Base64.NO_WRAP),
        "plaintextLength" to plaintext.size,
      )
    } catch (_: AEADBadTagException) {
      throw KeystoreOpException(
        "AUTH_FAILED",
        "AES-GCM authentication failed (wrong key, tampered data or nonce)",
      )
    } catch (t: Throwable) {
      throw KeystoreOpException(
        "DECRYPT_FAILED",
        "Android Keystore decryption failed: ${t.javaClass.simpleName}",
      )
    }
  }

  private fun deleteKey(alias: String): Map<String, Any?> {
    val store = loadKeyStore()
    val existed = store.containsAlias(alias)
    if (existed) {
      try {
        store.deleteEntry(alias)
      } catch (t: Throwable) {
        throw KeystoreOpException(
          "DELETE_FAILED",
          "Failed to delete Android Keystore key: ${t.javaClass.simpleName}",
        )
      }
    }
    return mapOf(
      "ok" to true,
      "alias" to alias,
      "deleted" to existed,
    )
  }

  private fun requireSecretKey(alias: String): SecretKey {
    val store = loadKeyStore()
    if (!store.containsAlias(alias)) {
      throw KeystoreOpException("KEY_NOT_FOUND", "No Android Keystore key for alias")
    }
    val key = try {
      store.getKey(alias, null)
    } catch (t: Throwable) {
      throw KeystoreOpException(
        "KEYSTORE_ERROR",
        "Failed to load Android Keystore key: ${t.javaClass.simpleName}",
      )
    }
    return key as? SecretKey
      ?: throw KeystoreOpException("KEY_NOT_FOUND", "Keystore entry is not a SecretKey")
  }

  private fun requireAlias(args: Map<String, Any?>): String {
    val raw = args["alias"] as? String
      ?: throw KeystoreOpException("INVALID_ARGS", "Missing alias")
    return validAlias(raw)
  }

  private fun validAlias(raw: String): String {
    val alias = raw.trim()
    if (!ALIAS_PATTERN.matches(alias)) {
      throw KeystoreOpException("INVALID_ARGS", "Invalid keystore alias")
    }
    return alias
  }

  private fun bytesArg(args: Map<String, Any?>, base: String): ByteArray? {
    val bytesKey = base + "Bytes"
    val direct = args[bytesKey] ?: args[base]
    when (direct) {
      is ByteArray -> return direct
      is List<*> -> {
        val out = ByteArray(direct.size)
        for (i in direct.indices) {
          val v = (direct[i] as? Number)?.toInt() ?: return null
          if (v < 0 || v > 255) return null
          out[i] = v.toByte()
        }
        return out
      }
      is String -> {
        if (direct.isNotEmpty()) {
          return decodeBase64OrHex(direct)
        }
      }
    }
    val b64 = (args[base + "Base64"] ?: args["${base}Base64"]) as? String
    if (b64 != null) return decodeBase64OrHex(b64)
    return null
  }

  private fun decodeBase64OrHex(raw: String): ByteArray? {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return ByteArray(0)
    return try {
      Base64.decode(trimmed, Base64.NO_WRAP)
    } catch (_: IllegalArgumentException) {
      try {
        Base64.decode(trimmed, Base64.NO_WRAP or Base64.URL_SAFE)
      } catch (_: IllegalArgumentException) {
        null
      }
    }
  }

  fun dispose() {
    if (disposed) return
    disposed = true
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
    const val CHANNEL_NAME = "rust_browser/keystore"
    const val PROTOCOL_VERSION = 1
    const val ALGORITHM = "AES-256-GCM"
    private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
    private const val TRANSFORMATION = "AES/GCM/NoPadding"
    private const val TAG_LENGTH_BYTES = 16
    private const val MAX_PAYLOAD_BYTES = 16 * 1024 * 1024
    private val ALIAS_PATTERN = Regex("^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$")

    private val METHODS = setOf(
      "isAvailable",
      "getInfo",
      "generateKey",
      "encrypt",
      "decrypt",
      "deleteKey",
    )

    private fun toStringKeyMap(raw: Any?): Map<String, Any?> {
      val map = raw as? Map<*, *> ?: return emptyMap()
      val out = HashMap<String, Any?>()
      for ((key, value) in map) {
        if (key != null) out[key.toString()] = value
      }
      return out
    }

    @JvmStatic
    fun register(flutterEngine: FlutterEngine): KeystorePlugin {
      val channel = MethodChannel(
        flutterEngine.dartExecutor.binaryMessenger,
        CHANNEL_NAME,
      )
      val plugin = KeystorePlugin(channel)
      channel.setMethodCallHandler(plugin)
      return plugin
    }
  }
}
