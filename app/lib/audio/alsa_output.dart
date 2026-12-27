// Native Linux ALSA playback backend.
//
// Uses dynamic `dart:ffi` bindings to `libasound.so.2` / `libasound.so` so no
// development headers, native libraries at compile time, or extra pub packages
// are required. The FFI layer is behind [AlsaBindings]/[AlsaBindingsLoader] so
// the full open/write/recover/drain/close state machine can be unit tested
// with fakes on any host; production playback goes through [loadAlsaBindings].
//
// Scope: direct PCM playback through the struct-free `snd_pcm_set_params`
// API (S16_LE / FLOAT_LE, interleaved). PulseAudio/PipeWire are only probed
// (`pactl info` / `pw-cli info`) and reported honestly; their native protocols
// are not implemented here.

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'audio_output.dart';
import 'pcm.dart';
import 'pulse_output.dart';

// ---------------------------------------------------------------------------
// Errors and enums
// ---------------------------------------------------------------------------

/// Error returned by an ALSA call (`snd_pcm_open`, `snd_pcm_writei`, ...).
class AlsaException implements Exception {
  const AlsaException(
    this.operation,
    this.code,
    this.message, {
    this.device,
    this.recoveryCode,
    this.recoveryMessage,
  });

  /// ALSA function name, e.g. `snd_pcm_writei`.
  final String operation;

  /// Negative ALSA error code (`-errno`).
  final int code;

  /// Human-readable description from `snd_strerror` (or a local fallback).
  final String message;
  final String? device;

  /// Result of `snd_pcm_recover` when recovery itself failed, if attempted.
  final int? recoveryCode;
  final String? recoveryMessage;

  Map<String, Object?> toJson() => <String, Object?>{
        'operation': operation,
        'code': code,
        'message': message,
        if (device != null) 'device': device,
        if (recoveryCode != null) 'recoveryCode': recoveryCode,
        if (recoveryMessage != null) 'recoveryMessage': recoveryMessage,
      };

  @override
  String toString() {
    final suffix = recoveryCode == null
        ? ''
        : '; snd_pcm_recover failed ($recoveryCode'
            '${recoveryMessage == null ? '' : ': $recoveryMessage'})';
    return 'AlsaException($operation failed: $message [code $code]'
        '${device == null ? '' : ', device "$device"'}$suffix)';
  }
}

/// PCM formats supported by [AlsaAudioOutput]. Numeric values match the ALSA
/// `snd_pcm_format_t` enum (`SND_PCM_FORMAT_S16_LE = 2`,
/// `SND_PCM_FORMAT_FLOAT_LE = 14`).
enum AlsaPcmFormat {
  s16Le(2, 2),
  float32Le(14, 4);

  const AlsaPcmFormat(this.alsaFormat, this.bytesPerSample);

  final int alsaFormat;
  final int bytesPerSample;
}

/// ALSA PCM access type passed to `snd_pcm_set_params`.
const int alsaAccessRwInterleaved = 3; // SND_PCM_ACCESS_RW_INTERLEAVED

/// ALSA stream/mode constants.
const int alsaStreamPlayback = 0; // SND_PCM_STREAM_PLAYBACK
const int alsaModeNonBlock = 1; // SND_PCM_NONBLOCK

/// Lifecycle state of an [AlsaAudioOutput] handle.
enum AlsaOutputState { closed, open, draining, cancelled, failed }

// ---------------------------------------------------------------------------
// Native allocator
// ---------------------------------------------------------------------------

/// Minimal native heap abstraction used for PCM staging and probe structs.
abstract class AlsaBufferAllocator {
  Pointer<Uint8> allocate(int bytes);
  void free(Pointer<Uint8> pointer);
}

typedef _MallocNative = Pointer<Uint8> Function(Size);
typedef _MallocDart = Pointer<Uint8> Function(int);
typedef _FreeNative = Void Function(Pointer<Uint8>);
typedef _FreeDart = void Function(Pointer<Uint8>);

/// Resolves libc `malloc`/`free` lazily through `dart:ffi` (no package:ffi).
class _LibcHeap {
  static _MallocDart? _malloc;
  static _FreeDart? _free;

  static void _resolve() {
    if (_malloc != null && _free != null) return;
    final errors = <String>[];
    final candidates = <DynamicLibrary>[];
    try {
      candidates.add(DynamicLibrary.process());
    } catch (e) {
      errors.add('process: $e');
    }
    for (final name in const ['libc.so.6', 'libc.so']) {
      try {
        candidates.add(DynamicLibrary.open(name));
      } catch (e) {
        errors.add('$name: $e');
      }
    }
    for (final lib in candidates) {
      try {
        final m = lib.lookupFunction<_MallocNative, _MallocDart>('malloc');
        final f = lib.lookupFunction<_FreeNative, _FreeDart>('free');
        _malloc = m;
        _free = f;
        return;
      } catch (_) {
        continue;
      }
    }
    throw AudioBackendUnavailable(
      backend: 'alsa',
      reason: 'libc malloc/free could not be resolved for native audio '
          'buffers (${errors.isEmpty ? 'symbols missing' : errors.join('; ')})',
    );
  }

  static Pointer<Uint8> malloc(int bytes) {
    _resolve();
    return _malloc!(bytes < 1 ? 1 : bytes);
  }

  static void free(Pointer<Uint8> pointer) {
    if (pointer == nullptr) return;
    _resolve();
    _free!(pointer);
  }
}

/// Default allocator backed by libc `malloc`/`free` looked up dynamically.
class LibcAlsaBufferAllocator implements AlsaBufferAllocator {
  const LibcAlsaBufferAllocator();

  @override
  Pointer<Uint8> allocate(int bytes) => _LibcHeap.malloc(bytes);

  @override
  void free(Pointer<Uint8> pointer) => _LibcHeap.free(pointer);
}

// ---------------------------------------------------------------------------
// Bindings interface and FFI implementation
// ---------------------------------------------------------------------------

typedef AlsaBindingsLoader = AlsaBindings Function();

/// Low-level ALSA operations used by [AlsaAudioOutput].
///
/// The real implementation is [_FfiAlsaBindings]; tests inject a fake through
/// [AlsaAudioOutput.bindingsLoader].
abstract class AlsaBindings {
  String get libraryName;

  /// Whether `snd_device_name_hint` family is available.
  bool get hasDeviceNameHints;

  int pcmOpen(Pointer<Pointer<Void>> handleOut, String device,
      {required bool nonBlock});

  int pcmSetParams(
    Pointer<Void> handle, {
    required int format,
    required int access,
    required int channels,
    required int rate,
    required int softResample,
    required int latencyUs,
  });

  int pcmWritei(Pointer<Void> handle, Pointer<Void> buffer, int frames);

  int pcmRecover(Pointer<Void> handle, int errorCode, {required bool silent});

  int pcmDrain(Pointer<Void> handle);

  int pcmDrop(Pointer<Void> handle);

