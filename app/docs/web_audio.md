# WebAudio Engine (Offline / Headless)

Pure-Dart WebAudio-style graph renderer, WAV/FFmpeg output helpers and a JS
bridge controller. Zero external pub packages; files live under
`app/lib/audio/` with tests in `app/test/web_audio_engine_test.dart`.

## Files

| File | Purpose |
| --- | --- |
| `lib/audio/pcm.dart` | `PcmBuffer` (planar float channels), interleaving, remixing/resampling, RIFF/WAVE encode/decode (`pcm16`, `pcm24`, `pcm32`, `float32`) |
| `lib/audio/audio_graph.dart` | `AudioContext`, `AudioParam` automation, node graph, FFT, `renderOffline` |
| `lib/audio/audio_output.dart` | WAV file read/write, optional ffmpeg/ffplay process probe/playback/cancel, shared capability model (`AudioDeviceCapability`, `AudioBackendUnavailable`, `AudioBackendProbe.native`/`.pulse`) |
| `lib/audio/pulse_protocol.dart` | Pure-Dart PulseAudio `protocol-native` wire codec: tagstruct reader/writer, 20-byte frame header, incremental frame decoder, command/error/sample-spec/channel-map/proplist constants |
| `lib/audio/pulse_output.dart` | Native PulseAudio playback over injectable/`dart:io` Unix sockets: cookie auth, handshake, playback stream (S16LE/FLOAT32LE), chunked writes, seek/flush/drain/delete, reconnect, honest probe |
| `lib/audio/alsa_output.dart` | Native Linux ALSA playback via dynamic `dart:ffi` (`libasound`), Pulse/PipeWire diagnostic probes, combined `probeNativeAudioBackends()` (optional native `PulseAudioOutput`) |
| `lib/audio/web_audio_bridge.dart` | Declarative operation interpreter, `WebAudioJob`/`WebAudioJobResult`, queue/callback controller (optional native Pulse/ALSA playback with FFmpeg fallback) |

## Audio graph (`audio_graph.dart`)

```dart
final ctx = AudioContext(sampleRate: 44100, channelCount: 2);
final osc = ctx.createOscillator();
final gain = ctx.createGain()..gain.value = 0.25;
osc.frequency.value = 440;
osc.connect(gain);
gain.connect(ctx.destination);
osc.start(0);
final pcm = renderOffline(ctx, 44100); // PcmBuffer, 44.1 kHz stereo
final wav = encodeWav(pcm, format: WavSampleFormat.pcm16);
```

* `renderOffline(context, frames, {clip = true, maxFrames})` renders in
  128-frame quanta and returns a `PcmBuffer`. Default `clip: true` hard-clips
  destination output to `[-1, 1]`; non-finite values become silence.
* Safety guard: `frames < 0` throws; `frames` above `maxFrames` (defaults to
  `context.maxRenderFrames`, itself 10 minutes at the context sample rate)
  throws `ArgumentError`. The guard applies before allocation.
* Rendering is deterministic: node runtime state (oscillator phase, delay
  rings, filter memory, analyser buffers, compressor envelope) is reset at the
  start of every `renderOffline` call, while scheduled `AudioParam` automation
  is preserved.
* Context lifecycle helpers: `resume()`, `suspend()`, `close()`, `state`,
  `currentTime`, `createBuffer(...)`.

### Nodes

