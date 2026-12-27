// Audio output helpers: RIFF/WAVE file writing plus optional FFmpeg/ffplay
// process probing and playback with cancellation.
//
// Pure Dart (dart:io) with no external packages. Real-time playback is
// optional: ffplay is spawned as an external process when present. Device
// availability is reported honestly (tool presence is probed; whether a
// speaker actually emits sound depends on the OS audio server and is not
// independently verified).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'pcm.dart';

/// Signature for running a short-lived probe command.
typedef ProcessRunner = Future<ProcessResult> Function(
    String executable, List<String> arguments);

/// Signature for spawning a long-lived playback process.
typedef ProcessStarter = Future<Process> Function(
    String executable, List<String> arguments);

Future<ProcessResult> _defaultProcessRunner(
        String executable, List<String> arguments) =>
    Process.run(executable, arguments, runInShell: false);

Future<Process> _defaultProcessStarter(
        String executable, List<String> arguments) =>
    Process.start(executable, arguments, runInShell: false);

/// Writes [buffer] as a canonical RIFF/WAVE file to [path], creating parent
/// directories if needed, and returns the written [File].
Future<File> writeWavFile(
  String path,
  PcmBuffer buffer, {
  WavSampleFormat format = WavSampleFormat.pcm16,
}) async {
  final file = File(path);
  await file.parent.create(recursive: true);
  final bytes = encodeWav(buffer, format: format);
  await file.writeAsBytes(bytes, flush: true);
  return file;
}

/// Reads and decodes a WAV file from [path].
Future<PcmBuffer> readWavFile(String path) async {
  final bytes = await File(path).readAsBytes();
  return decodeWav(bytes);
}

/// Built-in WAV file writer/reader. It has no real-time audio device.
class WavFileAudioOutput {
  const WavFileAudioOutput();

  /// Always true: WAV encoding/decoding is implemented in pure Dart.
  bool get isAvailable => true;

  /// Always false: this backend only writes/reads files.
  bool get supportsRealTimePlayback => false;

  Future<File> write(
    File file,
    PcmBuffer buffer, {
    WavSampleFormat format = WavSampleFormat.pcm16,
  }) async {
    await file.parent.create(recursive: true);
    final bytes = encodeWav(buffer, format: format);
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  Future<PcmBuffer> read(File file) async {
    final bytes = await file.readAsBytes();
    return decodeWav(bytes);
  }

  /// Encodes to bytes without touching the filesystem.
  Uint8List encode(
    PcmBuffer buffer, {
    WavSampleFormat format = WavSampleFormat.pcm16,
  }) =>
      encodeWav(buffer, format: format);

  /// Decodes from bytes without touching the filesystem.
  PcmBuffer decode(Uint8List bytes) => decodeWav(bytes);
}

/// Result of probing one external tool.
class AudioToolProbe {
  const AudioToolProbe({
    required this.name,
    required this.available,
    this.version,
    this.error,
  });

  final String name;
  final bool available;
  final String? version;
  final String? error;

  Map<String, Object?> toJson() => <String, Object?>{
        'name': name,
        'available': available,
        if (version != null) 'version': version,
        if (error != null) 'error': error,
      };
}

/// Raised when an optional native audio backend (e.g. ALSA) cannot be loaded
/// or used in the current environment. Callers can catch this to fall back to
/// the FFmpeg/ffplay or WAV file backends.
class AudioBackendUnavailable implements Exception {
  const AudioBackendUnavailable({
    required this.backend,
    required this.reason,
    this.details = const <String, Object?>{},
  });

  final String backend;
  final String reason;
  final Map<String, Object?> details;

  Map<String, Object?> toJson() => <String, Object?>{
        'backend': backend,
        'reason': reason,
        if (details.isNotEmpty) 'details': details,
      };

  @override
  String toString() => 'AudioBackendUnavailable($backend): $reason';
}

/// Capability model for one audio backend/device probe.
///
/// `backend` is a stable id such as `alsa`, `pulse`, `pipewire` or `ffplay`.
/// [available] reports whether the backend responded; [devices] lists device
/// names reported by the backend (may be empty). [reason] explains the result
/// honestly, including when a server is reachable but no direct playback
/// protocol is implemented.
class AudioDeviceCapability {
  const AudioDeviceCapability({
    required this.backend,
    required this.available,
    required this.devices,
    required this.reason,
    this.directPlayback = false,
    this.details = const <String, Object?>{},
  });

  final String backend;
  final bool available;
  final List<String> devices;
  final String reason;

