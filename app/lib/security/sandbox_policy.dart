// OS sandbox profiles and policy engine for the browser shell.
//
// This is a policy/model layer only: it describes least-privilege sandbox
// profiles per platform/process role, serializes them, generates a descriptive
// Linux seccomp/namespace pseudo-profile, and verifies renderer launch
// requests in a pluggable backend. It does NOT spawn processes, install
// seccomp filters, apply namespaces, or create Windows job objects yet.
//
// Key pieces:
//  - [SandboxProfile] / [SandboxCapabilities]: capabilities, namespace/seccomp
//    flags, noNewPrivs, Windows job-object/low-integrity, app-sandbox and
//    isolated-process flags for browser/renderer/gpu roles.
//  - [SandboxPolicy]: restrictive defaults per platform + role, permission
//    gated [SandboxPolicy.effectiveCapabilities], validation/normalization,
//    JSON serialization and descriptive Linux sandbox config/args/script.
//  - [SandboxBackend] / [InMemorySandboxBackend]: pluggable enforcer backend
//    (real OS wiring can implement this later).
//  - [SandboxEnforcer]: verifies launch requests, rejects impossible
//    escalation, applies profiles through the backend, manages expiring
//    origin-scoped permission grants/revocation, and records an audit log.

import 'dart:convert';
import 'dart:io' show Platform;

// ---------------------------------------------------------------------------
// Enums and capability model
// ---------------------------------------------------------------------------

enum SandboxPlatform { linux, android, windows, macos, ios }

enum ProcessRole { browser, renderer, gpu }

enum SandboxCapability {
  network,
  filesystemRead,
  filesystemWrite,
  clipboardRead,
  clipboardWrite,
  media,
  microphone,
  camera,
  geolocation,
  notifications,
  gpu,
  sharedMemory,
}

/// Detects the current host platform for default policy selection.
SandboxPlatform currentSandboxPlatform() {
  if (Platform.isAndroid) return SandboxPlatform.android;
  if (Platform.isIOS) return SandboxPlatform.ios;
  if (Platform.isMacOS) return SandboxPlatform.macos;
  if (Platform.isWindows) return SandboxPlatform.windows;
  return SandboxPlatform.linux;
}

/// Sandbox capabilities for one process. Read/write path lists are meaningful
/// only when the matching boolean is enabled.
class SandboxCapabilities {
  final bool network;
  final bool filesystemRead;
  final List<String> filesystemReadPaths;
  final bool filesystemWrite;
  final List<String> filesystemWritePaths;
  final bool clipboardRead;
  final bool clipboardWrite;
  final bool media;
  final bool microphone;
  final bool camera;
  final bool geolocation;
  final bool notifications;
  final bool gpu;
  final bool sharedMemory;

  SandboxCapabilities({
    this.network = false,
    this.filesystemRead = false,
    List<String> filesystemReadPaths = const [],
    this.filesystemWrite = false,
    List<String> filesystemWritePaths = const [],
    this.clipboardRead = false,
    this.clipboardWrite = false,
    this.media = false,
    this.microphone = false,
    this.camera = false,
    this.geolocation = false,
    this.notifications = false,
    this.gpu = false,
    this.sharedMemory = false,
  })  : filesystemReadPaths =
            List.unmodifiable(filesystemReadPaths),
        filesystemWritePaths =
            List.unmodifiable(filesystemWritePaths);

  /// Coarse clipboard flag (read or write enabled).
  bool get clipboard => clipboardRead || clipboardWrite;

  bool allows(SandboxCapability capability) {
    switch (capability) {
      case SandboxCapability.network:
        return network;
      case SandboxCapability.filesystemRead:
        return filesystemRead;
      case SandboxCapability.filesystemWrite:
        return filesystemWrite;
      case SandboxCapability.clipboardRead:
        return clipboardRead;
      case SandboxCapability.clipboardWrite:
        return clipboardWrite;
      case SandboxCapability.media:
        return media;
      case SandboxCapability.microphone:
        return microphone;
      case SandboxCapability.camera:
        return camera;
      case SandboxCapability.geolocation:
        return geolocation;
      case SandboxCapability.notifications:
        return notifications;
      case SandboxCapability.gpu:
        return gpu;
      case SandboxCapability.sharedMemory:
        return sharedMemory;
    }
  }

  Set<SandboxCapability> get enabled => {
        for (final capability in SandboxCapability.values)
          if (allows(capability)) capability,
      };

  SandboxCapabilities copyWith({
    bool? network,
    bool? filesystemRead,
    List<String>? filesystemReadPaths,
    bool? filesystemWrite,
    List<String>? filesystemWritePaths,
    bool? clipboardRead,
    bool? clipboardWrite,
    bool? media,
    bool? microphone,
    bool? camera,
    bool? geolocation,
    bool? notifications,
    bool? gpu,
    bool? sharedMemory,
  }) {
    return SandboxCapabilities(
      network: network ?? this.network,
      filesystemRead: filesystemRead ?? this.filesystemRead,
      filesystemReadPaths: filesystemReadPaths ?? this.filesystemReadPaths,
      filesystemWrite: filesystemWrite ?? this.filesystemWrite,
      filesystemWritePaths:
          filesystemWritePaths ?? this.filesystemWritePaths,
      clipboardRead: clipboardRead ?? this.clipboardRead,
      clipboardWrite: clipboardWrite ?? this.clipboardWrite,
      media: media ?? this.media,
      microphone: microphone ?? this.microphone,
      camera: camera ?? this.camera,
      geolocation: geolocation ?? this.geolocation,
      notifications: notifications ?? this.notifications,
      gpu: gpu ?? this.gpu,
      sharedMemory: sharedMemory ?? this.sharedMemory,
    );
  }

  /// Canonicalizes paths and drops path lists for disabled capabilities.
  SandboxCapabilities normalized({required SandboxPlatform platform}) {
    final reads = filesystemRead
        ? _canonicalPaths(filesystemReadPaths, platform)
        : const <String>[];
    final writes = filesystemWrite
        ? _canonicalPaths(filesystemWritePaths, platform)
        : const <String>[];
    return copyWith(
      filesystemReadPaths: reads,
      filesystemWritePaths: writes,
    );
  }

  Map<String, dynamic> toJson() => {
        'network': network,
        'filesystemRead': filesystemRead,
        'filesystemReadPaths': filesystemReadPaths,
        'filesystemWrite': filesystemWrite,
        'filesystemWritePaths': filesystemWritePaths,
        'clipboard': clipboard,
        'clipboardRead': clipboardRead,
        'clipboardWrite': clipboardWrite,
        'media': media,
        'microphone': microphone,
        'camera': camera,
        'geolocation': geolocation,
        'notifications': notifications,
        'gpu': gpu,
        'sharedMemory': sharedMemory,
      };

  factory SandboxCapabilities.fromJson(
    Map<String, dynamic> json, {
    SandboxPlatform platform = SandboxPlatform.linux,
  }) {
    final rawRead = _stringList(json['filesystemReadPaths']);
    final rawWrite = _stringList(json['filesystemWritePaths']);
    return SandboxCapabilities(
      network: _asBool(json['network']),
      filesystemRead: _asBool(json['filesystemRead']),
      filesystemReadPaths: rawRead,
      filesystemWrite: _asBool(json['filesystemWrite']),
      filesystemWritePaths: rawWrite,
      clipboardRead: json.containsKey('clipboardRead')
          ? _asBool(json['clipboardRead'])
          : _asBool(json['clipboard']),
      clipboardWrite: json.containsKey('clipboardWrite')
          ? _asBool(json['clipboardWrite'])
          : _asBool(json['clipboard']),
      media: _asBool(json['media']),
      microphone: _asBool(json['microphone']),
      camera: _asBool(json['camera']),
      geolocation: _asBool(json['geolocation']),
      notifications: _asBool(json['notifications']),
      gpu: _asBool(json['gpu']),
      sharedMemory: _asBool(json['sharedMemory']),
    ).normalized(platform: platform);
  }

  @override
  bool operator ==(Object other) {
    return other is SandboxCapabilities &&
        other.network == network &&
        other.filesystemRead == filesystemRead &&
        _listEquals(other.filesystemReadPaths, filesystemReadPaths) &&
        other.filesystemWrite == filesystemWrite &&
        _listEquals(other.filesystemWritePaths, filesystemWritePaths) &&
        other.clipboardRead == clipboardRead &&
        other.clipboardWrite == clipboardWrite &&
        other.media == media &&
        other.microphone == microphone &&
        other.camera == camera &&
        other.geolocation == geolocation &&
        other.notifications == notifications &&
        other.gpu == gpu &&
        other.sharedMemory == sharedMemory;
  }

  @override
  int get hashCode => Object.hash(
        network,
        filesystemRead,
        Object.hashAll(filesystemReadPaths),
        filesystemWrite,
        Object.hashAll(filesystemWritePaths),
        clipboardRead,
        clipboardWrite,
        media,
        microphone,
        camera,
        geolocation,
        notifications,
        gpu,
        sharedMemory,
      );

  @override
  String toString() =>
      'SandboxCapabilities(enabled: ${enabled.map((c) => c.name).join(',')})';
}

// Capabilities that may be enabled by a runtime user permission grant. OS
// filesystem/network/gpu capabilities can never be escalated by a website
// permission.
const Set<SandboxCapability> _siteGrantableCapabilities = {
  SandboxCapability.camera,
  SandboxCapability.microphone,
  SandboxCapability.geolocation,
  SandboxCapability.notifications,
  SandboxCapability.clipboardRead,
  SandboxCapability.clipboardWrite,
  SandboxCapability.media,
  SandboxCapability.sharedMemory,
};

