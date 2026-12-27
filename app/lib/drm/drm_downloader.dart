// DRM download pipeline (Widevine L3 / software CDM devices):
//
//   DASH manifest (.mpd) ── fetch ──► PSSH + video Representation
//        │
//        ▼
//   Rust DrmSession (WVD) ── signed LicenseRequest challenge
//        │  POST to license URL (same headers/cookies as the page)
//        ▼
//   LICENSE SignedMessage ── Rust: RSA-OAEP session key, HMAC check,
//        │                        AES-CBC key unwrap -> CONTENT kid:key
//        ▼
//   download init + segments (or single BaseURL file) with headers/cookies
//        │
//        ▼
//   Rust + FFmpeg: -decryption_key <key> -> decrypted MP4
//
// Only Widevine L3 can be handled this way. FairPlay, PlayReady (sealed) and
// Widevine L1 keep keys in hardware and are out of scope.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../engine/engine.dart';
import 'codec_support.dart';
import 'cenc_subtitle.dart';
import 'fairplay.dart';
import 'license_refresh.dart';
import 'playready.dart';

export 'cenc_crypto.dart';
export 'cenc_subtitle.dart';
export 'codec_support.dart';
export 'fairplay.dart';
export 'license_refresh.dart';
export 'playready.dart';

class DrmDownloadResult {
  final String outputPath;
  final String encryptedPath;
  final List<DrmKey> keys;
  final String usedKeyKid;
  final bool hasAudio;
  final String? subtitlePath;
  final int licenseRefreshCount;
  final List<DrmLicenseRefreshEvent> licenseRefreshes;
  final String? licenseRefreshError;
  final bool live;

  const DrmDownloadResult({
    required this.outputPath,
    required this.encryptedPath,
    required this.keys,
    required this.usedKeyKid,
    required this.hasAudio,
    this.subtitlePath,
    this.licenseRefreshCount = 0,
    this.licenseRefreshes = const [],
    this.licenseRefreshError,
    this.live = false,
  });
}

class DownloadSegment {
  final Uri uri;
  final String? range;
  // DASH period protection metadata (used for key rotation / live refresh).
  final int? periodIndex;
  final String? psshB64;
  final String? defaultKid;

  const DownloadSegment(
    this.uri, {
    this.range,
    this.periodIndex,
    this.psshB64,
    this.defaultKid,
  });

  DownloadSegment withRepresentation({
    int? periodIndex,
    String? psshB64,
    String? defaultKid,
  }) =>
      DownloadSegment(
        uri,
        range: range,
        periodIndex: this.periodIndex ?? periodIndex,
        psshB64: this.psshB64 ?? psshB64,
        defaultKid: this.defaultKid ?? defaultKid,
      );

  @override
  String toString() => range == null ? uri.toString() : '$uri [$range]';
}

class _Representation {
  final String id;
  final int bandwidth;
  final String codecs;
  final String mimeType;
  final String baseUrl;
  final Map<String, String> template;
  final bool isVideo;
  final List<Map<String, String>> timeline;
  final int periodIndex;
  final double? periodDuration;
  final String? segmentListInitUrl;
  final String? segmentListInitRange;
  final List<Map<String, String>> segmentUrls;
  final bool isSubtitle;
  final String? segmentBaseInitRange;
  final String? segmentBaseIndexRange;
  final String? psshB64;
  final String? defaultKid;

  const _Representation({
    required this.id,
    required this.bandwidth,
    required this.codecs,
    required this.mimeType,
    required this.baseUrl,
    required this.template,
    required this.isVideo,
    required this.timeline,
    this.periodIndex = 0,
    this.periodDuration,
    this.segmentListInitUrl,
    this.segmentListInitRange,
    this.segmentUrls = const [],
    this.isSubtitle = false,
    this.segmentBaseInitRange,
    this.segmentBaseIndexRange,
    this.psshB64,
    this.defaultKid,
  });
}

void _noop(String _) {}

class DrmDownloader {
  static Future<DrmDownloadResult> run({
    required String manifestUrl,
    required String licenseUrl,
    required String wvdPath,
    required Map<String, String> headers,
    required String outputName,
    String manualKeys = '',
    void Function(String) onLog = _noop,
    Duration licenseRefreshInterval = const Duration(seconds: 60),
    bool enableLicenseRefresh = true,
    Function? onLicenseRefresh,
    Future<List<DrmKey>> Function(
            Uint8List pssh, Uri licenseUri, Map<String, String> headers)?
        licenseExchange,
    bool Function(String encPath, String decPath, List<DrmKey> keys)?
        decryptOverride,
    List<int>? fairPlayCertificate,
    Map<String, String>? externalKeys,
  }) async {
    final manifestUri = Uri.parse(manifestUrl.trim());
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..userAgent = headers['User-Agent'] ?? headers['user-agent'];
    try {
      onLog('Fetching manifest: $manifestUri');
      final manifestBytes = await _httpGet(client, manifestUri, headers);
      final manifest = utf8.decode(manifestBytes, allowMalformed: true);
      if (isHlsManifest(manifest)) {
        return await _runHls(
          client: client,
          manifestText: manifest,
          manifestUri: manifestUri,
          headers: headers,
          outputName: outputName,
          wvdPath: wvdPath,
          licenseUrl: licenseUrl,
          manualKeys: manualKeys,
          onLog: onLog,
          licenseRefreshInterval: licenseRefreshInterval,
          enableLicenseRefresh: enableLicenseRefresh,
          onLicenseRefresh: onLicenseRefresh,
          licenseExchange: licenseExchange,
          fairPlayCertificate: fairPlayCertificate,
          externalKeys: externalKeys,
        );
      }
      if (!manifest.contains('<MPD') && !manifest.contains('<mpd')) {
        throw StateError('Manifest is neither DASH (MPD) nor HLS (M3U8)');
      }

      // External-key provider shared by FairPlay / PlayReady flows.
      FairPlayExternalKeyProvider buildKeyProvider() {
        var provider = FairPlayExternalKeyProvider.fromText(manualKeys);
        if (externalKeys != null && externalKeys.isNotEmpty) {
          provider = provider.mergedWith(
              FairPlayExternalKeyProvider.fromEntries(externalKeys));
        }
        return provider;
      }

      // Codec validation against the DRM matrix + FFmpeg decoder table.
      final dashReps = _allRepresentations(manifest);
      final dashCodecs = dashReps
          .map((r) => r.codecs)
          .where((c) => c.trim().isNotEmpty)
          .toSet()
          .join(',');
      validateAndLogCodecs(dashCodecs, onLog);

      // PlayReady / PRM DASH with external keys. If only PlayReady protection
      // is present (or no Widevine CDM device is available), never attempt a
      // Widevine challenge; resolve supplied keys or emit a clear limitation.
      final prInfo = parsePlayReadyFromMpd(manifest);
      final hasWidevineProtection =
          manifest.toLowerCase().contains(widevineSystemId);
      final canWidevine =
          licenseExchange != null || wvdPath.trim().isNotEmpty;
      final keyProvider = buildKeyProvider();
      if (prInfo.present && (!hasWidevineProtection || !canWidevine)) {
        final resolved = resolvePlayReadyExternalKeys(
          keyProvider,
          keyIds: prInfo.keyIds,
          playlistLabel: 'DASH',
        );
        final keys = resolved
            .map((e) => DrmKey(kid: e.kid, key: e.key, type: 'CONTENT'))
            .toList();
        onLog('DASH PlayReady/PRM: using ${keys.length} external content key(s)'
            '${prInfo.keyIds.isNotEmpty ? " (KIDs: ${prInfo.keyIds.join(",")})" : ""}');
        return await _runExternalKeyDash(
          client: client,
          headers: headers,
          manifest: manifest,
          manifestUri: manifestUri,
          outputName: outputName,
          keys: keys,
          onLog: onLog,
          decryptOverride: decryptOverride,
          label: 'dash-playready-external',
        );
      }

      final psshB64 = extractPsshFromMpd(manifest);
      if (psshB64 == null) {
        throw StateError('No <cenc:pssh> found in the manifest');
      }
      final pssh = base64Decode(psshB64);
      onLog('PSSH: $psshB64 (${pssh.length} bytes)');

      final resolvedLicenseUrl = licenseUrl.trim().isNotEmpty
          ? licenseUrl.trim()
          : extractLicenseUrlFromMpd(manifest);
      if (resolvedLicenseUrl == null || resolvedLicenseUrl.isEmpty) {
        throw StateError('No license URL: fill it in or make it present in the MPD');
      }
      onLog('License URL: $resolvedLicenseUrl');

      final live = isLiveDashManifest(manifest);
      final dynamicPlan = _isDynamicMpd(manifest);

      // --- Widevine L3 key exchange ---------------------------------------
      final initialOutcome = await _exchangeWidevineDetailed(
        client: client,
        headers: headers,
        manifestUri: manifestUri,
        licenseUrl: resolvedLicenseUrl,
        wvdPath: wvdPath,
        pssh: pssh,
        onLog: onLog,
        licenseExchange: licenseExchange,
        requireContent: true,
      );
      final keys = initialOutcome.keys;
      final initialContentKeys = keys.where((k) => k.type == 'CONTENT').toList();

      // --- download + decrypt media (video + optional audio + subtitles) ---
      final bestVideo = selectBestVideoRepresentation(manifest);
      final bestAudio = selectBestAudioRepresentation(manifest);
      final videoPlan =
          await _resolveMediaPlanForDownload(client, headers, manifest, manifestUri, video: true);
      final audioPlan =
          await _resolveMediaPlanForDownload(client, headers, manifest, manifestUri, video: false);
      if (videoPlan.isEmpty) {
        throw StateError('No downloadable video Representation found in MPD');
      }
      if (dynamicPlan) {
        onLog('Dynamic/live MPD: snapshot of currently available segments');
      } else if (live) {
        onLog('Live MPD attributes detected (availabilityStartTime/timeShiftBufferDepth)');
      }
      if (bestVideo != null) {
        onLog('Video: id=${bestVideo.id} bandwidth=${bestVideo.bandwidth} '
            'codecs=${bestVideo.codecs.isEmpty ? "?" : bestVideo.codecs}'
            '${bestVideo.timeline.isNotEmpty ? " (SegmentTimeline)" : ""}'
            '${bestVideo.segmentUrls.isNotEmpty ? " (SegmentList)" : ""}');
      }
      if (bestAudio != null) {
        onLog('Audio: id=${bestAudio.id} bandwidth=${bestAudio.bandwidth} '
            'codecs=${bestAudio.codecs.isEmpty ? "?" : bestAudio.codecs}');
      }
      onLog('Plans: video=${videoPlan.length} request(s)'
          '${audioPlan.isNotEmpty ? ", audio=${audioPlan.length} request(s)" : ""}');

      var currentPsshB64 = psshB64;
      var currentPssh = Uint8List.fromList(pssh);
      late DrmLicenseRefresher refresher;
      Future<List<DrmKey>> exchangeRefresh() async {
        final psshSnapshot = Uint8List.fromList(currentPssh);
        final outcome = await _exchangeWidevineDetailed(
          client: client,
          headers: headers,
          manifestUri: manifestUri,
          licenseUrl: resolvedLicenseUrl,
          wvdPath: wvdPath,
          pssh: psshSnapshot,
          onLog: onLog,
          licenseExchange: licenseExchange,
          requireContent: true,
          label: 'License refresh',
        );
        refresher.updateFromPolicy(outcome.policy);
        return outcome.keys;
      }

      refresher = DrmLicenseRefresher(
        exchange: exchangeRefresh,
        initialKeys: keys,
        interval: licenseRefreshInterval,
        live: live,
        onLog: onLog,
        onEvent: (ev) => _emitLicenseRefreshCallback(onLicenseRefresh, ev, onLog),
      );
      refresher.updateFromPolicy(initialOutcome.policy);
      if (live) {
        if (enableLicenseRefresh && licenseRefreshInterval > Duration.zero) {
          onLog('Live DRM license refresh enabled (interval '
              '${refresher.interval.inMilliseconds} ms)');
          refresher.startPeriodic();
        } else {
          onLog('Live DRM license refresh disabled');
        }
      }

      List<DrmKey> currentContentKeys() {
        final content = refresher.contentKeys;
        return content.isEmpty ? initialContentKeys : content;
      }

      Future<void> ensureKeysForSegment(DownloadSegment seg) async {
        // Periodic / manifest-driven refresh for live streams.
        if (live && enableLicenseRefresh) {
          try {
            final freshBytes = await _httpGet(client, manifestUri, headers);
            final fresh = utf8.decode(freshBytes, allowMalformed: true);
            final freshPssh = extractPsshFromMpd(fresh);
            if (freshPssh != null && freshPssh.isNotEmpty && freshPssh != currentPsshB64) {
              currentPsshB64 = freshPssh;
              currentPssh = Uint8List.fromList(base64Decode(freshPssh));
              onLog('Live manifest PSSH changed -> license key rotation refresh');
              await refresher.refreshForKeyRotation(reason: 'manifest-key-rotation');
            } else {
              final kids = extractDefaultKidsFromMpd(fresh);
              final missing = kids
                  .where((kid) => !refresher.keys
                      .any((k) => normalizeKidHex(k.kid) == normalizeKidHex(kid)))
                  .toList();
              if (missing.isNotEmpty) {
                onLog('Live manifest key id(s) ${missing.join(",")} not licensed -> refresh');
                await refresher.refreshForKeyRotation(reason: 'key-id-change');
              }
            }
          } catch (e) {
            onLog('Live manifest refresh check failed: $e');
          }
        }
        // Multi-period / segment key rotation metadata from the MPD.
        final segPssh = seg.psshB64;
        if (segPssh != null && segPssh.isNotEmpty && segPssh != currentPsshB64) {
          currentPsshB64 = segPssh;
          currentPssh = Uint8List.fromList(base64Decode(segPssh));
          onLog('Segment PSSH changed -> license key rotation refresh');
          await refresher.refreshForKeyRotation(reason: 'key-rotation');
        } else if (seg.defaultKid != null && seg.defaultKid!.isNotEmpty) {
          final kid = normalizeKidHex(seg.defaultKid!);
          final have = refresher.keys.any((k) => normalizeKidHex(k.kid) == kid);
          if (!have) {
            onLog('Segment KID $kid not in license -> license refresh');
            await refresher.refreshForKeyRotation(reason: 'key-id-change');
          }
        }
        if (live && enableLicenseRefresh) {
          await refresher.refreshIfDue(reason: 'interval');
        }
      }

      final downloadDir = Directory('${_projectRoot()}/downloads');
      if (!downloadDir.existsSync()) {
        downloadDir.createSync(recursive: true);
      }
      final safeName = sanitizeFileName(outputName);
      final outPath = '${downloadDir.path}/$safeName';
      final encVideoPath = '${downloadDir.path}/.$safeName.enc.video.mp4';
      final decVideoPath = '${downloadDir.path}/.$safeName.dec.video.mp4';
      final encAudioPath = '${downloadDir.path}/.$safeName.enc.audio.mp4';
      final decAudioPath = '${downloadDir.path}/.$safeName.dec.audio.mp4';

      try {
        Future<void> downloadPlan(List<DownloadSegment> segments, String path, String label) async {
          onLog('$label segment plan: ${segments.length} request(s)');
          if (segments.isEmpty) {
            throw StateError('Could not build $label download plan');
          }
          final sink = File(path).openWrite();
          var total = 0;
          try {
            for (var i = 0; i < segments.length; i++) {
              final seg = segments[i];
              await ensureKeysForSegment(seg);
              final bytes = await _httpGet(client, seg.uri, headers, range: seg.range);
              sink.add(bytes);
              total += bytes.length;
              if (segments.length <= 8 || i == segments.length - 1 || i % 10 == 0) {
                onLog('  $label [${i + 1}/${segments.length}] ${bytes.length} bytes '
                    '(${(total / 1048576).toStringAsFixed(1)} MB)');
              }
            }
            await sink.flush();
          } finally {
            await sink.close();
          }
          onLog('$label encrypted saved: $path ($total bytes)');
        }

        String decryptMedia(String encPath, String decPath, String label) {
          final contentKeys = currentContentKeys();
          if (contentKeys.isEmpty) {
            throw StateError('$label has no content keys for decryption');
          }
          final target = File(decPath);
          if (target.existsSync()) target.deleteSync();
          if (decryptOverride != null) {
            if (!decryptOverride(encPath, decPath, contentKeys)) {
              throw StateError('$label decrypt override failed');
            }
            if (!target.existsSync() || target.lengthSync() == 0) {
              File(decPath).writeAsBytesSync([0, 0, 0, 1]);
            }
            return 'override (${contentKeys.length} keys)';
          }
          try {
            drmDecryptFileWithKeys(encPath, decPath, contentKeys);
            if (target.existsSync() && target.lengthSync() > 0) {
              return 'multi-key (${contentKeys.length} keys)';
            }
          } catch (e) {
            onLog('$label multi-key decrypt failed ($e); trying keys individually');
          }
          String? lastError;
          for (final k in contentKeys) {
            if (target.existsSync()) target.deleteSync();
            try {
              drmDecryptFile(encPath, decPath, k.key);
              if (target.existsSync() && target.lengthSync() > 0) {
                return 'kid=${k.kid}';
              }
            } catch (e) {
              lastError = '$e';
            }
          }
          throw StateError('$label decryption failed for all keys: $lastError');
        }

        await downloadPlan(videoPlan, encVideoPath, 'video');
        final videoKey = decryptMedia(encVideoPath, decVideoPath, 'video');
        onLog('Decrypted video with $videoKey');

        var audioMerged = false;
        if (audioPlan.isNotEmpty) {
          try {
            await downloadPlan(audioPlan, encAudioPath, 'audio');
            final audioKey = decryptMedia(encAudioPath, decAudioPath, 'audio');
            onLog('Decrypted audio with $audioKey');
            if (File(outPath).existsSync()) File(outPath).deleteSync();
            drmMuxAv(decVideoPath, decAudioPath, outPath);
            final muxed = File(outPath);
            if (!muxed.existsSync() || muxed.lengthSync() == 0) {
              throw StateError('mux produced no output');
            }
            audioMerged = true;
            onLog('Muxed video + audio -> $outPath (${muxed.lengthSync()} bytes)');
          } catch (e) {
            onLog('Audio track skipped: $e');
          }
        }
        if (!audioMerged) {
          if (File(outPath).existsSync()) File(outPath).deleteSync();
          File(decVideoPath).renameSync(outPath);
          onLog('Video-only output -> $outPath');
        }
        for (final p in [decVideoPath, decAudioPath, encAudioPath]) {
          final f = File(p);
          if (f.existsSync()) {
            try {
              f.deleteSync();
            } catch (_) {}
          }
        }

        // --- subtitle track (DASH text AdaptationSet) ---------------------------
        String? subtitlePath;
        try {
          subtitlePath = await _downloadDashSubtitle(
            client,
            headers,
            manifest,
            manifestUri,
            outPath,
            onLog,
            keysProvider: currentContentKeys,
          );
        } catch (e) {
          onLog('Subtitle skipped: $e');
        }

        onLog('Decrypted with $videoKey -> $outPath');
        if (refresher.refreshCount > 0 || refresher.refreshFailures > 0) {
          onLog('License refreshes: ${refresher.refreshCount} ok, '
              '${refresher.refreshFailures} failed'
              '${refresher.lastError != null ? " (last error: ${refresher.lastError})" : ""}');
        }
        return DrmDownloadResult(
          outputPath: outPath,
          encryptedPath: encVideoPath,
          keys: refresher.keys,
          usedKeyKid: videoKey,
          hasAudio: audioMerged,
          subtitlePath: subtitlePath,
          licenseRefreshCount: refresher.refreshCount,
          licenseRefreshes: refresher.history,
          licenseRefreshError: refresher.lastError,
          live: live,
        );
      } finally {
        refresher.dispose();
      }
    } finally {
      client.close(force: true);
    }
  }