| Node | Factory | Notes |
| --- | --- | --- |
| `AudioBufferSourceNode` | `createBufferSource()` | `buffer`, `loop`, `loopStart`, `loopEnd` (seconds), automated `playbackRate`/`detune`, `start(when, offset, duration)`, `stop(when)`; linearly interpolates fractional positions; handles buffer sample-rate conversion |
| `OscillatorNode` | `createOscillator()` | `sine`, `square`, `sawtooth`, `triangle`; automated `frequency` (default 440 Hz) and `detune`; `start(when)` / `stop(when)` |
| `ConstantSourceNode` | `createConstantSource()` | Automated `offset` (default 1); `start`/`stop` |
| `GainNode` | `createGain()` | Automated `gain` |
| `DelayNode` | `createDelay(maxDelayTime)` | Fractional delay line with automated `delayTime`, linear interpolation, zero initial state |
| `BiquadFilterNode` | `createBiquadFilter()` | RBJ cookbook `lowpass`, `highpass`, `bandpass`, `peaking`, `notch`, `lowshelf`, `highshelf`; automated `frequency`, `Q`, `gain` (dB), `detune` |
| `StereoPannerNode` | `createStereoPanner()` | Automated `pan` (-1..1); equal-power mono algorithm; WebAudio stereo algorithm when input has >1 channel |
| `ChannelSplitterNode` | `createChannelSplitter(n)` | `n` mono output ports (`connect(dest, output: i)`); supports 1..32 channels |
| `ChannelMergerNode` | `createChannelMerger(n)` | `n` mono inputs (`connect(dest, input: i)`); multi-channel sources are averaged to mono |
| `WaveShaperNode` | `createWaveShaper()` | `curve` (>=2 points, linearly interpolated for input in [-1,1]); `oversample` accepted but ignored |
| `DynamicsCompressorNode` | `createDynamicsCompressor()` | Simplified mono-linked feed-forward compressor with soft knee and attack/release smoothing; exposes `reduction` (dB) |
| `AnalyserNode` | `createAnalyser()` | Passthrough; `fftSize` (power of two 32..32768, default 2048), `minDecibels`, `maxDecibels`, `smoothingTimeConstant`; `getFloatTimeDomainData`, `getByteTimeDomainData`, `getFloatFrequencyData`, `getByteFrequencyData`, `frequencyBinCount` |
| `AudioDestinationNode` | `ctx.destination` | Final output; connect sources/effects here |

Every node supports `connect(destination, {output = 0, input = 0})` and
`disconnect([destination])`. Connecting nodes from different contexts throws.
Cycles are broken with silence (no feedback-loop processing delay).

Channel handling: most processing nodes render at `context.channelCount`
(mono sources are upmixed to stereo using WebAudio speaker rules from
`pcm.dart`). Splitter outputs and oscillator/constant/buffer-mono outputs are
mono; `StereoPannerNode` always outputs stereo.

### AudioParam automation

Supported methods (chainable, sample-accurate during render):

* `setValueAtTime(value, startTime)`
* `linearRampToValueAtTime(value, endTime)`
* `exponentialRampToValueAtTime(value, endTime)`
* `setTargetAtTime(target, startTime, timeConstant)`
* `cancelScheduledValues(cancelTime)` — removes events at/after the time
* `cancelAndHoldAtTime(cancelTime)` — removes later events, truncates a ramp
  crossing the cancel time and holds its value
* `valueAtTime(time)` — direct evaluation in seconds

Values are clamped to each parameter's `[minValue, maxValue]`.
Exponential ramps to/from zero or across a sign change fall back to linear
(never NaN). Events at equal times preserve insertion order. `setValueCurveAtTime`
is not implemented.

### Analyser / FFT

`fftRadix2(Float32List real, Float32List imag)` is exported as a general
in-place radix-2 FFT (power-of-two length, unnormalized). `AnalyserNode`
downmixes its input to mono, keeps a rolling ring of the last `fftSize`
samples, applies a Hann window and normalizes by window gain so a full-scale
sine peaks near 0 dBFS. Frequency smoothing is applied as
`smoothing * previous + (1 - smoothing) * current` in linear magnitude when new
data is analysed; set `smoothingTimeConstant = 0` for single-shot test
measurements. Time-domain data is the last `fftSize` samples in chronological
order (leading zeros before enough audio has been rendered).

## Audio output (`audio_output.dart`)

* `encodeWav` / `decodeWav` / `readWavInfo` in `pcm.dart` handle canonical WAV
  files (PCM 8/16/24/32-bit, IEEE float32, `WAVE_FORMAT_EXTENSIBLE`).
