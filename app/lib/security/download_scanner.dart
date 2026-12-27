// Download scanning heuristics for the browser shell.
//
// The scanner never executes or fully trusts a downloaded file. It combines:
//  - dangerous executable/script extensions
//  - magic-byte and extension consistency checks (PE/ELF/HTML disguised as an
//    image or document, polyglot indicators)
//  - EICAR antivirus test signature
//  - ZIP/APK inspection for zip-slip paths and embedded PE/ELF executables
//  - oversize warnings

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Risk ordering for download reports.
enum DownloadRiskLevel { safe, low, medium, high }

/// Structured result of scanning a download.
class DownloadScanReport {
  final String filename;
  final String riskLevel;
  final List<String> flags;
  final List<String> details;
  final int sizeBytes;

  const DownloadScanReport({
    required this.filename,
    required this.riskLevel,
    required this.flags,
    this.details = const [],
    this.sizeBytes = 0,
  });

  DownloadRiskLevel get risk => DownloadRiskLevel.values.firstWhere(
        (r) => r.name == riskLevel,
        orElse: () => DownloadRiskLevel.safe,
      );

  bool get isSafe => riskLevel == 'safe';
  bool get isHighRisk => riskLevel == 'high';
  bool get blocked => riskLevel == 'high';

  bool hasFlag(String flag) => flags.contains(flag);

  String get summary {
    if (flags.isEmpty) return '$filename: safe';
    return '$filename: $riskLevel risk (${flags.join(', ')})';
  }

  @override
  String toString() => summary;
}

const Set<String> dangerousDownloadExtensions = {
  'exe',
  'dll',
  'scr',
  'bat',
  'cmd',
  'ps1',
  'jar',
  'apk',
  'msi',
  'sh',
  'com',
  'pif',
  'cpl',
  'vbs',
  'vbe',
  'wsf',
  'wsh',
  'hta',
  'reg',
  'lnk',
  'sys',
};

const Set<String> _imageExtensions = {
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'bmp',
  'avif',
  'ico',
  'svg',
};

const Set<String> _documentExtensions = {
  'pdf',
  'doc',
  'docx',
  'xls',
  'xlsx',
  'ppt',
  'pptx',
  'txt',
  'md',
  'csv',
  'rtf',
  'odt',
  'ods',
  'odp',
};

const Set<String> _htmlExtensions = {'html', 'htm', 'xhtml'};

const Set<String> _mediaExtensions = {
  'mp4',
  'm4v',
  'mov',
  'avi',
  'mkv',
  'webm',
  'mp3',
  'wav',
  'ogg',
  'flac',
  'aac',
  'm4a',
};

const Set<String> _archiveExtensions = {
  'zip',
  'jar',
  'apk',
  'docx',
  'xlsx',
  'pptx',
  'odt',
  'ods',
  'odp',
  'gz',
  'tgz',
  'rar',
  '7z',
  'tar',
};

const Set<String> _executableExtensions = {
  'exe',
  'dll',
  'scr',
  'msi',
  'com',
  'sys',
  'ocx',
  'cpl',
  'so',
  'dylib',
  'elf',
};

const String _eicarSignature =
    r'X5O!P%@AP[4\PZX54(P^)7CC)7}$EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*';

int _riskRank(String level) {
  switch (level) {
    case 'high':
      return 3;
    case 'medium':
      return 2;
    case 'low':
      return 1;
    default:
      return 0;
  }
}

String _higherRisk(String a, String b) =>
    _riskRank(a) >= _riskRank(b) ? a : b;

class _ScanCollector {
  final String filename;
  final int sizeBytes;
  String risk = 'safe';
  final List<String> flags = [];
  final List<String> details = [];

  _ScanCollector(this.filename, this.sizeBytes);

  void add(String flag, String level, String detail) {
    if (!flags.contains(flag)) flags.add(flag);
    details.add(detail);
    risk = _higherRisk(risk, level);
  }

  DownloadScanReport build() => DownloadScanReport(
        filename: filename,
        riskLevel: risk,
        flags: List<String>.unmodifiable(flags),
        details: List<String>.unmodifiable(details),
        sizeBytes: sizeBytes,
      );
}