  int pcmClose(Pointer<Void> handle);

  int pcmPrepare(Pointer<Void> handle);

  int pcmAvailUpdate(Pointer<Void> handle);

  String strerror(int code);

  /// Queries `snd_device_name_hint(-1, iface, ...)` and returns device names.
  /// Implementations should never throw for missing hints; return `[]` instead.
  List<String> deviceNameHints({String iface = 'pcm'});
}

typedef _SndPcmOpenNative = Int32 Function(Pointer<Pointer<Void>>,
    Pointer<Uint8>, Int32, Int32);
typedef _SndPcmOpenDart = int Function(
    Pointer<Pointer<Void>>, Pointer<Uint8>, int, int);
typedef _SndPcmSetParamsNative = Int32 Function(
    Pointer<Void>, Int32, Int32, Uint32, Uint32, Int32, Uint32);
typedef _SndPcmSetParamsDart = int Function(
    Pointer<Void>, int, int, int, int, int, int);
typedef _SndPcmWriteiNative = IntPtr Function(
    Pointer<Void>, Pointer<Void>, Size);
typedef _SndPcmWriteiDart = int Function(Pointer<Void>, Pointer<Void>, int);
typedef _SndPcmRecoverNative = Int32 Function(Pointer<Void>, Int32, Int32);
typedef _SndPcmRecoverDart = int Function(Pointer<Void>, int, int);
typedef _SndPcmDrainNative = Int32 Function(Pointer<Void>);
typedef _SndPcmDrainDart = int Function(Pointer<Void>);
typedef _SndPcmDropNative = Int32 Function(Pointer<Void>);
typedef _SndPcmDropDart = int Function(Pointer<Void>);
typedef _SndPcmCloseNative = Int32 Function(Pointer<Void>);
typedef _SndPcmCloseDart = int Function(Pointer<Void>);
typedef _SndPcmPrepareNative = Int32 Function(Pointer<Void>);
typedef _SndPcmPrepareDart = int Function(Pointer<Void>);
typedef _SndPcmAvailUpdateNative = IntPtr Function(Pointer<Void>);
typedef _SndPcmAvailUpdateDart = int Function(Pointer<Void>);
typedef _SndStrerrorNative = Pointer<Uint8> Function(Int32);
typedef _SndStrerrorDart = Pointer<Uint8> Function(int);
typedef _SndDeviceNameHintNative = Int32 Function(
    Int32, Pointer<Uint8>, Pointer<Pointer<Pointer<Void>>>);
typedef _SndDeviceNameHintDart = int Function(
    int, Pointer<Uint8>, Pointer<Pointer<Pointer<Void>>>);
typedef _SndDeviceNameGetHintNative = Pointer<Uint8> Function(
    Pointer<Void>, Pointer<Uint8>);
typedef _SndDeviceNameGetHintDart = Pointer<Uint8> Function(
    Pointer<Void>, Pointer<Uint8>);
typedef _SndDeviceNameFreeHintNative = Int32 Function(
    Pointer<Pointer<Void>>);
typedef _SndDeviceNameFreeHintDart = int Function(Pointer<Pointer<Void>>);

class _MissingAlsaSymbol implements Exception {
  _MissingAlsaSymbol(this.symbol, this.cause);
  final String symbol;
  final Object cause;

  @override
  String toString() => 'missing symbol $symbol ($cause)';
}

String _cStringToDart(Pointer<Uint8> pointer, {int maxBytes = 4096}) {
  if (pointer == nullptr) return '';
  final bytes = <int>[];
  for (var i = 0; i < maxBytes; i++) {
    final b = pointer[i];
    if (b == 0) break;
    bytes.add(b);
  }
  return utf8.decode(bytes, allowMalformed: true);
}

class _FfiAlsaBindings implements AlsaBindings {
  _FfiAlsaBindings(DynamicLibrary library, this.libraryName) {
    _open = _bindPcmOpen(library);
    _setParams = _bindPcmSetParams(library);
    _writei = _bindPcmWritei(library);
    _recover = _bindPcmRecover(library);
    _drain = _bindPcmDrain(library);
    _drop = _bindPcmDrop(library);
    _close = _bindPcmClose(library);
    _strerror = _bindStrerror(library);
    _prepare = _bindPcmPrepare(library);
    _availUpdate = _bindPcmAvailUpdate(library);
    try {
      _deviceNameHint = library.lookupFunction<_SndDeviceNameHintNative,
          _SndDeviceNameHintDart>('snd_device_name_hint');
      _deviceNameGetHint = library.lookupFunction<_SndDeviceNameGetHintNative,
          _SndDeviceNameGetHintDart>('snd_device_name_get_hint');
      _deviceNameFreeHint = library.lookupFunction<_SndDeviceNameFreeHintNative,
          _SndDeviceNameFreeHintDart>('snd_device_name_free_hint');
    } catch (_) {
      _deviceNameHint = null;
      _deviceNameGetHint = null;
      _deviceNameFreeHint = null;
    }
  }

  static _SndPcmOpenDart _bindPcmOpen(DynamicLibrary library) {
    try {
      return library.lookupFunction<_SndPcmOpenNative, _SndPcmOpenDart>(
          'snd_pcm_open');
    } catch (e) {
      throw _MissingAlsaSymbol('snd_pcm_open', e);
    }
  }

  static _SndPcmSetParamsDart _bindPcmSetParams(DynamicLibrary library) {
    try {
      return library.lookupFunction<_SndPcmSetParamsNative,
          _SndPcmSetParamsDart>('snd_pcm_set_params');
    } catch (e) {
      throw _MissingAlsaSymbol('snd_pcm_set_params', e);
    }
  }

  static _SndPcmWriteiDart _bindPcmWritei(DynamicLibrary library) {
    try {
      return library.lookupFunction<_SndPcmWriteiNative, _SndPcmWriteiDart>(
          'snd_pcm_writei');
    } catch (e) {
      throw _MissingAlsaSymbol('snd_pcm_writei', e);
    }
  }

  static _SndPcmRecoverDart _bindPcmRecover(DynamicLibrary library) {
    try {
      return library.lookupFunction<_SndPcmRecoverNative,
          _SndPcmRecoverDart>('snd_pcm_recover');
    } catch (e) {
      throw _MissingAlsaSymbol('snd_pcm_recover', e);
    }
  }

  static _SndPcmDrainDart _bindPcmDrain(DynamicLibrary library) {
    try {
      return library.lookupFunction<_SndPcmDrainNative, _SndPcmDrainDart>(
          'snd_pcm_drain');
    } catch (e) {
      throw _MissingAlsaSymbol('snd_pcm_drain', e);
    }
  }

  static _SndPcmDropDart _bindPcmDrop(DynamicLibrary library) {
    try {
      return library.lookupFunction<_SndPcmDropNative, _SndPcmDropDart>(
          'snd_pcm_drop');
    } catch (e) {
      throw _MissingAlsaSymbol('snd_pcm_drop', e);
    }
  }

