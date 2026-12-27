import 'dart:io';

import 'package:flutter/material.dart';

const Color _kPickerPanel = Color(0xFF1B2430);
const Color _kPickerField = Color(0xFF141A22);
const Color _kPickerMuted = Color(0xFF8B98A9);
const Color _kPickerAccent = Color(0xFF3DDC97);

String _entityName(String path) {
  final parts =
      path.split(RegExp(r'[\\/]')).where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? path : parts.last;
}

/// Opens the in-app local file browser and resolves to the selected file path,
/// or `null` when cancelled.
Future<String?> showFilePickerDialog(
  BuildContext context, {
  String? initialPath,
  String? initialDirectory,
}) {
  return showDialog<String>(
    context: context,
    builder: (ctx) => FilePickerDialog(
      initialPath: initialPath,
      initialDirectory: initialDirectory,
    ),
  );
}

/// Lightweight local filesystem browser used by `<input type="file">`.
class FilePickerDialog extends StatefulWidget {
  final String? initialPath;
  final String? initialDirectory;

  const FilePickerDialog({
    super.key,
    this.initialPath,
    this.initialDirectory,
  });

  @override
  State<FilePickerDialog> createState() => _FilePickerDialogState();
}

class _FilePickerDialogState extends State<FilePickerDialog> {
  late Directory _directory;
  late final TextEditingController _pathController;
  late final TextEditingController _filterController;
  List<FileSystemEntity> _entries = const [];
  String? _error;
  String _filter = '';

  @override
  void initState() {
    super.initState();
    _directory = _resolveInitialDirectory();
    _pathController = TextEditingController(text: _directory.path);
    _filterController = TextEditingController();
    _loadDirectory(_directory);
  }

  Directory _resolveInitialDirectory() {
    final typed = (widget.initialPath ?? '').trim();
    if (typed.isNotEmpty) {
      try {
        final file = File(typed);
        if (file.existsSync()) return file.parent;
        final dir = Directory(typed);
        if (dir.existsSync()) return dir;
        if (file.parent.existsSync()) return file.parent;
      } catch (_) {}
    }
    final initialDir = (widget.initialDirectory ?? '').trim();
    if (initialDir.isNotEmpty) {
      try {
        final dir = Directory(initialDir);
        if (dir.existsSync()) return dir;
      } catch (_) {}
    }
    try {
      return Directory.current;
    } catch (_) {
      return Directory.systemTemp;
    }
  }

  @override
  void dispose() {
    _pathController.dispose();
    _filterController.dispose();
    super.dispose();
  }

  void _loadDirectory(Directory directory) {
    var entries = <FileSystemEntity>[];
    String? error;
    try {
      for (final entity in directory.listSync(followLinks: false)) {
        try {
          final type = FileSystemEntity.typeSync(entity.path);
          if (type == FileSystemEntityType.file ||
              type == FileSystemEntityType.directory) {
            entries.add(entity);
          }
        } catch (_) {}
      }
      entries.sort((a, b) {
        final aDir = FileSystemEntity.isDirectorySync(a.path);
        final bDir = FileSystemEntity.isDirectorySync(b.path);
        if (aDir != bDir) return aDir ? -1 : 1;
        return _entityName(a.path)
            .toLowerCase()
            .compareTo(_entityName(b.path).toLowerCase());
      });
    } catch (e) {
      error = 'Cannot read ${directory.path}: $e';
    }
    if (!mounted) return;
    setState(() {
      _directory = directory;
      _pathController.text = directory.path;
      _entries = entries;
      _error = error;
    });
  }

  void _openDirectory(Directory directory) {
    _filterController.clear();
    setState(() => _filter = '');
    _loadDirectory(directory);
  }

  void _goUp() {
    final parent = _directory.parent;
    if (parent.path == _directory.path) return;
    _openDirectory(parent);
  }

  void _submitTypedPath() {
    final raw = _pathController.text.trim();
    if (raw.isEmpty) return;
    try {
      final file = File(raw);
      if (file.existsSync()) {
        Navigator.of(context).pop(file.path);
        return;
      }
      final dir = Directory(raw);
      if (dir.existsSync()) {
        _openDirectory(dir);
        return;
      }
      setState(() => _error = 'Not found: $raw');
    } catch (e) {
      setState(() => _error = 'Invalid path: $raw');
    }
  }

