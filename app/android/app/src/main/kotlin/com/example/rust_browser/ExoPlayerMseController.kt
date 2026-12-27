package com.example.rust_browser

import android.content.Context
import android.media.AudioAttributes
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaDrm
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaPlayer
import android.os.Handler
import android.os.Looper
import android.util.Base64
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

internal class MseException(
  val code: String,
  override val message: String,
  val details: Map<String, Any?>? = null,
) : Exception(message)

/**
 * Real Android MSE session controller backing the `rust_browser/mse` channel.
 *
 * Media3/ExoPlayer is not part of this runner's Gradle dependencies, so the
 * implementation uses the platform `MediaPlayer` for progressive playback of
 * the per-session temp container, `MediaExtractor` for track metadata probing
 * and `MediaCodecList` for codec capability probing. `MediaDrm` (ClearKey) is
 * used for key-set injection when the platform scheme is available; otherwise
 * an explicit FFmpeg external-key fallback signal is returned.
 *
 * Security:
 *  - SourceBuffer MIME/codec strings are validated against a strict allowlist.
 *  - Session ids are validated; temp files are generated only inside the app
 *    cache directory (`rust_browser_mse/`) and deleted on close/release.
 *  - Append/session byte caps, source buffer and session count caps apply.
 *  - No Dart-supplied filesystem path is ever accepted.
 */
