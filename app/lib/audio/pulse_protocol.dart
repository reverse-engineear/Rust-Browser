// PulseAudio native protocol codec (pure Dart, no external packages).
//
// Wire format (PulseAudio `protocol-native`, see pulsecore/pstream.c and
// pulsecore/tagstruct.c):
//
//   * Every frame starts with a 20-byte big-endian descriptor:
//       u32 length      payload byte length (excluding this descriptor)
//       u32 channel     0xffffffff for context/control packets, stream channel
//                       for PCM memblocks
//       u32 offset_hi   high 32 bits of the 64-bit memblock offset
//       u32 offset_lo   low 32 bits of the 64-bit memblock offset
//       u32 flags       seek mode (low 8 bits) for memblocks, 0 for packets
//   * Control packet payloads are tagstructs. The first two tagged u32 values
//     are the command id and the request/reply tag; the rest is the
//     command-specific body. ERROR replies put a tagged u32 error code after
//     the tag.
//   * PCM memblock payloads are raw interleaved sample bytes.
//
// A tagstruct is a sequence of one-byte tags followed by big-endian payloads.
// Strings are NUL-terminated raw bytes (no length prefix), arbitrary data is
// tag 'x' + raw u32 length + bytes with no padding, and proplists are
// sequences of (string key, tagged u32 length, tagged arbitrary value)
// terminated by a null string tag ('N').

import 'dart:convert';
import 'dart:typed_data';

/// Maximum PulseAudio native frame size accepted by this implementation
/// (matches `FRAME_SIZE_MAX_ALLOW` in pstream.c: 16 MiB).
const int pulseMaxFrameSize = 16 * 1024 * 1024;

/// Protocol version advertised by this client. Version 32 gives modern
/// proplist/format-info fields while avoiding deprecated SHM/memfd flags
/// (this client always copies PCM over the socket).
const int pulseProtocolVersion = 32;

/// Mask for the protocol version bits in AUTH replies (top two bits carry
/// SHM/memfd flags in protocol >= 13).
const int pulseProtocolVersionMask = 0x3fffffff;

/// Invalid index / control packet channel marker.
const int pulseInvalidIndex = 0xffffffff;

/// Thrown when an incoming or outgoing PulseAudio wire structure is malformed,
/// truncated, oversized or otherwise violates the protocol.
class PulseProtocolException implements Exception {
  const PulseProtocolException(this.message);

  final String message;

  @override
  String toString() => 'PulseProtocolException: $message';
}

/// Tag bytes used by PulseAudio tagstructs.
class PulseTagType {
  static const int invalid = 0x00;
  static const int booleanFalse = 0x30; // '0'
  static const int booleanTrue = 0x31; // '1'
  static const int u8 = 0x42; // 'B'
  static const int u32 = 0x4c; // 'L'
  static const int u64 = 0x52; // 'R'
  static const int s64 = 0x72; // 'r'
  static const int stringNull = 0x4e; // 'N'
  static const int string = 0x74; // 't'
  static const int arbitrary = 0x78; // 'x'
  static const int timeval = 0x54; // 'T'
  static const int usec = 0x55; // 'U'
  static const int volume = 0x56; // 'V'
  static const int cvolume = 0x76; // 'v'
  static const int sampleSpec = 0x61; // 'a'
  static const int channelMap = 0x6d; // 'm'
  static const int proplist = 0x50; // 'P'
  static const int formatInfo = 0x66; // 'f'
}

/// PulseAudio native command ids (protocol-native / native-common.h).
class PulseCommand {
  static const int error = 0;
  static const int timeout = 1;
  static const int reply = 2;