* `writeWavFile(path, buffer, {format})` and `readWavFile(path)` are convenience
  top-level helpers (create parent directories).
* `WavFileAudioOutput`: pure-Dart file writer/reader. `isAvailable == true`,
  `supportsRealTimePlayback == false`.
* `FfmpegAudioOutput`:
  * `probe()` runs `ffmpeg -version` and `ffplay -version` (injectable
    `processRunner`, timeout `probeTimeout` default 3 s) and returns
    `AudioBackendProbe` with per-tool availability, version/error, `canPlay`,
    `canTranscode`, `canWriteWav` and `deviceAvailabilityNote`. Never throws.
  * `writeWav(file, buffer, {format})` writes a WAV file.
  * `playFile(file)` spawns ffplay (`-nodisp -autoexit -loglevel error`) and
    awaits exit. Returns `PlaybackResult` with status `completed`, `cancelled`,
    `failed` or `unavailable`; never throws for missing tools.
  * `playBuffer(buffer, {format, tempFile})` writes a temp WAV, plays it and
    cleans up.
  * `cancel()` terminates the active process (`SIGTERM`, then `SIGKILL` after
    2 s); `dispose()` cancels and blocks further playback.

**Honesty about devices:** probing only proves whether the tools exist. A
successful `PlaybackStatus.completed` means ffplay exited with code 0; it does
not independently verify that a speaker/audio server (ALSA/PulseAudio/PipeWire)
produced sound. On headless hosts, expect `unavailable` from ffplay or a
non-zero exit and use WAV files instead.

## Linux native ALSA backend (`alsa_output.dart`)

`AlsaAudioOutput` streams interleaved PCM directly to a Linux ALSA PCM device
using dynamic `dart:ffi` bindings to `libasound.so.2` / `libasound.so`. It does
**not** need ALSA development headers, link-time libraries, or extra pub
packages; if the shared library or a required symbol is missing it throws
`AudioBackendUnavailable` (and `probe()` reports `available: false` instead of
throwing).

```dart
final alsa = AlsaAudioOutput();
final cap = await alsa.probe(); // never throws
print(cap.toJson()); // {backend: 'alsa', available, devices, reason, ...}
if (cap.available) {
  await alsa.open(
    AlsaPcmFormat.s16Le, // or float32Le
    48000,
    2,
    device: 'default',
    latencyUs: 200000,
    softResample: true,
  );
  await alsa.writeInt16(interleavedS16); // or writeFloat32 / writeBuffer(pcm)
  await alsa.drain(); // flush buffered audio, handle stays open
  await alsa.close();
}
// One-shot helper (never throws; returns PlaybackResult):
final result = await alsa.playBuffer(pcmBuffer);
```

* **FFI surface:** binds `snd_pcm_open`, `snd_pcm_set_params` (struct-free;
  `SND_PCM_FORMAT_S16_LE=2`, `FLOAT_LE=14`, `SND_PCM_ACCESS_RW_INTERLEAVED=3`),
  `snd_pcm_writei`, `snd_pcm_recover`, `snd_pcm_prepare`, `snd_pcm_drain`,
  `snd_pcm_drop`, `snd_pcm_close`, `snd_pcm_avail_update`, `snd_strerror`, and
  (when present) `snd_device_name_hint` / `snd_device_name_get_hint` /
  `snd_device_name_free_hint`. Native staging buffers use libc `malloc`/`free`
  resolved dynamically; the ALSA `null` sink is excluded from probe device
  lists.
* **Capability model:** `AudioDeviceCapability` has `backend: 'alsa'`,
  `available`, `devices`, `reason`, `directPlayback`, and `details`. `probe()`
  loads libasound, queries hints, then test-opens `default` (non-blocking) and
  closes it; it reports the actual `snd_strerror` reason when no sound card or
  `/dev/snd` permission is available.
* **State machine:** `AlsaOutputState.closed -> open -> draining -> open`;
  `cancel()` drops/closes and marks `cancelled`; unrecoverable errors mark
  `failed`; `close()` is idempotent and always releases the handle (optional
  `close(drain: true)`). `open()` throws `StateError` if already open.