internal class ExoPlayerMseController(
  context: Context,
  private val emitEvent: (Map<String, Any?>) -> Unit,
) {
  private data class SourceBufferEntry(
    val id: Int,
    val mime: String,
    val encrypted: Boolean,
    var bytesWritten: Long = 0L,
    var chunks: Int = 0,
    var removed: Boolean = false,
    var updating: Boolean = false,
  )

  private class SessionEntry(
    val sessionId: String,
    val mime: String,
    val tempFile: File,
  ) {
    val sourceBuffers = LinkedHashMap<Int, SourceBufferEntry>()
    val buffered = ArrayList<DoubleArray>()
    val drmSessions = ArrayList<Pair<MediaDrm, ByteArray>>()
    var readyState: String = "open"
    var durationMs: Double = 0.0
    var encrypted: Boolean = false
    var keyCount: Int = 0
    var width: Int = 0
    var height: Int = 0
    var bytesWritten: Long = 0L
    var chunks: Int = 0
    var ended: Boolean = false
    var closed: Boolean = false
    var errorMessage: String? = null
    var mediaPlayer: MediaPlayer? = null
    var prepared: Boolean = false
    var playing: Boolean = false
    var wantPlaying: Boolean = false
    var playbackState: String = "idle"
    var positionMs: Double = 0.0
  }

  private val appContext = context.applicationContext
  private val tempDir = File(appContext.cacheDir, "rust_browser_mse")
  private val mainHandler = Handler(Looper.getMainLooper())
  private val lock = Any()
  private val sessions = LinkedHashMap<String, SessionEntry>()
  private var sessionCounter: Long = 0L
  private var disposed = false

  fun probeCapabilities(): Map<String, Any?> {
    val codecTypes = LinkedHashSet<String>()
    var mediaCodecError: String? = null
    try {
      val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
      for (info in list.codecInfos) {
        if (info.isEncoder) continue
        try {
          for (type in info.supportedTypes) {
            codecTypes.add(type.lowercase())
          }
        } catch (_: Throwable) {
        }
      }
    } catch (t: Throwable) {
      mediaCodecError = t.javaClass.simpleName + ": " + (t.message ?: "")
    }
    val h264 = codecTypes.any { it == "video/avc" }
    val hevc = codecTypes.any {
      it == "video/hevc" || it == "video/h265" || it == "video/hev1"
    }
    val vp9 = codecTypes.any { it == "video/x-vnd.on2.vp9" }
    val vp8 = codecTypes.any { it == "video/x-vnd.on2.vp8" }
    val av1 = codecTypes.any { it == "video/av01" }
    val aac = codecTypes.any { it == "audio/mp4a-latm" }
    val opus = codecTypes.any { it == "audio/opus" }
    val vorbis = codecTypes.any { it == "audio/vorbis" }
    val flac = codecTypes.any { it == "audio/flac" }

    val mimeTypes = ArrayList<String>()
    if (h264) {
      mimeTypes.add("video/mp4; codecs=\"avc1.42E01E\"")
      if (aac) {
        mimeTypes.add("video/mp4; codecs=\"avc1.42E01E, mp4a.40.2\"")
      }
    }
    if (hevc) mimeTypes.add("video/mp4; codecs=\"hvc1.1.6.L93.B0\"")
    if (aac) mimeTypes.add("audio/mp4; codecs=\"mp4a.40.2\"")
    if (vp9) {
      mimeTypes.add("video/webm; codecs=\"vp9\"")
      if (opus) mimeTypes.add("video/webm; codecs=\"vp9, opus\"")
    }
    if (vp8) {
      mimeTypes.add("video/webm; codecs=\"vp8\"")
      if (vorbis) mimeTypes.add("video/webm; codecs=\"vp8, vorbis\"")
    }
    if (opus) mimeTypes.add("audio/webm; codecs=\"opus\"")
    if (vorbis) mimeTypes.add("audio/webm; codecs=\"vorbis\"")
    if (av1) mimeTypes.add("video/mp4; codecs=\"av01.0.04M.08\"")
    if (flac) mimeTypes.add("audio/mp4; codecs=\"flac\"")

    val widevine = isDrmSchemeSupported(WIDEVINE_UUID)
    val clearKey = isDrmSchemeSupported(CLEARKEY_UUID)
    val supportsMediaDrm = widevine || clearKey
    val media3Available = classAvailable("androidx.media3.exoplayer.ExoPlayer")
    val exoPlayerAvailable = classAvailable("com.google.android.exoplayer2.ExoPlayer")
    val notes = buildString {
      append("Android MediaPlayer progressive MSE playback (temp cache file ")
      append("appends); MediaExtractor/MediaCodecList metadata/codec probing")
      if (media3Available || exoPlayerAvailable) {
        append("; Media3/ExoPlayer classes detected but runner uses MediaPlayer")
      } else {
        append("; Media3/ExoPlayer dependency is not bundled in this build")
      }
      append("; MediaDrm schemes: ")
      append(
        listOfNotNull(
          if (widevine) "widevine" else null,
          if (clearKey) "clearkey" else null,
        ).joinToString(", ").ifEmpty { "none" },
      )
      append("; Flutter video surface attachment is not wired (audio/progressive state only)")
    }
    val capabilities = linkedMapOf<String, Any?>(
      "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
      "platform" to "android",
      "backend" to "android_mediaplayer",
      "available" to true,
      "platformDetected" to true,
      "supportsSourceBuffer" to true,
      "supportsPlayback" to true,
      "supportsSeek" to true,
      "supportsPositionEvents" to true,
      "supportsEncrypted" to supportsMediaDrm,
      "encryptedFallback" to true,
      "externalKeyFallback" to true,
      "fallbackAvailable" to true,
      "supportsMediaDrm" to supportsMediaDrm,
      "widevineAvailable" to widevine,
      "clearKeyAvailable" to clearKey,
      "supportsVideoSurface" to false,
      "media3Available" to media3Available,
      "exoPlayerAvailable" to exoPlayerAvailable,
      "supportedMimeTypes" to mimeTypes,
      "codecs" to linkedMapOf(
        "video.h264" to h264,
        "video.hevc" to hevc,
        "video.vp8" to vp8,
        "video.vp9" to vp9,
        "video.av1" to av1,
        "audio.aac" to aac,
        "audio.opus" to opus,
        "audio.vorbis" to vorbis,
        "audio.flac" to flac,
      ),
      "maxAppendBytes" to MAX_APPEND_BYTES,
      "maxSessionBytes" to MAX_SESSION_BYTES,
      "maxSourceBuffers" to MAX_SOURCE_BUFFERS,
      "notes" to notes,
    )
    if (mediaCodecError != null) {
      capabilities["mediaCodecError"] = mediaCodecError
    }
    return capabilities
  }

  fun createSession(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val requestedMime = args["mime"]?.toString()?.trim().orEmpty()
    val mime = validateMime(requestedMime.ifEmpty { "video/mp4" })
    val requestedId = args["sessionId"]?.toString()?.trim().orEmpty()
    val sessionId = if (requestedId.isEmpty()) {
      "mse-${++sessionCounter}"
    } else {
      validateSessionId(requestedId)
      requestedId
    }
    synchronized(lock) {
      if (sessions.size >= MAX_SESSIONS && !sessions.containsKey(sessionId)) {
        throw MseException(
          "SESSION_LIMIT",
          "At most $MAX_SESSIONS concurrent MSE sessions are supported",
        )
      }
      sessions.remove(sessionId)?.let { closeSessionEntry(it, emitStateEvent = false) }
      ensureTempDir()
      val ext = if (mime.lowercase().startsWith("video/webm") ||
        mime.lowercase().startsWith("audio/webm")
      ) "webm" else "mp4"
      val file = File(tempDir, "session-${UUID.randomUUID()}-$ext")
      if (!file.canonicalPath.startsWith(tempDir.canonicalPath)) {
        throw MseException("IO_ERROR", "Refusing temp path outside cache dir")
      }
      try {
        if (!file.createNewFile()) {
          throw MseException("IO_ERROR", "Failed to create session temp file")
        }
      } catch (e: MseException) {
        throw e
      } catch (t: Throwable) {
        throw MseException("IO_ERROR", "Failed to create session temp file: ${t.message}")
      }
      val entry = SessionEntry(sessionId, mime, file)
      sessions[sessionId] = entry
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "sourceopen",
          "sessionId" to sessionId,
          "readyState" to "open",
          "mime" to mime,
        ),
      )
      return linkedMapOf(
        "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
        "ok" to true,
        "sessionId" to sessionId,
        "mime" to mime,
        "state" to "open",
        "readyState" to "open",
        "backend" to "android_mediaplayer",
      )
    }
  }

  fun createSourceBuffer(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val sessionId = requireSessionId(args)
    val mime = validateMime(args["mime"]?.toString())
    val encrypted = args["encrypted"] == true ||
      args["encrypted"]?.toString()?.lowercase() == "true"
    val requestedSb = parseInt(args["sourceBufferId"] ?: args["sbId"], 0)
    synchronized(lock) {
      val session = sessions[sessionId] ?: throw MseException(
        "NO_SESSION",
        "No MSE session '$sessionId'",
      )
      if (session.closed) throw MseException("SESSION_CLOSED", "MSE session is closed")
      if (session.sourceBuffers.size >= MAX_SOURCE_BUFFERS) {
        throw MseException(
          "SOURCE_BUFFER_LIMIT",
          "At most $MAX_SOURCE_BUFFERS SourceBuffers per session are supported",
        )
      }
      val sbId = if (requestedSb > 0) {
        requestedSb
      } else {
        (session.sourceBuffers.keys.maxOrNull() ?: 0) + 1
      }
      if (sbId <= 0 || sbId > 1024) {
        throw MseException("INVALID_ARGS", "Invalid sourceBufferId")
      }
      if (session.sourceBuffers.containsKey(sbId)) {
        throw MseException("INVALID_ARGS", "SourceBuffer $sbId already exists")
      }
      val entry = SourceBufferEntry(sbId, mime, encrypted)
      session.sourceBuffers[sbId] = entry
      if (encrypted) session.encrypted = true
      return linkedMapOf(
        "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
        "ok" to true,
        "sessionId" to sessionId,
        "sourceBufferId" to sbId,
        "sbId" to sbId,
        "mime" to mime,
        "encrypted" to encrypted,
      )
    }
  }

  fun appendBuffer(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val sessionId = requireSessionId(args)
    val sbId = parseInt(args["sourceBufferId"] ?: args["sbId"], 0)
    if (sbId <= 0) {
      throw MseException("INVALID_ARGS", "Missing or invalid sourceBufferId")
    }
    val data = decodeBytes(args)
    if (data.isEmpty()) {
      throw MseException("INVALID_DATA", "appendBuffer payload is empty")
    }
    if (data.size > MAX_APPEND_BYTES) {
      throw MseException(
        "PAYLOAD_TOO_LARGE",
        "appendBuffer payload ${data.size} bytes exceeds cap $MAX_APPEND_BYTES",
      )
    }
    synchronized(lock) {
      val session = sessions[sessionId] ?: throw MseException(
        "NO_SESSION",
        "No MSE session '$sessionId'",
      )
      if (session.closed) throw MseException("SESSION_CLOSED", "MSE session is closed")
      val sb = session.sourceBuffers[sbId] ?: throw MseException(
        "NO_SOURCE_BUFFER",
        "No SourceBuffer $sbId in session '$sessionId'",
      )
      if (session.bytesWritten + data.size > MAX_SESSION_BYTES) {
        throw MseException(
          "SESSION_BYTES_EXCEEDED",
          "Session bytes exceed cap $MAX_SESSION_BYTES",
        )
      }
      val mimeOverride = args["mime"]?.toString()?.trim()
      if (!mimeOverride.isNullOrEmpty()) {
        val validOverride = validateMime(mimeOverride)
        if (validOverride != sb.mime) {
          // Accept same container/codec layout, reject mismatched container.
          val sbContainer = sb.mime.substringBefore(";").trim().lowercase()
          val overrideContainer = validOverride.substringBefore(";").trim().lowercase()
          if (sbContainer != overrideContainer) {
            throw MseException(
              "INVALID_MIME",
              "appendBuffer mime '$validOverride' does not match SourceBuffer '${sb.mime}'",
            )
          }
        }
      }
      sb.updating = true
      try {
        FileOutputStream(session.tempFile, true).use { out ->
          out.write(data)
          out.flush()
        }
      } catch (t: Throwable) {
        sb.updating = false
        throw MseException("IO_ERROR", "Failed to append MSE bytes: ${t.message}")
      }
      sb.updating = false
      sb.bytesWritten += data.size
      sb.chunks += 1
      session.bytesWritten += data.size
      session.chunks += 1
      if (session.readyState == "closed") session.readyState = "open"
      if (session.readyState == "ended") {
        session.readyState = "open"
        session.ended = false
      }
      session.errorMessage = null
      updateBufferedLocked(session)
      if (sb.chunks == 1 || sb.chunks % 10 == 0) {
        probeMetadata(session)
        updateBufferedLocked(session)
      }
      val state = stateMapLocked(session, includeProtocol = true)
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "updateend",
          "sessionId" to sessionId,
          "sourceBufferId" to sbId,
          "bytesWritten" to sb.bytesWritten,
          "totalBytesWritten" to session.bytesWritten,
          "sessionBytesWritten" to session.bytesWritten,
          "chunks" to session.chunks,
          "buffered" to bufferedList(session),
          "readyState" to session.readyState,
          "durationMs" to session.durationMs,
          "width" to session.width,
          "height" to session.height,
        ),
      )
      return linkedMapOf(
        "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
        "ok" to true,
        "sessionId" to sessionId,
        "sourceBufferId" to sbId,
        "bytesWritten" to sb.bytesWritten,
        "sessionBytesWritten" to session.bytesWritten,
        "chunks" to session.chunks,
        "buffered" to bufferedList(session),
        "readyState" to session.readyState,
        "durationMs" to session.durationMs,
        "width" to session.width,
        "height" to session.height,
        "state" to state,
      )
    }
  }

  fun addKey(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val sessionId = requireSessionId(args)
    val kidHex = normalizeHex(args["keyIdHex"] ?: args["kidHex"], "keyIdHex", 32)
    val keyHex = normalizeHex(args["keyHex"], "keyHex", 32)
    val ivRaw = args["ivHex"]?.toString()?.trim().orEmpty()
    if (ivRaw.isNotEmpty()) {
      normalizeHex(ivRaw, "ivHex", 32, 16)
    }
    synchronized(lock) {
      val session = sessions[sessionId] ?: throw MseException(
        "NO_SESSION",
        "No MSE session '$sessionId'",
      )
      if (session.closed) throw MseException("SESSION_CLOSED", "MSE session is closed")
      val kid = hexToBytes(kidHex)
      val key = hexToBytes(keyHex)
      var attemptError: String? = null
      if (isDrmSchemeSupported(CLEARKEY_UUID)) {
        var drm: MediaDrm? = null
        try {
          val newDrm = MediaDrm(CLEARKEY_UUID)
          drm = newDrm
          val drmSession = newDrm.openSession(0)
          val license = buildClearKeyLicense(kid, key)
          try {
            newDrm.getKeyRequest(
              drmSession,
              null,
              "video/mp4",
              MediaDrm.KEY_TYPE_STREAMING,
              null,
            )
          } catch (_: Throwable) {
            // Some ClearKey implementations accept provideKeyResponse directly.
          }
          newDrm.provideKeyResponse(drmSession, license.toByteArray(Charsets.UTF_8))
          session.drmSessions.add(newDrm to drmSession)
          session.encrypted = true
          session.keyCount += 1
          return linkedMapOf(
            "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
            "ok" to true,
            "sessionId" to sessionId,
            "injected" to true,
            "scheme" to "org.w3.clearkey",
            "mediaDrm" to true,
            "keyCount" to session.keyCount,
            "encrypted" to true,
            "playbackDecryption" to "external_mediaplayer_cenc",
            "notes" to "ClearKey key set loaded into MediaDrm; MediaPlayer CENC attachment remains external",
          )
        } catch (t: Throwable) {
          attemptError = t.javaClass.simpleName + ": " + (t.message ?: "")
          try {
            drm?.close()
          } catch (_: Throwable) {
          }
        }
      } else {
        attemptError = "ClearKey MediaDrm scheme is not supported on this device"
      }
      val details = linkedMapOf<String, Any?>(
        "fallback" to "ffmpeg_external_keys",
        "ffmpegExternalKeys" to true,
        "externalKeyFallback" to true,
        "fallbackAvailable" to true,
        "injected" to false,
        "mediaDrmAttempted" to true,
        "reason" to (attemptError ?: "MediaDrm raw key injection unavailable"),
      )
      throw MseException(
        "KEY_INJECTION_UNSUPPORTED",
        "Android MediaDrm could not load raw content key: ${attemptError ?: "unavailable"}; use FFmpeg external-key MSE fallback",
        details,
      )
    }
  }

  fun removeRange(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val sessionId = requireSessionId(args)
    val startSec = parseDouble(args["startSec"] ?: args["start"], Double.NaN)
    val endSec = parseDouble(args["endSec"] ?: args["end"], Double.NaN)
    if (!startSec.isFinite() || !endSec.isFinite() || startSec < 0.0 || endSec <= startSec) {
      throw MseException("INVALID_ARGS", "removeRange requires finite 0 <= startSec < endSec")
    }
    val sbId = parseInt(args["sourceBufferId"] ?: args["sbId"], 0)
    synchronized(lock) {
      val session = sessions[sessionId] ?: throw MseException(
        "NO_SESSION",
        "No MSE session '$sessionId'",
      )
      if (session.closed) throw MseException("SESSION_CLOSED", "MSE session is closed")
      val targets = if (sbId > 0) {
        val sb = session.sourceBuffers[sbId] ?: throw MseException(
          "NO_SOURCE_BUFFER",
          "No SourceBuffer $sbId in session '$sessionId'",
        )
        listOf(sb)
      } else {
        session.sourceBuffers.values.toList()
      }
      val newRanges = ArrayList<DoubleArray>()
      for (range in session.buffered) {
        if (range.size < 2) continue
        val rStart = range[0]
        val rEnd = range[1]
        if (endSec <= rStart || startSec >= rEnd) {
          newRanges.add(doubleArrayOf(rStart, rEnd))
        } else {
          if (startSec > rStart) newRanges.add(doubleArrayOf(rStart, startSec))
          if (endSec < rEnd) newRanges.add(doubleArrayOf(endSec, rEnd))
        }
      }
      session.buffered.clear()
      session.buffered.addAll(newRanges)
      for (sb in targets) {
        sb.removed = true
      }
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "stateChanged",
          "sessionId" to sessionId,
          "readyState" to session.readyState,
          "state" to stateMapLocked(session, includeProtocol = false),
        ),
      )
      return stateMapLocked(session, includeProtocol = true)
    }
  }

  fun setDuration(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val sessionId = requireSessionId(args)
    val seconds = parseDouble(
      args["duration"] ?: args["durationSeconds"] ?: args["durationMs"]?.let {
        parseDouble(it, Double.NaN) / 1000.0
      },
      Double.NaN,
    )
    if (!seconds.isFinite() || seconds < 0.0 || seconds > MAX_DURATION_SECONDS) {
      throw MseException(
        "INVALID_ARGS",
        "duration must be finite and in [0, $MAX_DURATION_SECONDS] seconds",
      )
    }
    synchronized(lock) {
      val session = sessions[sessionId] ?: throw MseException(
        "NO_SESSION",
        "No MSE session '$sessionId'",
      )
      if (session.closed) throw MseException("SESSION_CLOSED", "MSE session is closed")
      session.durationMs = seconds * 1000.0
      updateBufferedLocked(session)
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "stateChanged",
          "sessionId" to sessionId,
          "durationMs" to session.durationMs,
          "readyState" to session.readyState,
          "state" to stateMapLocked(session, includeProtocol = false),
        ),
      )
      return stateMapLocked(session, includeProtocol = true)
    }
  }

  fun endOfStream(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val sessionId = requireSessionId(args)
    val error = args["error"]?.toString()?.trim().orEmpty()
    synchronized(lock) {
      val session = sessions[sessionId] ?: throw MseException(
        "NO_SESSION",
        "No MSE session '$sessionId'",
      )
      if (session.closed) throw MseException("SESSION_CLOSED", "MSE session is closed")
      if (error.isNotEmpty()) {
        session.errorMessage = error
        session.readyState = "error"
        session.playbackState = "error"
        session.playing = false
        session.wantPlaying = false
        runOnMain { stopPlayerLocked(session) }
        emitEvent(
          linkedMapOf(
            "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
            "type" to "error",
            "sessionId" to sessionId,
            "code" to "END_OF_STREAM_ERROR",
            "message" to error,
            "readyState" to session.readyState,
          ),
        )
      } else {
        session.ended = true
        if (session.readyState != "closed") session.readyState = "ended"
        emitEvent(
          linkedMapOf(
            "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
            "type" to "stateChanged",
            "sessionId" to sessionId,
            "readyState" to session.readyState,
            "durationMs" to session.durationMs,
            "state" to stateMapLocked(session, includeProtocol = false),
          ),
        )
      }
      return stateMapLocked(session, includeProtocol = true)
    }
  }

  fun play(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val sessionId = requireSessionId(args)
    synchronized(lock) {
      val session = sessions[sessionId] ?: throw MseException(
        "NO_SESSION",
        "No MSE session '$sessionId'",
      )
      if (session.closed) throw MseException("SESSION_CLOSED", "MSE session is closed")
      runOnMain {
        if (session.tempFile.length() <= 0L) {
          session.wantPlaying = true
          session.playbackState = "buffering"
          session.playing = false
        } else {
          val player = session.mediaPlayer
          if (player != null && session.prepared) {
            try {
              if (!player.isPlaying) player.start()
              session.playing = true
              session.wantPlaying = true
              session.playbackState = "playing"
              session.ended = false
              if (session.readyState == "ended") session.readyState = "open"
            } catch (t: Throwable) {
              session.errorMessage = "MediaPlayer start failed: ${t.message}"
              session.playbackState = "error"
              session.playing = false
              emitEvent(
                linkedMapOf(
                  "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
                  "type" to "error",
                  "sessionId" to sessionId,
                  "code" to "PLAYBACK_FAILED",
                  "message" to (session.errorMessage ?: "play failed"),
                ),
              )
              throw MseException("PLAYBACK_FAILED", session.errorMessage ?: "play failed")
            }
          } else if (player != null) {
            session.wantPlaying = true
            session.playbackState = "preparing"
          } else {
            createPlayerOnMainLocked(session)
          }
        }
      }
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "stateChanged",
          "sessionId" to sessionId,
          "readyState" to session.readyState,
          "playing" to (session.playing || session.wantPlaying),
          "state" to stateMapLocked(session, includeProtocol = false),
        ),
      )
      return linkedMapOf(
        "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
        "ok" to true,
        "sessionId" to sessionId,
        "playing" to (session.playing || session.wantPlaying),
        "playbackState" to session.playbackState,
        "state" to session.playbackState,
        "positionMs" to session.positionMs,
        "durationMs" to session.durationMs,
        "readyState" to session.readyState,
      )
    }
  }

  fun pause(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val sessionId = requireSessionId(args)
    synchronized(lock) {
      val session = sessions[sessionId] ?: throw MseException(
        "NO_SESSION",
        "No MSE session '$sessionId'",
      )
      if (session.closed) throw MseException("SESSION_CLOSED", "MSE session is closed")
      runOnMain {
        session.wantPlaying = false
        val player = session.mediaPlayer
        if (player != null && session.prepared) {
          try {
            if (player.isPlaying) player.pause()
            session.positionMs = player.currentPosition.toDouble().coerceAtLeast(0.0)
          } catch (_: Throwable) {
          }
        }
        session.playing = false
        session.playbackState = if (session.playbackState == "error") "error" else "paused"
      }
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "stateChanged",
          "sessionId" to sessionId,
          "readyState" to session.readyState,
          "playing" to false,
          "positionMs" to session.positionMs,
          "state" to stateMapLocked(session, includeProtocol = false),
        ),
      )
      return linkedMapOf(
        "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
        "ok" to true,
        "sessionId" to sessionId,
        "playing" to false,
        "playbackState" to session.playbackState,
        "state" to session.playbackState,
        "positionMs" to session.positionMs,
        "durationMs" to session.durationMs,
        "readyState" to session.readyState,
      )
    }
  }

  fun seek(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val sessionId = requireSessionId(args)
    var ms = parseDouble(args["positionMs"] ?: args["seekMs"], Double.NaN)
    if (!ms.isFinite()) {
      val sec = parseDouble(args["positionSeconds"], Double.NaN)
      if (sec.isFinite()) ms = sec * 1000.0
    }
    if (!ms.isFinite() || ms < 0.0) {
      throw MseException("INVALID_ARGS", "seek requires a finite non-negative positionMs")
    }
    synchronized(lock) {
      val session = sessions[sessionId] ?: throw MseException(
        "NO_SESSION",
        "No MSE session '$sessionId'",
      )
      if (session.closed) throw MseException("SESSION_CLOSED", "MSE session is closed")
      var target = ms
      if (session.durationMs > 0.0 && target > session.durationMs) {
        target = session.durationMs
      }
      session.positionMs = target
      runOnMain {
        val player = session.mediaPlayer
        if (player != null && session.prepared) {
          try {
            player.seekTo(target.toInt())
          } catch (_: Throwable) {
          }
        }
      }
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "position",
          "sessionId" to sessionId,
          "positionMs" to session.positionMs,
          "durationMs" to session.durationMs,
          "readyState" to session.readyState,
        ),
      )
      return linkedMapOf(
        "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
        "ok" to true,
        "sessionId" to sessionId,
        "positionMs" to session.positionMs,
        "durationMs" to session.durationMs,
        "playing" to (session.playing || session.wantPlaying),
        "playbackState" to session.playbackState,
        "state" to session.playbackState,
      )
    }
  }

  fun getPosition(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val sessionId = requireSessionId(args)
    synchronized(lock) {
      val session = sessions[sessionId] ?: throw MseException(
        "NO_SESSION",
        "No MSE session '$sessionId'",
      )
      runOnMain {
        val player = session.mediaPlayer
        if (player != null && session.prepared) {
          try {
            session.positionMs = player.currentPosition.toDouble().coerceAtLeast(0.0)
            val mpDuration = player.duration
            if (mpDuration > 0) session.durationMs = mpDuration.toDouble()
          } catch (_: Throwable) {
          }
        }
      }
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "position",
          "sessionId" to sessionId,
          "positionMs" to session.positionMs,
          "durationMs" to session.durationMs,
          "readyState" to session.readyState,
          "state" to session.playbackState,
        ),
      )
      return linkedMapOf(
        "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
        "ok" to true,
        "sessionId" to sessionId,
        "positionMs" to session.positionMs,
        "durationMs" to session.durationMs,
        "playing" to session.playing,
        "state" to session.playbackState,
        "playbackState" to session.playbackState,
        "readyState" to session.readyState,
      )
    }
  }

  fun getState(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val sessionId = requireSessionId(args)
    synchronized(lock) {
      val session = sessions[sessionId] ?: throw MseException(
        "NO_SESSION",
        "No MSE session '$sessionId'",
      )
      if (session.width == 0 && session.height == 0 && session.tempFile.length() > 0L) {
        probeMetadata(session)
      }
      return stateMapLocked(session, includeProtocol = true)
    }
  }

  fun closeSession(args: Map<String, Any?>): Map<String, Any?> {
    ensureNotDisposed()
    val sessionId = requireSessionId(args)
    synchronized(lock) {
      val entry = sessions.remove(sessionId)
      if (entry != null) {
        closeSessionEntry(entry, emitStateEvent = true)
      }
      return linkedMapOf(
        "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
        "ok" to true,
        "sessionId" to sessionId,
        "closed" to (entry != null),
      )
    }
  }

  fun release(): Map<String, Any?> {
    if (disposed) {
      return linkedMapOf(
        "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
        "ok" to true,
        "released" to 0,
      )
    }
    disposed = true
    val released: Int
    synchronized(lock) {
      val entries = sessions.values.toList()
      sessions.clear()
      released = entries.size
      for (entry in entries) {
        closeSessionEntry(entry, emitStateEvent = false)
      }
      try {
        if (tempDir.exists() && tempDir.listFiles()?.isEmpty() == true) {
          tempDir.delete()
        }
      } catch (_: Throwable) {
      }
    }
    return linkedMapOf(
      "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
      "ok" to true,
      "released" to released,
    )
  }

  // ---- internal helpers ----------------------------------------------------

  private fun closeSessionEntry(entry: SessionEntry, emitStateEvent: Boolean) {
    entry.closed = true
    entry.readyState = "closed"
    entry.playing = false
    entry.wantPlaying = false
    entry.closed = true
    runOnMain { stopPlayerLocked(entry) }
    for ((drm, drmSession) in entry.drmSessions) {
      try {
        drm.closeSession(drmSession)
      } catch (_: Throwable) {
      }
      try {
        drm.close()
      } catch (_: Throwable) {
      }
    }
    entry.drmSessions.clear()
    try {
      if (entry.tempFile.exists()) entry.tempFile.delete()
    } catch (_: Throwable) {
    }
    try {
      if (tempDir.exists() && tempDir.listFiles()?.isEmpty() == true) {
        tempDir.delete()
      }
    } catch (_: Throwable) {
    }
    if (emitStateEvent) {
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "stateChanged",
          "sessionId" to entry.sessionId,
          "readyState" to "closed",
          "closed" to true,
          "state" to linkedMapOf("readyState" to "closed", "closed" to true),
        ),
      )
    }
  }

  private fun stopPlayerLocked(session: SessionEntry) {
    val player = session.mediaPlayer
    session.mediaPlayer = null
    session.prepared = false
    session.playing = false
    if (player != null) {
      try {
        player.setOnPreparedListener(null)
        player.setOnCompletionListener(null)
        player.setOnErrorListener(null)
        player.setOnSeekCompleteListener(null)
        player.stop()
      } catch (_: Throwable) {
      }
      try {
        player.reset()
      } catch (_: Throwable) {
      }
      try {
        player.release()
      } catch (_: Throwable) {
      }
    }
  }

  private fun createPlayerOnMainLocked(session: SessionEntry) {
    val player = MediaPlayer()
    session.mediaPlayer = player
    session.wantPlaying = true
    session.playbackState = "preparing"
    try {
      player.setAudioAttributes(
        AudioAttributes.Builder()
          .setUsage(AudioAttributes.USAGE_MEDIA)
          .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
          .build(),
      )
    } catch (_: Throwable) {
    }
    player.setOnPreparedListener { mp ->
      session.prepared = true
      if (mp.duration > 0) session.durationMs = mp.duration.toDouble()
      if (session.wantPlaying && !session.closed) {
        try {
          mp.start()
          session.playing = true
          session.playbackState = "playing"
          session.ended = false
          if (session.readyState == "ended") session.readyState = "open"
        } catch (t: Throwable) {
          session.errorMessage = "MediaPlayer start failed: ${t.message}"
          session.playing = false
          session.playbackState = "error"
          emitEvent(
            linkedMapOf(
              "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
              "type" to "error",
              "sessionId" to session.sessionId,
              "code" to "PLAYBACK_FAILED",
              "message" to (session.errorMessage ?: "play failed"),
            ),
          )
        }
      } else if (!session.closed) {
        session.playing = false
        session.playbackState = "paused"
      }
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "stateChanged",
          "sessionId" to session.sessionId,
          "readyState" to session.readyState,
          "playing" to session.playing,
          "durationMs" to session.durationMs,
          "state" to stateMapUnlocked(session, includeProtocol = false),
        ),
      )
    }
    player.setOnCompletionListener {
      session.playing = false
      session.playbackState = "ended"
      session.readyState = "ended"
      session.ended = true
      session.positionMs = if (session.durationMs > 0.0) session.durationMs else session.positionMs
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "ended",
          "sessionId" to session.sessionId,
          "positionMs" to session.positionMs,
          "durationMs" to session.durationMs,
          "readyState" to "ended",
        ),
      )
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "stateChanged",
          "sessionId" to session.sessionId,
          "readyState" to "ended",
          "playing" to false,
          "state" to stateMapUnlocked(session, includeProtocol = false),
        ),
      )
    }
    player.setOnErrorListener { _, what, extra ->
      session.playing = false
      session.wantPlaying = false
      session.playbackState = "error"
      session.readyState = "error"
      session.errorMessage = "MediaPlayer error what=$what extra=$extra"
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "error",
          "sessionId" to session.sessionId,
          "code" to "PLAYBACK_ERROR",
          "message" to (session.errorMessage ?: "MediaPlayer error"),
        ),
      )
      true
    }
    player.setOnSeekCompleteListener { mp ->
      try {
        session.positionMs = mp.currentPosition.toDouble().coerceAtLeast(0.0)
      } catch (_: Throwable) {
      }
      emitEvent(
        linkedMapOf(
          "protocolVersion" to MsePlugin.PROTOCOL_VERSION,
          "type" to "position",
          "sessionId" to session.sessionId,
          "positionMs" to session.positionMs,
          "durationMs" to session.durationMs,
        ),
      )
    }
    try {
      player.setDataSource(session.tempFile.absolutePath)
      player.prepareAsync()
    } catch (t: Throwable) {
      session.mediaPlayer = null
      session.playbackState = "error"
      session.errorMessage = "MediaPlayer prepare failed: ${t.message}"
      try {
        player.release()
      } catch (_: Throwable) {
      }
      throw MseException("PLAYBACK_FAILED", session.errorMessage ?: "prepare failed")
    }
  }

  private fun stateMapLocked(session: SessionEntry, includeProtocol: Boolean): Map<String, Any?> {
    synchronized(lock) {
      return stateMapUnlocked(session, includeProtocol)
    }
  }

  private fun stateMapUnlocked(session: SessionEntry, includeProtocol: Boolean): Map<String, Any?> {
    val map = linkedMapOf<String, Any?>()
    if (includeProtocol) map["protocolVersion"] = MsePlugin.PROTOCOL_VERSION
    map["ok"] = true
    map["sessionId"] = session.sessionId
    map["mime"] = session.mime
    map["readyState"] = session.readyState
    map["duration"] = session.durationMs / 1000.0
    map["durationMs"] = session.durationMs
    map["error"] = session.errorMessage
    map["encrypted"] = session.encrypted
    map["keyCount"] = session.keyCount
    map["decrypted"] = session.encrypted && session.keyCount > 0
    map["decoding"] = session.playbackState == "playing"
    map["width"] = session.width
    map["height"] = session.height
    map["bytesWritten"] = session.bytesWritten
    map["chunks"] = session.chunks
    map["buffered"] = bufferedList(session)
    map["sourceBuffers"] = session.sourceBuffers.values.map { sb ->
      linkedMapOf(
        "id" to sb.id,
        "mime" to sb.mime,
        "path" to "",
        "bytes" to sb.bytesWritten,
        "chunks" to sb.chunks,
        "removed" to sb.removed,
        "updating" to sb.updating,
        "encrypted" to sb.encrypted,
      )
    }
    map["ended"] = session.readyState == "ended" || session.ended
    map["closed"] = session.closed || session.readyState == "closed"
    map["state"] = session.playbackState
    map["playbackState"] = session.playbackState
    map["playing"] = session.playing
    map["positionMs"] = session.positionMs
    map["tempPath"] = ""
    return map
  }

  private fun bufferedList(session: SessionEntry): List<List<Double>> {
    return session.buffered.map { listOf(it[0], it[1]) }
  }

  private fun updateBufferedLocked(session: SessionEntry) {
    val dur = if (session.durationMs > 0.0) {
      session.durationMs / 1000.0
    } else {
      session.bytesWritten / 16000.0
    }
    if (dur <= 0.0) {
      session.buffered.clear()
      return
    }
    session.buffered.clear()
    session.buffered.add(doubleArrayOf(0.0, dur))
  }

  private fun probeMetadata(session: SessionEntry) {
    val file = session.tempFile
    if (!file.exists() || file.length() <= 0L) return
    val extractor = MediaExtractor()
    try {
      extractor.setDataSource(file.absolutePath)
      val count = extractor.trackCount
      for (i in 0 until count) {
        val format = try {
          extractor.getTrackFormat(i)
        } catch (_: Throwable) {
          continue
        }
        val mime = try {
          format.getString(MediaFormat.KEY_MIME)
        } catch (_: Throwable) {
          null
        } ?: continue
        if (mime.startsWith("video/")) {
          try {
            if (format.containsKey(MediaFormat.KEY_WIDTH)) {
              val w = format.getInteger(MediaFormat.KEY_WIDTH)
              if (w > 0) session.width = w
            }
            if (format.containsKey(MediaFormat.KEY_HEIGHT)) {
              val h = format.getInteger(MediaFormat.KEY_HEIGHT)
              if (h > 0) session.height = h
            }
          } catch (_: Throwable) {
          }
        }
        try {
          if (format.containsKey(MediaFormat.KEY_DURATION)) {
            val durationUs = format.getLong(MediaFormat.KEY_DURATION)
            val ms = durationUs / 1000.0
            if (ms > 0.0) {
              if (session.durationMs <= 0.0 || ms > session.durationMs) {
                session.durationMs = ms
              }
            }
          }
        } catch (_: Throwable) {
        }
      }
    } catch (_: Throwable) {
    } finally {
      try {
        extractor.release()
      } catch (_: Throwable) {
      }
    }
  }

  private fun validateSessionId(raw: String): String {
    if (!SESSION_ID_REGEX.matches(raw)) {
      throw MseException(
        "INVALID_ARGS",
        "Invalid sessionId (expected 1..64 chars of [A-Za-z0-9_-])",
      )
    }
    return raw
  }

  private fun requireSessionId(args: Map<String, Any?>): String {
    val raw = args["sessionId"]?.toString()?.trim().orEmpty()
    if (raw.isEmpty()) {
      throw MseException("INVALID_ARGS", "Missing sessionId")
    }
    return validateSessionId(raw)
  }

  private fun validateMime(raw: String?): String {
    val trimmed = raw?.trim().orEmpty()
    if (trimmed.isEmpty() || trimmed.length > 256) {
      throw MseException("INVALID_MIME", "Missing or oversized MIME type")
    }
    val parts = trimmed.split(";", limit = 2)
    val container = parts[0].trim().lowercase()
    if (container !in ALLOWED_CONTAINERS) {
      throw MseException(
        "INVALID_MIME",
        "Unsupported MSE container '$container' (allowed: video/mp4, audio/mp4, video/webm, audio/webm)",
      )
    }
    if (parts.size > 1) {
      val param = parts[1].trim()
      val match = CODECS_PARAM_REGEX.matchEntire(param)
        ?: throw MseException(
          "INVALID_MIME",
          "Malformed codecs parameter in MIME '$trimmed'",
        )
      val codecs = match.groupValues[1]
        .split(",")
        .map { it.trim().lowercase() }
        .filter { it.isNotEmpty() }
      if (codecs.isEmpty() || codecs.size > 4) {
        throw MseException("INVALID_MIME", "Invalid codec list in MIME '$trimmed'")
      }
      for (codec in codecs) {
        if (codec.length > 64 || !CODEC_TOKEN_REGEX.matches(codec)) {
          throw MseException("INVALID_MIME", "Invalid codec '$codec'")
        }
        val allowed = ALLOWED_CODEC_PREFIXES.any { prefix ->
          codec == prefix || codec.startsWith("$prefix.")
        }
        if (!allowed) {
          throw MseException("INVALID_MIME", "Unsupported codec '$codec'")
        }
      }
    }
    return trimmed
  }

  private fun normalizeHex(raw: Any?, name: String, vararg lengths: Int): String {
    var value = raw?.toString()?.trim() ?: ""
    if (value.isEmpty()) {
      throw MseException("INVALID_ARGS", "Missing $name")
    }
    if (value.startsWith("0x") || value.startsWith("0X")) value = value.substring(2)
    value = value.replace(Regex("\\s+"), "")
    if (!HEX_REGEX.matches(value) || value.length % 2 != 0) {
      throw MseException("INVALID_ARGS", "$name must be hexadecimal")
    }
    val lower = value.lowercase()
    if (lengths.isNotEmpty() && lengths.none { it == lower.length }) {
      throw MseException(
        "INVALID_ARGS",
        "$name must be ${lengths.joinToString("/") { (it / 2).toString() }} bytes",
      )
    }
    return lower
  }

  private fun hexToBytes(hex: String): ByteArray {
    val out = ByteArray(hex.length / 2)
    for (i in out.indices) {
      out[i] = hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
    }
    return out
  }

  private fun decodeBytes(args: Map<String, Any?>): ByteArray {
    val raw = args["bytes"]
    if (raw is ByteArray) return raw
    if (raw is List<*>) {
      val out = ByteArray(raw.size)
      for (i in raw.indices) {
        val value = raw[i]
        out[i] = when (value) {
          is Number -> value.toInt().and(0xff).toByte()
          else -> value?.toString()?.toIntOrNull()?.and(0xff)?.toByte() ?: 0
        }
      }
      return out
    }
    val encoded = (args["base64"] ?: args["base64Data"] ?: args["data"]) as? String
    if (!encoded.isNullOrBlank()) {
      return try {
        Base64.decode(encoded, Base64.DEFAULT)
      } catch (t: Throwable) {
        throw MseException("INVALID_DATA", "Invalid base64 MSE payload")
      }
    }
    throw MseException("INVALID_ARGS", "appendBuffer requires bytes or base64")
  }

  private fun buildClearKeyLicense(kid: ByteArray, key: ByteArray): String {
    fun enc(bytes: ByteArray): String = Base64.encodeToString(
      bytes,
      Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING,
    )
    return "{\"keys\":[{\"kty\":\"oct\",\"kid\":\"${enc(kid)}\",\"k\":\"${enc(key)}\"}],\"type\":\"temporary\"}"
  }

  private fun isDrmSchemeSupported(uuid: UUID): Boolean {
    return try {
      MediaDrm.isCryptoSchemeSupported(uuid)
    } catch (_: Throwable) {
      false
    }
  }

  private fun classAvailable(name: String): Boolean {
    return try {
      Class.forName(name)
      true
    } catch (_: Throwable) {
      false
    }
  }

  private fun ensureTempDir() {
    try {
      if (!tempDir.exists() && !tempDir.mkdirs()) {
        throw MseException("IO_ERROR", "Failed to create MSE temp cache directory")
      }
    } catch (e: MseException) {
      throw e
    } catch (t: Throwable) {
      throw MseException("IO_ERROR", "Failed to create MSE temp cache directory: ${t.message}")
    }
  }

  private fun ensureNotDisposed() {
    if (disposed) {
      throw MseException("DISPOSED", "MSE plugin is disposed")
    }
  }

  private fun parseInt(value: Any?, fallback: Int): Int {
    return when (value) {
      is Number -> value.toInt()
      is String -> value.trim().toIntOrNull() ?: fallback
      else -> fallback
    }
  }

  private fun parseDouble(value: Any?, fallback: Double): Double {
    return when (value) {
      is Number -> value.toDouble()
      is String -> value.trim().toDoubleOrNull() ?: fallback
      else -> fallback
    }
  }

  private fun runOnMain(block: () -> Unit) {
    if (Looper.myLooper() == Looper.getMainLooper()) {
      block()
      return
    }
    val latch = CountDownLatch(1)
    var failure: Throwable? = null
    mainHandler.post {
      try {
        block()
      } catch (t: Throwable) {
        failure = t
      } finally {
        latch.countDown()
      }
    }
    if (!latch.await(5, TimeUnit.SECONDS)) {
      throw MseException("TIMEOUT", "Android main thread timed out during MSE operation")
    }
    failure?.let { throw it }
  }

  companion object {
    const val MAX_APPEND_BYTES = 8 * 1024 * 1024
    const val MAX_SESSION_BYTES = 64 * 1024 * 1024
    const val MAX_SOURCE_BUFFERS = 8
    const val MAX_SESSIONS = 8
    const val MAX_DURATION_SECONDS = 86400.0

    private val WIDEVINE_UUID = UUID.fromString("edef8ba9-79d6-4ace-a3c8-27dcd51d21ed")
    private val CLEARKEY_UUID = UUID.fromString("e2719d58-a985-b3c9-781a-b030af78d30e")
    private val SESSION_ID_REGEX = Regex("^[A-Za-z0-9_-]{1,64}$")
    private val HEX_REGEX = Regex("^[0-9a-fA-F]+$")
    private val CODEC_TOKEN_REGEX = Regex("^[a-z0-9.+-]{1,64}$")
    private val CODECS_PARAM_REGEX = Regex("^codecs\\s*=\\s*\"([^\"]+)\"$", RegexOption.IGNORE_CASE)
    private val ALLOWED_CONTAINERS = setOf(
      "video/mp4",
      "audio/mp4",
      "video/webm",
      "audio/webm",
    )
    private val ALLOWED_CODEC_PREFIXES = listOf(
      "avc1",
      "avc3",
      "hvc1",
      "hev1",
      "vp8",
      "vp9",
      "vp09",
      "av01",
      "mp4a",
      "opus",
      "vorbis",
      "flac",
      "ac-3",
      "ec-3",
      "aac",
    )
  }
}