  static _SndPcmCloseDart _bindPcmClose(DynamicLibrary library) {
    try {
      return library.lookupFunction<_SndPcmCloseNative, _SndPcmCloseDart>(
          'snd_pcm_close');
    } catch (e) {
      throw _MissingAlsaSymbol('snd_pcm_close', e);
    }
  }

  static _SndStrerrorDart _bindStrerror(DynamicLibrary library) {
    try {
      return library.lookupFunction<_SndStrerrorNative, _SndStrerrorDart>(
          'snd_strerror');
    } catch (e) {
      throw _MissingAlsaSymbol('snd_strerror', e);
    }
  }

  static _SndPcmPrepareDart _bindPcmPrepare(DynamicLibrary library) {
    try {
      return library.lookupFunction<_SndPcmPrepareNative, _SndPcmPrepareDart>(
          'snd_pcm_prepare');
    } catch (e) {
      throw _MissingAlsaSymbol('snd_pcm_prepare', e);
    }
  }

  static _SndPcmAvailUpdateDart _bindPcmAvailUpdate(DynamicLibrary library) {
    try {
      return library.lookupFunction<_SndPcmAvailUpdateNative,
          _SndPcmAvailUpdateDart>('snd_pcm_avail_update');
    } catch (e) {
      throw _MissingAlsaSymbol('snd_pcm_avail_update', e);
    }
  }

  @override
  final String libraryName;

  late final _SndPcmOpenDart _open;
  late final _SndPcmSetParamsDart _setParams;
  late final _SndPcmWriteiDart _writei;
  late final _SndPcmRecoverDart _recover;
  late final _SndPcmDrainDart _drain;
  late final _SndPcmDropDart _drop;
  late final _SndPcmCloseDart _close;
  late final _SndStrerrorDart _strerror;
  late final _SndPcmPrepareDart _prepare;
  late final _SndPcmAvailUpdateDart _availUpdate;
  _SndDeviceNameHintDart? _deviceNameHint;
  _SndDeviceNameGetHintDart? _deviceNameGetHint;
  _SndDeviceNameFreeHintDart? _deviceNameFreeHint;

  @override
  bool get hasDeviceNameHints =>
      _deviceNameHint != null &&
      _deviceNameGetHint != null &&
      _deviceNameFreeHint != null;

  Pointer<Uint8> _allocCString(String value) {
    final bytes = utf8.encode(value);
    final ptr = _LibcHeap.malloc(bytes.length + 1);
    if (ptr == nullptr) {
      throw StateError('native allocation failed (${bytes.length + 1} bytes)');
    }
    final view = ptr.asTypedList(bytes.length + 1);
    view.setRange(0, bytes.length, bytes);
    view[bytes.length] = 0;
    return ptr;
  }

  void _freeCString(Pointer<Uint8> pointer) {
    _LibcHeap.free(pointer.cast<Uint8>());
  }

  @override
  int pcmOpen(Pointer<Pointer<Void>> handleOut, String device,
      {required bool nonBlock}) {
    final name = _allocCString(device);
    try {
      return _open(handleOut, name, alsaStreamPlayback,
          nonBlock ? alsaModeNonBlock : 0);
    } finally {
      _freeCString(name);
    }
  }

  @override
  int pcmSetParams(
    Pointer<Void> handle, {
    required int format,
    required int access,
    required int channels,
    required int rate,
    required int softResample,
    required int latencyUs,
  }) =>
      _setParams(
          handle, format, access, channels, rate, softResample, latencyUs);

  @override
  int pcmWritei(Pointer<Void> handle, Pointer<Void> buffer, int frames) =>
      _writei(handle, buffer, frames);

  @override
  int pcmRecover(Pointer<Void> handle, int errorCode,
          {required bool silent}) =>
      _recover(handle, errorCode, silent ? 1 : 0);

  @override
  int pcmDrain(Pointer<Void> handle) => _drain(handle);

  @override
  int pcmDrop(Pointer<Void> handle) => _drop(handle);

  @override
  int pcmClose(Pointer<Void> handle) => _close(handle);

  @override
  int pcmPrepare(Pointer<Void> handle) => _prepare(handle);

  @override
  int pcmAvailUpdate(Pointer<Void> handle) => _availUpdate(handle);

  @override
  String strerror(int code) {
    try {
      final ptr = _strerror(code);
      if (ptr == nullptr) return 'unknown ALSA error $code';
      final text = _cStringToDart(ptr);
      return text.isEmpty ? 'unknown ALSA error $code' : text;
    } catch (_) {
      return 'unknown ALSA error $code';
    }
  }

  @override
  List<String> deviceNameHints({String iface = 'pcm'}) {
    if (!hasDeviceNameHints) return const <String>[];
    final slot = _LibcHeap.malloc(sizeOf<Pointer<Void>>());
    if (slot == nullptr) return const <String>[];
    final out = slot.cast<Pointer<Pointer<Void>>>();
    out.value = nullptr;
    final ifacePtr = _allocCString(iface);
    Pointer<Uint8>? nameKey;
    Pointer<Pointer<Void>> hintsArray = nullptr;
    try {
      final rc = _deviceNameHint!(-1, ifacePtr, out);
      if (rc < 0) return const <String>[];
      hintsArray = out.value;
      if (hintsArray == nullptr) return const <String>[];
      nameKey = _allocCString('NAME');
      final names = <String>[];
      final seen = <String>{};
      for (var i = 0; i < 256; i++) {
        final hint = hintsArray[i];
        if (hint == nullptr) break;
        final namePtr = _deviceNameGetHint!(hint, nameKey);
        if (namePtr == nullptr) continue;
        try {
          final name = _cStringToDart(namePtr).trim();
          if (name.isNotEmpty && seen.add(name)) names.add(name);
        } finally {
          _LibcHeap.free(namePtr.cast<Uint8>());
        }
      }
      return names;
    } catch (_) {
      return const <String>[];
    } finally {
      if (nameKey != null) _freeCString(nameKey);
      _freeCString(ifacePtr);
      if (hintsArray != nullptr) {
        try {
          _deviceNameFreeHint!(hintsArray);
        } catch (_) {}
      }
      _LibcHeap.free(slot);
    }
  }
}

/// Loads `libasound` dynamically and binds the ALSA symbols used by
/// [AlsaAudioOutput]. Tries `libasound.so.2` then `libasound.so` by default.
///
/// Throws [AudioBackendUnavailable] if no candidate library can be opened or
/// a required symbol is missing. Never requires headers or link-time libs.
AlsaBindings loadAlsaBindings({
  List<String> sonames = const <String>['libasound.so.2', 'libasound.so'],
}) {
  final errors = <String>[];
  for (final name in sonames) {
    DynamicLibrary library;
    try {
      library = DynamicLibrary.open(name);
    } catch (e) {
      errors.add('$name: $e');
      continue;
    }
    try {
      return _FfiAlsaBindings(library, name);
    } on _MissingAlsaSymbol catch (e) {
      errors.add('$name: $e');
    } catch (e) {
      errors.add('$name: $e');
    }
  }
  throw AudioBackendUnavailable(
    backend: 'alsa',
    reason: 'libasound not available (tried ${sonames.join(', ')}): '
        '${errors.isEmpty ? 'unknown loader error' : errors.join('; ')}',
    details: <String, Object?>{'sonames': sonames},
  );
}

