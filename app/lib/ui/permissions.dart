import 'dart:convert';

/// Decision state stored for a site permission.
///
/// * [ask] — prompt the user the next time the permission is requested.
/// * [allow] — remember the grant and skip future prompts.
/// * [block] — remember the denial and skip future prompts.
enum PermissionState { ask, allow, block }

extension PermissionStateX on PermissionState {
  /// Persisted wire name (`ask`, `allow`, `block`).
  String get wireName => name;

  /// Short UI label.
  String get label {
    switch (this) {
      case PermissionState.ask:
        return 'Ask';
      case PermissionState.allow:
        return 'Allow';
      case PermissionState.block:
        return 'Block';
    }
  }

  /// Longer UI description.
  String get description {
    switch (this) {
      case PermissionState.ask:
        return 'Ask every time';
      case PermissionState.allow:
        return 'Allowed';
      case PermissionState.block:
        return 'Blocked';
    }
  }

  /// Cycles Ask → Allow → Block → Ask.
  PermissionState get next {
    switch (this) {
      case PermissionState.ask:
        return PermissionState.allow;
      case PermissionState.allow:
        return PermissionState.block;
      case PermissionState.block:
        return PermissionState.ask;
    }
  }
}

const String kPermissionDecisionAllow = 'allow';
const String kPermissionDecisionBlock = 'block';
const String kPermissionDecisionCancel = 'cancel';

/// Permission types understood by the built-in permission UI.
const List<String> kKnownSitePermissions = [
  'notifications',
  'geolocation',
  'camera',
  'microphone',
  'clipboard',
  'popups',
  'autoplay',
];

const Map<String, String> _kPermissionLabels = {
  'notifications': 'Notifications',
  'geolocation': 'Location',
  'camera': 'Camera',
  'microphone': 'Microphone',
  'clipboard': 'Clipboard',
  'popups': 'Pop-ups',
  'autoplay': 'Autoplay',
};

const Map<String, String> _kPermissionDescriptions = {
  'notifications': 'Show notifications from this site.',
  'geolocation': 'Access your approximate location.',
  'camera': 'Use your camera while this site is open.',
  'microphone': 'Use your microphone while this site is open.',
  'clipboard': 'Read from or write to the clipboard.',
  'popups': 'Open pop-up windows from this site.',
  'autoplay': 'Start playing media automatically.',
};

/// Human-readable label for a permission type. Unknown permission strings are
/// preserved (with a light title-casing) instead of being dropped.
String permissionLabel(String permission) {
  final key = permission.trim().toLowerCase();
  final known = _kPermissionLabels[key];
  if (known != null) return known;
  if (key.isEmpty) return '';
  return key
      .split(RegExp(r'[_\-\s]+'))
      .where((part) => part.isNotEmpty)
      .map((part) => '${part[0].toUpperCase()}${part.substring(1)}')
      .join(' ');
}

/// One-line explanation shown in the permission prompt and settings sheet.
String permissionDescription(String permission) {
  final key = permission.trim().toLowerCase();
  return _kPermissionDescriptions[key] ??
      'Allow this site to use ${permissionLabel(key).toLowerCase()}.';
}

/// Returns the [PermissionState] represented by [raw], or `null` if invalid.
PermissionState? parsePermissionState(String? raw) {
  switch (raw?.trim().toLowerCase()) {
    case 'ask':
      return PermissionState.ask;
    case 'allow':
      return PermissionState.allow;
    case 'block':
      return PermissionState.block;
    default:
      return null;
  }
}

/// Normalizes a site origin to `scheme://host[:port]` when possible, stripping
/// paths, queries, fragments and default ports. Non-URL inputs fall back to a
/// trimmed, lower-cased, slash-free string.
String normalizePermissionOrigin(String origin) {
  var raw = origin.trim();
  if (raw.isEmpty) return '';
  final uri = Uri.tryParse(raw);
  if (uri != null && uri.hasScheme && uri.host.isNotEmpty) {
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    final defaultPort = (scheme == 'http' && uri.port == 80) ||
        (scheme == 'https' && uri.port == 443);
    final port = (uri.hasPort && !defaultPort) ? ':${uri.port}' : '';
    return '$scheme://$host$port';
  }
  while (raw.endsWith('/')) {
    raw = raw.substring(0, raw.length - 1);
  }
  return raw.toLowerCase();
}

/// A persisted permission decision for one `(origin, permission)` pair.
class SitePermission {
  final String origin;
  final String permission;
  final PermissionState state;
  final DateTime updatedAt;