  /// Whether this implementation can stream PCM directly to the backend.
  final bool directPlayback;
  final Map<String, Object?> details;

  Map<String, Object?> toJson() => <String, Object?>{
        'backend': backend,
        'available': available,
        'devices': devices,
        'reason': reason,
        'directPlayback': directPlayback,
        if (details.isNotEmpty) 'details': details,
      };

  @override
  String toString() =>
      'AudioDeviceCapability($backend, available: $available, '
      'devices: ${devices.length}, directPlayback: $directPlayback, '
      'reason: $reason)';
}

/// Availability of all audio backends. `canPlay` reflects whether ffplay or
/// an injected native backend could be launched during
/// [FfmpegAudioOutput.probe]; it does not prove that a hardware output device
/// or audio server is configured.
class AudioBackendProbe {
  const AudioBackendProbe({
    required this.ffmpeg,
    required this.ffplay,
    required this.wavFile,
    this.native,
    this.pulse,
  });

  final AudioToolProbe ffmpeg;
  final AudioToolProbe ffplay;
  final AudioToolProbe wavFile;

  /// Optional native backend capability (normally ALSA) attached by
  /// `probeNativeAudioBackends()` in `alsa_output.dart`.
  final AudioDeviceCapability? native;

  /// Optional PulseAudio native capability attached when a Pulse backend is
  /// configured (`PulseAudioOutput.probe()`).
  final AudioDeviceCapability? pulse;

  bool _isDirect(AudioDeviceCapability? cap) =>
      (cap?.available ?? false) && (cap?.directPlayback ?? false);

  bool get canPlayNative => _isDirect(native) || _isDirect(pulse);
  bool get canPlay => ffplay.available || canPlayNative;
  bool get canTranscode => ffmpeg.available;
  bool get canWriteWav => wavFile.available;

  /// Returns a copy of this probe with [native] and optionally [pulse]
  /// attached.
  AudioBackendProbe withNative(
    AudioDeviceCapability? native, {
    AudioDeviceCapability? pulse,
  }) =>
      AudioBackendProbe(
        ffmpeg: ffmpeg,
        ffplay: ffplay,
        wavFile: wavFile,
        native: native,
        pulse: pulse ?? this.pulse,
      );

  /// Honest device-availability statement for the current environment.
  String get deviceAvailabilityNote {
    final pulseCap = pulse;
    if (pulseCap != null &&
        pulseCap.available &&
        pulseCap.directPlayback) {
      final nativeCap = native;
      final String suffix;
      if (nativeCap != null &&
          nativeCap.available &&
          nativeCap.directPlayback) {
        suffix = ' ${nativeCap.backend} is also available as a fallback.';
      } else if (ffplay.available) {
        suffix = ' ffplay is also available as a fallback.';
      } else {
        suffix = '';
      }
      return '${pulseCap.backend} completed a native handshake/playback path '
          '(${pulseCap.reason}); audible hardware output still depends on '
          'the OS mixer/speakers and is not independently verified.$suffix';
    }
    final nativeCap = native;
    if (nativeCap != null &&
        nativeCap.available &&
        nativeCap.directPlayback) {
      final suffix = ffplay.available
          ? ' ffplay is also available as a fallback.'
          : '';
      return '${nativeCap.backend} opened a playback device directly '
          '(${nativeCap.reason}); audible hardware output still depends on '
          'the OS mixer/speakers and is not independently verified.$suffix';
    }
    if (canPlay) {
      return 'ffplay found; hardware output depends on the OS audio device '
          '(ALSA/PulseAudio/PipeWire) and is not verified by the probe.';
    }
    final nativeReason =
        nativeCap == null ? '' : ' Native backend: ${nativeCap.reason}';
    return 'No real-time audio playback backend available (ffplay not found); '
        'use WAV file output instead.$nativeReason';
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'ffmpeg': ffmpeg.toJson(),
        'ffplay': ffplay.toJson(),
        'wavFile': wavFile.toJson(),
        if (native != null) 'native': native!.toJson(),
        if (pulse != null) 'pulse': pulse!.toJson(),
        'canPlay': canPlay,
        'canPlayNative': canPlayNative,
        'canWriteWav': canWriteWav,
        'deviceAvailabilityNote': deviceAvailabilityNote,
      };
}

enum PlaybackStatus {
  /// ffplay exited with code 0.
  completed,

  /// Playback was cancelled via [FfmpegAudioOutput.cancel].
  cancelled,

