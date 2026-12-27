// JS WebAudio bridge: declarative operation interpreter plus an injectable
// queue/callback controller that turns WebAudio jobs into rendered PCM/WAV.
//
// This file is self-contained and does not modify engine.dart. The host (or
// tests) can either call [WebAudioBridgeController.submitJob] directly or
// forward decoded bridge messages to [WebAudioBridgeController.handleMessage].

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'alsa_output.dart';
import 'audio_graph.dart';
import 'audio_output.dart';
import 'pcm.dart';
import 'pulse_output.dart';

/// Error raised for malformed or unsupported bridge operations.
class WebAudioOpException implements Exception {
  WebAudioOpException(this.message);

  final String message;

  @override
  String toString() => 'WebAudioOpException: $message';
}

// ---------------------------------------------------------------------------
// Operation interpreter
// ---------------------------------------------------------------------------

/// Applies declarative WebAudio operations (createNode/connect/automate/...)
/// to an [AudioContext].
///
/// Each operation is a `Map<String, dynamic>` with a `type` field:
/// * `createNode`: `{id, nodeType, ...params}`
/// * `setParam`: `{node, param, value, when?, method?}`
/// * `automate`: `{node, param, method, value, time, ...}`
/// * `connect`: `{source, destination, output?, input?}`
/// * `disconnect`: `{source, destination?}`
/// * `start`: `{node, when?, offset?, duration?}`
/// * `stop`: `{node, when?}`
/// * `setBuffer`: `{node, buffer: {...}}` or `{node, wavBase64/channels}`
/// * `setCurve`: `{node, curve: [...]}`
/// * `configureAnalyser`: `{node, fftSize?, minDecibels?, ...}`
class WebAudioOperationInterpreter {
  WebAudioOperationInterpreter(this.context) {
    nodes['destination'] = context.destination;
    nodes['context.destination'] = context.destination;
  }

  final AudioContext context;
  final Map<String, AudioNode> nodes = <String, AudioNode>{};
  int _autoId = 0;

  String _nodeId(Map<String, dynamic> op) {
    final explicit = op['id'] ?? op['nodeId'];
    if (explicit is String && explicit.isNotEmpty) return explicit;
    return 'node${_autoId++}';
  }

  dynamic _field(Map<String, dynamic> op, List<String> names) {
    for (final name in names) {
      if (op.containsKey(name) && op[name] != null) return op[name];
    }
    final params = op['params'];
    if (params is Map) {
      for (final name in names) {
        if (params.containsKey(name) && params[name] != null) {
          return params[name];
        }
      }
    }
    return null;
  }

  double _reqDouble(Map<String, dynamic> op, List<String> names) {
    final value = _field(op, names);
    if (value is num) return value.toDouble();
    throw WebAudioOpException('missing or invalid numeric field $names');
  }

  double? _optDouble(Map<String, dynamic> op, List<String> names) {
    final value = _field(op, names);
    if (value == null) return null;
    if (value is num) return value.toDouble();
    throw WebAudioOpException('invalid numeric field $names: $value');
  }

  AudioNode _lookup(dynamic ref, String what) {
    if (ref is! String || ref.isEmpty) {
      throw WebAudioOpException('$what must be a node id string');
    }
    final node = nodes[ref];
    if (node == null) {
      throw WebAudioOpException('unknown $what node "$ref"');
    }
    return node;
  }

  void applyAll(List<Map<String, dynamic>> operations) {
    for (final op in operations) {
      apply(op);
    }
  }

  void apply(Map<String, dynamic> op) {
    final type = op['type'] as String?;
    switch (type) {
      case 'createNode':
        _createNode(op);
        break;
      case 'setParam':
        _setParam(op);
        break;
      case 'automate':
        _automate(op);
        break;
      case 'connect':
        _connect(op);
        break;
      case 'disconnect':
        _disconnect(op);
        break;
      case 'start':
        _start(op);
        break;
      case 'stop':
        _stop(op);
        break;
      case 'setBuffer':
        _setBuffer(op);
        break;
      case 'setCurve':
        _setCurve(op);
        break;
      case 'configureAnalyser':
        _configureAnalyser(op);
        break;
      default:
        throw WebAudioOpException('unknown WebAudio operation type "$type"');
    }
  }

