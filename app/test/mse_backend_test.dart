import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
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

Uint8List _makeFragmentedClip(Directory dir) {
  final path = '${dir.path}/frag.mp4';
  final result = Process.runSync('ffmpeg', [
    '-v', 'error', '-y',
    '-f', 'lavfi', '-i', 'testsrc2=size=160x90:rate=15:duration=2',
    '-f', 'lavfi', '-i', 'sine=frequency=440:duration=2',
    '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p',
    '-g', '15', '-keyint_min', '15', '-sc_threshold', '0',
    '-c:a', 'aac', '-b:a', '64k', '-shortest',
    '-movflags', 'frag_keyframe+empty_moov+default_base_moof',
    '-f', 'mp4', path,
  ]);
  if (result.exitCode != 0) {
    throw StateError('ffmpeg failed: ${result.stderr}');
  }
  return File(path).readAsBytesSync();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('MSE capability probing uses native FFmpeg-backed symbols', () {
    if (!mseSupported) {
      stderr.writeln('MSE symbols missing from engine library; skipping');
      return;
    }
    expect(
      mseIsTypeSupported('video/mp4; codecs="avc1.42E01E, mp4a.40.2"'),
      isTrue,
    );
    expect(mseIsTypeSupported('audio/mp4; codecs="mp4a.40.2"'), isTrue);
    expect(mseIsTypeSupported('video/webm; codecs="vp9, opus"'), isTrue);
    expect(mseIsTypeSupported('video/mp4; codecs="vp9"'), isFalse);
    expect(mseIsTypeSupported('video/unknown'), isFalse);
    expect(mseIsTypeSupported('video/mp4; codecs="bogus"'), isFalse);
    expect(mseIsTypeSupported(''), isFalse);
  });

  test('MsePlayerController appends fMP4 chunks and decodes frames', timeout: const Timeout(Duration(minutes: 2)), () async {
    if (!mseSupported) {
      stderr.writeln('MSE symbols missing from engine library; skipping');
      return;
    }
    if (!_haveFfmpeg()) {
      stderr.writeln('ffmpeg missing; skipping MSE playback test');
      return;
    }
    final dir = Directory.systemTemp.createTempSync('rb_mse_flutter_');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    final full = _makeFragmentedClip(dir);
    final parts = _splitFmp4(full);
    expect(parts.init, isNotEmpty);
    expect(parts.segments, isNotEmpty);

    final controller = MsePlayerController(
      width: 160,
      height: 90,
      autoPlay: true,
    );
    addTearDown(() {
      controller.dispose();
    });
    expect(controller.sessionReady, isTrue);
    expect(controller.sessionId, isNotNull);
    expect(controller.error, isNull);

    final frames = <Uint8List>[];
    final sub = controller.frameStream.listen(frames.add);
    await controller.appendBuffer(parts.init);
    final tempPath = controller.tempPath;
    expect(tempPath, isNotNull);
    expect(File(tempPath!).existsSync(), isTrue);
    expect(File(tempPath).lengthSync(), parts.init.length);

    for (final segment in parts.segments) {
      await controller.appendBuffer(segment);
    }
    expect(
      File(tempPath).lengthSync(),
      full.length,
      reason: 'init + media segments should reconstruct the fMP4 file',
    );
    expect(controller.state?.bytesWritten, full.length);
    expect(controller.state?.chunks, 1 + parts.segments.length);
    expect(controller.decoding, isTrue);
    expect(controller.readyState, 'open');

    // FFmpeg startup can be slow on emulated / PRoot hosts; poll for the
    // first decoded frame and verify it also arrived on the frame stream.
    for (var i = 0; i < 200 && frames.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    await sub.cancel();
    expect(frames, isNotEmpty, reason: 'no MSE frames decoded in time');
    final frame = frames.first;
    expect(frame.length, 160 * 90 * 4);
    expect(frame.any((b) => b != 0), isTrue);
    expect(controller.lastFrameBytes, isNotNull);

    await controller.removeRange(0.2, 0.5);
    expect(controller.state?.buffered, isNotEmpty);
    await controller.endOfStream();
    expect(controller.readyState, 'ended');
    expect(controller.durationMs, greaterThan(1000));
    expect(controller.state?.width, 160);
    expect(controller.state?.height, 90);

    final pathBeforeClose = controller.tempPath!;
    await controller.close();
    expect(controller.isClosed, isTrue);
    expect(File(pathBeforeClose).existsSync(), isFalse);
    await expectLater(
      controller.appendBuffer(Uint8List.fromList(<int>[1, 2, 3])),
      throwsStateError,
    );
  });

  test('MsePlayerController surfaces native errors and MseSegmentPlayer wraps it',
      () async {
    if (!mseSupported) {
      stderr.writeln('MSE symbols missing from engine library; skipping');
      return;
    }
    final controller = MsePlayerController(autoPlay: false);
    addTearDown(() => controller.dispose());
    await expectLater(
      controller.appendBuffer(
        Uint8List.fromList(<int>[0, 1, 2, 3]),
        mime: 'video/bogus',
        sourceBufferId: 2,
      ),
      throwsStateError,
    );
    expect(controller.error, isNotNull);
    expect(controller.error!.toLowerCase(), contains('unsupported'));
    await controller.close();

    final segmentPlayer = MseSegmentPlayer(autoPlay: false);
    addTearDown(() => segmentPlayer.dispose());
    expect(segmentPlayer.controller.sessionReady, isTrue);
    await expectLater(
      segmentPlayer.removeRange(-1.0, 1.0),
      throwsStateError,
    );
    await segmentPlayer.close();
    expect(segmentPlayer.controller.isClosed, isTrue);
  });
}