* **Streaming/chunking:** `write()` accepts an interleaved `Int16List` (for
  `s16Le`) or `Float32List` (for `float32Le`), converts to little-endian bytes,
  writes in `chunkFrames` chunks (default `sampleRate / 50`, ~20 ms) and yields
  to the event loop between chunks to avoid UI jank. `snd_pcm_writei` itself is
  a blocking call bounded by one chunk; native handles are isolate-local, so
  run a complete open/write/drain sequence in a worker isolate for fully
  non-blocking playback.
* **Error recovery:** negative `snd_pcm_writei` / `drain` / `avail_update`
  results are passed to `snd_pcm_recover(pcm, err, silent: 1)` and retried;
  recovery is bounded (`maxConsecutiveRecoveries`, default 4; at most 5 zero-
  frame writes) before failing with `AlsaException` (includes `code`,
  `message`, optional `recoveryCode`/`recoveryMessage`).
* **`writeBuffer(PcmBuffer)`** resamples/remixes planar float PCM to the opened
  rate/channel count and converts to the opened sample format. `playBuffer()`
  wraps open/write/drain/close into a `PlaybackResult` (`completed`, `failed`,
  or `unavailable` for missing libasound).
* **PulseAudio / PipeWire probes:** `probePulseAudio()` runs `pactl info`, and
  `probePipeWire()` runs `pw-cli info` (both injectable `ProcessRunner`, 2 s
  default timeout). These are read-only diagnostic probes with
  `directPlayback: false`. Native PulseAudio playback is implemented separately
  in `pulse_output.dart` (`PulseAudioOutput`); PipeWire is supported only when
  its PulseAudio compatibility socket is available (same native protocol).
* **Combined factory:** `probeNativeAudioBackends({alsa, pulseOutput, ffmpeg, ...})`
  probes ALSA, PulseAudio (native `PulseAudioOutput.probe()` when `pulseOutput`
  is supplied, otherwise the `pactl info` diagnostic), PipeWire and
  `FfmpegAudioOutput.probe()` and returns `NativeAudioBackendProbe` with
  `alsa`, `pulse`, `pipewire`, `ffmpeg`, `selectedBackend`
  (`pulse` > `alsa` > `ffmpeg` > `wav`), `hasDirectNativeOutput`,
  `canPlayRealTime`, and `combinedFfmpegProbe` (an `AudioBackendProbe` with
  `native` attached as ALSA and `pulse` attached when native Pulse is direct).

## Native PulseAudio backend (`pulse_output.dart`)

`PulseAudioOutput` speaks PulseAudio's native protocol directly over a Unix
domain socket using only `dart:io`/`dart:typed_data` (zero external packages,
no `libpulse` FFI). The codec lives in `pulse_protocol.dart`.

```dart
final pulse = PulseAudioOutput(); // PULSE_SERVER / XDG_RUNTIME_DIR
final cap = await pulse.probe(); // never throws; honest capability map
if (cap.available) {
  final playback = await pulse.playBuffer(pcmBuffer); // one-shot
  // or stream manually:
  await pulse.open(
    sampleRate: 48000,
    channels: 2,
    format: PulseSampleFormat.float32Le,
  );
  await pulse.writeFloat32(interleavedFloat);
  await pulse.seek(0, mode: PulseSeekMode.absolute); // applied to next write
  await pulse.flush();
  await pulse.drain();
  await pulse.deletePlaybackStream();
  await pulse.close();
}
```

* **Socket path:** `resolvePulseServerPath()` checks `PULSE_SERVER`
  (`unix:/path`, `{unix:/path}`, or an absolute Unix path; non-Unix
  specifications such as `tcp:` are reported as unavailable), then
  `$XDG_RUNTIME_DIR/pulse/native`, then `/run/user/<uid>/pulse/native`.
  `serverPath` or a custom `PulseSocketTransport` factory can be injected for
  tests/alternate paths. `UnixSocketPulseTransport` uses `dart:io` `Socket`
  (`InternetAddressType.unix`).
