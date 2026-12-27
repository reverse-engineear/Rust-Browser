import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rust_browser/drm/drm_downloader.dart';
import 'package:rust_browser/engine/engine.dart';

String _hex32(int v) => v.toRadixString(16).padLeft(32, '0');

Future<void> _waitFor(bool Function() cond, {Duration timeout = const Duration(seconds: 3)}) async {
  final sw = Stopwatch()..start();
  while (!cond() && sw.elapsed < timeout) {
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
  if (!cond()) throw StateError('condition not met within $timeout');
}

void main() {
  test('isLiveDashManifest / default_KID extraction helpers', () {
    expect(isLiveDashManifest('<MPD type="dynamic"><Period/></MPD>'), isTrue);
    expect(
      isLiveDashManifest('<MPD availabilityStartTime="2026-01-01T00:00:00Z"><Period/></MPD>'),
      isTrue,
    );
    expect(isLiveDashManifest('<MPD timeShiftBufferDepth="PT30S"><Period/></MPD>'), isTrue);
    expect(
      isLiveDashManifest('<MPD type="static" mediaPresentationDuration="PT5S"><Period/></MPD>'),
      isFalse,
    );
    expect(
      extractDefaultKidsFromMpd(
          '<ContentProtection cenc:default_KID="AABBCCDD-EEFF-0011-2233-445566778899"/>'),
      ['aabbccddeeff00112233445566778899'],
    );
  });

  test('DrmLicenseRefresher periodic HTTP license refresh, rotation and error', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var hits = 0;
    var fail = false;
    server.listen((req) async {
      hits++;
      if (fail) {
        req.response.statusCode = 503;
        req.response.write('server unavailable');
        await req.response.close();
        return;
      }
      final n = hits;
      req.response.write('${_hex32(n)}:${_hex32(0x1000 + n)}');
      await req.response.close();
    });
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await server.close(force: true);
    });
    final licenseUri = Uri.parse('http://127.0.0.1:${server.port}/license');
    Future<List<DrmKey>> exchange() async {
      final request = await client.getUrl(licenseUri);
      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode} ($body)', uri: licenseUri);
      }
      final parts = body.trim().split(':');
      return [
        DrmKey(kid: parts[0], key: parts[1], type: 'CONTENT'),
      ];
    }

    final events = <DrmLicenseRefreshEvent>[];
    final initial = [DrmKey(kid: _hex32(0), key: _hex32(0xaaaa), type: 'CONTENT')];
    final refresher = DrmLicenseRefresher(
      exchange: exchange,
      initialKeys: initial,
      interval: const Duration(milliseconds: 35),
      live: true,
      onEvent: events.add,
    );
    addTearDown(refresher.dispose);
    refresher.startPeriodic();
    await _waitFor(() => refresher.refreshCount >= 2);
    expect(hits, greaterThanOrEqualTo(2));
    expect(events.where((e) => e.success).length, greaterThanOrEqualTo(2));
    expect(refresher.keys.length, greaterThanOrEqualTo(2)); // old key retained
    // A periodic request may already be in flight when refreshCount reaches 2,
    // so `hits` can be ahead of the committed key set.
    expect(
      refresher.keys.any((k) =>
          List<int>.generate(hits, (i) => i + 1)
              .any((n) => k.kid == _hex32(n))),
      isTrue,
    );
    expect(refresher.contentKeys.length, refresher.keys.length);

    // Stop periodic loop cleanly, then verify error reporting keeps old keys.
    refresher.stop();
    final hitsAfterStop = hits;
    await Future<void>.delayed(const Duration(milliseconds: 90));
    expect(hits, lessThanOrEqualTo(hitsAfterStop + 1));
    final keysBeforeError = refresher.keys;
    fail = true;
    final ok = await refresher.refresh(reason: 'manual');
    expect(ok, isFalse);
    expect(refresher.lastError, isNotNull);
    expect(refresher.lastError, contains('503'));
    expect(refresher.refreshFailures, 1);
    expect(refresher.keys.map((k) => k.key), keysBeforeError.map((k) => k.key));
    expect(events.last.success, isFalse);
    expect(events.last.error, isNotNull);
  });

  Future<({HttpServer server, Uri uri})> startDashServer({
    required String manifest,
    Map<String, List<int>>? files,
    Duration segmentDelay = Duration.zero,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      try {
        final path = req.uri.path;
        if (path == '/manifest.mpd') {
          req.response.headers.contentType = ContentType('application', 'dash+xml');
          req.response.write(manifest);
          await req.response.close();
          return;
        }
        if (segmentDelay > Duration.zero && path.contains('seg')) {
          await Future<void>.delayed(segmentDelay);
        }
        final data = files != null && files.containsKey(path)
            ? files[path]!
            : const <int>[0, 0, 0, 1];
        req.response.add(data);
        await req.response.close();
      } catch (_) {
        try {
          req.response.statusCode = 500;
          await req.response.close();
        } catch (_) {}
      }
    });
    return (server: server, uri: Uri.parse('http://127.0.0.1:${server.port}/manifest.mpd'));
  }

  test('DASH live manifest triggers periodic license refresh and uses new key', () async {
    final now = DateTime.now().toUtc();
    final avail = now.subtract(const Duration(seconds: 3)).toIso8601String();
    final manifest = '''<?xml version="1.0"?>
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" xmlns:cenc="urn:mpeg:cenc:2013"
     type="dynamic" availabilityStartTime="$avail"
     timeShiftBufferDepth="PT4S" suggestedPresentationDelay="PT0S">
  <Period>
    <AdaptationSet mimeType="video/mp4" contentType="video">
      <ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011" value="cenc" cenc:default_KID="${_hex32(1)}"/>
      <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed">
        <cenc:pssh>AQID</cenc:pssh>
      </ContentProtection>
      <SegmentTemplate timescale="1000" duration="1000" startNumber="1" initialization="init.mp4" media="seg-\$Number\$.m4s"/>
      <Representation id="v" bandwidth="1000" codecs="avc1.64001f"/>
    </AdaptationSet>
  </Period>
</MPD>''';
    final srv = await startDashServer(
      manifest: manifest,
      segmentDelay: const Duration(milliseconds: 35),
    );
    final outName = 'drm_live_refresh_${DateTime.now().microsecondsSinceEpoch}.mp4';
    addTearDown(() async {
      await srv.server.close(force: true);
      for (final p in [
        '${Directory.current.path}/downloads/$outName',
        '${Directory.current.path}/downloads/.$outName.enc.video.mp4',
      ]) {
        try {
          File(p).deleteSync();
        } catch (_) {}
      }
    });
    var calls = 0;
    final licenseKeys = <String>[];
    final callbackEvents = <DrmLicenseRefreshEvent>[];
    final logs = <String>[];
    List<DrmKey> keysAtDecrypt = const [];
    final result = await DrmDownloader.run(
      manifestUrl: srv.uri.toString(),
      licenseUrl: 'http://127.0.0.1:${srv.server.port}/license',
      wvdPath: '',
      headers: const {'User-Agent': 'test'},
      outputName: outName,
      licenseRefreshInterval: const Duration(milliseconds: 30),
      onLog: logs.add,
      onLicenseRefresh: (DrmLicenseRefreshEvent e) => callbackEvents.add(e),
      licenseExchange: (pssh, uri, headers) async {
        calls++;
        final kid = _hex32(calls);
        final key = _hex32(0x2000 + calls);
        licenseKeys.add('$kid:$key');
        return [DrmKey(kid: kid, key: key, type: 'CONTENT')];
      },
      decryptOverride: (encPath, decPath, keys) {
        keysAtDecrypt = List<DrmKey>.from(keys);
        File(decPath).writeAsBytesSync([0, 0, 0, 1, 2, 3]);
        return true;
      },
    );
    expect(calls, greaterThanOrEqualTo(2));
    expect(result.live, isTrue);
    expect(result.licenseRefreshCount, greaterThanOrEqualTo(1));
    expect(result.licenseRefreshes, isNotEmpty);
    expect(result.licenseRefreshes.any((e) => e.success), isTrue);
    expect(callbackEvents.any((e) => e.success), isTrue);
    expect(result.keys.length, greaterThanOrEqualTo(2));
    expect(result.keys.any((k) => k.kid == _hex32(2)), isTrue);
    expect(keysAtDecrypt.any((k) => k.kid == _hex32(2)), isTrue,
        reason: 'refreshed key must be available for decryption: ${keysAtDecrypt.map((k) => k.kid)}');
    expect(logs.any((l) => l.contains('License refresh')), isTrue);
    expect(File(result.outputPath).existsSync(), isTrue);
  });

  test('DASH live license refresh failure is reported without losing initial key', () async {
    final now = DateTime.now().toUtc();
    final avail = now.subtract(const Duration(seconds: 2)).toIso8601String();
    final manifest = '''<?xml version="1.0"?>
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" xmlns:cenc="urn:mpeg:cenc:2013"
     type="dynamic" availabilityStartTime="$avail"
     timeShiftBufferDepth="PT3S" suggestedPresentationDelay="PT0S">
  <Period>
    <AdaptationSet mimeType="video/mp4" contentType="video">
      <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed">
        <cenc:pssh>BAUG</cenc:pssh>
      </ContentProtection>
      <SegmentTemplate timescale="1000" duration="1000" startNumber="1" initialization="init.mp4" media="seg-\$Number\$.m4s"/>
      <Representation id="v" bandwidth="1000" codecs="avc1.64001f"/>
    </AdaptationSet>
  </Period>
</MPD>''';
    final srv = await startDashServer(
      manifest: manifest,
      segmentDelay: const Duration(milliseconds: 40),
    );
    final outName = 'drm_live_refresh_err_${DateTime.now().microsecondsSinceEpoch}.mp4';
    addTearDown(() async {
      await srv.server.close(force: true);
      try {
        File('${Directory.current.path}/downloads/$outName').deleteSync();
      } catch (_) {}
      try {
        File('${Directory.current.path}/downloads/.$outName.enc.video.mp4').deleteSync();
      } catch (_) {}
    });
    var calls = 0;
    final events = <DrmLicenseRefreshEvent>[];
    final firstKey = DrmKey(kid: _hex32(1), key: _hex32(0x1111), type: 'CONTENT');
    final result = await DrmDownloader.run(
      manifestUrl: srv.uri.toString(),
      licenseUrl: 'http://127.0.0.1:${srv.server.port}/license',
      wvdPath: '',
      headers: const {},
      outputName: outName,
      licenseRefreshInterval: const Duration(milliseconds: 30),
      onLicenseRefresh: (DrmLicenseRefreshEvent e) => events.add(e),
      licenseExchange: (pssh, uri, headers) async {
        calls++;
        if (calls >= 2) throw StateError('mock license 500');
        return [firstKey];
      },
      decryptOverride: (encPath, decPath, keys) {
        File(decPath).writeAsBytesSync([0, 0, 0, 1]);
        return true;
      },
    );
    expect(calls, greaterThanOrEqualTo(2));
    expect(result.licenseRefreshCount, 0);
    expect(result.licenseRefreshError, contains('mock license 500'));
    expect(result.licenseRefreshes.any((e) => !e.success), isTrue);
    expect(events.any((e) => !e.success), isTrue);
    // Initial key is retained so playback/decryption still succeeds.
    expect(result.keys.any((k) => k.key == firstKey.key), isTrue);
    expect(File(result.outputPath).existsSync(), isTrue);
  });

  test('DASH multi-Period PSSH change triggers key rotation license refresh', () async {
    final p1 = base64Encode([1, 2, 3]);
    final p2 = base64Encode([4, 5, 6]);
    final manifest = '''<?xml version="1.0"?>
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" xmlns:cenc="urn:mpeg:cenc:2013"
     type="static" mediaPresentationDuration="PT2S">
  <Period id="p1" duration="PT1S">
    <AdaptationSet mimeType="video/mp4" contentType="video">
      <ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011" value="cenc" cenc:default_KID="${_hex32(0x10)}"/>
      <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed">
        <cenc:pssh>$p1</cenc:pssh>
      </ContentProtection>
      <SegmentTemplate timescale="1000" duration="1000" startNumber="1" initialization="p1-init.mp4" media="p1-seg-\$Number\$.m4s"/>
      <Representation id="v" bandwidth="1000" codecs="avc1.64001f"/>
    </AdaptationSet>
  </Period>
  <Period id="p2" duration="PT1S">
    <AdaptationSet mimeType="video/mp4" contentType="video">
      <ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011" value="cenc" cenc:default_KID="${_hex32(0x20)}"/>
      <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed">
        <cenc:pssh>$p2</cenc:pssh>
      </ContentProtection>
      <SegmentTemplate timescale="1000" duration="1000" startNumber="1" initialization="p2-init.mp4" media="p2-seg-\$Number\$.m4s"/>
      <Representation id="v" bandwidth="1000" codecs="avc1.64001f"/>
    </AdaptationSet>
  </Period>
</MPD>''';
    final srv = await startDashServer(manifest: manifest);
    final outName = 'drm_rot_${DateTime.now().microsecondsSinceEpoch}.mp4';
    addTearDown(() async {
      await srv.server.close(force: true);
      for (final p in [
        '${Directory.current.path}/downloads/$outName',
        '${Directory.current.path}/downloads/.$outName.enc.video.mp4',
      ]) {
        try {
          File(p).deleteSync();
        } catch (_) {}
      }
    });
    var calls = 0;
    final events = <DrmLicenseRefreshEvent>[];
    List<DrmKey> keysAtDecrypt = const [];
    final key1 = DrmKey(kid: _hex32(0x10), key: _hex32(0xaaaa), type: 'CONTENT');
    final key2 = DrmKey(kid: _hex32(0x20), key: _hex32(0xbbbb), type: 'CONTENT');
    final result = await DrmDownloader.run(
      manifestUrl: srv.uri.toString(),
      licenseUrl: 'http://127.0.0.1:${srv.server.port}/license',
      wvdPath: '',
      headers: const {},
      outputName: outName,
      licenseRefreshInterval: Duration.zero,
      onLicenseRefresh: (DrmLicenseRefreshEvent e) => events.add(e),
      licenseExchange: (pssh, uri, headers) async {
        calls++;
        return [calls == 1 ? key1 : key2];
      },
      decryptOverride: (encPath, decPath, keys) {
        keysAtDecrypt = List<DrmKey>.from(keys);
        File(decPath).writeAsBytesSync([0, 0, 0, 1]);
        return true;
      },
    );
    expect(calls, 2);
    expect(result.licenseRefreshCount, 1);
    expect(result.licenseRefreshes.single.reason, 'key-rotation');
    expect(result.licenseRefreshes.single.addedKeys.any((k) => k.kid == key2.kid), isTrue);
    expect(result.keys.map((k) => k.kid), containsAll([key1.kid, key2.kid]));
    expect(keysAtDecrypt.map((k) => k.kid), containsAll([key1.kid, key2.kid]));
    expect(events.single.success, isTrue);
  });
}