// ---------------------------------------------------------------------------
// AlsaAudioOutput
// ---------------------------------------------------------------------------

/// Native ALSA PCM playback output.
///
/// Typical usage:
/// ```dart
/// final alsa = AlsaAudioOutput();
/// final cap = await alsa.probe(); // never throws
/// if (cap.available) {
///   await alsa.open(AlsaPcmFormat.s16Le, 48000, 2);
///   await alsa.writeInt16(samples); // interleaved S16_LE
///   await alsa.drain();
///   await alsa.close();
/// }
/// ```
///
/// `write` chunks PCM into `chunkFrames`-frame writes (default ~20 ms) and
/// yields to the event loop between chunks so a busy UI isolate is not starved.
/// Each `snd_pcm_writei` call itself blocks for at most one chunk; for truly
/// non-blocking playback run the whole open/write/drain sequence in a worker
/// isolate (native handles are isolate-local).
class AlsaAudioOutput {
  AlsaAudioOutput({
    AlsaBindingsLoader? bindingsLoader,
    AlsaBufferAllocator? allocator,
    List<String> sonames = const <String>['libasound.so.2', 'libasound.so'],
    this.maxConsecutiveRecoveries = 4,
  })  : _bindingsLoader =
            bindingsLoader ?? (() => loadAlsaBindings(sonames: sonames)),
        _allocator = allocator ?? const LibcAlsaBufferAllocator();

  final AlsaBindingsLoader _bindingsLoader;
  final AlsaBufferAllocator _allocator;

  /// Maximum consecutive `snd_pcm_recover` retries for the same chunk before
  /// failing with [AlsaException].
  final int maxConsecutiveRecoveries;

  AlsaBindings? _bindings;
  Pointer<Void>? _pcm;
  Pointer<Uint8>? _writeBuffer;
  AlsaOutputState _state = AlsaOutputState.closed;
  AlsaPcmFormat? _format;
  int? _sampleRate;
  int? _channels;
  int? _chunkFrames;
  String? _device;
  AlsaException? _lastError;

  AlsaOutputState get state => _state;
  bool get isOpen => _pcm != null && _state == AlsaOutputState.open;
  AlsaPcmFormat? get format => _format;
  int? get sampleRate => _sampleRate;
  int? get channels => _channels;
  int? get chunkFrames => _chunkFrames;
  String? get device => _device;
  AlsaException? get lastError => _lastError;
  String? get loadedLibrary => _bindings?.libraryName;

  AlsaBindings _requireBindings() {
    final existing = _bindings;
    if (existing != null) return existing;
    try {
      final loaded = _bindingsLoader();
      _bindings = loaded;
      return loaded;
    } on AudioBackendUnavailable {
      rethrow;
    } catch (e) {
      final unavailable = AudioBackendUnavailable(
        backend: 'alsa',
        reason: 'failed to load libasound: $e',
      );
      throw unavailable;
    }
  }

  /// Probes the ALSA library, device hints and (by default) whether the
  /// playback device can be opened. Never throws; reports honest failure
  /// reasons on machines without `/dev/snd`, audio permissions, or libasound.
  Future<AudioDeviceCapability> probe({
    String? device = 'default',
    bool nonBlock = true,
  }) async {
    final AlsaBindings bindings;
    try {
      bindings = _requireBindings();
    } on AudioBackendUnavailable catch (e) {
      return AudioDeviceCapability(
        backend: 'alsa',
        available: false,
        devices: const <String>[],
        reason: e.reason,
        directPlayback: false,
        details: <String, Object?>{
          'unavailable': e.toJson(),
        },
      );
    } catch (e) {
      return AudioDeviceCapability(
        backend: 'alsa',
        available: false,
        devices: const <String>[],
        reason: 'failed to load libasound: $e',
        directPlayback: false,
      );
    }

    var devices = <String>[];
    String? hintsError;
    try {
      devices = bindings.deviceNameHints();
    } catch (e) {
      hintsError = 'snd_device_name_hint failed: $e';
    }
    final seen = <String>{};
    final merged = <String>[];
    void addDevice(String name) {
      final trimmed = name.trim();
      // ALSA's built-in "null" sink discards PCM; do not present it as a
      // real playback device in capability reports.
      if (trimmed.isEmpty || trimmed == 'null') return;
      if (seen.add(trimmed)) merged.add(trimmed);
    }

    for (final d in devices) {
      addDevice(d);
    }

    final testDevice = (device ?? '').trim();
    String? openError;
    if (testDevice.isNotEmpty) {
      Pointer<Uint8>? slot;
      try {
        slot = _allocator.allocate(sizeOf<Pointer<Void>>());
        if (slot == nullptr) {
          openError = 'native allocation failed for probe handle';
        } else {
          final handleOut = slot.cast<Pointer<Void>>();
          handleOut.value = nullptr;
          final rc = bindings.pcmOpen(handleOut, testDevice,
              nonBlock: nonBlock);
          if (rc < 0) {
            openError = 'snd_pcm_open("$testDevice") failed: '
                '${bindings.strerror(rc)} (code $rc)';
          } else {
            final pcm = handleOut.value;
            if (pcm != nullptr) {
              try {
                bindings.pcmClose(pcm);
              } catch (_) {}
            }
            addDevice(testDevice);
          }
        }
      } catch (e) {
        openError = 'snd_pcm_open("$testDevice") threw: $e';
      } finally {
        if (slot != null) {
          try {
            _allocator.free(slot);
          } catch (_) {}
        }
      }
    }

    if (testDevice.isEmpty) {
      final available = merged.isNotEmpty;
      return AudioDeviceCapability(
        backend: 'alsa',
        available: available,
        devices: List<String>.unmodifiable(merged),
        reason: available
            ? 'libasound loaded (${bindings.libraryName}); device list '
                'reported ${merged.length} name(s) but playback was not '
                'test-opened because no probe device was given'
            : 'libasound loaded (${bindings.libraryName}) but no ALSA '
                'playback devices were reported',
        directPlayback: false,
        details: <String, Object?>{
          'library': bindings.libraryName,
          'hintsAvailable': bindings.hasDeviceNameHints,
          if (hintsError != null) 'hintsError': hintsError,
        },
      );
    }

    if (openError != null) {
      return AudioDeviceCapability(
        backend: 'alsa',
        available: false,
        devices: List<String>.unmodifiable(merged),
        reason: '$openError; libasound (${bindings.libraryName}) is loaded '
            'but no usable playback device could be opened (check /dev/snd, '
            'the "audio" group and the ALSA configuration)',
        directPlayback: false,
        details: <String, Object?>{
          'library': bindings.libraryName,
          'testedDevice': testDevice,
          'hintsAvailable': bindings.hasDeviceNameHints,
          if (hintsError != null) 'hintsError': hintsError,
        },
      );
    }

    return AudioDeviceCapability(
      backend: 'alsa',
      available: true,
      devices: List<String>.unmodifiable(merged),
      reason: 'snd_pcm_open("$testDevice") succeeded for playback probe '
          '(ALSA accepted the device; speaker output is not independently '
          'verified)',
      directPlayback: true,
      details: <String, Object?>{
        'library': bindings.libraryName,
        'testedDevice': testDevice,
        'hintsAvailable': bindings.hasDeviceNameHints,
        if (hintsError != null) 'hintsError': hintsError,
      },
    );
  }

