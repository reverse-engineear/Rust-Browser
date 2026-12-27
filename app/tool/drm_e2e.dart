// End-to-end tests for the download pipelines:
//
//  1. DASH + Widevine L3: mock license server (fresh WVD, CENC video+audio with
//     two keys, license protocol) -> DrmDownloader.run -> muxed MP4.
//  2. HLS clear (MPEG-TS, master playlist with audio+video in one variant).
//  3. HLS AES-128 with separate video/audio playlists, key URI + segment
//     decryption in Rust, audio+video mux.
//  4. HLS SAMPLE-AES (fMP4/cbcs) with separate audio/video playlists, identity
//     key URIs, FFmpeg CENC decryption (fixtures in testdata/sample_aes,
//     generated with shaka-packager).
//
// Run from app/:  WEBENGINE_LIB=... dart run tool/drm_e2e.dart

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:rust_browser/drm/drm_downloader.dart';

Future<void> _runFfmpeg(List<String> args) async {
  final res = await Process.run('ffmpeg', ['-v', 'error', '-y', ...args]);
  if (res.exitCode != 0) {
    throw StateError('ffmpeg failed (${res.exitCode}): ${res.stderr}');
  }
}

List<int> _hexDecode(String hex) {
  final out = <int>[];
  for (var i = 0; i + 1 < hex.length; i += 2) {
    out.add(int.parse(hex.substring(i, i + 2), radix: 16));
  }
  return out;
}

