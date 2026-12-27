import 'dart:io';

import 'package:flutter/material.dart';

import '../sync/sync_manager.dart';

const Color _kSheetBg = Color(0xFF11161D);
const Color _kFieldBg = Color(0xFF1A212B);
const Color _kAccent = Color(0xFF4F8CFF);
const Color _kBorder = Color(0xFF2A3441);

/// Opens the "Sync across devices" bottom sheet.
///
/// [localData] is a `browser_data.json`-shaped map. When the user taps
/// "Apply merged state", [onApply] is invoked with the merged/imported
/// snapshot; the caller is responsible for persisting it and updating state.
Future<void> showSyncSheet(
  BuildContext context, {
  required Map<String, dynamic> localData,
  String? initialEndpoint,
  String? initialToken,
  required Future<void> Function(SyncSnapshot merged) onApply,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: _kSheetBg,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
    ),
    builder: (_) => SyncSheet(
      localData: localData,
      initialEndpoint: initialEndpoint,
      initialToken: initialToken,
      onApply: onApply,
    ),
  );
}

class SyncSheet extends StatefulWidget {
  const SyncSheet({
    super.key,
    required this.localData,
    this.initialEndpoint,
    this.initialToken,
    required this.onApply,
  });

  final Map<String, dynamic> localData;
  final String? initialEndpoint;
  final String? initialToken;
  final Future<void> Function(SyncSnapshot merged) onApply;

  @override
  State<SyncSheet> createState() => _SyncSheetState();
}

class _SyncSheetState extends State<SyncSheet> {
  final SyncManager _manager = SyncManager();
  late final TextEditingController _endpoint;
  late final TextEditingController _token;
  late final TextEditingController _filePath;

  bool _busy = false;
  bool _obscureToken = true;
  String? _status;
  String? _error;
  SyncSnapshot? _preview;
  String _previewLabel = '';
  bool _canApply = false;

  @override
  void initState() {
    super.initState();
    _endpoint = TextEditingController(text: widget.initialEndpoint ?? '');
    _token = TextEditingController(text: widget.initialToken ?? '');
    _filePath = TextEditingController(
      text: '${Directory.current.path}/rust_browser_sync.json',
    );
  }

  @override
  void dispose() {
    _endpoint.dispose();
    _token.dispose();
    _filePath.dispose();
    super.dispose();
  }

  SyncSnapshot _localSnapshot() {
    return SyncSnapshot.fromJson(widget.localData);
  }

  Uri? _parseEndpoint() {
    final text = _endpoint.text.trim();
    if (text.isEmpty) {
      setState(() => _error = 'Enter a sync endpoint URL');
      return null;
    }
    final uri = Uri.tryParse(text);
    if (uri == null ||
        !uri.hasScheme ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      setState(() =>
          _error = 'Endpoint must be a valid http:// or https:// URL');
      return null;
    }
    return uri;
  }

  void _setBusy(bool value) {
    if (!mounted) return;
    setState(() {
      _busy = value;
      if (value) {
        _error = null;
        _status = null;
      }
    });
  }