* **Auth cookie:** `loadPulseCookie()` reads `PULSE_COOKIE`, then
  `$XDG_CONFIG_HOME/pulse/cookie`, then `$HOME/.config/pulse/cookie` (with
  `~/.pulse-cookie` fallback), normalizing to 256 bytes. A missing/unreadable
  cookie sends 256 zero bytes (peer-UID credentials may still authorize);
  `cookie:` overrides the bytes verbatim.
* **Handshake:** sends `AUTH` with protocol version 32 and the cookie (no
  SHM/memfd flags), parses the server protocol version, then sends
  `SET_CLIENT_NAME` (proplist for protocol >= 13, client string otherwise) and
  records the client index.
* **Playback stream:** `CREATE_PLAYBACK_STREAM` with `S16LE` (protocol value
  3) or `FLOAT32LE` (5), default channel map for 1..8 channels, volume
  `PA_VOLUME_NORM`, default sink (`sink_index = 0xffffffff`, optional
  `sinkName`), `media.name`/`application.name` proplist and zero alternative
  formats. The server reply yields the pstream channel, stream index, buffer
  metrics, negotiated sample spec/channel map, sink name and latency. Request
  parsing tolerates shorter reply tails from minimal test doubles.
* **Streaming:** `writeBytes`/`writeInt16`/`writeFloat32`/`writeBuffer`
  validate frame alignment, resample/remix planar `PcmBuffer`s, and send
  memblock frames in `chunkFrames` chunks (default `rate / 50`, ~20 ms),
  yielding between chunks. `seek(offset, mode)` is buffered and attached to
  the first chunk of the next write (PulseAudio carries seek mode/offset in the
  memblock frame header; there is no separate SEEK command). `flush()` sends
  `FLUSH_PLAYBACK_STREAM`, `drain()` waits asynchronously for
  `DRAIN_PLAYBACK_STREAM`, `deletePlaybackStream()` sends
  `DELETE_PLAYBACK_STREAM`, and `close()`/`dispose()` delete the stream and
  drop the socket. **`close()` never sends `PA_COMMAND_EXIT`** (which would ask
  the PulseAudio server core to shut down).
* **Errors/cancel/reconnect:** server ERROR replies become
  `PulseAudioException` with the PulseAudio error code/name; malformed,
  truncated, zero-length or oversized (> 16 MiB) frames fail the connection
  safely through `PulseFrameDecoder`/`PulseProtocolException` without crashing.
  `cancel()` aborts a pending write/drain (`PulseAudioCancelled`) and sends a
  best-effort flush. `reconnect({maxAttempts, retryDelay, reopenStream})`
  reconnects and recreates a stream with the previous format/rate/channels;
  `playBuffer()` maps outcomes to `PlaybackResult` (`completed`, `cancelled`,
  `failed`, `unavailable` for unreachable/missing sockets) and never throws.
* **Probe honesty:** `probe()` performs only the native handshake on a
  temporary connection; `directPlayback: true` means the server accepted the
  protocol connection, not that a playback stream was started or that speakers
  emit sound. Missing sockets/unsupported `PULSE_SERVER` report
  `available: false` with the actual reason/path.

### Permissions and environment

* The user running the browser needs access to `/dev/snd/*` (normally membership
  in the `audio` group: `usermod -aG audio "$USER"`, then log out/in) and a
  working ALSA configuration (kernel sound driver or ALSA `plug`/Pulse/PipeWire
  PCM plugin).
* In restricted containers/PRoot without `/dev/snd` access, libasound may load
  but `snd_pcm_open("default")` fails with errors such as
  `No such file or directory (-2)` or `Permission denied (-13)`. The probe
  reports `available: false` with that reason instead of pretending playback
  succeeded; use WAV output or FFmpeg fallback on such hosts.