const List<String> _sensitiveWriteRoots = [
  '/etc',
  '/usr',
  '/bin',
  '/sbin',
  '/lib',
  '/lib64',
  '/boot',
  '/dev',
  '/proc',
  '/sys',
  '/system',
  '/vendor',
  '/private/etc',
  '/library',
  '/applications',
  'c:/windows',
  'c:/program files',
  'c:/program files (x86)',
];

// ---------------------------------------------------------------------------
// Profile
// ---------------------------------------------------------------------------

/// Target OS sandbox profile for one platform and process role.
class SandboxProfile {
  final SandboxPlatform platform;
  final ProcessRole role;
  final SandboxCapabilities capabilities;

  /// Capabilities that may be enabled by a site permission grant (never
  /// expands filesystem/network/gpu access).
  final Set<SandboxCapability> grantableCapabilities;

  /// Renderer network/fs-write requests are performed by the browser broker.
  final bool networkViaBroker;
  final bool filesystemWriteViaBroker;

  // Linux / Android kernel sandbox flags.
  final bool userNamespace;
  final bool networkNamespace;
  final bool mountNamespace;
  final bool pidNamespace;
  final bool ipcNamespace;
  final bool utsNamespace;
  final bool cgroupNamespace;
  final bool seccomp;
  final bool noNewPrivs;
  final bool dropAllCapabilities;

  // Windows sandbox flags.
  final bool jobObject;
  final bool lowIntegrity;
  final bool appContainer;

  // macOS / iOS seatbelt-style app sandbox.
  final bool appSandbox;

  // Android isolatedProcess.
  final bool isolatedProcess;

  final String? seccompProfile;
  final String? description;

  SandboxProfile({
    required this.platform,
    required this.role,
    SandboxCapabilities? capabilities,
    Set<SandboxCapability> grantableCapabilities = const {},
    this.networkViaBroker = false,
    this.filesystemWriteViaBroker = false,
    this.userNamespace = false,
    this.networkNamespace = false,
    this.mountNamespace = false,
    this.pidNamespace = false,
    this.ipcNamespace = false,
    this.utsNamespace = false,
    this.cgroupNamespace = false,
    this.seccomp = false,
    this.noNewPrivs = false,
    this.dropAllCapabilities = false,
    this.jobObject = false,
    this.lowIntegrity = false,
    this.appContainer = false,
    this.appSandbox = false,
    this.isolatedProcess = false,
    this.seccompProfile,
    this.description,
  })  : capabilities = capabilities ?? SandboxCapabilities(),
        grantableCapabilities = Set.unmodifiable(grantableCapabilities);

  bool get useSeccomp => seccomp;
  bool get useNamespaces =>
      userNamespace ||
      networkNamespace ||
      mountNamespace ||
      pidNamespace ||
      ipcNamespace ||
      utsNamespace ||
      cgroupNamespace;
  bool get clipboard => capabilities.clipboard;

  /// Enabled namespace names in a stable order.
  List<String> get namespaceNames => [
        if (userNamespace) 'user',
        if (networkNamespace) 'network',
        if (mountNamespace) 'mount',
        if (pidNamespace) 'pid',
        if (ipcNamespace) 'ipc',
        if (utsNamespace) 'uts',
        if (cgroupNamespace) 'cgroup',
      ];

  /// Applies runtime permission grants to the profile's base capabilities.
  ///
  /// Grants can only enable capabilities listed in [grantableCapabilities];
  /// they can never enable network, filesystem or GPU access. Unknown
  /// permission strings are ignored.
  SandboxCapabilities effectiveCapabilities(
    Iterable<String> grantedPermissions,
  ) {
    var caps = capabilities.normalized(platform: platform);
    final grants = grantedPermissions
        .map(_normalizeGrantToken)
        .where((g) => g.isNotEmpty)
        .toSet();
    bool canGrant(SandboxCapability capability) =>
        grantableCapabilities.contains(capability);

    if (canGrant(SandboxCapability.camera) && grants.contains('camera')) {
      caps = caps.copyWith(camera: true);
    }
    if (canGrant(SandboxCapability.microphone) &&
        grants.contains('microphone')) {
      caps = caps.copyWith(microphone: true);
    }
    if (canGrant(SandboxCapability.geolocation) &&
        grants.contains('geolocation')) {
      caps = caps.copyWith(geolocation: true);
    }
    if (canGrant(SandboxCapability.notifications) &&
        grants.contains('notifications')) {
      caps = caps.copyWith(notifications: true);
    }
    if (canGrant(SandboxCapability.media) &&
        (grants.contains('media') || grants.contains('autoplay'))) {
      caps = caps.copyWith(media: true);
    }
    final clipboardAll = grants.contains('clipboard');
    if (canGrant(SandboxCapability.clipboardRead) &&
        (clipboardAll || grants.contains('clipboardread'))) {
      caps = caps.copyWith(clipboardRead: true);
    }
    if (canGrant(SandboxCapability.clipboardWrite) &&
        (clipboardAll || grants.contains('clipboardwrite'))) {
      caps = caps.copyWith(clipboardWrite: true);
    }
    if (canGrant(SandboxCapability.sharedMemory) &&
        (grants.contains('sharedmemory') ||
            grants.contains('crossoriginisolated'))) {
      caps = caps.copyWith(sharedMemory: true);
    }
    return caps;
  }

  /// Whether [capability] is allowed in this profile, optionally with
  /// [grantedPermissions] enabling permission-gated capabilities.
  bool allows(
    SandboxCapability capability, {
    Iterable<String> grantedPermissions = const [],
  }) =>
      effectiveCapabilities(grantedPermissions).allows(capability);

  /// Returns a copy with paths canonicalized and platform-inapplicable flags
  /// cleared. Never adds capabilities.
  SandboxProfile normalized() {
    final linuxFamily =
        platform == SandboxPlatform.linux || platform == SandboxPlatform.android;
    final isWindows = platform == SandboxPlatform.windows;
    final isApple =
        platform == SandboxPlatform.macos || platform == SandboxPlatform.ios;
    final grantable = grantableCapabilities
        .where(_siteGrantableCapabilities.contains)
        .toSet();
    return SandboxProfile(
      platform: platform,
      role: role,
      capabilities: capabilities.normalized(platform: platform),
      grantableCapabilities: grantable,
      networkViaBroker: networkViaBroker,
      filesystemWriteViaBroker: filesystemWriteViaBroker,
      userNamespace: linuxFamily && userNamespace,
      networkNamespace: linuxFamily && networkNamespace,
      mountNamespace: linuxFamily && mountNamespace,
      pidNamespace: linuxFamily && pidNamespace,
      ipcNamespace: linuxFamily && ipcNamespace,
      utsNamespace: linuxFamily && utsNamespace,
      cgroupNamespace:
          platform == SandboxPlatform.linux && cgroupNamespace,
      seccomp: linuxFamily && seccomp,
      noNewPrivs: linuxFamily && noNewPrivs,
      dropAllCapabilities: linuxFamily && dropAllCapabilities,
      jobObject: isWindows && jobObject,
      lowIntegrity: isWindows && lowIntegrity,
      appContainer: isWindows && appContainer,
      appSandbox: isApple && appSandbox,
      isolatedProcess: platform == SandboxPlatform.android && isolatedProcess,
      seccompProfile: seccompProfile,
      description: description,
    );
  }

  bool get isValid => validate().isEmpty;

  /// Validates path safety, grantable escalation and least-privilege flags.
  List<String> validate() {
    final errors = <String>[];
    errors.addAll(_pathIssues('filesystemReadPaths',
        capabilities.filesystemReadPaths, platform));
    errors.addAll(_pathIssues('filesystemWritePaths',
        capabilities.filesystemWritePaths, platform));
    if (!capabilities.filesystemRead &&
        capabilities.filesystemReadPaths.isNotEmpty) {
      errors.add('filesystemReadPaths set while filesystemRead is disabled');
    }
    if (!capabilities.filesystemWrite &&
        capabilities.filesystemWritePaths.isNotEmpty) {
      errors.add('filesystemWritePaths set while filesystemWrite is disabled');
    }
    if (capabilities.filesystemWrite) {
      final writes = _canonicalPaths(
        capabilities.filesystemWritePaths,
        platform,
      );
      if (writes.isEmpty) {
        errors.add('filesystemWrite enabled without any valid write paths');
      }
      for (final writePath in writes) {
        if (_isSensitiveWritePath(writePath)) {
          errors.add('sensitive filesystem write path: $writePath');
        }
      }
    }
    for (final capability in grantableCapabilities) {
      if (!_siteGrantableCapabilities.contains(capability)) {
        errors.add(
          'capability ${capability.name} cannot be granted by a site permission',
        );
      }
    }
    final linuxFamily =
        platform == SandboxPlatform.linux || platform == SandboxPlatform.android;
    final isWindows = platform == SandboxPlatform.windows;
    final isApple =
        platform == SandboxPlatform.macos || platform == SandboxPlatform.ios;

    if (!linuxFamily && (seccomp || noNewPrivs || useNamespaces)) {
      errors.add('Linux/Android sandbox flags set on ${platform.name}');
    }
    if (platform != SandboxPlatform.linux && cgroupNamespace) {
      errors.add('cgroupNamespace is only supported on linux');
    }
    if (platform != SandboxPlatform.android && isolatedProcess) {
      errors.add('isolatedProcess is only supported on android');
    }
    if (!isWindows && (jobObject || lowIntegrity || appContainer)) {
      errors.add('Windows sandbox flags set on ${platform.name}');
    }
    if (!isApple && appSandbox) {
      errors.add('appSandbox is only supported on macos/ios');
    }
    if (role == ProcessRole.renderer) {
      if (capabilities.network) {
        errors.add(
          'renderer direct network access is forbidden; '
          'use networkViaBroker instead',
        );
      }
      if (linuxFamily) {
        if (!seccomp) errors.add('renderer requires seccomp on ${platform.name}');
        if (!noNewPrivs) {
          errors.add('renderer requires noNewPrivs on ${platform.name}');
        }
        if (!dropAllCapabilities) {
          errors.add(
            'renderer must drop all capabilities on ${platform.name}',
          );
        }
      }
      if (platform == SandboxPlatform.linux &&
          (!mountNamespace || !pidNamespace)) {
        errors.add('renderer requires mount and pid namespaces on linux');
      }
      if (platform == SandboxPlatform.windows && !jobObject) {
        errors.add('renderer requires a Windows job object');
      }
      if (isApple && !appSandbox) {
        errors.add('renderer requires app sandbox on ${platform.name}');
      }
      if (platform == SandboxPlatform.android && !isolatedProcess) {
        errors.add('renderer requires isolatedProcess on android');
      }
      if (capabilities.gpu) {
        errors.add('renderer must use the GPU process instead of direct gpu');
      }
      for (final capability in const [
        SandboxCapability.camera,
        SandboxCapability.microphone,
        SandboxCapability.geolocation,
        SandboxCapability.notifications,
        SandboxCapability.clipboardRead,
        SandboxCapability.clipboardWrite,
        SandboxCapability.media,
        SandboxCapability.sharedMemory,
      ]) {
        if (capabilities.allows(capability)) {
          errors.add(
            'renderer ${capability.name} must be permission-gated via '
            'grantableCapabilities, not enabled in the base profile',
          );
        }
      }
    }
    return errors;
  }

