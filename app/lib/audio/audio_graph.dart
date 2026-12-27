// Offline / block-based WebAudio-style audio graph renderer.
//
// Pure Dart (dart:math, dart:typed_data plus the local pcm.dart helpers) so
// the graph can be rendered deterministically in unit tests and in headless
// environments. It implements the commonly scripted subset of the Web Audio
// API: AudioContext, AudioParam automation, buffer/oscillator/constant
// sources, gain, delay, biquad filter, stereo panner, channel splitter/merger,
// waveshaper, dynamics compressor, analyser (real radix-2 FFT) and
// destination.
//
// Limitations are documented in docs/web_audio.md (naive waveforms, simplified
// compressor, per-block filter coefficient updates, no AudioWorklet, no
// convolver/IIR/periodic waves, etc.).

import 'dart:math' as math;
import 'dart:typed_data';

import 'pcm.dart';

/// Context lifecycle state, mirroring `BaseAudioContext.state`.
enum AudioContextState { suspended, running, closed }

/// Convenience alias matching the WebAudio name.
typedef AudioBuffer = PcmBuffer;

// ---------------------------------------------------------------------------
// FFT
// ---------------------------------------------------------------------------

/// In-place iterative radix-2 complex FFT.
///
/// [real] and [imag] must have the same power-of-two length (at least 1).
/// The transform is unnormalized: forward DFT has e^(-2*pi*i*k*n/N) sign.
void fftRadix2(Float32List real, Float32List imag) {
  final n = real.length;
  if (imag.length != n) {
    throw ArgumentError('real (${real.length}) and imag (${imag.length}) '
        'must have the same length');
  }
  if (n == 0 || (n & (n - 1)) != 0) {
    throw ArgumentError.value(n, 'length', 'must be a power of two');
  }
  // Bit-reversal permutation.
  var j = 0;
  for (var i = 1; i < n; i++) {
    var bit = n >> 1;
    while ((j & bit) != 0) {
      j ^= bit;
      bit >>= 1;
    }
    j ^= bit;
    if (i < j) {
      final tr = real[i];
      real[i] = real[j];
      real[j] = tr;
      final ti = imag[i];
      imag[i] = imag[j];
      imag[j] = ti;
    }
  }
  // Cooley-Tukey butterflies.
  for (var len = 2; len <= n; len <<= 1) {
    final angle = -2.0 * math.pi / len;
    final wLenRe = math.cos(angle);
    final wLenIm = math.sin(angle);
    final half = len >> 1;
    for (var start = 0; start < n; start += len) {
      var wRe = 1.0;
      var wIm = 0.0;
      for (var k = 0; k < half; k++) {
        final i0 = start + k;
        final i1 = i0 + half;
        final uRe = real[i0];
        final uIm = imag[i0];
        final vRe = real[i1] * wRe - imag[i1] * wIm;
        final vIm = real[i1] * wIm + imag[i1] * wRe;
        real[i0] = uRe + vRe;
        imag[i0] = uIm + vIm;
        real[i1] = uRe - vRe;
        imag[i1] = uIm - vIm;
        final nextRe = wRe * wLenRe - wIm * wLenIm;
        final nextIm = wRe * wLenIm + wIm * wLenRe;
        wRe = nextRe;
        wIm = nextIm;
      }
    }
  }
}

// ---------------------------------------------------------------------------
// AudioParam automation
// ---------------------------------------------------------------------------

enum _AutomationType { setValue, linearRamp, exponentialRamp, setTarget }

class _AutomationEvent {
  _AutomationEvent({
    required this.type,
    required this.time,
    required this.value,
    required this.seq,
    this.timeConstant = 0.0,
  });

  final _AutomationType type;
  final double time;
  final double value;
  final double timeConstant;
  final int seq;
  double startValue = 0.0;
}

double _evalEvents(
  List<_AutomationEvent> events,
  int endExclusive,
  double initialValue,
  double t,
) {
  if (endExclusive <= 0) return initialValue;
  var v = initialValue;
  var segStart = 0.0;
  for (var i = 0; i < endExclusive; i++) {
    final e = events[i];
    switch (e.type) {
      case _AutomationType.setValue:
        if (t >= e.time) {
          v = e.value;
          segStart = e.time;
        } else {
          return v;
        }
        break;
      case _AutomationType.linearRamp:
        if (t >= e.time) {
          v = e.value;
          segStart = e.time;
        } else {
          final span = e.time - segStart;
          if (t <= segStart || span <= 0) return v;
          return v + (e.value - v) * ((t - segStart) / span);
        }
        break;
      case _AutomationType.exponentialRamp:
        if (t >= e.time) {
          v = e.value;
          segStart = e.time;
        } else {
          final span = e.time - segStart;
          if (t <= segStart || span <= 0) return v;
          final frac = (t - segStart) / span;
          if (v == 0 || e.value == 0 || (v < 0) != (e.value < 0)) {
            // WebAudio forbids exponential ramps to/from zero and sign changes.
            // Fall back to linear so the timeline never produces NaN.
            return v + (e.value - v) * frac;
          }
          return v * math.pow(e.value / v, frac);
        }
        break;
      case _AutomationType.setTarget:
        if (t < e.time) return v;
        if (e.timeConstant <= 0) return e.value;
        final dt = t - e.time;
        return e.value +
            (e.startValue - e.value) * math.exp(-dt / e.timeConstant);
    }
  }
  return v;
}

/// WebAudio-style audio parameter with sample-accurate automation.
///
/// Supported automation methods: [setValueAtTime],
/// [linearRampToValueAtTime], [exponentialRampToValueAtTime],
/// [setTargetAtTime], [cancelScheduledValues] and [cancelAndHoldAtTime].
/// Values are clamped to `[minValue, maxValue]`.
class AudioParam {
  AudioParam({
    this.name = 'param',
    required this.defaultValue,
    double? minValue,
    double? maxValue,
    double? value,
  })  : minValue = minValue ?? double.negativeInfinity,
        maxValue = maxValue ?? double.infinity,
        _value = value ?? defaultValue;

  final String name;
  final double defaultValue;
  final double minValue;
  final double maxValue;

  double _value;
  final List<_AutomationEvent> _events = [];
  int _seq = 0;

  /// The intrinsic value. Used before the first scheduled event (and as the
  /// base value for ramps that start at time zero).
  double get value => _value;
  set value(double newValue) {
    _value = _clamp(newValue);
  }

  double _clamp(double v) {
    if (v.isNaN) return _value;
    if (v < minValue) return minValue;
    if (v > maxValue) return maxValue;
    return v;
  }

  bool get hasAutomation => _events.isNotEmpty;

  void _add(_AutomationEvent event) {
    _events.add(event);
    _events.sort((a, b) {
      final c = a.time.compareTo(b.time);
      return c != 0 ? c : a.seq.compareTo(b.seq);
    });
    _recomputeTargets();
  }