  /// Playback was attempted and failed (non-zero exit, missing file, ...).
  failed,

  /// The playback tool could not be started (e.g. ffplay missing).
  unavailable,
}

class PlaybackResult {
  const PlaybackResult({
    required this.status,
    this.exitCode,
    this.message,
    this.filePath,
  });

  final PlaybackStatus status;
  final int? exitCode;
  final String? message;
  final String? filePath;

  bool get isSuccess => status == PlaybackStatus.completed && exitCode == 0;
  bool get isCancelled => status == PlaybackStatus.cancelled;
  bool get isUnavailable => status == PlaybackStatus.unavailable;
  bool get isFailure => status == PlaybackStatus.failed;

  Map<String, Object?> toJson() => <String, Object?>{
        'status': status.name,
        if (exitCode != null) 'exitCode': exitCode,
        if (message != null) 'message': message,
        if (filePath != null) 'filePath': filePath,
      };

  @override
  String toString() =>
      'PlaybackResult(${status.name}, exitCode: $exitCode, message: $message)';
}

/// Optional FFmpeg/ffplay process backend.
///
/// * [probe] checks `ffmpeg -version` and `ffplay -version` without throwing.
/// * [writeWav]/[playFile]/[playBuffer] write PCM to WAV and (optionally)
///   spawn ffplay for playback.
/// * [cancel] terminates an active ffplay process.
///
/// All process launches go through injectable [processRunner]/[processStarter]
/// callbacks so tests can fake tool availability without touching the host.
class FfmpegAudioOutput {
  FfmpegAudioOutput({
    this.ffmpegExecutable = 'ffmpeg',
    this.ffplayExecutable = 'ffplay',
    ProcessRunner? processRunner,
    ProcessStarter? processStarter,
    this.probeTimeout = const Duration(seconds: 3),
  })  : _run = processRunner ?? _defaultProcessRunner,
        _start = processStarter ?? _defaultProcessStarter;

  final String ffmpegExecutable;
  final String ffplayExecutable;
  final Duration probeTimeout;
  final ProcessRunner _run;
  final ProcessStarter _start;

  Process? _currentProcess;
  String? _currentFile;
  bool _cancelRequested = false;
  bool _disposed = false;

  bool get isPlaying => _currentProcess != null;

  String? get currentFile => _currentFile;

  Future<AudioToolProbe> _probeTool(
      String name, String executable, List<String> arguments) async {
    try {
      final result = await _run(executable, arguments).timeout(probeTimeout);
      final output = '${result.stdout}\n${result.stderr}'.trim();
      if (result.exitCode == 0) {
        final firstLine = output
            .split(RegExp(r'\r?\n'))
            .map((l) => l.trim())
            .firstWhere((l) => l.isNotEmpty, orElse: () => '');
        return AudioToolProbe(
          name: name,
          available: true,
          version: firstLine.isEmpty ? null : firstLine,
        );
      }
      return AudioToolProbe(
        name: name,
        available: false,
        error: 'exited with code ${result.exitCode}'
            '${output.isEmpty ? '' : ': $output'}',
      );
    } on TimeoutException {
      return AudioToolProbe(
        name: name,
        available: false,
        error: 'probe timed out after ${probeTimeout.inMilliseconds} ms',
      );
    } on ProcessException catch (e) {
      return AudioToolProbe(
        name: name,
        available: false,
        error: 'could not start "$executable": ${e.message}',
      );
    } catch (e) {
      return AudioToolProbe(
        name: name,
        available: false,
        error: 'probe failed: $e',
      );
    }
  }

  /// Probes ffmpeg, ffplay and the built-in WAV writer. Never throws.
  Future<AudioBackendProbe> probe() async {
    final results = await Future.wait<AudioToolProbe>([
      _probeTool('ffmpeg', ffmpegExecutable, const ['-version']),
      _probeTool('ffplay', ffplayExecutable, const ['-version']),
    ]);
    return AudioBackendProbe(
      ffmpeg: results[0],
      ffplay: results[1],
      wavFile: const AudioToolProbe(
        name: 'wav',
        available: true,
        version: 'built-in RIFF/WAVE writer',
      ),
    );
  }

  Future<File> writeWav(
    File file,
    PcmBuffer buffer, {
    WavSampleFormat format = WavSampleFormat.pcm16,
  }) =>
      const WavFileAudioOutput().write(file, buffer, format: format);