  void _freeWriteBuffer() {
    final buf = _writeBuffer;
    if (buf != null) {
      try {
        _allocator.free(buf);
      } catch (_) {}
    }
    _writeBuffer = null;
  }

  /// Opens [device] for interleaved playback at [sampleRate]/[channels].
  ///
  /// Throws [AudioBackendUnavailable] if libasound is missing,
  /// [AlsaException] if ALSA rejects the open/params, and [StateError] if a
  /// handle is already open. Does not throw for an unopened handle.
  Future<void> open(
    AlsaPcmFormat format,
    int sampleRate,
    int channels, {
    String device = 'default',
    int latencyUs = 200000,
    bool softResample = true,
    int? chunkFrames,
  }) async {
    if (_pcm != null) {
      throw StateError(
          'ALSA output is already open on device "$_device"; close it first');
    }
    if (sampleRate <= 0) {
      throw ArgumentError.value(sampleRate, 'sampleRate', 'must be > 0');
    }
    if (channels <= 0 || channels > 64) {
      throw ArgumentError.value(channels, 'channels', 'must be in 1..64');
    }
    if (latencyUs <= 0) {
      throw ArgumentError.value(latencyUs, 'latencyUs', 'must be > 0');
    }
    final computedChunk = chunkFrames ?? math.max(64, sampleRate ~/ 50);
    if (computedChunk <= 0) {
      throw ArgumentError.value(chunkFrames, 'chunkFrames', 'must be > 0');
    }
    final deviceName = device.trim().isEmpty ? 'default' : device.trim();
    final bindings = _requireBindings();
    final slotSize = sizeOf<Pointer<Void>>();
    final slot = _allocator.allocate(slotSize);
    if (slot == nullptr) {
      throw StateError('native allocation failed for ALSA handle');
    }
    final handleOut = slot.cast<Pointer<Void>>();
    handleOut.value = nullptr;
    Pointer<Void>? pcm;
    try {
      final rc = bindings.pcmOpen(handleOut, deviceName, nonBlock: false);
      if (rc < 0) {
        final error = AlsaException(
            'snd_pcm_open', rc, bindings.strerror(rc),
            device: deviceName);
        _lastError = error;
        throw error;
      }
      pcm = handleOut.value;
      if (pcm == nullptr) {
        final error = AlsaException('snd_pcm_open', -1,
            'ALSA returned success but a null handle', device: deviceName);
        _lastError = error;
        throw error;
      }
      final rc2 = bindings.pcmSetParams(
        pcm,
        format: format.alsaFormat,
        access: alsaAccessRwInterleaved,
        channels: channels,
        rate: sampleRate,
        softResample: softResample ? 1 : 0,
        latencyUs: latencyUs,
      );
      if (rc2 < 0) {
        final error = AlsaException(
            'snd_pcm_set_params', rc2, bindings.strerror(rc2),
            device: deviceName);
        _lastError = error;
        throw error;
      }
      final bufferBytes = computedChunk * channels * format.bytesPerSample;
      final buffer = _allocator.allocate(bufferBytes);
      if (buffer == nullptr) {
        throw StateError('native allocation failed for ALSA write buffer '
            '($bufferBytes bytes)');
      }
      _writeBuffer = buffer;
      _pcm = pcm;
      _format = format;
      _sampleRate = sampleRate;
      _channels = channels;
      _chunkFrames = computedChunk;
      _device = deviceName;
      _state = AlsaOutputState.open;
      _lastError = null;
      pcm = null; // ownership transferred
    } finally {
      try {
        _allocator.free(slot);
      } catch (_) {}
      if (pcm != null) {
        // Clean up a handle that failed during parameter setup.
        try {
          bindings.pcmClose(pcm);
        } catch (_) {}
      }
    }
  }

  Pointer<Void> _requireOpenHandle(String operation) {
    final pcm = _pcm;
    if (pcm == null || _state != AlsaOutputState.open) {
      throw StateError(
          'ALSA output is not open for $operation (state: ${_state.name})');
    }
    return pcm;
  }

  void _copyChunk(Object samples, int byteOffset, int byteLength) {
    final buffer = _writeBuffer;
    if (buffer == null) {
      throw StateError('ALSA write buffer is not allocated');
    }
    final dst = buffer.asTypedList(byteLength);
    if (Endian.host == Endian.little) {
      if (samples is Int16List) {
        final src = samples.buffer
            .asUint8List(samples.offsetInBytes + byteOffset, byteLength);
        dst.setRange(0, byteLength, src);
      } else if (samples is Float32List) {
        final src = samples.buffer
            .asUint8List(samples.offsetInBytes + byteOffset, byteLength);
        dst.setRange(0, byteLength, src);
      } else {
        throw ArgumentError.value(samples, 'samples', 'unsupported PCM type');
      }
      return;
    }
    // Big-endian hosts: convert explicitly to little-endian bytes.
    final bd = ByteData.sublistView(dst);
    if (samples is Int16List) {
      final start = byteOffset ~/ 2;
      final count = byteLength ~/ 2;
      for (var i = 0; i < count; i++) {
        bd.setInt16(i * 2, samples[start + i], Endian.little);
      }
    } else if (samples is Float32List) {
      final start = byteOffset ~/ 4;
      final count = byteLength ~/ 4;
      for (var i = 0; i < count; i++) {
        bd.setFloat32(i * 4, samples[start + i], Endian.little);
      }
    }
  }