  void _createNode(Map<String, dynamic> op) {
    final id = _nodeId(op);
    if (nodes.containsKey(id)) {
      throw WebAudioOpException('node id "$id" already exists');
    }
    final kindRaw = _field(op, ['nodeType', 'kind', 'node']);
    final kind = kindRaw is String ? kindRaw.toLowerCase() : '';
    final AudioNode node;
    switch (kind) {
      case 'oscillator':
      case 'oscillatornode':
        final osc = context.createOscillator();
        final wave = _field(op, ['waveType', 'waveform', 'oscillatorType']);
        if (wave is String) osc.type = wave;
        final freq = _optDouble(op, ['frequency', 'freq']);
        if (freq != null) osc.frequency.value = freq;
        final detune = _optDouble(op, ['detune']);
        if (detune != null) osc.detune.value = detune;
        node = osc;
        break;
      case 'gain':
      case 'gainnode':
        final gain = context.createGain();
        final v = _optDouble(op, ['gain']);
        if (v != null) gain.gain.value = v;
        node = gain;
        break;
      case 'delay':
      case 'delaynode':
        final delay = context.createDelay(
            _optDouble(op, ['maxDelayTime', 'maxDelay']) ?? 1.0);
        final v = _optDouble(op, ['delayTime', 'delay']);
        if (v != null) delay.delayTime.value = v;
        node = delay;
        break;
      case 'biquad':
      case 'biquadfilter':
      case 'biquadfilternode':
        final filter = context.createBiquadFilter();
        final filterType =
            _field(op, ['filterType', 'biquadType', 'mode', 'subtype']);
        if (filterType is String) filter.type = filterType;
        final freq = _optDouble(op, ['frequency', 'freq']);
        if (freq != null) filter.frequency.value = freq;
        final q = _optDouble(op, ['Q', 'q', 'resonance']);
        if (q != null) filter.q.value = q;
        final gain = _optDouble(op, ['gain']);
        if (gain != null) filter.gain.value = gain;
        final detune = _optDouble(op, ['detune']);
        if (detune != null) filter.detune.value = detune;
        node = filter;
        break;
      case 'stereopanner':
      case 'panner':
      case 'stereoppannernode':
        final panner = context.createStereoPanner();
        final pan = _optDouble(op, ['pan']);
        if (pan != null) panner.pan.value = pan;
        node = panner;
        break;
      case 'channelsplitter':
      case 'splitter':
      case 'channelsplitternode':
        node = context.createChannelSplitter(
            (_optDouble(op, ['numberOfOutputs', 'outputs', 'count']) ?? 6)
                .toInt());
        break;
      case 'channelmerger':
      case 'merger':
      case 'channelmergernode':
        node = context.createChannelMerger(
            (_optDouble(op, ['numberOfInputs', 'inputs', 'count']) ?? 6)
                .toInt());
        break;
      case 'constantsource':
      case 'constant':
      case 'constantsourcenode':
        final constant = context.createConstantSource();
        final offset = _optDouble(op, ['offset']);
        if (offset != null) constant.offset.value = offset;
        node = constant;
        break;
      case 'waveshaper':
      case 'waveshapernode':
        final shaper = context.createWaveShaper();
        final curve = _field(op, ['curve']);
        if (curve is List) {
          shaper.curve = Float32List.fromList(
              curve.map((e) => (e as num).toDouble()).toList());
        }
        final oversample = _field(op, ['oversample']);
        if (oversample is String) shaper.oversample = oversample;
        node = shaper;
        break;
      case 'dynamicscompressor':
      case 'compressor':
      case 'dynamicscompressornode':
        final comp = context.createDynamicsCompressor();
        final threshold = _optDouble(op, ['threshold']);
        if (threshold != null) comp.threshold.value = threshold;
        final knee = _optDouble(op, ['knee']);
        if (knee != null) comp.knee.value = knee;
        final ratio = _optDouble(op, ['ratio']);
        if (ratio != null) comp.ratio.value = ratio;
        final attack = _optDouble(op, ['attack']);
        if (attack != null) comp.attack.value = attack;
        final release = _optDouble(op, ['release']);
        if (release != null) comp.release.value = release;
        node = comp;
        break;
      case 'analyser':
      case 'analysernode':
        final analyser = context.createAnalyser();
        _applyAnalyserConfig(analyser, op);
        node = analyser;
        break;
      case 'buffersource':
      case 'audiobuffersource':
      case 'audiobuffersourcenode':
        final source = context.createBufferSource();
        final loop = _field(op, ['loop']);
        if (loop is bool) source.loop = loop;
        final loopStart = _optDouble(op, ['loopStart']);
        if (loopStart != null) source.loopStart = loopStart;
        final loopEnd = _optDouble(op, ['loopEnd']);
        if (loopEnd != null) source.loopEnd = loopEnd;
        final rate = _optDouble(op, ['playbackRate', 'rate']);
        if (rate != null) source.playbackRate.value = rate;
        final detune = _optDouble(op, ['detune']);
        if (detune != null) source.detune.value = detune;
        final bufferSpec = _field(op, ['buffer']);
        if (bufferSpec is Map) {
          _assignBuffer(source, Map<String, dynamic>.from(bufferSpec));
        }
        node = source;
        break;
      default:
        throw WebAudioOpException('unknown nodeType "$kindRaw"');
    }
    nodes[id] = node;
  }

  void _applyAnalyserConfig(AnalyserNode analyser, Map<String, dynamic> op) {
    final fftSize = _optDouble(op, ['fftSize']);
    if (fftSize != null) analyser.fftSize = fftSize.toInt();
    final minDb = _optDouble(op, ['minDecibels']);
    if (minDb != null) analyser.minDecibels = minDb;
    final maxDb = _optDouble(op, ['maxDecibels']);
    if (maxDb != null) analyser.maxDecibels = maxDb;
    final smoothing = _optDouble(op, ['smoothingTimeConstant', 'smoothing']);
    if (smoothing != null) analyser.smoothingTimeConstant = smoothing;
  }

  AudioParam _paramFor(AudioNode node, String rawName) {
    final name = rawName.trim();
    final lower = name.toLowerCase();
    if (node is OscillatorNode) {
      if (lower == 'frequency' || lower == 'freq') return node.frequency;
      if (lower == 'detune') return node.detune;
    }
    if (node is GainNode) {
      if (lower == 'gain') return node.gain;
    }
    if (node is DelayNode) {
      if (lower == 'delaytime' || lower == 'delay') return node.delayTime;
    }
    if (node is BiquadFilterNode) {
      if (lower == 'frequency' || lower == 'freq') return node.frequency;
      if (lower == 'q' || lower == 'resonance') return node.q;
      if (lower == 'gain') return node.gain;
      if (lower == 'detune') return node.detune;
    }
    if (node is StereoPannerNode) {
      if (lower == 'pan') return node.pan;
    }
    if (node is ConstantSourceNode) {
      if (lower == 'offset') return node.offset;
    }
    if (node is AudioBufferSourceNode) {
      if (lower == 'playbackrate' || lower == 'rate') {
        return node.playbackRate;
      }
      if (lower == 'detune') return node.detune;
    }
    if (node is DynamicsCompressorNode) {
      if (lower == 'threshold') return node.threshold;
      if (lower == 'knee') return node.knee;
      if (lower == 'ratio') return node.ratio;
      if (lower == 'attack') return node.attack;
      if (lower == 'release') return node.release;
    }
    throw WebAudioOpException(
        'node ${node.runtimeType} has no automatable param "$rawName"');
  }