Future<void> verifyOutput(String path, {required String label, bool needAudio = true}) async {
  final file = File(path);
  if (!file.existsSync() || file.lengthSync() == 0) {
    throw StateError('$label: output missing/empty: $path');
  }
  final probe = await Process.run('ffprobe', [
    '-v',
    'error',
    '-show_entries',
    'format=duration',
    '-of',
    'default=nw=1:nk=1',
    path,
  ]);
  final duration = probe.stdout.toString().trim();
  stdout.writeln('  [$label] ffprobe duration=$duration exit=${probe.exitCode}');
  if (probe.exitCode != 0 || (double.tryParse(duration) ?? 0) <= 0.5) {
    throw StateError('$label: invalid media duration');
  }
  final streamsRes = await Process.run('ffprobe', [
    '-v',
    'error',
    '-show_entries',
    'stream=codec_type,codec_name',
    '-of',
    'csv=p=0',
    path,
  ]);
  final streams = streamsRes.stdout.toString().trim();
  stdout.writeln('  [$label] streams:\n$streams');
  if (!streams.contains('video')) {
    throw StateError('$label: no video stream: $streams');
  }
  if (needAudio && !streams.contains('audio')) {
    throw StateError('$label: no audio stream: $streams');
  }
  final frame = await Process.run(
    'ffmpeg',
    ['-v', 'error', '-i', path, '-frames:v', '1', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'],
    stdoutEncoding: null,
  );
  final bytes = frame.stdout as List<int>;
  final nonZero = bytes.any((b) => b != 0);
  stdout.writeln('  [$label] decoded frame bytes=${bytes.length} nonZero=$nonZero');
  if (frame.exitCode != 0 || !nonZero) {
    throw StateError('$label: decoded frame check failed');
  }
}

Future<Directory> generateHlsFixtures(Directory root) async {
  // 1. Clear HLS: one muxed video+audio TS media playlist, master wrapper.
  final clear = Directory('${root.path}/clear')..createSync(recursive: true);
  await _runFfmpeg([
    '-f', 'lavfi', '-i', 'testsrc2=size=160x90:rate=15:duration=3',
    '-f', 'lavfi', '-i', 'sine=frequency=440:duration=3',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-g', '15', '-keyint_min', '15',
    '-sc_threshold', '0', '-c:a', 'aac', '-b:a', '96k',
    '-f', 'hls', '-hls_time', '1', '-hls_playlist_type', 'vod',
    '-hls_segment_filename', '${clear.path}/seg%d.ts',
    '${clear.path}/playlist.m3u8',
  ]);
  File('${clear.path}/sub0.vtt').writeAsStringSync(
    'WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nHello subtitle\n',
  );
  File('${clear.path}/subs.m3u8').writeAsStringSync(
    '#EXTM3U\n'
    '#EXT-X-VERSION:3\n'
    '#EXT-X-TARGETDURATION:3\n'
    '#EXT-X-MEDIA-SEQUENCE:0\n'
    '#EXTINF:3.000,\n'
    'sub0.vtt\n'
    '#EXT-X-ENDLIST\n',
  );
  File('${clear.path}/master.m3u8').writeAsStringSync(
    '#EXTM3U\n'
    '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="subs.m3u8"\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=600000,CODECS="avc1.64000a,mp4a.40.2",SUBTITLES="subs"\n'
    'playlist.m3u8\n',
  );

  // 2. AES-128 HLS: separate encrypted video and audio TS playlists.
  final aes = Directory('${root.path}/aes')..createSync(recursive: true);
  final specs = [
    ('v', true, '00112233445566778899aabbccddeeff'),
    ('a', false, 'ffeeddccbbaa99887766554433221100'),
  ];
  for (final spec in specs) {
    final dir = Directory('${aes.path}/${spec.$1}')..createSync(recursive: true);
    final isVideo = spec.$2;
    // Deterministic key bytes + IV via key-info file (first line URI, second key
    // file path, third IV hex).
    File('${dir.path}/enc.key').writeAsBytesSync(_hexDecode(spec.$3));
    File('${dir.path}/keyinfo.txt').writeAsStringSync(
      'enc.key\n${dir.path}/enc.key\n000102030405060708090a0b0c0d0e0f\n',
    );
    await _runFfmpeg([
      '-f', 'lavfi', '-i',
      isVideo ? 'testsrc2=size=160x90:rate=15:duration=3' : 'sine=frequency=440:duration=3',
      if (isVideo) ...['-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-g', '15', '-keyint_min', '15', '-sc_threshold', '0', '-an']
      else ...['-c:a', 'aac', '-b:a', '96k', '-vn'],
      '-f', 'hls', '-hls_time', '1', '-hls_playlist_type', 'vod',
      '-hls_key_info_file', '${dir.path}/keyinfo.txt',
      '-hls_segment_filename', '${dir.path}/seg%d.ts',
      '${dir.path}/playlist.m3u8',
    ]);
  }
  File('${aes.path}/master.m3u8').writeAsStringSync(
    '#EXTM3U\n'
    '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="main",DEFAULT=YES,AUTOSELECT=YES,URI="a/playlist.m3u8"\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=600000,CODECS="avc1.64000a,mp4a.40.2",AUDIO="aud"\n'
    'v/playlist.m3u8\n',
  );
  return root;
}

/// Widevine HLS fixture: same cbcs fMP4 segments, KEYFORMAT=Widevine with a
/// PSSH data URI so the license exchange + CENC decrypt path is exercised.
Future<void> buildWidevineHlsFixture(Directory hlsRoot, Directory sampleAes) async {
  final dir = Directory('${hlsRoot.path}/wvhls')..createSync(recursive: true);
  for (final f in ['v_init.mp4', 'v_1.m4s', 'a_init.mp4', 'a_1.m4s']) {
    File('${sampleAes.path}/$f').copySync('${dir.path}/$f');
  }
  const psshB64 =
      'AAAAOHBzc2gAAAAA7e+LqXnWSs6jyCfc1R0h7QAAABgSEDMzMzMzMzMzMzMzMzMzMzNI49yVmwY=';
  File('${dir.path}/v.m3u8').writeAsStringSync('''#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:3
#EXT-X-MEDIA-SEQUENCE:0
#EXT-X-PLAYLIST-TYPE:VOD
#EXT-X-KEY:METHOD=SAMPLE-AES,URI="data:text/plain;base64,$psshB64",KEYFORMAT="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed",KEYFORMATVERSIONS="1"
#EXT-X-MAP:URI="v_init.mp4"
#EXTINF:3.000,
v_1.m4s
#EXT-X-ENDLIST
''');
  File('${dir.path}/a.m3u8').writeAsStringSync('''#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:3
#EXT-X-MEDIA-SEQUENCE:0
#EXT-X-PLAYLIST-TYPE:VOD
#EXT-X-KEY:METHOD=SAMPLE-AES,URI="data:text/plain;base64,$psshB64",KEYFORMAT="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed",KEYFORMATVERSIONS="1"
#EXT-X-MAP:URI="a_init.mp4"
#EXTINF:3.000,
a_1.m4s
#EXT-X-ENDLIST
''');
  File('${dir.path}/master.m3u8').writeAsStringSync('''#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="main",DEFAULT=YES,AUTOSELECT=YES,URI="a.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=500000,CODECS="avc1.64000a,mp4a.40.2",AUDIO="aud"
v.m3u8
''');
}

/// FairPlay HLS fixture: same cbcs fMP4 segments, KEYFORMAT=FairPlay with an
/// skd:// URI; decrypted using externally supplied content keys.
Future<void> buildFairPlayHlsFixture(Directory hlsRoot, Directory sampleAes) async {
  final dir = Directory('${hlsRoot.path}/fphls')..createSync(recursive: true);
  for (final f in ['v_init.mp4', 'v_1.m4s', 'a_init.mp4', 'a_1.m4s']) {
    File('${sampleAes.path}/$f').copySync('${dir.path}/$f');
  }
  File('${dir.path}/v.m3u8').writeAsStringSync('''#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:3
#EXT-X-MEDIA-SEQUENCE:0
#EXT-X-PLAYLIST-TYPE:VOD
#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://test",KEYFORMAT="com.apple.streamingkeydelivery",KEYFORMATVERSIONS="1"
#EXT-X-MAP:URI="v_init.mp4"
#EXTINF:3.000,
v_1.m4s
#EXT-X-ENDLIST
''');
  File('${dir.path}/a.m3u8').writeAsStringSync('''#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:3
#EXT-X-MEDIA-SEQUENCE:0
#EXT-X-PLAYLIST-TYPE:VOD
#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://test",KEYFORMAT="com.apple.streamingkeydelivery",KEYFORMATVERSIONS="1"
#EXT-X-MAP:URI="a_init.mp4"
#EXTINF:3.000,
a_1.m4s
#EXT-X-ENDLIST
''');
  File('${dir.path}/master.m3u8').writeAsStringSync('''#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="main",DEFAULT=YES,AUTOSELECT=YES,URI="a.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=500000,CODECS="avc1.64000a,mp4a.40.2",AUDIO="aud"
v.m3u8
''');
}

Uint8List _buildSidx(int referenceSize, {int timescale = 1000}) {
  final boxSize = 32 + 12; // one reference
  final data = Uint8List(boxSize);
  final bd = ByteData.sublistView(data);
  bd.setUint32(0, boxSize);
  data.setAll(4, 'sidx'.codeUnits);
  data[8] = 0; // version 0
  bd.setUint32(12, 1); // reference_ID
  bd.setUint32(16, timescale);
  bd.setUint32(20, 0); // earliest_presentation_time
  bd.setUint32(24, 0); // first_offset
  bd.setUint16(28, 0);
  bd.setUint16(30, 1); // reference_count
  bd.setUint32(32, referenceSize); // reference_type=0 + size
  bd.setUint32(36, 3000); // subsegment_duration
  bd.setUint32(40, 0x90000000); // SAP startswith + type 1
  return data;
}

({Uint8List init, Uint8List media}) _splitAtMdat(Uint8List all) {
  final bd = ByteData.sublistView(all);
  var off = 0;
  while (off + 8 <= all.length) {
    final size = bd.getUint32(off);
    final type = String.fromCharCodes(all.sublist(off + 4, off + 8));
    if (type == 'mdat') {
      return (init: Uint8List.sublistView(all, 0, off), media: Uint8List.sublistView(all, off));
    }
    if (size == 0) break;
    off += size;
  }
  throw StateError('mdat box not found');
}

/// Build a DASH SegmentBase fixture (sidx-indexed byte ranges) + subtitle file.
/// Uses the mock DASH server's CENC files (keys match its license response).
Future<void> buildSegmentBaseFixture(Directory hlsRoot, Directory dashDir) async {
  final dir = Directory('${hlsRoot.path}/segbase')..createSync(recursive: true);
  final vAll = File('${dashDir.path}/video.mp4').readAsBytesSync();
  final aAll = File('${dashDir.path}/audio.mp4').readAsBytesSync();
  final vSplit = _splitAtMdat(vAll);
  final aSplit = _splitAtMdat(aAll);
  final vInit = vSplit.init;
  final vSeg = vSplit.media;
  final aInit = aSplit.init;
  final aSeg = aSplit.media;
  final vSidx = _buildSidx(vSeg.length);
  final aSidx = _buildSidx(aSeg.length, timescale: 44100);
  final vFile = BytesBuilder(copy: false)
    ..add(vInit)
    ..add(vSidx)
    ..add(vSeg);
  final aFile = BytesBuilder(copy: false)
    ..add(aInit)
    ..add(aSidx)
    ..add(aSeg);
  File('${dir.path}/sb_video.mp4').writeAsBytesSync(vFile.takeBytes());
  File('${dir.path}/sb_audio.mp4').writeAsBytesSync(aFile.takeBytes());
  final vIndexRange = '${vInit.length}-${vInit.length + vSidx.length - 1}';
  final aIndexRange = '${aInit.length}-${aInit.length + aSidx.length - 1}';
  const psshB64 = 'AAAAOHBzc2gAAAAA7e+LqXnWSs6jyCfc1R0h7QAAABgSEDMzMzMzMzMzMzMzMzMzMzNI49yVmwY=';
  // MP4-wrapped (fMP4 wvtt) subtitle fixture generated with shaka-packager.
  File('/root/rust_browser/testdata/mp4_subs/s_init.mp4').copySync('${dir.path}/s_init.mp4');
  File('/root/rust_browser/testdata/mp4_subs/s_1.m4s').copySync('${dir.path}/s_1.m4s');
  File('${dir.path}/manifest.mpd').writeAsStringSync('''<?xml version="1.0" encoding="UTF-8"?>
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" xmlns:cenc="urn:mpeg:cenc:2013" type="static" mediaPresentationDuration="PT3S" minBufferTime="PT1S" profiles="urn:mpeg:dash:profile:isoff-on-demand:2011">
  <Period duration="PT3S">
    <AdaptationSet mimeType="video/mp4" contentType="video">
      <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed">
        <cenc:pssh>$psshB64</cenc:pssh>
      </ContentProtection>
      <Representation id="v" bandwidth="500000" codecs="avc1.64000a" width="160" height="90" mimeType="video/mp4">
        <BaseURL>sb_video.mp4</BaseURL>
        <SegmentBase indexRange="$vIndexRange"><Initialization range="0-${vInit.length - 1}"/></SegmentBase>
      </Representation>
    </AdaptationSet>
    <AdaptationSet mimeType="audio/mp4" contentType="audio" lang="en">
      <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed">
        <cenc:pssh>$psshB64</cenc:pssh>
      </ContentProtection>
      <Representation id="a" bandwidth="128000" codecs="mp4a.40.2" mimeType="audio/mp4">
        <BaseURL>sb_audio.mp4</BaseURL>
        <SegmentBase indexRange="$aIndexRange"><Initialization range="0-${aInit.length - 1}"/></SegmentBase>
      </Representation>
    </AdaptationSet>
    <AdaptationSet mimeType="application/mp4" contentType="text" lang="en">
      <Representation id="sub-en" bandwidth="256" codecs="wvtt" mimeType="application/mp4">
        <SegmentList>
          <Initialization sourceURL="s_init.mp4"/>
          <SegmentURL media="s_1.m4s"/>
        </SegmentList>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
''');
}

Future<void> main() async {
  final envLib = Platform.environment['WEBENGINE_LIB'];
  if (envLib == null || envLib.isEmpty) {
    stderr.writeln('WEBENGINE_LIB not set');
    exit(2);
  }
  final serverBin = Platform.environment['MOCK_LICENSE_SERVER'] ??
      '/root/rust_browser/engine/target/release/mock_license_server';
  if (!File(serverBin).existsSync()) {
    stderr.writeln('Mock server binary missing: $serverBin');
    exit(2);
  }
  final testdata = Directory('/root/rust_browser/testdata/sample_aes');
  if (!Directory(testdata.path).existsSync()) {
    stderr.writeln('Missing testdata: ${testdata.path}');
    exit(2);
  }

  final workdir = Directory.systemTemp.createTempSync('rb_drm_e2e_');
  Process? serverProc;
  HttpServer? hlsServer;
  var failed = false;
  try {
    // ---------------- DASH + Widevine L3 --------------------------------
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    stdout.writeln('=== DASH Widevine L3 ===');
    serverProc = await Process.start(serverBin, ['$port', '${workdir.path}/dash']);
    serverProc.stdout.transform(const SystemEncoding().decoder).listen((s) => stdout.write('[server] $s'));
    serverProc.stderr.transform(const SystemEncoding().decoder).listen((s) => stderr.write('[server-err] $s'));

    var ready = false;
    final sw = Stopwatch()..start();
    while (sw.elapsed < const Duration(seconds: 40)) {
      try {
        final sock = await Socket.connect(InternetAddress.loopbackIPv4, port,
            timeout: const Duration(milliseconds: 250));
        sock.destroy();
        ready = true;
        break;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    if (!ready) throw StateError('DASH server did not become ready');
    final wvdPath = '${workdir.path}/dash/device.wvd';
    if (!File(wvdPath).existsSync()) throw StateError('DASH server did not create WVD');

    final dashResult = await DrmDownloader.run(
      manifestUrl: 'http://127.0.0.1:$port/manifest.mpd',
      licenseUrl: 'http://127.0.0.1:$port/license',
      wvdPath: wvdPath,
      headers: const {'User-Agent': 'RustBrowserE2E/1.0'},
      outputName: 'e2e_decrypted.mp4',
      onLog: (line) => stdout.writeln('  $line'),
    );
    stdout.writeln('RESULT[dash]: ${dashResult.outputPath} keys=${dashResult.keys.length} '
        'hasAudio=${dashResult.hasAudio}');
    if (dashResult.keys.length < 2 || !dashResult.hasAudio) {
      throw StateError('DASH result mismatch');
    }
    await verifyOutput(dashResult.outputPath, label: 'dash', needAudio: true);

    // ---------------- HLS static server ----------------------------------
    final hlsRoot = await generateHlsFixtures(Directory('${workdir.path}/hls')..createSync(recursive: true));
    await buildSegmentBaseFixture(hlsRoot, Directory('${workdir.path}/dash'));
    await buildWidevineHlsFixture(hlsRoot, testdata);
    await buildFairPlayHlsFixture(hlsRoot, testdata);
    hlsServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final hlsPort = hlsServer.port;
    hlsServer.listen((req) async {
      try {
        final p = req.uri.path;
        File? file;
        if (p.startsWith('/hls/')) {
          file = File('${hlsRoot.path}/${p.substring('/hls/'.length)}');
        } else if (p.startsWith('/sample_aes/')) {
          file = File('${testdata.path}/${p.substring('/sample_aes/'.length)}');
        } else if (p.startsWith('/ts_sample_aes/')) {
          file = File('/root/rust_browser/testdata/ts_sample_aes/${p.substring('/ts_sample_aes/'.length)}');
        }
        if (file == null || !file.existsSync()) {
          req.response.statusCode = 404;
          await req.response.close();
          return;
        }
        final lower = file.path.toLowerCase();
        if (lower.endsWith('.m3u8')) {
          req.response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
        } else if (lower.endsWith('.ts')) {
          req.response.headers.contentType = ContentType('video', 'mp2t');
        } else if (lower.endsWith('.key')) {
          req.response.headers.contentType = ContentType('application', 'octet-stream');
        } else if (lower.endsWith('.vtt')) {
          req.response.headers.contentType = ContentType('text', 'vtt');
        } else {
          req.response.headers.contentType = ContentType('video', 'mp4');
        }
        final all = file.readAsBytesSync();
        var bytes = all;
        final rangeHeader = req.headers.value('range');
        if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
          final spec = rangeHeader.substring(6).split('-');
          final start = (int.tryParse(spec[0]) ?? 0).clamp(0, all.length);
          var end = spec.length > 1 && spec[1].isNotEmpty
              ? int.tryParse(spec[1]) ?? (all.length - 1)
              : (all.length - 1);
          end = end.clamp(start, all.length - 1);
          req.response.statusCode = 206;
          req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes=$start-$end/${all.length}');
          bytes = all.sublist(start, end + 1);
        }
        req.response.headers.contentLength = bytes.length;
        req.response.add(bytes);
        await req.response.close();
      } catch (e) {
        try {
          req.response.statusCode = 500;
          req.response.write('$e');
          await req.response.close();
        } catch (_) {}
      }
    });

    // ---- DASH SegmentBase (sidx) + DASH subtitle -----------------------
    stdout.writeln('\n=== DASH SegmentBase + subtitle ===');
    final sbResult = await DrmDownloader.run(
      manifestUrl: 'http://127.0.0.1:$hlsPort/hls/segbase/manifest.mpd',
      licenseUrl: 'http://127.0.0.1:$port/license',
      wvdPath: wvdPath,
      headers: const {'User-Agent': 'RustBrowserE2E/1.0'},
      outputName: 'e2e_segmentbase.mp4',
      onLog: (line) => stdout.writeln('  $line'),
    );
    stdout.writeln('RESULT[segbase]: ${sbResult.outputPath} keys=${sbResult.keys.length} '
        'hasAudio=${sbResult.hasAudio} subtitle=${sbResult.subtitlePath}');
    if (!sbResult.hasAudio || sbResult.subtitlePath == null) {
      throw StateError('SegmentBase result missing audio or subtitle');
    }
    final subText = File(sbResult.subtitlePath!).readAsStringSync();
    if (!subText.contains('WEBVTT') || !subText.contains('Hello MP4 subtitle')) {
      throw StateError('SegmentBase subtitle content mismatch: $subText');
    }
    await verifyOutput(sbResult.outputPath, label: 'segbase', needAudio: true);

    Future<void> runHls(String name, String url, String outName,
        {bool expectSubtitle = false, String? subtitleNeedle}) async {
      stdout.writeln('\n=== HLS $name ===');
      final result = await DrmDownloader.run(
        manifestUrl: url,
        licenseUrl: '',
        wvdPath: '',
        headers: const {'User-Agent': 'RustBrowserE2E/1.0'},
        outputName: outName,
        onLog: (line) => stdout.writeln('  $line'),
      );
      stdout.writeln('RESULT[hls-$name]: ${result.outputPath} via=${result.usedKeyKid} '
          'hasAudio=${result.hasAudio} subtitle=${result.subtitlePath}');
      if (!result.hasAudio) throw StateError('HLS $name: expected audio');
      if (expectSubtitle) {
        if (result.subtitlePath == null) throw StateError('HLS $name: missing subtitle');
        final subText = File(result.subtitlePath!).readAsStringSync();
        if (!subText.contains('WEBVTT') ||
            (subtitleNeedle != null && !subText.contains(subtitleNeedle))) {
          throw StateError('HLS $name: subtitle content mismatch:\n$subText');
        }
        stdout.writeln('  [hls-$name] subtitle=${result.subtitlePath} '
            '(${subText.length} chars, WEBVTT ok)');
      }
      await verifyOutput(result.outputPath, label: 'hls-$name', needAudio: true);
    }

    await runHls('clear', 'http://127.0.0.1:$hlsPort/hls/clear/master.m3u8', 'e2e_hls_clear.mp4',
        expectSubtitle: true, subtitleNeedle: 'Hello subtitle');
    await runHls('aes-128', 'http://127.0.0.1:$hlsPort/hls/aes/master.m3u8', 'e2e_hls_aes.mp4');
    await runHls('sample-aes-fmp4', 'http://127.0.0.1:$hlsPort/sample_aes/master.m3u8',
        'e2e_hls_sample_aes.mp4');

    // TS SAMPLE-AES: FFmpeg fetches the playlist itself, so serve the fixture
    // from a separate process (same-isolate Dart HttpServer would deadlock).
    stdout.writeln('\n=== HLS sample-aes-ts ===');
    final tsProbe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final tsPort = tsProbe.port;
    await tsProbe.close();
    final pyServer = await Process.start(
      'python3',
      ['-m', 'http.server', '$tsPort', '--bind', '127.0.0.1'],
      workingDirectory: '/root/rust_browser/testdata/ts_sample_aes',
    );
    pyServer.stdout.drain<void>();
    pyServer.stderr.drain<void>();
    try {
      var up = false;
      for (var i = 0; i < 50; i++) {
        try {
          final s = await Socket.connect(InternetAddress.loopbackIPv4, tsPort,
              timeout: const Duration(milliseconds: 200));
          s.destroy();
          up = true;
          break;
        } catch (_) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      if (!up) throw StateError('python http server not ready');
      final tsResult = await DrmDownloader.run(
        manifestUrl: 'http://127.0.0.1:$tsPort/master.m3u8',
        licenseUrl: '',
        wvdPath: '',
        headers: const {'User-Agent': 'RustBrowserE2E/1.0'},
        outputName: 'e2e_hls_sample_aes_ts.mp4',
        onLog: (line) => stdout.writeln('  $line'),
      );
      stdout.writeln('RESULT[hls-sample-aes-ts]: ${tsResult.outputPath} '
          'via=${tsResult.usedKeyKid} hasAudio=${tsResult.hasAudio}');
      if (tsResult.usedKeyKid != 'hls-sample-aes-ts' || !tsResult.hasAudio) {
        throw StateError('TS SAMPLE-AES result mismatch');
      }
      await verifyOutput(tsResult.outputPath, label: 'hls-sample-aes-ts', needAudio: true);
    } finally {
      pyServer.kill();
    }

    stdout.writeln('\n=== HLS Widevine SAMPLE-AES (fMP4 cbcs) ===');
    final wvResult = await DrmDownloader.run(
      manifestUrl: 'http://127.0.0.1:$hlsPort/hls/wvhls/master.m3u8',
      licenseUrl: 'http://127.0.0.1:$port/license',
      wvdPath: wvdPath,
      headers: const {'User-Agent': 'RustBrowserE2E/1.0'},
      outputName: 'e2e_hls_widevine.mp4',
      onLog: (line) => stdout.writeln('  $line'),
    );
    stdout.writeln('RESULT[hls-widevine]: ${wvResult.outputPath} '
        'via=${wvResult.usedKeyKid} keys=${wvResult.keys.length} hasAudio=${wvResult.hasAudio}');
    if (wvResult.usedKeyKid != 'hls-widevine' || wvResult.keys.length < 2) {
      throw StateError('HLS Widevine result mismatch');
    }
    await verifyOutput(wvResult.outputPath, label: 'hls-widevine', needAudio: true);

    stdout.writeln('\n=== HLS FairPlay SAMPLE-AES (fMP4 cbcs, external keys) ===');
    final fpResult = await DrmDownloader.run(
      manifestUrl: 'http://127.0.0.1:$hlsPort/hls/fphls/master.m3u8',
      licenseUrl: '',
      wvdPath: '',
      headers: const {'User-Agent': 'RustBrowserE2E/1.0'},
      outputName: 'e2e_hls_fairplay.mp4',
      manualKeys:
          'aabbccddeeff00112233445566778899:00112233445566778899aabbccddeeff\n'
          '11223344556677889900aabbccddeeff:ffeeddccbbaa99887766554433221100',
      onLog: (line) => stdout.writeln('  $line'),
    );
    stdout.writeln('RESULT[hls-fairplay]: ${fpResult.outputPath} '
        'via=${fpResult.usedKeyKid} keys=${fpResult.keys.length} hasAudio=${fpResult.hasAudio}');
    if (!fpResult.usedKeyKid.startsWith('hls-fairplay-manual') || !fpResult.hasAudio) {
      throw StateError('HLS FairPlay result mismatch');
    }
    await verifyOutput(fpResult.outputPath, label: 'hls-fairplay', needAudio: true);

    stdout.writeln(
        '\nE2E_OK (DASH Widevine + SegmentBase + subtitles; HLS clear/AES-128/SAMPLE-AES fMP4+TS/Widevine/FairPlay-external)');
  } catch (e, st) {
    failed = true;
    stderr.writeln('E2E_FAILED: $e\n$st');
  } finally {
    serverProc?.kill();
    await hlsServer?.close(force: true);
    exit(failed ? 1 : 0);
  }
}