  /// Writes an interleaved PCM buffer (an [Int16List] for
  /// [AlsaPcmFormat.s16Le], or a [Float32List] for
  /// [AlsaPcmFormat.float32Le]) and returns the number of frames written.
  ///
  /// Data is split into `chunkFrames` writes; the event loop is yielded
  /// between chunks. Underruns/suspend errors are handed to
  /// `snd_pcm_recover` and the chunk is retried up to
  /// [maxConsecutiveRecoveries] times before failing with [AlsaException].
  Future<int> write(Object pcm) async {
    final handle = _requireOpenHandle('write');
    final bindings = _bindings!;
    final format = _format!;
    final channels = _channels!;
    final chunkFrames = _chunkFrames!;
    final bytesPerFrame = channels * format.bytesPerSample;

    int bytesPerSample;
    int elementCount;
    if (pcm is Int16List) {
      if (format != AlsaPcmFormat.s16Le) {
        throw ArgumentError(
            'Int16List requires AlsaPcmFormat.s16Le, but output was opened '
            'as ${format.name}');
      }
      bytesPerSample = 2;
      elementCount = pcm.length;
    } else if (pcm is Float32List) {
      if (format != AlsaPcmFormat.float32Le) {
        throw ArgumentError(
            'Float32List requires AlsaPcmFormat.float32Le, but output was '
            'opened as ${format.name}');
      }
      bytesPerSample = 4;
      elementCount = pcm.length;
    } else {
      throw ArgumentError.value(
          pcm, 'pcm', 'expected an interleaved Int16List or Float32List');
    }
    final totalBytes = elementCount * bytesPerSample;
    if (totalBytes % bytesPerFrame != 0) {
      throw ArgumentError(
          'PCM buffer has $totalBytes bytes, not a multiple of frame size '
          '$bytesPerFrame (channels: $channels, ${format.name})');
    }
    final totalFrames = totalBytes ~/ bytesPerFrame;
    if (totalFrames == 0) return 0;

    var frameOffset = 0;
    var recoveries = 0;
    var zeroWrites = 0;
    while (frameOffset < totalFrames) {
      // Re-check state in case cancel()/close() ran while we yielded.
      if (_pcm != handle || _state != AlsaOutputState.open) {
        throw StateError(
            'ALSA output was closed or cancelled during write '
            '(state: ${_state.name})');
      }
      final framesThis = math.min(chunkFrames, totalFrames - frameOffset);
      final byteLength = framesThis * bytesPerFrame;
      _copyChunk(pcm, frameOffset * bytesPerFrame, byteLength);
      final rc = bindings.pcmWritei(
          handle, _writeBuffer!.cast<Void>(), framesThis);
      if (rc < 0) {
        final message = bindings.strerror(rc);
        _lastError = AlsaException('snd_pcm_writei', rc, message,
            device: _device);
        final recovered =
            bindings.pcmRecover(handle, rc, silent: true);
        if (recovered < 0) {
          final recoveryMessage = bindings.strerror(recovered);
          final error = AlsaException(
            'snd_pcm_writei',
            rc,
            message,
            device: _device,
            recoveryCode: recovered,
            recoveryMessage: recoveryMessage,
          );
          _lastError = error;
          _state = AlsaOutputState.failed;
          throw error;
        }
        recoveries++;
        if (recoveries > maxConsecutiveRecoveries) {
          final error = AlsaException(
            'snd_pcm_writei',
            rc,
            '$message (gave up after $recoveries recovery attempts)',
            device: _device,
          );
          _lastError = error;
          _state = AlsaOutputState.failed;
          throw error;
        }
        await Future<void>.delayed(Duration.zero);
        continue;
      }
      recoveries = 0;
      if (rc == 0) {
        zeroWrites++;
        if (zeroWrites > 4) {
          final error = AlsaException(
              'snd_pcm_writei', 0, 'ALSA reported 0 frames written repeatedly',
              device: _device);
          _lastError = error;
          _state = AlsaOutputState.failed;
          throw error;
        }
        await Future<void>.delayed(Duration.zero);
        continue;
      }
      zeroWrites = 0;
      frameOffset += rc;
      if (frameOffset < totalFrames) {
        // Yield so UI work / cancellation can run between short writes.
        await Future<void>.delayed(Duration.zero);
      }
    }
    return frameOffset;
  }

  /// Writes interleaved signed 16-bit PCM.
  Future<int> writeInt16(Int16List interleaved) => write(interleaved);

  /// Writes interleaved IEEE float32 PCM.
  Future<int> writeFloat32(Float32List interleaved) => write(interleaved);

  /// Converts a planar [PcmBuffer] to the opened sample rate, channel count
  /// and sample format, then streams it through [write].
  Future<int> writeBuffer(PcmBuffer buffer) async {
    final handle = _pcm;
    if (handle == null || _state != AlsaOutputState.open) {
      throw StateError(
          'ALSA output is not open for writeBuffer (state: ${_state.name})');
    }
    var prepared = buffer;
    if (prepared.sampleRate != _sampleRate) {
      prepared = prepared.resample(_sampleRate!);
    }
    if (prepared.channelCount != _channels) {
      prepared = prepared.remix(_channels!);
    }
    if (_format == AlsaPcmFormat.s16Le) {
      return write(prepared.toInterleavedInt16());
    }
    return write(prepared.toInterleavedFloat32());
  }

  /// Retries an ALSA error (e.g. `-EPIPE` underrun) with `snd_pcm_recover`.
  /// Returns true when recovered; returns false and marks the handle failed
  /// otherwise. Public for diagnostics/control paths.
  bool recover(int errorCode, {bool silent = true}) {
    final pcm = _pcm;
    final bindings = _bindings;
    if (pcm == null || bindings == null ||
        _state == AlsaOutputState.closed ||
        _state == AlsaOutputState.cancelled) {
      return false;
    }
    final rc = bindings.pcmRecover(pcm, errorCode, silent: silent);
    if (rc < 0) {
      final error = AlsaException(
        'snd_pcm_recover',
        errorCode,
        bindings.strerror(errorCode),
        device: _device,
        recoveryCode: rc,
        recoveryMessage: bindings.strerror(rc),
      );
      _lastError = error;
      _state = AlsaOutputState.failed;
      return false;
    }
    _state = AlsaOutputState.open;
    return true;
  }

  /// Calls `snd_pcm_prepare` to reset the device to prepared state.
  Future<void> prepare() async {
    final pcm = _requireOpenHandle('prepare');
    final bindings = _bindings!;
    final rc = bindings.pcmPrepare(pcm);
    if (rc < 0) {
      final error = AlsaException(
          'snd_pcm_prepare', rc, bindings.strerror(rc),
          device: _device);
      _lastError = error;
      throw error;
    }
  }

  /// Returns frames currently available for writing (`snd_pcm_avail_update`),
  /// attempting one recovery if ALSA reports an error.
  int availableFrames() {
    final pcm = _requireOpenHandle('availableFrames');
    final bindings = _bindings!;
    var rc = bindings.pcmAvailUpdate(pcm);
    if (rc < 0) {
      final firstCode = rc;
      final firstMessage = bindings.strerror(rc);
      final recovered = bindings.pcmRecover(pcm, rc, silent: true);
      if (recovered < 0) {
        final error = AlsaException(
          'snd_pcm_avail_update',
          firstCode,
          firstMessage,
          device: _device,
          recoveryCode: recovered,
          recoveryMessage: bindings.strerror(recovered),
        );
        _lastError = error;
        _state = AlsaOutputState.failed;
        throw error;
      }
      rc = bindings.pcmAvailUpdate(pcm);
      if (rc < 0) {
        final error = AlsaException(
            'snd_pcm_avail_update', rc, bindings.strerror(rc),
            device: _device);
        _lastError = error;
        _state = AlsaOutputState.failed;
        throw error;
      }
    }
    return rc;
  }