  Future<void> _syncNow() async {
    if (_busy) return;
    setState(() => _error = null);
    final uri = _parseEndpoint();
    if (uri == null) return;

    _setBusy(true);
    try {
      final local = _localSnapshot();
      final token = _token.text.trim();
      final result = await _manager.sync(
        uri,
        local,
        token: token.isEmpty ? null : token,
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = result.statusMessage;
        _preview = result.snapshot;
        _previewLabel = 'Merged result';
        _canApply = true;
      });
    } on SyncException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Sync failed: $e';
      });
    }
  }

  Future<void> _exportFile() async {
    if (_busy) return;
    _setBusy(true);
    try {
      final local = _localSnapshot().copyWith(updatedAt: DateTime.now());
      await _manager.exportToFile(_filePath.text, local);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = 'Exported snapshot to ${_filePath.text.trim()}';
        _preview = local;
        _previewLabel = 'Exported snapshot';
        _canApply = false;
      });
    } on SyncException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Export failed: $e';
      });
    }
  }

  Future<void> _importFile() async {
    if (_busy) return;
    _setBusy(true);
    try {
      final snapshot = await _manager.importFromFile(_filePath.text);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = 'Imported snapshot from ${_filePath.text.trim()}';
        _preview = snapshot;
        _previewLabel = 'Imported snapshot';
        _canApply = true;
      });
    } on SyncException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Import failed: $e';
      });
    }
  }

  Future<void> _apply() async {
    final snapshot = _preview;
    if (snapshot == null || _busy) return;
    _setBusy(true);
    try {
      await widget.onApply(snapshot);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _status = 'Applied merged data';
        _canApply = false;
      });
      Navigator.of(context).maybePop();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = 'Could not apply merged data: $e';
      });
    }
  }

  String _formatTime(DateTime time) {
    final local = time.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 12, 16, 16 + bottomInset),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 38,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: Colors.white24,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Row(
                children: [
                  const Icon(Icons.sync_rounded, color: _kAccent, size: 22),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'Sync across devices',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    onPressed: _busy ? null : () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded,
                        color: Colors.white54, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Text(
                'Merge bookmarks, history, saved passwords and extensions '
                'through a JSON endpoint you control.',
                style: TextStyle(color: Colors.white54, fontSize: 12, height: 1.35),
              ),
              const SizedBox(height: 14),
              _label('Sync endpoint URL'),
              const SizedBox(height: 6),
              TextField(
                controller: _endpoint,
                enabled: !_busy,
                keyboardType: TextInputType.url,
                autocorrect: false,
                style: const TextStyle(color: Colors.white, fontSize: 13),
                decoration: _inputDecoration(
                  hint: 'https://example.com/rust-browser-sync.json',
                  icon: Icons.link_rounded,
                ),
              ),
              const SizedBox(height: 12),
              _label('Access token (optional)'),
              const SizedBox(height: 6),
              TextField(
                controller: _token,
                enabled: !_busy,
                obscureText: _obscureToken,
                autocorrect: false,
                enableSuggestions: false,
                style: const TextStyle(color: Colors.white, fontSize: 13),
                decoration: _inputDecoration(
                  hint: 'Bearer token sent in Authorization header',
                  icon: Icons.key_rounded,
                ).copyWith(
                  suffixIcon: IconButton(
                    tooltip: _obscureToken ? 'Show token' : 'Hide token',
                    icon: Icon(
                      _obscureToken
                          ? Icons.visibility_off_rounded
                          : Icons.visibility_rounded,
                      color: Colors.white38,
                      size: 18,
                    ),
                    onPressed: () =>
                        setState(() => _obscureToken = !_obscureToken),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              SizedBox(
                height: 44,
                child: FilledButton.icon(
                  onPressed: _busy ? null : _syncNow,
                  style: FilledButton.styleFrom(
                    backgroundColor: _kAccent,
                    foregroundColor: Colors.white,
                    disabledBackgroundColor: _kAccent.withOpacity(0.35),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  icon: _busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(Icons.cloud_sync_rounded, size: 18),
                  label: Text(_busy ? 'Working…' : 'Sync now'),
                ),
              ),
              const SizedBox(height: 18),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: _kFieldBg,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: _kBorder),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: const [
                        Icon(Icons.folder_outlined,
                            color: Colors.white60, size: 16),
                        SizedBox(width: 6),
                        Text(
                          'Offline file backup',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _filePath,
                      enabled: !_busy,
                      autocorrect: false,
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                      decoration: _inputDecoration(
                        hint: '/path/to/rust_browser_sync.json',
                        icon: Icons.description_outlined,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _busy ? null : _exportFile,
                            style: _outlinedStyle(),
                            icon: const Icon(Icons.upload_file_rounded, size: 16),
                            label: const Text('Export'),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _busy ? null : _importFile,
                            style: _outlinedStyle(),
                            icon: const Icon(Icons.download_rounded, size: 16),
                            label: const Text('Import'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (_status != null) ...[
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 1),
                      child: Icon(Icons.check_circle_outline_rounded,
                          color: _kAccent, size: 16),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _status!,
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 12, height: 1.3),
                      ),
                    ),
                  ],
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0x33FF5252),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0x66FF5252)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.error_outline_rounded,
                          color: Color(0xFFFF8A80), size: 16),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _error!,
                          style: const TextStyle(
                              color: Color(0xFFFFCDD2),
                              fontSize: 12,
                              height: 1.3),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (_preview != null) ...[
                const SizedBox(height: 12),
                _summaryCard(_preview!, _previewLabel),
              ],
              if (_canApply && _preview != null) ...[
                const SizedBox(height: 12),
                SizedBox(
                  height: 44,
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : _apply,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: _kAccent,
                      side: const BorderSide(color: _kAccent),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    icon: const Icon(Icons.done_all_rounded, size: 18),
                    label: const Text('Apply merged state'),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _label(String text) => Text(
        text,
        style: const TextStyle(
          color: Colors.white60,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.3,
        ),
      );

  InputDecoration _inputDecoration({
    required String hint,
    required IconData icon,
  }) {
    return InputDecoration(
      hintText: hint,
      hintStyle: const TextStyle(color: Colors.white24, fontSize: 12),
      prefixIcon: Icon(icon, color: Colors.white38, size: 18),
      prefixIconConstraints: const BoxConstraints(minWidth: 38),
      isDense: true,
      filled: true,
      fillColor: _kFieldBg,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: _kBorder),
      ),
      disabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: _kBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: _kAccent),
      ),
    );
  }

  ButtonStyle _outlinedStyle() {
    return OutlinedButton.styleFrom(
      foregroundColor: Colors.white70,
      side: const BorderSide(color: _kBorder),
      minimumSize: const Size.fromHeight(38),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
    );
  }

  Widget _summaryCard(SyncSnapshot snapshot, String label) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: _kFieldBg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _kBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.summarize_outlined,
                  color: _kAccent, size: 16),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (_canApply)
                GestureDetector(
                  onTap: _busy
                      ? null
                      : () => setState(() {
                            _preview = null;
                            _canApply = false;
                          }),
                  child: const Icon(Icons.close_rounded,
                      color: Colors.white38, size: 16),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              _countPill('Bookmarks', snapshot.bookmarks.length),
              const SizedBox(width: 6),
              _countPill('History', snapshot.history.length),
              const SizedBox(width: 6),
              _countPill('Passwords', snapshot.savedPasswords.length),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              _countPill('Extensions', snapshot.extensions.length),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Engine: ${snapshot.searchEngine} · Zoom ${(snapshot.zoom * 100).round()}%',
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: const TextStyle(color: Colors.white38, fontSize: 11),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Updated ${_formatTime(snapshot.updatedAt)}',
            style: const TextStyle(color: Colors.white54, fontSize: 11),
          ),
        ],
      ),
    );
  }

  Widget _countPill(String label, int count) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: _kSheetBg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: _kBorder),
      ),
      child: RichText(
        text: TextSpan(
          style: const TextStyle(fontSize: 11, color: Colors.white54),
          children: [
            TextSpan(text: '$label '),
            TextSpan(
              text: '$count',
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