  void _recomputeTargets() {
    for (var i = 0; i < _events.length; i++) {
      final e = _events[i];
      if (e.type == _AutomationType.setTarget) {
        e.startValue = _evalEvents(_events, i, _value, e.time);
      }
    }
  }

  /// Schedules a hard value change at [startTime] seconds.
  AudioParam setValueAtTime(double value, double startTime) {
    _add(_AutomationEvent(
      type: _AutomationType.setValue,
      time: startTime,
      value: _clamp(value),
      seq: _seq++,
    ));
    return this;
  }

  /// Linearly ramps to [value] ending at [endTime] seconds, starting from the
  /// previous event (or time 0 / intrinsic [value] if there is none).
  AudioParam linearRampToValueAtTime(double value, double endTime) {
    _add(_AutomationEvent(
      type: _AutomationType.linearRamp,
      time: endTime,
      value: _clamp(value),
      seq: _seq++,
    ));
    return this;
  }

  /// Exponentially ramps to [value] ending at [endTime] seconds. If the start
  /// or target value is zero or the signs differ, falls back to a linear ramp.
  AudioParam exponentialRampToValueAtTime(double value, double endTime) {
    _add(_AutomationEvent(
      type: _AutomationType.exponentialRamp,
      time: endTime,
      value: _clamp(value),
      seq: _seq++,
    ));
    return this;
  }

  /// Starts an exponential approach toward [target] at [startTime] with
  /// time constant [timeConstant] (seconds).
  AudioParam setTargetAtTime(
      double target, double startTime, double timeConstant) {
    if (timeConstant < 0) {
      throw RangeError.value(timeConstant, 'timeConstant', 'must be >= 0');
    }
    _add(_AutomationEvent(
      type: _AutomationType.setTarget,
      time: startTime,
      value: _clamp(target),
      timeConstant: timeConstant,
      seq: _seq++,
    ));
    return this;
  }

  /// Removes all automation events scheduled at or after [cancelTime].
  AudioParam cancelScheduledValues(double cancelTime) {
    _events.removeWhere((e) => e.time >= cancelTime);
    _recomputeTargets();
    return this;
  }

  /// Removes events at/after [cancelTime] and pins the parameter to its value
  /// at [cancelTime]. (Approximates the spec when cancelling inside a ramp.)
  ///
  /// Unlike [cancelScheduledValues], a ramp that spans [cancelTime] is
  /// truncated to end at [cancelTime] with the held value, so earlier values of
  /// the ramp are preserved.
  AudioParam cancelAndHoldAtTime(double cancelTime) {
    final held = valueAtTime(cancelTime);
    final kept = <_AutomationEvent>[];
    var truncatedRamp = false;
    for (final e in _events) {
      if (e.time < cancelTime) {
        kept.add(e);
        continue;
      }
      if (!truncatedRamp &&
          e.time > cancelTime &&
          (e.type == _AutomationType.linearRamp ||
              e.type == _AutomationType.exponentialRamp)) {
        kept.add(_AutomationEvent(
          type: e.type,
          time: cancelTime,
          value: _clamp(held),
          seq: e.seq,
        ));
        truncatedRamp = true;
      }
      // Events at/after cancelTime are removed.
    }
    _events
      ..clear()
      ..addAll(kept);
    _recomputeTargets();
    return this;
  }

  /// Evaluates the parameter at absolute context time [time] (seconds).
  double valueAtTime(double time) {
    return _clamp(_evalEvents(_events, _events.length, _value, time));
  }

  /// Fills [out] with the parameter value for each frame starting at
  /// [startFrame] at [sampleRate].
  void fillBlock(Float32List out, int startFrame, int sampleRate) {
    final invRate = 1.0 / sampleRate;
    for (var i = 0; i < out.length; i++) {
      out[i] = valueAtTime((startFrame + i) * invRate);
    }
  }
}

// ---------------------------------------------------------------------------
// Graph plumbing
// ---------------------------------------------------------------------------

class _Connection {
  _Connection({
    required this.source,
    required this.destination,
    required this.outputIndex,
    required this.inputIndex,
  });

  final AudioNode source;
  final AudioNode destination;
  final int outputIndex;
  final int inputIndex;
}

class _Block {
  _Block(this.channels);

  factory _Block.silence(int channels, int frames) => _Block(
        List<Float32List>.generate(channels, (_) => Float32List(frames)),
      );

  final List<Float32List> channels;

  int get frames => channels.isEmpty ? 0 : channels.first.length;
}

/// Base class for all graph nodes.
abstract class AudioNode {
  AudioNode(this.context) {
    context._register(this);
  }

  final AudioContext context;

  final List<_Connection> _incoming = [];
  final List<_Connection> _outgoing = [];

  int _cacheQuantum = -1;
  List<_Block?>? _cache;
  bool _rendering = false;

  /// Number of input ports (0 for sources, 1 for most nodes, N for mergers).
  int get numberOfInputs => 1;

  /// Number of output ports (0 for destination, N for splitters).
  int get numberOfOutputs => 1;

  /// Channel count of this node's single/main output block.
  int get channelCount => context.channelCount;

  /// Connects this node's [output] port to [destination]'s [input] port.
  void connect(AudioNode destination, {int output = 0, int input = 0}) {
    if (destination.context != context) {
      throw ArgumentError('cannot connect nodes from different AudioContexts');
    }
    if (output < 0 || output >= numberOfOutputs) {
      throw RangeError.range(output, 0, numberOfOutputs - 1, 'output');
    }
    if (input < 0 || input >= destination.numberOfInputs) {
      throw RangeError.range(
          input, 0, destination.numberOfInputs - 1, 'input');
    }
    final conn = _Connection(
      source: this,
      destination: destination,
      outputIndex: output,
      inputIndex: input,
    );
    _outgoing.add(conn);
    destination._incoming.add(conn);
  }

  /// Disconnects all outgoing connections, or only those to [destination].
  void disconnect([AudioNode? destination]) {
    if (destination == null) {
      for (final conn in _outgoing) {
        conn.destination._incoming.remove(conn);
      }
      _outgoing.clear();
      return;
    }
    final removed = <_Connection>[];
    for (final conn in _outgoing) {
      if (conn.destination == destination) {
        conn.destination._incoming.remove(conn);
        removed.add(conn);
      }
    }
    for (final conn in removed) {
      _outgoing.remove(conn);
    }
  }

  int _outputChannelCount(int outputIndex) => channelCount;

  void _resetState() {}

  void _onRenderStart() {
    _cacheQuantum = -1;
    _cache = null;
    _rendering = false;
    _resetState();
  }