  Map<String, dynamic> toJson() => {
        'platform': platform.name,
        'role': role.name,
        'capabilities': capabilities.toJson(),
        'grantableCapabilities': (grantableCapabilities
                .map((c) => c.name)
                .toList()
              ..sort()),
        'networkViaBroker': networkViaBroker,
        'filesystemWriteViaBroker': filesystemWriteViaBroker,
        'namespaces': {
          'user': userNamespace,
          'network': networkNamespace,
          'mount': mountNamespace,
          'pid': pidNamespace,
          'ipc': ipcNamespace,
          'uts': utsNamespace,
          'cgroup': cgroupNamespace,
        },
        'seccomp': seccomp,
        'noNewPrivs': noNewPrivs,
        'dropAllCapabilities': dropAllCapabilities,
        'jobObject': jobObject,
        'lowIntegrity': lowIntegrity,
        'appContainer': appContainer,
        'appSandbox': appSandbox,
        'isolatedProcess': isolatedProcess,
        if (seccompProfile != null) 'seccompProfile': seccompProfile,
        if (description != null) 'description': description,
      };

  factory SandboxProfile.fromJson(Map<String, dynamic> json) {
    final platform = _parseEnum(
      SandboxPlatform.values,
      json['platform'],
      'platform',
    );
    final role = _parseEnum(ProcessRole.values, json['role'], 'role');
    final ns = json['namespaces'];
    final nsMap = ns is Map ? ns : const <String, dynamic>{};
    final capsRaw = json['capabilities'];
    final capsMap = capsRaw is Map
        ? Map<String, dynamic>.from(capsRaw)
        : const <String, dynamic>{};
    final grantable = <SandboxCapability>{};
    for (final name in _stringList(json['grantableCapabilities'])) {
      final parsed = _tryParseEnum(SandboxCapability.values, name);
      if (parsed != null) grantable.add(parsed);
    }
    return SandboxProfile(
      platform: platform,
      role: role,
      capabilities: SandboxCapabilities.fromJson(capsMap, platform: platform),
      grantableCapabilities: grantable,
      networkViaBroker: _asBool(json['networkViaBroker']),
      filesystemWriteViaBroker: _asBool(json['filesystemWriteViaBroker']),
      userNamespace: _asBool(nsMap['user']),
      networkNamespace: _asBool(nsMap['network']),
      mountNamespace: _asBool(nsMap['mount']),
      pidNamespace: _asBool(nsMap['pid']),
      ipcNamespace: _asBool(nsMap['ipc']),
      utsNamespace: _asBool(nsMap['uts']),
      cgroupNamespace: _asBool(nsMap['cgroup']),
      seccomp: _asBool(json['seccomp']),
      noNewPrivs: _asBool(json['noNewPrivs']),
      dropAllCapabilities: _asBool(json['dropAllCapabilities']),
      jobObject: _asBool(json['jobObject']),
      lowIntegrity: _asBool(json['lowIntegrity']),
      appContainer: _asBool(json['appContainer']),
      appSandbox: _asBool(json['appSandbox']),
      isolatedProcess: _asBool(json['isolatedProcess']),
      seccompProfile: json['seccompProfile'] is String
          ? json['seccompProfile'] as String
          : null,
      description:
          json['description'] is String ? json['description'] as String : null,
    );
  }

  @override
  String toString() =>
      'SandboxProfile(${platform.name}/${role.name}, '
      'caps=${capabilities.enabled.map((c) => c.name).join(',')})';
}

// ---------------------------------------------------------------------------
// Policy
// ---------------------------------------------------------------------------

/// Collection of sandbox profiles for one platform.
class SandboxPolicy {
  final SandboxPlatform platform;
  final Map<ProcessRole, SandboxProfile> profiles;

  SandboxPolicy({
    required this.platform,
    required Map<ProcessRole, SandboxProfile> profiles,
  }) : profiles = Map.unmodifiable(profiles);

  /// Restrictive default profiles for each platform and process role.
  factory SandboxPolicy.defaults(SandboxPlatform platform) {
    final map = <ProcessRole, SandboxProfile>{};
    for (final role in ProcessRole.values) {
      map[role] = _defaultProfile(platform, role);
    }
    return SandboxPolicy(platform: platform, profiles: map).normalized();
  }

  /// Alias for [SandboxPolicy.defaults].
  factory SandboxPolicy.forPlatform(SandboxPlatform platform) =>
      SandboxPolicy.defaults(platform);

  /// Defaults for the current host platform.
  factory SandboxPolicy.current() =>
      SandboxPolicy.defaults(currentSandboxPlatform());

  SandboxProfile profileFor(ProcessRole role) {
    final profile = profiles[role];
    if (profile == null) {
      throw StateError('No sandbox profile for role ${role.name}');
    }
    return profile;
  }

  SandboxProfile? maybeProfileFor(ProcessRole role) => profiles[role];

  /// Applies runtime permission grants to the profile for [role].
  SandboxCapabilities effectiveCapabilities(
    ProcessRole role,
    Iterable<String> grantedPermissions,
  ) =>
      profileFor(role).effectiveCapabilities(grantedPermissions);

  /// Whether [capability] is allowed for [role], given optional grants.
  bool allows(
    ProcessRole role,
    SandboxCapability capability, {
    Iterable<String> grantedPermissions = const [],
  }) =>
      profileFor(role).allows(
        capability,
        grantedPermissions: grantedPermissions,
      );

  bool get networkViaBroker =>
      profiles.values.any((p) => p.networkViaBroker);

  bool allowsNetworkViaBroker(ProcessRole role) =>
      profileFor(role).networkViaBroker;

  bool allowsFilesystemWriteViaBroker(ProcessRole role) =>
      profileFor(role).filesystemWriteViaBroker;

  /// Returns a copy with every profile normalized.
  SandboxPolicy normalized() => SandboxPolicy(
        platform: platform,
        profiles: {
          for (final entry in profiles.entries)
            entry.key: entry.value.normalized(),
        },
      );

  List<String> validate() {
    final errors = <String>[];
    for (final entry in profiles.entries) {
      final prefix = '${entry.key.name}: ';
      if (entry.value.platform != platform) {
        errors.add(
          '$prefix profile platform ${entry.value.platform.name} does not '
          'match policy platform ${platform.name}',
        );
      }
      if (entry.value.role != entry.key) {
        errors.add(
          '$prefix profile role ${entry.value.role.name} does not match '
          'role key ${entry.key.name}',
        );
      }
      for (final error in entry.value.validate()) {
        errors.add('$prefix$error');
      }
    }
    return errors;
  }

  bool get isValid => validate().isEmpty;

  Map<String, dynamic> toJson() => {
        'platform': platform.name,
        'profiles': {
          for (final entry in profiles.entries)
            entry.key.name: entry.value.toJson(),
        },
      };

  factory SandboxPolicy.fromJson(Map<String, dynamic> json) {
    final platform = _parseEnum(
      SandboxPlatform.values,
      json['platform'],
      'platform',
    );
    final rawProfiles = json['profiles'];
    final profiles = <ProcessRole, SandboxProfile>{};
    if (rawProfiles is Map) {
      for (final entry in rawProfiles.entries) {
        final role = _tryParseEnum(ProcessRole.values, '${entry.key}');
        if (role == null || entry.value is! Map) continue;
        profiles[role] = SandboxProfile.fromJson(
          Map<String, dynamic>.from(entry.value as Map),
        );
      }
    }
    return SandboxPolicy(platform: platform, profiles: profiles);
  }