  static const int createPlaybackStream = 3;
  static const int deletePlaybackStream = 4;
  static const int createRecordStream = 5;
  static const int deleteRecordStream = 6;
  static const int exit = 7;
  static const int auth = 8;
  static const int setClientName = 9;
  static const int lookupSink = 10;
  static const int lookupSource = 11;
  static const int drainPlaybackStream = 12;
  static const int stat = 13;
  static const int getPlaybackLatency = 14;
  static const int createUploadStream = 15;
  static const int deleteUploadStream = 16;
  static const int finishUploadStream = 17;
  static const int playSample = 18;
  static const int removeSample = 19;
  static const int getServerInfo = 20;
  static const int getSinkInfo = 21;
  static const int getSinkInfoList = 22;
  static const int getSourceInfo = 23;
  static const int getSourceInfoList = 24;
  static const int getModuleInfo = 25;
  static const int getModuleInfoList = 26;
  static const int getClientInfo = 27;
  static const int getClientInfoList = 28;
  static const int getSinkInputInfo = 29;
  static const int getSinkInputInfoList = 30;
  static const int getSourceOutputInfo = 31;
  static const int getSourceOutputInfoList = 32;
  static const int getSampleInfo = 33;
  static const int getSampleInfoList = 34;
  static const int subscribe = 35;
  static const int setSinkVolume = 36;
  static const int setSinkInputVolume = 37;
  static const int setSourceVolume = 38;
  static const int setSinkMute = 39;
  static const int setSourceMute = 40;
  static const int corkPlaybackStream = 41;
  static const int flushPlaybackStream = 42;
  static const int triggerPlaybackStream = 43;
  static const int setDefaultSink = 44;
  static const int setDefaultSource = 45;
  static const int setPlaybackStreamName = 46;
  static const int setRecordStreamName = 47;
  static const int killClient = 48;
  static const int killSinkInput = 49;
  static const int killSourceOutput = 50;
  static const int loadModule = 51;
  static const int unloadModule = 52;
  // 53..56 obsolete autoload commands
  static const int getRecordLatency = 57;
  static const int corkRecordStream = 58;
  static const int flushRecordStream = 59;
  static const int prebufPlaybackStream = 60;
  static const int request = 61;
  static const int overflow = 62;
  static const int underflow = 63;
  static const int playbackStreamKilled = 64;
  static const int recordStreamKilled = 65;
  static const int subscribeEvent = 66;
  static const int moveSinkInput = 67;
  static const int moveSourceOutput = 68;
  static const int setSinkInputMute = 69;
  static const int suspendSink = 70;
  static const int suspendSource = 71;
  static const int setPlaybackStreamBufferAttr = 72;
  static const int setRecordStreamBufferAttr = 73;
  static const int updatePlaybackStreamSampleRate = 74;
  static const int updateRecordStreamSampleRate = 75;
  static const int playbackStreamSuspended = 76;
  static const int recordStreamSuspended = 77;
  static const int playbackStreamMoved = 78;
  static const int recordStreamMoved = 79;
  static const int updateRecordStreamProplist = 80;
  static const int updatePlaybackStreamProplist = 81;
  static const int updateClientProplist = 82;
  static const int removeRecordStreamProplist = 83;
  static const int removePlaybackStreamProplist = 84;
  static const int removeClientProplist = 85;
  static const int started = 86;
  static const int extension = 87;
  static const int getCardInfo = 88;
  static const int getCardInfoList = 89;
  static const int setCardProfile = 90;
  static const int clientEvent = 91;
  static const int playbackStreamEvent = 92;
  static const int recordStreamEvent = 93;
  static const int playbackBufferAttrChanged = 94;
  static const int recordBufferAttrChanged = 95;
  static const int setSinkPort = 96;
  static const int setSourcePort = 97;
  static const int setSourceOutputVolume = 98;
  static const int setSourceOutputMute = 99;
  static const int setPortLatencyOffset = 100;
  static const int enableSrbChannel = 101;
  static const int disableSrbChannel = 102;
  static const int registerMemfdShmId = 103;
  static const int sendObjectMessage = 104;

  static const Map<int, String> _names = <int, String>{
    error: 'ERROR',
    timeout: 'TIMEOUT',
    reply: 'REPLY',
    createPlaybackStream: 'CREATE_PLAYBACK_STREAM',
    deletePlaybackStream: 'DELETE_PLAYBACK_STREAM',
    auth: 'AUTH',
    setClientName: 'SET_CLIENT_NAME',
    drainPlaybackStream: 'DRAIN_PLAYBACK_STREAM',
    getServerInfo: 'GET_SERVER_INFO',
    getSinkInfo: 'GET_SINK_INFO',
    getSinkInfoList: 'GET_SINK_INFO_LIST',
    subscribe: 'SUBSCRIBE',
    corkPlaybackStream: 'CORK_PLAYBACK_STREAM',
    flushPlaybackStream: 'FLUSH_PLAYBACK_STREAM',
    triggerPlaybackStream: 'TRIGGER_PLAYBACK_STREAM',
    setPlaybackStreamName: 'SET_PLAYBACK_STREAM_NAME',
    request: 'REQUEST',
    overflow: 'OVERFLOW',
    underflow: 'UNDERFLOW',
    playbackStreamKilled: 'PLAYBACK_STREAM_KILLED',
    subscribeEvent: 'SUBSCRIBE_EVENT',
    playbackStreamSuspended: 'PLAYBACK_STREAM_SUSPENDED',
    playbackStreamMoved: 'PLAYBACK_STREAM_MOVED',
    started: 'STARTED',
    playbackBufferAttrChanged: 'PLAYBACK_BUFFER_ATTR_CHANGED',
  };