  /// Flushes all buffered audio with `snd_pcm_drain`. The handle stays open
  /// and returns to [AlsaOutputState.open]. No-op if already closed/cancelled.
  Future<void> drain() async {
    final pcm = _pcm;
    if (pcm == null || _state == AlsaOutputState.cancelled) return;
    if (_state != AlsaOutputState.open) {
      throw StateError(
          'ALSA output is not open for drain (state: ${_state.name})');
    }
    final bindings = _bindings!;
    _state = AlsaOutputState.draining;
    try {
      var rc = bindings.pcmDrain(pcm);
      if (rc < 0) {
        final message = bindings.strerror(rc);
        _lastError = AlsaException('snd_pcm_drain', rc, message,
            device: _device);
        final recovered = bindings.pcmRecover(pcm, rc, silent: true);
        if (recovered < 0) {
          final error = AlsaException(
            'snd_pcm_drain',
            rc,
            message,
            device: _device,
            recoveryCode: recovered,
            recoveryMessage: bindings.strerror(recovered),
          );
          _lastError = error;
          _state = AlsaOutputState.failed;
          throw error;
        }
        rc = bindings.pcmDrain(pcm);
        if (rc < 0) {
          final error = AlsaException(
              'snd_pcm_drain', rc, bindings.strerror(rc),
              device: _device);
          _lastError = error;
          _state = AlsaOutputState.failed;
          throw error;
        }
      }
      if (_state == AlsaOutputState.draining) {
        _state = AlsaOutputState.open;
      }
    } catch (_) {
      if (_state == AlsaOutputState.draining) {
        _state = AlsaOutputState.failed;
      }
      rethrow;
    }
  }

  /// Immediately stops playback: `snd_pcm_drop` + `snd_pcm_close`. Pending
  /// audio is discarded. Swallows ALSA errors so it is safe in cleanup paths.
  Future<void> cancel() async {
    final pcm = _pcm;
    if (pcm == null) return;
    final bindings = _bindings;
    if (bindings != null) {
      try {
        bindings.pcmDrop(pcm);
      } catch (_) {}
      try {
        bindings.pcmClose(pcm);
      } catch (_) {}
    }
    _pcm = null;
    _freeWriteBuffer();
    _state = AlsaOutputState.cancelled;
  }

  /// Closes the handle idempotently. Optionally drains first when
  /// [drain] is true. Otherwise buffered audio is dropped before close.
  Future<void> close({bool drain = false}) async {
    final pcm = _pcm;
    if (pcm == null) {
      _state = AlsaOutputState.closed;
      return;
    }
    final bindings = _bindings!;
    AlsaException? failure;
    try {
      if (drain && _state == AlsaOutputState.open) {
        final drc = bindings.pcmDrain(pcm);
        if (drc < 0) {
          failure = AlsaException(
              'snd_pcm_drain', drc, bindings.strerror(drc),
              device: _device);
        }
      }
      try {
        final dropRc = bindings.pcmDrop(pcm);
        if (dropRc < 0 && failure == null) {
          _lastError = AlsaException(
              'snd_pcm_drop', dropRc, bindings.strerror(dropRc),
              device: _device);
        }
      } catch (e) {
        if (e is AlsaException) {
          _lastError = e;
          failure ??= e;
        }
      }
      final closeRc = bindings.pcmClose(pcm);
      if (closeRc < 0) {
        final error = AlsaException(
            'snd_pcm_close', closeRc, bindings.strerror(closeRc),
            device: _device);
        _lastError = error;
        failure ??= error;
      }
    } catch (e) {
      if (e is AlsaException) {
        _lastError = e;
        failure ??= e;
      }
    } finally {
      _pcm = null;
      _freeWriteBuffer();
      _state = AlsaOutputState.closed;
    }
    if (failure != null) throw failure;
  }

  /// Disposes the output handle (same as [close]).
  Future<void> dispose() => close();

  /// Convenience one-shot playback of a planar [PcmBuffer]: opens, converts
  /// the buffer to the device rate/channel count/format, writes, drains and
  /// closes. Never throws; maps failures to [PlaybackResult] statuses.
  Future<PlaybackResult> playBuffer(
    PcmBuffer buffer, {
    String device = 'default',
    AlsaPcmFormat format = AlsaPcmFormat.s16Le,
    int? sampleRate,
    int? channels,
    int latencyUs = 200000,
    bool softResample = true,
    int? chunkFrames,
  }) async {
    final rate = sampleRate ?? buffer.sampleRate;
    final ch = channels ?? buffer.channelCount;
    try {
      await open(
        format,
        rate,
        ch,
        device: device,
        latencyUs: latencyUs,
        softResample: softResample,
        chunkFrames: chunkFrames,
      );
      try {
        await writeBuffer(buffer);
        await drain();
      } finally {
        await close();
      }
      return PlaybackResult(
        status: PlaybackStatus.completed,
        exitCode: 0,
        message: 'ALSA wrote ${buffer.frameCount} frames to "$device" and '
            'drained; ALSA accepted the stream but audible speaker output is '
            'not independently verified',
      );
    } on AudioBackendUnavailable catch (e) {
      return PlaybackResult(
        status: PlaybackStatus.unavailable,
        message: e.toString(),
      );
    } on AlsaException catch (e) {
      return PlaybackResult(status: PlaybackStatus.failed, message: e.toString());
    } catch (e) {
      return PlaybackResult(
        status: PlaybackStatus.failed,
        message: 'ALSA playback failed: $e',
      );
    }
  }
}

// ---------------------------------------------------------------------------
// PulseAudio / PipeWire probes and combined factory
// ---------------------------------------------------------------------------

Future<ProcessResult> _defaultProcessRunner(
        String executable, List<String> arguments) =>
    Process.run(executable, arguments, runInShell: false);