  /// Descriptive seccomp + namespace pseudo-profile for [role]. This is data
  /// for a future sandbox launcher (or documentation/tests); it is never
  /// installed by this module.
  Map<String, dynamic> linuxSeccompNamespaceConfig(ProcessRole role) {
    final profile = profileFor(role);
    final allowed = _allowedSyscallsFor(role, profile);
    final denied = _deniedSyscallsFor(role);
    return {
      'kind': 'pseudo-sandbox-profile',
      'descriptiveOnly': true,
      'profile': 'rust_browser_${profile.platform.name}_${role.name}',
      'platform': profile.platform.name,
      'role': role.name,
      'applicableToLinux': profile.platform == SandboxPlatform.linux ||
          profile.platform == SandboxPlatform.android,
      'noNewPrivs': profile.noNewPrivs,
      'seccomp': {
        'enabled': profile.seccomp,
        'defaultAction': 'SCMP_ACT_ERRNO',
        'defaultErrnoRet': 'EPERM',
        'architectures': ['SCMP_ARCH_X86_64', 'SCMP_ARCH_AARCH64'],
        'syscalls': [
          {'names': allowed, 'action': 'SCMP_ACT_ALLOW'},
          {'names': denied, 'action': 'SCMP_ACT_ERRNO'},
        ],
      },
      'namespaces': profile.namespaceNames,
      'namespaceFlags': {
        'user': profile.userNamespace,
        'network': profile.networkNamespace,
        'mount': profile.mountNamespace,
        'pid': profile.pidNamespace,
        'ipc': profile.ipcNamespace,
        'uts': profile.utsNamespace,
        'cgroup': profile.cgroupNamespace,
      },
      'capabilities': profile.dropAllCapabilities
          ? {
              'bounding': <String>[],
              'effective': <String>[],
              'permitted': <String>[],
              'inheritable': <String>[],
              'ambient': <String>[],
            }
          : {'dropAll': false},
      'filesystem': {
        'readOnlyPaths': profile.capabilities.filesystemRead
            ? profile.capabilities.filesystemReadPaths
            : <String>[],
        'writePaths': profile.capabilities.filesystemWrite
            ? profile.capabilities.filesystemWritePaths
            : <String>[],
        'writeViaBroker': profile.filesystemWriteViaBroker,
      },
      'network': {
        'direct': profile.capabilities.network,
        'viaBroker': profile.networkViaBroker,
      },
      'platformFlags': {
        'jobObject': profile.jobObject,
        'lowIntegrity': profile.lowIntegrity,
        'appContainer': profile.appContainer,
        'appSandbox': profile.appSandbox,
        'isolatedProcess': profile.isolatedProcess,
      },
    };
  }

  /// Descriptive launcher arguments for [role] (bubblewrap-like spelling).
  /// These are not executed by this module.
  List<String> linuxSandboxArgs(
    ProcessRole role, {
    String executable = 'rust_browser_engine',
  }) {
    final profile = profileFor(role);
    final args = <String>[];
    args.add('--role=${role.name}');
    args.add('--sandbox-profile=${profile.platform.name}-${role.name}');
    if (profile.noNewPrivs) args.add('--no-new-privs');
    if (profile.dropAllCapabilities) args.add('--drop-all-capabilities');
    if (profile.seccomp) {
      args.add(
        '--seccomp-profile=${profile.seccompProfile ?? 'rust_browser_${role.name}'}',
      );
    }
    if (profile.userNamespace) args.add('--unshare-user');
    if (profile.networkNamespace) args.add('--unshare-net');
    if (profile.mountNamespace) args.add('--unshare-mount');
    if (profile.pidNamespace) args.add('--unshare-pid');
    if (profile.ipcNamespace) args.add('--unshare-ipc');
    if (profile.utsNamespace) args.add('--unshare-uts');
    if (profile.cgroupNamespace) args.add('--unshare-cgroup');
    if (profile.networkViaBroker) args.add('--network-via-broker');
    if (profile.filesystemWriteViaBroker) {
      args.add('--filesystem-write-via-broker');
    }
    if (profile.capabilities.filesystemRead) {
      for (final path in profile.capabilities.filesystemReadPaths) {
        args.addAll(['--ro-bind', path, path]);
      }
    }
    if (profile.capabilities.filesystemWrite) {
      for (final path in profile.capabilities.filesystemWritePaths) {
        args.addAll(['--bind', path, path]);
      }
    }
    args.addAll(['--die-with-parent', '--', executable, '--type=${role.name}']);
    return args;
  }

  /// Descriptive pseudo-script showing how a future launcher would invoke the
  /// engine under this profile. It is for documentation/tests only and is
  /// never executed by the shell.
  String linuxSandboxScript(
    ProcessRole role, {
    String executable = 'rust_browser_engine',
  }) {
    final profile = profileFor(role);
    final args = linuxSandboxArgs(role, executable: executable);
    final buffer = StringBuffer()
      ..writeln('#!/bin/sh')
      ..writeln(
        '# DESCRIPTIVE PSEUDO-PROFILE ONLY: generated by SandboxPolicy; '
        'this module never executes it.',
      )
      ..writeln(
        '# platform=${profile.platform.name} role=${role.name} '
        'seccomp=${profile.seccomp} noNewPrivs=${profile.noNewPrivs}',
      )
      ..writeln('set -eu')
      ..writeln('exec bwrap \\');
    for (var i = 0; i < args.length; i++) {
      final suffix = i == args.length - 1 ? '' : ' \\';
      buffer.writeln('  ${_shellQuote(args[i])}$suffix');
    }
    return buffer.toString();
  }

  String linuxSandboxScriptJson(
    ProcessRole role, {
    String executable = 'rust_browser_engine',
  }) =>
      jsonEncode({
        'config': linuxSeccompNamespaceConfig(role),
        'args': linuxSandboxArgs(role, executable: executable),
        'script': linuxSandboxScript(role, executable: executable),
      });

  @override
  String toString() =>
      'SandboxPolicy(${platform.name}, roles: ${profiles.keys.map((r) => r.name).join(',')})';
}

// ---------------------------------------------------------------------------
// Platform/role default profiles
// ---------------------------------------------------------------------------

SandboxProfile _defaultProfile(SandboxPlatform platform, ProcessRole role) {
  switch (role) {
    case ProcessRole.renderer:
      return _defaultRendererProfile(platform);
    case ProcessRole.browser:
      return _defaultBrowserProfile(platform);
    case ProcessRole.gpu:
      return _defaultGpuProfile(platform);
  }
}

const Set<SandboxCapability> _rendererGrantable = {
  SandboxCapability.camera,
  SandboxCapability.microphone,
  SandboxCapability.geolocation,
  SandboxCapability.notifications,
  SandboxCapability.clipboardRead,
  SandboxCapability.clipboardWrite,
  SandboxCapability.media,
  SandboxCapability.sharedMemory,
};

SandboxProfile _defaultRendererProfile(SandboxPlatform platform) {
  switch (platform) {
    case SandboxPlatform.linux:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.renderer,
        capabilities: SandboxCapabilities(
          filesystemRead: true,
          filesystemReadPaths: const [
            '/usr/share/fonts',
            '/etc/fonts',
            '/usr/lib',
            '/lib',
            '/etc/ld.so.cache',
          ],
        ),
        grantableCapabilities: _rendererGrantable,
        networkViaBroker: true,
        filesystemWriteViaBroker: true,
        userNamespace: true,
        networkNamespace: true,
        mountNamespace: true,
        pidNamespace: true,
        ipcNamespace: true,
        utsNamespace: true,
        cgroupNamespace: true,
        seccomp: true,
        noNewPrivs: true,
        dropAllCapabilities: true,
        seccompProfile: 'rust_browser_renderer',
        description: 'Linux renderer: namespaces + seccomp, broker I/O only',
      );
    case SandboxPlatform.android:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.renderer,
        capabilities: SandboxCapabilities(
          filesystemRead: true,
          filesystemReadPaths: const [
            '/system/fonts',
            '/system/lib64',
            '/product/fonts',
          ],
        ),
        grantableCapabilities: _rendererGrantable,
        networkViaBroker: true,
        filesystemWriteViaBroker: true,
        mountNamespace: true,
        ipcNamespace: true,
        utsNamespace: true,
        seccomp: true,
        noNewPrivs: true,
        dropAllCapabilities: true,
        isolatedProcess: true,
        seccompProfile: 'rust_browser_renderer',
        description: 'Android renderer: isolatedProcess + seccomp, broker I/O',
      );
    case SandboxPlatform.windows:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.renderer,
        capabilities: SandboxCapabilities(
          filesystemRead: true,
          filesystemReadPaths: const [
            'C:/Windows/Fonts',
            'C:/Program Files/RustBrowser/resources',
          ],
        ),
        grantableCapabilities: _rendererGrantable,
        networkViaBroker: true,
        filesystemWriteViaBroker: true,
        jobObject: true,
        lowIntegrity: true,
        appContainer: true,
        description: 'Windows renderer: job object + low integrity/app container',
      );
    case SandboxPlatform.macos:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.renderer,
        capabilities: SandboxCapabilities(
          filesystemRead: true,
          filesystemReadPaths: const [
            '/System/Library/Fonts',
            '/Library/Fonts',
            '/Applications/RustBrowser.app/Contents/Resources',
          ],
        ),
        grantableCapabilities: _rendererGrantable,
        networkViaBroker: true,
        filesystemWriteViaBroker: true,
        appSandbox: true,
        description: 'macOS renderer: seatbelt-style app sandbox, broker I/O',
      );
    case SandboxPlatform.ios:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.renderer,
        capabilities: SandboxCapabilities(
          filesystemRead: true,
          filesystemReadPaths: const [
            '/System/Library/Fonts',
            '/private/var/containers/Bundle/Application/RustBrowser.app',
          ],
        ),
        grantableCapabilities: _rendererGrantable,
        networkViaBroker: true,
        filesystemWriteViaBroker: true,
        appSandbox: true,
        description: 'iOS renderer: app sandbox, broker I/O',
      );
  }
}

