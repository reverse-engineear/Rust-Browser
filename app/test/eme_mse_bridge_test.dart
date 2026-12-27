import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/engine/engine.dart';
import 'package:rust_browser/media/eme_mse_bridge.dart';
import 'package:rust_browser/media/media_capabilities.dart';
import 'package:rust_browser/media/mse_player.dart';
import 'package:rust_browser/ui/player_ui.dart';

// ---------------------------------------------------------------------------
// Fakes
// ---------------------------------------------------------------------------

class FakeEmeMseEngine {
  bool supportsEmeMseApis = true;
  final List<Map<String, dynamic>> mseRequests = [];
  final List<Map<String, dynamic>> mseChunks = [];
  final List<Map<String, dynamic>> emeRequests = [];

  final List<Map<String, dynamic>> mseEvents = [];
  final List<Map<String, dynamic>> emeLicenses = [];
  final List<Map<String, dynamic>> emeErrors = [];
  final List<Map<String, dynamic>> keyStatuses = [];
  final List<Map<String, dynamic>> messages = [];
  final List<String> keystoreChanges = [];
  final List<Map<String, dynamic>> encryptedEvents = [];

  int drainMseCalls = 0;
  int takeChunkCalls = 0;
  int drainEmeCalls = 0;

  void queueAddSourceBuffer({
    required int id,
    required int mediaSourceId,
    required int sourceBufferId,
    required String mime,
  }) {
    mseRequests.add(<String, dynamic>{
      'id': id,
      'type': 'addSourceBuffer',
      'mediaSourceId': mediaSourceId,
      'sourceBufferId': sourceBufferId,
      'mime': mime,
      'start': 0,
      'end': 0,
      'detail': '',
    });
  }

  void queueAppend({
    required int id,
    required int mediaSourceId,
    required int sourceBufferId,
    required String mime,
    required Uint8List bytes,
  }) {
    final hex = emeBytesToHex(bytes);
    mseRequests.add(<String, dynamic>{
      'id': id,
      'type': 'appendBuffer',
      'mediaSourceId': mediaSourceId,
      'sourceBufferId': sourceBufferId,
      'mime': mime,
      'start': 0,
      'end': 0,
      'detail': '',
    });
    mseChunks.add(<String, dynamic>{
      'id': id,
      'mediaSourceId': mediaSourceId,
      'sourceBufferId': sourceBufferId,
      'mime': mime,
      'dataHex': hex,
    });
  }

  void queueMseRequest(Map<String, dynamic> req) => mseRequests.add(req);
  void queueEmeRequest(Map<String, dynamic> req) => emeRequests.add(req);

  String jsDrainMseRequests() {
    drainMseCalls++;
    final out = jsonEncode(mseRequests);
    mseRequests.clear();
    return out;
  }

  String jsTakeMseChunks() {
    takeChunkCalls++;
    final out = jsonEncode(mseChunks);
    mseChunks.clear();
    return out;
  }

  int jsMseEvent(int mediaSourceId, int sourceBufferId, String kind,
      {String detail = ''}) {
    mseEvents.add(<String, dynamic>{
      'mediaSourceId': mediaSourceId,
      'sourceBufferId': sourceBufferId,
      'kind': kind,
      'detail': detail,
    });
    return 0;
  }

  String jsMseState(int mediaSourceId) => '{"mediaSourceId":$mediaSourceId}';

  String jsDrainEmeRequests() {
    drainEmeCalls++;
    final out = jsonEncode(emeRequests);
    emeRequests.clear();
    return out;
  }

  int jsEmeLicense(int id, Object license) {
    emeLicenses.add(<String, dynamic>{
      'id': id,
      'license': license is Uint8List
          ? emeBytesToHex(license)
          : license is List<int>
              ? emeBytesToHex(license)
              : '$license',
    });
    return 0;
  }

  int jsEmeError(int id, String message) {
    emeErrors.add(<String, dynamic>{'id': id, 'message': message});
    return 0;
  }

  int jsEmeKeyStatus(String sessionId, String keyIdHex, String status) {
    keyStatuses.add(<String, dynamic>{
      'sessionId': sessionId,
      'keyIdHex': keyIdHex,
      'status': status,
    });
    return 0;
  }

  int jsEmeMessage(String sessionId, String messageType, Object message) {
    messages.add(<String, dynamic>{
      'sessionId': sessionId,
      'type': messageType,
      'message': message is Uint8List
          ? emeBytesToHex(message)
          : message is List<int>
              ? emeBytesToHex(message)
              : '$message',
    });
    return 0;
  }

  int jsEmeKeystorechange(String sessionId) {
    keystoreChanges.add(sessionId);
    return 0;
  }

  int jsEmeEncrypted(int domId, String initDataType, Object initData) {
    encryptedEvents.add(<String, dynamic>{
      'domId': domId,
      'initDataType': initDataType,
      'initData': initData is Uint8List
          ? emeBytesToHex(initData)
          : initData is List<int>
              ? emeBytesToHex(initData)
              : '$initData',
    });
    return 0;
  }
}

MseState _fakeState({
  List<List<double>> buffered = const <List<double>>[],
  bool encrypted = false,
  int keyCount = 0,
  int chunks = 0,
  String readyState = 'open',
}) {
  return MseState(
    id: 1,
    readyState: readyState,
    duration: buffered.isEmpty ? 0.0 : buffered.last.last,
    durationMs: buffered.isEmpty ? 0.0 : buffered.last.last * 1000.0,
    error: null,
    tempPath: '/tmp/fake-mse.mp4',
    encrypted: encrypted,
    keyCount: keyCount,
    decrypted: encrypted && keyCount > 0,
    decoding: true,
    width: 160,
    height: 90,
    bytesWritten: chunks * 4,
    chunks: chunks,
    buffered: buffered,
    sourceBuffers: const [],
    ended: readyState == 'ended',
    closed: readyState == 'closed',
  );
}

class FakeMseController implements MseControllerLike {
  @override
  final String mime;
  final int primarySourceBufferId;
  final List<Uint8List> appended = <Uint8List>[];
  final List<Map<String, dynamic>> appendCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> addKeyCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> addSourceBufferCalls =
      <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> removeCalls = <Map<String, dynamic>>[];
  final List<int?> abortCalls = <int?>[];
  final List<Map<String, dynamic>> changeTypeCalls = <Map<String, dynamic>>[];
  final List<double> setDurationCalls = <double>[];
  final List<String?> endOfStreamCalls = <String?>[];

  @override
  bool supported = true;
  @override
  bool sessionReady = true;
  @override
  String? error;
  @override
  bool isClosed = false;
  @override
  bool supportsEncrypted = true;
  @override
  bool encrypted = false;
  @override
  int keyCount = 0;
  @override
  int? sessionId = 100;
  @override
  double durationMs = 0.0;
  @override
  String? tempPath = '/tmp/fake-mse.mp4';