  static String name(int command) => _names[command] ?? 'COMMAND_$command';
}

/// Subscription masks/events from pulse/def.h.
class PulseSubscription {
  static const int maskNull = 0x0000;
  static const int maskSink = 0x0001;
  static const int maskSource = 0x0002;
  static const int maskSinkInput = 0x0004;
  static const int maskSourceOutput = 0x0008;
  static const int maskModule = 0x0010;
  static const int maskClient = 0x0020;
  static const int maskSampleCache = 0x0040;
  static const int maskServer = 0x0080;
  static const int maskAll = 0x02ff;

  static const int eventSink = 0;
  static const int eventSource = 1;
  static const int eventSinkInput = 2;
  static const int eventSourceOutput = 3;
  static const int eventModule = 4;
  static const int eventClient = 5;
  static const int eventSampleCache = 6;
  static const int eventServer = 7;
  static const int facilityMask = 0x0f;
  static const int typeNew = 0x00;
  static const int typeChange = 0x10;
  static const int typeRemove = 0x20;
  static const int typeMask = 0x30;

  static String facilityName(int eventType) {
    switch (eventType & facilityMask) {
      case eventSink:
        return 'sink';
      case eventSource:
        return 'source';
      case eventSinkInput:
        return 'sink_input';
      case eventSourceOutput:
        return 'source_output';
      case eventModule:
        return 'module';
      case eventClient:
        return 'client';
      case eventSampleCache:
        return 'sample_cache';
      case eventServer:
        return 'server';
      default:
        return 'facility_${eventType & facilityMask}';
    }
  }

  static String typeName(int eventType) {
    switch (eventType & typeMask) {
      case typeNew:
        return 'new';
      case typeChange:
        return 'change';
      case typeRemove:
        return 'remove';
      default:
        return 'type_${(eventType & typeMask) >> 4}';
    }
  }
}

/// Error code names from pulse/def.h (`pa_error_code_t`).
const Map<int, String> pulseErrorNames = <int, String>{
  0: 'OK',
  1: 'Access failure',
  2: 'Unknown command',
  3: 'Invalid argument',
  4: 'Entity exists',
  5: 'No such entity',
  6: 'Connection refused',
  7: 'Protocol error',
  8: 'Timeout',
  9: 'No authentication key',
  10: 'Internal error',
  11: 'Connection terminated',
  12: 'Entity killed',
  13: 'Invalid server',
  14: 'Module initialization failed',
  15: 'Bad state',
  16: 'No data',
  17: 'Incompatible protocol version',
  18: 'Data too large',
  19: 'Operation not supported',
  20: 'Unknown error code',
  21: 'Extension does not exist',
  22: 'Obsolete functionality',
  23: 'Missing implementation',
  24: 'Client forked without exec',
  25: 'I/O error',
  26: 'Device or resource busy',
};

String pulseErrorName(int code) =>
    pulseErrorNames[code] ?? 'Unknown PulseAudio error code $code';

/// MemBlock seek mode carried in the low byte of the frame flags
/// (`pa_seek_mode_t` in pulse/def.h).
enum PulseSeekMode {
  relative(0),
  absolute(1),
  relativeOnRead(2),
  relativeEnd(3);

  const PulseSeekMode(this.protocolValue);

  final int protocolValue;

  static PulseSeekMode fromProtocol(int value) {
    for (final m in PulseSeekMode.values) {
      if (m.protocolValue == value) return m;
    }
    throw PulseProtocolException('invalid seek mode $value');
  }
}

/// PCM sample encodings supported by [PulseAudioOutput].
enum PulseSampleFormat {
  s16Le(3, 2),
  float32Le(5, 4);

  const PulseSampleFormat(this.protocolValue, this.bytesPerSample);

  /// `pa_sample_format_t` value on the wire.
  final int protocolValue;
  final int bytesPerSample;

  static PulseSampleFormat? tryFromProtocol(int value) {
    for (final f in PulseSampleFormat.values) {
      if (f.protocolValue == value) return f;
    }
    return null;
  }
}

