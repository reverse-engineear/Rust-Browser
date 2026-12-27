import 'dart:io';

import 'package:flutter/material.dart';

import '../drm/drm_downloader.dart';
import 'player_ui.dart' show kAccent, kPlayerAccent;

/// UI for the Widevine L3 DRM download pipeline.
///
/// Flow: manifest URL -> PSSH -> Rust DrmSession signs a challenge -> POST to
/// license URL -> Rust unwraps CONTENT keys -> download encrypted media ->
/// Rust/FFmpeg decrypts with the extracted key.
class DrmSheet extends StatefulWidget {
  const DrmSheet({super.key});

  @override
  State<DrmSheet> createState() => _DrmSheetState();
}

class _DrmSheetState extends State<DrmSheet> {
  final TextEditingController _manifest = TextEditingController();
  final TextEditingController _license = TextEditingController();
  final TextEditingController _wvd = TextEditingController(
    text: Platform.environment['WVD_PATH'] ?? '/root/rust_browser/device.wvd',
  );
  final TextEditingController _headers = TextEditingController(
    text: 'User-Agent: Mozilla/5.0\n',
  );
  final TextEditingController _output = TextEditingController(text: 'drm_download.mp4');
  final TextEditingController _manualKeys = TextEditingController();
  final TextEditingController _refreshSeconds = TextEditingController(text: '60');
  final ScrollController _logScroll = ScrollController();

  bool _running = false;
  String _log = '';
  DrmDownloadResult? _result;
  String? _error;

  @override
  void dispose() {
    _manifest.dispose();
    _license.dispose();
    _wvd.dispose();
    _headers.dispose();
    _output.dispose();
    _manualKeys.dispose();
    _refreshSeconds.dispose();
    _logScroll.dispose();
    super.dispose();
  }