  _Block pull(int quantum, int frames, [int outputIndex = 0]) {
    if (outputIndex < 0 || outputIndex >= numberOfOutputs) {
      throw RangeError.range(outputIndex, 0, numberOfOutputs - 1, 'output');
    }
    if (_cacheQuantum != quantum) {
      _cacheQuantum = quantum;
      _cache = List<_Block?>.filled(numberOfOutputs, null);
    }
    final cached = _cache![outputIndex];
    if (cached != null) return cached;
    if (_rendering) {
      // Feedback cycle guard: break the loop with silence.
      return _Block.silence(_outputChannelCount(outputIndex), frames);
    }
    _rendering = true;
    try {
      final block = computeOutput(quantum, frames, outputIndex);
      _cache![outputIndex] = block;
      return block;
    } finally {
      _rendering = false;
    }
  }

  /// Sums all connections into [inputIndex] into [channels] planar buffers.
  List<Float32List> _collectInputMixing(
    int inputIndex,
    int frames,
    int channels,
    int quantum,
  ) {
    final acc = List<Float32List>.generate(channels, (_) => Float32List(frames));
    for (final conn in _incoming) {
      if (conn.inputIndex != inputIndex) continue;
      final block = conn.source.pull(quantum, frames, conn.outputIndex);
      addRemixedChannels(acc, block.channels);
    }
    return acc;
  }

  /// Channel count of the loudest/first incoming source for [inputIndex].
  int _rawInputChannels(int inputIndex) {
    var channels = 0;
    for (final conn in _incoming) {
      if (conn.inputIndex != inputIndex) continue;
      final c = conn.source._outputChannelCount(conn.outputIndex);
      if (c > channels) channels = c;
    }
    return channels < 1 ? 1 : channels;
  }

  /// Computes the output block for [outputIndex]. Single-output nodes normally
  /// override [_process] instead.
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    final input = _collectInputMixing(0, frames, channelCount, quantum);
    final startFrame = quantum * AudioContext.blockSize;
    final out = _process(input, startFrame, frames);
    return _Block(out);
  }

  /// Processes a mixed input block. Default implementation is a passthrough.
  List<Float32List> _process(
          List<Float32List> input, int startFrame, int frames) =>
      input;
}

/// Final output node. Connect your graph here before calling [renderOffline].
class AudioDestinationNode extends AudioNode {
  AudioDestinationNode(super.context);

  @override
  int get numberOfInputs => 1;

  @override
  int get numberOfOutputs => 0;

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    throw UnsupportedError('AudioDestinationNode cannot be pulled as a source');
  }
}

/// Offline/block AudioContext owning a graph of [AudioNode]s.
class AudioContext {
  AudioContext({
    this.sampleRate = 44100,
    this.channelCount = 2,
    int? maxRenderFrames,
  }) : maxRenderFrames = maxRenderFrames ?? sampleRate * 600 {
    if (sampleRate <= 0) {
      throw ArgumentError.value(sampleRate, 'sampleRate', 'must be > 0');
    }
    if (channelCount <= 0 || channelCount > 32) {
      throw ArgumentError.value(
          channelCount, 'channelCount', 'must be between 1 and 32');
    }
    if (this.maxRenderFrames <= 0) {
      throw ArgumentError.value(
          this.maxRenderFrames, 'maxRenderFrames', 'must be > 0');
    }
    destination = AudioDestinationNode(this);
  }

  /// Frames per render quantum.
  static const int blockSize = 128;

  final int sampleRate;
  final int channelCount;

  /// Safety guard used by [renderOffline] when no explicit `maxFrames` is
  /// given. Defaults to 10 minutes of audio at [sampleRate].
  final int maxRenderFrames;

  late final AudioDestinationNode destination;

  AudioContextState _state = AudioContextState.suspended;
  double _currentTime = 0.0;
  final List<AudioNode> _nodes = [];

  AudioContextState get state => _state;

  /// Time in seconds. During offline rendering automation is evaluated from
  /// frame zero; after [renderOffline] this reports the rendered duration.
  double get currentTime => _currentTime;

  void _register(AudioNode node) {
    _nodes.add(node);
  }

  Future<void> resume() async {
    if (_state != AudioContextState.closed) _state = AudioContextState.running;
  }

  Future<void> suspend() async {
    if (_state != AudioContextState.closed) _state = AudioContextState.suspended;
  }

  Future<void> close() async {
    _state = AudioContextState.closed;
  }

  void _prepareRender() {
    for (final node in _nodes) {
      node._onRenderStart();
    }
  }

  AudioBufferSourceNode createBufferSource() => AudioBufferSourceNode(this);

  OscillatorNode createOscillator() => OscillatorNode(this);

  GainNode createGain() => GainNode(this);

  DelayNode createDelay([double maxDelayTime = 1.0]) =>
      DelayNode(this, maxDelayTime);

  BiquadFilterNode createBiquadFilter() => BiquadFilterNode(this);

  StereoPannerNode createStereoPanner() => StereoPannerNode(this);

  ChannelSplitterNode createChannelSplitter([int numberOfOutputs = 6]) =>
      ChannelSplitterNode(this, numberOfOutputs);

  ChannelMergerNode createChannelMerger([int numberOfInputs = 6]) =>
      ChannelMergerNode(this, numberOfInputs);

  ConstantSourceNode createConstantSource() => ConstantSourceNode(this);

  WaveShaperNode createWaveShaper() => WaveShaperNode(this);

  DynamicsCompressorNode createDynamicsCompressor() =>
      DynamicsCompressorNode(this);

  AnalyserNode createAnalyser() => AnalyserNode(this);

  PcmBuffer createBuffer(int channels, int frames, [int? sampleRate]) {
    return PcmBuffer.silence(
      channels: channels,
      frames: frames,
      sampleRate: sampleRate ?? this.sampleRate,
    );
  }
}

/// Renders [context] offline for [frames] frames starting at time 0.
///
/// Node state (oscillator phase, delay lines, filter memory, analyser buffers)
/// is reset before rendering so repeated offline renders are deterministic;
/// scheduled [AudioParam] automation is preserved. Output is hard-clipped to
/// [-1, 1] unless [clip] is false. Throws [ArgumentError] if [frames] is
/// negative or exceeds [maxFrames] (defaults to [AudioContext.maxRenderFrames]).
PcmBuffer renderOffline(
  AudioContext context,
  int frames, {
  bool clip = true,
  int? maxFrames,
}) {
  if (frames < 0) {
    throw ArgumentError.value(frames, 'frames', 'must be >= 0');
  }
  final limit = maxFrames ?? context.maxRenderFrames;
  if (limit <= 0) {
    throw ArgumentError.value(limit, 'maxFrames', 'must be > 0');
  }
  if (frames > limit) {
    throw ArgumentError(
        'requested $frames frames exceeds maxFrames limit ($limit)');
  }
  context._prepareRender();
  final outChannels = context.channelCount;
  final out = List<Float32List>.generate(outChannels, (_) => Float32List(frames));
  var quantum = 0;
  var pos = 0;
  while (pos < frames) {
    final n = math.min(AudioContext.blockSize, frames - pos);
    final mix = List<Float32List>.generate(outChannels, (_) => Float32List(n));
    for (final conn in context.destination._incoming) {
      final block = conn.source.pull(quantum, n, conn.outputIndex);
      addRemixedChannels(mix, block.channels);
    }
    for (var c = 0; c < outChannels; c++) {
      final dst = out[c];
      final src = mix[c];
      if (clip) {
        for (var i = 0; i < n; i++) {
          final v = src[i];
          if (!v.isFinite) {
            dst[pos + i] = 0.0;
          } else if (v > 1.0) {
            dst[pos + i] = 1.0;
          } else if (v < -1.0) {
            dst[pos + i] = -1.0;
          } else {
            dst[pos + i] = v;
          }
        }
      } else {
        for (var i = 0; i < n; i++) {
          final v = src[i];
          dst[pos + i] = v.isFinite ? v : 0.0;
        }
      }
    }
    pos += n;
    quantum++;
  }
  context._currentTime = frames / context.sampleRate;
  return PcmBuffer.fromPlanar(out, context.sampleRate, copy: true);
}