/// `pa_sample_spec` payload for tag `'a'`: u8 format, u8 channels, u32 rate.
class PulseSampleSpec {
  const PulseSampleSpec({
    required this.format,
    required this.channels,
    required this.rate,
  });

  final int format;
  final int channels;
  final int rate;

  PulseSampleFormat? get sampleFormat =>
      PulseSampleFormat.tryFromProtocol(format);

  int get bytesPerSample => sampleFormat?.bytesPerSample ?? 0;
  int get frameSize => bytesPerSample * channels;

  Map<String, Object?> toJson() => <String, Object?>{
        'format': format,
        'channels': channels,
        'rate': rate,
      };

  @override
  String toString() =>
      'PulseSampleSpec(format: $format, channels: $channels, rate: $rate)';
}

/// `pa_channel_map` payload for tag `'m'`: u8 channels + position bytes.
class PulseChannelMap {
  PulseChannelMap(List<int> positions)
      : positions = List<int>.unmodifiable(positions) {
    if (positions.isEmpty || positions.length > 32) {
      throw ArgumentError.value(
          positions.length, 'positions', 'must be in 1..32');
    }
    for (final p in positions) {
      if (p < 0 || p > 255) {
        throw ArgumentError.value(p, 'position', 'must fit in u8');
      }
    }
  }

  final List<int> positions;
  int get channels => positions.length;

  /// Builds PulseAudio's default channel map for [channels] (1..8).
  factory PulseChannelMap.defaultForChannels(int channels) {
    switch (channels) {
      case 1:
        return PulseChannelMap(const <int>[0]); // mono
      case 2:
        return PulseChannelMap(const <int>[1, 2]); // front left/right
      case 3:
        return PulseChannelMap(const <int>[1, 2, 3]); // + front center
      case 4:
        return PulseChannelMap(const <int>[1, 2, 5, 6]); // quad
      case 5:
        return PulseChannelMap(const <int>[1, 2, 3, 5, 6]);
      case 6:
        return PulseChannelMap(const <int>[1, 2, 3, 7, 5, 6]); // 5.1
      case 7:
        return PulseChannelMap(const <int>[1, 2, 3, 7, 4, 5, 6]);
      case 8:
        return PulseChannelMap(const <int>[1, 2, 3, 7, 5, 6, 8, 9]); // 7.1
      default:
        throw ArgumentError.value(
            channels, 'channels', 'PulseAudio channel map supports 1..8');
    }
  }

  @override
  String toString() => 'PulseChannelMap($positions)';
}

/// Builder for a PulseAudio tagstruct.
class PulseTagStruct {
  final BytesBuilder _builder = BytesBuilder(copy: true);

  int get length => _builder.length;

  void _u8(int value) {
    if (value < 0 || value > 0xff) {
      throw ArgumentError.value(value, 'value', 'must fit in u8');
    }
    _builder.addByte(value);
  }

  void _u32Raw(int value) {
    if (value < 0 || value > 0xffffffff) {
      throw ArgumentError.value(value, 'value', 'must fit in u32');
    }
    final b = Uint8List(4);
    ByteData.sublistView(b).setUint32(0, value, Endian.big);
    _builder.add(b);
  }

  void _u64Raw(int value) {
    final hi = (value >> 32) & 0xffffffff;
    final lo = value & 0xffffffff;
    _u32Raw(hi);
    _u32Raw(lo);
  }

  /// Writes a raw byte string (used for tags and string bodies).
  void putRawBytes(List<int> bytes) => _builder.add(bytes);

  PulseTagStruct putU32(int value) {
    _u8(PulseTagType.u32);
    _u32Raw(value);
    return this;
  }

  PulseTagStruct putU8(int value) {
    _u8(PulseTagType.u8);
    _u8(value);
    return this;
  }

  PulseTagStruct putU64(int value) {
    _u8(PulseTagType.u64);
    _u64Raw(value);
    return this;
  }

  PulseTagStruct putS64(int value) {
    _u8(PulseTagType.s64);
    _u64Raw(value);
    return this;
  }

  PulseTagStruct putBoolean(bool value) {
    _u8(value ? PulseTagType.booleanTrue : PulseTagType.booleanFalse);
    return this;
  }