SandboxProfile _defaultBrowserProfile(SandboxPlatform platform) {
  switch (platform) {
    case SandboxPlatform.linux:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.browser,
        capabilities: SandboxCapabilities(
          network: true,
          filesystemRead: true,
          filesystemReadPaths: const [
            '/etc/fonts',
            '/etc/ssl/certs',
            '/usr/share/fonts',
            '/tmp',
            '/var/tmp',
          ],
          filesystemWrite: true,
          filesystemWritePaths: const ['/tmp', '/var/tmp'],
          clipboardRead: true,
          clipboardWrite: true,
          media: true,
          notifications: true,
          gpu: true,
          sharedMemory: true,
        ),
        grantableCapabilities: const {
          SandboxCapability.camera,
          SandboxCapability.microphone,
          SandboxCapability.geolocation,
        },
        ipcNamespace: true,
        utsNamespace: true,
        seccomp: true,
        dropAllCapabilities: true,
        seccompProfile: 'rust_browser_browser',
        description: 'Linux browser: broker/network/clipboard, seccomp + IPC ns',
      );
    case SandboxPlatform.android:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.browser,
        capabilities: SandboxCapabilities(
          network: true,
          filesystemRead: true,
          filesystemReadPaths: const [
            '/system/fonts',
            '/system/etc/security/cacerts',
            '/data/local/tmp',
          ],
          filesystemWrite: true,
          filesystemWritePaths: const ['/data/local/tmp/rust_browser'],
          clipboardRead: true,
          clipboardWrite: true,
          media: true,
          notifications: true,
          gpu: true,
          sharedMemory: true,
        ),
        grantableCapabilities: const {
          SandboxCapability.camera,
          SandboxCapability.microphone,
          SandboxCapability.geolocation,
        },
        seccomp: true,
        description: 'Android browser: app sandbox + seccomp',
      );
    case SandboxPlatform.windows:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.browser,
        capabilities: SandboxCapabilities(
          network: true,
          filesystemRead: true,
          filesystemReadPaths: const [
            'C:/Windows/Fonts',
            'C:/ProgramData/RustBrowser',
            'C:/Users/Public/RustBrowser',
          ],
          filesystemWrite: true,
          filesystemWritePaths: const [
            'C:/ProgramData/RustBrowser',
            'C:/Users/Public/RustBrowser',
          ],
          clipboardRead: true,
          clipboardWrite: true,
          media: true,
          notifications: true,
          gpu: true,
          sharedMemory: true,
        ),
        grantableCapabilities: const {
          SandboxCapability.camera,
          SandboxCapability.microphone,
          SandboxCapability.geolocation,
        },
        jobObject: true,
        description: 'Windows browser: job object, broader app data access',
      );
    case SandboxPlatform.macos:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.browser,
        capabilities: SandboxCapabilities(
          network: true,
          filesystemRead: true,
          filesystemReadPaths: const [
            '/System/Library/Fonts',
            '/Library/Fonts',
            '/tmp',
          ],
          filesystemWrite: true,
          filesystemWritePaths: const [
            '/tmp',
            '/Users/Shared/RustBrowser',
          ],
          clipboardRead: true,
          clipboardWrite: true,
          media: true,
          notifications: true,
          gpu: true,
          sharedMemory: true,
        ),
        grantableCapabilities: const {
          SandboxCapability.camera,
          SandboxCapability.microphone,
          SandboxCapability.geolocation,
        },
        description: 'macOS browser: broader network/app data access',
      );
    case SandboxPlatform.ios:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.browser,
        capabilities: SandboxCapabilities(
          network: true,
          filesystemRead: true,
          filesystemReadPaths: const [
            '/System/Library/Fonts',
            '/private/var/mobile/Containers/Data/Application/RustBrowser/tmp',
          ],
          filesystemWrite: true,
          filesystemWritePaths: const [
            '/private/var/mobile/Containers/Data/Application/RustBrowser/tmp',
          ],
          clipboardRead: true,
          clipboardWrite: true,
          media: true,
          notifications: true,
          gpu: true,
          sharedMemory: true,
        ),
        grantableCapabilities: const {
          SandboxCapability.camera,
          SandboxCapability.microphone,
          SandboxCapability.geolocation,
        },
        appSandbox: true,
        description: 'iOS browser: app sandbox, broader in-container access',
      );
  }
}

SandboxProfile _defaultGpuProfile(SandboxPlatform platform) {
  switch (platform) {
    case SandboxPlatform.linux:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.gpu,
        capabilities: SandboxCapabilities(
          filesystemRead: true,
          filesystemReadPaths: const [
            '/usr/lib',
            '/usr/share/fonts',
            '/etc/fonts',
            '/dev/dri',
          ],
          gpu: true,
          sharedMemory: true,
        ),
        userNamespace: true,
        networkNamespace: true,
        mountNamespace: true,
        pidNamespace: true,
        ipcNamespace: true,
        utsNamespace: true,
        seccomp: true,
        noNewPrivs: true,
        dropAllCapabilities: true,
        seccompProfile: 'rust_browser_gpu',
        description: 'Linux GPU: gpu+shm only, no network/devices',
      );
    case SandboxPlatform.android:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.gpu,
        capabilities: SandboxCapabilities(
          filesystemRead: true,
          filesystemReadPaths: const ['/system/fonts', '/system/lib64'],
          gpu: true,
          sharedMemory: true,
        ),
        mountNamespace: true,
        ipcNamespace: true,
        seccomp: true,
        noNewPrivs: true,
        dropAllCapabilities: true,
        isolatedProcess: true,
        description: 'Android GPU: isolatedProcess + gpu/shm',
      );
    case SandboxPlatform.windows:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.gpu,
        capabilities: SandboxCapabilities(
          filesystemRead: true,
          filesystemReadPaths: const [
            'C:/Windows/Fonts',
            'C:/Windows/System32/DriverStore',
          ],
          gpu: true,
          sharedMemory: true,
        ),
        jobObject: true,
        lowIntegrity: true,
        appContainer: true,
        description: 'Windows GPU: low integrity/app container',
      );
    case SandboxPlatform.macos:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.gpu,
        capabilities: SandboxCapabilities(
          filesystemRead: true,
          filesystemReadPaths: const [
            '/System/Library/Fonts',
            '/Library/Fonts',
            '/System/Library/Frameworks',
          ],
          gpu: true,
          sharedMemory: true,
        ),
        appSandbox: true,
        description: 'macOS GPU: app sandbox',
      );
    case SandboxPlatform.ios:
      return SandboxProfile(
        platform: platform,
        role: ProcessRole.gpu,
        capabilities: SandboxCapabilities(
          filesystemRead: true,
          filesystemReadPaths: const ['/System/Library/Fonts'],
          gpu: true,
          sharedMemory: true,
        ),
        appSandbox: true,
        description: 'iOS GPU: app sandbox',
      );
  }
}

// ---------------------------------------------------------------------------
// Linux seccomp/namespace pseudo-profile data
// ---------------------------------------------------------------------------

const List<String> _baseAllowedSyscalls = [
  'read',
  'write',
  'close',
  'fstat',
  'newfstatat',
  'lseek',
  'mmap',
  'mprotect',
  'munmap',
  'brk',
  'rt_sigaction',
  'rt_sigprocmask',
  'rt_sigreturn',
  'ioctl',
  'pread64',
  'pwrite64',
  'readv',
  'writev',
  'access',
  'faccessat',
  'pipe',
  'pipe2',
  'sched_yield',
  'mremap',
  'msync',
  'mincore',
  'madvise',
  'dup',
  'dup2',
  'dup3',
  'nanosleep',
  'clock_nanosleep',
  'clock_gettime',
  'clock_getres',
  'getpid',
  'getppid',
  'gettid',
  'getuid',
  'geteuid',
  'getgid',
  'getegid',
  'futex',
  'epoll_create1',
  'epoll_ctl',
  'epoll_wait',
  'epoll_pwait',
  'eventfd2',
  'signalfd4',
  'timerfd_create',
  'timerfd_settime',
  'uname',
  'prctl',
  'arch_prctl',
  'set_tid_address',
  'set_robust_list',
  'rseq',
  'getrandom',
  'clone',
  'clone3',
  'execve',
  'exit',
  'exit_group',
  'restart_syscall',
  'sched_getaffinity',
  'getrusage',
];

const List<String> _browserExtraSyscalls = [
  'openat',
  'openat2',
  'statx',
  'getdents64',
  'mkdir',
  'mkdirat',
  'unlink',
  'unlinkat',
  'rename',
  'renameat2',
  'chmod',
  'fchmod',
  'ftruncate',
  'fsync',
  'fdatasync',
  'socket',
  'connect',
  'bind',
  'listen',
  'accept4',
  'sendto',
  'recvfrom',
  'sendmsg',
  'recvmsg',
  'setsockopt',
  'getsockopt',
  'shutdown',
  'getsockname',
  'getpeername',
  'poll',
  'ppoll',
  'select',
  'pselect6',
  'epoll_pwait2',
  'gettimeofday',
  'sysinfo',
  'setpriority',
  'prlimit64',
  'getcwd',
  'chdir',
];

const List<String> _gpuExtraSyscalls = [
  'openat',
  'memfd_create',
  'ioctl',
  'epoll_pwait2',
];

const List<String> _deniedSyscallsCommon = [
  'ptrace',
  'process_vm_readv',
  'process_vm_writev',
  'mount',
  'umount2',
  'pivot_root',
  'chroot',
  'unshare',
  'setns',
  'reboot',
  'kexec_load',
  'kexec_file_load',
  'init_module',
  'finit_module',
  'delete_module',
  'bpf',
  'perf_event_open',
  'userfaultfd',
  'keyctl',
  'add_key',
  'request_key',
  'acct',
  'swapon',
  'swapoff',
  'sethostname',
  'setdomainname',
  'settimeofday',
  'clock_settime',
  'adjtimex',
  'syslog',
  'open_by_handle_at',
  'name_to_handle_at',
  'mknod',
  'mknodat',
  'personality',
];