// ---------------------------------------------------------------------------
// Sources
// ---------------------------------------------------------------------------

/// Plays an in-memory [PcmBuffer] with rate, offset, duration, loop, start and
/// stop scheduling.
class AudioBufferSourceNode extends AudioNode {
  AudioBufferSourceNode(super.context)
      : playbackRate = AudioParam(
            name: 'playbackRate',
            defaultValue: 1.0,
            minValue: -3.4028234663852886e38,
            maxValue: 3.4028234663852886e38,
            value: 1.0),
        detune = AudioParam(
            name: 'detune',
            defaultValue: 0.0,
            minValue: -153600.0,
            maxValue: 153600.0,
            value: 0.0);

  PcmBuffer? buffer;
  final AudioParam playbackRate;
  final AudioParam detune;
  bool loop = false;

  /// Loop region in seconds. `loopStart == 0 && loopEnd == 0` means the whole
  /// buffer; a zero [loopStart] starts at the beginning and a zero [loopEnd]
  /// loops to the end of the buffer.
  double loopStart = 0.0;
  double loopEnd = 0.0;

  bool _started = false;
  bool _stopped = false;
  double _startTime = 0.0;
  double _stopTime = double.infinity;
  double _offsetSeconds = 0.0;
  double? _durationSeconds;
  double _position = 0.0;
  int _lastStartFrame = -1;

  @override
  int get numberOfInputs => 0;

  @override
  int get channelCount => buffer?.channelCount ?? 1;

  bool get isPlaying => _started && !_stopped;

  /// Schedules playback start. Throws [StateError] if called twice.
  void start([double? when, double? offset, double? duration]) {
    if (_started) throw StateError('AudioBufferSourceNode already started');
    _started = true;
    _startTime = when ?? 0.0;
    if (_startTime < 0) _startTime = 0.0;
    _offsetSeconds = offset ?? 0.0;
    if (_offsetSeconds < 0) _offsetSeconds = 0.0;
    _durationSeconds = duration;
  }

  /// Schedules playback stop at [when] seconds. Throws [StateError] if called
  /// twice.
  void stop([double? when]) {
    if (_stopped) throw StateError('AudioBufferSourceNode already stopped');
    _stopped = true;
    _stopTime = when ?? 0.0;
    if (_stopTime < 0) _stopTime = 0.0;
  }

  @override
  void _resetState() {
    _position = _offsetSeconds * (buffer?.sampleRate ?? context.sampleRate);
    _lastStartFrame = -1;
  }

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    final channelCount = this.channelCount;
    final out = _Block.silence(channelCount, frames);
    final buf = buffer;
    if (!_started || buf == null || buf.isEmpty) {
      return out;
    }
    final sr = context.sampleRate.toDouble();
    final startFrame = quantum * AudioContext.blockSize;
    final bufFrames = buf.frameCount;
    final bufRate = buf.sampleRate.toDouble();
    if (_lastStartFrame < 0) {
      _lastStartFrame = startFrame;
      _position = _offsetSeconds * bufRate;
    }
    var loopStartFrames = loopStart * bufRate;
    var loopEndFrames = loopEnd <= 0.0 ? bufFrames.toDouble() : loopEnd * bufRate;
    if (loopStartFrames < 0) loopStartFrames = 0;
    if (loopEndFrames > bufFrames) loopEndFrames = bufFrames.toDouble();
    if (loopEndFrames <= loopStartFrames) {
      loopStartFrames = 0;
      loopEndFrames = bufFrames.toDouble();
    }
    final hasDuration = _durationSeconds != null;
    final durationSeconds = _durationSeconds ?? double.infinity;

    for (var i = 0; i < frames; i++) {
      final t = (startFrame + i) / sr;
      if (t < _startTime) continue;
      if (t >= _stopTime) break;
      if (hasDuration && t >= _startTime + durationSeconds) break;
      final rate = playbackRate.valueAtTime(t) *
          math.pow(2.0, detune.valueAtTime(t) / 1200.0);
      var pos = _position;
      if (loop) {
        final span = loopEndFrames - loopStartFrames;
        if (span > 0) {
          pos = loopStartFrames + (pos - loopStartFrames) % span;
        }
      }
      if (pos < 0 || pos >= bufFrames) {
        _position += rate * (bufRate / sr);
        continue;
      }
      final i0 = pos.floor();
      final frac = pos - i0;
      final i1 = i0 + 1 < bufFrames ? i0 + 1 : i0;
      for (var c = 0; c < channelCount; c++) {
        final ch = buf.channel(c);
        out.channels[c][i] = ch[i0] + (ch[i1] - ch[i0]) * frac;
      }
      _position += rate * (bufRate / sr);
    }
    return out;
  }
}

/// Oscillator with naive `sine`, `square`, `sawtooth` and `triangle` shapes.
class OscillatorNode extends AudioNode {
  OscillatorNode(super.context)
      : frequency = AudioParam(
            name: 'frequency',
            defaultValue: 440.0,
            minValue: -context.sampleRate / 2,
            maxValue: context.sampleRate / 2,
            value: 440.0),
        detune = AudioParam(
            name: 'detune',
            defaultValue: 0.0,
            minValue: -153600.0,
            maxValue: 153600.0,
            value: 0.0);

  final AudioParam frequency;
  final AudioParam detune;

  String _type = 'sine';
  bool _started = false;
  bool _stopped = false;
  double _startTime = 0.0;
  double _stopTime = double.infinity;
  double _phase = 0.0;

  static const Set<String> _validTypes = {
    'sine',
    'square',
    'sawtooth',
    'triangle'
  };

  String get type => _type;

  set type(String newType) {
    if (!_validTypes.contains(newType)) {
      throw ArgumentError.value(
          newType, 'type', 'must be one of sine, square, sawtooth, triangle');
    }
    _type = newType;
  }

  @override
  int get numberOfInputs => 0;

  @override
  int get channelCount => 1;