  /// Plays [file] through ffplay and waits for it to exit.
  ///
  /// Returns a [PlaybackResult]; never throws for missing tools or playback
  /// errors. Call [cancel] from another task to stop playback early.
  Future<PlaybackResult> playFile(File file) async {
    if (_disposed) {
      return PlaybackResult(
        status: PlaybackStatus.failed,
        message: 'audio output has been disposed',
        filePath: file.path,
      );
    }
    if (_currentProcess != null) {
      return PlaybackResult(
        status: PlaybackStatus.failed,
        message: 'another playback is already in progress',
        filePath: file.path,
      );
    }
    if (!await file.exists()) {
      return PlaybackResult(
        status: PlaybackStatus.failed,
        message: 'WAV file not found: ${file.path}',
        filePath: file.path,
      );
    }
    _cancelRequested = false;
    Process process;
    try {
      process = await _start(ffplayExecutable, <String>[
        '-nodisp',
        '-autoexit',
        '-loglevel',
        'error',
        file.path,
      ]);
    } on ProcessException catch (e) {
      return PlaybackResult(
        status: PlaybackStatus.unavailable,
        message: 'ffplay unavailable ("$ffplayExecutable"): ${e.message}',
        filePath: file.path,
      );
    } catch (e) {
      return PlaybackResult(
        status: PlaybackStatus.unavailable,
        message: 'could not start ffplay ("$ffplayExecutable"): $e',
        filePath: file.path,
      );
    }
    _currentProcess = process;
    _currentFile = file.path;
    final stdoutFuture = process.stdout.drain<void>().catchError((_) {});
    final stderrFuture = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .join()
        .catchError((_) => '');
    try {
      final exitCode = await process.exitCode;
      await stdoutFuture;
      final errText = (await stderrFuture).trim();
      final cancelled = _cancelRequested;
      _currentProcess = null;
      _currentFile = null;
      _cancelRequested = false;
      if (cancelled) {
        return PlaybackResult(
          status: PlaybackStatus.cancelled,
          exitCode: exitCode,
          message: 'playback cancelled',
          filePath: file.path,
        );
      }
      if (exitCode == 0) {
        return PlaybackResult(
          status: PlaybackStatus.completed,
          exitCode: 0,
          message: 'ffplay exited normally; hardware audio output was not '
              'independently verified',
          filePath: file.path,
        );
      }
      return PlaybackResult(
        status: PlaybackStatus.failed,
        exitCode: exitCode,
        message: errText.isEmpty
            ? 'ffplay exited with code $exitCode'
            : 'ffplay exited with code $exitCode: $errText',
        filePath: file.path,
      );
    } catch (e) {
      _currentProcess = null;
      _currentFile = null;
      _cancelRequested = false;
      return PlaybackResult(
        status: PlaybackStatus.failed,
        message: 'playback failed: $e',
        filePath: file.path,
      );
    }
  }

  /// Writes [buffer] to a temporary WAV (unless [tempFile] is supplied) and
  /// plays it with [playFile]. The temporary file is removed afterwards.
  Future<PlaybackResult> playBuffer(
    PcmBuffer buffer, {
    WavSampleFormat format = WavSampleFormat.pcm16,
    File? tempFile,
  }) async {
    const wav = WavFileAudioOutput();
    if (tempFile != null) {
      await wav.write(tempFile, buffer, format: format);
      return playFile(tempFile);
    }
    Directory? dir;
    try {
      dir = await Directory.systemTemp.createTemp('rust_browser_webaudio_');
      final file = File('${dir.path}${Platform.pathSeparator}output.wav');
      await wav.write(file, buffer, format: format);
      final result = await playFile(file);
      return result;
    } catch (e) {
      return PlaybackResult(
        status: PlaybackStatus.failed,
        message: 'could not write temporary WAV: $e',
      );
    } finally {
      if (dir != null) {
        try {
          await dir.delete(recursive: true);
        } catch (_) {
          // Best-effort cleanup.
        }
      }
    }
  }

  /// Requests cancellation of the active playback process. Safe to call when
  /// nothing is playing.
  Future<void> cancel() async {
    final process = _currentProcess;
    if (process == null) return;
    _cancelRequested = true;
    try {
      process.kill(ProcessSignal.sigterm);
    } catch (_) {
      // Process may have exited between the null check and kill().
    }
    try {
      await process.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      try {
        process.kill(ProcessSignal.sigkill);
      } catch (_) {}
    }
  }

  /// Marks this backend disposed and cancels any active playback.
  Future<void> dispose() async {
    _disposed = true;
    await cancel();
  }
}