  bool disposed = false;
  bool closeCalled = false;
  bool failNextAppend = false;
  bool failNextAddKey = false;
  bool failNextAddSourceBuffer = false;
  String? failNextRemoveMessage;
  List<List<double>> buffered = const <List<double>>[];

  FakeMseController({
    this.mime = defaultMseMime,
    this.primarySourceBufferId = 1,
  });

  @override
  MseState? get state => _fakeState(
        buffered: buffered,
        encrypted: encrypted,
        keyCount: keyCount,
        chunks: appended.length,
        readyState: isClosed ? 'closed' : 'open',
      );

  @override
  Future<void> appendBuffer(
    Uint8List data, {
    String? mime,
    int? sourceBufferId,
  }) async {
    if (failNextAppend) {
      failNextAppend = false;
      throw StateError('fake append failure');
    }
    appended.add(Uint8List.fromList(data));
    appendCalls.add(<String, dynamic>{
      'bytes': Uint8List.fromList(data),
      'mime': mime,
      'sourceBufferId': sourceBufferId,
    });
    buffered = <List<double>>[
      <double>[0.0, appended.length.toDouble()],
    ];
  }

  @override
  Future<void> addKey(String kidHex, String keyHex) async {
    if (failNextAddKey) {
      failNextAddKey = false;
      throw StateError('fake addKey failure');
    }
    addKeyCalls.add(<String, dynamic>{'kid': kidHex, 'key': keyHex});
    keyCount++;
    encrypted = true;
    error = null;
  }

  @override
  Future<void> addSourceBuffer(int sourceBufferId, String mime) async {
    if (failNextAddSourceBuffer) {
      failNextAddSourceBuffer = false;
      throw StateError('fake addSourceBuffer failure');
    }
    addSourceBufferCalls
        .add(<String, dynamic>{'id': sourceBufferId, 'mime': mime});
  }

  @override
  Future<void> removeRange(double startSec, double endSec,
      {int? sourceBufferId}) async {
    if (failNextRemoveMessage != null) {
      final msg = failNextRemoveMessage!;
      failNextRemoveMessage = null;
      throw StateError(msg);
    }
    removeCalls.add(<String, dynamic>{
      'start': startSec,
      'end': endSec,
      'sourceBufferId': sourceBufferId,
    });
  }

  @override
  Future<void> abort({int? sourceBufferId}) async {
    abortCalls.add(sourceBufferId);
  }

  @override
  Future<void> changeType(String mime, {int? sourceBufferId}) async {
    changeTypeCalls
        .add(<String, dynamic>{'mime': mime, 'sourceBufferId': sourceBufferId});
  }

  @override
  Future<void> setDuration(double seconds) async {
    setDurationCalls.add(seconds);
  }

  @override
  Future<void> endOfStream({String? error}) async {
    endOfStreamCalls.add(error);
  }

  @override
  Future<void> close() async {
    closeCalled = true;
    isClosed = true;
  }

  @override
  void dispose() {
    disposed = true;
    isClosed = true;
  }
}

MediaCodecCapabilities _caps({required bool ffmpeg}) {
  return MediaCodecCapabilities.fromJsonString(jsonEncode(<String, Object?>{
    'backend': ffmpeg ? 'ffmpeg' : 'unavailable',
    'ffmpegAvailable': ffmpeg,
    'video': <String, bool>{
      'h264': ffmpeg,
      'hevc': false,
      'vp8': ffmpeg,
      'vp9': ffmpeg,
      'av1': false,
    },
    'audio': <String, bool>{
      'aac': ffmpeg,
      'opus': ffmpeg,
      'mp3': ffmpeg,
      'ac3': false,
      'eac3': false,
      'flac': false,
    },
    'containers': <String, bool>{
      'mp4': ffmpeg,
      'webm': ffmpeg,
      'mkv': ffmpeg,
      'hls': ffmpeg,
      'dash': ffmpeg,
    },
    'drm': <String, Object?>{
      'widevine': <String, Object?>{
        'available': ffmpeg,
        'mode': ffmpeg ? 'external_keys' : 'none',
        'externalKeys': ffmpeg,
        'decrypt': ffmpeg,
        'platformCdm': false,
        'softwareCdm': ffmpeg ? 'wvd_l3' : false,
      },
      'fairplay': <String, Object?>{
        'available': ffmpeg,
        'mode': ffmpeg ? 'external_keys' : 'none',
        'externalKeys': ffmpeg,
        'decrypt': ffmpeg,
        'platformCdm': false,
      },
      'playready': <String, Object?>{
        'available': ffmpeg,
        'mode': ffmpeg ? 'external_keys' : 'none',
        'externalKeys': ffmpeg,
        'decrypt': ffmpeg,
        'platformCdm': false,
      },
    },
    'platformCdm': <String, Object?>{
      'available': false,
      'systems': <String>[],
      'note': 'external keys only',
    },
    'supportsEncryptedMse': ffmpeg,
  }));
}

// ---------------------------------------------------------------------------
// PSSH helpers
// ---------------------------------------------------------------------------

Uint8List _uuidBytes(String uuid) {
  final hex = uuid.replaceAll('-', '');
  return emeHexToBytes(hex);
}

Uint8List _psshBox({
  String systemId = widevineSystemId,
  List<String> keyIds = const <String>[],
  List<int> initData = const <int>[],
}) {
  final version = keyIds.isNotEmpty ? 1 : 0;
  final body = <int>[
    version,
    0,
    0,
    0,
    ..._uuidBytes(systemId),
    if (version == 1) ...[
      ...<int>[
        (keyIds.length >> 24) & 0xff,
        (keyIds.length >> 16) & 0xff,
        (keyIds.length >> 8) & 0xff,
        keyIds.length & 0xff,
      ],
      for (final kid in keyIds) ...emeHexToBytes(kid),
    ],
    ...<int>[
      (initData.length >> 24) & 0xff,
      (initData.length >> 16) & 0xff,
      (initData.length >> 8) & 0xff,
      initData.length & 0xff,
    ],
    ...initData,
  ];
  final size = 8 + body.length;
  return Uint8List.fromList(<int>[
    (size >> 24) & 0xff,
    (size >> 16) & 0xff,
    (size >> 8) & 0xff,
    size & 0xff,
    ...ascii.encode('pssh'),
    ...body,
  ]);
}

Uint8List _widevineProto(String kidHex) {
  final kid = emeHexToBytes(kidHex);
  return Uint8List.fromList(<int>[0x12, kid.length, ...kid]);
}