* On a host with PulseAudio/PipeWire running, ALSA's `default` device usually
  routes through the distribution's ALSA plugins (e.g. `pipewire-alsa` or
  `pulseaudio` plugin), so direct protocol support is not required.

### WebAudio bridge integration

`WebAudioBridgeController` accepts optional `pulseAudioOutput:
PulseAudioOutput`, `nativeAudioOutput: AlsaAudioOutput` and
`preferNativePlayback` (default true). When set and a job has `play: true`,
the rendered `PcmBuffer` tries native backends in order: **PulseAudio first,
then ALSA**, then falls back to `FfmpegAudioOutput.playBuffer` (ffplay). If
ffplay is also unavailable, the result message records the Pulse/ALSA failure
details. `probeAudioBackend()` returns the combined native probe map
(`selectedBackend` prefers `pulse` > `alsa` > `ffmpeg` > `wav`) when either
native backend is configured, otherwise the existing FFmpeg/ffplay probe map.
`cancelPlayback()` cancels Pulse, ALSA and ffplay playback; `dispose()` closes
Pulse and ALSA handles. Default construction (no native backends) keeps the
FFmpeg-only behavior.

## JS WebAudio bridge (`web_audio_bridge.dart`)

`WebAudioOperationInterpreter` applies declarative maps to an `AudioContext`:

| Op `type` | Fields |
| --- | --- |
| `createNode` | `id`, `nodeType` (`oscillator`, `gain`, `delay`, `biquad`, `stereoPanner`, `channelSplitter`, `channelMerger`, `constantSource`, `waveShaper`, `dynamicsCompressor`, `analyser`, `bufferSource`), plus node-specific params (`frequency`, `detune`, `gain`, `delayTime`, `maxDelayTime`, `filterType`/`mode`, `Q`, `pan`, `offset`, `curve`, `oversample`, `threshold`, `knee`, `ratio`, `attack`, `release`, `fftSize`, `minDecibels`, `maxDecibels`, `smoothingTimeConstant`, `loop`, `loopStart`, `loopEnd`, `playbackRate`, `buffer`, waveform via `waveType`/`waveform`/`oscillatorType`). `params: {...}` is also accepted as a nested bag. |
| `setParam` | `node`, `param`, `value`; optional `when`/`time` (schedules `setValueAtTime`), optional `method` (automation), or `target`+`timeConstant` |
| `automate` | `node`, `param`, `method` (`setValueAtTime`, `linearRampToValueAtTime`, `exponentialRampToValueAtTime`, `setTargetAtTime`, `cancelScheduledValues`, `cancelAndHoldAtTime`), `value`/`target`, `time`/`startTime`/`endTime`, `timeConstant` |
| `connect` | `source`, `destination`, `output?`, `input?` |
| `disconnect` | `source`, optional `destination` |
| `start` / `stop` | `node`, `when?`; `start` on buffer sources also takes `offset?`, `duration?` |
| `setBuffer` | `node` (buffer source), `buffer: {wavBase64}` / `{wavBytes}` / `{channels: [[...]], sampleRate}` / `{interleaved: [...], channelCount, sampleRate}` |
| `setCurve` | `node` (wave shaper), `curve: [...]` |
| `configureAnalyser` | `node` (analyser), optional `fftSize`, `minDecibels`, `maxDecibels`, `smoothingTimeConstant` |

The destination node id is `destination` (or `context.destination`).

`WebAudioJob` (or `WebAudioJob.fromJson(map)`):

* `id` / `jobId`, `operations` / `ops` (required list)
* `frames` / `length` (required), `sampleRate` (default 44100)
* `channelCount` / `channels` (default 2), `format` (default `pcm16`)
* `clip` (default true), `maxFrames`, `encodeWav` / `wav` (default true),
  `play` (default false; plays via `FfmpegAudioOutput` after render)
* `analyserRequests` / `analysers`: `[{node, kind: frequency|byteFrequency|time|byteTime, length?}]`