  List<FileSystemEntity> get _visibleEntries {
    final q = _filter.trim().toLowerCase();
    if (q.isEmpty) return _entries;
    return _entries
        .where((e) => _entityName(e.path).toLowerCase().contains(q))
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final visible = _visibleEntries;
    final parent = _directory.parent;
    final canGoUp = parent.path != _directory.path;
    return AlertDialog(
      backgroundColor: _kPickerPanel,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      titlePadding: const EdgeInsets.fromLTRB(18, 16, 12, 0),
      contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      actionsPadding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      title: Row(
        children: [
          const Icon(Icons.folder_open_rounded,
              color: _kPickerAccent, size: 20),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              'Choose file',
              style: TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          IconButton(
            tooltip: 'Close',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close_rounded,
                color: Colors.white60, size: 20),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
      content: SizedBox(
        width: 460,
        height: 430,
        child: Column(
          children: [
            Row(
              children: [
                IconButton(
                  key: const ValueKey('file-picker-up'),
                  tooltip: 'Parent folder',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    Icons.arrow_upward_rounded,
                    size: 20,
                    color: canGoUp ? Colors.white70 : Colors.white24,
                  ),
                  onPressed: canGoUp ? _goUp : null,
                ),
                Expanded(
                  child: TextField(
                    key: const ValueKey('file-picker-path'),
                    controller: _pathController,
                    style: const TextStyle(color: Colors.white, fontSize: 12.5),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: '/path/to/folder or file',
                      hintStyle:
                          const TextStyle(color: _kPickerMuted, fontSize: 12),
                      filled: true,
                      fillColor: _kPickerField,
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 10),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide: const BorderSide(color: Color(0x22FFFFFF)),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide: const BorderSide(color: Color(0x22FFFFFF)),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide: const BorderSide(color: _kPickerAccent),
                      ),
                    ),
                    onSubmitted: (_) => _submitTypedPath(),
                  ),
                ),
                IconButton(
                  key: const ValueKey('file-picker-go'),
                  tooltip: 'Open path',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.arrow_forward_rounded,
                      color: _kPickerAccent, size: 20),
                  onPressed: _submitTypedPath,
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('file-picker-filter'),
              controller: _filterController,
              style: const TextStyle(color: Colors.white, fontSize: 12.5),
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: const Icon(Icons.search_rounded,
                    color: _kPickerMuted, size: 18),
                prefixIconConstraints:
                    const BoxConstraints(minWidth: 32, minHeight: 32),
                hintText: 'Filter files…',
                hintStyle: const TextStyle(color: _kPickerMuted, fontSize: 12),
                filled: true,
                fillColor: _kPickerField,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: Color(0x22FFFFFF)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: Color(0x22FFFFFF)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: _kPickerAccent),
                ),
              ),
              onChanged: (v) => setState(() => _filter = v),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    _error!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style:
                        const TextStyle(color: Color(0xFFFF6B6B), fontSize: 12),
                  ),
                ),
              ),
            const SizedBox(height: 8),
            Expanded(
              child: Container(
                decoration: BoxDecoration(
                  color: _kPickerField,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0x22FFFFFF)),
                ),
                child: visible.isEmpty
                    ? const Center(
                        child: Text(
                          'No files here',
                          style:
                              TextStyle(color: _kPickerMuted, fontSize: 12.5),
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        itemCount: visible.length,
                        itemBuilder: (context, i) {
                          final entity = visible[i];
                          final isDir =
                              FileSystemEntity.isDirectorySync(entity.path);
                          final name = _entityName(entity.path);
                          return ListTile(
                            dense: true,
                            visualDensity: VisualDensity.compact,
                            leading: Icon(
                              isDir
                                  ? Icons.folder_rounded
                                  : Icons.insert_drive_file_outlined,
                              color: isDir
                                  ? const Color(0xFFFFC857)
                                  : Colors.white60,
                              size: 19,
                            ),
                            title: Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 13),
                            ),
                            onTap: () {
                              if (isDir) {
                                _openDirectory(Directory(entity.path));
                              } else {
                                Navigator.of(context).pop(entity.path);
                              }
                            },
                          );
                        },
                      ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel',
              style: TextStyle(color: _kPickerMuted, fontSize: 13)),
        ),
        TextButton(
          key: const ValueKey('file-picker-use-path'),
          onPressed: _submitTypedPath,
          child: const Text('Use path',
              style: TextStyle(color: _kPickerAccent, fontSize: 13)),
        ),
      ],
    );
  }
}