  PulseTagStruct putString(String? value) {
    if (value == null) {
      _u8(PulseTagType.stringNull);
      return this;
    }
    _u8(PulseTagType.string);
    final encoded = utf8.encode(value);
    for (final byte in encoded) {
      if (byte == 0) {
        throw ArgumentError('PulseAudio strings cannot contain NUL');
      }
    }
    _builder.add(encoded);
    _builder.addByte(0);
    return this;
  }

  PulseTagStruct putArbitrary(List<int> data) {
    _u8(PulseTagType.arbitrary);
    _u32Raw(data.length);
    _builder.add(data);
    return this;
  }

  PulseTagStruct putTimeval(int seconds, int microseconds) {
    _u8(PulseTagType.timeval);
    _u32Raw(seconds);
    _u32Raw(microseconds);
    return this;
  }

  PulseTagStruct putUsec(int microseconds) {
    _u8(PulseTagType.usec);
    _u64Raw(microseconds);
    return this;
  }

  PulseTagStruct putVolume(int volume) {
    _u8(PulseTagType.volume);
    _u32Raw(volume);
    return this;
  }

  PulseTagStruct putCVolume(List<int> volumes) {
    if (volumes.isEmpty || volumes.length > 32) {
      throw ArgumentError.value(
          volumes.length, 'volumes', 'must be in 1..32');
    }
    _u8(PulseTagType.cvolume);
    _u8(volumes.length);
    for (final v in volumes) {
      _u32Raw(v);
    }
    return this;
  }

  PulseTagStruct putSampleSpec(PulseSampleSpec spec) {
    _u8(PulseTagType.sampleSpec);
    _u8(spec.format);
    _u8(spec.channels);
    _u32Raw(spec.rate);
    return this;
  }

  PulseTagStruct putChannelMap(PulseChannelMap map) {
    _u8(PulseTagType.channelMap);
    _u8(map.channels);
    for (final p in map.positions) {
      _u8(p);
    }
    return this;
  }

  PulseTagStruct putProplist(Map<String, Object> proplist) {
    _u8(PulseTagType.proplist);
    proplist.forEach((key, value) {
      final data = value is String
          ? utf8.encode(value)
          : value is List<int>
              ? value
              : throw ArgumentError.value(
                  value, key, 'proplist values must be String or List<int>');
      putString(key);
      putU32(data.length);
      putArbitrary(data);
    });
    putString(null);
    return this;
  }

  PulseTagStruct putFormatInfo(
      int encoding, Map<String, Object> proplist) {
    _u8(PulseTagType.formatInfo);
    putU8(encoding);
    putProplist(proplist);
    return this;
  }

  Uint8List toBytes() => _builder.toBytes();
}

/// Bounds-checked decoder for a PulseAudio tagstruct.
class PulseTagStructReader {
  PulseTagStructReader(
    Uint8List data, {
    int offset = 0,
    this.maxFieldSize = pulseMaxFrameSize,
  })  : _data = data,
        _pos = offset {
    if (offset < 0 || offset > data.length) {
      throw const PulseProtocolException('tagstruct start offset out of range');
    }
  }

  final Uint8List _data;
  final int maxFieldSize;
  int _pos;

  int get position => _pos;
  int get length => _data.length;
  int get remaining => _data.length - _pos;
  bool get isAtEnd => _pos >= _data.length;

  int get nextTag {
    if (_pos >= _data.length) {
      throw const PulseProtocolException('truncated tagstruct (no tag)');
    }
    return _data[_pos];
  }

  void _need(int count) {
    if (count < 0 || _pos + count > _data.length) {
      throw PulseProtocolException(
          'truncated tagstruct: need $count byte(s) at offset $_pos of ${_data.length}');
    }
  }

  int _readU8Raw() {
    _need(1);
    return _data[_pos++];
  }

  int _readU32Raw() {
    _need(4);
    final value = ByteData.sublistView(_data, _pos, _pos + 4)
        .getUint32(0, Endian.big);
    _pos += 4;
    return value;
  }

  int _readU64Raw() {
    final hi = _readU32Raw();
    final lo = _readU32Raw();
    return (hi << 32) | lo;
  }

  void _expectTag(int expected, String what) {
    final tag = nextTag;
    if (tag != expected) {
      throw PulseProtocolException(
          'expected $what tag 0x${expected.toRadixString(16)}, '
          'got 0x${tag.toRadixString(16)} at offset $_pos');
    }
    _pos++;
  }

  int readU32() {
    _expectTag(PulseTagType.u32, 'u32');
    return _readU32Raw();
  }