const List<String> _rendererDeniedNetworkSyscalls = [
  'socket',
  'connect',
  'bind',
  'listen',
  'accept',
  'accept4',
  'sendto',
  'recvfrom',
  'sendmsg',
  'recvmsg',
  'getsockname',
  'getpeername',
  'setsockopt',
  'getsockopt',
];

List<String> _allowedSyscallsFor(ProcessRole role, SandboxProfile profile) {
  final allowed = <String>{..._baseAllowedSyscalls};
  switch (role) {
    case ProcessRole.renderer:
      break;
    case ProcessRole.browser:
      allowed.addAll(_browserExtraSyscalls);
      break;
    case ProcessRole.gpu:
      allowed.addAll(_gpuExtraSyscalls);
      break;
  }
  if (role == ProcessRole.browser && profile.capabilities.network) {
    allowed.addAll(_browserExtraSyscalls.where(
      (s) => s.contains('socket') ||
          s == 'connect' ||
          s == 'bind' ||
          s == 'listen' ||
          s == 'accept4' ||
          s == 'sendto' ||
          s == 'recvfrom' ||
          s == 'sendmsg' ||
          s == 'recvmsg',
    ));
  }
  final sorted = allowed.toList()..sort();
  return sorted;
}

List<String> _deniedSyscallsFor(ProcessRole role) {
  final denied = <String>{..._deniedSyscallsCommon};
  if (role == ProcessRole.renderer) {
    denied.addAll(_rendererDeniedNetworkSyscalls);
  }
  final sorted = denied.toList()..sort();
  return sorted;
}

// ---------------------------------------------------------------------------
// Sandbox enforcer, backend and audit log
// ---------------------------------------------------------------------------

enum SandboxDenialReason {
  unsupportedPlatform,
  unsupportedRole,
  invalidRequest,
  invalidProfile,
  capabilityNotGranted,
  escalationRejected,
  backendFailure,
}

class SandboxEscalationException implements Exception {
  final String message;
  const SandboxEscalationException(this.message);

  @override
  String toString() => 'SandboxEscalationException: $message';
}

class SandboxAuditEntry {
  final DateTime timestamp;
  final String action;
  final bool allowed;
  final SandboxDenialReason? reason;
  final String? detail;
  final int? processId;
  final ProcessRole? role;
  final SandboxPlatform? platform;
  final String? origin;
  final SandboxCapability? capability;
  final String? backend;

  const SandboxAuditEntry({
    required this.timestamp,
    required this.action,
    required this.allowed,
    this.reason,
    this.detail,
    this.processId,
    this.role,
    this.platform,
    this.origin,
    this.capability,
    this.backend,
  });

  Map<String, dynamic> toJson() => {
        'timestamp': timestamp.toUtc().toIso8601String(),
        'action': action,
        'allowed': allowed,
        if (reason != null) 'reason': reason!.name,
        if (detail != null) 'detail': detail,
        if (processId != null) 'processId': processId,
        if (role != null) 'role': role!.name,
        if (platform != null) 'platform': platform!.name,
        if (origin != null) 'origin': origin,
        if (capability != null) 'capability': capability!.name,
        if (backend != null) 'backend': backend,
      };

  @override
  String toString() =>
      'SandboxAuditEntry($action allowed=$allowed'
      '${reason != null ? ' reason=${reason!.name}' : ''}'
      '${processId != null ? ' pid=$processId' : ''})';
}

class SandboxLaunchRequest {
  final int processId;
  final ProcessRole role;
  final SandboxPlatform? platform;
  final String executable;
  final List<String> args;
  final String? origin;
  final Set<SandboxCapability> requestedCapabilities;
  final bool usesNetworkBroker;
  final Map<String, String> metadata;

  SandboxLaunchRequest({
    required this.processId,
    required this.role,
    this.platform,
    this.executable = 'rust_browser_engine',
    List<String> args = const [],
    this.origin,
    Set<SandboxCapability> requestedCapabilities = const {},
    this.usesNetworkBroker = false,
    Map<String, String> metadata = const {},
  })  : args = List.unmodifiable(args),
        requestedCapabilities = Set.unmodifiable(requestedCapabilities),
        metadata = Map.unmodifiable(metadata);

  Map<String, dynamic> toJson() => {
        'processId': processId,
        'role': role.name,
        if (platform != null) 'platform': platform!.name,
        'executable': executable,
        'args': args,
        if (origin != null) 'origin': origin,
        'requestedCapabilities':
            (requestedCapabilities.map((c) => c.name).toList()..sort()),
        'usesNetworkBroker': usesNetworkBroker,
        if (metadata.isNotEmpty) 'metadata': metadata,
      };
}

class SandboxDecision {
  final bool allowed;
  final SandboxDenialReason? reason;
  final String detail;
  final int processId;
  final ProcessRole role;
  final SandboxProfile? profile;
  final SandboxCapabilities effectiveCapabilities;
  final Set<SandboxCapability> requestedCapabilities;
  final Set<SandboxCapability> deniedCapabilities;
  final List<String> validationErrors;

  SandboxDecision({
    required this.allowed,
    required this.processId,
    required this.role,
    this.reason,
    this.detail = '',
    this.profile,
    SandboxCapabilities? effectiveCapabilities,
    Set<SandboxCapability> requestedCapabilities = const {},
    Set<SandboxCapability> deniedCapabilities = const {},
    List<String> validationErrors = const [],
  })  : effectiveCapabilities =
            effectiveCapabilities ?? SandboxCapabilities(),
        requestedCapabilities = Set.unmodifiable(requestedCapabilities),
        deniedCapabilities = Set.unmodifiable(deniedCapabilities),
        validationErrors = List.unmodifiable(validationErrors);

  Map<String, dynamic> toJson() => {
        'allowed': allowed,
        'processId': processId,
        'role': role.name,
        if (reason != null) 'reason': reason!.name,
        'detail': detail,
        if (profile != null) 'profile': profile!.toJson(),
        'effectiveCapabilities': effectiveCapabilities.toJson(),
        'requestedCapabilities':
            (requestedCapabilities.map((c) => c.name).toList()..sort()),
        'deniedCapabilities':
            (deniedCapabilities.map((c) => c.name).toList()..sort()),
        if (validationErrors.isNotEmpty) 'validationErrors': validationErrors,
      };
}

/// Pluggable backend that would apply a sandbox profile to a real process.
/// The default [InMemorySandboxBackend] only records applications for tests.
abstract class SandboxBackend {
  String get name;
  Set<SandboxPlatform> get supportedPlatforms;

  Future<void> applyProfile(
    SandboxLaunchRequest request,
    SandboxProfile profile,
  );

  Future<void> revokeCapability(
    int processId,
    SandboxCapability capability,
  ) async {}

  Future<void> terminate(int processId) async {}

  Map<String, dynamic> snapshot();
}

/// In-memory test backend: records applied profiles/revocations/terminations
/// without touching the OS.
class InMemorySandboxBackend implements SandboxBackend {
  @override
  final String name;
  final Set<SandboxPlatform> _supportedPlatforms;
  final Map<int, SandboxProfile> appliedProfiles = {};
  final List<Map<String, dynamic>> appliedRequests = [];
  final List<Map<String, dynamic>> revokedCapabilities = [];
  final List<int> terminatedProcessIds = [];

  /// Test hook: when true the next [applyProfile] throws.
  bool failNextApply = false;

  InMemorySandboxBackend({
    this.name = 'in-memory',
    Set<SandboxPlatform>? supportedPlatforms,
  }) : _supportedPlatforms = Set.unmodifiable(
          supportedPlatforms ?? SandboxPlatform.values.toSet(),
        );

  @override
  Set<SandboxPlatform> get supportedPlatforms => _supportedPlatforms;

  bool supportsPlatform(SandboxPlatform platform) =>
      _supportedPlatforms.contains(platform);

  @override
  Future<void> applyProfile(
    SandboxLaunchRequest request,
    SandboxProfile profile,
  ) async {
    if (failNextApply) {
      failNextApply = false;
      throw StateError('in-memory backend apply failure');
    }
    final platform = request.platform ?? profile.platform;
    if (!_supportedPlatforms.contains(platform)) {
      throw UnsupportedError('platform ${platform.name} not supported');
    }
    appliedProfiles[request.processId] = profile;
    appliedRequests.add({
      'processId': request.processId,
      'role': request.role.name,
      'platform': platform.name,
      'executable': request.executable,
      'args': request.args,
      if (request.origin != null) 'origin': request.origin,
      'requestedCapabilities':
          (request.requestedCapabilities.map((c) => c.name).toList()..sort()),
    });
  }

  @override
  Future<void> revokeCapability(
    int processId,
    SandboxCapability capability,
  ) async {
    revokedCapabilities.add({
      'processId': processId,
      'capability': capability.name,
    });
  }

  @override
  Future<void> terminate(int processId) async {
    terminatedProcessIds.add(processId);
    appliedProfiles.remove(processId);
  }

  @override
  Map<String, dynamic> snapshot() => {
        'backend': name,
        'supportedPlatforms':
            (_supportedPlatforms.map((p) => p.name).toList()..sort()),
        'appliedProcesses': appliedProfiles.entries
            .map((e) => {
                  'processId': e.key,
                  'platform': e.value.platform.name,
                  'role': e.value.role.name,
                })
            .toList(),
        'appliedRequests': appliedRequests,
        'revokedCapabilities': revokedCapabilities,
        'terminatedProcessIds': terminatedProcessIds,
      };
}

class _PermissionGrant {
  final String origin;
  final SandboxCapability capability;
  final DateTime grantedAt;
  final DateTime expiresAt;
  final Duration duration;