  void _setParam(Map<String, dynamic> op) {
    final node = _lookup(op['node'] ?? op['id'], 'node');
    final paramName = _field(op, ['param', 'name']);
    if (paramName is! String) {
      throw WebAudioOpException('setParam requires a param name');
    }
    final param = _paramFor(node, paramName);
    final method = _field(op, ['method', 'mode']);
    if (method != null) {
      _applyAutomation(param, op, method as String);
      return;
    }
    if (op.containsKey('when') || op.containsKey('time')) {
      final time = _reqDouble(op, ['time', 'when']);
      final value = _reqDouble(op, ['value']);
      param.setValueAtTime(value, time);
    } else if (_field(op, ['target']) != null) {
      final target = _reqDouble(op, ['target']);
      final start = _optDouble(op, ['startTime', 'time', 'when']) ?? 0.0;
      final tc = _reqDouble(op, ['timeConstant']);
      param.setTargetAtTime(target, start, tc);
    } else {
      final value = _reqDouble(op, ['value']);
      param.value = value;
    }
  }

  void _automate(Map<String, dynamic> op) {
    final node = _lookup(op['node'] ?? op['id'], 'node');
    final paramName = _field(op, ['param', 'name']);
    if (paramName is! String) {
      throw WebAudioOpException('automate requires a param name');
    }
    final param = _paramFor(node, paramName);
    final method = _field(op, ['method', 'mode']);
    if (method is! String) {
      throw WebAudioOpException('automate requires a method');
    }
    _applyAutomation(param, op, method);
  }

  void _applyAutomation(
      AudioParam param, Map<String, dynamic> op, String method) {
    switch (method) {
      case 'setValueAtTime':
        final value = _reqDouble(op, ['value']);
        final time = _reqDouble(op, ['time', 'startTime', 'when']);
        param.setValueAtTime(value, time);
        break;
      case 'linearRampToValueAtTime':
        final value = _reqDouble(op, ['value']);
        final time = _reqDouble(op, ['time', 'endTime', 'when']);
        param.linearRampToValueAtTime(value, time);
        break;
      case 'exponentialRampToValueAtTime':
        final value = _reqDouble(op, ['value']);
        final time = _reqDouble(op, ['time', 'endTime', 'when']);
        param.exponentialRampToValueAtTime(value, time);
        break;
      case 'setTargetAtTime':
        final target =
            _optDouble(op, ['target']) ?? _reqDouble(op, ['value']);
        final time =
            _optDouble(op, ['startTime', 'time', 'when']) ?? 0.0;
        final tc = _reqDouble(op, ['timeConstant']);
        param.setTargetAtTime(target, time, tc);
        break;
      case 'cancelScheduledValues':
        final time = _reqDouble(op, ['time', 'cancelTime', 'when']);
        param.cancelScheduledValues(time);
        break;
      case 'cancelAndHoldAtTime':
        final time = _reqDouble(op, ['time', 'cancelTime', 'when']);
        param.cancelAndHoldAtTime(time);
        break;
      default:
        throw WebAudioOpException('unknown automation method "$method"');
    }
  }

  void _connect(Map<String, dynamic> op) {
    final source = _lookup(op['source'] ?? op['from'], 'source');
    final destination =
        _lookup(op['destination'] ?? op['to'] ?? op['dest'], 'destination');
    final output = (_optDouble(op, ['output', 'outputIndex']) ?? 0).toInt();
    final input = (_optDouble(op, ['input', 'inputIndex']) ?? 0).toInt();
    source.connect(destination, output: output, input: input);
  }

  void _disconnect(Map<String, dynamic> op) {
    final source = _lookup(op['source'] ?? op['node'], 'source');
    final destRef = op['destination'] ?? op['dest'];
    if (destRef == null || destRef == '') {
      source.disconnect();
    } else {
      source.disconnect(_lookup(destRef, 'destination'));
    }
  }

  void _start(Map<String, dynamic> op) {
    final node = _lookup(op['node'] ?? op['id'], 'node');
    final when = _optDouble(op, ['when', 'time']);
    if (node is OscillatorNode) {
      node.start(when);
    } else if (node is ConstantSourceNode) {
      node.start(when);
    } else if (node is AudioBufferSourceNode) {
      final offset = _optDouble(op, ['offset']);
      final duration = _optDouble(op, ['duration']);
      node.start(when, offset, duration);
    } else {
      throw WebAudioOpException(
          'node ${node.runtimeType} cannot be started');
    }
  }

  void _stop(Map<String, dynamic> op) {
    final node = _lookup(op['node'] ?? op['id'], 'node');
    final when = _optDouble(op, ['when', 'time']);
    if (node is OscillatorNode) {
      node.stop(when);
    } else if (node is ConstantSourceNode) {
      node.stop(when);
    } else if (node is AudioBufferSourceNode) {
      node.stop(when);
    } else {
      throw WebAudioOpException('node ${node.runtimeType} cannot be stopped');
    }
  }

  void _setBuffer(Map<String, dynamic> op) {
    final node = _lookup(op['node'] ?? op['id'], 'node');
    if (node is! AudioBufferSourceNode) {
      throw WebAudioOpException('setBuffer requires a bufferSource node');
    }
    final dynamic spec = op['buffer'] ?? op;
    if (spec is! Map) {
      throw WebAudioOpException('setBuffer requires a buffer object');
    }
    _assignBuffer(node, Map<String, dynamic>.from(spec));
  }