  void start([double? when]) {
    if (_started) throw StateError('OscillatorNode already started');
    _started = true;
    _startTime = when ?? 0.0;
    if (_startTime < 0) _startTime = 0.0;
  }

  void stop([double? when]) {
    if (_stopped) throw StateError('OscillatorNode already stopped');
    _stopped = true;
    _stopTime = when ?? 0.0;
    if (_stopTime < 0) _stopTime = 0.0;
  }

  @override
  void _resetState() {
    _phase = 0.0;
  }

  double _wave(double phase) {
    switch (_type) {
      case 'square':
        return phase < 0.5 ? 1.0 : -1.0;
      case 'sawtooth':
        return 2.0 * phase - 1.0;
      case 'triangle':
        if (phase < 0.25) return 4.0 * phase;
        if (phase < 0.75) return 2.0 - 4.0 * phase;
        return 4.0 * phase - 4.0;
      case 'sine':
      default:
        return math.sin(2.0 * math.pi * phase);
    }
  }

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    final out = _Block.silence(1, frames);
    if (!_started) return out;
    final sr = context.sampleRate.toDouble();
    final startFrame = quantum * AudioContext.blockSize;
    final dst = out.channels[0];
    for (var i = 0; i < frames; i++) {
      final t = (startFrame + i) / sr;
      if (t < _startTime) continue;
      if (t >= _stopTime) break;
      final f = frequency.valueAtTime(t) *
          math.pow(2.0, detune.valueAtTime(t) / 1200.0);
      dst[i] = _wave(_phase);
      _phase += f / sr;
      if (_phase >= 1.0 || _phase < 0.0) {
        _phase -= _phase.floorToDouble();
      }
    }
    return out;
  }
}

/// Constant (DC) source, useful for control signals and simple tests.
class ConstantSourceNode extends AudioNode {
  ConstantSourceNode(super.context)
      : offset = AudioParam(name: 'offset', defaultValue: 1.0, value: 1.0);

  final AudioParam offset;

  bool _started = false;
  bool _stopped = false;
  double _startTime = 0.0;
  double _stopTime = double.infinity;

  @override
  int get numberOfInputs => 0;

  @override
  int get channelCount => 1;

  void start([double? when]) {
    if (_started) throw StateError('ConstantSourceNode already started');
    _started = true;
    _startTime = when ?? 0.0;
    if (_startTime < 0) _startTime = 0.0;
  }

  void stop([double? when]) {
    if (_stopped) throw StateError('ConstantSourceNode already stopped');
    _stopped = true;
    _stopTime = when ?? 0.0;
    if (_stopTime < 0) _stopTime = 0.0;
  }

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    final out = _Block.silence(1, frames);
    if (!_started) return out;
    final sr = context.sampleRate.toDouble();
    final startFrame = quantum * AudioContext.blockSize;
    for (var i = 0; i < frames; i++) {
      final t = (startFrame + i) / sr;
      if (t < _startTime) continue;
      if (t >= _stopTime) break;
      out.channels[0][i] = offset.valueAtTime(t);
    }
    return out;
  }
}

// ---------------------------------------------------------------------------
// Effects
// ---------------------------------------------------------------------------

/// Multiplies its input by the automated [gain] parameter.
class GainNode extends AudioNode {
  GainNode(super.context)
      : gain = AudioParam(name: 'gain', defaultValue: 1.0, value: 1.0);

  final AudioParam gain;

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    final input = _collectInputMixing(0, frames, channelCount, quantum);
    final startFrame = quantum * AudioContext.blockSize;
    final g = Float32List(frames);
    gain.fillBlock(g, startFrame, context.sampleRate);
    for (final ch in input) {
      for (var i = 0; i < frames; i++) {
        ch[i] *= g[i];
      }
    }
    return _Block(input);
  }
}

/// Fractional delay line with automated delay time.
class DelayNode extends AudioNode {
  DelayNode(AudioContext context, this.maxDelayTime)
      : delayTime = AudioParam(
            name: 'delayTime',
            defaultValue: 0.0,
            minValue: 0.0,
            maxValue: maxDelayTime,
            value: 0.0),
        super(context) {
    if (maxDelayTime < 0) {
      throw ArgumentError.value(maxDelayTime, 'maxDelayTime', 'must be >= 0');
    }
    _ringSize = (maxDelayTime * context.sampleRate).ceil() + 2;
    _history = List<Float32List>.generate(
        context.channelCount, (_) => Float32List(_ringSize));
  }

  final double maxDelayTime;
  final AudioParam delayTime;
  late final int _ringSize;
  late final List<Float32List> _history;

  @override
  void _resetState() {
    for (final ch in _history) {
      ch.fillRange(0, ch.length, 0.0);
    }
  }

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    final input = _collectInputMixing(0, frames, channelCount, quantum);
    final out = _Block.silence(channelCount, frames);
    final sr = context.sampleRate.toDouble();
    final startFrame = quantum * AudioContext.blockSize;
    final n = _ringSize;
    for (var i = 0; i < frames; i++) {
      final globalFrame = startFrame + i;
      final writePos = globalFrame % n;
      for (var c = 0; c < channelCount; c++) {
        _history[c][writePos] = input[c][i];
      }
      final t = globalFrame / sr;
      final delay = delayTime.valueAtTime(t);
      final delayFrames = (delay * sr).clamp(0.0, maxDelayTime * sr);
      if (delayFrames <= 0.0) {
        for (var c = 0; c < channelCount; c++) {
          out.channels[c][i] = input[c][i];
        }
        continue;
      }
      final readPos = globalFrame - delayFrames;
      final i0 = readPos.floor();
      final frac = readPos - i0;
      for (var c = 0; c < channelCount; c++) {
        final ring = _history[c];
        final double s0;
        if (i0 < 0) {
          s0 = 0.0;
        } else {
          s0 = ring[i0 % n];
        }
        final double s1;
        final i1 = i0 + 1;
        if (i1 < 0) {
          s1 = 0.0;
        } else if (i1 > globalFrame) {
          s1 = input[c][i];
        } else {
          s1 = ring[i1 % n];
        }
        out.channels[c][i] = s0 + (s1 - s0) * frac;
      }
    }
    return out;
  }
}

/// Second-order biquad filter using RBJ cookbook coefficients.
///
/// Supports `lowpass`, `highpass`, `bandpass`, `peaking`, `notch`, `lowshelf`
/// and `highshelf`. Coefficients are recomputed once per 128-frame block from
/// the automated frequency/Q/gain/detune values at the block start.
class BiquadFilterNode extends AudioNode {
  BiquadFilterNode(super.context)
      : frequency = AudioParam(
            name: 'frequency',
            defaultValue: 350.0,
            minValue: 0.0,
            maxValue: context.sampleRate / 2,
            value: 350.0),
        detune = AudioParam(
            name: 'detune',
            defaultValue: 0.0,
            minValue: -153600.0,
            maxValue: 153600.0,
            value: 0.0),
        q = AudioParam(name: 'Q', defaultValue: 1.0, minValue: -1000.0, value: 1.0),
        gain = AudioParam(
            name: 'gain',
            defaultValue: 0.0,
            minValue: -1000.0,
            maxValue: 1000.0,
            value: 0.0),
        super();