  const _PermissionGrant({
    required this.origin,
    required this.capability,
    required this.grantedAt,
    required this.expiresAt,
    required this.duration,
  });

  Map<String, dynamic> toJson() => {
        'origin': origin,
        'capability': capability.name,
        'grantedAt': grantedAt.toUtc().toIso8601String(),
        'expiresAt': expiresAt.toUtc().toIso8601String(),
        'durationMs': duration.inMilliseconds,
      };
}

/// Policy engine that verifies launch requests, grants/revokes expiring
/// permissions, applies profiles through a [SandboxBackend], and records an
/// audit log.
class SandboxEnforcer {
  final SandboxPolicy policy;
  final SandboxBackend backend;
  final DateTime Function() _clock;

  final Map<String, _PermissionGrant> _grants = {};
  final List<SandboxAuditEntry> _audit = [];
  final Map<int, SandboxLaunchRequest> _activeRequests = {};
  final Map<int, SandboxProfile> _activeProfiles = {};

  SandboxEnforcer({
    required this.policy,
    required this.backend,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  List<SandboxAuditEntry> get auditLog => List.unmodifiable(_audit);

  Map<int, SandboxProfile> get activeProfiles =>
      Map.unmodifiable(_activeProfiles);

  Map<int, SandboxLaunchRequest> get activeRequests =>
      Map.unmodifiable(_activeRequests);

  List<Map<String, dynamic>> get activeGrants => _grants.values
      .map((g) => g.toJson())
      .toList();

  /// Grants an origin-scoped [capability] for [duration].
  ///
  /// Throws [ArgumentError] for invalid origin/expiry and
  /// [SandboxEscalationException] when the capability can never be delegated
  /// to a website (filesystem/network/gpu access).
  void grantPermission(
    String origin,
    SandboxCapability capability,
    Duration duration, {
    int? processId,
  }) {
    final normalized = _normalizeGrantOrigin(origin);
    if (normalized.isEmpty) {
      throw ArgumentError.value(origin, 'origin', 'must not be empty');
    }
    if (duration <= Duration.zero) {
      throw ArgumentError.value(
        duration,
        'duration',
        'must be greater than zero',
      );
    }
    final canEverGrant = _siteGrantableCapabilities.contains(capability) &&
        policy.profiles.values.any(
          (p) => p.grantableCapabilities.contains(capability),
        );
    if (!canEverGrant) {
      _recordAudit(
        action: 'permissionGrant',
        allowed: false,
        reason: SandboxDenialReason.escalationRejected,
        detail:
            'capability ${capability.name} is not grantable by site permission',
        processId: processId,
        origin: normalized,
        capability: capability,
        platform: policy.platform,
      );
      throw SandboxEscalationException(
        'capability ${capability.name} cannot be granted to a website',
      );
    }
    final now = _clock();
    final expiresAt = now.add(duration);
    _grants[_grantKey(normalized, capability)] = _PermissionGrant(
      origin: normalized,
      capability: capability,
      grantedAt: now,
      expiresAt: expiresAt,
      duration: duration,
    );
    _recordAudit(
      action: 'permissionGrant',
      allowed: true,
      detail:
          'granted ${capability.name} for ${duration.inMilliseconds}ms until '
          '${expiresAt.toUtc().toIso8601String()}',
      processId: processId,
      origin: normalized,
      capability: capability,
      platform: policy.platform,
    );
  }

  /// Whether [origin] currently holds an unexpired grant for [capability].
  bool isPermissionGranted(
    String origin,
    SandboxCapability capability, {
    DateTime? now,
  }) {
    final normalized = _normalizeGrantOrigin(origin);
    if (normalized.isEmpty) return false;
    final key = _grantKey(normalized, capability);
    final grant = _grants[key];
    if (grant == null) return false;
    final current = now ?? _clock();
    if (!grant.expiresAt.isAfter(current)) {
      _grants.remove(key);
      _recordAudit(
        action: 'permissionExpired',
        allowed: false,
        reason: SandboxDenialReason.capabilityNotGranted,
        detail: '${capability.name} grant expired at '
            '${grant.expiresAt.toUtc().toIso8601String()}',
        origin: normalized,
        capability: capability,
        platform: policy.platform,
      );
      return false;
    }
    return true;
  }

  /// Active permission names for [origin] (expired grants are pruned).
  List<String> grantedPermissionsFor(String origin, {DateTime? now}) {
    final normalized = _normalizeGrantOrigin(origin);
    if (normalized.isEmpty) return const [];
    final current = now ?? _clock();
    final expired = <String>[];
    final active = <String>[];
    for (final entry in _grants.entries) {
      final grant = entry.value;
      if (grant.origin != normalized) continue;
      if (!grant.expiresAt.isAfter(current)) {
        expired.add(entry.key);
      } else {
        active.add(grant.capability.name);
      }
    }
    for (final key in expired) {
      final grant = _grants.remove(key);
      if (grant == null) continue;
      _recordAudit(
        action: 'permissionExpired',
        allowed: false,
        reason: SandboxDenialReason.capabilityNotGranted,
        detail: '${grant.capability.name} grant expired',
        origin: normalized,
        capability: grant.capability,
        platform: policy.platform,
      );
    }
    active.sort();
    return active;
  }

  /// Revokes an origin-scoped grant and notifies the backend for active
  /// processes owned by that origin. Returns `true` if a grant was removed.
  Future<bool> revokePermission(
    String origin,
    SandboxCapability capability,
  ) async {
    final normalized = _normalizeGrantOrigin(origin);
    if (normalized.isEmpty) {
      throw ArgumentError.value(origin, 'origin', 'must not be empty');
    }
    final removed = _grants.remove(_grantKey(normalized, capability)) != null;
    _recordAudit(
      action: 'permissionRevoke',
      allowed: removed,
      detail: removed ? 'revoked ${capability.name}' : 'no active grant',
      origin: normalized,
      capability: capability,
      platform: policy.platform,
    );
    if (removed) {
      for (final entry in _activeRequests.entries) {
        final requestOrigin = _requestOrigin(entry.value);
        if (requestOrigin == normalized) {
          await backend.revokeCapability(entry.key, capability);
        }
      }
    }
    return removed;
  }

  /// Revokes every grant for [origin]. Returns the number revoked.
  Future<int> revokeAllPermissions(String origin) async {
    final normalized = _normalizeGrantOrigin(origin);
    if (normalized.isEmpty) {
      throw ArgumentError.value(origin, 'origin', 'must not be empty');
    }
    final keys = _grants.entries
        .where((e) => e.value.origin == normalized)
        .map((e) => e.key)
        .toList();
    for (final key in keys) {
      final grant = _grants.remove(key)!;
      await revokePermission(normalized, grant.capability);
    }
    return keys.length;
  }

  /// Evaluates a launch request without applying it to the backend.
  SandboxDecision evaluateLaunch(SandboxLaunchRequest request) {
    final requestedPlatform = request.platform ?? policy.platform;
    if (request.processId <= 0) {
      return _deny(
        request,
        SandboxDenialReason.invalidRequest,
        'processId must be positive',
      );
    }
    if (requestedPlatform != policy.platform) {
      return _deny(
        request,
        SandboxDenialReason.unsupportedPlatform,
        'request platform ${requestedPlatform.name} does not match policy '
            'platform ${policy.platform.name}',
      );
    }
    if (!backend.supportedPlatforms.contains(policy.platform)) {
      return _deny(
        request,
        SandboxDenialReason.unsupportedPlatform,
        'backend ${backend.name} does not support ${policy.platform.name}',
      );
    }
    final profile = policy.maybeProfileFor(request.role);
    if (profile == null) {
      return _deny(
        request,
        SandboxDenialReason.unsupportedRole,
        'no profile for role ${request.role.name}',
      );
    }
    final validationErrors = profile.validate();
    if (profile.platform != policy.platform) {
      validationErrors.add(
        'profile platform ${profile.platform.name} does not match policy '
        'platform ${policy.platform.name}',
      );
    }
    if (validationErrors.isNotEmpty) {
      final effective = profile.effectiveCapabilities(
        request.origin == null
            ? const []
            : grantedPermissionsFor(request.origin!),
      );
      return _deny(
        request,
        SandboxDenialReason.invalidProfile,
        'profile validation failed: ${validationErrors.join('; ')}',
        profile: profile,
        effectiveCapabilities: effective,
        validationErrors: validationErrors,
      );
    }

    final grants = request.origin == null
        ? const <String>[]
        : grantedPermissionsFor(request.origin!);
    final effective = profile.effectiveCapabilities(grants);
    final deniedCapabilities = <SandboxCapability>{};
    final escalationDetails = <String>[];
    final grantDetails = <String>[];

    final requestedSorted = request.requestedCapabilities.toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    for (final capability in requestedSorted) {
      if (effective.allows(capability)) continue;
      deniedCapabilities.add(capability);
      if (profile.grantableCapabilities.contains(capability)) {
        grantDetails.add(
          '${capability.name} requires an unexpired permission grant for '
          'origin ${request.origin ?? '(none)'}',
        );
      } else {
        escalationDetails.add(
          '${capability.name} is not permitted by the '
          '${profile.platform.name}/${profile.role.name} profile',
        );
      }
    }
    if (request.usesNetworkBroker && !profile.networkViaBroker) {
      escalationDetails.add(
        'network broker is not permitted by the '
        '${profile.platform.name}/${profile.role.name} profile',
      );
    }
    if (escalationDetails.isNotEmpty) {
      return _deny(
        request,
        SandboxDenialReason.escalationRejected,
        escalationDetails.join('; '),
        profile: profile,
        effectiveCapabilities: effective,
        requestedCapabilities: request.requestedCapabilities,
        deniedCapabilities: deniedCapabilities,
      );
    }
    if (grantDetails.isNotEmpty) {
      return _deny(
        request,
        SandboxDenialReason.capabilityNotGranted,
        grantDetails.join('; '),
        profile: profile,
        effectiveCapabilities: effective,
        requestedCapabilities: request.requestedCapabilities,
        deniedCapabilities: deniedCapabilities,
      );
    }
    return SandboxDecision(
      allowed: true,
      detail: 'launch verified',
      processId: request.processId,
      role: request.role,
      profile: profile,
      effectiveCapabilities: effective,
      requestedCapabilities: request.requestedCapabilities,
    );
  }

  /// Evaluates and audits a launch request without invoking the backend.
  SandboxDecision verifyLaunch(SandboxLaunchRequest request) {
    final decision = evaluateLaunch(request);
    _auditDecision(request, decision, action: 'verify');
    return decision;
  }

  /// Evaluates, applies and audits a launch request through [backend].
  Future<SandboxDecision> launch(SandboxLaunchRequest request) async {
    final decision = evaluateLaunch(request);
    if (!decision.allowed) {
      _auditDecision(request, decision, action: 'launch');
      return decision;
    }
    if (_activeProfiles.containsKey(request.processId)) {
      final denied = _deny(
        request,
        SandboxDenialReason.invalidRequest,
        'processId ${request.processId} is already active',
        profile: decision.profile,
        effectiveCapabilities: decision.effectiveCapabilities,
      );
      _auditDecision(request, denied, action: 'launch');
      return denied;
    }
    try {
      await backend.applyProfile(request, decision.profile!);
    } catch (error) {
      final denied = _deny(
        request,
        SandboxDenialReason.backendFailure,
        'backend ${backend.name} failed: $error',
        profile: decision.profile,
        effectiveCapabilities: decision.effectiveCapabilities,
      );
      _auditDecision(request, denied, action: 'launch');
      return denied;
    }
    _activeRequests[request.processId] = request;
    _activeProfiles[request.processId] = decision.profile!;
    _auditDecision(request, decision, action: 'launch');
    return decision;
  }

  /// Terminates an active process via the backend.
  Future<bool> terminateProcess(int processId) async {
    final existed = _activeProfiles.containsKey(processId);
    final request = _activeRequests[processId];
    await backend.terminate(processId);
    _activeProfiles.remove(processId);
    _activeRequests.remove(processId);
    _recordAudit(
      action: 'terminate',
      allowed: existed,
      detail: existed ? 'terminated' : 'process was not active',
      processId: processId,
      role: request?.role,
      origin: request == null ? null : _requestOrigin(request),
      platform: policy.platform,
      backend: backend.name,
    );
    return existed;
  }

  Map<String, dynamic> snapshot() => {
        'platform': policy.platform.name,
        'policy': policy.toJson(),
        'backend': backend.snapshot(),
        'activeProcesses': _activeProfiles.entries
            .map((e) => {
                  'processId': e.key,
                  'role': e.value.role.name,
                  'profilePlatform': e.value.platform.name,
                })
            .toList(),
        'grants': activeGrants,
        'audit': _audit.map((e) => e.toJson()).toList(),
      };

  String snapshotJson() => jsonEncode(snapshot());

  // ---- internals ----

  String? _requestOrigin(SandboxLaunchRequest request) {
    if (request.origin == null) return null;
    final normalized = _normalizeGrantOrigin(request.origin!);
    return normalized.isEmpty ? null : normalized;
  }

  SandboxDecision _deny(
    SandboxLaunchRequest request,
    SandboxDenialReason reason,
    String detail, {
    SandboxProfile? profile,
    SandboxCapabilities? effectiveCapabilities,
    Set<SandboxCapability> requestedCapabilities = const {},
    Set<SandboxCapability> deniedCapabilities = const {},
    List<String> validationErrors = const [],
  }) {
    return SandboxDecision(
      allowed: false,
      reason: reason,
      detail: detail,
      processId: request.processId,
      role: request.role,
      profile: profile,
      effectiveCapabilities: effectiveCapabilities,
      requestedCapabilities: requestedCapabilities,
      deniedCapabilities: deniedCapabilities,
      validationErrors: validationErrors,
    );
  }

  void _auditDecision(
    SandboxLaunchRequest request,
    SandboxDecision decision, {
    required String action,
  }) {
    _recordAudit(
      action: action,
      allowed: decision.allowed,
      reason: decision.reason,
      detail: decision.detail,
      processId: request.processId,
      role: request.role,
      platform: request.platform ?? policy.platform,
      origin: request.origin == null
          ? null
          : _normalizeGrantOrigin(request.origin!),
      backend: backend.name,
    );
  }

  void _recordAudit({
    required String action,
    required bool allowed,
    SandboxDenialReason? reason,
    String? detail,
    int? processId,
    ProcessRole? role,
    SandboxPlatform? platform,
    String? origin,
    SandboxCapability? capability,
    String? backend,
  }) {
    _audit.add(SandboxAuditEntry(
      timestamp: _clock(),
      action: action,
      allowed: allowed,
      reason: reason,
      detail: detail,
      processId: processId,
      role: role,
      platform: platform,
      origin: origin,
      capability: capability,
      backend: backend,
    ));
  }

  static String _grantKey(String origin, SandboxCapability capability) =>
      '$origin\u0000${capability.name}';
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

String _normalizeGrantOrigin(String origin) {
  final trimmed = origin.trim();
  if (trimmed.isEmpty) return '';
  try {
    final uri = Uri.parse(trimmed);
    if (uri.hasScheme && uri.host.isNotEmpty) {
      final scheme = uri.scheme.toLowerCase();
      var host = uri.host.toLowerCase();
      if (host.startsWith('[') && host.endsWith(']')) {
        host = host.substring(1, host.length - 1);
        host = '[$host]';
      }
      final defaultPort = (scheme == 'http' && uri.port == 80) ||
          (scheme == 'https' && uri.port == 443);
      final port =
          (uri.hasPort && !defaultPort) ? ':${uri.port}' : '';
      return '$scheme://$host$port';
    }
  } catch (_) {
    // Fall through to string normalization.
  }
  var value = trimmed.toLowerCase();
  while (value.endsWith('/')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

String _normalizeGrantToken(String raw) => raw
    .trim()
    .toLowerCase()
    .replaceAll(RegExp(r'[_\-\s]'), '');

String? _canonicalizePath(String raw, SandboxPlatform platform) {
  var path = raw.trim();
  if (path.isEmpty || path.contains('\u0000')) return null;
  path = path.replaceAll('\\', '/');
  final isUnc = path.startsWith('//');
  if (isUnc) {
    path = path.replaceFirst(RegExp(r'^/+'), '');
  }
  String drive = '';
  final driveMatch = RegExp(r'^([A-Za-z]):/').firstMatch(path);
  if (driveMatch != null) {
    drive = '${driveMatch.group(1)!.toUpperCase()}:/';
    path = path.substring(driveMatch.end);
  } else if (path.startsWith('/')) {
    path = path.substring(1);
  } else {
    return null;
  }
  final segments = <String>[];
  for (final segment in path.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') return null;
    segments.add(segment);
  }
  if (drive.isNotEmpty) {
    return '$drive${segments.join('/')}';
  }
  if (isUnc) {
    if (segments.length < 2) return null;
    return '//${segments.join('/')}';
  }
  if (segments.isEmpty) return '/';
  return '/${segments.join('/')}';
}

List<String> _canonicalPaths(
  List<String> raw,
  SandboxPlatform platform,
) {
  final result = <String>{};
  for (final value in raw) {
    final canonical = _canonicalizePath(value, platform);
    if (canonical != null) result.add(canonical);
  }
  final sorted = result.toList()..sort();
  return List.unmodifiable(sorted);
}

List<String> _pathIssues(
  String label,
  List<String> raw,
  SandboxPlatform platform,
) {
  final issues = <String>[];
  for (final value in raw) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      issues.add('$label contains an empty path');
      continue;
    }
    if (trimmed.contains('\u0000')) {
      issues.add('$label path contains a NUL byte');
      continue;
    }
    final canonical = _canonicalizePath(trimmed, platform);
    if (canonical == null) {
      issues.add('$label path must be absolute without "..": $value');
    }
  }
  return issues;
}

bool _isSensitiveWritePath(String canonicalPath) {
  final lower = canonicalPath.toLowerCase();
  if (lower == '/') return true;
  for (final root in _sensitiveWriteRoots) {
    if (lower == root) return true;
    if (root == '/') continue;
    if (lower.startsWith('$root/')) return true;
  }
  return false;
}

bool _asBool(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final lower = value.trim().toLowerCase();
    return lower == 'true' || lower == '1' || lower == 'yes';
  }
  return false;
}

List<String> _stringList(Object? value) {
  if (value is! List) return const [];
  return value.whereType<Object>().map((e) => '$e').toList();
}

bool _listEquals(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

T _parseEnum<T extends Enum>(List<T> values, Object? raw, String field) {
  final parsed = _tryParseEnum(values, raw);
  if (parsed == null) {
    throw FormatException('Invalid $field: $raw');
  }
  return parsed;
}

T? _tryParseEnum<T extends Enum>(List<T> values, Object? raw) {
  if (raw is! String) return null;
  final token = raw.trim().toLowerCase();
  for (final value in values) {
    if (value.name.toLowerCase() == token) return value;
  }
  return null;
}

String _shellQuote(String value) {
  if (value.isEmpty) return "''";
  if (RegExp(r'^[A-Za-z0-9_@%+=:,./-]+$').hasMatch(value)) return value;
  return "'${value.replaceAll("'", "'\\''")}'";
}