  void _assignBuffer(
      AudioBufferSourceNode source, Map<String, dynamic> spec) {
    PcmBuffer? buffer;
    final wavBase64 = spec['wavBase64'];
    final wavBytes = spec['wavBytes'];
    if (wavBase64 is String) {
      buffer = decodeWav(base64Decode(wavBase64));
    } else if (wavBytes is List) {
      buffer = decodeWav(
          Uint8List.fromList(wavBytes.map((e) => (e as num).toInt()).toList()));
    } else {
      final sampleRate =
          (_optDouble(spec, ['sampleRate']) ?? context.sampleRate).toInt();
      final channelsSpec = spec['channels'];
      if (channelsSpec is List && channelsSpec.isNotEmpty) {
        final channels = <Float32List>[
          for (final ch in channelsSpec)
            Float32List.fromList((ch as List)
                .map((e) => (e as num).toDouble())
                .toList()),
        ];
        buffer = PcmBuffer.fromPlanar(channels, sampleRate);
      } else if (spec['interleaved'] is List) {
        final interleaved = (spec['interleaved'] as List)
            .map((e) => (e as num).toDouble())
            .toList();
        final channels =
            (_optDouble(spec, ['channelCount', 'channels']) ?? 1).toInt();
        final planar = List<Float32List>.generate(
            channels, (_) => Float32List(interleaved.length ~/ channels));
        for (var f = 0; f < planar.first.length; f++) {
          for (var c = 0; c < channels; c++) {
            planar[c][f] = interleaved[f * channels + c];
          }
        }
        buffer = PcmBuffer.fromPlanar(planar, sampleRate);
      }
    }
    if (buffer == null) {
      throw WebAudioOpException(
          'buffer must provide wavBase64, wavBytes, channels or interleaved');
    }
    source.buffer = buffer;
  }

  void _setCurve(Map<String, dynamic> op) {
    final node = _lookup(op['node'] ?? op['id'], 'node');
    if (node is! WaveShaperNode) {
      throw WebAudioOpException('setCurve requires a waveShaper node');
    }
    final curve = op['curve'];
    if (curve is! List) {
      throw WebAudioOpException('setCurve requires a curve array');
    }
    node.curve = Float32List.fromList(
        curve.map((e) => (e as num).toDouble()).toList());
  }

  void _configureAnalyser(Map<String, dynamic> op) {
    final node = _lookup(op['node'] ?? op['id'], 'node');
    if (node is! AnalyserNode) {
      throw WebAudioOpException('configureAnalyser requires an analyser node');
    }
    _applyAnalyserConfig(node, op);
  }
}

// ---------------------------------------------------------------------------
// Jobs and results
// ---------------------------------------------------------------------------

/// Declarative offline render job produced by the JS WebAudio shim.
class WebAudioJob {
  const WebAudioJob({
    required this.id,
    required this.operations,
    required this.frames,
    this.sampleRate = 44100,
    this.channelCount = 2,
    this.format = WavSampleFormat.pcm16,
    this.clip = true,
    this.maxFrames,
    this.encodeWav = true,
    this.play = false,
    this.analyserRequests = const <Map<String, dynamic>>[],
  });

  final String id;
  final List<Map<String, dynamic>> operations;
  final int frames;
  final int sampleRate;
  final int channelCount;
  final WavSampleFormat format;
  final bool clip;
  final int? maxFrames;
  final bool encodeWav;

  /// When true, the controller plays the rendered buffer through the optional
  /// [FfmpegAudioOutput] backend after rendering (if available).
  final bool play;

  /// Post-render analyser queries: `{node: id, kind: frequency|byteFrequency|
  /// time|byteTime, length?: int}`.
  final List<Map<String, dynamic>> analyserRequests;

  factory WebAudioJob.fromJson(Map<String, dynamic> json) {
    final rawOps = json['operations'] ?? json['ops'] ?? const <dynamic>[];
    if (rawOps is! List) {
      throw WebAudioOpException('job operations must be a list');
    }
    final operations = <Map<String, dynamic>>[];
    for (final op in rawOps) {
      if (op is! Map) {
        throw WebAudioOpException('each operation must be an object');
      }
      operations.add(Map<String, dynamic>.from(op));
    }
    final rawAnalysis =
        json['analyserRequests'] ?? json['analysers'] ?? const <dynamic>[];
    final analyserRequests = <Map<String, dynamic>>[];
    if (rawAnalysis is List) {
      for (final req in rawAnalysis) {
        if (req is Map) {
          analyserRequests.add(Map<String, dynamic>.from(req));
        }
      }
    }
    final id = (json['jobId'] ?? json['id'] ?? '').toString();
    final framesRaw = json['frames'] ?? json['length'];
    if (framesRaw is! num) {
      throw WebAudioOpException('job requires numeric frames/length');
    }
    final formatRaw = json['format'];
    return WebAudioJob(
      id: id.isEmpty ? 'job-${DateTime.now().microsecondsSinceEpoch}' : id,
      operations: operations,
      frames: framesRaw.toInt(),
      sampleRate: (json['sampleRate'] as num?)?.toInt() ?? 44100,
      channelCount:
          ((json['channelCount'] ?? json['channels']) as num?)?.toInt() ?? 2,
      format: formatRaw is String
          ? parseWavSampleFormat(formatRaw)
          : (formatRaw is WavSampleFormat
              ? formatRaw
              : WavSampleFormat.pcm16),
      clip: json['clip'] is bool ? json['clip'] as bool : true,
      maxFrames: (json['maxFrames'] as num?)?.toInt(),
      encodeWav: json['encodeWav'] is bool
          ? json['encodeWav'] as bool
          : (json['wav'] is bool ? json['wav'] as bool : true),
      play: json['play'] is bool ? json['play'] as bool : false,
      analyserRequests: analyserRequests,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'jobId': id,
        'operations': operations,
        'frames': frames,
        'sampleRate': sampleRate,
        'channelCount': channelCount,
        'format': format.name,
        'clip': clip,
        if (maxFrames != null) 'maxFrames': maxFrames,
        'encodeWav': encodeWav,
        'play': play,
        if (analyserRequests.isNotEmpty) 'analyserRequests': analyserRequests,
      };
}

/// Result of executing one [WebAudioJob].
class WebAudioJobResult {
  const WebAudioJobResult({
    required this.jobId,
    required this.ok,
    this.error,
    this.cancelled = false,
    this.pcm,
    this.wavBytes,
    this.sampleRate,
    this.channelCount,
    this.frames,
    this.durationSeconds,
    this.analysers,
    this.playback,
  });