  final AudioParam frequency;
  final AudioParam detune;
  final AudioParam q;
  final AudioParam gain;

  String _type = 'lowpass';
  List<double> _z1 = <double>[];
  List<double> _z2 = <double>[];

  static const Set<String> _validTypes = {
    'lowpass',
    'highpass',
    'bandpass',
    'peaking',
    'notch',
    'lowshelf',
    'highshelf',
  };

  String get type => _type;

  set type(String newType) {
    if (!_validTypes.contains(newType)) {
      throw ArgumentError.value(
          newType, 'type', 'unsupported biquad filter type');
    }
    _type = newType;
  }

  @override
  void _resetState() {
    final ch = channelCount;
    _z1 = List<double>.filled(ch, 0.0);
    _z2 = List<double>.filled(ch, 0.0);
  }

  List<double> _coefficients(double sr) {
    final f0 = (frequency.value * math.pow(2.0, detune.value / 1200.0))
        .clamp(1.0, sr * 0.49)
        .toDouble();
    final qq = q.value.abs() < 1e-4 ? 1e-4 : q.value.abs();
    final w0 = 2.0 * math.pi * f0 / sr;
    final cosW = math.cos(w0);
    final sinW = math.sin(w0);
    final a = math.pow(10.0, gain.value / 40.0).toDouble();
    double b0, b1, b2, a0, a1, a2;
    switch (_type) {
      case 'highpass':
        final alpha = sinW / (2.0 * qq);
        b0 = (1.0 + cosW) / 2.0;
        b1 = -(1.0 + cosW);
        b2 = (1.0 + cosW) / 2.0;
        a0 = 1.0 + alpha;
        a1 = -2.0 * cosW;
        a2 = 1.0 - alpha;
        break;
      case 'bandpass':
        final alpha = sinW / (2.0 * qq);
        b0 = alpha;
        b1 = 0.0;
        b2 = -alpha;
        a0 = 1.0 + alpha;
        a1 = -2.0 * cosW;
        a2 = 1.0 - alpha;
        break;
      case 'peaking':
        final alpha = sinW / (2.0 * qq);
        b0 = 1.0 + alpha * a;
        b1 = -2.0 * cosW;
        b2 = 1.0 - alpha * a;
        a0 = 1.0 + alpha / a;
        a1 = -2.0 * cosW;
        a2 = 1.0 - alpha / a;
        break;
      case 'notch':
        final alpha = sinW / (2.0 * qq);
        b0 = 1.0;
        b1 = -2.0 * cosW;
        b2 = 1.0;
        a0 = 1.0 + alpha;
        a1 = -2.0 * cosW;
        a2 = 1.0 - alpha;
        break;
      case 'lowshelf': {
        final alpha = sinW / 2.0 * math.sqrt(2.0);
        final twoSqrtAAlpha = 2.0 * math.sqrt(a) * alpha;
        b0 = a * ((a + 1.0) - (a - 1.0) * cosW + twoSqrtAAlpha);
        b1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cosW);
        b2 = a * ((a + 1.0) - (a - 1.0) * cosW - twoSqrtAAlpha);
        a0 = (a + 1.0) + (a - 1.0) * cosW + twoSqrtAAlpha;
        a1 = -2.0 * ((a - 1.0) + (a + 1.0) * cosW);
        a2 = (a + 1.0) + (a - 1.0) * cosW - twoSqrtAAlpha;
        break;
      }
      case 'highshelf': {
        final alpha = sinW / 2.0 * math.sqrt(2.0);
        final twoSqrtAAlpha = 2.0 * math.sqrt(a) * alpha;
        b0 = a * ((a + 1.0) + (a - 1.0) * cosW + twoSqrtAAlpha);
        b1 = -2.0 * a * ((a - 1.0) + (a + 1.0) * cosW);
        b2 = a * ((a + 1.0) + (a - 1.0) * cosW - twoSqrtAAlpha);
        a0 = (a + 1.0) - (a - 1.0) * cosW + twoSqrtAAlpha;
        a1 = 2.0 * ((a - 1.0) - (a + 1.0) * cosW);
        a2 = (a + 1.0) - (a - 1.0) * cosW - twoSqrtAAlpha;
        break;
      }
      case 'lowpass':
      default:
        final alpha = sinW / (2.0 * qq);
        b0 = (1.0 - cosW) / 2.0;
        b1 = 1.0 - cosW;
        b2 = (1.0 - cosW) / 2.0;
        a0 = 1.0 + alpha;
        a1 = -2.0 * cosW;
        a2 = 1.0 - alpha;
        break;
    }
    return <double>[
      b0 / a0,
      b1 / a0,
      b2 / a0,
      a1 / a0,
      a2 / a0,
    ];
  }

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    final input = _collectInputMixing(0, frames, channelCount, quantum);
    final out = _Block.silence(channelCount, frames);
    final c = _coefficients(context.sampleRate.toDouble());
    final b0 = c[0], b1 = c[1], b2 = c[2], a1 = c[3], a2 = c[4];
    for (var ch = 0; ch < channelCount; ch++) {
      var z1 = _z1[ch];
      var z2 = _z2[ch];
      final src = input[ch];
      final dst = out.channels[ch];
      for (var i = 0; i < frames; i++) {
        final x = src[i];
        final y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        dst[i] = y;
      }
      _z1[ch] = z1;
      _z2[ch] = z2;
    }
    return out;
  }
}

/// Equal-power stereo panner following the WebAudio mono/stereo algorithms.
class StereoPannerNode extends AudioNode {
  StereoPannerNode(super.context)
      : pan = AudioParam(
            name: 'pan',
            defaultValue: 0.0,
            minValue: -1.0,
            maxValue: 1.0,
            value: 0.0);

  final AudioParam pan;

  @override
  int get numberOfOutputs => 1;

  @override
  int get channelCount => 2;

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    final rawChannels = _rawInputChannels(0);
    final input =
        _collectInputMixing(0, frames, rawChannels > 2 ? 2 : rawChannels, quantum);
    final out = _Block.silence(2, frames);
    final left = out.channels[0];
    final right = out.channels[1];
    final startFrame = quantum * AudioContext.blockSize;
    final g = Float32List(frames);
    pan.fillBlock(g, startFrame, context.sampleRate);
    final halfPi = math.pi / 2.0;
    if (rawChannels == 1) {
      final mono = input[0];
      for (var i = 0; i < frames; i++) {
        final x = (g[i] + 1.0) * 0.5;
        left[i] = mono[i] * math.cos(x * halfPi);
        right[i] = mono[i] * math.sin(x * halfPi);
      }
    } else {
      final inL = input[0];
      final inR = input.length > 1 ? input[1] : input[0];
      for (var i = 0; i < frames; i++) {
        final p = g[i];
        if (p <= 0.0) {
          final x = p + 1.0;
          final gainL = math.cos(x * halfPi);
          final gainR = math.sin(x * halfPi);
          left[i] = inL[i] + inR[i] * gainL;
          right[i] = inR[i] * gainR;
        } else {
          final x = p;
          final gainL = math.cos(x * halfPi);
          final gainR = math.sin(x * halfPi);
          left[i] = inL[i] * gainL;
          right[i] = inR[i] + inL[i] * gainR;
        }
      }
    }
    return out;
  }
}