  int readU8() {
    _expectTag(PulseTagType.u8, 'u8');
    return _readU8Raw();
  }

  int readU64() {
    _expectTag(PulseTagType.u64, 'u64');
    return _readU64Raw();
  }

  int readS64() {
    _expectTag(PulseTagType.s64, 's64');
    return _readU64Raw().toSigned(64);
  }

  bool readBoolean() {
    if (_pos >= _data.length) {
      throw const PulseProtocolException('truncated boolean');
    }
    final tag = _data[_pos++];
    if (tag == PulseTagType.booleanTrue) return true;
    if (tag == PulseTagType.booleanFalse) return false;
    throw PulseProtocolException(
        'expected boolean tag, got 0x${tag.toRadixString(16)}');
  }

  String? readString() {
    if (_pos >= _data.length) {
      throw const PulseProtocolException('truncated string tag');
    }
    final tag = _data[_pos++];
    if (tag == PulseTagType.stringNull) return null;
    if (tag != PulseTagType.string) {
      throw PulseProtocolException(
          'expected string tag, got 0x${tag.toRadixString(16)}');
    }
    final start = _pos;
    var end = start;
    while (end < _data.length && _data[end] != 0) {
      end++;
      if (end - start > maxFieldSize) {
        throw const PulseProtocolException('string field too large');
      }
    }
    if (end >= _data.length) {
      throw const PulseProtocolException('unterminated string in tagstruct');
    }
    final bytes = Uint8List.sublistView(_data, start, end);
    String text;
    try {
      text = utf8.decode(bytes, allowMalformed: false);
    } on FormatException catch (e) {
      throw PulseProtocolException('invalid UTF-8 in string: $e');
    }
    _pos = end + 1;
    return text;
  }

  Uint8List readArbitrary() {
    _expectTag(PulseTagType.arbitrary, 'arbitrary');
    final len = _readU32Raw();
    if (len > maxFieldSize) {
      throw PulseProtocolException('arbitrary field too large: $len bytes');
    }
    _need(len);
    final start = _pos;
    _pos += len;
    return Uint8List.sublistView(_data, start, start + len);
  }

  ({int seconds, int microseconds}) readTimeval() {
    _expectTag(PulseTagType.timeval, 'timeval');
    final seconds = _readU32Raw();
    final microseconds = _readU32Raw();
    return (seconds: seconds, microseconds: microseconds);
  }

  int readTimevalUsec() {
    final tv = readTimeval();
    return tv.seconds * 1000000 + tv.microseconds;
  }

  int readUsec() {
    _expectTag(PulseTagType.usec, 'usec');
    return _readU64Raw();
  }

  int readVolume() {
    _expectTag(PulseTagType.volume, 'volume');
    return _readU32Raw();
  }

  List<int> readCVolume() {
    _expectTag(PulseTagType.cvolume, 'cvolume');
    final channels = _readU8Raw();
    if (channels > 32) {
      throw PulseProtocolException('cvolume channels too large: $channels');
    }
    return <int>[for (var i = 0; i < channels; i++) _readU32Raw()];
  }

  PulseSampleSpec readSampleSpec() {
    _expectTag(PulseTagType.sampleSpec, 'sample_spec');
    final format = _readU8Raw();
    final channels = _readU8Raw();
    final rate = _readU32Raw();
    return PulseSampleSpec(format: format, channels: channels, rate: rate);
  }

  PulseChannelMap readChannelMap() {
    _expectTag(PulseTagType.channelMap, 'channel_map');
    final channels = _readU8Raw();
    if (channels == 0 || channels > 32) {
      throw PulseProtocolException('invalid channel_map channel count $channels');
    }
    final positions = <int>[for (var i = 0; i < channels; i++) _readU8Raw()];
    return PulseChannelMap(positions);
  }

  Map<String, Uint8List> readProplist() {
    _expectTag(PulseTagType.proplist, 'proplist');
    final result = <String, Uint8List>{};
    while (true) {
      final key = readString();
      if (key == null) break;
      if (key.isEmpty) {
        throw const PulseProtocolException('empty proplist key');
      }
      final declaredLength = readU32();
      final value = readArbitrary();
      if (value.length != declaredLength) {
        throw PulseProtocolException(
            'proplist "$key" length mismatch: declared $declaredLength, '
            'actual ${value.length}');
      }
      result[key] = value;
    }
    return result;
  }