  final String jobId;
  final bool ok;
  final String? error;
  final bool cancelled;

  bool get isCancelled => cancelled;
  final PcmBuffer? pcm;
  final Uint8List? wavBytes;
  final int? sampleRate;
  final int? channelCount;
  final int? frames;
  final double? durationSeconds;

  /// Map of analyser node id -> `{kind, data: List<num>}`.
  final Map<String, dynamic>? analysers;
  final PlaybackResult? playback;

  WebAudioJobResult withPlayback(PlaybackResult? value) => WebAudioJobResult(
        jobId: jobId,
        ok: ok,
        error: error,
        cancelled: cancelled,
        pcm: pcm,
        wavBytes: wavBytes,
        sampleRate: sampleRate,
        channelCount: channelCount,
        frames: frames,
        durationSeconds: durationSeconds,
        analysers: analysers,
        playback: value,
      );

  WebAudioJobResult asCancelled() => WebAudioJobResult(
        jobId: jobId,
        ok: false,
        error: error ?? 'cancelled',
        cancelled: true,
      );

  Map<String, dynamic> toJson({
    bool includeWavBase64 = true,
    bool includePcmInterleaved = false,
    int maxWavBase64Bytes = 16 * 1024 * 1024,
  }) {
    final map = <String, dynamic>{
      'type': 'webaudio.result',
      'jobId': jobId,
      'ok': ok,
      if (error != null) 'error': error,
      if (cancelled) 'cancelled': true,
      if (sampleRate != null) 'sampleRate': sampleRate,
      if (channelCount != null) 'channelCount': channelCount,
      if (frames != null) 'frames': frames,
      if (durationSeconds != null) 'durationSeconds': durationSeconds,
      if (analysers != null) 'analysers': analysers,
      if (playback != null) 'playback': playback!.toJson(),
    };
    if (wavBytes != null) {
      map['wavBytesLength'] = wavBytes!.length;
      if (includeWavBase64 && wavBytes!.length <= maxWavBase64Bytes) {
        map['wavBase64'] = base64Encode(wavBytes!);
      }
    }
    if (includePcmInterleaved && pcm != null) {
      final interleaved = pcm!.toInterleavedFloat32();
      map['pcmInterleaved'] = interleaved.toList(growable: false);
    }
    return map;
  }
}

// ---------------------------------------------------------------------------
// Default job renderer
// ---------------------------------------------------------------------------

/// Renders a [WebAudioJob] offline and returns PCM, optional WAV bytes and
/// optional analyser data. Catches all errors into a failed result.
WebAudioJobResult renderWebAudioJob(WebAudioJob job) {
  try {
    final context = AudioContext(
      sampleRate: job.sampleRate,
      channelCount: job.channelCount,
      maxRenderFrames: job.maxFrames,
    );
    final interpreter = WebAudioOperationInterpreter(context);
    interpreter.applyAll(job.operations);
    final pcm = renderOffline(
      context,
      job.frames,
      clip: job.clip,
      maxFrames: job.maxFrames,
    );
    final wav = job.encodeWav ? encodeWav(pcm, format: job.format) : null;
    final analysers = <String, dynamic>{};
    for (final req in job.analyserRequests) {
      final nodeId = req['node'] as String? ?? '';
      final node = interpreter.nodes[nodeId];
      if (node is! AnalyserNode) continue;
      final kind = (req['kind'] ?? 'frequency').toString();
      final length = (req['length'] as num?)?.toInt();
      switch (kind) {
        case 'frequency':
          final data = Float32List(length ?? node.frequencyBinCount);
          node.getFloatFrequencyData(data);
          analysers[nodeId] = {
            'kind': kind,
            'data': data.toList(growable: false),
          };
          break;
        case 'byteFrequency':
          final data = Uint8List(length ?? node.frequencyBinCount);
          node.getByteFrequencyData(data);
          analysers[nodeId] = {
            'kind': kind,
            'data': data.toList(growable: false),
          };
          break;
        case 'time':
          final data = Float32List(length ?? node.fftSize);
          node.getFloatTimeDomainData(data);
          analysers[nodeId] = {
            'kind': kind,
            'data': data.toList(growable: false),
          };
          break;
        case 'byteTime':
          final data = Uint8List(length ?? node.fftSize);
          node.getByteTimeDomainData(data);
          analysers[nodeId] = {
            'kind': kind,
            'data': data.toList(growable: false),
          };
          break;
        default:
          throw WebAudioOpException('unknown analyser kind "$kind"');
      }
    }
    return WebAudioJobResult(
      jobId: job.id,
      ok: true,
      pcm: pcm,
      wavBytes: wav,
      sampleRate: pcm.sampleRate,
      channelCount: pcm.channelCount,
      frames: pcm.frameCount,
      durationSeconds: pcm.durationSeconds,
      analysers: analysers.isEmpty ? null : analysers,
    );
  } catch (e) {
    return WebAudioJobResult(jobId: job.id, ok: false, error: e.toString());
  }
}

/// Injectable renderer callback used by [WebAudioBridgeController].
typedef WebAudioRenderFunction = WebAudioJobResult Function(WebAudioJob job);

/// Injectable message callback (e.g. posts JSON to a JS bridge).
typedef WebAudioMessageCallback = void Function(Map<String, dynamic> message);

// ---------------------------------------------------------------------------
// Queue / callback controller
// ---------------------------------------------------------------------------

class _QueuedJob {
  _QueuedJob({
    required this.job,
    required this.completer,
    required this.callback,
  });