  const SitePermission({
    required this.origin,
    required this.permission,
    this.state = PermissionState.ask,
    required this.updatedAt,
  });

  SitePermission copyWith({
    String? origin,
    String? permission,
    PermissionState? state,
    DateTime? updatedAt,
  }) {
    return SitePermission(
      origin: origin ?? this.origin,
      permission: permission ?? this.permission,
      state: state ?? this.state,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'origin': origin,
        'permission': permission,
        'state': state.wireName,
        'updatedAt': updatedAt.toUtc().toIso8601String(),
      };

  factory SitePermission.fromJson(Map<String, dynamic> json) {
    final origin = normalizePermissionOrigin('${json['origin'] ?? ''}');
    final permission = '${json['permission'] ?? ''}'.trim().toLowerCase();
    final state = parsePermissionState('${json['state'] ?? ''}');
    if (origin.isEmpty || permission.isEmpty || state == null) {
      throw const FormatException('Invalid site permission record');
    }
    final rawUpdated = json['updatedAt'];
    DateTime? updated;
    if (rawUpdated is String) {
      updated = DateTime.tryParse(rawUpdated);
    } else if (rawUpdated is num) {
      updated =
          DateTime.fromMillisecondsSinceEpoch(rawUpdated.toInt(), isUtc: true);
    }
    return SitePermission(
      origin: origin,
      permission: permission,
      state: state,
      updatedAt:
          (updated ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true))
              .toUtc(),
    );
  }

  @override
  bool operator ==(Object other) {
    return other is SitePermission &&
        other.origin == origin &&
        other.permission == permission &&
        other.state == state &&
        other.updatedAt == updatedAt;
  }

  @override
  int get hashCode => Object.hash(origin, permission, state, updatedAt);

  @override
  String toString() => 'SitePermission($origin, $permission, ${state.name})';
}

String _permKey(String origin, String permission) => '$origin\u0000$permission';

int _comparePermissions(SitePermission a, SitePermission b) {
  final byOrigin = a.origin.compareTo(b.origin);
  if (byOrigin != 0) return byOrigin;
  final ai = kKnownSitePermissions.indexOf(a.permission);
  final bi = kKnownSitePermissions.indexOf(b.permission);
  if (ai != bi) {
    if (ai == -1) return 1;
    if (bi == -1) return -1;
    return ai.compareTo(bi);
  }
  return a.permission.compareTo(b.permission);
}

List<SitePermission> _sortedPermissions(Iterable<SitePermission> values) {
  final list = values.toList();
  list.sort(_comparePermissions);
  return list;
}

Map<String, SitePermission> _permissionMap(
    Iterable<SitePermission> permissions) {
  final map = <String, SitePermission>{};
  for (final p in permissions) {
    final origin = normalizePermissionOrigin(p.origin);
    final permission = p.permission.trim().toLowerCase();
    if (origin.isEmpty || permission.isEmpty) continue;
    final normalized = origin == p.origin && permission == p.permission
        ? p
        : p.copyWith(origin: origin, permission: permission);
    map[_permKey(origin, permission)] = normalized;
  }
  return map;
}

/// Looks up the saved entry for `(origin, permission)`, or `null` if no entry
/// exists (which is equivalent to Ask).
SitePermission? sitePermissionFor(
  Iterable<SitePermission> permissions,
  String origin,
  String permission,
) {
  final normalizedOrigin = normalizePermissionOrigin(origin);
  final normalizedPermission = permission.trim().toLowerCase();
  if (normalizedOrigin.isEmpty || normalizedPermission.isEmpty) return null;
  for (final p in permissions) {
    if (normalizePermissionOrigin(p.origin) == normalizedOrigin &&
        p.permission.trim().toLowerCase() == normalizedPermission) {
      return p;
    }
  }
  return null;
}

/// Queries the effective permission state. Missing entries default to
/// [PermissionState.ask].
PermissionState querySitePermission(
  Iterable<SitePermission> permissions,
  String origin,
  String permission,
) {
  return sitePermissionFor(permissions, origin, permission)?.state ??
      PermissionState.ask;
}