String _basename(String path) {
  final parts = path.split(RegExp(r'[\\/]'));
  for (var i = parts.length - 1; i >= 0; i--) {
    if (parts[i].trim().isNotEmpty) return parts[i];
  }
  return path;
}

String _extensionOf(String filename) {
  final base = _basename(filename);
  final dot = base.lastIndexOf('.');
  if (dot <= 0 || dot == base.length - 1) return '';
  return base.substring(dot + 1).toLowerCase();
}

bool _containsBytes(List<int> haystack, List<int> needle, {int start = 0}) {
  if (needle.isEmpty || haystack.length < needle.length) return false;
  final first = needle[0];
  final limit = haystack.length - needle.length;
  for (var i = start; i <= limit; i++) {
    if (haystack[i] != first) continue;
    var matched = true;
    for (var j = 1; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        matched = false;
        break;
      }
    }
    if (matched) return true;
  }
  return false;
}

bool _startsWithBytes(List<int> bytes, List<int> prefix) {
  if (bytes.length < prefix.length) return false;
  for (var i = 0; i < prefix.length; i++) {
    if (bytes[i] != prefix[i]) return false;
  }
  return true;
}

String _asciiLower(List<int> bytes, {int max = 4096}) {
  final end = bytes.length < max ? bytes.length : max;
  final codes = <int>[];
  for (var i = 0; i < end; i++) {
    final b = bytes[i];
    codes.add(b >= 0x41 && b <= 0x5a ? b + 0x20 : b);
  }
  return latin1.decode(codes, allowInvalid: true);
}