  final WebAudioJob job;
  final Completer<WebAudioJobResult> completer;
  final WebAudioMessageCallback? callback;
  bool cancelled = false;
}

/// Busy-state asynchronous controller for WebAudio render jobs.
///
/// Jobs are rendered sequentially in submission order, off the caller's
/// synchronous flow (each job is scheduled on a microtask/event-loop turn).
/// Results are delivered both as the returned [Future] and through the
/// injectable [onMessage] callback (or per-job callback) as JSON-ready maps.
///
/// [handleMessage] accepts decoded JS bridge messages:
/// * `{type: 'webaudio.render'|'webaudio.job', jobId?, job?: {...}, ...jobFields}`
/// * `{type: 'webaudio.cancel', jobId}`
/// * `{type: 'webaudio.probe', id?}`
class WebAudioBridgeController {
  WebAudioBridgeController({
    WebAudioRenderFunction? renderer,
    this.onMessage,
    this.onError,
    this.maxQueueLength = 32,
    this.maxWavBase64Bytes = 16 * 1024 * 1024,
    FfmpegAudioOutput? audioOutput,
    AlsaAudioOutput? nativeAudioOutput,
    PulseAudioOutput? pulseAudioOutput,
    this.preferNativePlayback = true,
  })  : _renderer = renderer ?? renderWebAudioJob,
        _audioOutput = audioOutput ?? FfmpegAudioOutput(),
        _nativeAudioOutput = nativeAudioOutput,
        _pulseAudioOutput = pulseAudioOutput;

  final WebAudioRenderFunction _renderer;
  final FfmpegAudioOutput _audioOutput;

  /// Optional direct native backend (ALSA) used for `job.play` before falling
  /// back to [FfmpegAudioOutput]. Null preserves the FFmpeg-only behavior.
  final AlsaAudioOutput? _nativeAudioOutput;

  /// Optional native PulseAudio backend. When both Pulse and ALSA are set,
  /// Pulse is preferred and ALSA is the first fallback, followed by FFmpeg.
  final PulseAudioOutput? _pulseAudioOutput;

  /// When true and a native backend is set, rendered jobs try native playback
  /// first (Pulse, then ALSA) and fall back to ffplay on failure/unavailability.
  final bool preferNativePlayback;

  /// Global callback invoked for every result / error / probe response.
  WebAudioMessageCallback? onMessage;

  /// Optional error hook for thrown callback errors or internal failures.
  void Function(Object error, StackTrace stackTrace)? onError;

  final int maxQueueLength;
  final int maxWavBase64Bytes;

  final List<_QueuedJob> _pending = [];
  _QueuedJob? _active;
  final Map<String, WebAudioJobResult> _recentResults = {};
  final List<String> _recentOrder = [];
  int _completedCount = 0;
  int _failedCount = 0;
  int _cancelledCount = 0;
  bool _processing = false;
  bool _disposed = false;
  String? _activeJobId;

  static const int _maxRecentResults = 16;

  int get queueLength => _pending.length;
  bool get isProcessing => _processing;
  bool get isDisposed => _disposed;
  String? get activeJobId => _activeJobId;

  Map<String, dynamic> get stats => <String, dynamic>{
        'queued': _pending.length,
        'processing': _processing,
        'activeJobId': _activeJobId,
        'completed': _completedCount,
        'failed': _failedCount,
        'cancelled': _cancelledCount,
        'recentResults': _recentOrder.length,
      };

  WebAudioJobResult? lastResult(String jobId) => _recentResults[jobId];

  void _recordResult(WebAudioJobResult result) {
    _recentResults[result.jobId] = result;
    _recentOrder.remove(result.jobId);
    _recentOrder.add(result.jobId);
    while (_recentOrder.length > _maxRecentResults) {
      final evicted = _recentOrder.removeAt(0);
      _recentResults.remove(evicted);
    }
    if (result.ok) {
      _completedCount++;
    } else if (result.cancelled) {
      _cancelledCount++;
    } else {
      _failedCount++;
    }
  }

  void _invokeCallback(
      WebAudioMessageCallback? callback, Map<String, dynamic> message) {
    final target = callback ?? onMessage;
    if (target == null) return;
    try {
      target(message);
    } catch (e, st) {
      final err = onError;
      if (err != null) {
        try {
          err(e, st);
        } catch (_) {}
      }
    }
  }

  void _deliver(_QueuedJob item, WebAudioJobResult result) {
    _recordResult(result);
    item.completer.complete(result);
    final message = result.toJson(maxWavBase64Bytes: maxWavBase64Bytes);
    _invokeCallback(item.callback, message);
  }