  void _append(String line) {
    if (!mounted) return;
    setState(() {
      _log = _log.isEmpty ? line : '$_log\n$line';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_logScroll.hasClients) {
        _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _start() async {
    if (_running) return;
    setState(() {
      _running = true;
      _error = null;
      _result = null;
      _log = '';
    });
    try {
      final refreshVal = double.tryParse(_refreshSeconds.text.trim());
      final refreshMs = refreshVal == null || refreshVal < 0
          ? 60000
          : (refreshVal * 1000).round();
      final result = await DrmDownloader.run(
        manifestUrl: _manifest.text,
        licenseUrl: _license.text,
        wvdPath: _wvd.text.trim(),
        headers: parseHeaderLines(_headers.text),
        outputName: _output.text,
        manualKeys: _manualKeys.text,
        licenseRefreshInterval: Duration(milliseconds: refreshMs),
        enableLicenseRefresh: refreshMs > 0,
        onLog: _append,
      );
      if (!mounted) return;
      setState(() {
        _result = result;
        _running = false;
      });
      _append('DONE: ${result.outputPath}');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _running = false;
      });
      _append('ERROR: $e');
    }
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    String? hint,
    int maxLines = 1,
    bool mono = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(
              color: Color(0xFFC9D4E3),
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 5),
          TextField(
            controller: controller,
            maxLines: maxLines,
            style: TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              fontFamily: mono ? 'monospace' : null,
            ),
            cursorColor: kAccent,
            decoration: InputDecoration(
              isDense: true,
              hintText: hint,
              hintStyle: const TextStyle(color: Colors.white24, fontSize: 12),
              filled: true,
              fillColor: const Color(0xFF0B0E13),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: Color(0x22FFFFFF)),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: Color(0x22FFFFFF)),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(10),
                borderSide: const BorderSide(color: kAccent),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.9,
        minChildSize: 0.5,
        maxChildSize: 0.96,
        builder: (context, controller) {
          return ListView(
            controller: controller,
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white24,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              const Row(
                children: [
                  Icon(Icons.lock_open_rounded, color: kPlayerAccent, size: 20),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'DRM Downloader · Widevine L3',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Text(
                'DASH (.mpd): PSSH → Rust DrmSession challenge → license POST → '
                'content keys → download → FFmpeg CENC decrypt + audio mux + subtitles. '
                'HLS (.m3u8): clear / AES-128 (key rotation) / fMP4 SAMPLE-AES '
                '(identity or Widevine KEYFORMAT license exchange) / TS SAMPLE-AES '
                '(FFmpeg HLS sample-AES) + WebVTT subtitles. Live/dynamic manifests '
                'periodically refresh the license (and on key/PSSH rotation). '
                'Encrypted fMP4 wvtt/stpp subtitle samples are CENC-decrypted. '
                'WVD + license URL are only needed for Widevine DASH/HLS.',
                style: TextStyle(color: Color(0xFF8B98A9), fontSize: 11.5),
              ),
              const SizedBox(height: 14),
              _field(
                _manifest,
                'Manifest URL (DASH .mpd or HLS .m3u8)',
                hint: 'https://example.com/stream/manifest.mpd or master.m3u8',
              ),
              _field(
                _license,
                'License URL (DASH Widevine; empty → read from MPD)',
                hint: 'https://example.com/widevine/license',
              ),
              _field(
                _wvd,
                'WVD device file (DASH Widevine L3 only)',
                hint: '/root/rust_browser/device.wvd',
              ),
              _field(
                _headers,
                'Headers (one "Name: value" per line — cookies / UA / referer / token)',
                maxLines: 3,
                mono: true,
              ),
              _field(
                _manualKeys,
                'HLS manual keys (optional: FairPlay/external — "kid:key" or bare key hex per line)',
                maxLines: 2,
                mono: true,
              ),
              _field(
                _refreshSeconds,
                'Live license refresh interval (seconds; 0 disables)',
                hint: '60',
                mono: true,
              ),
              _field(
                _output,
                'Output file name',
                hint: 'drm_download.mp4',
              ),
              FilledButton.icon(
                onPressed: _running ? null : _start,
                style: FilledButton.styleFrom(
                  backgroundColor: kAccent,
                  foregroundColor: Colors.black,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                ),
                icon: _running
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black),
                      )
                    : const Icon(Icons.download_for_offline_rounded),
                label: Text(
                  _running ? 'Running pipeline…' : 'Download & decrypt',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0x22FF453A),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0x55FF453A)),
                  ),
                  child: Text(
                    _error!,
                    style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 11.5),
                  ),
                ),
              ],
              if (_result != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0x2230D158),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0x5530D158)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Decrypted video saved',
                        style: TextStyle(
                          color: Color(0xFF30D158),
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 4),
                      SelectableText(
                        _result!.outputPath,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontFamily: 'monospace',
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Video key: ${_result!.usedKeyKid} · ${_result!.keys.length} key(s) from license'
                        '${_result!.hasAudio ? " · audio track merged" : " · video only"}',
                        style: const TextStyle(color: Colors.white60, fontSize: 11),
                      ),
                      if (_result!.live || _result!.licenseRefreshCount > 0 || _result!.licenseRefreshError != null) ...[
                        const SizedBox(height: 3),
                        Text(
                          'License refresh: ${_result!.licenseRefreshCount} ok'
                          '${_result!.live ? " · live" : ""}'
                          '${_result!.licenseRefreshError != null ? " · last error: ${_result!.licenseRefreshError}" : ""}',
                          style: const TextStyle(color: Color(0xFFB8C4D6), fontSize: 11),
                        ),
                      ],
                      if (_result!.subtitlePath != null) ...[
                        const SizedBox(height: 3),
                        SelectableText(
                          'Subtitle: ${_result!.subtitlePath}',
                          style: const TextStyle(
                            color: Color(0xFFB8C4D6),
                            fontSize: 11.5,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              const Text(
                'Pipeline log',
                style: TextStyle(
                  color: Color(0xFFC9D4E3),
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 5),
              Container(
                height: 170,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFF07090C),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0x14FFFFFF)),
                ),
                child: SingleChildScrollView(
                  controller: _logScroll,
                  child: SelectableText(
                    _log.isEmpty ? 'Waiting…' : _log,
                    style: const TextStyle(
                      color: Color(0xFFB8C4D6),
                      fontSize: 10.5,
                      fontFamily: 'monospace',
                      height: 1.4,
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