String? _detectMagic(List<int> bytes) {
  if (bytes.length >= 2 && bytes[0] == 0x4d && bytes[1] == 0x5a) {
    return 'pe';
  }
  if (bytes.length >= 4 &&
      bytes[0] == 0x7f &&
      bytes[1] == 0x45 &&
      bytes[2] == 0x4c &&
      bytes[3] == 0x46) {
    return 'elf';
  }
  if (_startsWithBytes(bytes, const [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) {
    return 'png';
  }
  if (bytes.length >= 3 &&
      bytes[0] == 0xff &&
      bytes[1] == 0xd8 &&
      bytes[2] == 0xff) {
    return 'jpeg';
  }
  if (bytes.length >= 6) {
    final head = latin1.decode(bytes.sublist(0, 6), allowInvalid: true);
    if (head == 'GIF87a' || head == 'GIF89a') return 'gif';
  }
  if (bytes.length >= 12) {
    final head = latin1.decode(bytes.sublist(0, 4), allowInvalid: true);
    if (head == 'RIFF') {
      final form = latin1.decode(bytes.sublist(8, 12), allowInvalid: true);
      if (form == 'WEBP') return 'webp';
      if (form == 'WAVE') return 'wav';
      if (form == 'AVI ') return 'avi';
    }
  }
  if (_startsWithBytes(bytes, const [0x42, 0x4d])) return 'bmp';
  if (bytes.length >= 5) {
    final head = latin1.decode(bytes.sublist(0, 5), allowInvalid: true);
    if (head == '%PDF-') return 'pdf';
  }
  if (_startsWithBytes(bytes, const [0x50, 0x4b, 0x03, 0x04]) ||
      _startsWithBytes(bytes, const [0x50, 0x4b, 0x05, 0x06]) ||
      _startsWithBytes(bytes, const [0x50, 0x4b, 0x07, 0x08])) {
    return 'zip';
  }
  if (_startsWithBytes(bytes, const [0x1f, 0x8b])) return 'gzip';
  if (bytes.length >= 4 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x61 &&
      bytes[2] == 0x72 &&
      bytes[3] == 0x21) {
    return 'rar';
  }
  if (_startsWithBytes(bytes, const [0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c])) {
    return '7z';
  }
  if (_startsWithBytes(bytes, const [0xd0, 0xcf, 0x11, 0xe0])) {
    return 'ole';
  }
  if (_startsWithBytes(bytes, const [0x00, 0x61, 0x73, 0x6d])) {
    return 'wasm';
  }
  if (bytes.length >= 8) {
    final tag = latin1.decode(bytes.sublist(4, 8), allowInvalid: true);
    if (tag == 'ftyp') return 'mp4';
  }
  if (_startsWithBytes(bytes, const [0x49, 0x44, 0x33])) return 'mp3';
  if (_startsWithBytes(bytes, const [0x4f, 0x67, 0x67, 0x53])) return 'ogg';
  if (_startsWithBytes(bytes, const [0x66, 0x4c, 0x61, 0x43])) return 'flac';
  // HTML / script text sneaking in under another extension.
  var head = _asciiLower(bytes, max: 1024);
  if (head.startsWith('\ufeff')) head = head.substring(1);
  final trimmed = head.replaceFirst(RegExp(r'^\s+'), '');
  if (trimmed.startsWith('<!doctype html') ||
      trimmed.startsWith('<html') ||
      trimmed.startsWith('<head') ||
      trimmed.startsWith('<body') ||
      trimmed.startsWith('<script') ||
      trimmed.startsWith('<!--') && head.contains('<html')) {
    return 'html';
  }
  return null;
}

String _extensionGroup(String ext) {
  if (ext.isEmpty) return '';
  if (_imageExtensions.contains(ext)) return 'image';
  if (ext == 'pdf') return 'pdf';
  if (_htmlExtensions.contains(ext)) return 'html';
  if (_documentExtensions.contains(ext)) return 'document';
  if (_mediaExtensions.contains(ext)) return 'media';
  if (_archiveExtensions.contains(ext)) return 'archive';
  if (_executableExtensions.contains(ext) || ext == 'sh') return 'executable';
  return '';
}

bool _detectedMatchesGroup(String detected, String group) {
  if (group.isEmpty) return true;
  switch (detected) {
    case 'png':
    case 'jpeg':
    case 'gif':
    case 'webp':
    case 'bmp':
      return group == 'image';
    case 'pdf':
      return group == 'pdf';
    case 'zip':
      return group == 'archive' || group == 'document';
    case 'gzip':
    case 'rar':
    case '7z':
      return group == 'archive';
    case 'ole':
      return group == 'document' || group == 'executable';
    case 'html':
      return group == 'html' || group == 'document';
    case 'pe':
    case 'elf':
      return group == 'executable';
    case 'wasm':
      return group == 'executable';
    case 'mp4':
    case 'mp3':
    case 'ogg':
    case 'flac':
    case 'wav':
    case 'avi':
      return group == 'media';
    default:
      return true;
  }
}

int _u16(List<int> b, int o) => b[o] | (b[o + 1] << 8);

int _u32(List<int> b, int o) =>
    b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);

bool _isZipSlipName(String name) {
  if (name.isEmpty) return false;
  if (name.startsWith('/') || name.startsWith('\\')) return true;
  if (RegExp(r'^[A-Za-z]:').hasMatch(name)) return true;
  final segments = name.split(RegExp(r'[\\/]'));
  for (final seg in segments) {
    if (seg == '..') return true;
  }
  return false;
}

class _ZipEntryInfo {
  final String name;
  final int flags;
  final int method;
  final int compSize;
  final int uncompSize;
  final int localHeaderOffset;
  const _ZipEntryInfo({
    required this.name,
    required this.flags,
    required this.method,
    required this.compSize,
    required this.uncompSize,
    required this.localHeaderOffset,
  });
}

List<_ZipEntryInfo> _parseZipEntries(List<int> bytes) {
  final entries = <_ZipEntryInfo>[];
  if (bytes.length < 22) return entries;
  var eocd = -1;
  final minPos = bytes.length - 22 - 65535 < 0 ? 0 : bytes.length - 22 - 65535;
  for (var i = bytes.length - 22; i >= minPos; i--) {
    if (bytes[i] == 0x50 &&
        bytes[i + 1] == 0x4b &&
        bytes[i + 2] == 0x05 &&
        bytes[i + 3] == 0x06) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) return entries;
  final totalEntries = _u16(bytes, eocd + 10);
  var offset = _u32(bytes, eocd + 16);
  var count = 0;
  while (offset >= 0 &&
      offset + 46 <= bytes.length &&
      count < totalEntries &&
      bytes[offset] == 0x50 &&
      bytes[offset + 1] == 0x4b &&
      bytes[offset + 2] == 0x01 &&
      bytes[offset + 3] == 0x02) {
    final flags = _u16(bytes, offset + 8);
    final method = _u16(bytes, offset + 10);
    final compSize = _u32(bytes, offset + 20);
    final uncompSize = _u32(bytes, offset + 24);
    final nameLen = _u16(bytes, offset + 28);
    final extraLen = _u16(bytes, offset + 30);
    final commentLen = _u16(bytes, offset + 32);
    final localOffset = _u32(bytes, offset + 42);
    if (offset + 46 + nameLen > bytes.length) break;
    final nameBytes = bytes.sublist(offset + 46, offset + 46 + nameLen);
    final name = (flags & 0x0800) != 0
        ? utf8.decode(nameBytes, allowMalformed: true)
        : latin1.decode(nameBytes, allowInvalid: true);
    entries.add(_ZipEntryInfo(
      name: name,
      flags: flags,
      method: method,
      compSize: compSize,
      uncompSize: uncompSize,
      localHeaderOffset: localOffset,
    ));
    offset += 46 + nameLen + extraLen + commentLen;
    count++;
  }
  return entries;
}

List<int>? _extractZipEntryBytes(List<int> bytes, _ZipEntryInfo entry) {
  const maxScanUncompressed = 4 * 1024 * 1024;
  if (entry.uncompSize > maxScanUncompressed) return null;
  final local = entry.localHeaderOffset;
  if (local < 0 ||
      local + 30 > bytes.length ||
      bytes[local] != 0x50 ||
      bytes[local + 1] != 0x4b ||
      bytes[local + 2] != 0x03 ||
      bytes[local + 3] != 0x04) {
    return null;
  }
  final localNameLen = _u16(bytes, local + 26);
  final localExtraLen = _u16(bytes, local + 28);
  final dataStart = local + 30 + localNameLen + localExtraLen;
  final dataEnd = dataStart + entry.compSize;
  if (dataStart < 0 || dataEnd > bytes.length || dataEnd < dataStart) {
    return null;
  }
  final raw = bytes.sublist(dataStart, dataEnd);
  if (entry.method == 0) return raw;
  if (entry.method == 8) {
    try {
      return ZLibDecoder(raw: true).convert(raw);
    } catch (_) {
      return null;
    }
  }
  return null;
}

void _inspectArchive(
  _ScanCollector collector,
  List<int> bytes,
  String ext,
) {
  final entries = _parseZipEntries(bytes);
  if (entries.isEmpty) return;
  for (final entry in entries) {
    if (_isZipSlipName(entry.name)) {
      collector.add(
        'zip_slip',
        'high',
        'archive entry uses path traversal: ${entry.name}',
      );
    }
    final entryExt = _extensionOf(entry.name);
    final dangerousName = dangerousDownloadExtensions.contains(entryExt) ||
        entryExt == 'so' ||
        entryExt == 'elf';
    if (dangerousName) {
      collector.add(
        'embedded_executable',
        'high',
        'archive contains executable entry: ${entry.name}',
      );
    }
    final data = _extractZipEntryBytes(bytes, entry);
    if (data == null || data.isEmpty) continue;
    final signature = _detectMagic(data);
    if (signature == 'pe' || signature == 'elf') {
      collector.add(
        'embedded_executable',
        'high',
        'archive entry ${entry.name} contains $signature executable bytes',
      );
    }
    if (_containsBytes(data, utf8.encode(_eicarSignature))) {
      collector.add(
        'eicar',
        'high',
        'archive entry ${entry.name} contains EICAR test signature',
      );
    }
    if (signature == 'html') {
      final head = _asciiLower(data, max: 4096);
      if (RegExp(r'<script\b|on[a-z]+\s*=', caseSensitive: false)
          .hasMatch(head)) {
        collector.add(
          'html_with_script',
          'high',
          'archive entry ${entry.name} contains HTML with script',
        );
      }
    }
  }
  // A zip disguised under an image/document extension is a polyglot/binary
  // mismatch even if its entries look benign.
  final group = _extensionGroup(ext);
  if (group.isNotEmpty && group != 'archive' && group != 'document') {
    collector.add(
      'magic_mismatch',
      'medium',
      'ZIP archive disguised with .$ext extension',
    );
  }
}

DownloadScanReport _scanBytes(
  String filename,
  List<int> bytes, {
  required int maxSafeBytes,
}) {
  final collector = _ScanCollector(filename, bytes.length);
  final ext = _extensionOf(filename);

  if (bytes.length > maxSafeBytes) {
    collector.add(
      'oversize',
      'low',
      'file size ${bytes.length} exceeds recommended limit $maxSafeBytes bytes',
    );
  }

  if (dangerousDownloadExtensions.contains(ext)) {
    collector.add(
      'dangerous_extension',
      'high',
      'dangerous executable/script extension .$ext',
    );
  }

  if (_containsBytes(bytes, utf8.encode(_eicarSignature))) {
    collector.add(
      'eicar',
      'high',
      'EICAR antivirus test signature detected',
    );
  }

  final detected = _detectMagic(bytes);
  if (detected != null) {
    final group = _extensionGroup(ext);
    if (detected == 'pe' || detected == 'elf') {
      final executableExt = _executableExtensions.contains(ext) ||
          dangerousDownloadExtensions.contains(ext);
      if (!executableExt) {
        collector.add(
          'magic_mismatch',
          'high',
          '$detected executable header disguised as .${ext.isEmpty ? 'unknown' : ext}',
        );
        collector.add(
          'disguised_executable',
          'high',
          'executable content detected in non-executable file',
        );
      } else if (group != 'executable') {
        collector.add(
          'magic_mismatch',
          'high',
          '$detected executable header does not match .$ext',
        );
      }
    } else if (detected == 'html') {
      final head = _asciiLower(bytes, max: 4096);
      final hasScript =
          RegExp(r'<script\b|on[a-z]+\s*=', caseSensitive: false)
              .hasMatch(head);
      final suspiciousExt = group == 'image' ||
          group == 'pdf' ||
          group == 'media' ||
          group == 'archive' ||
          group == 'executable' ||
          group == 'document' && ext != 'txt' && ext != 'md';
      if (suspiciousExt) {
        if (hasScript) {
          collector.add(
            'html_with_script',
            'high',
            'HTML containing script disguised as .$ext',
          );
          collector.add(
            'disguised_executable',
            'high',
            'script-capable HTML in non-HTML file',
          );
        } else {
          collector.add(
            'magic_mismatch',
            'medium',
            'HTML content does not match .$ext extension',
          );
        }
      } else if (group != 'html' && group != 'document') {
        collector.add(
          'magic_mismatch',
          'medium',
          'HTML content does not match .${ext.isEmpty ? 'unknown' : ext}',
        );
      }
    } else if (group.isNotEmpty &&
        !_detectedMatchesGroup(detected, group)) {
      collector.add(
        'magic_mismatch',
        'medium',
        '$detected content does not match .$ext extension',
      );
    }

    if (detected == 'zip') {
      _inspectArchive(collector, bytes, ext);
    }
  }

  return collector.build();
}

/// Scans in-memory download [bytes] downloaded as [filename].
///
/// [maxSafeBytes] controls the oversize warning threshold (default 25 MiB).
/// [maxBytes] is accepted as an alias for callers that prefer that name.
DownloadScanReport scanDownloadBytes(
  String filename,
  List<int> bytes, {
  int maxSafeBytes = 25 * 1024 * 1024,
  int? maxBytes,
}) {
  final threshold = maxBytes ?? maxSafeBytes;
  return _scanBytes(filename, bytes, maxSafeBytes: threshold);
}

/// Synchronous file variant of [scanDownloadFile].
DownloadScanReport scanDownloadFileSync(
  String path, {
  String? filename,
  int maxSafeBytes = 25 * 1024 * 1024,
  int? maxBytes,
}) {
  final data = File(path).readAsBytesSync();
  return scanDownloadBytes(
    filename ?? _basename(path),
    data,
    maxSafeBytes: maxSafeBytes,
    maxBytes: maxBytes,
  );
}

/// Reads [path] and scans the downloaded file.
Future<DownloadScanReport> scanDownloadFile(
  String path, {
  String? filename,
  int maxSafeBytes = 25 * 1024 * 1024,
  int? maxBytes,
}) async {
  final data = await File(path).readAsBytes();
  return scanDownloadBytes(
    filename ?? _basename(path),
    Uint8List.fromList(data),
    maxSafeBytes: maxSafeBytes,
    maxBytes: maxBytes,
  );
}