  /// Submits a [WebAudioJob] or JS-style map to the render queue.
  ///
  /// The returned future always completes with a [WebAudioJobResult]; invalid
  /// jobs, full queues, disposed controllers and cancellations are reported as
  /// failed/cancelled results rather than thrown errors.
  Future<WebAudioJobResult> submitJob(
    Object job, {
    WebAudioMessageCallback? callback,
  }) {
    WebAudioJob parsed;
    String fallbackId;
    if (job is WebAudioJob) {
      parsed = job;
      fallbackId = parsed.id;
    } else if (job is Map) {
      final map = Map<String, dynamic>.from(job);
      fallbackId = (map['jobId'] ?? map['id'] ?? '').toString();
      try {
        parsed = WebAudioJob.fromJson(map);
      } catch (e) {
        final id = fallbackId.isEmpty ? 'invalid-job' : fallbackId;
        final result = WebAudioJobResult(
            jobId: id, ok: false, error: 'invalid job: $e');
        _recordResult(result);
        final message = result.toJson(maxWavBase64Bytes: maxWavBase64Bytes);
        _invokeCallback(callback, message);
        return Future<WebAudioJobResult>.value(result);
      }
    } else {
      final result = WebAudioJobResult(
          jobId: 'invalid-job',
          ok: false,
          error: 'job must be a WebAudioJob or map');
      _recordResult(result);
      final message = result.toJson(maxWavBase64Bytes: maxWavBase64Bytes);
      _invokeCallback(callback, message);
      return Future<WebAudioJobResult>.value(result);
    }
    if (_disposed) {
      final result = WebAudioJobResult(
          jobId: parsed.id, ok: false, error: 'controller disposed');
      _recordResult(result);
      _invokeCallback(
          callback, result.toJson(maxWavBase64Bytes: maxWavBase64Bytes));
      return Future<WebAudioJobResult>.value(result);
    }
    if (_pending.length >= maxQueueLength) {
      final result = WebAudioJobResult(
          jobId: parsed.id, ok: false, error: 'WebAudio queue is full');
      _recordResult(result);
      _invokeCallback(
          callback, result.toJson(maxWavBase64Bytes: maxWavBase64Bytes));
      return Future<WebAudioJobResult>.value(result);
    }
    final completer = Completer<WebAudioJobResult>();
    final item = _QueuedJob(job: parsed, completer: completer, callback: callback);
    _pending.add(item);
    _ensureProcessing();
    return completer.future;
  }

  void _ensureProcessing() {
    if (_processing || _disposed) return;
    _processing = true;
    // Schedule outside the current synchronous call so callers can attach
    // listeners and cancellation can race queued jobs.
    scheduleMicrotask(_drain);
  }

  Future<void> _drain() async {
    try {
      while (_pending.isNotEmpty && !_disposed) {
        final item = _pending.removeAt(0);
        if (item.cancelled) {
          _deliver(
            item,
            WebAudioJobResult(
                jobId: item.job.id, ok: false, error: 'cancelled', cancelled: true),
          );
          continue;
        }
        _active = item;
        _activeJobId = item.job.id;
        WebAudioJobResult result;
        try {
          // Yield first so cancellation requests and UI work can run.
          await Future<void>.delayed(Duration.zero);
          if (item.cancelled) {
            result = WebAudioJobResult(
                jobId: item.job.id, ok: false, error: 'cancelled', cancelled: true);
          } else {
            result = _renderer(item.job);
            if (item.cancelled) result = result.asCancelled();
          }
        } catch (e, st) {
          result = WebAudioJobResult(
              jobId: item.job.id, ok: false, error: 'renderer crashed: $e');
          final onErr = onError;
          if (onErr != null) {
            try {
              onErr(e, st);
            } catch (_) {}
          }
        }
        if (result.ok &&
            item.job.play &&
            !item.cancelled &&
            result.pcm != null) {
          try {
            final playback = await _playRenderedBuffer(
              result.pcm!,
              item.job.format,
            );
            result = result.withPlayback(playback);
          } catch (e) {
            result = result.withPlayback(PlaybackResult(
              status: PlaybackStatus.failed,
              message: 'playback error: $e',
            ));
          }
        }
        _active = null;
        _activeJobId = null;
        _deliver(item, result);
      }
    } finally {
      _processing = false;
      _active = null;
      _activeJobId = null;
      if (_pending.isNotEmpty && !_disposed) {
        _ensureProcessing();
      }
    }
  }

  /// Cancels a queued or active job by id. Returns true if a job was found.
  bool cancelJob(String jobId) {
    if (jobId.isEmpty) return false;
    var found = false;
    final matches = <_QueuedJob>[];
    for (final item in _pending) {
      if (item.job.id == jobId) matches.add(item);
    }
    for (final item in matches) {
      found = true;
      item.cancelled = true;
      _pending.remove(item);
      final result = WebAudioJobResult(
          jobId: item.job.id, ok: false, error: 'cancelled', cancelled: true);
      _deliver(item, result);
    }
    if (_active != null && _active!.job.id == jobId) {
      found = true;
      _active!.cancelled = true;
    }
    return found;
  }

  /// Cancels all queued jobs (and marks the active job cancelled).
  int cancelAll() {
    var count = 0;
    final items = List<_QueuedJob>.from(_pending);
    _pending.clear();
    for (final item in items) {
      item.cancelled = true;
      final result = WebAudioJobResult(
          jobId: item.job.id, ok: false, error: 'cancelled', cancelled: true);
      _deliver(item, result);
      count++;
    }
    if (_active != null) {
      _active!.cancelled = true;
      count++;
    }
    return count;
  }