/// Splits a multi-channel input into [numberOfOutputs] mono output ports.
class ChannelSplitterNode extends AudioNode {
  ChannelSplitterNode(AudioContext context, this.numberOfSplitterOutputs)
      : super(context) {
    if (numberOfSplitterOutputs <= 0 || numberOfSplitterOutputs > 32) {
      throw ArgumentError.value(numberOfSplitterOutputs, 'numberOfOutputs',
          'must be between 1 and 32');
    }
  }

  final int numberOfSplitterOutputs;
  int _inputQuantum = -1;
  List<Float32List>? _splitInput;

  @override
  int get numberOfInputs => 1;

  @override
  int get numberOfOutputs => numberOfSplitterOutputs;

  @override
  int get channelCount => numberOfSplitterOutputs;

  @override
  int _outputChannelCount(int outputIndex) => 1;

  @override
  void _onRenderStart() {
    super._onRenderStart();
    _inputQuantum = -1;
    _splitInput = null;
  }

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    if (_inputQuantum != quantum) {
      _inputQuantum = quantum;
      _splitInput = _collectInputMixing(
          0, frames, numberOfSplitterOutputs, quantum);
    }
    final input = _splitInput!;
    final out = _Block.silence(1, frames);
    if (outputIndex < input.length) {
      out.channels[0].setAll(0, input[outputIndex]);
    }
    return out;
  }
}

/// Merges [numberOfInputs] mono input ports into one multi-channel output.
class ChannelMergerNode extends AudioNode {
  ChannelMergerNode(AudioContext context, this.numberOfMergerInputs)
      : super(context) {
    if (numberOfMergerInputs <= 0 || numberOfMergerInputs > 32) {
      throw ArgumentError.value(numberOfMergerInputs, 'numberOfInputs',
          'must be between 1 and 32');
    }
  }

  final int numberOfMergerInputs;

  @override
  int get numberOfInputs => numberOfMergerInputs;

  @override
  int get numberOfOutputs => 1;

  @override
  int get channelCount => numberOfMergerInputs;

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    final out = _Block.silence(numberOfMergerInputs, frames);
    for (final conn in _incoming) {
      if (conn.inputIndex >= numberOfMergerInputs) continue;
      final block = conn.source.pull(quantum, frames, conn.outputIndex);
      final dst = out.channels[conn.inputIndex];
      final srcChannels = block.channels;
      if (srcChannels.isEmpty) continue;
      if (srcChannels.length == 1) {
        final src = srcChannels[0];
        for (var i = 0; i < frames; i++) {
          dst[i] += src[i];
        }
      } else {
        // Merger inputs are mono; downmix multi-channel sources by averaging.
        final gain = 1.0 / srcChannels.length;
        for (final src in srcChannels) {
          for (var i = 0; i < frames; i++) {
            dst[i] += src[i] * gain;
          }
        }
      }
    }
    return out;
  }
}

/// Memoryless waveshaper mapping input in [-1, 1] through [curve] with linear
/// interpolation. `oversample` is accepted for API compatibility but ignored.
class WaveShaperNode extends AudioNode {
  WaveShaperNode(super.context);

  Float32List? _curve;
  String _oversample = 'none';

  Float32List? get curve => _curve;

  set curve(Float32List? newCurve) {
    if (newCurve != null && newCurve.length < 2) {
      throw ArgumentError.value(
          newCurve.length, 'curve', 'must contain at least 2 points');
    }
    _curve = newCurve == null ? null : Float32List.fromList(newCurve);
  }

  String get oversample => _oversample;

  set oversample(String value) {
    if (!const {'none', '2x', '4x'}.contains(value)) {
      throw ArgumentError.value(value, 'oversample');
    }
    _oversample = value;
  }

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    final input = _collectInputMixing(0, frames, channelCount, quantum);
    final curve = _curve;
    if (curve == null) return _Block(input);
    final out = _Block.silence(channelCount, frames);
    final last = curve.length - 1;
    for (var c = 0; c < channelCount; c++) {
      final src = input[c];
      final dst = out.channels[c];
      for (var i = 0; i < frames; i++) {
        final x = src[i].isNaN ? 0.0 : src[i].clamp(-1.0, 1.0);
        final pos = (x + 1.0) * 0.5 * last;
        final i0 = pos.floor();
        final i1 = i0 + 1 <= last ? i0 + 1 : last;
        final frac = pos - i0;
        dst[i] = curve[i0] + (curve[i1] - curve[i0]) * frac;
      }
    }
    return out;
  }
}

/// Simplified mono-linked feed-forward dynamics compressor.
class DynamicsCompressorNode extends AudioNode {
  DynamicsCompressorNode(super.context)
      : threshold = AudioParam(
            name: 'threshold',
            defaultValue: -24.0,
            minValue: -100.0,
            maxValue: 0.0,
            value: -24.0),
        knee = AudioParam(
            name: 'knee',
            defaultValue: 30.0,
            minValue: 0.0,
            maxValue: 40.0,
            value: 30.0),
        ratio = AudioParam(
            name: 'ratio',
            defaultValue: 12.0,
            minValue: 1.0,
            maxValue: 20.0,
            value: 12.0),
        attack = AudioParam(
            name: 'attack',
            defaultValue: 0.003,
            minValue: 0.0,
            maxValue: 1.0,
            value: 0.003),
        release = AudioParam(
            name: 'release',
            defaultValue: 0.25,
            minValue: 0.0,
            maxValue: 1.0,
            value: 0.25);

  final AudioParam threshold;
  final AudioParam knee;
  final AudioParam ratio;
  final AudioParam attack;
  final AudioParam release;

  /// Current gain reduction in dB (negative or zero), updated after render.
  double reduction = 0.0;

  double _currentGainDb = 0.0;

  @override
  void _resetState() {
    _currentGainDb = 0.0;
    reduction = 0.0;
  }

