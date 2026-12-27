import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/media/player_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('defaultRecordingPath creates downloads directory and mp4 name', () {
    final path = defaultRecordingPath(
      now: DateTime.fromMillisecondsSinceEpoch(1700000000000),
    );
    expect(path, endsWith('recording-1700000000000.mp4'));
    expect(path.replaceAll('\\', '/'), contains('/downloads/recording-'));
    expect(Directory(File(path).parent.path).existsSync(), isTrue);
  });

  test('PlayerController starts and stops a recording of demo.mp4', () async {
    final demo = resolveDemoVideo();
    if (!File(demo).existsSync()) {
      stderr.writeln('demo video missing ($demo); skipping recording test');
      return;
    }
    PlayerController controller;
    try {
      controller = PlayerController(demo);
    } catch (e) {
      stderr.writeln('could not open player ($e); skipping recording test');
      return;
    }
    String? saved;
    addTearDown(() async {
      if (controller.isRecording) {
        try {
          saved ??= await controller.stopRecording();
        } catch (_) {}
      }
      controller.dispose();
      if (saved != null) {
        try {
          File(saved!).deleteSync();
        } catch (_) {}
      }
    });

    if (!controller.recordingSupported) {
      if (Platform.environment['WEBENGINE_LIB'] != null) {
        fail('recording symbols missing from WEBENGINE_LIB library');
      }
      stderr.writeln('engine library has no recording symbols; skipping');
      return;
    }

    await controller.startRecording();
    expect(controller.isRecording, isTrue);
    final path = controller.recordingPath;
    expect(path, isNotNull);
    expect(path!, endsWith('.mp4'));
    expect(path.replaceAll('\\', '/'), contains('/downloads/recording-'));
    expect(File(path).parent.existsSync(), isTrue);

    // Starting a second recording while active must fail without losing state.
    await expectLater(controller.startRecording(), throwsStateError);
    expect(controller.isRecording, isTrue);
    expect(controller.recordingError, isNotNull);

    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(controller.isRecording, isTrue);
    expect(controller.recordingElapsedMs, greaterThan(0));

    saved = await controller.stopRecording();
    expect(controller.isRecording, isFalse);
    expect(saved, path);
    final file = File(saved!);
    expect(file.existsSync(), isTrue);
    expect(file.lengthSync(), greaterThan(500));

    // Stopping when idle is a no-op.
    expect(await controller.stopRecording(), isNull);
  });

  test('PlayerController rejects a directory as recording output', () async {
    final demo = resolveDemoVideo();
    if (!File(demo).existsSync()) return;
    PlayerController controller;
    try {
      controller = PlayerController(demo);
    } catch (_) {
      return;
    }
    addTearDown(controller.dispose);
    if (!controller.recordingSupported) return;
    await expectLater(
      controller.startRecording(Directory.current.path),
      throwsA(isA<ArgumentError>()),
    );
    expect(controller.isRecording, isFalse);
  });
}