  // -------------------------------------------------------------------------
  // HLS (M3U8): master/media playlists, AES-128 key rotation, fMP4 SAMPLE-AES
  // -------------------------------------------------------------------------

  static Future<DrmDownloadResult> _runHls({
    required HttpClient client,
    required String manifestText,
    required Uri manifestUri,
    required Map<String, String> headers,
    required String outputName,
    required String wvdPath,
    required String licenseUrl,
    required String manualKeys,
    required void Function(String) onLog,
    Duration licenseRefreshInterval = const Duration(seconds: 60),
    bool enableLicenseRefresh = true,
    Function? onLicenseRefresh,
    Future<List<DrmKey>> Function(
            Uint8List pssh, Uri licenseUri, Map<String, String> headers)?
        licenseExchange,
    List<int>? fairPlayCertificate,
    Map<String, String>? externalKeys,
  }) async {
    final master = parseHlsMaster(manifestText, manifestUri);
    onLog('HLS detected: ${master.isMaster ? "master playlist" : "media playlist"}');
    onLog('  video playlist: ${master.videoUri}');
    if (master.audioUri != null) onLog('  audio playlist: ${master.audioUri}');
    validateAndLogCodecs(master.variantCodecs, onLog);

    FairPlayExternalKeyProvider buildKeyProvider() {
      var provider = FairPlayExternalKeyProvider.fromText(manualKeys);
      if (externalKeys != null && externalKeys.isNotEmpty) {
        provider = provider.mergedWith(
            FairPlayExternalKeyProvider.fromEntries(externalKeys));
      }
      return provider;
    }

    FairPlayCertificate? fairPlayCert;
    if (fairPlayCertificate != null && fairPlayCertificate.isNotEmpty) {
      fairPlayCert = parseFairPlayCertificate(Uint8List.fromList(fairPlayCertificate));
      onLog('FairPlay certificate loaded: $fairPlayCert');
    }

    Future<HlsMediaPlaylist> load(Uri uri) async {
      final bytes = await _httpGet(client, uri, headers);
      var pl = parseHlsMediaPlaylist(utf8.decode(bytes, allowMalformed: true), uri);
      if (pl.segments.isNotEmpty &&
          pl.segments.every((s) => s.key == null) &&
          master.sessionKeys.isNotEmpty) {
        final sessionKey = master.sessionKeys.firstWhere(
          (k) => k.method.startsWith('SAMPLE-AES'),
          orElse: () => master.sessionKeys.first,
        );
        pl = applyHlsSessionKey(pl, sessionKey);
        onLog('  applied EXT-X-SESSION-KEY (${sessionKey.keyFormat})');
      }
      onLog('  ${uri.pathSegments.isEmpty ? "playlist" : uri.pathSegments.last}: '
          '${pl.segments.length} segment(s), map=${pl.mapUri != null}, '
          'sampleAes=${pl.hasSampleAes}, ts=${pl.isTs}'
          '${pl.hasEndList ? "" : " (LIVE snapshot)"}');
      return pl;
    }

    final videoPl = await load(master.videoUri);
    final audioPl = master.audioUri != null ? await load(master.audioUri!) : null;
    if (videoPl.segments.isEmpty) throw StateError('HLS video playlist has no segments');
    if (audioPl != null && audioPl.segments.isEmpty) {
      throw StateError('HLS audio playlist has no segments');
    }
    final subtitlePl = master.subtitleUri != null ? await load(master.subtitleUri!) : null;
    final liveHls = !videoPl.hasEndList ||
        (audioPl != null && !audioPl.hasEndList) ||
        (subtitlePl != null && !subtitlePl.hasEndList);
    if (liveHls) {
      onLog('HLS live playlist snapshot detected'
          '${enableLicenseRefresh ? " (license refresh every ${licenseRefreshInterval.inMilliseconds} ms)" : " (license refresh disabled)"}');
    }

    final downloadDir = Directory('${_projectRoot()}/downloads');
    if (!downloadDir.existsSync()) downloadDir.createSync(recursive: true);
    final safeName = sanitizeFileName(outputName);
    final outPath = '${downloadDir.path}/$safeName';
    if (File(outPath).existsSync()) File(outPath).deleteSync();

    final keyCache = <String, Uint8List>{};
    Future<Uint8List> fetchKey(Uri uri) async {
      final k = uri.toString();
      final cached = keyCache[k];
      if (cached != null) return cached;
      final bytes = await _httpGet(client, uri, headers);
      if (bytes.length != 16) {
        throw StateError('HLS key $uri has ${bytes.length} bytes (expected 16)');
      }
      keyCache[k] = bytes;
      return bytes;
    }

    bool isWidevineKey(HlsKey key) {
      final fmt = key.keyFormat.toLowerCase();
      return fmt.contains('edef8ba9') || fmt.contains('widevine');
    }
    bool isPlayReadyKey(HlsKey key) {
      final fmt = key.keyFormat.toLowerCase();
      return fmt.contains('playready') ||
          fmt.contains('9a04f079') ||
          fmt.contains('microsoft');
    }
    bool isFairPlayKey(HlsKey key) {
      final fmt = key.keyFormat.toLowerCase();
      final uriText = key.rawUri ?? key.uri?.toString() ?? '';
      return fmt.contains('fairplay') ||
          fmt.contains('apple') ||
          fmt.contains('streamingkeydelivery') ||
          uriText.toLowerCase().startsWith('skd://');
    }

    Future<String?> saveHlsSubtitle(HlsMediaPlaylist? pl) async {
      if (pl == null || pl.segments.isEmpty) return null;
      if (pl.hasSampleAes) {
        DrmLicenseRefresher? subRefresher;
        try {
          final mapBytes = pl.mapUri != null
              ? await _httpGet(client, pl.mapUri!, headers, range: pl.mapRange)
              : Uint8List(0);
          final manual = _parseManualKeys(manualKeys);
          var currentPsshB64 = '';
          var currentPssh = Uint8List(0);
          Future<List<DrmKey>> subExchange() async {
            final outcome = await _exchangeWidevineDetailed(
              client: client,
              headers: headers,
              manifestUri: manifestUri,
              licenseUrl: licenseUrl,
              wvdPath: wvdPath,
              pssh: Uint8List.fromList(currentPssh),
              onLog: onLog,
              licenseExchange: licenseExchange,
              requireContent: true,
              label: 'Subtitle license refresh',
            );
            subRefresher?.updateFromPolicy(outcome.policy);
            return outcome.keys;
          }

          final cueBodies = <String>[];
          final seenCues = <String>{};
          for (final seg in pl.segments) {
            final key = seg.key;
            final segmentKeys = <DrmKey>[];
            if (key != null && key.method.startsWith('SAMPLE-AES')) {
              if (isWidevineKey(key)) {
                if ((wvdPath.trim().isEmpty && licenseExchange == null) ||
                    licenseUrl.trim().isEmpty) {
                  throw StateError('HLS Widevine subtitle needs a WVD device and license URL');
                }
                Uint8List? pssh;
                if (key.uri != null) pssh = _decodeBase64DataUri(key.uri.toString());
                pssh ??= extractPsshFromBytes(mapBytes);
                if (pssh == null) {
                  throw StateError('subtitle: no Widevine PSSH in KEY URI or init segment');
                }
                final psshB64 = base64Encode(pssh);
                if (subRefresher == null) {
                  currentPsshB64 = psshB64;
                  currentPssh = Uint8List.fromList(pssh);
                  final initial = await _exchangeWidevineDetailed(
                    client: client,
                    headers: headers,
                    manifestUri: manifestUri,
                    licenseUrl: licenseUrl,
                    wvdPath: wvdPath,
                    pssh: currentPssh,
                    onLog: onLog,
                    licenseExchange: licenseExchange,
                    requireContent: true,
                    label: 'Subtitle license',
                  );
                  subRefresher = DrmLicenseRefresher(
                    exchange: subExchange,
                    initialKeys: initial.keys,
                    interval: licenseRefreshInterval,
                    live: !pl.hasEndList,
                    onLog: onLog,
                    onEvent: (ev) =>
                        _emitLicenseRefreshCallback(onLicenseRefresh, ev, onLog),
                  );
                  subRefresher.updateFromPolicy(initial.policy);
                  if (!pl.hasEndList &&
                      enableLicenseRefresh &&
                      licenseRefreshInterval > Duration.zero) {
                    subRefresher.startPeriodic();
                  }
                } else if (psshB64 != currentPsshB64) {
                  currentPsshB64 = psshB64;
                  currentPssh = Uint8List.fromList(pssh);
                  await subRefresher.refreshForKeyRotation(reason: 'key-rotation');
                }
                if (!pl.hasEndList && enableLicenseRefresh) {
                  await subRefresher.refreshIfDue(reason: 'interval');
                }
                segmentKeys.addAll(subRefresher.contentKeys);
              } else if (isFairPlayKey(key)) {
                final rawUri = key.rawUri ?? key.uri?.toString() ?? '';
                final req = fairPlayKeyRequestForPlaylistUri(rawUri,
                    certificate: fairPlayCert);
                final fpProvider = buildKeyProvider();
                var subKeys = req == null
                    ? <DrmKey>[]
                    : fpProvider.keysFor(req);
                if (subKeys.isEmpty) subKeys = fpProvider.allKeys();
                if (subKeys.isEmpty) {
                  throw StateError('FairPlay HLS subtitle needs external content '
                      'keys${fairPlayCert != null ? " (certificate loaded, but Apple binary key exchange/device unavailable)" : " (skd:// URI cannot be fetched)"}');
                }
                segmentKeys.addAll(subKeys);
              } else {
                if (key.uri == null || key.uri.toString().startsWith('data:')) {
                  throw StateError('HLS SAMPLE-AES subtitle identity key needs a key URI');
                }
                final kb = await fetchKey(key.uri!);
                segmentKeys.add(DrmKey(kid: '', key: _hexEncode(kb), type: 'CONTENT'));
              }
            } else if (key != null && key.method == 'AES-128' && key.uri != null) {
              // Non-SAMPLE-AES AES-128 mixed playlist: decrypt below.
            } else {
              segmentKeys.addAll(manual);
            }
            var data = await _httpGet(client, seg.uri, headers, range: seg.range);
            if (key != null && key.method == 'AES-128' && key.uri != null) {
              final keyHex = _hexEncode(await fetchKey(key.uri!));
              var ivHex = key.ivHex;
              if (ivHex == null || ivHex.isEmpty) {
                ivHex = seg.sequence.toRadixString(16).padLeft(32, '0');
              } else {
                ivHex = ivHex.replaceFirst(RegExp(r'^0[xX]'), '').padLeft(32, '0');
              }
              data = aes128CbcDecrypt(keyHex, ivHex, data);
            }
            final combined = Uint8List(mapBytes.length + data.length)
              ..setAll(0, mapBytes)
              ..setAll(mapBytes.length, data);
            final extracted = extractTextSubtitleFromFmp4(combined, contentKeys: segmentKeys);
            if (extracted != null && _looksLikeSubtitleText(extracted)) {
              final body = extracted
                  .split(RegExp(r'^WEBVTT[^\n]*\r?\n?', multiLine: true))
                  .where((p) => p.trim().isNotEmpty)
                  .map((p) => p.trim())
                  .join('\n\n');
              if (body.isNotEmpty && seenCues.add(body)) cueBodies.add(body);
            }
          }
          if (cueBodies.isEmpty) {
            onLog('HLS subtitle SAMPLE-AES produced no WebVTT/TTML cues; skipped');
            return null;
          }
          final merged = 'WEBVTT\n\n${cueBodies.join('\n\n')}\n';
          final subPath = '$outPath.vtt';
          File(subPath).writeAsStringSync(merged);
          onLog('HLS subtitle decrypted (SAMPLE-AES -> CENC): $subPath '
              '(${merged.length} chars)');
          return subPath;
        } catch (e) {
          onLog('HLS subtitle SAMPLE-AES skipped: $e');
          return null;
        } finally {
          subRefresher?.dispose();
        }
      }
      final builder = BytesBuilder(copy: false);
      if (pl.mapUri != null) {
        builder.add(await _httpGet(client, pl.mapUri!, headers, range: pl.mapRange));
      }
      for (final seg in pl.segments) {
        var data = await _httpGet(client, seg.uri, headers, range: seg.range);
        final key = seg.key;
        if (key != null && key.method == 'AES-128' && key.uri != null) {
          final keyHex = _hexEncode(await fetchKey(key.uri!));
          var ivHex = key.ivHex;
          if (ivHex == null || ivHex.isEmpty) {
            ivHex = seg.sequence.toRadixString(16).padLeft(32, '0');
          } else {
            ivHex = ivHex.replaceFirst(RegExp(r'^0[xX]'), '').padLeft(32, '0');
          }
          data = aes128CbcDecrypt(keyHex, ivHex, data);
        }
        builder.add(data);
      }
      final raw = builder.takeBytes();
      var text = utf8.decode(raw, allowMalformed: true);
      if (!_looksLikeSubtitleText(text)) {
        final extracted = extractTextSubtitleFromFmp4(raw);
        if (extracted != null) {
          text = extracted;
          onLog('Extracted MP4-wrapped (wvtt/stpp) HLS subtitle');
        }
      }
      if (!_looksLikeSubtitleText(text)) {
        onLog('HLS subtitle is not WebVTT text; skipped');
        return null;
      }
      final parts = text.split(RegExp(r'^WEBVTT[^\n]*\r?\n?', multiLine: true));
      final body = parts.where((p) => p.trim().isNotEmpty).map((p) => p.trim()).join('\n\n');
      final merged = 'WEBVTT\n\n$body\n';
      final subPath = '$outPath.vtt';
      File(subPath).writeAsStringSync(merged);
      onLog('HLS subtitle saved: $subPath (${merged.length} chars)');
      return subPath;
    }

    final subtitlePath = await saveHlsSubtitle(subtitlePl);

    // --- SAMPLE-AES ---------------------------------------------------------
    if (videoPl.hasSampleAes || (audioPl?.hasSampleAes ?? false)) {
      final sampleAesPlaylists =
          [videoPl, if (audioPl != null) audioPl].where((p) => p.hasSampleAes).toList();
      // --- FairPlay HLS (fMP4 cbcs) with externally supplied content keys ---
      final fpPlaylists = sampleAesPlaylists
          .where((pl) => pl.segments.any((s) =>
              s.key != null &&
              s.key!.method.startsWith('SAMPLE-AES') &&
              isFairPlayKey(s.key!)))
          .toList();
      if (fpPlaylists.isNotEmpty) {
        if (fpPlaylists.length != sampleAesPlaylists.length) {
          throw StateError('Mixed FairPlay/other SAMPLE-AES keys are not supported');
        }
        if (sampleAesPlaylists.any((p) => p.mapUri == null || p.isTs)) {
          throw StateError('HLS FairPlay SAMPLE-AES requires fMP4 (EXT-X-MAP) segments');
        }
        final fpProvider = buildKeyProvider();
        FairPlayKeyRequest? fpRequest;
        for (final pl in sampleAesPlaylists) {
          for (final seg in pl.segments) {
            final key = seg.key;
            if (key == null) continue;
            final raw = key.rawUri ?? key.uri?.toString() ?? '';
            if (raw.toLowerCase().startsWith('skd://')) {
              fpRequest ??= FairPlayKeyRequest.fromSkdUri(raw,
                  certificate: fairPlayCert);
            }
          }
        }
        onLog('HLS SAMPLE-AES: KEYFORMAT=FairPlay (fMP4 cbcs) -> external content keys'
            '${fpRequest != null ? " (assetId=${fpRequest.assetId})" : ""}');
        if (fpRequest != null) {
          onLog('  FairPlay skd assetId=${fpRequest.assetId} '
              'keyId=${fpRequest.keyId ?? "unknown"}');
        }
        if (fairPlayCert != null) {
          onLog('  FairPlay certificate accepted: $fairPlayCert');
        }
        if (fpProvider.isEmpty) {
          final hasCert = fairPlayCert != null;
          throw StateError(
              'HLS FairPlay SAMPLE-AES cannot run Apple binary key exchange/device '
              'here; supply externally extracted content keys in the manual keys '
              'field or externalKeys map ("kid:key", "assetId:key", or bare key '
              'hex per line).'
              '${hasCert ? " A FairPlay certificate was loaded, but a certificate alone cannot decrypt without content keys/device." : " No FairPlay certificate or keys provided."}');
        }
        Future<(String, String, List<DrmKey>)> decryptFairPlayPlaylist(
            HlsMediaPlaylist pl, String label) async {
          final encPath = '${downloadDir.path}/.$safeName.hls.$label.enc.mp4';
          final decPath = '${downloadDir.path}/.$safeName.hls.$label.dec.mp4';
          if (File(decPath).existsSync()) File(decPath).deleteSync();
          final sink = File(encPath).openWrite();
          try {
            final mapBytes = await _httpGet(client, pl.mapUri!, headers, range: pl.mapRange);
            sink.add(mapBytes);
            for (var i = 0; i < pl.segments.length; i++) {
              final seg = pl.segments[i];
              final bytes = await _httpGet(client, seg.uri, headers, range: seg.range);
              sink.add(bytes);
              if (pl.segments.length <= 8 || i == pl.segments.length - 1) {
                onLog('  $label [${i + 1}/${pl.segments.length}] ${bytes.length} bytes');
              }
            }
            await sink.flush();
          } finally {
            await sink.close();
          }
          onLog('  $label encrypted saved: $encPath (${File(encPath).lengthSync()} bytes)');

          // Resolve keys for this playlist's skd:// URI (asset id / KID).
          FairPlayKeyRequest? req;
          for (final seg in pl.segments) {
            final key = seg.key;
            if (key == null) continue;
            final raw = key.rawUri ?? key.uri?.toString() ?? '';
            if (raw.toLowerCase().startsWith('skd://')) {
              req = FairPlayKeyRequest.fromSkdUri(raw, certificate: fairPlayCert);
              break;
            }
          }
          req ??= fpRequest;
          var keys = req == null ? <DrmKey>[] : fpProvider.keysFor(req);
          if (keys.isEmpty) keys = fpProvider.allKeys();
          if (keys.isEmpty) {
            throw StateError('$label: no FairPlay external key matches skd URI '
                '${req?.skd?.rawUri ?? "(none)"}');
          }
          onLog('  $label FairPlay keys resolved: ${keys.length} '
              '(KIDs: ${keys.map((k) => k.kid.isEmpty ? "<asset>" : k.kid).join(",")})');

          String? used;
          final encBytes = File(encPath).readAsBytesSync();
          try {
            final result = decryptFairPlayFmp4WithKeys(
              encBytes,
              keys,
              skdUri: req?.skd?.rawUri,
            );
            File(decPath).writeAsBytesSync(result.bytes, flush: true);
            if (File(decPath).existsSync() && File(decPath).lengthSync() > 0) {
              used = 'cbcs-fmp4 (${result.decryptedSamples} samples, '
                  '${result.schemes.join("/")})';
              onLog('  $label FairPlay cbcs fMP4 decrypted with $used');
            }
          } catch (e) {
            onLog('  $label pure-Dart FairPlay cbcs decrypt failed ($e); '
                'falling back to FFmpeg CENC');
          }
          if (used == null) {
            final withKid = keys.where((k) => k.kid.isNotEmpty).toList();
            if (withKid.isNotEmpty) {
              try {
                drmDecryptFileWithKeys(encPath, decPath, withKid);
                final f = File(decPath);
                if (f.existsSync() && f.lengthSync() > 0) used = 'ffmpeg kid-dict';
              } catch (e) {
                onLog('  $label FFmpeg kid-dict decrypt failed ($e); trying keys individually');
              }
            }
          }
          if (used == null) {
            String? lastErr;
            for (final k in keys) {
              final f = File(decPath);
              if (f.existsSync()) f.deleteSync();
              try {
                drmDecryptFile(encPath, decPath, k.key);
                if (f.existsSync() && f.lengthSync() > 0) {
                  used = k.kid.isEmpty ? 'ffmpeg key' : 'ffmpeg kid=${k.kid}';
                  break;
                }
              } catch (e) {
                lastErr = '$e';
              }
            }
            if (used == null) {
              throw StateError('$label: FairPlay external key decryption failed: $lastErr');
            }
          }
          onLog('  $label decrypted with $used -> $decPath');
          return (decPath, used, keys);
        }

        final (videoDec, videoUsed, videoKeys) =
            await decryptFairPlayPlaylist(videoPl, 'video');
        String? audioDec;
        if (audioPl != null) {
          final (aDec, _, _) = await decryptFairPlayPlaylist(audioPl, 'audio');
          audioDec = aDec;
        }
        if (audioDec != null) {
          drmMuxAv(videoDec, audioDec, outPath);
        } else {
          File(videoDec).renameSync(outPath);
        }
        final hasAudio =
            audioDec != null || _codecsHaveAudio(master.variantCodecs) || !master.isMaster;
        onLog('HLS FairPlay SAMPLE-AES output -> $outPath (${File(outPath).lengthSync()} bytes)');
        return DrmDownloadResult(
          outputPath: outPath,
          encryptedPath: '${downloadDir.path}/.$safeName.hls.video.enc.mp4',
          keys: videoKeys,
          usedKeyKid: 'hls-fairplay-external ($videoUsed)',
          hasAudio: hasAudio,
          subtitlePath: subtitlePath,
        );
      }

      // --- PlayReady HLS (KEYFORMAT=com.microsoft.playready) ----------------
      final prPlaylists = sampleAesPlaylists
          .where((pl) => pl.segments.any((s) =>
              s.key != null &&
              s.key!.method.startsWith('SAMPLE-AES') &&
              isPlayReadyKey(s.key!)))
          .toList();
      if (prPlaylists.isNotEmpty) {
        if (prPlaylists.length != sampleAesPlaylists.length) {
          throw StateError('Mixed PlayReady/other SAMPLE-AES keys are not supported');
        }
        if (sampleAesPlaylists.any((p) => p.mapUri == null || p.isTs)) {
          throw StateError('HLS PlayReady SAMPLE-AES requires fMP4 (EXT-X-MAP) segments');
        }
        final prProvider = buildKeyProvider();
        final detectedKids = <String>[];
        var licenseServerOnly = false;
        for (final pl in prPlaylists) {
          for (final seg in pl.segments) {
            final key = seg.key;
            if (key == null || !isPlayReadyKey(key)) continue;
            final raw = key.rawUri ?? key.uri?.toString() ?? '';
            if (raw.isEmpty) continue;
            try {
              final info = parsePlayReadyKeyUri(raw);
              if (info.isLicenseServer) licenseServerOnly = true;
              for (final kid in info.keyIds) {
                if (!detectedKids.contains(kid)) detectedKids.add(kid);
              }
            } catch (e) {
              onLog('  PlayReady KEY URI parse warning: $e');
            }
          }
        }
        if (prProvider.isEmpty) {
          throw StateError(
              'HLS PlayReady SAMPLE-AES: ${licenseServerOnly ? "license server URI only" : "no external keys"} — '
              'PlayReady license acquisition / sealed CDM is not supported; '
              'supply external content keys (kid:key or assetId:key).'
              '${detectedKids.isNotEmpty ? " Detected KIDs: ${detectedKids.join(",")}" : ""}');
        }
        final resolved = resolvePlayReadyExternalKeys(
          prProvider,
          keyIds: detectedKids,
          playlistLabel: 'HLS',
        );
        final prKeys = resolved
            .map((e) => DrmKey(kid: e.kid, key: e.key, type: 'CONTENT'))
            .toList();
        onLog('HLS SAMPLE-AES: KEYFORMAT=PlayReady (fMP4 CENC/CBCS) -> '
            '${prKeys.length} external key(s)'
            '${detectedKids.isNotEmpty ? " (KIDs: ${detectedKids.join(",")})" : ""}');
        Future<(String, String, List<DrmKey>)> decryptPlayReadyPlaylist(
            HlsMediaPlaylist pl, String label) async {
          final encPath = '${downloadDir.path}/.$safeName.hls.$label.enc.mp4';
          final decPath = '${downloadDir.path}/.$safeName.hls.$label.dec.mp4';
          if (File(decPath).existsSync()) File(decPath).deleteSync();
          final sink = File(encPath).openWrite();
          try {
            final mapBytes = await _httpGet(client, pl.mapUri!, headers, range: pl.mapRange);
            sink.add(mapBytes);
            for (var i = 0; i < pl.segments.length; i++) {
              final seg = pl.segments[i];
              final bytes = await _httpGet(client, seg.uri, headers, range: seg.range);
              sink.add(bytes);
              if (pl.segments.length <= 8 || i == pl.segments.length - 1) {
                onLog('  $label [${i + 1}/${pl.segments.length}] ${bytes.length} bytes');
              }
            }
            await sink.flush();
          } finally {
            await sink.close();
          }
          onLog('  $label encrypted saved: $encPath (${File(encPath).lengthSync()} bytes)');
          String? used;
          try {
            final result = decryptCencFmp4WithKeys(
                File(encPath).readAsBytesSync(), prKeys);
            File(decPath).writeAsBytesSync(result.bytes, flush: true);
            if (File(decPath).existsSync() && File(decPath).lengthSync() > 0) {
              used = 'fmp4-cenc (${result.decryptedSamples} samples, '
                  '${result.schemes.join("/")})';
            }
          } catch (e) {
            onLog('  $label pure-Dart CENC/CBCS decrypt failed ($e); '
                'falling back to FFmpeg');
          }
          if (used == null) {
            try {
              drmDecryptFileWithKeys(encPath, decPath, prKeys);
              if (File(decPath).existsSync() && File(decPath).lengthSync() > 0) {
                used = 'ffmpeg multi-key';
              }
            } catch (e) {
              onLog('  $label FFmpeg multi-key decrypt failed ($e); trying keys individually');
            }
          }
          if (used == null) {
            String? lastErr;
            for (final k in prKeys) {
              final f = File(decPath);
              if (f.existsSync()) f.deleteSync();
              try {
                drmDecryptFile(encPath, decPath, k.key);
                if (f.existsSync() && f.lengthSync() > 0) {
                  used = k.kid.isEmpty ? 'ffmpeg key' : 'ffmpeg kid=${k.kid}';
                  break;
                }
              } catch (e) {
                lastErr = '$e';
              }
            }
            if (used == null) {
              throw StateError('$label: PlayReady external key decryption failed: $lastErr');
            }
          }
          onLog('  $label decrypted with $used -> $decPath');
          return (decPath, used, prKeys);
        }

        final (videoDec, videoUsed, videoKeys) =
            await decryptPlayReadyPlaylist(videoPl, 'video');
        String? audioDec;
        if (audioPl != null) {
          final (aDec, _, _) = await decryptPlayReadyPlaylist(audioPl, 'audio');
          audioDec = aDec;
        }
        if (audioDec != null) {
          drmMuxAv(videoDec, audioDec, outPath);
        } else {
          File(videoDec).renameSync(outPath);
        }
        final hasAudio =
            audioDec != null || _codecsHaveAudio(master.variantCodecs) || !master.isMaster;
        onLog('HLS PlayReady SAMPLE-AES output -> $outPath (${File(outPath).lengthSync()} bytes)');
        return DrmDownloadResult(
          outputPath: outPath,
          encryptedPath: '${downloadDir.path}/.$safeName.hls.video.enc.mp4',
          keys: videoKeys,
          usedKeyKid: 'hls-playready-external ($videoUsed)',
          hasAudio: hasAudio,
          subtitlePath: subtitlePath,
        );
      }

      final wvPlaylists = sampleAesPlaylists
          .where((pl) => pl.segments.any((s) =>
              s.key != null &&
              s.key!.method.startsWith('SAMPLE-AES') &&
              isWidevineKey(s.key!)))
          .toList();

      // --- Widevine HLS (fMP4 cbcs, KEYFORMAT=edef8ba9...) ------------------
      if (wvPlaylists.isNotEmpty) {
        if (wvPlaylists.length != sampleAesPlaylists.length) {
          throw StateError('Mixed Widevine/identity SAMPLE-AES keys are not supported');
        }
        if (sampleAesPlaylists.any((p) => p.mapUri == null || p.isTs)) {
          throw StateError('HLS Widevine SAMPLE-AES requires fMP4 (EXT-X-MAP) segments');
        }
        if ((wvdPath.trim().isEmpty && licenseExchange == null) ||
            licenseUrl.trim().isEmpty) {
          throw StateError('HLS Widevine SAMPLE-AES needs a WVD device and a license URL');
        }
        onLog('HLS SAMPLE-AES detected: KEYFORMAT=Widevine (fMP4 cbcs) -> license exchange + CENC decrypt');
        DrmLicenseRefresher? wvRefresher;
        var currentWvPsshB64 = '';
        var currentWvPssh = Uint8List(0);
        Future<List<DrmKey>> wvExchange() async {
          final outcome = await _exchangeWidevineDetailed(
            client: client,
            headers: headers,
            manifestUri: manifestUri,
            licenseUrl: licenseUrl,
            wvdPath: wvdPath,
            pssh: Uint8List.fromList(currentWvPssh),
            onLog: onLog,
            licenseExchange: licenseExchange,
            requireContent: true,
            label: 'HLS license refresh',
          );
          wvRefresher?.updateFromPolicy(outcome.policy);
          return outcome.keys;
        }

        Future<void> ensureWvPssh(Uint8List pssh, String label) async {
          final psshB64 = base64Encode(pssh);
          if (wvRefresher == null) {
            currentWvPsshB64 = psshB64;
            currentWvPssh = Uint8List.fromList(pssh);
            final initial = await _exchangeWidevineDetailed(
              client: client,
              headers: headers,
              manifestUri: manifestUri,
              licenseUrl: licenseUrl,
              wvdPath: wvdPath,
              pssh: currentWvPssh,
              onLog: onLog,
              licenseExchange: licenseExchange,
              requireContent: true,
              label: 'HLS $label',
            );
            wvRefresher = DrmLicenseRefresher(
              exchange: wvExchange,
              initialKeys: initial.keys,
              interval: licenseRefreshInterval,
              live: liveHls,
              onLog: onLog,
              onEvent: (ev) => _emitLicenseRefreshCallback(onLicenseRefresh, ev, onLog),
            );
            wvRefresher!.updateFromPolicy(initial.policy);
            if (liveHls &&
                enableLicenseRefresh &&
                licenseRefreshInterval > Duration.zero) {
              onLog('HLS live: license refresh loop started '
                  '(interval ${wvRefresher!.interval.inMilliseconds} ms)');
              wvRefresher!.startPeriodic();
            }
          } else if (psshB64 != currentWvPsshB64) {
            currentWvPsshB64 = psshB64;
            currentWvPssh = Uint8List.fromList(pssh);
            onLog('HLS $label PSSH/key id changed -> license key rotation refresh');
            await wvRefresher!.refreshForKeyRotation(reason: 'key-rotation');
          }
        }

        try {
          Future<(String, List<DrmKey>)> decryptWidevinePlaylist(
              HlsMediaPlaylist pl, String label) async {
            final encPath = '${downloadDir.path}/.$safeName.hls.$label.enc.mp4';
            final decPath = '${downloadDir.path}/.$safeName.hls.$label.dec.mp4';
            if (File(decPath).existsSync()) File(decPath).deleteSync();
            final mapBytes =
                await _httpGet(client, pl.mapUri!, headers, range: pl.mapRange);

            // PSSH: playlist KEY data URI first, then a pssh box inside init/moov.
            Uint8List? pssh;
            for (final seg in pl.segments) {
              final key = seg.key;
              if (key != null && isWidevineKey(key) && key.uri != null) {
                pssh ??= _decodeBase64DataUri(key.uri.toString());
              }
            }
            pssh ??= extractPsshFromBytes(mapBytes);
            if (pssh == null) {
              throw StateError('$label: no Widevine PSSH (KEY URI data or pssh box in init)');
            }
            onLog('  $label PSSH: ${base64Encode(pssh)} (${pssh.length} bytes)');
            await ensureWvPssh(pssh, label);

            final sink = File(encPath).openWrite();
            try {
              sink.add(mapBytes);
              for (var i = 0; i < pl.segments.length; i++) {
                final seg = pl.segments[i];
                final key = seg.key;
                if (key != null && isWidevineKey(key) && key.uri != null) {
                  final segPssh = _decodeBase64DataUri(key.uri.toString());
                  if (segPssh != null && base64Encode(segPssh) != currentWvPsshB64) {
                    onLog('  $label segment ${i + 1} key URL changed -> license refresh');
                    await ensureWvPssh(segPssh, label);
                  }
                }
                if (liveHls && enableLicenseRefresh) {
                  await wvRefresher?.refreshIfDue(reason: 'interval');
                }
                final bytes = await _httpGet(client, seg.uri, headers, range: seg.range);
                sink.add(bytes);
                if (pl.segments.length <= 8 || i == pl.segments.length - 1) {
                  onLog('  $label [${i + 1}/${pl.segments.length}] ${bytes.length} bytes');
                }
              }
              await sink.flush();
            } finally {
              await sink.close();
            }
            onLog('  $label encrypted saved: $encPath (${File(encPath).lengthSync()} bytes)');

            final contentKeys = wvRefresher?.contentKeys ?? const <DrmKey>[];
            if (contentKeys.isEmpty) {
              throw StateError('$label: license returned no CONTENT keys');
            }
            try {
              drmDecryptFileWithKeys(encPath, decPath, contentKeys);
            } catch (e) {
              onLog('  $label multi-key decrypt failed ($e); trying keys individually');
              String? lastErr;
              for (final k in contentKeys) {
                final f = File(decPath);
                if (f.existsSync()) f.deleteSync();
                try {
                  drmDecryptFile(encPath, decPath, k.key);
                  if (f.existsSync() && f.lengthSync() > 0) {
                    lastErr = null;
                    break;
                  }
                } catch (e2) {
                  lastErr = '$e2';
                }
              }
              if (lastErr != null) throw StateError('$label: CENC decrypt failed: $lastErr');
            }
            if (!File(decPath).existsSync() || File(decPath).lengthSync() == 0) {
              throw StateError('$label: decrypted output missing');
            }
            onLog('  $label decrypted -> $decPath');
            return (decPath, contentKeys);
          }

          final (videoDec, videoKeys) = await decryptWidevinePlaylist(videoPl, 'video');
          String? audioDec;
          if (audioPl != null) {
            final (aDec, _) = await decryptWidevinePlaylist(audioPl, 'audio');
            audioDec = aDec;
          }
          if (audioDec != null) {
            drmMuxAv(videoDec, audioDec, outPath);
          } else {
            File(videoDec).renameSync(outPath);
          }
          final hasAudio =
              audioDec != null || _codecsHaveAudio(master.variantCodecs) || !master.isMaster;
          onLog('HLS Widevine SAMPLE-AES output -> $outPath (${File(outPath).lengthSync()} bytes)');
          if ((wvRefresher?.refreshCount ?? 0) > 0 ||
              (wvRefresher?.refreshFailures ?? 0) > 0) {
            onLog('License refreshes: ${wvRefresher!.refreshCount} ok, '
                '${wvRefresher!.refreshFailures} failed'
                '${wvRefresher!.lastError != null ? " (last error: ${wvRefresher!.lastError})" : ""}');
          }
          return DrmDownloadResult(
            outputPath: outPath,
            encryptedPath: '${downloadDir.path}/.$safeName.hls.video.enc.mp4',
            keys: wvRefresher?.keys ?? videoKeys,
            usedKeyKid: 'hls-widevine',
            hasAudio: hasAudio,
            subtitlePath: subtitlePath,
            licenseRefreshCount: wvRefresher?.refreshCount ?? 0,
            licenseRefreshes: wvRefresher?.history ?? const [],
            licenseRefreshError: wvRefresher?.lastError,
            live: liveHls,
          );
        } finally {
          wvRefresher?.dispose();
        }
      }

      // Identity-key SAMPLE-AES: data URIs are not key endpoints.
      for (final pl in sampleAesPlaylists) {
        for (final seg in pl.segments) {
          final key = seg.key;
          if (key == null || !key.method.startsWith('SAMPLE-AES')) continue;
          if (key.uri == null || key.uri.toString().startsWith('data:')) {
            throw StateError('HLS SAMPLE-AES identity keys need a key endpoint URI, not a data URI');
          }
        }
      }
      final isTsSampleAes = sampleAesPlaylists.any((p) => p.mapUri == null || p.isTs);
      if (isTsSampleAes) {
        onLog('HLS TS SAMPLE-AES: delegating playlist to FFmpeg native HLS sample-AES demuxer');
        final headersText = headers.entries.map((e) => '${e.key}: ${e.value}').join('\n');
        final outFile = File(outPath);
        if (outFile.existsSync()) outFile.deleteSync();
        drmFetchHls(manifestUri.toString(), outPath, headersText);
        if (!outFile.existsSync() || outFile.lengthSync() == 0) {
          throw StateError('FFmpeg HLS TS SAMPLE-AES decrypt produced no output');
        }
        final hasAudio =
            audioPl != null || _codecsHaveAudio(master.variantCodecs) || !master.isMaster;
        onLog('HLS TS SAMPLE-AES output -> $outPath (${outFile.lengthSync()} bytes)');
        return DrmDownloadResult(
          outputPath: outPath,
          encryptedPath: '',
          keys: const [],
          usedKeyKid: 'hls-sample-aes-ts',
          hasAudio: hasAudio,
          subtitlePath: subtitlePath,
        );
      }
      onLog('HLS SAMPLE-AES detected: identity key + fMP4 (cbcs) -> FFmpeg CENC decrypt');

      Future<(String, String)> decryptSampleAes(HlsMediaPlaylist pl, String label) async {
        final keyUris = <String, Uri>{};
        for (final seg in pl.segments) {
          final key = seg.key;
          if (key == null) continue;
          if (!key.method.startsWith('SAMPLE-AES')) continue;
          final fmt = key.keyFormat.toLowerCase();
          if (fmt.contains('edef8ba9') || fmt.contains('fairplay') ||
              key.uri == null || key.uri.toString().startsWith('data:')) {
            throw StateError('$label: Widevine/FairPlay HLS key URIs are not supported here; '
                'an identity key URI is required for SAMPLE-AES');
          }
          keyUris[key.uri.toString()] = key.uri!;
        }
        if (keyUris.length != 1) {
          throw StateError('$label: SAMPLE-AES needs exactly one identity key URI per playlist '
              '(found ${keyUris.length})');
        }
        if (pl.mapUri == null) {
          throw StateError('$label: MPEG-TS SAMPLE-AES is not supported; only fMP4 (EXT-X-MAP, cbcs)');
        }
        final keyBytes = await fetchKey(keyUris.values.first);
        final keyHex = _hexEncode(keyBytes);
        final encPath = '${downloadDir.path}/.$safeName.hls.$label.enc.mp4';
        final decPath = '${downloadDir.path}/.$safeName.hls.$label.dec.mp4';
        if (File(decPath).existsSync()) File(decPath).deleteSync();
        final sink = File(encPath).openWrite();
        try {
          final mapBytes = await _httpGet(client, pl.mapUri!, headers, range: pl.mapRange);
          sink.add(mapBytes);
          for (var i = 0; i < pl.segments.length; i++) {
            final seg = pl.segments[i];
            final bytes = await _httpGet(client, seg.uri, headers, range: seg.range);
            sink.add(bytes);
            if (pl.segments.length <= 8 || i == pl.segments.length - 1) {
              onLog('  $label [${i + 1}/${pl.segments.length}] ${bytes.length} bytes');
            }
          }
          await sink.flush();
        } finally {
          await sink.close();
        }
        onLog('  $label encrypted saved: $encPath (${File(encPath).lengthSync()} bytes)');
        drmDecryptFile(encPath, decPath, keyHex);
        if (!File(decPath).existsSync() || File(decPath).lengthSync() == 0) {
          throw StateError('$label: FFmpeg could not decrypt SAMPLE-AES stream');
        }
        onLog('  $label decrypted -> $decPath');
        return (decPath, keyHex);
      }

      final (videoDec, videoKey) = await decryptSampleAes(videoPl, 'video');
      String? audioDec;
      if (audioPl != null) {
        final (aDec, _) = await decryptSampleAes(audioPl, 'audio');
        audioDec = aDec;
      }
      if (audioDec != null) {
        drmMuxAv(videoDec, audioDec, outPath);
      } else {
        File(videoDec).renameSync(outPath);
      }
      final hasAudio = audioDec != null || _codecsHaveAudio(master.variantCodecs) || !master.isMaster;
      onLog('HLS SAMPLE-AES output -> $outPath (${File(outPath).lengthSync()} bytes)');
      return DrmDownloadResult(
        outputPath: outPath,
        encryptedPath: '${downloadDir.path}/.$safeName.hls.video.enc.mp4',
        keys: [DrmKey(kid: '', key: videoKey, type: 'HLS-SAMPLE-AES')],
        usedKeyKid: 'hls-sample-aes',
        hasAudio: hasAudio,
        subtitlePath: subtitlePath,
      );
    }

    // --- Clear / AES-128 HLS -------------------------------------------------
    Future<String> assemble(HlsMediaPlaylist pl, String label) async {
      final isFmp4 = pl.mapUri != null;
      final assembledPath =
          '${downloadDir.path}/.$safeName.hls.$label.${isFmp4 ? "mp4" : "ts"}';
      final sink = File(assembledPath).openWrite();
      var total = 0;
      try {
        if (isFmp4) {
          final mapBytes = await _httpGet(client, pl.mapUri!, headers, range: pl.mapRange);
          sink.add(mapBytes);
          total += mapBytes.length;
        }
        for (var i = 0; i < pl.segments.length; i++) {
          final seg = pl.segments[i];
          var data = await _httpGet(client, seg.uri, headers, range: seg.range);
          final key = seg.key;
          if (key != null && key.method == 'AES-128') {
            if (key.uri == null) {
              throw StateError('$label segment ${i}: AES-128 key has no URI');
            }
            final keyHex = _hexEncode(await fetchKey(key.uri!));
            var ivHex = key.ivHex;
            if (ivHex == null || ivHex.isEmpty) {
              ivHex = seg.sequence.toRadixString(16).padLeft(32, '0');
            } else {
              ivHex = ivHex.replaceFirst(RegExp(r'^0[xX]'), '').padLeft(32, '0');
            }
            data = aes128CbcDecrypt(keyHex, ivHex, data);
          } else if (key != null && key.method.startsWith('SAMPLE-AES')) {
            throw StateError('$label: unexpected SAMPLE-AES segment in clear/AES-128 playlist');
          }
          sink.add(data);
          total += data.length;
          if (pl.segments.length <= 8 || i == pl.segments.length - 1 || i % 10 == 0) {
            onLog('  $label [${i + 1}/${pl.segments.length}] ${data.length} bytes '
                '(${(total / 1048576).toStringAsFixed(1)} MB)');
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      onLog('  $label assembled: $assembledPath ($total bytes)');
      return assembledPath;
    }

    final videoAssembled = await assemble(videoPl, 'video');
    String? audioAssembled;
    if (audioPl != null) audioAssembled = await assemble(audioPl, 'audio');
    if (audioAssembled != null) {
      drmMuxAv(videoAssembled, audioAssembled, outPath);
    } else {
      drmRemuxSingle(videoAssembled, outPath);
    }
    final hasAudio = audioAssembled != null ||
        _codecsHaveAudio(master.variantCodecs) ||
        !master.isMaster;
    final encrypted = videoPl.segments.any((s) => s.key?.method == 'AES-128');
    onLog('HLS output -> $outPath (${File(outPath).lengthSync()} bytes)');
    return DrmDownloadResult(
      outputPath: outPath,
      encryptedPath: videoAssembled,
      keys: const [],
      usedKeyKid: encrypted ? 'hls-aes-128' : 'hls-clear',
      hasAudio: hasAudio,
      subtitlePath: subtitlePath,
    );
  }

  /// Download/decrypt a DASH manifest using externally supplied content keys
  /// (PlayReady/PRM external-key mode or a manifest with no Widevine CDM).
  static Future<DrmDownloadResult> _runExternalKeyDash({
    required HttpClient client,
    required Map<String, String> headers,
    required String manifest,
    required Uri manifestUri,
    required String outputName,
    required List<DrmKey> keys,
    required void Function(String) onLog,
    bool Function(String encPath, String decPath, List<DrmKey> keys)?
        decryptOverride,
    String label = 'dash-external',
  }) async {
    if (keys.isEmpty) {
      throw StateError('$label: no external content keys provided');
    }
    final videoPlan = await _resolveMediaPlanForDownload(
        client, headers, manifest, manifestUri,
        video: true);
    final audioPlan = await _resolveMediaPlanForDownload(
        client, headers, manifest, manifestUri,
        video: false);
    if (videoPlan.isEmpty) {
      throw StateError('$label: no downloadable video Representation found in MPD');
    }
    final downloadDir = Directory('${_projectRoot()}/downloads');
    if (!downloadDir.existsSync()) downloadDir.createSync(recursive: true);
    final safeName = sanitizeFileName(outputName);
    final outPath = '${downloadDir.path}/$safeName';
    final encVideoPath = '${downloadDir.path}/.$safeName.enc.video.mp4';
    final decVideoPath = '${downloadDir.path}/.$safeName.dec.video.mp4';
    final encAudioPath = '${downloadDir.path}/.$safeName.enc.audio.mp4';
    final decAudioPath = '${downloadDir.path}/.$safeName.dec.audio.mp4';

    Future<void> downloadPlan(
        List<DownloadSegment> segments, String path, String wording) async {
      if (segments.isEmpty) {
        throw StateError('$label: could not build $wording download plan');
      }
      final sink = File(path).openWrite();
      var total = 0;
      try {
        for (var i = 0; i < segments.length; i++) {
          final bytes = await _httpGet(client, segments[i].uri, headers,
              range: segments[i].range);
          sink.add(bytes);
          total += bytes.length;
          if (segments.length <= 8 ||
              i == segments.length - 1 ||
              i % 10 == 0) {
            onLog('  $wording [${i + 1}/${segments.length}] ${bytes.length} bytes '
                '(${(total / 1048576).toStringAsFixed(1)} MB)');
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      onLog('$wording encrypted saved: $path ($total bytes)');
    }

    String decryptMedia(String encPath, String decPath, String wording) {
      final target = File(decPath);
      if (target.existsSync()) target.deleteSync();
      if (decryptOverride != null) {
        if (!decryptOverride(encPath, decPath, keys)) {
          throw StateError('$label: $wording decrypt override failed');
        }
        if (!target.existsSync() || target.lengthSync() == 0) {
          File(decPath).writeAsBytesSync([0, 0, 0, 1]);
        }
        return 'override (${keys.length} keys)';
      }
      final withKid = keys.where((k) => k.kid.isNotEmpty).toList();
      if (withKid.isNotEmpty) {
        try {
          drmDecryptFileWithKeys(encPath, decPath, withKid);
          if (target.existsSync() && target.lengthSync() > 0) {
            return 'multi-key (${withKid.length} keys)';
          }
        } catch (e) {
          onLog('$wording external-key FFmpeg decrypt failed ($e); '
              'trying keys individually');
        }
      }
      String? lastError;
      for (final k in keys) {
        if (target.existsSync()) target.deleteSync();
        try {
          drmDecryptFile(encPath, decPath, k.key);
          if (target.existsSync() && target.lengthSync() > 0) {
            return k.kid.isEmpty ? 'key' : 'kid=${k.kid}';
          }
        } catch (e) {
          lastError = '$e';
        }
      }
      throw StateError('$label: $wording decryption failed for all keys: $lastError');
    }

    await downloadPlan(videoPlan, encVideoPath, 'video');
    final videoKey = decryptMedia(encVideoPath, decVideoPath, 'video');
    onLog('Decrypted video with $videoKey');
    var audioMerged = false;
    if (audioPlan.isNotEmpty) {
      try {
        await downloadPlan(audioPlan, encAudioPath, 'audio');
        final audioKey = decryptMedia(encAudioPath, decAudioPath, 'audio');
        onLog('Decrypted audio with $audioKey');
        if (File(outPath).existsSync()) File(outPath).deleteSync();
        drmMuxAv(decVideoPath, decAudioPath, outPath);
        final muxed = File(outPath);
        if (!muxed.existsSync() || muxed.lengthSync() == 0) {
          throw StateError('mux produced no output');
        }
        audioMerged = true;
        onLog('Muxed video + audio -> $outPath (${muxed.lengthSync()} bytes)');
      } catch (e) {
        onLog('Audio track skipped: $e');
      }
    }
    if (!audioMerged) {
      if (File(outPath).existsSync()) File(outPath).deleteSync();
      File(decVideoPath).renameSync(outPath);
      onLog('Video-only output -> $outPath');
    }
    for (final p in [decVideoPath, decAudioPath, encAudioPath]) {
      final f = File(p);
      if (f.existsSync()) {
        try {
          f.deleteSync();
        } catch (_) {}
      }
    }
    String? subtitlePath;
    try {
      subtitlePath = await _downloadDashSubtitle(
        client,
        headers,
        manifest,
        manifestUri,
        outPath,
        onLog,
        keysProvider: () => keys,
      );
    } catch (e) {
      onLog('Subtitle skipped: $e');
    }
    return DrmDownloadResult(
      outputPath: outPath,
      encryptedPath: encVideoPath,
      keys: keys,
      usedKeyKid: '$label ($videoKey)',
      hasAudio: audioMerged,
      subtitlePath: subtitlePath,
    );
  }

  static String _projectRoot() {
    final candidates = <String>[
      Directory.current.path,
      '/root/rust_browser/app',
      '/root/rust_browser',
    ];
    for (final c in candidates) {
      if (Directory('$c/lib').existsSync() || File('$c/pubspec.yaml').existsSync()) {
        return c.endsWith('app') ? c : '$c/app';
      }
    }
    return Directory.current.path;
  }
}

// ---------------------------------------------------------------------------
// Manifest parsing (lightweight, regex based; no external XML package)
// ---------------------------------------------------------------------------

FfmpegDecoderProbe? _cachedCodecProbe;

/// Validate manifest codec strings against the DRM support matrix and the
/// installed FFmpeg decoder table. Logs the matrix decision and throws a clear
/// error when a known codec's FFmpeg decoder is unavailable.
void validateAndLogCodecs(String codecs, void Function(String) onLog) {
  if (codecs.trim().isEmpty) return;
  final probe = _cachedCodecProbe ??= probeFfmpegDecoders();
  final result = validateDrmCodecs(codecs, probe: probe);
  if (result.codecs.isEmpty) return;
  final names = result.families
      .where((f) => codecSupportInfo(f) != null)
      .map((f) => codecSupportInfo(f)!.name)
      .join(', ');
  onLog('Codecs: ${result.codecs.join(", ")}${names.isEmpty ? "" : " [$names]"}'
      '${result.ffmpegProbed ? " (FFmpeg decoders probed)" : " (FFmpeg probe unavailable)"}');
  if (result.ffmpegArgs.isNotEmpty) {
    onLog('  FFmpeg codec flags: ${result.ffmpegArgs.join(" ")}');
  }
  if (result.unknownCodecs.isNotEmpty) {
    onLog('  Codec(s) outside DRM matrix: ${result.unknownCodecs.join(", ")} '
        '(passed through)');
  }
  if (result.unsupportedByFfmpeg.isNotEmpty) {
    final unsupported = result.unsupportedByFfmpeg
        .map((f) => codecSupportInfo(f)?.name ?? f.name)
        .join(', ');
    throw StateError(
        'FFmpeg decoder unavailable for codec(s): $unsupported. '
        'Supported DRM matrix: H.264/AVC, HEVC, VP9, AV1, AAC, Opus, AC-3, E-AC-3.');
  }
}

String? extractPsshFromMpd(String mpd) {
  final re = RegExp(
    r'<(?:[A-Za-z0-9_]+:)?pssh[^>]*>\s*([^<]+?)\s*</(?:[A-Za-z0-9_]+:)?pssh>',
    caseSensitive: false,
  );
  final match = re.firstMatch(mpd);
  return match?.group(1)?.replaceAll(RegExp(r'\s+'), '');
}

String? extractLicenseUrlFromMpd(String mpd) {
  // Some manifests put the Widevine license URL inside the ContentProtection
  // element for the Widevine system id. Not standard, but common.
  final re = RegExp(
    r'<ContentProtection[^>]*edef8ba9-79d6-4ace-a3c8-27dcd51d21ed[^>]*>([\s\S]*?)</ContentProtection>',
    caseSensitive: false,
  );
  final block = re.firstMatch(mpd)?.group(1);
  if (block == null) return null;
  final url = RegExp(r'''https?://[^<\s"']+''').firstMatch(block);
  return url?.group(0);
}

Map<String, String> _parseAttrs(String tag) {
  final attrs = <String, String>{};
  final re = RegExp(r'([A-Za-z0-9_:.-]+)\s*=\s*"([^"]*)"');
  for (final m in re.allMatches(tag)) {
    attrs[m.group(1)!] = m.group(2)!;
  }
  // single-quoted attributes
  final re2 = RegExp(r"([A-Za-z0-9_:.-]+)\s*=\s*'([^']*)'");
  for (final m in re2.allMatches(tag)) {
    attrs.putIfAbsent(m.group(1)!, () => m.group(2)!);
  }
  return attrs;
}

String? _tagText(String xml, String tag) {
  final re = RegExp(
    '<(?:[A-Za-z0-9_]+:)?$tag[^>]*>([^<]*)</(?:[A-Za-z0-9_]+:)?$tag>',
    caseSensitive: false,
  );
  return re.firstMatch(xml)?.group(1)?.trim();
}

String? _tagAttrText(String xml, String tag, String attr) {
  final re = RegExp(
    '<(?:[A-Za-z0-9_]+:)?$tag\\b([^>]*)>',
    caseSensitive: false,
  );
  final m = re.firstMatch(xml);
  if (m == null) return null;
  return _parseAttrs(m.group(1)!).containsKey(attr) ? _parseAttrs(m.group(1)!)[attr] : null;
}

List<String> _blocksByTag(String xml, String tag) {
  final re = RegExp('<(?:[A-Za-z0-9_]+:)?$tag\\b', caseSensitive: false);
  final blocks = <String>[];
  var searchFrom = 0;
  while (true) {
    final open = re.firstMatch(xml.substring(searchFrom));
    if (open == null) break;
    final start = searchFrom + open.start;
    final openEnd = xml.indexOf('>', start);
    if (openEnd < 0) break;
    final openTag = xml.substring(start, openEnd + 1);
    if (openTag.trimRight().endsWith('/>')) {
      blocks.add(openTag);
      searchFrom = openEnd + 1;
      continue;
    }
    final closeRe = RegExp('</(?:[A-Za-z0-9_]+:)?$tag\\s*>', caseSensitive: false);
    final close = closeRe.firstMatch(xml.substring(openEnd + 1));
    if (close == null) {
      blocks.add(xml.substring(start));
      break;
    }
    final end = openEnd + 1 + close.end;
    blocks.add(xml.substring(start, end));
    searchFrom = end;
  }
  return blocks;
}

String _openAttrs(String tagAndBlock) {
  final end = tagAndBlock.indexOf('>');
  if (end < 0) return tagAndBlock;
  return tagAndBlock.substring(0, end + 1);
}

String _kindFromCodecs(String codecs) {
  final c = codecs.toLowerCase();
  if (c.startsWith('stpp') || c.startsWith('wvtt') || c.startsWith('tx3g')) return 'subtitle';
  if (c.startsWith('avc') ||
      c.startsWith('hvc') ||
      c.startsWith('hev') ||
      c.startsWith('vp0') ||
      c.startsWith('vp9') ||
      c.startsWith('av01') ||
      c.startsWith('dvh')) {
    return 'video';
  }
  if (c.startsWith('mp4a') ||
      c.startsWith('opus') ||
      c.startsWith('ac-3') ||
      c.startsWith('ec-3') ||
      c.startsWith('flac') ||
      c.startsWith('vorbis')) {
    return 'audio';
  }
  return 'other';
}

String _adaptationKind(Map<String, String> attrs, String inner) {
  final mime = (attrs['mimeType'] ?? '').toLowerCase();
  final type = (attrs['contentType'] ?? '').toLowerCase();
  if (mime.contains('video') || type == 'video') return 'video';
  if (mime.contains('audio') || type == 'audio') return 'audio';
  if (mime.contains('text') ||
      type == 'text' ||
      mime.contains('vtt') ||
      mime.contains('ttml') ||
      mime.contains('stpp') ||
      mime.contains('wvtt') ||
      mime.contains('subtitle')) {
    return 'subtitle';
  }
  if (mime.contains('image')) return 'other';
  final codecs = (attrs['codecs'] ?? '').toLowerCase();
  if (codecs.isNotEmpty) {
    final k = _kindFromCodecs(codecs);
    if (k != 'other') return k;
  }
  // Look at the first Representation inside.
  final repOpen = RegExp(r'<Representation\b([^>]*)>', caseSensitive: false).firstMatch(inner);
  if (repOpen != null) {
    final repAttrs = _parseAttrs(repOpen.group(1)!);
    final repMime = (repAttrs['mimeType'] ?? '').toLowerCase();
    final repCodecs = (repAttrs['codecs'] ?? '').toLowerCase();
    if (repMime.contains('video')) return 'video';
    if (repMime.contains('audio')) return 'audio';
    if (repMime.contains('text') ||
        repMime.contains('vtt') ||
        repMime.contains('ttml') ||
        repMime.contains('stpp') ||
        repMime.contains('wvtt')) {
      return 'subtitle';
    }
    final k = _kindFromCodecs(repCodecs);
    if (k != 'other') return k;
  }
  return 'other';
}

({String? initRange, String? indexRange}) _parseSegmentBase(String scope) {
  final m = RegExp(
    r'<(?:[A-Za-z0-9_]+:)?SegmentBase\b([^>]*?)(?:/>|>([\s\S]*?)</(?:[A-Za-z0-9_]+:)?SegmentBase>)',
    caseSensitive: false,
  ).firstMatch(scope);
  if (m == null) return (initRange: null, indexRange: null);
  final attrs = _parseAttrs(m.group(1)!);
  final inner = m.group(2) ?? '';
  String? initRange;
  final init = RegExp(r'<(?:[A-Za-z0-9_]+:)?Initialization\b([^>]*?)/?>', caseSensitive: false)
      .firstMatch(inner);
  if (init != null) initRange = _parseAttrs(init.group(1)!)['range'];
  return (initRange: initRange, indexRange: attrs['indexRange']);
}

List<Map<String, String>> _segmentTimelineEntries(String xml) {
  final block = RegExp(
    r'<(?:[A-Za-z0-9_]+:)?SegmentTimeline\b[^>]*>([\s\S]*?)</(?:[A-Za-z0-9_]+:)?SegmentTimeline>',
    caseSensitive: false,
  ).firstMatch(xml)?.group(1);
  if (block == null) return const [];
  final entries = <Map<String, String>>[];
  final re = RegExp(r'<(?:[A-Za-z0-9_]+:)?S\b([^>]*?)/?>', caseSensitive: false);
  for (final m in re.allMatches(block)) {
    entries.add(_parseAttrs(m.group(1)!));
  }
  return entries;
}

bool _hasSegmentList(String xml) =>
    RegExp(r'<(?:[A-Za-z0-9_]+:)?SegmentList\b', caseSensitive: false).hasMatch(xml);

({String? initUrl, String? initRange, List<Map<String, String>> urls}) _parseSegmentList(String scope) {
  if (!_hasSegmentList(scope)) {
    return (initUrl: null, initRange: null, urls: const []);
  }
  final initMatch = RegExp(r'<(?:[A-Za-z0-9_]+:)?Initialization\b([^>]*?)/?>', caseSensitive: false)
      .firstMatch(scope);
  String? initUrl;
  String? initRange;
  if (initMatch != null) {
    final at = _parseAttrs(initMatch.group(1)!);
    initUrl = at['sourceURL'];
    initRange = at['range'];
  }
  final block = RegExp(
    r'<(?:[A-Za-z0-9_]+:)?SegmentList\b[^>]*>([\s\S]*?)</(?:[A-Za-z0-9_]+:)?SegmentList>',
    caseSensitive: false,
  ).firstMatch(scope)?.group(1) ??
      '';
  final urls = <Map<String, String>>[];
  final re = RegExp(r'<(?:[A-Za-z0-9_]+:)?SegmentURL\b([^>]*?)/?>', caseSensitive: false);
  for (final m in re.allMatches(block)) {
    urls.add(_parseAttrs(m.group(1)!));
  }
  return (initUrl: initUrl, initRange: initRange, urls: urls);
}

List<_Representation> _representationsIn(
    String periodXml, String mpd, int periodIndex, double? periodDuration) {
  final reps = <_Representation>[];
  final adaptationBlocks = _blocksByTag(periodXml, 'AdaptationSet');
  final mpdBase = _tagText(mpd, 'BaseURL');
  final periodPssh = extractPsshFromMpd(periodXml) ?? extractPsshFromMpd(mpd);
  final periodKids = extractDefaultKidsFromMpd(periodXml).isNotEmpty
      ? extractDefaultKidsFromMpd(periodXml)
      : extractDefaultKidsFromMpd(mpd);
  final periodKid = periodKids.isNotEmpty ? periodKids.first : null;
  for (final adaptation in adaptationBlocks) {
    final aAttrs = _parseAttrs(_openAttrs(adaptation));
    final aInner = adaptation.contains('>')
        ? adaptation.substring(adaptation.indexOf('>') + 1)
        : '';
    final kind = _adaptationKind(aAttrs, adaptation);
    if (kind == 'other') continue;
    final aBase = _tagText(aInner, 'BaseURL') ?? mpdBase;
    final aTemplate = _segmentTemplate(aInner);
    final aTimeline = _segmentTimelineEntries(aInner);
    final aSegmentList = _parseSegmentList(aInner);
    final aSegmentBase = _parseSegmentBase(aInner);
    final repBlocks = _blocksByTag(adaptation, 'Representation');
    for (final rep in repBlocks) {
      final rAttrs = _parseAttrs(_openAttrs(rep));
      final rInner = rep.contains('>') ? rep.substring(rep.indexOf('>') + 1) : '';
      final repBase = _tagText(rInner, 'BaseURL') ?? aBase;
      final template = <String, String>{...aTemplate, ..._segmentTemplate(rInner)};
      final rTimeline = _segmentTimelineEntries(rInner);
      final rSegmentList = _parseSegmentList(rInner);
      final list = (rSegmentList.initUrl != null || rSegmentList.urls.isNotEmpty)
          ? rSegmentList
          : aSegmentList;
      final rSegmentBase = _parseSegmentBase(rInner);
      final segmentBase = (rSegmentBase.indexRange != null || rSegmentBase.initRange != null)
          ? rSegmentBase
          : aSegmentBase;
      reps.add(_Representation(
        id: rAttrs['id'] ?? '',
        bandwidth: int.tryParse(rAttrs['bandwidth'] ?? '') ?? 0,
        codecs: rAttrs['codecs'] ?? aAttrs['codecs'] ?? '',
        mimeType: rAttrs['mimeType'] ?? aAttrs['mimeType'] ?? '',
        baseUrl: repBase ?? '',
        template: template,
        isVideo: kind == 'video',
        timeline: rTimeline.isNotEmpty ? rTimeline : aTimeline,
        periodIndex: periodIndex,
        periodDuration: periodDuration,
        segmentListInitUrl: list.initUrl,
        segmentListInitRange: list.initRange,
        segmentUrls: list.urls,
        isSubtitle: kind == 'subtitle',
        segmentBaseInitRange: segmentBase.initRange,
        segmentBaseIndexRange: segmentBase.indexRange,
        psshB64: periodPssh,
        defaultKid: periodKid,
      ));
    }
  }
  reps.sort((a, b) => b.bandwidth.compareTo(a.bandwidth));
  return reps;
}

Map<String, String> _segmentTemplate(String xml) {
  final re = RegExp(r'<SegmentTemplate\b([^>]*?)/?>', caseSensitive: false);
  final m = re.firstMatch(xml);
  if (m == null) return const {};
  return _parseAttrs(m.group(1)!);
}

List<_Representation> _allRepresentations(String mpd) {
  final periods = _blocksByTag(mpd, 'Period');
  final mpdDuration = parseIso8601Duration(_tagAttrText(mpd, 'MPD', 'mediaPresentationDuration'));
  final out = <_Representation>[];
  if (periods.isEmpty) {
    out.addAll(_representationsIn(mpd, mpd, 0, mpdDuration));
    return out;
  }
  for (var i = 0; i < periods.length; i++) {
    final period = periods[i];
    var pd = parseIso8601Duration(_tagAttrText(period, 'Period', 'duration'));
    if (pd == null && periods.length == 1) pd = mpdDuration;
    out.addAll(_representationsIn(period, mpd, i, pd));
  }
  return out;
}

_Representation? _bestFor(List<_Representation> reps, bool video) {
  final filtered = reps
      .where((r) => video ? r.isVideo : (!r.isVideo && !r.isSubtitle))
      .toList();
  if (filtered.isEmpty) return null;
  // Prefer reps that actually have a usable download plan.
  for (final rep in filtered) {
    if (rep.template['media'] != null && rep.template['media']!.isNotEmpty) return rep;
    if (rep.segmentUrls.isNotEmpty || rep.segmentListInitUrl != null) return rep;
    if (rep.segmentBaseIndexRange != null) return rep;
    if (rep.baseUrl.isNotEmpty) return rep;
  }
  return filtered.first;
}

_Representation? selectBestVideoRepresentation(String mpd) =>
    _bestFor(_allRepresentations(mpd), true);

_Representation? selectBestAudioRepresentation(String mpd) =>
    _bestFor(_allRepresentations(mpd), false);

double? parseIso8601Duration(String? text) {
  if (text == null || text.isEmpty) return null;
  final re = RegExp(
    r'^P(?:(\d+(?:\.\d+)?)Y)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)D)?'
    r'(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$',
    caseSensitive: false,
  );
  final m = re.firstMatch(text.trim());
  if (m == null) return null;
  double v(int i) => double.tryParse(m.group(i) ?? '') ?? 0.0;
  return v(1) * 365 * 86400 + v(2) * 30 * 86400 + v(3) * 86400 +
      v(4) * 3600 + v(5) * 60 + v(6);
}

String _fillTemplate(
  String template, {
  required String repId,
  required String bandwidth,
  required int number,
  required double time,
}) {
  var out = template
      .replaceAll(r'$RepresentationID$', repId)
      .replaceAll(r'$Bandwidth$', bandwidth);
  // $Number%05d$ or $Number$
  out = out.replaceAllMapped(RegExp(r'\$Number(?:%0(\d+)d)?\$'), (m) {
    final width = int.tryParse(m.group(1) ?? '');
    if (width != null) {
      return number.toString().padLeft(width, '0');
    }
    return number.toString();
  });
  out = out.replaceAllMapped(RegExp(r'\$Time(?:%0(\d+)d)?\$'), (m) {
    final value = time.round().toString();
    final width = int.tryParse(m.group(1) ?? '');
    return width != null ? value.padLeft(width, '0') : value;
  });
  out = out.replaceAll(r'$$', r'$');
  return out;
}

DownloadSegment _tagSegment(DownloadSegment s, _Representation rep) =>
    s.withRepresentation(
      periodIndex: rep.periodIndex,
      psshB64: rep.psshB64,
      defaultKid: rep.defaultKid,
    );

List<DownloadSegment> _tagPlan(List<DownloadSegment> plan, _Representation rep) =>
    plan.map((s) => _tagSegment(s, rep)).toList();

List<DownloadSegment> buildSegmentPlan(String mpd, Uri manifestUri, _Representation rep) {
  final media = rep.template['media'];
  final initialization = rep.template['initialization'];
  final baseText = rep.baseUrl;
  final baseUri = baseText.isNotEmpty ? manifestUri.resolve(baseText) : manifestUri;
  final periodDuration = rep.periodDuration ??
      parseIso8601Duration(_tagAttrText(mpd, 'Period', 'duration')) ??
      parseIso8601Duration(_tagAttrText(mpd, 'MPD', 'mediaPresentationDuration'));

  // DASH SegmentList: Initialization + explicit SegmentURL entries (+ byte ranges).
  if (rep.segmentUrls.isNotEmpty || rep.segmentListInitUrl != null) {
    final segments = <DownloadSegment>[];
    if (rep.segmentListInitUrl != null && rep.segmentListInitUrl!.isNotEmpty) {
      segments.add(DownloadSegment(
        baseUri.resolve(rep.segmentListInitUrl!),
        range: rep.segmentListInitRange,
      ));
    }
    for (final entry in rep.segmentUrls) {
      final mediaUrl = entry['media'];
      final uri = (mediaUrl != null && mediaUrl.isNotEmpty) ? baseUri.resolve(mediaUrl) : baseUri;
      segments.add(DownloadSegment(uri, range: entry['mediaRange']));
    }
    return _tagPlan(segments, rep);
  }

  if (media != null && media.isNotEmpty) {
    final segments = <DownloadSegment>[];
    final init = initialization == null
        ? null
        : _fillTemplate(initialization,
            repId: rep.id, bandwidth: '${rep.bandwidth}', number: 0, time: 0);
    if (init != null && init.isNotEmpty) {
      segments.add(DownloadSegment(baseUri.resolve(init)));
    }
    final timescale = int.tryParse(rep.template['timescale'] ?? '') ?? 1;
    final startNumber = int.tryParse(rep.template['startNumber'] ?? '') ?? 1;
    final hasTimeTemplate = media.contains(r'$Time$') ||
        RegExp(r'\$Time%0\d+d\$').hasMatch(media);

    // DASH SegmentTimeline: explicit <S t d r/> entries, $Time$/$Number$.
    if (rep.timeline.isNotEmpty) {
      var currentTime = 0;
      var number = startNumber;
      var emitted = 0;
      for (var i = 0; i < rep.timeline.length; i++) {
        final s = rep.timeline[i];
        final tAttr = int.tryParse((s['t'] ?? '').trim());
        if (tAttr != null) currentTime = tAttr;
        final d = int.tryParse((s['d'] ?? '').trim());
        if (d == null || d <= 0) {
          throw StateError('SegmentTimeline <S> is missing a valid @d');
        }
        final r = int.tryParse((s['r'] ?? '').trim()) ?? 0;
        int count;
        if (r < 0) {
          final nextT = i + 1 < rep.timeline.length
              ? int.tryParse((rep.timeline[i + 1]['t'] ?? '').trim())
              : null;
          if (nextT != null) {
            count = ((nextT - currentTime + d - 1) ~/ d).clamp(0, 100000);
          } else if (periodDuration != null && periodDuration > 0) {
            final end = (periodDuration * timescale).round();
            count = ((end - currentTime + d - 1) ~/ d).clamp(0, 100000);
          } else {
            throw StateError('SegmentTimeline @r="-1" needs the next @t or a period duration');
          }
        } else {
          count = r + 1;
        }
        for (var k = 0; k < count; k++) {
          final path = _fillTemplate(
            media,
            repId: rep.id,
            bandwidth: '${rep.bandwidth}',
            number: number,
            time: currentTime.toDouble(),
          );
          segments.add(DownloadSegment(baseUri.resolve(path)));
          number++;
          currentTime += d;
          emitted++;
          if (emitted > 20000) {
            throw StateError('Too many segments in SegmentTimeline (sanity limit)');
          }
        }
      }
      return _tagPlan(segments, rep);
    }
    if (hasTimeTemplate) {
      throw StateError('SegmentTemplate uses \$Time\$ but no SegmentTimeline is present');
    }

    // Duration-based SegmentTemplate ($Number$): count = period / segment.
    final segDuration = int.tryParse(rep.template['duration'] ?? '');
    int count;
    if (segDuration != null && segDuration > 0 && periodDuration != null && periodDuration > 0) {
      count = (periodDuration * timescale / segDuration).ceil();
    } else {
      throw StateError(
          'SegmentTemplate needs @duration/@timescale and a Period/MPD duration to compute segment count');
    }
    if (count > 20000) {
      throw StateError('Refusing $count segments (sanity limit)');
    }
    for (var i = 0; i < count; i++) {
      final num = startNumber + i;
      final path = _fillTemplate(
        media,
        repId: rep.id,
        bandwidth: '${rep.bandwidth}',
        number: num,
        time: (num - startNumber) * segDuration.toDouble(),
      );
      segments.add(DownloadSegment(baseUri.resolve(path)));
    }
    return _tagPlan(segments, rep);
  }

  if (baseUri.toString().isNotEmpty && baseUri.scheme.startsWith('http')) {
    return <DownloadSegment>[DownloadSegment(baseUri)];
  }
  return const <DownloadSegment>[];
}

Uri? _initUriFor(Uri manifestUri, _Representation rep) {
  final baseUri = rep.baseUrl.isNotEmpty ? manifestUri.resolve(rep.baseUrl) : manifestUri;
  if (_segmentBaseRange(rep) != null) {
    return rep.segmentBaseInitRange != null ? baseUri : null;
  }
  if (rep.segmentUrls.isNotEmpty || rep.segmentListInitUrl != null) {
    final u = rep.segmentListInitUrl;
    return (u != null && u.isNotEmpty) ? baseUri.resolve(u) : null;
  }
  final initialization = rep.template['initialization'];
  if (initialization != null && initialization.isNotEmpty) {
    final init = _fillTemplate(initialization,
        repId: rep.id, bandwidth: '${rep.bandwidth}', number: 0, time: 0);
    if (init.isNotEmpty) return baseUri.resolve(init);
  }
  return null;
}

/// Build one download plan across all DASH Periods for the chosen quality.
/// The first Period's best representation (by bandwidth) is the reference; in
/// later Periods we match by Representation id, else closest bandwidth.
/// Duplicate init segments are skipped when a Period repeats the same init.
List<DownloadSegment> buildMediaPlanFromMpd(String mpd, Uri manifestUri, {required bool video}) {
  final all = _allRepresentations(mpd);
  if (all.isEmpty) return const <DownloadSegment>[];
  final periodIndices = all.map((r) => r.periodIndex).toSet().toList()..sort();
  final firstPeriod = all.where((r) => r.periodIndex == periodIndices.first).toList();
  final reference = _bestFor(firstPeriod, video) ?? _bestFor(all, video);
  if (reference == null) return const <DownloadSegment>[];
  final out = <DownloadSegment>[];
  Uri? lastInit;
  for (final pi in periodIndices) {
    final periodReps = all.where((r) => r.periodIndex == pi && r.isVideo == video).toList();
    if (periodReps.isEmpty) continue;
    _Representation? chosen;
    for (final r in periodReps) {
      if (r.id == reference.id) {
        chosen = r;
        break;
      }
    }
    chosen ??= periodReps.reduce((a, b) =>
        (a.bandwidth - reference.bandwidth).abs() <= (b.bandwidth - reference.bandwidth).abs()
            ? a
            : b);
    var plan = buildSegmentPlan(mpd, manifestUri, chosen);
    if (plan.isEmpty) continue;
    plan = _tagPlan(plan, chosen);
    final initUri = _initUriFor(manifestUri, chosen);
    if (out.isNotEmpty &&
        initUri != null &&
        initUri == lastInit &&
        plan.first.uri == initUri &&
        plan.first.range == null) {
      plan = plan.sublist(1);
    }
    out.addAll(plan);
    if (initUri != null) lastInit = initUri;
  }
  return out;
}

/// Public helpers for tests/tools: best video/audio download plans from an MPD.
List<DownloadSegment> buildVideoPlanFromMpd(String mpd, Uri manifestUri) =>
    buildMediaPlanFromMpd(mpd, manifestUri, video: true);

List<DownloadSegment> buildAudioPlanFromMpd(String mpd, Uri manifestUri) =>
    buildMediaPlanFromMpd(mpd, manifestUri, video: false);

// ---------------------------------------------------------------------------
// DASH dynamic (live) manifests: snapshot of the currently available window
// ---------------------------------------------------------------------------

bool _isDynamicMpd(String mpd) {
  final m = RegExp(r'<(?:[A-Za-z0-9_]+:)?MPD\b([^>]*)>', caseSensitive: false).firstMatch(mpd);
  if (m == null) return false;
  return (_parseAttrs(m.group(1)!)['type'] ?? '').toLowerCase() == 'dynamic';
}

/// Build a snapshot plan for a dynamic MPD representation at time [now]:
/// - duration-based `$Number$`: segment numbers covering
///   [liveEdge - timeShiftBufferDepth, liveEdge], liveEdge = now - availabilityStartTime - suggestedPresentationDelay
/// - `SegmentTimeline`: expands entries up to the live edge and keeps only the
///   time-shift window (an `r="-1"` tail is bounded by the live edge).
List<DownloadSegment>? _buildDynamicPlan(
    String mpd, Uri manifestUri, _Representation rep, DateTime now) {
  if (!_isDynamicMpd(mpd)) return null;
  final media = rep.template['media'];
  if (media == null || media.isEmpty) return null;
  final mpdOpen = RegExp(r'<(?:[A-Za-z0-9_]+:)?MPD\b[^>]*>', caseSensitive: false).firstMatch(mpd)?.group(0) ?? '';
  final mpdAttrs = _parseAttrs(mpdOpen);
  final availability = mpdAttrs['availabilityStartTime'];
  final avail = availability == null ? null : DateTime.tryParse(availability)?.toUtc();
  if (avail == null) return null;
  var elapsedSec = now.toUtc().difference(avail).inMilliseconds / 1000.0;
  if (elapsedSec < 0) elapsedSec = 0;
  final delaySec = parseIso8601Duration(mpdAttrs['suggestedPresentationDelay']) ?? 0.0;
  final bufferSec = parseIso8601Duration(mpdAttrs['timeShiftBufferDepth']);
  final liveEdgeSec = (elapsedSec - delaySec).clamp(0.0, double.infinity);

  final initialization = rep.template['initialization'];
  final baseUri = rep.baseUrl.isNotEmpty ? manifestUri.resolve(rep.baseUrl) : manifestUri;
  final timescale = int.tryParse(rep.template['timescale'] ?? '') ?? 1;
  final startNumber = int.tryParse(rep.template['startNumber'] ?? '') ?? 1;
  final segments = <DownloadSegment>[];
  final init = initialization == null
      ? null
      : _fillTemplate(initialization,
          repId: rep.id, bandwidth: '${rep.bandwidth}', number: 0, time: 0);
  if (init != null && init.isNotEmpty) {
    segments.add(DownloadSegment(baseUri.resolve(init)));
  }

  if (rep.timeline.isNotEmpty) {
    final liveEdgeUnits = (liveEdgeSec * timescale).round();
    final windowStart = bufferSec == null ? null : liveEdgeUnits - (bufferSec * timescale).round();
    var currentTime = 0;
    var number = startNumber;
    var emitted = 0;
    for (var i = 0; i < rep.timeline.length; i++) {
      final s = rep.timeline[i];
      final tAttr = int.tryParse((s['t'] ?? '').trim());
      if (tAttr != null) currentTime = tAttr;
      final d = int.tryParse((s['d'] ?? '').trim());
      if (d == null || d <= 0) throw StateError('SegmentTimeline <S> missing valid @d');
      final r = int.tryParse((s['r'] ?? '').trim()) ?? 0;
      int count;
      if (r < 0) {
        final nextT = i + 1 < rep.timeline.length
            ? int.tryParse((rep.timeline[i + 1]['t'] ?? '').trim())
            : null;
        final bound = nextT ?? (liveEdgeUnits + d);
        count = ((bound - currentTime) / d).ceil().clamp(1, 100000);
      } else {
        count = r + 1;
      }
      for (var k = 0; k < count; k++) {
        final keep = tAttr == null && r < 0
            ? currentTime <= liveEdgeUnits
            : currentTime <= liveEdgeUnits;
        if (keep && (windowStart == null || currentTime >= windowStart - d)) {
          final path = _fillTemplate(media,
              repId: rep.id, bandwidth: '${rep.bandwidth}', number: number, time: currentTime.toDouble());
          segments.add(DownloadSegment(baseUri.resolve(path)));
          emitted++;
          if (emitted > 20000) throw StateError('Too many live segments (sanity limit)');
        }
        number++;
        currentTime += d;
        if (r < 0 && currentTime > liveEdgeUnits) break;
      }
    }
    if (segments.length <= (init != null && init.isNotEmpty ? 1 : 0)) return null;
    return _tagPlan(segments, rep);
  }

  final hasTimeTemplate = media.contains(r'$Time$') || RegExp(r'\$Time%0\d+d\$').hasMatch(media);
  if (hasTimeTemplate) return null;
  final segDuration = int.tryParse(rep.template['duration'] ?? '');
  if (segDuration == null || segDuration <= 0) return null;
  final segDurationSec = segDuration / timescale;
  final earliestSec = bufferSec == null ? 0.0 : (liveEdgeSec - bufferSec).clamp(0.0, double.infinity);
  final lastIdx = (liveEdgeSec / segDurationSec).floor();
  final firstIdx = (earliestSec / segDurationSec).ceil().clamp(0, lastIdx);
  final count = lastIdx - firstIdx + 1;
  if (count <= 0) return null;
  if (count > 5000) throw StateError('Refusing $count live segments (sanity limit)');
  for (var idx = firstIdx; idx <= lastIdx; idx++) {
    final number = startNumber + idx;
    final path = _fillTemplate(media,
        repId: rep.id, bandwidth: '${rep.bandwidth}', number: number, time: idx * segDuration.toDouble());
    segments.add(DownloadSegment(baseUri.resolve(path)));
  }
  return _tagPlan(segments, rep);
}

/// Public helper: snapshot live plan from a dynamic MPD at a given time.
List<DownloadSegment> buildLivePlanFromMpd(String mpd, Uri manifestUri,
    {required bool video, required DateTime now}) {
  final rep = _bestFor(_allRepresentations(mpd), video);
  if (rep == null) return const <DownloadSegment>[];
  return _buildDynamicPlan(mpd, manifestUri, rep, now) ?? const <DownloadSegment>[];
}

// ---------------------------------------------------------------------------
// DASH SegmentBase (sidx byte-range index)
// ---------------------------------------------------------------------------

String? _segmentBaseRange(_Representation rep) {
  if (rep.segmentBaseIndexRange == null || rep.segmentBaseIndexRange!.isEmpty) return null;
  if (rep.template['media'] != null && rep.template['media']!.isNotEmpty) return null;
  if (rep.segmentUrls.isNotEmpty || rep.segmentListInitUrl != null || rep.timeline.isNotEmpty) {
    return null;
  }
  return rep.segmentBaseIndexRange;
}

String? _initRangeFor(_Representation rep) {
  if (_segmentBaseRange(rep) != null && rep.segmentBaseInitRange != null) {
    return 'bytes=${rep.segmentBaseInitRange!.trim()}';
  }
  return null;
}

class SidxInfo {
  final int boxSize;
  final int timescale;
  final int earliestPresentationTime;
  final int firstOffset;
  final List<int> referenceSizes;

  const SidxInfo({
    required this.boxSize,
    required this.timescale,
    required this.earliestPresentationTime,
    required this.firstOffset,
    required this.referenceSizes,
  });
}

/// Parse a `sidx` (Segment Index) box from [data] (starting at the box header).
SidxInfo parseSidxBox(Uint8List data) {
  if (data.length < 32) throw StateError('sidx box too small (${data.length} bytes)');
  final bd = ByteData.sublistView(data);
  var size = bd.getUint32(0);
  final type = String.fromCharCodes(data.sublist(4, 8));
  if (type != 'sidx') throw StateError('expected sidx box, got "$type"');
  if (size == 0) size = data.length;
  if (size > data.length) throw StateError('truncated sidx box (size $size > ${data.length})');
  final version = data[8];
  var off = 12;
  off += 4; // reference_ID
  final timescale = bd.getUint32(off);
  off += 4;
  int earliest;
  int firstOffset;
  if (version == 0) {
    earliest = bd.getUint32(off);
    off += 4;
    firstOffset = bd.getUint32(off);
    off += 4;
  } else {
    earliest = bd.getUint64(off);
    off += 8;
    firstOffset = bd.getUint64(off);
    off += 8;
  }
  off += 2; // reserved
  final refCount = bd.getUint16(off);
  off += 2;
  final refs = <int>[];
  for (var i = 0; i < refCount; i++) {
    if (off + 12 > data.length) throw StateError('truncated sidx reference table');
    final refWord = bd.getUint32(off);
    final refType = (refWord >> 31) & 1;
    final refSize = refWord & 0x7fffffff;
    if (refType != 0) throw StateError('hierarchical sidx references are not supported');
    refs.add(refSize);
    off += 12;
  }
  return SidxInfo(
    boxSize: size,
    timescale: timescale,
    earliestPresentationTime: earliest,
    firstOffset: firstOffset,
    referenceSizes: refs,
  );
}

/// Turn an `SegmentBase@indexRange` payload (one or more sidx boxes) into
/// init + media byte-range requests. Media ranges start after each sidx box
/// plus its `first_offset`; each reference adds `referenced_size` bytes.
List<DownloadSegment> segmentBasePlanFromIndex({
  required Uri baseUri,
  String? initRange,
  required String indexRange,
  required Uint8List indexBytes,
}) {
  final out = <DownloadSegment>[];
  if (initRange != null && initRange.trim().isNotEmpty) {
    out.add(DownloadSegment(baseUri, range: 'bytes=${initRange.trim()}'));
  }
  final indexStart = int.tryParse(indexRange.split('-').first.trim());
  if (indexStart == null) throw StateError('invalid SegmentBase indexRange "$indexRange"');
  var rel = 0;
  var foundSidx = false;
  while (rel + 8 <= indexBytes.length &&
      String.fromCharCodes(indexBytes.sublist(rel + 4, rel + 8)) == 'sidx') {
    foundSidx = true;
    final info = parseSidxBox(Uint8List.sublistView(indexBytes, rel));
    var pos = indexStart + rel + info.boxSize + info.firstOffset;
    for (final size in info.referenceSizes) {
      if (size <= 0) continue;
      out.add(DownloadSegment(baseUri, range: 'bytes=$pos-${pos + size - 1}'));
      pos += size;
    }
    if (info.boxSize <= 0) break;
    rel += info.boxSize;
  }
  if (!foundSidx || out.length <= (initRange != null && initRange.trim().isNotEmpty ? 1 : 0)) {
    throw StateError('no sidx references found in SegmentBase indexRange');
  }
  return out;
}

Future<List<DownloadSegment>> _resolveSegmentBasePlan(
  HttpClient client,
  Map<String, String> headers,
  Uri manifestUri,
  _Representation rep,
) async {
  final baseUri = rep.baseUrl.isNotEmpty ? manifestUri.resolve(rep.baseUrl) : manifestUri;
  final indexRange = rep.segmentBaseIndexRange!;
  var indexBytes = await _httpGet(client, baseUri, headers, range: 'bytes=$indexRange');
  // Tolerate servers that ignore Range and return the whole file.
  final parts = indexRange.split('-');
  final start = int.tryParse(parts.first.trim());
  final end = parts.length > 1 ? int.tryParse(parts[1].trim()) : null;
  if (start != null && end != null && indexBytes.length > end - start + 1 && indexBytes.length > end) {
    indexBytes = Uint8List.sublistView(indexBytes, start, end + 1);
  }
  return segmentBasePlanFromIndex(
    baseUri: baseUri,
    initRange: rep.segmentBaseInitRange,
    indexRange: indexRange,
    indexBytes: indexBytes,
  );
}

/// Async media plan resolver: handles SegmentBase reps over HTTP (sidx) while
/// reusing the synchronous plan for SegmentTemplate/SegmentList/BaseURL.
Future<List<DownloadSegment>> _resolveMediaPlanForDownload(
  HttpClient client,
  Map<String, String> headers,
  String mpd,
  Uri manifestUri, {
  required bool video,
}) async {
  final all = _allRepresentations(mpd);
  if (all.isEmpty) return const <DownloadSegment>[];
  final periodIndices = all.map((r) => r.periodIndex).toSet().toList()..sort();
  final firstPeriod = all.where((r) => r.periodIndex == periodIndices.first).toList();
  final reference = _bestFor(firstPeriod, video) ?? _bestFor(all, video);
  if (reference == null) return const <DownloadSegment>[];
  final out = <DownloadSegment>[];
  Uri? lastInitUri;
  String? lastInitRange;
  for (final pi in periodIndices) {
    final periodReps = all
        .where((r) =>
            r.periodIndex == pi && (video ? r.isVideo : (!r.isVideo && !r.isSubtitle)))
        .toList();
    if (periodReps.isEmpty) continue;
    _Representation? chosen;
    for (final r in periodReps) {
      if (r.id == reference.id) {
        chosen = r;
        break;
      }
    }
    chosen ??= periodReps.reduce((a, b) =>
        (a.bandwidth - reference.bandwidth).abs() <= (b.bandwidth - reference.bandwidth).abs()
            ? a
            : b);
    List<DownloadSegment> plan;
    final dynamicPlan = _isDynamicMpd(mpd)
        ? _buildDynamicPlan(mpd, manifestUri, chosen, DateTime.now().toUtc())
        : null;
    if (dynamicPlan != null) {
      plan = dynamicPlan;
    } else if (_segmentBaseRange(chosen) != null) {
      plan = await _resolveSegmentBasePlan(client, headers, manifestUri, chosen);
    } else {
      plan = buildSegmentPlan(mpd, manifestUri, chosen);
    }
    if (plan.isEmpty) continue;
    plan = _tagPlan(plan, chosen);
    final initUri = _initUriFor(manifestUri, chosen);
    final initRange = _initRangeFor(chosen);
    if (out.isNotEmpty &&
        initUri != null &&
        initUri == lastInitUri &&
        initRange == lastInitRange &&
        plan.first.uri == initUri &&
        plan.first.range == initRange) {
      plan = plan.sublist(1);
    }
    out.addAll(plan);
    if (initUri != null) {
      lastInitUri = initUri;
      lastInitRange = initRange;
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// Subtitle tracks (DASH text AdaptationSet)
// ---------------------------------------------------------------------------

_Representation? _selectSubtitle(List<_Representation> reps) {
  final subs = reps.where((r) => r.isSubtitle).toList();
  if (subs.isEmpty) return null;
  // Prefer plain text/WebVTT/TTML reps over MP4-wrapped (stpp/wvtt) subtitles.
  for (final r in subs) {
    final mime = r.mimeType.toLowerCase();
    final codecs = r.codecs.toLowerCase();
    if (codecs.startsWith('stpp') || codecs.startsWith('wvtt')) continue;
    if (mime.contains('vtt') || mime.contains('ttml') || mime.contains('text') || mime.isEmpty) {
      return r;
    }
  }
  return subs.first;
}

Future<String?> _downloadDashSubtitle(
  HttpClient client,
  Map<String, String> headers,
  String mpd,
  Uri manifestUri,
  String outPath,
  void Function(String) onLog, {
  List<DrmKey> Function()? keysProvider,
}) async {
  final rep = _selectSubtitle(_allRepresentations(mpd));
  if (rep == null) return null;
  onLog('Subtitle track: id=${rep.id} mime=${rep.mimeType.isEmpty ? "?" : rep.mimeType} '
      'codecs=${rep.codecs.isEmpty ? "?" : rep.codecs}');
  final List<DownloadSegment> plan;
  if (_segmentBaseRange(rep) != null) {
    plan = _tagPlan(await _resolveSegmentBasePlan(client, headers, manifestUri, rep), rep);
  } else {
    plan = buildSegmentPlan(mpd, manifestUri, rep);
  }
  if (plan.isEmpty) {
    onLog('Subtitle download plan is empty; skipped');
    return null;
  }
  final builder = BytesBuilder(copy: false);
  for (final seg in plan) {
    builder.add(await _httpGet(client, seg.uri, headers, range: seg.range));
  }
  final raw = builder.takeBytes();
  var text = utf8.decode(raw, allowMalformed: true);
  if (!_looksLikeSubtitleText(text)) {
    final keys = keysProvider?.call() ?? const <DrmKey>[];
    final extracted = extractTextSubtitleFromFmp4(raw, contentKeys: keys);
    if (extracted != null) {
      text = extracted;
      onLog('Extracted MP4-wrapped (wvtt/stpp) subtitle track'
          '${keys.isNotEmpty ? " (CENC decrypted)" : ""}');
    }
  }
  if (!_looksLikeSubtitleText(text)) {
    onLog('Subtitle track is not VTT/TTML text or wvtt/stpp MP4; skipped');
    return null;
  }
  if (!text.trimLeft().startsWith('WEBVTT')) {
    if (text.contains('<tt') || text.contains('<?xml') || text.contains('<p ')) {
      text = ttmlToVtt(text);
      onLog('Converted TTML subtitle to WebVTT');
    } else {
      text = 'WEBVTT\n\n${text.trim()}\n';
    }
  }
  final subPath = '$outPath.vtt';
  File(subPath).writeAsStringSync(text);
  onLog('Subtitle saved: $subPath (${text.length} chars)');
  return subPath;
}

bool _looksLikeSubtitleText(String text) {
  return text.contains('WEBVTT') ||
      text.contains('-->') ||
      text.contains('<tt') ||
      text.contains('<?xml') ||
      text.contains('<p ');
}

// ---------------------------------------------------------------------------
// MP4-wrapped subtitles (fMP4 wvtt / stpp): sample extraction -> WebVTT
// ---------------------------------------------------------------------------

class _Mp4Box {
  final String type;
  final int start;
  final int bodyStart;
  final int end;

  const _Mp4Box(this.type, this.start, this.bodyStart, this.end);
}

List<_Mp4Box> _mp4Boxes(Uint8List data, int start, int end) {
  final out = <_Mp4Box>[];
  final bd = ByteData.sublistView(data);
  var off = start;
  while (off + 8 <= end) {
    var size = bd.getUint32(off);
    final type = String.fromCharCodes(data.sublist(off + 4, off + 8));
    var header = 8;
    if (size == 1) {
      if (off + 16 > end) break;
      size = bd.getUint64(off + 8);
      header = 16;
    } else if (size == 0) {
      size = end - off;
    }
    if (size < header || off + size > end) break;
    out.add(_Mp4Box(type, off, off + header, off + size));
    off += size;
  }
  return out;
}

/// Extract cues from an fMP4 (init + moof/mdat) `wvtt` or `stpp` subtitle track
/// and return a WebVTT document, or null if no such track is found.
///
/// When the track is CENC-protected (`tenc`/`sinf` + `senc`/`saiz`/`saio`),
/// pass the license/manual content keys in [contentKeys] to decrypt each
/// sample before cue extraction.
String? extractTextSubtitleFromFmp4(
  Uint8List data, {
  List<DrmKey> contentKeys = const [],
}) {
  final parsed = parseSubtitleFmp4Samples(data, contentKeys: contentKeys);
  if (parsed == null) return null;
  final kind = parsed.kind;
  final samples = parsed.samples;

  final cues = <String>[];
  if (kind == 'wvtt') {
    for (final s in samples) {
      final cueBoxes = _mp4Boxes(s.payload, 0, s.payload.length).where((b) => b.type == 'vttc');
      for (final vttc in cueBoxes) {
        String? cueId;
        String? settings;
        String? payloadText;
        for (final b in _mp4Boxes(s.payload, vttc.bodyStart, vttc.end)) {
          final text = utf8
              .decode(Uint8List.sublistView(s.payload, b.bodyStart, b.end), allowMalformed: true)
              .replaceAll('\u0000', '');
          if (b.type == 'payl') {
            payloadText = text;
          } else if (b.type == 'sttg') {
            settings = text;
          } else if (b.type == 'iden') {
            cueId = text;
          }
        }
        if (payloadText == null) continue;
        final header = '${_vttTimestamp(s.startMs)} --> ${_vttTimestamp(s.endMs)}'
            '${settings != null && settings.trim().isNotEmpty ? " ${settings.trim()}" : ""}';
        cues.add('${cueId != null && cueId.trim().isNotEmpty ? "${cueId.trim()}\n" : ""}'
            '$header\n${payloadText.trim()}');
      }
    }
  } else if (kind == 'stpp') {
    final rawSamples = <String>[];
    for (final s in samples) {
      final txt = utf8
          .decode(s.payload, allowMalformed: true)
          .replaceAll('\uFEFF', '')
          .replaceAll('\u0000', '')
          .trim();
      if (txt.isNotEmpty) rawSamples.add(txt);
    }
    final joined = rawSamples.join('\n');
    if (RegExp(r'<p\b[^>]*\bbegin\s*=', caseSensitive: false).hasMatch(joined)) {
      return ttmlToVtt(joined);
    }
    for (final s in samples) {
      var txt = utf8
          .decode(s.payload, allowMalformed: true)
          .replaceAll('\uFEFF', '')
          .replaceAll('\u0000', '')
          .trim();
      txt = txt
          .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
          .replaceAll(RegExp(r'<[^>]+>'), '')
          .replaceAll('&amp;', '&')
          .replaceAll('&lt;', '<')
          .replaceAll('&gt;', '>')
          .trim();
      if (txt.isEmpty) continue;
      cues.add('${_vttTimestamp(s.startMs)} --> ${_vttTimestamp(s.endMs)}\n$txt');
    }
  }
  if (cues.isEmpty) return null;
  return 'WEBVTT\n\n${cues.join('\n\n')}\n';
}

/// Extract raw decrypted TTML XML from an `stpp` fMP4 track (or null).
String? extractTtmlSubtitleFromFmp4(
  Uint8List data, {
  List<DrmKey> contentKeys = const [],
}) {
  final parsed = parseSubtitleFmp4Samples(data, contentKeys: contentKeys);
  if (parsed == null || parsed.kind != 'stpp') return null;
  final parts = <String>[];
  for (final s in parsed.samples) {
    final txt = utf8
        .decode(s.payload, allowMalformed: true)
        .replaceAll('\uFEFF', '')
        .replaceAll('\u0000', '')
        .trim();
    if (txt.isNotEmpty) parts.add(txt);
  }
  if (parts.isEmpty) return null;
  return parts.join('\n');
}

double? _parseTtmlTime(String input) {
  final t = input.trim();
  if (t.endsWith('ms')) return double.tryParse(t.substring(0, t.length - 2));
  if (t.endsWith('s') && !t.contains(':')) {
    return (double.tryParse(t.substring(0, t.length - 1)) ?? 0) * 1000.0;
  }
  final parts = t.split(':');
  try {
    if (parts.length == 3) {
      return (int.parse(parts[0]) * 3600 + int.parse(parts[1]) * 60 + double.parse(parts[2])) *
          1000.0;
    }
    if (parts.length == 2) {
      return (int.parse(parts[0]) * 60 + double.parse(parts[1])) * 1000.0;
    }
    if (parts.length == 1) return double.parse(parts[0]) * 1000.0;
  } catch (_) {}
  return null;
}

String _vttTimestamp(double ms) {
  final total = ms.round().clamp(0, 359999999);
  final h = total ~/ 3600000;
  final m = (total % 3600000) ~/ 60000;
  final s = (total % 60000) ~/ 1000;
  final milli = total % 1000;
  return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:'
      '${s.toString().padLeft(2, '0')}.${milli.toString().padLeft(3, '0')}';
}

/// Basic TTML -> WebVTT conversion for `<p begin end|dur>` cues.
String ttmlToVtt(String ttml) {
  final cues = <String>[];
  final pRe = RegExp(r'<p\b([^>]*)>([\s\S]*?)</p>', caseSensitive: false);
  for (final m in pRe.allMatches(ttml)) {
    final attrs = _parseAttrs(m.group(1)!);
    final beginText = attrs['begin'];
    if (beginText == null) continue;
    final begin = _parseTtmlTime(beginText);
    if (begin == null) continue;
    double? end;
    if (attrs['end'] != null) end = _parseTtmlTime(attrs['end']!);
    if (end == null && attrs['dur'] != null) {
      final dur = _parseTtmlTime(attrs['dur']!);
      if (dur != null) end = begin + dur;
    }
    end ??= begin + 3000.0;
    var body = m.group(2) ?? '';
    body = body.replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');
    body = body.replaceAll(RegExp(r'<[^>]+>'), '');
    body = body
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&nbsp;', ' ')
        .trim();
    if (body.isEmpty) continue;
    cues.add('${_vttTimestamp(begin)} --> ${_vttTimestamp(end)}\n$body');
  }
  return 'WEBVTT\n\n${cues.join('\n\n')}\n';
}

// ---------------------------------------------------------------------------
// HLS (M3U8) playlist parsing
// ---------------------------------------------------------------------------

class HlsKey {
  final String method; // AES-128 | SAMPLE-AES | SAMPLE-AES-CTR
  final Uri? uri;
  final String? ivHex;
  final String keyFormat;
  // Original URI text (preserves skd://, data: and bare PlayReady base64).
  final String? rawUri;

  const HlsKey({
    required this.method,
    this.uri,
    this.ivHex,
    this.keyFormat = 'identity',
    this.rawUri,
  });
}

class HlsSegment {
  final Uri uri;
  final String? range;
  final int sequence;
  final HlsKey? key;

  const HlsSegment({required this.uri, this.range, required this.sequence, this.key});
}

class HlsMediaPlaylist {
  final Uri? mapUri;
  final String? mapRange;
  final List<HlsSegment> segments;
  final bool hasSampleAes;
  final bool isTs;
  final bool hasEndList;

  const HlsMediaPlaylist({
    this.mapUri,
    this.mapRange,
    required this.segments,
    required this.hasSampleAes,
    required this.isTs,
    this.hasEndList = true,
  });
}

class HlsMasterInfo {
  final bool isMaster;
  final Uri videoUri;
  final Uri? audioUri;
  final String variantCodecs;
  final Uri? subtitleUri;
  final List<HlsKey> sessionKeys;

  const HlsMasterInfo({
    required this.isMaster,
    required this.videoUri,
    this.audioUri,
    this.variantCodecs = '',
    this.subtitleUri,
    this.sessionKeys = const [],
  });
}

bool isHlsManifest(String text) => text.trimLeft().startsWith('#EXTM3U');

/// Parse an HLS attribute list (`KEY=value,KEY2="quoted, value"`).
Map<String, String> parseHlsAttributes(String text) {
  final attrs = <String, String>{};
  final s = text.trim();
  var i = 0;
  while (i < s.length) {
    while (i < s.length && (s[i] == ',' || s[i] == ' ')) {
      i++;
    }
    final eq = s.indexOf('=', i);
    if (eq < 0) break;
    final key = s.substring(i, eq).trim();
    i = eq + 1;
    String value;
    if (i < s.length && s[i] == '"') {
      final end = s.indexOf('"', i + 1);
      if (end < 0) {
        value = s.substring(i + 1);
        i = s.length;
      } else {
        value = s.substring(i + 1, end);
        i = end + 1;
      }
    } else {
      final comma = s.indexOf(',', i);
      if (comma < 0) {
        value = s.substring(i);
        i = s.length;
      } else {
        value = s.substring(i, comma);
        i = comma + 1;
      }
    }
    attrs[key] = value.trim();
  }
  return attrs;
}

Uri? _resolveHlsUri(Uri base, String uriText) {
  final t = uriText.trim();
  if (t.isEmpty) return null;
  final lower = t.toLowerCase();
  if (lower.startsWith('skd://') ||
      lower.startsWith('data:') ||
      lower.startsWith('http://') ||
      lower.startsWith('https://')) {
    try {
      return Uri.parse(t);
    } catch (_) {
      return null;
    }
  }
  return base.resolve(t);
}

HlsKey _parseHlsKeyLine(String line, Uri base) {
  final a = parseHlsAttributes(line);
  final method = (a['METHOD'] ?? '').toUpperCase();
  final uriText = a['URI'];
  final uri = uriText == null ? null : _resolveHlsUri(base, uriText);
  return HlsKey(
    method: method,
    uri: uri,
    ivHex: a['IV'],
    keyFormat: a['KEYFORMAT'] ?? 'identity',
    rawUri: uriText,
  );
}

/// Parse all `#EXT-X-SESSION-KEY` entries from a master playlist.
List<HlsKey> parseHlsSessionKeys(String text, Uri manifestUri) {
  final out = <HlsKey>[];
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (!line.startsWith('#EXT-X-SESSION-KEY:')) continue;
    final key = _parseHlsKeyLine(
        line.substring('#EXT-X-SESSION-KEY:'.length), manifestUri);
    if (key.method.isNotEmpty && key.method != 'NONE') out.add(key);
  }
  return out;
}

/// Apply a master-playlist SESSION-KEY to a media playlist that did not carry
/// its own `#EXT-X-KEY` (common in FairPlay / PlayReady master playlists).
HlsMediaPlaylist applyHlsSessionKey(HlsMediaPlaylist pl, HlsKey key) {
  final segments = pl.segments
      .map((s) => HlsSegment(
            uri: s.uri,
            range: s.range,
            sequence: s.sequence,
            key: s.key ?? key,
          ))
      .toList();
  return HlsMediaPlaylist(
    mapUri: pl.mapUri,
    mapRange: pl.mapRange,
    segments: segments,
    hasSampleAes: pl.hasSampleAes ||
        key.method.startsWith('SAMPLE-AES') ||
        segments.any((s) => s.key?.method.startsWith('SAMPLE-AES') ?? false),
    isTs: pl.isTs,
    hasEndList: pl.hasEndList,
  );
}

String _hexEncode(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

bool _codecsHaveAudio(String codecs) {
  final c = codecs.toLowerCase();
  return c.contains('mp4a') ||
      c.contains('ac-3') ||
      c.contains('ec-3') ||
      c.contains('opus') ||
      c.contains('flac') ||
      c.contains('vorbis');
}

List<DrmKey> _parseManualKeys(String text) {
  final keys = <DrmKey>[];
  for (final raw in text.split(RegExp(r'[\n,;]+'))) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (line.contains(':')) {
      final parts = line.split(':');
      if (parts.length >= 2) {
        final kid = parts[0].trim().replaceFirst(RegExp(r'^0[xX]'), '');
        final key = parts[1].trim().replaceFirst(RegExp(r'^0[xX]'), '');
        if (key.isNotEmpty) {
          keys.add(DrmKey(kid: kid, key: key, type: 'CONTENT'));
        }
      }
    } else {
      final key = line.replaceFirst(RegExp(r'^0[xX]'), '');
      if (key.isNotEmpty) keys.add(DrmKey(kid: '', key: key, type: 'CONTENT'));
    }
  }
  return keys;
}

Uint8List? _decodeBase64DataUri(String uri) {
  final idx = uri.indexOf('base64,');
  if (idx < 0) return null;
  try {
    return base64Decode(uri.substring(idx + 'base64,'.length).trim());
  } catch (_) {
    return null;
  }
}

class _LicenseExchangeOutcome {
  final List<DrmKey> keys;
  final WidevineLicensePolicy? policy;
  final int responseBytes;

  const _LicenseExchangeOutcome({
    required this.keys,
    required this.policy,
    required this.responseBytes,
  });
}

void _emitLicenseRefreshCallback(
  Function? callback,
  DrmLicenseRefreshEvent event,
  void Function(String) onLog,
) {
  if (callback == null) return;
  try {
    if (callback is void Function(DrmLicenseRefreshEvent)) {
      callback(event);
    } else if (callback is void Function(String)) {
      callback(event.toString());
    } else if (callback is void Function(bool, List<DrmKey>)) {
      callback(event.success, event.keys);
    } else {
      Function.apply(callback, [event]);
    }
  } catch (e) {
    onLog('onLicenseRefresh callback failed: $e');
  }
}

Future<_LicenseExchangeOutcome> _exchangeWidevineDetailed({
  required HttpClient client,
  required Map<String, String> headers,
  required Uri manifestUri,
  required String licenseUrl,
  required String wvdPath,
  required Uint8List pssh,
  required void Function(String) onLog,
  Future<List<DrmKey>> Function(
          Uint8List pssh, Uri licenseUri, Map<String, String> headers)?
      licenseExchange,
  bool requireContent = true,
  String label = '',
}) async {
  final prefix = label.isEmpty ? '' : '$label: ';
  final parsed = Uri.tryParse(licenseUrl.trim());
  final target =
      (parsed != null && parsed.hasScheme) ? parsed : manifestUri.resolve(licenseUrl.trim());
  List<DrmKey> keys;
  int responseLength = 0;
  Uint8List? responseBytes;
  if (licenseExchange != null) {
    onLog('${prefix}Widevine license exchange (injected) -> $target');
    keys = await licenseExchange(pssh, target, headers);
    onLog('${prefix}Widevine license: ${keys.length} key(s)');
  } else {
    final session = DrmSession.open(wvdPath);
    try {
      onLog('${prefix}Device: ${session.deviceInfoJson}');
      final challenge = session.challenge(pssh, licenseType: 'STREAMING');
      onLog('${prefix}Challenge built: ${challenge.length} bytes');
      final response = await _httpPost(client, target, headers, challenge);
      responseLength = response.length;
      responseBytes = response;
      onLog('${prefix}License response: ${response.length} bytes');
      keys = session.parseLicense(response);
      final contentCount = keys.where((k) => k.type == 'CONTENT').length;
      onLog('${prefix}Extracted ${keys.length} keys ($contentCount CONTENT)');
      if (label.isEmpty) {
        for (final k in keys) {
          onLog('  ${k.type}: kid=${k.kid} key=${k.key}');
        }
      }
    } finally {
      session.dispose();
    }
  }
  final contentKeys = keys.where((k) => k.type == 'CONTENT').toList();
  if (requireContent && contentKeys.isEmpty) {
    throw StateError('${prefix}License did not contain a CONTENT key');
  }
  return _LicenseExchangeOutcome(
    keys: keys,
    policy: responseBytes == null ? null : parseWidevineLicensePolicy(responseBytes),
    responseBytes: responseLength,
  );
}

(String, int) _parseByteRange(String value, int lastEnd) {
  final parts = value.split('@');
  final length = int.tryParse(parts[0].trim()) ?? 0;
  final start = parts.length > 1 ? (int.tryParse(parts[1].trim()) ?? 0) : lastEnd;
  final end = start + length - 1;
  return ('bytes=$start-$end', start + length);
}

HlsMasterInfo parseHlsMaster(String text, Uri manifestUri) {
  final lines = text.split('\n').map((l) => l.trim()).toList();
  final sessionKeys = parseHlsSessionKeys(text, manifestUri);
  final hasStreamInf = lines.any((l) => l.startsWith('#EXT-X-STREAM-INF:'));
  if (!hasStreamInf) {
    return HlsMasterInfo(
        isMaster: false, videoUri: manifestUri, sessionKeys: sessionKeys);
  }
  final variants = <Map<String, dynamic>>[];
  Map<String, String>? pending;
  for (final line in lines) {
    if (line.startsWith('#EXT-X-STREAM-INF:')) {
      pending = parseHlsAttributes(line.substring('#EXT-X-STREAM-INF:'.length));
    } else if (line.isNotEmpty && !line.startsWith('#') && pending != null) {
      variants.add({...pending, '_uri': manifestUri.resolve(line)});
      pending = null;
    }
  }
  if (variants.isEmpty) {
    return HlsMasterInfo(
        isMaster: true, videoUri: manifestUri, sessionKeys: sessionKeys);
  }
  variants.sort((a, b) {
    final ab = int.tryParse((a['BANDWIDTH'] ?? '').toString()) ?? 0;
    final bb = int.tryParse((b['BANDWIDTH'] ?? '').toString()) ?? 0;
    return bb.compareTo(ab);
  });
  final best = variants.first;
  final audioGroup = best['AUDIO']?.toString();

  // Pick the audio rendition: prefer the selected variant's group, DEFAULT=YES,
  // then AUTOSELECT=YES.
  Map<String, String>? selectedAudio;
  int audioScore(Map<String, String> a) {
    var score = 0;
    if (audioGroup != null && a['GROUP-ID'] == audioGroup) score += 100;
    if ((a['DEFAULT'] ?? '').toUpperCase() == 'YES') score += 10;
    if ((a['AUTOSELECT'] ?? '').toUpperCase() == 'YES') score += 1;
    return score;
  }

  for (final line in lines) {
    if (!line.startsWith('#EXT-X-MEDIA:')) continue;
    final a = parseHlsAttributes(line.substring('#EXT-X-MEDIA:'.length));
    if ((a['TYPE'] ?? '').toUpperCase() != 'AUDIO') continue;
    if ((a['URI'] ?? '').isEmpty) continue;
    if (selectedAudio == null || audioScore(a) > audioScore(selectedAudio)) {
      selectedAudio = a;
    }
  }
  final audioUri = selectedAudio == null ? null : manifestUri.resolve(selectedAudio['URI']!);

  // Subtitle rendition: prefer DEFAULT=YES, AUTOSELECT=YES, English.
  Map<String, String>? selectedSubtitle;
  int subScore(Map<String, String> a) {
    var score = 0;
    if ((a['DEFAULT'] ?? '').toUpperCase() == 'YES') score += 10;
    if ((a['AUTOSELECT'] ?? '').toUpperCase() == 'YES') score += 1;
    final lang = (a['LANGUAGE'] ?? '').toLowerCase();
    if (lang.startsWith('en')) score += 2;
    return score;
  }

  for (final line in lines) {
    if (!line.startsWith('#EXT-X-MEDIA:')) continue;
    final a = parseHlsAttributes(line.substring('#EXT-X-MEDIA:'.length));
    if ((a['TYPE'] ?? '').toUpperCase() != 'SUBTITLES') continue;
    if ((a['URI'] ?? '').isEmpty) continue;
    if (selectedSubtitle == null || subScore(a) > subScore(selectedSubtitle)) {
      selectedSubtitle = a;
    }
  }
  final subtitleUri =
      selectedSubtitle == null ? null : manifestUri.resolve(selectedSubtitle['URI']!);
  return HlsMasterInfo(
    isMaster: true,
    videoUri: best['_uri'] as Uri,
    audioUri: audioUri,
    variantCodecs: best['CODECS']?.toString() ?? '',
    subtitleUri: subtitleUri,
    sessionKeys: sessionKeys,
  );
}

HlsMediaPlaylist parseHlsMediaPlaylist(String text, Uri playlistUri) {
  final lines = text.split('\n').map((l) => l.trim()).toList();
  var mediaSequence = 0;
  var seq = 0;
  var sequenceSeen = false;
  HlsKey? currentKey;
  Uri? mapUri;
  String? mapRange;
  final segments = <HlsSegment>[];
  var hasSampleAes = false;
  var hasEndList = false;
  String? pendingRange;
  var lastEnd = 0;
  var lastMapEnd = 0;

  for (final line in lines) {
    if (line.isEmpty) continue;
    if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
      mediaSequence =
          int.tryParse(line.substring('#EXT-X-MEDIA-SEQUENCE:'.length).trim()) ?? 0;
      if (!sequenceSeen) seq = mediaSequence;
      sequenceSeen = true;
    } else if (line.startsWith('#EXT-X-KEY:')) {
      final parsed =
          _parseHlsKeyLine(line.substring('#EXT-X-KEY:'.length), playlistUri);
      if (parsed.method == 'NONE' || parsed.method.isEmpty) {
        currentKey = null;
      } else {
        currentKey = parsed;
        if (parsed.method.startsWith('SAMPLE-AES')) hasSampleAes = true;
      }
    } else if (line.startsWith('#EXT-X-MAP:')) {
      final a = parseHlsAttributes(line.substring('#EXT-X-MAP:'.length));
      final uriText = a['URI'];
      if (uriText != null && uriText.isNotEmpty) mapUri = playlistUri.resolve(uriText);
      final br = a['BYTERANGE'];
      if (br != null && br.isNotEmpty) {
        final parsed = _parseByteRange(br, lastMapEnd);
        mapRange = parsed.$1;
        lastMapEnd = parsed.$2;
      }
    } else if (line.startsWith('#EXT-X-ENDLIST')) {
      hasEndList = true;
    } else if (line.startsWith('#EXT-X-BYTERANGE:')) {
      final parsed = _parseByteRange(line.substring('#EXT-X-BYTERANGE:'.length).trim(), lastEnd);
      pendingRange = parsed.$1;
      lastEnd = parsed.$2;
    } else if (line.startsWith('#')) {
      continue;
    } else {
      segments.add(HlsSegment(
        uri: playlistUri.resolve(line),
        range: pendingRange,
        sequence: seq,
        key: currentKey,
      ));
      pendingRange = null;
      seq++;
    }
  }
  final isTs = segments.any((s) => s.uri.path.toLowerCase().endsWith('.ts')) ||
      (mapUri == null &&
          segments.isNotEmpty &&
          segments.every((s) =>
              !s.uri.path.toLowerCase().endsWith('.m4s') &&
              !s.uri.path.toLowerCase().endsWith('.mp4')));
  return HlsMediaPlaylist(
    mapUri: mapUri,
    mapRange: mapRange,
    segments: segments,
    hasSampleAes: hasSampleAes,
    isTs: isTs,
    hasEndList: hasEndList,
  );
}

// ---------------------------------------------------------------------------
// HTTP + misc helpers
// ---------------------------------------------------------------------------

Future<Uint8List> _httpGet(HttpClient client, Uri uri, Map<String, String> headers,
    {String? range}) async {
  final request = await client.getUrl(uri);
  headers.forEach((k, v) => request.headers.set(k, v, preserveHeaderCase: true));
  if (range != null && range.isNotEmpty) {
    request.headers.set(HttpHeaders.rangeHeader, range);
  }
  final response = await request.close();
  final builder = BytesBuilder(copy: false);
  await for (final chunk in response) {
    builder.add(chunk);
  }
  final bytes = builder.takeBytes();
  if (response.statusCode < 200 || response.statusCode >= 300) {
    throw HttpException('HTTP ${response.statusCode} for $uri', uri: uri);
  }
  return bytes;
}

Future<Uint8List> _httpPost(
    HttpClient client, Uri uri, Map<String, String> headers, List<int> body) async {
  final request = await client.postUrl(uri);
  headers.forEach((k, v) {
    // Content-Length/Content-Type are managed explicitly below.
    if (k.toLowerCase() == 'content-length') return;
    request.headers.set(k, v, preserveHeaderCase: true);
  });
  if (!headers.keys.any((k) => k.toLowerCase() == 'content-type')) {
    request.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
  }
  request.contentLength = body.length;
  request.add(body);
  final response = await request.close();
  final builder = BytesBuilder(copy: false);
  await for (final chunk in response) {
    builder.add(chunk);
  }
  final bytes = builder.takeBytes();
  if (response.statusCode < 200 || response.statusCode >= 300) {
    final snippet = utf8.decode(bytes.take(300).toList(), allowMalformed: true);
    throw HttpException('License POST failed: HTTP ${response.statusCode} ($snippet)', uri: uri);
  }
  return bytes;
}

String sanitizeFileName(String name) {
  var n = name.trim();
  if (n.isEmpty) n = 'download.mp4';
  n = n.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  if (!n.toLowerCase().endsWith('.mp4')) n = '$n.mp4';
  return n;
}

Map<String, String> parseHeaderLines(String text) {
  final headers = <String, String>{};
  for (final raw in text.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    final idx = line.indexOf(':');
    if (idx <= 0) continue;
    headers[line.substring(0, idx).trim()] = line.substring(idx + 1).trim();
  }
  return headers;
}