  /// Parses `PA_TAG_FORMAT_INFO`: tag 'f', u8 encoding, proplist.
  ({int encoding, Map<String, Uint8List> proplist}) readFormatInfo() {
    _expectTag(PulseTagType.formatInfo, 'format_info');
    final encoding = readU8();
    final proplist = readProplist();
    return (encoding: encoding, proplist: proplist);
  }

  /// Reads a tagged sample spec only if the next tag is SAMPLE_SPEC.
  PulseSampleSpec? readOptionalSampleSpec() {
    if (nextTag != PulseTagType.sampleSpec) return null;
    return readSampleSpec();
  }

  void ensureEof() {
    if (!isAtEnd) {
      throw PulseProtocolException(
          'unexpected trailing bytes in tagstruct: $remaining byte(s)');
    }
  }
}

/// 20-byte PulseAudio pstream frame descriptor.
class PulsePacketHeader {
  const PulsePacketHeader({
    required this.length,
    this.channel = pulseInvalidIndex,
    this.offsetHi = 0,
    this.offsetLo = 0,
    this.flags = 0,
  });

  static const int size = 20;
  static const int controlChannel = pulseInvalidIndex;

  final int length;
  final int channel;
  final int offsetHi;
  final int offsetLo;
  final int flags;

  /// 64-bit offset reassembled from hi/lo as an unsigned value.
  int get offset =>
      (((offsetHi & 0xffffffff) << 32) | (offsetLo & 0xffffffff)) &
      0xffffffffffffffff;

  /// 64-bit signed offset reassembled from hi/lo (two's complement).
  int get signedOffset {
    final raw = ((offsetHi & 0xffffffff) << 32) | (offsetLo & 0xffffffff);
    return raw.toSigned(64);
  }

  bool get isControl => channel == controlChannel;

  Uint8List encode() {
    final out = Uint8List(size);
    final bd = ByteData.sublistView(out);
    bd.setUint32(0, length, Endian.big);
    bd.setUint32(4, channel, Endian.big);
    bd.setUint32(8, offsetHi, Endian.big);
    bd.setUint32(12, offsetLo, Endian.big);
    bd.setUint32(16, flags, Endian.big);
    return out;
  }

  static PulsePacketHeader decode(List<int> bytes, {int offset = 0}) {
    if (bytes.length < offset + size) {
      throw const PulseProtocolException('truncated packet header');
    }
    Uint8List view;
    if (bytes is Uint8List) {
      view = bytes;
    } else {
      view = Uint8List.fromList(bytes);
    }
    final bd = ByteData.sublistView(view, offset, offset + size);
    return PulsePacketHeader(
      length: bd.getUint32(0, Endian.big),
      channel: bd.getUint32(4, Endian.big),
      offsetHi: bd.getUint32(8, Endian.big),
      offsetLo: bd.getUint32(12, Endian.big),
      flags: bd.getUint32(16, Endian.big),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'length': length,
        'channel': channel,
        'offsetHi': offsetHi,
        'offsetLo': offsetLo,
        'flags': flags,
      };

  @override
  String toString() => 'PulsePacketHeader(length: $length, channel: $channel, '
      'offsetHi: $offsetHi, offsetLo: $offsetLo, flags: $flags)';
}

/// Wire encoders for frames.
class PulseWire {
  static Uint8List encodeFrame({
    required int channel,
    required List<int> payload,
    int offset = 0,
    int flags = 0,
  }) {
    if (payload.length > pulseMaxFrameSize) {
      throw ArgumentError.value(
          payload.length, 'payload', 'exceeds pulseMaxFrameSize');
    }
    if (offset < -0x8000000000000000 ||
        offset > 0x7fffffffffffffff) {
      throw ArgumentError.value(offset, 'offset', 'must fit in signed 64 bits');
    }
    final unsignedOffset = offset & 0xffffffffffffffff;
    final header = PulsePacketHeader(
      length: payload.length,
      channel: channel,
      offsetHi: (unsignedOffset >> 32) & 0xffffffff,
      offsetLo: unsignedOffset & 0xffffffff,
      flags: flags & 0xffffffff,
    );
    final out = Uint8List(PulsePacketHeader.size + payload.length);
    out.setRange(0, PulsePacketHeader.size, header.encode());
    out.setRange(PulsePacketHeader.size, out.length, payload);
    return out;
  }

  /// Encodes a context/control packet whose payload is already a tagstruct
  /// starting with tagged command and tag u32s.
  static Uint8List encodeControlFrame(Uint8List payload) =>
      encodeFrame(channel: PulsePacketHeader.controlChannel, payload: payload);