`renderWebAudioJob(job)` runs the interpreter, offline render and optional WAV
encoding/analyser queries, capturing errors into `WebAudioJobResult`
(`ok`, `error`, `cancelled`, `pcm`, `wavBytes`, `sampleRate`, `channelCount`,
`frames`, `durationSeconds`, `analysers`, `playback`).

`WebAudioBridgeController` is an injectable queue/callback controller:

* Constructor: `renderer` (defaults to `renderWebAudioJob`), `onMessage`,
  `onError`, `maxQueueLength` (default 32), `maxWavBase64Bytes`, `audioOutput`.
* `submitJob(jobOrMap, {callback})` queues sequentially and returns
  `Future<WebAudioJobResult>`; invalid/full/disposed jobs resolve as failed
  results instead of throwing.
* Results are also delivered to `onMessage` / per-job `callback` as JSON-ready
  maps (`type: 'webaudio.result'`, `jobId`, `ok`, `error`, `wavBase64` when
  enabled and under the size limit, `wavBytesLength`, analyser data, stats).
* `handleMessage(map)` handles envelope messages:
  * `{type: 'webaudio.render' | 'webaudio.job', jobId?, job?: {...}}` → returns
    `{type: 'webaudio.accepted', jobId}`
  * `{type: 'webaudio.cancel', jobId}` → cancels queued jobs immediately or
    flags the active job as cancelled; returns `{type: 'webaudio.cancel', jobId, cancelled}`
  * `{type: 'webaudio.cancelAll'}`, `{type: 'webaudio.cancelPlayback'}`
  * `{type: 'webaudio.probe', id?}` → asynchronously invokes callback with
    `{type: 'webaudio.probe', probe: {...}}`
* `cancelJob(id)`, `cancelAll()`, `cancelPlayback()`, `probeAudioBackend()`,
  `stats`, `lastResult(id)`, `queueLength`, `isProcessing`, `dispose()`.

No `engine.dart` changes are required: the host can feed decoded message maps
into `handleMessage`, or call `submitJob` directly, and forward callback maps
back to JS.

## Limitations

* Offline/block rendering only; no real-time device scheduling or audio clock.
  `currentTime` reports the last rendered duration. There is no AudioWorklet,
  ScriptProcessor, MediaStream, Convolver, IIR, PeriodicWave or
  `setValueCurveAtTime`.
* Oscillator waveforms are naive (not band-limited), so square/sawtooth can
  alias at high frequencies. `WaveShaperNode.oversample` is ignored.
* Biquad coefficients are recomputed once per 128-frame block (not per sample)
  from automation at the block start.
* The compressor is a simplified feed-forward peak compressor, not a
  bit-accurate emulation of the WebAudio spec; `reduction` is updated at the
  end of each block.
* Filter/compressor/analyser do not implement every WebAudio channel-count mode;
  processing nodes use `context.channelCount` and speaker up/downmixing.
* Feedback cycles are deliberately broken with silence rather than adding a
  block delay; analyser output is passthrough and its analysis is computed from
  the most recent `fftSize` mono samples with Hann windowing.
* `cancelScheduledValues` removes an entire ramp event once its end time is at
  or after the cancel time (standard timeline removal); `cancelAndHoldAtTime`
  preserves the ramp portion before the cancel time.
* ffplay playback depends on an external binary and working OS audio server;
  probing cannot guarantee audible output. Cancellation is process-kill based.
* Native audio playback is implemented only for Linux: ALSA via dynamic
  `libasound` FFI and PulseAudio via the native protocol over a Unix socket.
  There is no native Windows (WASAPI), macOS (CoreAudio), Android
  (AAudio/OpenSL ES) or iOS backend; those platforms rely on the FFmpeg/ffplay
  fallback.