Future<AudioDeviceCapability> _probeAudioServerTool({
  required String backend,
  required String executable,
  required List<String> arguments,
  required ProcessRunner runner,
  required Duration timeout,
  required String note,
}) async {
  try {
    final result = await runner(executable, arguments).timeout(timeout);
    final output = '${result.stdout}\n${result.stderr}'.trim();
    if (result.exitCode == 0) {
      final devices = <String>[];
      for (final line in output.split(RegExp(r'\r?\n'))) {
        final trimmed = line.trim();
        if (trimmed.startsWith('Default Sink:')) {
          final value = trimmed.substring('Default Sink:'.length).trim();
          if (value.isNotEmpty && !devices.contains(value)) {
            devices.add(value);
          }
        }
      }
      return AudioDeviceCapability(
        backend: backend,
        available: true,
        devices: List<String>.unmodifiable(devices),
        reason: '$executable ${arguments.join(' ')} succeeded; $note',
        directPlayback: false,
        details: <String, Object?>{
          'executable': executable,
          'exitCode': 0,
          if (output.isNotEmpty)
            'summary': output.split(RegExp(r'\r?\n')).first.trim(),
        },
      );
    }
    return AudioDeviceCapability(
      backend: backend,
      available: false,
      devices: const <String>[],
      reason: '$executable ${arguments.join(' ')} exited with code '
          '${result.exitCode}${output.isEmpty ? '' : ': $output'}',
      directPlayback: false,
      details: <String, Object?>{
        'executable': executable,
        'exitCode': result.exitCode,
      },
    );
  } on TimeoutException {
    return AudioDeviceCapability(
      backend: backend,
      available: false,
      devices: const <String>[],
      reason: '$executable probe timed out after ${timeout.inMilliseconds} ms',
      directPlayback: false,
      details: <String, Object?>{'executable': executable},
    );
  } on ProcessException catch (e) {
    return AudioDeviceCapability(
      backend: backend,
      available: false,
      devices: const <String>[],
      reason: 'could not start "$executable": ${e.message}',
      directPlayback: false,
      details: <String, Object?>{'executable': executable},
    );
  } catch (e) {
    return AudioDeviceCapability(
      backend: backend,
      available: false,
      devices: const <String>[],
      reason: '$executable probe failed: $e',
      directPlayback: false,
      details: <String, Object?>{'executable': executable},
    );
  }
}

/// Probes PulseAudio via `pactl info` (read-only diagnostic; no direct
/// PulseAudio simple-protocol playback is implemented).
Future<AudioDeviceCapability> probePulseAudio({
  ProcessRunner? processRunner,
  String executable = 'pactl',
  Duration timeout = const Duration(seconds: 2),
}) =>
    _probeAudioServerTool(
      backend: 'pulse',
      executable: executable,
      arguments: const <String>['info'],
      runner: processRunner ?? _defaultProcessRunner,
      timeout: timeout,
      note: 'PulseAudio server reachable by probe; direct PulseAudio '
          'playback protocol is not implemented (use ALSA)',
    );

/// Probes PipeWire via `pw-cli info` (read-only diagnostic; no direct
/// PipeWire protocol playback is implemented).
Future<AudioDeviceCapability> probePipeWire({
  ProcessRunner? processRunner,
  String executable = 'pw-cli',
  Duration timeout = const Duration(seconds: 2),
}) =>
    _probeAudioServerTool(
      backend: 'pipewire',
      executable: executable,
      arguments: const <String>['info'],
      runner: processRunner ?? _defaultProcessRunner,
      timeout: timeout,
      note: 'PipeWire server reachable by probe; direct PipeWire playback '
          'protocol is not implemented (use ALSA)',
    );

/// Combined native audio backend probe: ALSA (real FFI playback), PulseAudio
/// and PipeWire (diagnostic probes only), and the existing FFmpeg/ffplay probe.
class NativeAudioBackendProbe {
  const NativeAudioBackendProbe({
    required this.alsa,
    required this.pulse,
    required this.pipewire,
    required this.ffmpeg,
  });

  final AudioDeviceCapability alsa;
  final AudioDeviceCapability pulse;
  final AudioDeviceCapability pipewire;
  final AudioBackendProbe ffmpeg;

  /// `pulse` when native PulseAudio playback is available, otherwise `alsa`
  /// when ALSA direct playback is available, otherwise `ffmpeg` when ffplay is
  /// available, otherwise `wav` (file output only).
  String get selectedBackend {
    if (pulse.available && pulse.directPlayback) return 'pulse';
    if (alsa.available && alsa.directPlayback) return 'alsa';
    if (ffmpeg.canPlay) return 'ffmpeg';
    return 'wav';
  }

  bool get canPlayRealTime => selectedBackend != 'wav';
  bool get hasDirectNativeOutput =>
      (pulse.available && pulse.directPlayback) ||
      (alsa.available && alsa.directPlayback);

  /// FFmpeg/ffplay probe with the ALSA capability attached as `native` and,
  /// when direct playback is available, the Pulse capability as `pulse`.
  AudioBackendProbe get combinedFfmpegProbe => ffmpeg.withNative(
        alsa,
        pulse: pulse.available && pulse.directPlayback ? pulse : null,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'alsa': alsa.toJson(),
        'pulse': pulse.toJson(),
        'pipewire': pipewire.toJson(),
        'ffmpeg': ffmpeg.toJson(),
        'selectedBackend': selectedBackend,
        'canPlayRealTime': canPlayRealTime,
        'hasDirectNativeOutput': hasDirectNativeOutput,
        'combinedFfmpegProbe': combinedFfmpegProbe.toJson(),
      };
}

/// Probes ALSA, PulseAudio, PipeWire and FFmpeg/ffplay and returns the combined
/// capability report. ALSA and FFmpeg probing never throw; unavailable tools
/// or missing `/dev/snd` are reported as `available: false` with reasons.
Future<NativeAudioBackendProbe> probeNativeAudioBackends({
  AlsaAudioOutput? alsa,
  String? alsaDevice = 'default',
  PulseAudioOutput? pulseOutput,
  FfmpegAudioOutput? ffmpeg,
  ProcessRunner? processRunner,
  Duration processTimeout = const Duration(seconds: 2),
  String pulseExecutable = 'pactl',
  String pipeWireExecutable = 'pw-cli',
}) async {
  final runner = processRunner ?? _defaultProcessRunner;
  final AudioDeviceCapability alsaCap;
  if (alsa != null) {
    alsaCap = await alsa.probe(device: alsaDevice);
  } else if (pulseOutput != null) {
    alsaCap = const AudioDeviceCapability(
      backend: 'alsa',
      available: false,
      devices: <String>[],
      reason: 'ALSA backend was not configured for this probe',
      directPlayback: false,
    );
  } else {
    alsaCap = await AlsaAudioOutput().probe(device: alsaDevice);
  }
  final ffmpegOutput = ffmpeg ??
      FfmpegAudioOutput(
        processRunner: processRunner,
        probeTimeout: processTimeout,
      );
  final results = await Future.wait<Object>([
    if (pulseOutput != null)
      pulseOutput.probe()
    else
      probePulseAudio(
        processRunner: runner,
        executable: pulseExecutable,
        timeout: processTimeout,
      ),
    probePipeWire(
      processRunner: runner,
      executable: pipeWireExecutable,
      timeout: processTimeout,
    ),
    ffmpegOutput.probe(),
  ]);
  return NativeAudioBackendProbe(
    alsa: alsaCap,
    pulse: results[0] as AudioDeviceCapability,
    pipewire: results[1] as AudioDeviceCapability,
    ffmpeg: results[2] as AudioBackendProbe,
  );
}