  /// Builds a complete control frame from [command], [tag] and an optional
  /// pre-encoded tagstruct [body] (without command/tag prefix).
  static Uint8List encodeControlCommand(
    int command,
    int tag, {
    Uint8List? body,
  }) {
    final payload = PulseTagStruct()
      ..putU32(command)
      ..putU32(tag);
    if (body != null) payload.putRawBytes(body);
    return encodeControlFrame(payload.toBytes());
  }

  /// Encodes a PCM memblock frame (raw bytes, no tagstruct).
  static Uint8List encodeMemblockFrame(
    int channel,
    Uint8List audio, {
    int offset = 0,
    int seekMode = 0,
  }) {
    if (channel == PulsePacketHeader.controlChannel) {
      throw ArgumentError.value(
          channel, 'channel', 'memblock channel must not be control channel');
    }
    if (seekMode < 0 || seekMode > 3) {
      throw ArgumentError.value(seekMode, 'seekMode', 'must be 0..3');
    }
    return encodeFrame(
        channel: channel, payload: audio, offset: offset, flags: seekMode);
  }
}

/// Parsed control packet: command id, tag and a reader positioned at the body.
class PulseControlMessage {
  PulseControlMessage._(this.command, this.tag, this.payload, this.bodyOffset);

  final int command;
  final int tag;
  final Uint8List payload;
  final int bodyOffset;

  String get commandName => PulseCommand.name(command);

  PulseTagStructReader bodyReader() =>
      PulseTagStructReader(payload, offset: bodyOffset);

  static PulseControlMessage parse(Uint8List payload) {
    final reader = PulseTagStructReader(payload);
    final command = reader.readU32();
    final tag = reader.readU32();
    return PulseControlMessage._(command, tag, payload, reader.position);
  }
}

/// One decoded wire frame.
class PulseFrame {
  const PulseFrame(this.header, this.payload);

  final PulsePacketHeader header;
  final Uint8List payload;

  bool get isControl => header.isControl;

  PulseControlMessage? controlMessage() {
    if (!isControl) return null;
    return PulseControlMessage.parse(payload);
  }
}

/// Incremental decoder for a byte stream of PulseAudio frames.
class PulseFrameDecoder {
  PulseFrameDecoder({this.maxFrameSize = pulseMaxFrameSize});

  final int maxFrameSize;
  final List<int> _buffer = <int>[];

  int get bufferedBytes => _buffer.length;

  void reset() => _buffer.clear();

  /// Adds arbitrary stream bytes and returns every complete frame. Throws
  /// [PulseProtocolException] for malformed or oversized frames; the internal
  /// buffer is cleared on error so a corrupted connection cannot wedge.
  List<PulseFrame> add(List<int> chunk) {
    if (chunk.isNotEmpty) {
      _buffer.addAll(chunk);
    }
    final frames = <PulseFrame>[];
    try {
      while (_buffer.length >= PulsePacketHeader.size) {
        final headerBytes = Uint8List.fromList(
            _buffer.sublist(0, PulsePacketHeader.size));
        final header = PulsePacketHeader.decode(headerBytes);
        if (header.length <= 0) {
          throw PulseProtocolException('invalid frame length ${header.length}');
        }
        if (header.length > maxFrameSize) {
          throw PulseProtocolException(
              'oversized frame: ${header.length} bytes exceeds limit '
              '$maxFrameSize');
        }
        if (header.isControl) {
          if (header.flags != 0) {
            throw PulseProtocolException(
                'control packet has non-zero flags 0x${header.flags.toRadixString(16)}');
          }
        } else {
          if ((header.flags & 0xffffff00) != 0) {
            throw PulseProtocolException(
                'unsupported SHM/flag bits in memblock frame: '
                '0x${header.flags.toRadixString(16)}');
          }
          if ((header.flags & 0xff) > 3) {
            throw PulseProtocolException(
                'invalid memblock seek mode ${header.flags & 0xff}');
          }
        }
        final total = PulsePacketHeader.size + header.length;
        if (_buffer.length < total) break;
        final payload =
            Uint8List.fromList(_buffer.sublist(PulsePacketHeader.size, total));
        frames.add(PulseFrame(header, payload));
        _buffer.removeRange(0, total);
      }
    } on PulseProtocolException {
      _buffer.clear();
      rethrow;
    }
    return frames;
  }
}