* PulseAudio native output supports Unix sockets only (no `tcp:`/`ssl:` server
  specs), PCM S16LE/FLOAT32LE copied over the socket (no SHM/memfd/srbchannel),
  default sink (optional sink name) and 1..8 channels; it does not request
  server-side sample-rate conversion, does not implement flow-control/latency
  pacing (PCM frames are pushed and socket-flushed; server buffer metrics are
  returned but not used for throttling), and ignores server UNDERFLOW/REQUEST
  notifications. Drain waits up to 60 s by default; cancellation is cooperative
  between chunks. PipeWire works only through its PulseAudio compatibility
  socket; PipeWire's native protocol is not implemented. As with ALSA/ffplay,
  probing cannot prove audible output.
* ALSA `snd_pcm_writei` is called synchronously per chunk on the Dart isolate
  that calls `write()` (the event loop is yielded between chunks); there is no
  persistent background audio thread or async ring buffer.
* ALSA probe opens/closes the device with `SND_PCM_NONBLOCK`, which proves the
  device is openable but does not prove speakers emit sound or that the mixer
  is unmuted. Probing can still be affected by a blocking ALSA/Pulse plugin.
* Rendering a huge buffer allocates the full PCM output; use `maxFrames` to
  bound work.

## Tests

`app/test/pulse_audio_output_test.dart` covers (pure Dart, no PulseAudio
server needed):

* Tagstruct/header/wire codecs, split-chunk incremental decoding,
  malformed/truncated/oversized/zero-length frame rejection.
* `PULSE_SERVER`/`XDG_RUNTIME_DIR`/uid socket resolution, cookie path
  resolution and cookie normalization/fallback.
* Fake native server handshake (AUTH cookie override/file cookie,
  SET_CLIENT_NAME, CREATE_PLAYBACK_STREAM field validation), S16LE/FLOAT32LE
  chunked writes, pending seek/flush/drain/delete sequence, cancellation,
  server errors, malformed/oversized replies, reconnect and unavailable-socket
  `PlaybackResult` mapping.
* Honest `probe()` capability, `probeNativeAudioBackends()` selection and
  WebAudio bridge priority (Pulse > ALSA > FFmpeg) plus guarded live probe.

`app/test/alsa_audio_output_test.dart` covers (with injected fake ALSA
bindings, so no sound card is required):

* ALSA probe capability model (devices/open success, no sound card, missing
  library, hint failure, null-sink filtering) and `loadAlsaBindings` failure.
* Open/write/drain/close state machine, chunked S16_LE/Float32_LE streaming,
  PCM conversion/resample/remix via `writeBuffer`, format validation, partial
  writes, cancel (including mid-stream), error recovery, bounded retries,
  close cleanup and `playBuffer` result mapping.
* `probeNativeAudioBackends` selection/fallback across ALSA/Pulse/PipeWire/
  FFmpeg plus process-probe timeouts; WebAudio bridge native playback/fallback;
  guarded live ALSA probe.

`app/test/web_audio_engine_test.dart` covers:

* PCM/WAV roundtrips (`pcm16`, `pcm24`, `pcm32`, `float32`), malformed WAV
  errors, remix/resample.
* Oscillator waveforms/start-stop, gain, pan (static and automated), delay,
  biquad modes, splitter/merger, waveshaper, compressor.
* Automation: setValue, linear/exponential ramps, setTarget, cancelScheduled
  Values, cancelAndHold, clamping.
* Mixing, clipping, looping/rate/offset/stop, connect/disconnect, frame guards.
* Radix-2 FFT exact bin and `AnalyserNode` frequency/time-domain peak checks.
* WAV file write/read, injected ffmpeg/ffplay probes (available/missing),
  guarded live probe, unavailable playFile and real-process cancellation.
* Bridge operation interpreter, job rendering/callbacks/queue/cancel/errors.

Run:

```bash
cd app
/tmp/opencode/flutter_src/bin/cache/dart-sdk/bin/dart analyze lib/audio test/pulse_audio_output_test.dart test/alsa_audio_output_test.dart test/web_audio_engine_test.dart
../scripts/fl.sh test test/pulse_audio_output_test.dart test/alsa_audio_output_test.dart test/web_audio_engine_test.dart --no-pub
```

Set `WEBAUDIO_SKIP_LIVE_PROBE=1` to skip the guarded live host probes.