  /// Plays rendered PCM through the configured native backend(s), falling
  /// back in order: PulseAudio (if configured), ALSA (if configured), then
  /// FFmpeg/ffplay.
  Future<PlaybackResult> _playRenderedBuffer(
    PcmBuffer pcm,
    WavSampleFormat format,
  ) async {
    final failures = <String>[];
    if (preferNativePlayback) {
      final pulse = _pulseAudioOutput;
      if (pulse != null) {
        final pulseResult = await pulse.playBuffer(pcm);
        if (pulseResult.status == PlaybackStatus.completed ||
            pulseResult.status == PlaybackStatus.cancelled) {
          return pulseResult;
        }
        failures.add('Pulse: ${pulseResult.message ?? pulseResult.status.name}');
      }
      final native = _nativeAudioOutput;
      if (native != null) {
        final nativeResult = await native.playBuffer(pcm);
        if (nativeResult.status == PlaybackStatus.completed ||
            nativeResult.status == PlaybackStatus.cancelled) {
          return nativeResult;
        }
        if (nativeResult.message != null) {
          failures.add('ALSA: ${nativeResult.message}');
        }
      }
    }
    final fallback = await _audioOutput.playBuffer(pcm, format: format);
    if (fallback.status == PlaybackStatus.unavailable &&
        failures.isNotEmpty) {
      return PlaybackResult(
        status: fallback.status,
        exitCode: fallback.exitCode,
        message: '${failures.join('; ')}; fallback: ${fallback.message}',
        filePath: fallback.filePath,
      );
    }
    return fallback;
  }

  /// Cancels active native or ffplay playback, if any.
  Future<void> cancelPlayback() async {
    final pulse = _pulseAudioOutput;
    if (pulse != null) {
      try {
        await pulse.cancel();
      } catch (_) {}
    }
    final native = _nativeAudioOutput;
    if (native != null) {
      try {
        await native.cancel();
      } catch (_) {}
    }
    await _audioOutput.cancel();
  }

  /// Probes the optional external/native audio backends. When a native
  /// backend is configured this includes ALSA/Pulse/PipeWire/FFmpeg
  /// capabilities; otherwise it returns the FFmpeg/ffplay probe map.
  Future<Map<String, dynamic>> probeAudioBackend() async {
    final native = _nativeAudioOutput;
    final pulse = _pulseAudioOutput;
    if (native != null || pulse != null) {
      final probe = await probeNativeAudioBackends(
        alsa: native,
        pulseOutput: pulse,
        ffmpeg: _audioOutput,
      );
      return probe.toJson();
    }
    final probe = await _audioOutput.probe();
    return probe.toJson();
  }

  /// Handles a decoded JS bridge envelope. Returns an immediate response map
  /// (e.g. accepted/cancelled) or null when the message is ignored.
  Map<String, dynamic>? handleMessage(
    Map<String, dynamic> message, {
    WebAudioMessageCallback? callback,
  }) {
    final type = (message['type'] ?? '').toString();
    switch (type) {
      case 'webaudio.cancel':
        final jobId = (message['jobId'] ?? message['id'] ?? '').toString();
        final cancelled = cancelJob(jobId);
        final response = <String, dynamic>{
          'type': 'webaudio.cancel',
          'jobId': jobId,
          'cancelled': cancelled,
        };
        _invokeCallback(callback, response);
        return response;
      case 'webaudio.cancelAll':
        final count = cancelAll();
        final response = <String, dynamic>{
          'type': 'webaudio.cancelAll',
          'cancelledCount': count,
        };
        _invokeCallback(callback, response);
        return response;
      case 'webaudio.cancelPlayback':
        cancelPlayback();
        final response = <String, dynamic>{
          'type': 'webaudio.cancelPlayback',
          'ok': true,
        };
        _invokeCallback(callback, response);
        return response;
      case 'webaudio.probe':
        final id = (message['id'] ?? message['jobId'])?.toString();
        scheduleMicrotask(() async {
          final probe = await probeAudioBackend();
          _invokeCallback(callback, <String, dynamic>{
            'type': 'webaudio.probe',
            if (id != null) 'id': id,
            'probe': probe,
          });
        });
        return <String, dynamic>{
          'type': 'webaudio.accepted',
          'kind': 'probe',
          if (id != null) 'id': id,
        };
      case 'webaudio.job':
      case 'webaudio.render':
        Map<String, dynamic> jobMap;
        final embedded = message['job'];
        if (embedded is Map) {
          jobMap = Map<String, dynamic>.from(embedded);
          if ((jobMap['jobId'] == null) &&
              (message['jobId'] ?? message['id']) != null) {
            jobMap['jobId'] = message['jobId'] ?? message['id'];
          }
        } else {
          jobMap = Map<String, dynamic>.from(message);
          jobMap.remove('type');
        }
        final jobId = (jobMap['jobId'] ?? jobMap['id'] ?? '').toString();
        submitJob(jobMap, callback: callback);
        return <String, dynamic>{
          'type': 'webaudio.accepted',
          'jobId': jobId,
        };
      default:
        return null;
    }
  }

  /// Cancels pending work, disposes the controller and cancels any active
  /// playback. Pending futures complete with cancelled results.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final items = List<_QueuedJob>.from(_pending);
    _pending.clear();
    for (final item in items) {
      item.cancelled = true;
      final result = WebAudioJobResult(
          jobId: item.job.id, ok: false, error: 'disposed', cancelled: true);
      _deliver(item, result);
    }
    if (_active != null) {
      _active!.cancelled = true;
    }
    final pulse = _pulseAudioOutput;
    if (pulse != null) {
      try {
        await pulse.close();
      } catch (_) {}
    }
    final native = _nativeAudioOutput;
    if (native != null) {
      try {
        await native.close();
      } catch (_) {}
    }
    await _audioOutput.dispose();
  }
}