/// Returns a new list with the `(origin, permission)` entry set to [state].
/// Existing entries for the same site/permission are replaced.
List<SitePermission> setSitePermission(
  Iterable<SitePermission> permissions,
  String origin,
  String permission,
  PermissionState state, {
  DateTime? now,
}) {
  final normalizedOrigin = normalizePermissionOrigin(origin);
  final normalizedPermission = permission.trim().toLowerCase();
  final map = _permissionMap(permissions);
  if (normalizedOrigin.isEmpty || normalizedPermission.isEmpty) {
    return _sortedPermissions(map.values);
  }
  map[_permKey(normalizedOrigin, normalizedPermission)] = SitePermission(
    origin: normalizedOrigin,
    permission: normalizedPermission,
    state: state,
    updatedAt: (now ?? DateTime.now()).toUtc(),
  );
  return _sortedPermissions(map.values);
}

/// Merges [incoming] into [existing]. Incoming entries override matching
/// `(origin, permission)` pairs; unrelated entries are kept.
List<SitePermission> mergeSitePermissions(
  Iterable<SitePermission> existing,
  Iterable<SitePermission> incoming,
) {
  final map = _permissionMap(existing);
  map.addAll(_permissionMap(incoming));
  return _sortedPermissions(map.values);
}

/// Cycles the stored state Ask → Allow → Block → Ask and returns a new list.
List<SitePermission> cycleSitePermission(
  Iterable<SitePermission> permissions,
  String origin,
  String permission, {
  DateTime? now,
}) {
  final current = querySitePermission(permissions, origin, permission);
  return setSitePermission(permissions, origin, permission, current.next,
      now: now);
}

/// Removes all permission entries for [origin].
List<SitePermission> clearOriginPermissions(
  Iterable<SitePermission> permissions,
  String origin,
) {
  final normalizedOrigin = normalizePermissionOrigin(origin);
  return _sortedPermissions(
    permissions
        .where((p) => normalizePermissionOrigin(p.origin) != normalizedOrigin),
  );
}

/// Returns an empty permission list (used by "Clear all").
List<SitePermission> clearAllPermissions() => <SitePermission>[];

/// Distinct origins present in [permissions], in sorted order.
List<String> permissionOrigins(Iterable<SitePermission> permissions) {
  final origins = <String>{
    for (final p in permissions) normalizePermissionOrigin(p.origin)
  }..remove('');
  final list = origins.toList()..sort();
  return list;
}

/// Groups permissions by origin while preserving the sorted entry order.
Map<String, List<SitePermission>> groupPermissionsByOrigin(
  Iterable<SitePermission> permissions,
) {
  final grouped = <String, List<SitePermission>>{};
  for (final p in _sortedPermissions(permissions)) {
    final origin = normalizePermissionOrigin(p.origin);
    if (origin.isEmpty) continue;
    grouped.putIfAbsent(origin, () => <SitePermission>[]).add(p);
  }
  return grouped;
}

/// Filters entries by origin, permission key or human-readable permission label.
List<SitePermission> filterSitePermissions(
  Iterable<SitePermission> permissions,
  String query,
) {
  final q = query.trim().toLowerCase();
  final list = _sortedPermissions(permissions);
  if (q.isEmpty) return list;
  return list.where((p) {
    return p.origin.toLowerCase().contains(q) ||
        p.permission.toLowerCase().contains(q) ||
        permissionLabel(p.permission).toLowerCase().contains(q);
  }).toList();
}

/// Serializes permissions into the JSON list stored in `browser_data.json`.
List<Map<String, dynamic>> sitePermissionsToJson(
    Iterable<SitePermission> permissions) {
  return [for (final p in _sortedPermissions(permissions)) p.toJson()];
}

/// Parses permissions from either an already-decoded JSON list or a JSON
/// string. Malformed entries are skipped.
List<SitePermission> sitePermissionsFromJson(Object? raw) {
  Object? decoded = raw;
  if (raw is String) {
    if (raw.trim().isEmpty) return <SitePermission>[];
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return <SitePermission>[];
    }
  }
  if (decoded is! List) return <SitePermission>[];
  final map = <String, SitePermission>{};
  for (final item in decoded) {
    if (item is! Map) continue;
    try {
      final p = SitePermission.fromJson(Map<String, dynamic>.from(item));
      map[_permKey(p.origin, p.permission)] = p;
    } catch (_) {
      // Ignore corrupt individual records.
    }
  }
  return _sortedPermissions(map.values);
}

/// Encodes permissions as a JSON string.
String encodeSitePermissions(Iterable<SitePermission> permissions) {
  return jsonEncode(sitePermissionsToJson(permissions));
}

/// Decodes permissions from a JSON string, returning an empty list on error.
List<SitePermission> decodeSitePermissions(String raw) {
  return sitePermissionsFromJson(raw);
}