  double _targetGainDb(double levelDb, double thresholdDb, double kneeDb,
      double ratioValue) {
    final over = levelDb - thresholdDb;
    if (2.0 * over < -kneeDb) return 0.0;
    final slope = 1.0 / ratioValue - 1.0; // <= 0
    if (kneeDb > 0.0 && 2.0 * over.abs() <= kneeDb) {
      final x = over + kneeDb / 2.0;
      return slope * x * x / (2.0 * kneeDb);
    }
    return slope * over;
  }

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    final input = _collectInputMixing(0, frames, channelCount, quantum);
    final out = _Block.silence(channelCount, frames);
    final sr = context.sampleRate.toDouble();
    final startFrame = quantum * AudioContext.blockSize;
    final thresholdDb = threshold.valueAtTime(startFrame / sr);
    final kneeDb = knee.valueAtTime(startFrame / sr);
    final ratioValue = ratio.valueAtTime(startFrame / sr);
    final attackSec = attack.valueAtTime(startFrame / sr);
    final releaseSec = release.valueAtTime(startFrame / sr);
    final attackCoef = attackSec <= 0 ? 0.0 : math.exp(-1.0 / (attackSec * sr));
    final releaseCoef =
        releaseSec <= 0 ? 0.0 : math.exp(-1.0 / (releaseSec * sr));
    for (var i = 0; i < frames; i++) {
      var peak = 0.0;
      for (final ch in input) {
        final a = ch[i].abs();
        if (a > peak) peak = a;
      }
      final levelDb = 20.0 * math.log(math.max(peak, 1e-9)) / math.ln10;
      final targetDb =
          _targetGainDb(levelDb, thresholdDb, kneeDb, ratioValue);
      final coef = targetDb < _currentGainDb ? attackCoef : releaseCoef;
      _currentGainDb = coef * _currentGainDb + (1.0 - coef) * targetDb;
      final gainLin = math.pow(10.0, _currentGainDb / 20.0);
      for (var c = 0; c < channelCount; c++) {
        out.channels[c][i] = input[c][i] * gainLin;
      }
    }
    reduction = _currentGainDb;
    return out;
  }
}

/// Passthrough node that captures its input for time/frequency analysis.
///
/// Frequency analysis uses a real radix-2 FFT with a Hann window and
/// exponential smoothing per [smoothingTimeConstant].
class AnalyserNode extends AudioNode {
  AnalyserNode(super.context) {
    _allocate();
  }

  int _fftSize = 2048;
  double minDecibels = -100.0;
  double maxDecibels = -30.0;
  double smoothingTimeConstant = 0.8;

  late Float32List _ring;
  late Float32List _smoothedMag;
  Float32List? _lastFreqDb;
  int _writePos = 0;
  bool _dirty = true;

  static const int _minFftSize = 32;
  static const int _maxFftSize = 32768;

  int get fftSize => _fftSize;

  set fftSize(int value) {
    if (value < _minFftSize ||
        value > _maxFftSize ||
        (value & (value - 1)) != 0) {
      throw ArgumentError.value(
          value, 'fftSize', 'must be a power of two in 32..32768');
    }
    if (value == _fftSize) return;
    _fftSize = value;
    _allocate();
  }

  int get frequencyBinCount => _fftSize ~/ 2;

  void _allocate() {
    _ring = Float32List(_fftSize);
    _smoothedMag = Float32List(_fftSize ~/ 2);
    _lastFreqDb = null;
    _writePos = 0;
    _dirty = true;
  }

  @override
  void _resetState() {
    _ring.fillRange(0, _ring.length, 0.0);
    _smoothedMag.fillRange(0, _smoothedMag.length, 0.0);
    _lastFreqDb = null;
    _writePos = 0;
    _dirty = true;
  }

  @override
  _Block computeOutput(int quantum, int frames, int outputIndex) {
    final input = _collectInputMixing(0, frames, channelCount, quantum);
    // Downmix to mono for analysis.
    final mono = Float32List(frames);
    for (final ch in input) {
      for (var i = 0; i < frames; i++) {
        mono[i] += ch[i];
      }
    }
    if (input.isNotEmpty) {
      final scale = 1.0 / input.length;
      for (var i = 0; i < frames; i++) {
        mono[i] *= scale;
      }
    }
    final n = _fftSize;
    for (var i = 0; i < frames; i++) {
      _ring[_writePos] = mono[i];
      _writePos = (_writePos + 1) % n;
    }
    _dirty = true;
    return _Block(input);
  }

  void _updateFrequencyData() {
    if (!_dirty && _lastFreqDb != null) return;
    final n = _fftSize;
    final bins = n ~/ 2;
    final re = Float32List(n);
    final im = Float32List(n);
    var windowSum = 0.0;
    final denom = n > 1 ? (n - 1).toDouble() : 1.0;
    for (var i = 0; i < n; i++) {
      final w = 0.5 - 0.5 * math.cos(2.0 * math.pi * i / denom);
      windowSum += w;
      re[i] = _ring[(_writePos + i) % n] * w;
    }
    fftRadix2(re, im);
    final norm = windowSum > 0.0 ? 2.0 / windowSum : 0.0;
    final out = Float32List(bins);
    final smoothing = smoothingTimeConstant.clamp(0.0, 1.0).toDouble();
    for (var k = 0; k < bins; k++) {
      final mag = math.sqrt(re[k] * re[k] + im[k] * im[k]) * norm;
      final smoothed = smoothing * _smoothedMag[k] + (1.0 - smoothing) * mag;
      _smoothedMag[k] = smoothed;
      final db = 20.0 * math.log(math.max(smoothed, 1e-12)) / math.ln10;
      out[k] = db;
    }
    _lastFreqDb = out;
    _dirty = false;
  }

  /// Copies the most recent time-domain samples (mono downmix) into [dest].
  /// Samples beyond [fftSize] (or before the start of the render) are zero.
  void getFloatTimeDomainData(Float32List dest) {
    final n = _fftSize;
    for (var i = 0; i < dest.length; i++) {
      dest[i] = i < n ? _ring[(_writePos + i) % n] : 0.0;
    }
  }

  void getByteTimeDomainData(Uint8List dest) {
    final n = _fftSize;
    for (var i = 0; i < dest.length; i++) {
      final v = i < n ? _ring[(_writePos + i) % n] : 0.0;
      dest[i] = ((v * 128.0 + 128.0).round()).clamp(0, 255);
    }
  }

  /// Copies `min(dest.length, frequencyBinCount)` decibel values.
  void getFloatFrequencyData(Float32List dest) {
    _updateFrequencyData();
    final db = _lastFreqDb!;
    final count = math.min(dest.length, db.length);
    for (var i = 0; i < count; i++) {
      dest[i] = db[i];
    }
  }

  /// Maps decibels into 0..255 between [minDecibels] and [maxDecibels].
  void getByteFrequencyData(Uint8List dest) {
    _updateFrequencyData();
    final db = _lastFreqDb!;
    final count = math.min(dest.length, db.length);
    final range = maxDecibels - minDecibels;
    for (var i = 0; i < count; i++) {
      final scaled =
          range <= 0 ? 0.0 : (db[i] - minDecibels) / range * 255.0;
      dest[i] = scaled.round().clamp(0, 255);
    }
  }
}
