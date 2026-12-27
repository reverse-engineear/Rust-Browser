package com.example.rust_browser

import android.media.MediaDrm
import android.media.UnsupportedSchemeException
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import java.util.UUID

internal class CdmException(
  val code: String,
  override val message: String,
  val details: Map<String, Any?>? = null,
) : Exception(message)

/**
 * Real Android MediaDrm CDM session controller backing the
 * `rust_browser/cdm` MethodChannel.
 *
 * Security notes:
 *  - Key systems are restricted to an allowlist (Widevine, PlayReady,
 *    ClearKey) mapped to fixed UUIDs; arbitrary scheme strings are rejected.
 *  - MIME types and session ids are validated; no filesystem access occurs.
 *  - Every MediaDrm observation/call is wrapped and mapped to a stable error
 *    code so platform exceptions never leak raw Binder/DRM internals.
 *
 * Actual license server URLs, provisioning and CDM device certificates remain
 * external to this runner; the host/responder supplies license bytes through
 * [updateLicense] -> `MediaDrm.provideKeyResponse`.
 */
internal class MediaDrmCdmController(
  private val emitEvent: (Map<String, Any?>) -> Unit,
) {
  private data class SessionEntry(
    val sessionId: String,
    val keySystem: String,
    val uuid: UUID,
    val mime: String,
    val sessionType: String,
    val mediaDrm: MediaDrm,
    val sessionIdBytes: ByteArray,
    var keySetId: ByteArray? = null,
    var state: String = "created",
    var securityLevel: String? = null,
  )

  private val sessions = LinkedHashMap<String, SessionEntry>()
  private val lock = Any()

  fun probeCapabilities(): Map<String, Any?> {
    val systems = LinkedHashMap<String, Any?>()
    val keySystems = ArrayList<String>()
    var detected = false
    for ((keySystem, uuidString) in KEY_SYSTEMS) {
      val uuid = UUID.fromString(uuidString)
      var supported = false
      var securityLevel: String? = null
      var failure: String? = null
      try {
        supported = MediaDrm.isCryptoSchemeSupported(uuid)
        if (supported) {
          detected = true
          var drm: MediaDrm? = null
          try {
            drm = MediaDrm(uuid)
            securityLevel = try {
              drm.getPropertyString(PROPERTY_SECURITY_LEVEL)
                ?.trim()
                ?.takeIf { it.isNotEmpty() }
            } catch (_: Throwable) {
              null
            }
          } catch (t: Throwable) {
            // Scheme advertised by the platform but MediaDrm instance creation
            // failed (for example provisioning/security failure). Report it
            // honestly rather than claiming CDM availability.
            supported = false
            failure = t.javaClass.simpleName + ": " + (t.message ?: "")
          } finally {
            safeRelease(drm)
          }
        }
      } catch (t: Throwable) {
        supported = false
        failure = t.javaClass.simpleName + ": " + (t.message ?: "")
      }
      val entry = LinkedHashMap<String, Any?>()
      entry["available"] = supported
      if (securityLevel != null) entry["securityLevel"] = securityLevel
      if (failure != null) entry["reason"] = failure
      systems[keySystem] = entry
      if (supported) keySystems.add(keySystem)
    }
    val available = keySystems.isNotEmpty()
    val notes = if (available) {
      val levels = keySystems.mapNotNull { ks ->
        val entry = systems[ks] as? Map<*, *>
        val level = entry?.get("securityLevel")?.toString()
        if (level.isNullOrBlank()) ks else "$ks ($level)"
      }.joinToString(", ")
      "Android MediaDrm supports $levels; license server and device provisioning remain external"
    } else {
      "No Android MediaDrm scheme supported (Widevine/PlayReady/ClearKey); FFmpeg external keys fallback applies"
    }
    return linkedMapOf(
      "protocolVersion" to PROTOCOL_VERSION,
      "platform" to "android",
      "backend" to "android_mediadrm",
      "available" to available,
      "platformDetected" to (available || detected),
      "platformCdm" to available,
      "supportsPlatformCdm" to available,
      "keySystems" to keySystems,
      "systems" to systems,
      // Raw content keys are not injected into MediaDrm directly; the Dart
      // registry may fall back to the FFmpeg external-key adapter.
      "supportsExternalKeys" to false,
      "externalKeyFallback" to true,
      "supportsEncryptedMse" to available,
      "notes" to notes,
    )
  }

  fun createSession(args: Map<String, Any?>): Map<String, Any?> {
    val keySystemRaw = args["keySystem"]?.toString()?.trim() ?: ""
    val resolved = resolveKeySystem(keySystemRaw)
      ?: throw CdmException(
        "UNSUPPORTED_KEY_SYSTEM",
        "Unsupported key system '$keySystemRaw' (allowed: com.widevine.alpha, " +
          "com.microsoft.playready, org.w3.clearkey)",
      )
    val keySystem = resolved.first
    val uuid = resolved.second
    if (!isSchemeSupported(uuid)) {
      throw CdmException(
        "UNSUPPORTED_KEY_SYSTEM",
        "Key system '$keySystem' is not supported on this device",
      )
    }
    val mime = validateMime(args["mime"]?.toString())
    val sessionType = normalizeSessionType(args["sessionType"]?.toString())
    val requestedId = args["sessionId"]?.toString()?.trim()?.takeIf { it.isNotEmpty() }
    if (requestedId != null && !SESSION_ID_REGEX.matches(requestedId)) {
      throw CdmException("INVALID_ARGS", "Invalid sessionId")
    }
    val sessionId = requestedId ?: UUID.randomUUID().toString()
    synchronized(lock) {
      val existing = sessions.remove(sessionId)
      if (existing != null) {
        closeEntry(existing, emit = false)
      }
    }
    var drm: MediaDrm? = null
    try {
      drm = MediaDrm(uuid)
      val sessionBytes = drm.openSession()
      val securityLevel = try {
        drm.getPropertyString(PROPERTY_SECURITY_LEVEL)
          ?.trim()
          ?.takeIf { it.isNotEmpty() }
      } catch (_: Throwable) {
        null
      }
      val entry = SessionEntry(
        sessionId = sessionId,
        keySystem = keySystem,
        uuid = uuid,
        mime = mime,
        sessionType = sessionType,
        mediaDrm = drm,
        sessionIdBytes = sessionBytes,
        securityLevel = securityLevel,
      )
      attachKeyStatusListener(entry)
      synchronized(lock) {
        sessions[sessionId] = entry
      }
      emitEvent(
        linkedMapOf(
          "type" to "sessionCreated",
          "sessionId" to sessionId,
          "keySystem" to keySystem,
        ),
      )
      return linkedMapOf(
        "sessionId" to sessionId,
        "keySystem" to keySystem,
        "sessionType" to sessionType,
        "state" to "created",
        "mime" to mime,
        "securityLevel" to securityLevel,
      )
    } catch (t: Throwable) {
      safeRelease(drm)
      throw mapThrowable(t, "createSession")
    }
  }

  fun generateRequest(args: Map<String, Any?>): Map<String, Any?> {
    val entry = requireSession(args)
    val initData = parseBytesArg(args, "initData", "initDataHex", required = false)
      ?: ByteArray(0)
    val scope = parseBytesArg(args, "scope", "scopeHex", required = false)
    val mime = validateMime(
      args["mime"]?.toString()?.takeIf { it.isNotBlank() } ?: entry.mime,
    )
    val keyType = keyTypeFor(
      args["keyType"]?.toString(),
      entry.sessionType,
    )
    synchronized(lock) {
      try {
        val request = entry.mediaDrm.getKeyRequest(
          scope ?: ByteArray(0),
          initData,
          mime,
          keyType,
          null,
        )
        val requestBytes = request.data ?: ByteArray(0)
        val requestType = try {
          request.requestType
        } catch (_: Throwable) {
          0
        }
        val defaultUrl = try {
          request.defaultUrl ?: ""
        } catch (_: Throwable) {
          ""
        }
        entry.state = "request"
        return linkedMapOf(
          "sessionId" to entry.sessionId,
          "keySystem" to entry.keySystem,
          "requestHex" to bytesToHex(requestBytes),
          "requestBytes" to requestBytes,
          "requestType" to requestType,
          "defaultUrl" to defaultUrl,
          "mime" to mime,
          "state" to entry.state,
        )
      } catch (t: Throwable) {
        throw mapThrowable(t, "generateRequest")
      }
    }
  }

  fun updateLicense(args: Map<String, Any?>): Map<String, Any?> {
    val entry = requireSession(args)
    var response = parseBytesArg(args, "responseBytes", "responseHex", required = false)
    if (response == null) {
      response = parseBytesArg(args, "response", "licenseHex", required = false)
    }
    if (response == null || response.isEmpty()) {
      throw CdmException("INVALID_ARGS", "Missing license response bytes")
    }
    synchronized(lock) {
      try {
        val keySetId = entry.mediaDrm.provideKeyResponse(
          entry.sessionIdBytes,
          response,
        )
        if (keySetId != null && keySetId.isNotEmpty()) {
          entry.keySetId = keySetId
        }
        entry.state = "license-acquired"
        val status = queryKeyStatusLocked(entry)
        @Suppress("UNCHECKED_CAST")
        val keyStatuses = status["keyStatuses"] as? Map<String, String>
          ?: emptyMap()
        emitEvent(
          linkedMapOf(
            "type" to "keyStatus",
            "sessionId" to entry.sessionId,
            "keyStatuses" to keyStatuses,
          ),
        )
        return linkedMapOf(
          "ok" to true,
          "sessionId" to entry.sessionId,
          "keySystem" to entry.keySystem,
          "keySetIdHex" to (entry.keySetId?.let { bytesToHex(it) } ?: ""),
          "keyStatuses" to keyStatuses,
          "keys" to status["keys"],
          "state" to entry.state,
        )
      } catch (t: Throwable) {
        throw mapThrowable(t, "updateLicense")
      }
    }
  }

  fun getKeyStatus(args: Map<String, Any?>): Map<String, Any?> {
    val entry = requireSession(args)
    synchronized(lock) {
      try {
        return queryKeyStatusLocked(entry)
      } catch (t: Throwable) {
        throw mapThrowable(t, "getKeyStatus")
      }
    }
  }

  fun closeSession(args: Map<String, Any?>): Map<String, Any?> {
    val sessionId = args["sessionId"]?.toString()?.trim() ?: ""
    if (sessionId.isEmpty()) {
      throw CdmException("INVALID_ARGS", "Missing sessionId")
    }
    val entry = synchronized(lock) { sessions.remove(sessionId) }
    if (entry != null) {
      closeEntry(entry, emit = true)
    }
    return linkedMapOf(
      "ok" to true,
      "sessionId" to sessionId,
      "closed" to (entry != null),
    )
  }

  fun release(): Map<String, Any?> {
    val entries = synchronized(lock) {
      val snapshot = sessions.values.toList()
      sessions.clear()
      snapshot
    }
    for (entry in entries) {
      closeEntry(entry, emit = true)
    }
    return linkedMapOf(
      "ok" to true,
      "released" to entries.size,
    )
  }

  private fun queryKeyStatusLocked(entry: SessionEntry): Map<String, Any?> {
    val raw: Map<String, String> = try {
      entry.mediaDrm.queryKeyStatus(entry.sessionIdBytes) ?: emptyMap()
    } catch (t: Throwable) {
      throw mapThrowable(t, "getKeyStatus")
    }
    val statuses = LinkedHashMap<String, String>()
    var specialKeyId: String? = null
    var specialStatus: String? = null
    for ((rawKey, rawValue) in raw) {
      val key = rawKey.trim()
      val lowerKey = key.lowercase()
      if (lowerKey == "keyid" || lowerKey == "key_id" || lowerKey == "kid") {
        specialKeyId = normalizeKeyId(rawValue)
        continue
      }
      if (lowerKey == "keystatus" || lowerKey == "key_status" || lowerKey == "status") {
        specialStatus = normalizeKeyStatus(rawValue)
        continue
      }
      val normalizedKid = normalizeKeyId(key)
      if (normalizedKid.isNotEmpty()) {
        statuses[normalizedKid] = normalizeKeyStatus(rawValue)
      }
    }
    if (!specialKeyId.isNullOrEmpty()) {
      statuses[specialKeyId] = specialStatus ?: "unknown"
    } else if (statuses.isEmpty() && specialStatus != null) {
      statuses[""] = specialStatus
    }
    val keys = ArrayList<Map<String, Any?>>()
    for ((kid, status) in statuses) {
      if (kid.isEmpty()) continue
      keys.add(linkedMapOf("keyIdHex" to kid, "status" to status))
    }
    return linkedMapOf(
      "ok" to true,
      "sessionId" to entry.sessionId,
      "keySystem" to entry.keySystem,
      "keyStatuses" to statuses,
      "keys" to keys,
      "state" to entry.state,
    )
  }

  private fun attachKeyStatusListener(entry: SessionEntry) {
    if (Build.VERSION.SDK_INT < 23) return
    try {
      val handler = Handler(Looper.getMainLooper())
      entry.mediaDrm.setOnKeyStatusChangeListener({ _, _, keyStatuses, _ ->
        try {
          val statuses = LinkedHashMap<String, String>()
          val keys = ArrayList<Map<String, Any?>>()
          for (keyStatus in keyStatuses ?: emptyList()) {
            val kid = normalizeKeyId(bytesToHex(keyStatus.keyId ?: ByteArray(0)))
            val status = keyStatusToString(keyStatus.statusCode)
            if (kid.isNotEmpty()) {
              statuses[kid] = status
              keys.add(linkedMapOf("keyIdHex" to kid, "status" to status))
            }
          }
          if (kidMapNotEmpty(statuses)) {
            synchronized(lock) {
              entry.state = if (statuses.values.any { it == "usable" }) "usable" else entry.state
            }
            emitEvent(
              linkedMapOf(
                "type" to "keyStatus",
                "sessionId" to entry.sessionId,
                "keyStatuses" to statuses,
                "keys" to keys,
                "hasNewUsableKey" to statuses.values.any { it == "usable" },
              ),
            )
          }
        } catch (_: Throwable) {
          // Listener callbacks must never crash the DRM binder thread.
        }
      }, handler)
    } catch (_: Throwable) {
      // Listener support is best-effort; explicit getKeyStatus still works.
    }
  }

  private fun kidMapNotEmpty(map: Map<String, String>): Boolean {
    for (value in map.values) {
      if (value.isNotEmpty()) return true
    }
    return false
  }

  private fun requireSession(args: Map<String, Any?>): SessionEntry {
    val sessionId = args["sessionId"]?.toString()?.trim() ?: ""
    if (sessionId.isEmpty()) {
      throw CdmException("INVALID_ARGS", "Missing sessionId")
    }
    synchronized(lock) {
      return sessions[sessionId]
        ?: throw CdmException("NO_SESSION", "No CDM session '$sessionId'")
    }
  }

  private fun closeEntry(entry: SessionEntry, emit: Boolean) {
    try {
      entry.mediaDrm.closeSession(entry.sessionIdBytes)
    } catch (_: Throwable) {
    }
    safeRelease(entry.mediaDrm)
    entry.state = "closed"
    if (emit) {
      emitEvent(
        linkedMapOf(
          "type" to "sessionClosed",
          "sessionId" to entry.sessionId,
        ),
      )
    }
  }

  private fun safeRelease(drm: MediaDrm?) {
    if (drm == null) return
    try {
      if (Build.VERSION.SDK_INT >= 28) {
        drm.close()
      } else {
        drm.release()
      }
    } catch (_: Throwable) {
      try {
        drm.release()
      } catch (_: Throwable) {
      }
    }
  }

  private fun isSchemeSupported(uuid: UUID): Boolean {
    return try {
      MediaDrm.isCryptoSchemeSupported(uuid)
    } catch (t: Throwable) {
      throw mapThrowable(t, "isCryptoSchemeSupported")
    }
  }

  private fun validateMime(raw: String?): String {
    val mime = raw?.trim().orEmpty()
    if (mime.isEmpty()) return "video/mp4"
    if (mime.length > 128) {
      throw CdmException("INVALID_MIME", "MIME type is too long")
    }
    val base = mime.substringBefore(';').trim().lowercase()
    if (!MIME_REGEX.matches(base)) {
      throw CdmException("INVALID_MIME", "Invalid MIME type '$mime'")
    }
    return base
  }

  private fun normalizeSessionType(raw: String?): String {
    val value = raw?.trim()?.lowercase().orEmpty()
    if (value.isEmpty()) return "temporary"
    return when (value) {
      "temporary", "persistent-license", "persistent-usage-record" -> value
      else -> throw CdmException(
        "INVALID_ARGS",
        "Unsupported sessionType '$raw'",
      )
    }
  }

  private fun keyTypeFor(rawKeyType: String?, sessionType: String): Int {
    val value = rawKeyType?.trim()?.lowercase().orEmpty()
    return when {
      value == "offline" || sessionType == "persistent-license" ||
        sessionType == "persistent-usage-record" -> MediaDrm.KEY_TYPE_OFFLINE
      value == "release" -> MediaDrm.KEY_TYPE_RELEASE
      else -> MediaDrm.KEY_TYPE_STREAMING
    }
  }

  private fun parseBytesArg(
    args: Map<String, Any?>,
    bytesKey: String,
    hexKey: String,
    required: Boolean,
  ): ByteArray? {
    val hexRaw = args[hexKey]
    if (hexRaw is String && hexRaw.trim().isNotEmpty()) {
      val decoded = decodeHex(hexRaw)
        ?: throw CdmException("INVALID_DATA", "Invalid hex payload in $hexKey")
      checkPayloadSize(decoded, hexKey)
      return decoded
    }
    val raw = args[bytesKey]
    if (raw == null) {
      if (required) {
        throw CdmException("INVALID_ARGS", "Missing $bytesKey/$hexKey")
      }
      return null
    }
    val decoded = decodeBytes(raw)
      ?: throw CdmException("INVALID_DATA", "Invalid byte payload in $bytesKey")
    checkPayloadSize(decoded, bytesKey)
    return decoded
  }

  private fun checkPayloadSize(bytes: ByteArray, label: String) {
    if (bytes.size > MAX_PAYLOAD_BYTES) {
      throw CdmException(
        "INVALID_DATA",
        "Payload '$label' exceeds ${MAX_PAYLOAD_BYTES} bytes",
      )
    }
  }

  private fun decodeBytes(raw: Any): ByteArray? {
    return when (raw) {
      is ByteArray -> raw
      is List<*> -> {
        if (raw.size > MAX_PAYLOAD_BYTES) return null
        val out = ByteArray(raw.size)
        for (i in raw.indices) {
          val value = raw[i]
          val number = value as? Number ?: return null
          out[i] = (number.toInt() and 0xff).toByte()
        }
        out
      }
      is String -> {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return ByteArray(0)
        decodeHex(trimmed) ?: try {
          Base64.decode(trimmed, Base64.DEFAULT)
        } catch (_: Throwable) {
          null
        }
      }
      else -> null
    }
  }

  private fun decodeHex(raw: String): ByteArray? {
    var s = raw.trim()
    if (s.startsWith("0x") || s.startsWith("0X")) s = s.substring(2)
    s = s.replace(Regex("\\s+"), "")
    if (s.isEmpty()) return ByteArray(0)
    if (s.length % 2 != 0) s = "0$s"
    if (s.length > MAX_PAYLOAD_BYTES * 2) return null
    if (!HEX_REGEX.matches(s)) return null
    val out = ByteArray(s.length / 2)
    for (i in out.indices) {
      out[i] = s.substring(i * 2, i * 2 + 2).toInt(16).toByte()
    }
    return out
  }

  private fun normalizeKeyId(raw: String): String {
    val value = raw.trim()
    if (value.isEmpty()) return ""
    val clean = if (value.startsWith("0x") || value.startsWith("0X")) {
      value.substring(2)
    } else {
      value
    }
    if (HEX_REGEX.matches(clean)) {
      val lower = clean.lowercase()
      return if (lower.length % 2 == 1) "0$lower" else lower
    }
    try {
      val decoded = Base64.decode(value, Base64.DEFAULT)
      if (decoded.size == 16) return bytesToHex(decoded)
    } catch (_: Throwable) {
    }
    return value
  }

  private fun normalizeKeyStatus(raw: String): String {
    val value = raw.trim().lowercase()
    return when (value) {
      "0", "usable", "status_usable" -> "usable"
      "1", "expired", "status_expired" -> "expired"
      "2", "output-not-allowed", "output_not_allowed",
      "status_output_not_allowed" -> "output-not-allowed"
      "3", "pending", "status_pending", "status_status_pending" -> "status-pending"
      "4", "internal-error", "internal_error", "status_internal_error" ->
        "internal-error"
      "released", "status_released" -> "released"
      "output-downscaled", "output_downscaled" -> "output-downscaled"
      "output-restricted", "output_restricted" -> "output-restricted"
      else -> if (value.isEmpty()) "unknown" else value
    }
  }

  private fun keyStatusToString(code: Int): String {
    return when (code) {
      0 -> "usable"
      1 -> "expired"
      2 -> "output-not-allowed"
      3 -> "status-pending"
      4 -> "internal-error"
      else -> "unknown"
    }
  }

  private fun mapThrowable(t: Throwable, operation: String): CdmException {
    if (t is CdmException) return t
    val name = t.javaClass.simpleName
    val code = when {
      t is UnsupportedSchemeException -> "UNSUPPORTED_KEY_SYSTEM"
      name.contains("NotProvisioned", ignoreCase = true) -> "NOT_PROVISIONED"
      name.contains("Provision", ignoreCase = true) -> "PROVISIONING_FAILED"
      name.contains("DeniedByServer", ignoreCase = true) -> "DENIED_BY_SERVER"
      name.contains("ResourceBusy", ignoreCase = true) -> "RESOURCE_BUSY"
      name.contains("ResetFailed", ignoreCase = true) -> "RESET_FAILED"
      t is SecurityException -> "SECURITY_ERROR"
      t is IllegalArgumentException -> "INVALID_ARGS"
      t is IllegalStateException -> "INVALID_STATE"
      else -> "MEDIA_DRM_ERROR"
    }
    return CdmException(
      code,
      "$operation failed: ${t.message ?: name}",
      linkedMapOf(
        "operation" to operation,
        "exception" to name,
        "externalKeyFallback" to true,
      ),
    )
  }

  companion object {
    const val PROTOCOL_VERSION = 1

    const val WIDEVINE_UUID = "edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"
    const val PLAYREADY_UUID = "9a04f079-9840-4286-ab92-e65be0885f95"
    const val CLEARKEY_UUID = "e2719d58-a985-b3c9-781a-b030af78d30e"

    private const val MAX_PAYLOAD_BYTES = 8 * 1024 * 1024
    private const val PROPERTY_SECURITY_LEVEL = "securityLevel"
    private val HEX_REGEX = Regex("^[0-9a-fA-F]+$")
    private val MIME_REGEX = Regex("^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$")
    private val SESSION_ID_REGEX = Regex("^[A-Za-z0-9._:-]{1,128}$")

    private val KEY_SYSTEMS = linkedMapOf(
      "com.widevine.alpha" to WIDEVINE_UUID,
      "com.microsoft.playready" to PLAYREADY_UUID,
      "org.w3.clearkey" to CLEARKEY_UUID,
    )

    private fun resolveKeySystem(raw: String): Pair<String, UUID>? {
      val value = raw.trim().lowercase()
      if (value.isEmpty()) return null
      val uuidString = when (value) {
        "com.widevine.alpha", "widevine", WIDEVINE_UUID -> WIDEVINE_UUID
        "com.microsoft.playready", "com.microsoft.playready.recommendation",
        "playready", PLAYREADY_UUID -> PLAYREADY_UUID
        "org.w3.clearkey", "webkit-org.w3.clearkey", "clearkey",
        CLEARKEY_UUID -> CLEARKEY_UUID
        else -> return null
      }
      val canonical = KEY_SYSTEMS.entries.firstOrNull { it.value == uuidString }
        ?.key ?: return null
      return try {
        canonical to UUID.fromString(uuidString)
      } catch (_: Throwable) {
        null
      }
    }

    private fun bytesToHex(bytes: ByteArray): String {
      val hexChars = "0123456789abcdef"
      val out = StringBuilder(bytes.size * 2)
      for (b in bytes) {
        val v = b.toInt() and 0xff
        out.append(hexChars[v ushr 4])
        out.append(hexChars[v and 0x0f])
      }
      return out.toString()
    }
  }
}