Future<void> _waitFor(bool Function() condition,
    {Duration timeout = const Duration(seconds: 5)}) async {
  final sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed > timeout) {
      throw TimeoutException('waitFor timed out');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

bool _haveFfmpeg() {
  try {
    final r = Process.runSync('ffmpeg', const ['-version']);
    return r.exitCode == 0;
  } catch (_) {
    return false;
  }
}

class _Fmp4Parts {
  final Uint8List init;
  final List<Uint8List> segments;
  const _Fmp4Parts(this.init, this.segments);
}

_Fmp4Parts _splitFmp4(Uint8List bytes) {
  final boxes = <List<Object>>[];
  final data = ByteData.sublistView(bytes);
  var off = 0;
  while (off + 8 <= bytes.length) {
    final size = data.getUint32(off, Endian.big);
    final type = String.fromCharCodes(bytes.sublist(off + 4, off + 8));
    final boxSize = size == 0 ? bytes.length - off : size;
    if (boxSize < 8 || off + boxSize > bytes.length) break;
    boxes.add(<Object>[off, boxSize, type]);
    off += boxSize;
  }
  final firstMoof = boxes.indexWhere((b) => b[2] == 'moof');
  if (firstMoof < 0) return _Fmp4Parts(Uint8List(0), <Uint8List>[bytes]);
  final initEnd = boxes[firstMoof][0] as int;
  final init = Uint8List.sublistView(bytes, 0, initEnd);
  final segments = <Uint8List>[];
  var i = firstMoof;
  while (i < boxes.length) {
    if (boxes[i][2] == 'moof') {
      final start = boxes[i][0] as int;
      var j = i + 1;
      while (j < boxes.length && boxes[j][2] != 'moof') {
        j++;
      }
      final end = j < boxes.length ? boxes[j][0] as int : bytes.length;
      segments.add(Uint8List.fromList(bytes.sublist(start, end)));
      i = j;
    } else {
      i++;
    }
  }
  return _Fmp4Parts(Uint8List.fromList(init), segments);
}

Uint8List _makeEncryptedFragmentedClip(
  Directory dir,
  String keyHex,
  String kidHex,
) {
  final path = '${dir.path}/enc-frag.mp4';
  final result = Process.runSync('ffmpeg', <String>[
    '-v', 'error', '-y',
    '-f', 'lavfi', '-i', 'testsrc2=size=160x90:rate=15:duration=1',
    '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p',
    '-g', '15', '-keyint_min', '15', '-sc_threshold', '0',
    '-encryption_scheme', 'cenc-aes-ctr',
    '-encryption_key', keyHex,
    '-encryption_kid', kidHex,
    '-movflags', 'frag_keyframe+empty_moov+default_base_moof',
    '-f', 'mp4', path,
  ]);
  if (result.exitCode != 0) {
    throw StateError('ffmpeg encrypted clip failed: ${result.stderr}');
  }
  return File(path).readAsBytesSync();
}

EmeStatusSnapshot _snapshot({
  String state = 'idle',
  String keySystem = '',
  List<String> keyIds = const <String>[],
  Map<String, String> keyStatuses = const <String, String>{},
  String? error,
  String cdmId = 'ffmpeg_external_keys',
  String cdmDisplayName = 'FFmpeg external keys',
  String cdmMode = 'external_keys',
  bool cdmAvailable = true,
  bool platformCdm = false,
  bool externalKeys = true,
}) {
  return EmeStatusSnapshot(
    keySystem: keySystem,
    sessionId: keySystem.isEmpty ? '' : 'eme-session',
    state: state,
    keyIds: keyIds,
    keyStatuses: keyStatuses,
    error: error,
    cdmId: cdmId,
    cdmDisplayName: cdmDisplayName,
    cdmMode: cdmMode,
    cdmNotes: '',
    cdmAvailable: cdmAvailable,
    platformCdm: platformCdm,
    externalKeys: externalKeys,
    licenseCount: keySystem.isEmpty ? 0 : 1,
    encrypted: keyIds.isNotEmpty,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('engine.dart MSE/EME queue bindings', () {
    test('BrowserEngine exposes all JS MSE/EME queue FFI methods', () {
      BrowserEngine engine;
      try {
        engine = BrowserEngine.open();
      } catch (e) {
        stderr.writeln('engine library unavailable; skipping FFI binding test: $e');
        return;
      }
      addTearDown(engine.dispose);
      expect(engine.supportsEmeMseApis, isTrue);
      // Compile-time signature check via tear-offs.
      final String Function() drainMse = engine.jsDrainMseRequests;
      final String Function() takeChunks = engine.jsTakeMseChunks;
      final int Function(int, int, String, {String detail}) mseEvent =
          engine.jsMseEvent;
      final String Function(int) mseState = engine.jsMseState;
      final String Function() drainEme = engine.jsDrainEmeRequests;
      final int Function(int, Object) emeLicense = engine.jsEmeLicense;
      final int Function(int, String) emeError = engine.jsEmeError;
      final int Function(String, String, String) emeKeyStatus =
          engine.jsEmeKeyStatus;
      final int Function(String, String, Object) emeMessage =
          engine.jsEmeMessage;
      final int Function(String) keystore = engine.jsEmeKeystorechange;
      final int Function(int, String, Object) encrypted = engine.jsEmeEncrypted;
      expect(drainMse(), '[]');
      expect(takeChunks(), '[]');
      expect(drainEme(), '[]');
      expect(mseState(9999), '');
      expect(emeError(9999, 'x'), lessThan(0));
      expect(emeLicense(9999, 'deadbeef'), lessThan(0));
      expect(keystore(''), isA<int>());
      expect(encrypted(9999, 'cenc', Uint8List.fromList(<int>[1, 2])), lessThan(0));
      expect(emeKeyStatus('missing', '00112233', 'usable'), lessThan(0));
      expect(emeMessage('missing', 'license-request', <int>[1, 2]), lessThan(0));
      expect(mseEvent(9999, 1, 'updateend', detail: '[]'), lessThan(0));

      engine.setUrl('https://example.test/mse-bindings');
      engine.loadHtml(
        '<html><body><video id="v"></video><script>'
        'const ms = new MediaSource();'
        'window.__ms = ms;'
        'const sb = ms.addSourceBuffer(\'video/mp4; codecs="avc1.42E01E"\');'
        'sb.appendBuffer(new Uint8Array([0, 17, 34, 255]));'
        '</script></body></html>',
      );
      final reqs = engine.jsDrainMseRequests();
      final chunks = engine.jsTakeMseChunks();
      expect(reqs, contains('addSourceBuffer'));
      expect(reqs, contains('appendBuffer'));
      expect(chunks, contains('001122ff'));
      final parsedReqs = jsonDecode(reqs) as List;
      final appendReq = parsedReqs.cast<Map>().firstWhere(
          (r) => '${r['type']}' == 'appendBuffer');
      final msId = (appendReq['mediaSourceId'] as num).toInt();
      final sbId = (appendReq['sourceBufferId'] as num).toInt();
      expect(engine.jsMseEvent(msId, sbId, 'updateend',
          detail: '[[0,2.5]]'), 0);
      final state = engine.jsMseState(msId);
      expect(state, contains('sourceBuffers'));
      expect(state, contains('"readyState":"open"'));
      final stateAfter = jsonDecode(state) as Map<String, dynamic>;
      final sbs = (stateAfter['sourceBuffers'] as List).cast<Map>();
      final sbState = sbs.firstWhere((s) => (s['id'] as num).toInt() == sbId);
      expect(sbState['updating'], isFalse);
      expect(sbState['buffered'], isNotEmpty);
    });
  });

  group('PSSH / EME response helpers', () {
    test('parses keyids, pssh v1 and WidevineCencHeader key ids', () {
      const kid = 'aabbccddeeff00112233445566778899';
      final keyids = emeHexToBytes(kid);
      final info1 = parseEmeInitData('keyids', keyids);
      expect(info1.keyIds, <String>[kid]);

      final pssh = _psshBox(keyIds: <String>[kid]);
      final info2 = parseEmeInitData('cenc', pssh);
      expect(info2.systemIds, contains(widevineSystemId));
      expect(info2.keyIds, contains(kid));

      final wvPssh = _psshBox(initData: _widevineProto(kid).toList());
      final info3 = parseEmeInitData('cenc', wvPssh);
      expect(info3.systemIds, contains(widevineSystemId));
      expect(info3.keyIds, contains(kid));

      expect(parseEmeInitData('cenc', Uint8List(0)).keyIds, isEmpty);
    });

    test('normalizes responder maps/keys/messages/errors', () {
      const kid = 'aabbccddeeff00112233445566778899';
      const key = '00112233445566778899aabbccddeeff';
      final resp = normalizeEmeLicenseResponse(<String, dynamic>{
        'licenseHex': '0xDEADBEEF',
        'keyMap': <String, String>{kid: key},
        'status': 'output-restricted',
        'messages': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'license-renewal', 'dataHex': '0102'},
        ],
      });
      expect(resp, isNotNull);
      expect(resp!.resolvedLicenseHex, 'deadbeef');
      expect(resp.keys.single.kidHex, kid);
      expect(resp.keys.single.keyHex, key);
      expect(resp.status, 'output-restricted');
      expect(resp.messages.single.type, 'license-renewal');
      expect(resp.messages.single.hex, '0102');

      final bytesResp = normalizeEmeLicenseResponse(Uint8List.fromList(<int>[1, 2, 3]));
      expect(bytesResp!.resolvedLicenseHex, '010203');
      final keySet = <MediaDrmKey>{MediaDrmKey.parse(kid, key)};
      final keysResp = normalizeEmeLicenseResponse(keySet);
      expect(keysResp!.keys, hasLength(1));
      final errResp = normalizeEmeLicenseResponse(<String, dynamic>{'error': 'denied'});
      expect(errResp!.error, 'denied');
    });
  });

  group('Platform CDM adapters/registry', () {
    test('selects FFmpeg external-key adapter when available and NoPlatform otherwise', () async {
      final ffmpegCaps = _caps(ffmpeg: true);
      final ext = ExternalKeyCdmAdapter(codecCapabilities: ffmpegCaps);
      expect(ext.available, isTrue);
      expect(ext.id, 'ffmpeg_external_keys');
      expect(ext.mode, 'external_keys');
      expect(ext.supportsExternalKeys, isTrue);
      expect(ext.supportsPlatformCdm, isFalse);
      expect(ext.supportsEncryptedMse, isTrue);
      expect(ext.keySystems, containsAll(<String>['widevine', 'fairplay', 'playready']));
      expect(ext.notes.toLowerCase(), contains('external'));

      final selected = PlatformCdmRegistry.select(capabilities: ffmpegCaps);
      expect(selected, isA<ExternalKeyCdmAdapter>());
      expect(selected.id, 'ffmpeg_external_keys');

      final unavailable = PlatformCdmRegistry.select(
        capabilities: MediaCodecCapabilities.fallback(),
      );
      expect(unavailable, isA<NoPlatformCdmAdapter>());
      expect(unavailable.available, isFalse);
      expect(unavailable.supportsPlatformCdm, isFalse);
      expect(unavailable.mode, 'none');

      final noPlatform = NoPlatformCdmAdapter(platform: 'linux');
      expect(noPlatform.available, isFalse);
      expect(await noPlatform.acquireLicense(
          const EmeHostRequest(id: 1, type: 'generateRequest')), isNull);

      // ExternalKey adapter resolve + applyKeys hits FFmpeg/MSE addKey path.
      const kid = 'aabbccddeeff00112233445566778899';
      const key = '00112233445566778899aabbccddeeff';
      final fake = FakeMseController();
      final req = EmeHostRequest(
        id: 1,
        type: 'generateRequest',
        keySystem: 'com.widevine.alpha',
        sessionId: 's1',
        initDataType: 'keyids',
        initDataHex: kid,
      );
      final response = await ext.acquireLicense(req,
          externalKeys: <MediaDrmKey>[MediaDrmKey.parse(kid, key)]);
      expect(response, isNotNull);
      expect(response!.keys.single.kidHex, kid);
      await ext.applyKeys(fake, response.keys);
      expect(fake.addKeyCalls.single['kid'], kid);
      expect(fake.addKeyCalls.single['key'], key);
    });

    test('probes native Android/Windows/Linux descriptors honestly', () {
      final caps = _caps(ffmpeg: true);
      final all = PlatformCdmRegistry.describeAll(
        capabilities: caps,
        platform: 'linux',
        environment: const <String, String>{},
        hasGStreamer: false,
      );
      final ids = all.map((a) => a.id).toList();
      expect(ids, containsAll(<String>[
        'ffmpeg_external_keys',
        'android_mediadrm',
        'windows_media_foundation',
        'linux_gstreamer',
      ]));
      final external = all.firstWhere((a) => a.id == 'ffmpeg_external_keys');
      expect(external.available, isTrue);
      final android = all.firstWhere((a) => a.id == 'android_mediadrm');
      expect(android.platformSupported, isFalse);
      expect(android.available, isFalse);
      expect(android.supportsPlatformCdm, isFalse);
      final windows = all.firstWhere((a) => a.id == 'windows_media_foundation');
      expect(windows.platformSupported, isFalse);
      expect(windows.available, isFalse);
      final gst = all.firstWhere((a) => a.id == 'linux_gstreamer');
      expect(gst.platformSupported, isTrue);
      expect(gst.available, isFalse);
      expect(gst.supportsPlatformCdm, isFalse);

      final androidProbe = PlatformCdmRegistry.androidAdapter(
        platform: 'android',
        environment: const <String, String>{},
        hasMedia3: true,
      );
      expect(androidProbe.platformSupported, isTrue);
      expect(androidProbe.platformDetected, isTrue);
      expect(androidProbe.available, isFalse);
      expect(androidProbe.notes.toLowerCase(), contains('not bundled'));

      final winProbe = PlatformCdmRegistry.windowsAdapter(
        platform: 'windows',
        environment: const <String, String>{},
        hasMediaFoundation: true,
        hasPlayReady: true,
      );
      expect(winProbe.platformSupported, isTrue);
      expect(winProbe.platformDetected, isTrue);
      expect(winProbe.available, isFalse);
      expect(winProbe.keySystems, contains('com.microsoft.playready'));

      final gstProbe = PlatformCdmRegistry.gstreamerAdapter(
        platform: 'linux',
        environment: const <String, String>{},
        hasGStreamer: true,
        hasFfmpegExternalKeys: true,
      );
      expect(gstProbe.platformDetected, isTrue);
      expect(gstProbe.available, isFalse);
      expect(gstProbe.supportsExternalKeys, isTrue);
      expect(gstProbe.notes.toLowerCase(), contains('ffmpeg'));
    });
  });

  group('EmeMsePlaybackBridge MSE flow', () {
    test('feeds fMP4 init/segments to native controller, maps source buffers, pumps events',
        () async {
      final engine = FakeEmeMseEngine();
      final created = <FakeMseController>[];
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: NoPlatformCdmAdapter(platform: 'linux'),
        controllerFactory: ({required String mime, required int sourceBufferId}) {
          final c = FakeMseController(
            mime: mime,
            primarySourceBufferId: sourceBufferId,
          );
          created.add(c);
          return c;
        },
      );
      addTearDown(bridge.dispose);

      const videoMime = 'video/mp4; codecs="avc1.42E01E, mp4a.40.2"';
      const audioMime = 'audio/mp4; codecs="mp4a.40.2"';
      final init = Uint8List.fromList(<int>[0, 0, 0, 24, 102, 116, 121, 112]);
      final seg1 = Uint8List.fromList(<int>[1, 2, 3, 4]);
      final seg2 = Uint8List.fromList(<int>[5, 6, 7]);
      final audio = Uint8List.fromList(<int>[9, 10]);

      engine.queueAddSourceBuffer(
          id: 1, mediaSourceId: 1, sourceBufferId: 1, mime: videoMime);
      engine.queueAppend(
          id: 2, mediaSourceId: 1, sourceBufferId: 1, mime: videoMime, bytes: init);
      engine.queueAppend(
          id: 3, mediaSourceId: 1, sourceBufferId: 1, mime: videoMime, bytes: seg1);
      engine.queueAddSourceBuffer(
          id: 4, mediaSourceId: 1, sourceBufferId: 2, mime: audioMime);
      engine.queueAppend(
          id: 5, mediaSourceId: 1, sourceBufferId: 2, mime: audioMime, bytes: audio);
      engine.queueAppend(
          id: 6, mediaSourceId: 1, sourceBufferId: 1, mime: videoMime, bytes: seg2);

      await bridge.pumpOnce();

      expect(created, hasLength(1));
      final c = created.single;
      expect(c.mime, videoMime);
      expect(c.appended, <Uint8List>[init, seg1, audio, seg2]);
      expect(c.appendCalls.map((e) => e['sourceBufferId']).toList(),
          <int>[1, 1, 2, 1]);
      expect(c.appendCalls.map((e) => e['mime']).toList(),
          <String>[videoMime, videoMime, audioMime, videoMime]);
      expect(c.addSourceBufferCalls, hasLength(1));
      expect(c.addSourceBufferCalls.single, <String, dynamic>{
        'id': 2,
        'mime': audioMime,
      });
      expect(bridge.controllerFor(1), same(c));
      expect(bridge.controllers, hasLength(1));
      expect(bridge.nativeSourceBufferId(1, 1), 1);
      expect(bridge.nativeSourceBufferId(1, 2), 2);
      expect(bridge.mseChunkCount, 4);
      expect(bridge.mseRequestCount, 6);
      expect(engine.drainMseCalls, 1);
      expect(engine.takeChunkCalls, 1);

      final kinds = engine.mseEvents.map((e) => e['kind']).toList();
      expect(kinds.first, 'sourceopen');
      expect(kinds.where((k) => k == 'updateend').length, 4);
      final updates =
          engine.mseEvents.where((e) => e['kind'] == 'updateend').toList();
      expect(updates.every((e) => '${e['detail']}'.contains('1.0') || '${e['detail']}'.contains('2.0') || '${e['detail']}'.contains('3.0') || '${e['detail']}'.contains('4.0')), isTrue);
      expect(updates.last['sourceBufferId'], 1);

      // remove / abort / changeType / endOfStream / sourceclose
      engine.queueMseRequest(<String, dynamic>{
        'id': 7,
        'type': 'remove',
        'mediaSourceId': 1,
        'sourceBufferId': 1,
        'start': 0.5,
        'end': 1.0,
        'mime': '',
        'detail': '',
      });
      engine.queueMseRequest(<String, dynamic>{
        'id': 8,
        'type': 'abort',
        'mediaSourceId': 1,
        'sourceBufferId': 1,
        'mime': '',
        'detail': '',
      });
      engine.queueMseRequest(<String, dynamic>{
        'id': 9,
        'type': 'changeType',
        'mediaSourceId': 1,
        'sourceBufferId': 1,
        'mime': videoMime,
        'detail': '',
      });
      engine.queueMseRequest(<String, dynamic>{
        'id': 10,
        'type': 'endOfStream',
        'mediaSourceId': 1,
        'sourceBufferId': 0,
        'detail': '',
      });
      await bridge.pumpOnce();
      expect(c.removeCalls.single['start'], 0.5);
      expect(c.removeCalls.single['end'], 1.0);
      expect(c.removeCalls.single['sourceBufferId'], 1);
      expect(c.abortCalls, <int?>[1]);
      expect(c.changeTypeCalls.single['mime'], videoMime);
      expect(c.endOfStreamCalls, <String?>[null]);
      final kinds2 = engine.mseEvents.map((e) => e['kind']).toList();
      expect(kinds2, contains('abort'));
      expect(kinds2, contains('sourceended'));

      await bridge.closeMediaSource(1);
      expect(c.closeCalled, isTrue);
      expect(c.disposed, isTrue);
      expect(engine.mseEvents.last['kind'], 'sourceclose');
      expect(bridge.controllerFor(1), isNull);

      bridge.dispose();
      expect(bridge.isDisposed, isTrue);
      final drainCount = engine.drainMseCalls;
      await bridge.pumpOnce();
      expect(engine.drainMseCalls, drainCount);
    });

    test('surfaces MSE decode/append errors via error events', () async {
      final engine = FakeEmeMseEngine();
      final c = FakeMseController();
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: NoPlatformCdmAdapter(platform: 'linux'),
        controllerFactory: ({required String mime, required int sourceBufferId}) => c,
      );
      addTearDown(bridge.dispose);
      const mime = 'video/mp4; codecs="avc1.42E01E"';
      engine.queueMseRequest(<String, dynamic>{
        'id': 1,
        'type': 'appendBuffer',
        'mediaSourceId': 1,
        'sourceBufferId': 1,
        'mime': mime,
        'detail': '',
      });
      engine.mseChunks.add(<String, dynamic>{
        'id': 1,
        'mediaSourceId': 1,
        'sourceBufferId': 1,
        'mime': mime,
        'dataHex': 'zz-not-hex',
      });
      await bridge.pumpOnce();
      expect(engine.mseEvents.last['kind'], 'error');
      expect('${engine.mseEvents.last['detail']}', contains('hex'));

      engine.queueAppend(
        id: 2,
        mediaSourceId: 1,
        sourceBufferId: 1,
        mime: mime,
        bytes: Uint8List.fromList(<int>[1, 2, 3]),
      );
      c.failNextAppend = true;
      await bridge.pumpOnce();
      expect(engine.mseEvents.last['kind'], 'error');
      expect('${engine.mseEvents.last['detail']}', contains('fake append failure'));
      expect(bridge.lastError, contains('fake append failure'));
    });

    test('poll interval start/stop/dispose cancels timer cleanly', () async {
      final engine = FakeEmeMseEngine();
      final c = FakeMseController();
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        pollInterval: const Duration(milliseconds: 5),
        cdmAdapter: NoPlatformCdmAdapter(platform: 'linux'),
        controllerFactory: ({required String mime, required int sourceBufferId}) => c,
      );
      const mime = 'video/mp4; codecs="avc1.42E01E"';
      engine.queueAddSourceBuffer(
          id: 1, mediaSourceId: 1, sourceBufferId: 1, mime: mime);
      engine.queueAppend(
        id: 2,
        mediaSourceId: 1,
        sourceBufferId: 1,
        mime: mime,
        bytes: Uint8List.fromList(<int>[4, 5, 6]),
      );
      bridge.start();
      expect(bridge.isPolling, isTrue);
      await _waitFor(() => c.appended.isNotEmpty);
      bridge.cancel();
      expect(bridge.isPolling, isFalse);
      await bridge.pumpOnce();
      final calls = engine.drainMseCalls;
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(engine.drainMseCalls, calls);
      bridge.stop();
      bridge.dispose();
    });
  });

  group('EmeMsePlaybackBridge EME flow', () {
    test('generateRequest -> license -> addKey -> key status/message/keystorechange',
        () async {
      const kid = 'aabbccddeeff00112233445566778899';
      const key = '00112233445566778899aabbccddeeff';
      const mime = 'video/mp4; codecs="avc1.42E01E"; encrypted';
      final engine = FakeEmeMseEngine();
      final c = FakeMseController(mime: mime);
      final captured = <EmeHostRequest>[];
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: ExternalKeyCdmAdapter(
          codecCapabilities: _caps(ffmpeg: true),
          platform: 'linux',
        ),
        controllerFactory: ({required String mime, required int sourceBufferId}) => c,
        onLicenseRequest: (req) async {
          captured.add(req);
          return EmeLicenseResponse(
            licenseHex: 'deadbeef',
            keys: <MediaDrmKey>[MediaDrmKey.parse(kid, key)],
            status: 'usable',
            messages: <EmeHostMessage>[
              EmeHostMessage(
                type: 'license-renewal',
                bytes: Uint8List.fromList(<int>[0x02, 0x03]),
              ),
            ],
          );
        },
      );
      addTearDown(bridge.dispose);

      final pssh = _psshBox(keyIds: <String>[kid]);
      engine.queueAddSourceBuffer(
          id: 1, mediaSourceId: 1, sourceBufferId: 1, mime: mime);
      engine.queueEmeRequest(<String, dynamic>{
        'id': 10,
        'type': 'generateRequest',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'eme-wv-1',
        'initDataType': 'cenc',
        'initDataHex': emeBytesToHex(pssh),
        'sessionType': 'temporary',
        'dataHex': '',
      });
      await bridge.pumpOnce();

      expect(captured, hasLength(1));
      expect(captured.single.id, 10);
      expect(captured.single.keySystem, 'com.widevine.alpha');
      expect(captured.single.keyIds, contains(kid));
      expect(engine.emeLicenses, hasLength(1));
      expect(engine.emeLicenses.single['id'], 10);
      expect(engine.emeLicenses.single['license'], 'deadbeef');
      expect(c.addKeyCalls, hasLength(1));
      expect(c.addKeyCalls.single['kid'], kid);
      expect(c.addKeyCalls.single['key'], key);
      expect(engine.keyStatuses.single, <String, dynamic>{
        'sessionId': 'eme-wv-1',
        'keyIdHex': kid,
        'status': 'usable',
      });
      expect(engine.messages.single, <String, dynamic>{
        'sessionId': 'eme-wv-1',
        'type': 'license-renewal',
        'message': '0203',
      });
      expect(engine.keystoreChanges, contains('eme-wv-1'));
      final status = bridge.status;
      expect(status.state, 'usable');
      expect(status.keyIds, contains(kid));
      expect(status.keyStatuses[kid], 'usable');
      expect(status.hasUsableKeys, isTrue);
      expect(status.encrypted, isTrue);
      expect(status.badgeLabel, contains('EME usable'));
      expect(bridge.knownKeys.map((k) => k.kidHex), contains(kid));
      expect(bridge.licenseRequestCount, 1);
      expect(bridge.emeRequestCount, 1);

      // Page update() request is acknowledged and then close() updates state.
      engine.queueEmeRequest(<String, dynamic>{
        'id': 11,
        'type': 'update',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'eme-wv-1',
        'initDataType': '',
        'initDataHex': '',
        'sessionType': 'temporary',
        'dataHex': 'aabbcc',
      });
      engine.queueEmeRequest(<String, dynamic>{
        'id': 12,
        'type': 'close',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'eme-wv-1',
        'initDataType': '',
        'initDataHex': '',
        'sessionType': 'temporary',
        'dataHex': '',
      });
      await bridge.pumpOnce();
      expect(engine.emeLicenses.map((e) => e['id']), containsAll(<int>[10, 11, 12]));
      expect(bridge.status.state, 'closed');
      expect(engine.emeErrors, isEmpty);
    });

    test('external key provider and key map resolve keys without a responder',
        () async {
      const kid = '00112233445566778899aabbccddeeff';
      const key = 'ffeeddccbbaa99887766554433221100';
      final engine = FakeEmeMseEngine();
      final c = FakeMseController();
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: NoPlatformCdmAdapter(platform: 'linux'),
        controllerFactory: ({required String mime, required int sourceBufferId}) => c,
        externalKeyProvider: (req) => <MediaDrmKey>[MediaDrmKey.parse(kid, key)],
      );
      addTearDown(bridge.dispose);
      engine.queueAddSourceBuffer(
          id: 1,
          mediaSourceId: 1,
          sourceBufferId: 1,
          mime: 'video/mp4; codecs="avc1.42E01E"; encrypted');
      engine.queueEmeRequest(<String, dynamic>{
        'id': 20,
        'type': 'generateRequest',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'eme-wv-2',
        'initDataType': 'keyids',
        'initDataHex': kid,
        'sessionType': 'temporary',
        'dataHex': '',
      });
      await bridge.pumpOnce();
      expect(engine.emeLicenses.single['id'], 20);
      expect(engine.emeLicenses.single['license'], '');
      expect(c.addKeyCalls.single['kid'], kid);
      expect(engine.keyStatuses.single['status'], 'usable');
      expect(bridge.status.state, 'usable');

      // keyMap path with no externalKeyProvider
      final engine2 = FakeEmeMseEngine();
      final c2 = FakeMseController();
      final bridge2 = EmeMsePlaybackBridge(
        engine: engine2,
        cdmAdapter: ExternalKeyCdmAdapter(
          codecCapabilities: _caps(ffmpeg: true),
          platform: 'linux',
        ),
        controllerFactory: ({required String mime, required int sourceBufferId}) => c2,
        keyMap: <String, String>{kid: key},
      );
      addTearDown(bridge2.dispose);
      engine2.queueAddSourceBuffer(
          id: 1,
          mediaSourceId: 1,
          sourceBufferId: 1,
          mime: 'video/mp4; codecs="avc1.42E01E"; encrypted');
      engine2.queueEmeRequest(<String, dynamic>{
        'id': 21,
        'type': 'generateRequest',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'eme-wv-3',
        'initDataType': 'keyids',
        'initDataHex': kid,
        'sessionType': 'temporary',
        'dataHex': '',
      });
      await bridge2.pumpOnce();
      expect(c2.addKeyCalls.single['kid'], kid);
      expect(engine2.keyStatuses.single['status'], 'usable');
    });

    test('license error path calls jsEmeError and surfaces status error', () async {
      final engine = FakeEmeMseEngine();
      final c = FakeMseController();
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: ExternalKeyCdmAdapter(
          codecCapabilities: _caps(ffmpeg: true),
          platform: 'linux',
        ),
        controllerFactory: ({required String mime, required int sourceBufferId}) => c,
        onLicenseRequest: (req) async {
          throw StateError('license denied by test responder');
        },
      );
      addTearDown(bridge.dispose);
      engine.queueEmeRequest(<String, dynamic>{
        'id': 30,
        'type': 'generateRequest',
        'keySystem': 'com.microsoft.playready',
        'sessionId': 'eme-pr-1',
        'initDataType': 'cenc',
        'initDataHex': emeBytesToHex(_psshBox(systemId: playReadySystemId)),
        'sessionType': 'temporary',
        'dataHex': '',
      });
      await bridge.pumpOnce();
      expect(engine.emeLicenses, isEmpty);
      expect(engine.emeErrors, hasLength(1));
      expect(engine.emeErrors.single['id'], 30);
      expect('${engine.emeErrors.single['message']}',
          contains('license denied by test responder'));
      expect(bridge.status.state, 'error');
      expect(bridge.status.hasError, isTrue);
      expect(bridge.status.badgeLabel, contains('EME error'));
      expect(bridge.lastError, contains('license denied'));
      expect(c.addKeyCalls, isEmpty);

      // Structured error map from responder.
      final engine2 = FakeEmeMseEngine();
      final bridge2 = EmeMsePlaybackBridge(
        engine: engine2,
        cdmAdapter: NoPlatformCdmAdapter(platform: 'linux'),
        controllerFactory: ({required String mime, required int sourceBufferId}) =>
            FakeMseController(),
        onLicenseRequest: (req) async => <String, dynamic>{'error': 'entitlement missing'},
      );
      addTearDown(bridge2.dispose);
      engine2.queueEmeRequest(<String, dynamic>{
        'id': 31,
        'type': 'generateRequest',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'eme-wv-err',
        'initDataType': 'keyids',
        'initDataHex': 'aabbccddeeff00112233445566778899',
        'sessionType': 'temporary',
        'dataHex': '',
      });
      await bridge2.pumpOnce();
      expect(engine2.emeErrors.single['id'], 31);
      expect('${engine2.emeErrors.single['message']}', contains('entitlement missing'));
    });

    test('key add failure emits internal-error key status and emeError', () async {
      const kid = 'aabbccddeeff00112233445566778899';
      const key = '00112233445566778899aabbccddeeff';
      final engine = FakeEmeMseEngine();
      final c = FakeMseController();
      c.failNextAddKey = true;
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: NoPlatformCdmAdapter(platform: 'linux'),
        controllerFactory: ({required String mime, required int sourceBufferId}) => c,
        onLicenseRequest: (req) async => EmeLicenseResponse(
          licenseHex: 'cafe',
          keys: <MediaDrmKey>[MediaDrmKey.parse(kid, key)],
        ),
      );
      addTearDown(bridge.dispose);
      engine.queueMseRequest(<String, dynamic>{
        'id': 1,
        'type': 'addSourceBuffer',
        'mediaSourceId': 1,
        'sourceBufferId': 1,
        'mime': 'video/mp4; codecs="avc1.42E01E"; encrypted',
        'detail': '',
      });
      engine.queueEmeRequest(<String, dynamic>{
        'id': 40,
        'type': 'generateRequest',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'eme-wv-fail',
        'initDataType': 'keyids',
        'initDataHex': kid,
        'sessionType': 'temporary',
        'dataHex': '',
      });
      await bridge.pumpOnce();
      expect(engine.keyStatuses.single['status'], 'internal-error');
      expect(engine.emeErrors.single['id'], 40);
      expect('${engine.emeErrors.single['message']}', contains('fake addKey failure'));
      expect(bridge.status.state, 'error');
      expect(bridge.status.hasError, isTrue);
    });

    test('update JSON license keys map to addKey and unknown/events helpers work',
        () async {
      const kid = '11112222333344445555666677778888';
      const key = '88887777666655554444333322221111';
      final engine = FakeEmeMseEngine();
      final c = FakeMseController();
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: NoPlatformCdmAdapter(platform: 'linux'),
        controllerFactory: ({required String mime, required int sourceBufferId}) => c,
      );
      addTearDown(bridge.dispose);
      engine.queueAddSourceBuffer(
          id: 1,
          mediaSourceId: 1,
          sourceBufferId: 1,
          mime: 'video/mp4; codecs="avc1.42E01E"; encrypted');
      engine.queueMseRequest(<String, dynamic>{
        'id': 2,
        'type': 'setDuration',
        'mediaSourceId': 1,
        'sourceBufferId': 0,
        'start': 0,
        'end': 12.5,
        'detail': '',
      });
      final updateJson = jsonEncode(<String, dynamic>{
        'keys': <Map<String, String>>[
          <String, String>{'kid': kid, 'key': key},
        ],
      });
      engine.queueEmeRequest(<String, dynamic>{
        'id': 50,
        'type': 'generateRequest',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'eme-upd',
        'initDataType': 'keyids',
        'initDataHex': kid,
        'sessionType': 'temporary',
        'dataHex': '',
      });
      engine.queueEmeRequest(<String, dynamic>{
        'id': 51,
        'type': 'update',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'eme-upd',
        'initDataType': '',
        'initDataHex': '',
        'sessionType': 'temporary',
        'dataHex': emeBytesToHex(utf8.encode(updateJson)),
      });
      await bridge.pumpOnce();
      // generateRequest has no responder -> error; override for update test.
      expect(engine.emeErrors.single['id'], 50);
      // update still parses keys from JSON and adds them.
      expect(c.addKeyCalls.single['kid'], kid);
      expect(c.setDurationCalls, <double>[12.5]);

      expect(bridge.emitEmeEncrypted(7, <int>[0xaa, 0xbb]),
          0);
      expect(engine.encryptedEvents.single, <String, dynamic>{
        'domId': 7,
        'initDataType': 'cenc',
        'initData': 'aabb',
      });
      expect(bridge.emitEmeMessage('eme-upd', 'license-release', 'ff00'), 0);
      expect(engine.messages.single['message'], 'ff00');
      expect(bridge.emitEmeKeyStatus('eme-upd', kid, 'output-restricted'), 0);
      expect(bridge.keyStatuses.last.status, 'output-restricted');
      expect(bridge.emitEmeKeystorechange('eme-upd'), 0);
    });
  });

  group('EmeMsePlaybackBridge real native integration', () {
    test('native MsePlayerController addKey encrypted fMP4 via bridge', timeout: const Timeout(Duration(minutes: 2)), () async {
      if (!mseSupported || !mseEncryptedSupported) {
        stderr.writeln('encrypted MSE symbols missing; skipping native bridge test');
        return;
      }
      if (!_haveFfmpeg()) {
        stderr.writeln('ffmpeg missing; skipping native bridge test');
        return;
      }
      final dir = Directory.systemTemp.createTempSync('rb_eme_bridge_native_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      const key = '00112233445566778899aabbccddeeff';
      const kid = 'aabbccddeeff00112233445566778899';
      const mime = 'video/mp4; codecs="avc1.42E01E"; encrypted';
      final full = _makeEncryptedFragmentedClip(dir, key, kid);
      final parts = _splitFmp4(full);
      expect(parts.init, isNotEmpty);
      expect(parts.segments, isNotEmpty);

      final engine = FakeEmeMseEngine();
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: ExternalKeyCdmAdapter(
          codecCapabilities: _caps(ffmpeg: true),
          platform: 'linux',
        ),
        // Real default MsePlayerController.
        onLicenseRequest: (req) async => EmeLicenseResponse(
          licenseHex: '',
          keys: <MediaDrmKey>[MediaDrmKey.parse(kid, key)],
        ),
      );
      addTearDown(bridge.dispose);
      engine.queueAddSourceBuffer(
          id: 1, mediaSourceId: 1, sourceBufferId: 1, mime: mime);
      var id = 2;
      engine.queueAppend(
          id: id++,
          mediaSourceId: 1,
          sourceBufferId: 1,
          mime: mime,
          bytes: parts.init);
      for (final seg in parts.segments) {
        engine.queueAppend(
            id: id++,
            mediaSourceId: 1,
            sourceBufferId: 1,
            mime: mime,
            bytes: seg);
      }
      engine.queueEmeRequest(<String, dynamic>{
        'id': 100,
        'type': 'generateRequest',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'eme-native',
        'initDataType': 'keyids',
        'initDataHex': kid,
        'sessionType': 'temporary',
        'dataHex': '',
      });
      await bridge.pumpOnce();
      final controller = bridge.controllerFor(1);
      expect(controller, isNotNull);
      expect(controller, isA<MsePlayerController>());
      expect(engine.emeErrors, isEmpty);
      expect(controller!.keyCount, 1);
      expect(controller.error, isNull);
      expect(controller.encrypted, isTrue);
      expect(controller.tempPath, isNotNull);
      expect(File(controller.tempPath!).existsSync(), isTrue);
      expect(engine.keyStatuses.single['status'], 'usable');
      expect(bridge.status.state, 'usable');
    });
  });

  group('UI badge', () {
    testWidgets('EmeStatusBadge renders EME usable/error and CDM capability text',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Column(
            children: <Widget>[
              EmeStatusBadge(
                status: _snapshot(
                  state: 'usable',
                  keySystem: 'com.widevine.alpha',
                  keyIds: const <String>['aabbccddeeff00112233445566778899'],
                  keyStatuses: const <String, String>{
                    'aabbccddeeff00112233445566778899': 'usable',
                  },
                ),
              ),
              EmeStatusBadge(
                status: _snapshot(
                  state: 'error',
                  keySystem: 'com.widevine.alpha',
                  error: 'denied',
                ),
              ),
              EmeStatusBadge(
                status: _snapshot(
                  state: 'idle',
                  cdmId: 'none',
                  cdmDisplayName: 'No CDM',
                  cdmMode: 'none',
                  cdmAvailable: false,
                  externalKeys: false,
                ),
              ),
              PlayerCapabilityBadge(
                capabilities: _caps(ffmpeg: true),
                emeLabel: 'EME usable',
              ),
            ],
          ),
        ),
      ));
      expect(find.textContaining('EME usable'), findsWidgets);
      expect(find.textContaining('EME error'), findsOneWidget);
      expect(find.textContaining('No CDM'), findsOneWidget);
      expect(find.textContaining('FFmpeg'), findsOneWidget);
    });

    testWidgets('EmeStatusBadge listens to live bridge status',
        (tester) async {
      const kid = 'aabbccddeeff00112233445566778899';
      const key = '00112233445566778899aabbccddeeff';
      final engine = FakeEmeMseEngine();
      final bridge = EmeMsePlaybackBridge(
        engine: engine,
        cdmAdapter: ExternalKeyCdmAdapter(
          codecCapabilities: _caps(ffmpeg: true),
          platform: 'linux',
        ),
        controllerFactory: ({required String mime, required int sourceBufferId}) =>
            FakeMseController(),
        onLicenseRequest: (req) async => EmeLicenseResponse(
          licenseHex: 'ab',
          keys: <MediaDrmKey>[MediaDrmKey.parse(kid, key)],
        ),
      );
      addTearDown(bridge.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: EmeStatusBadge(bridge: bridge)),
      ));
      expect(find.textContaining('CDM'), findsOneWidget);
      engine.queueEmeRequest(<String, dynamic>{
        'id': 1,
        'type': 'generateRequest',
        'keySystem': 'com.widevine.alpha',
        'sessionId': 'eme-ui',
        'initDataType': 'keyids',
        'initDataHex': kid,
        'sessionType': 'temporary',
        'dataHex': '',
      });
      await bridge.pumpOnce();
      await tester.pump();
      expect(find.textContaining('EME usable'), findsOneWidget);
    });
  });
}
