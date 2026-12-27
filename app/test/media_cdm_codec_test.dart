import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/media/media_capabilities.dart';
import 'package:rust_browser/media/mse_player.dart';

bool _haveFfmpeg() {
  try {
    final result = Process.runSync('ffmpeg', ['-version']);
    return result.exitCode == 0;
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
  if (firstMoof < 0) {
    return _Fmp4Parts(Uint8List(0), <Uint8List>[bytes]);
  }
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
  final result = Process.runSync('ffmpeg', [
    '-v', 'error', '-y',
    '-f', 'lavfi', '-i', 'testsrc2=size=160x90:rate=15:duration=2',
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('MediaCodecCapabilities parses native JSON and degrades gracefully', () {
    final json = jsonEncode(<String, Object?>{
      'backend': 'ffmpeg',
      'ffmpegAvailable': true,
      'video': <String, bool>{
        'h264': true,
        'hevc': false,
        'vp9': true,
        'av1': true,
      },
      'audio': <String, bool>{
        'aac': true,
        'opus': true,
        'mp3': true,
        'ac3': true,
        'eac3': true,
        'flac': true,
      },
      'containers': <String, bool>{
        'mp4': true,
        'webm': true,
        'mkv': true,
        'hls': true,
        'dash': true,
      },
      'drm': <String, Object?>{
        'widevine': <String, Object?>{
          'available': true,
          'mode': 'external_keys',
          'externalKeys': true,
          'decrypt': true,
          'platformCdm': false,
          'softwareCdm': 'wvd_l3',
        },
        'fairplay': <String, Object?>{
          'available': true,
          'mode': 'external_keys',
          'externalKeys': true,
          'decrypt': true,
          'platformCdm': false,
        },
        'playready': <String, Object?>{
          'available': true,
          'mode': 'external_keys',
          'externalKeys': true,
          'decrypt': true,
          'platformCdm': false,
        },
      },
      'platformCdm': <String, Object?>{
        'available': false,
        'systems': <String>[],
        'note': 'external keys only',
      },
      'supportsEncryptedMse': true,
    });
    final caps = MediaCodecCapabilities.fromJsonString(json);
    expect(caps.ffmpegAvailable, isTrue);
    expect(caps.supportsVideo('h264'), isTrue);
    expect(caps.supportsVideo('avc'), isTrue);
    expect(caps.supportsVideo('hevc'), isFalse);
    expect(caps.supportsAudio('aac'), isTrue);
    expect(caps.supportsAudio('ec-3'), isTrue);
    expect(caps.supportsContainer('webm'), isTrue);
    expect(caps.supportsDrm('widevine', externalKeysOnly: true), isTrue);
    expect(caps.drmSystem('widevine')?.softwareCdm, isTrue);
    expect(caps.drmSystem('fairplay')?.platformCdm, isFalse);
    expect(caps.anyPlatformCdm, isFalse);
    expect(caps.supportsEncryptedMse, isTrue);
    expect(caps.externalKeyDrmSystems, containsAll(<String>['widevine', 'fairplay', 'playready']));
    expect(mediaCapabilityBadgeText(caps), contains('FFmpeg'));
    expect(mediaCapabilityBadgeText(caps), contains('Widevine'));

    final fallback = MediaCodecCapabilities.fromJsonString('{not valid json');
    expect(fallback.backend, 'unavailable');
    expect(fallback.ffmpegAvailable, isFalse);
    expect(fallback.supportsVideo('h264'), isFalse);
    expect(fallback.drmSystem('widevine')?.available, isFalse);
    expect(mediaCapabilityBadgeText(fallback), contains('Unavailable'));
  });

  test('MediaDrmKey validates 16-byte hex key ids and content keys', () {
    final key = MediaDrmKey.parse(
      'AABBCCDDEEFF00112233445566778899',
      '0x00112233445566778899AABBCCDDEEFF',
    );
    expect(key.kidHex, 'aabbccddeeff00112233445566778899');
    expect(key.keyHex, '00112233445566778899aabbccddeeff');
    expect(key.kidBytes.length, 16);
    expect(key.keyBytes.length, 16);
    expect(() => MediaDrmKey.parse('abcd', key.keyHex), throwsFormatException);
    expect(() => MediaDrmKey.parse(key.kidHex, 'zz112233445566778899aabbccddeeff'),
        throwsFormatException);
    expect(() => MediaDrmKey.parse(key.kidHex, '${key.keyHex}00'),
        throwsFormatException);
  });

  test('platform backend registry selects FFmpeg and describes native options',
      () async {
    final caps = probeMediaCodecCapabilities(refresh: true);
    expect(caps.backend, isNotEmpty);
    if (caps.ffmpegAvailable) {
      expect(caps.supportsVideo('h264'), isTrue);
      expect(caps.supportsAudio('aac'), isTrue);
      expect(caps.supportsContainer('mp4'), isTrue);
      expect(caps.supportsDrm('widevine', externalKeysOnly: true), isTrue);
      expect(caps.anyPlatformCdm, isFalse);
    }

    final backend = MediaBackendRegistry.current();
    expect(backend.id, 'ffmpeg');
    expect(backend, isA<FfmpegMediaBackend>());
    expect(MediaBackendRegistry.current(), same(backend));
    expect(backend.codecCapabilities.backend, isNotEmpty);

    final all = MediaBackendRegistry.describeAll();
    expect(
      all.map((c) => c.id),
      containsAll(<String>['ffmpeg', 'exoplayer', 'media_foundation', 'gstreamer']),
    );
    final ffmpeg = all.firstWhere((c) => c.id == 'ffmpeg');
    expect(ffmpeg.integrated, isTrue);
    expect(ffmpeg.supportsMse, isTrue);
    expect(ffmpeg.supportsPlatformCdm, isFalse);
    final exo = all.firstWhere((c) => c.id == 'exoplayer');
    expect(exo.platform, 'android');
    expect(exo.platformSupported, Platform.isAndroid);
    expect(exo.integrated, isFalse);

    await backend.play('/tmp/example.mp4');
    await backend.appendMse(
      Uint8List.fromList(<int>[1, 2, 3, 4]),
      mime: 'video/mp4',
    );
    await backend.addKey(
      'aabbccddeeff00112233445566778899',
      '00112233445566778899aabbccddeeff',
    );
    final impl = backend as FfmpegMediaBackend;
    expect(impl.playing, isTrue);
    expect(impl.currentSource, '/tmp/example.mp4');
    expect(impl.appendedChunks, 1);
    expect(impl.appendedBytes, 4);
    expect(impl.keys, hasLength(1));
    await backend.dispose();
    MediaBackendRegistry.resetForTesting();
  });

  test('MsePlayerController decrypts encrypted fMP4 with addKey',
      timeout: const Timeout(Duration(minutes: 2)), () async {
    if (!mseSupported || !mseEncryptedSupported) {
      stderr.writeln('encrypted MSE symbols missing from engine library; skipping');
      return;
    }
    if (!_haveFfmpeg()) {
      stderr.writeln('ffmpeg missing; skipping encrypted MSE test');
      return;
    }
    final dir = Directory.systemTemp.createTempSync('rb_mse_drm_flutter_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    const key = '00112233445566778899aabbccddeeff';
    const kid = 'aabbccddeeff00112233445566778899';
    const wrongKey = 'ffeeddccbbaa99887766554433221100';
    final full = _makeEncryptedFragmentedClip(dir, key, kid);
    final parts = _splitFmp4(full);
    expect(parts.init, isNotEmpty);
    expect(parts.segments, isNotEmpty);

    final controller = MsePlayerController(
      mime: 'video/mp4; codecs="avc1.42E01E"; encrypted',
      width: 160,
      height: 90,
      autoPlay: true,
    );
    addTearDown(() {
      controller.dispose();
    });
    expect(controller.sessionReady, isTrue);
    expect(controller.supportsEncrypted, isTrue);
    expect(controller.codecCapabilities.backend, isNotEmpty);
    await expectLater(
      controller.addKey('not-hex', 'not-hex'),
      throwsFormatException,
    );

    final frames = <Uint8List>[];
    final sub = controller.frameStream.listen(frames.add);
    addTearDown(sub.cancel);

    await controller.appendBuffer(parts.init);
    for (final segment in parts.segments) {
      await controller.appendBuffer(segment);
    }
    expect(controller.encrypted, isTrue);
    expect(controller.tempPath, isNull, reason: 'ciphertext must not be exposed');
    expect(controller.error, isNotNull);

    // A wrong key must produce a clear decryption error.
    await expectLater(
      controller.addKey(kid, wrongKey),
      throwsA(
        isA<StateError>().having(
          (e) => e.message.toLowerCase(),
          'message',
          contains('decrypt'),
        ),
      ),
    );
    expect(controller.error, isNotNull);

    await controller.addKey(kid, key);
    expect(controller.error, isNull);
    expect(controller.encrypted, isTrue);
    expect(controller.keyCount, 1);
    expect(controller.tempPath, isNotNull);
    expect(File(controller.tempPath!).existsSync(), isTrue);

    for (var i = 0; i < 200 && frames.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(frames, isNotEmpty, reason: 'no decrypted MSE frames in time');
    expect(frames.first.length, 160 * 90 * 4);
    expect(frames.first.any((b) => b != 0), isTrue);

    final pathBeforeClose = controller.tempPath!;
    await controller.close();
    expect(File(pathBeforeClose).existsSync(), isFalse);
  });
}
