import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

/// The engine that renders a page.
///
/// * [rustEngine] is the built-in HTML/DOM/layout scene renderer.
/// * [platformWebView] delegates rendering to a native WebView through the
///   `rust_browser/webview` MethodChannel (see `webview_bridge.dart`).
/// * [systemBrowser] hands the URL to the operating system's default browser.
enum EngineMode {
  rustEngine('rust_engine', 'Rust engine'),
  platformWebView('platform_webview', 'Platform WebView'),
  systemBrowser('system_browser', 'System browser');

  const EngineMode(this.id, this.label);

  final String id;
  final String label;

  static EngineMode parse(Object? value) {
    final parsed = tryParse(value);
    if (parsed == null) {
      throw FormatException('Unknown engine mode: $value');
    }
    return parsed;
  }

  static EngineMode? tryParse(Object? value) {
    final raw = value?.toString().trim().toLowerCase();
    if (raw == null || raw.isEmpty) return null;
    for (final mode in EngineMode.values) {
      if (mode.id == raw || mode.name.toLowerCase() == raw) return mode;
    }
    return null;
  }
}

/// Host operating system family used for capability selection.
enum HostPlatform {
  android('android', 'Android'),
  windows('windows', 'Windows'),
  linux('linux', 'Linux'),
  macOS('macos', 'macOS'),
  iOS('ios', 'iOS'),
  other('other', 'Other');

  const HostPlatform(this.id, this.label);

  final String id;
  final String label;

  /// Resolves the current host platform from `dart:io` [Platform].
  ///
  /// Every boolean can be overridden, which keeps capability selection
  /// deterministic in tests where the VM always reports Linux.
  static HostPlatform current({
    bool? isAndroid,
    bool? isWindows,
    bool? isLinux,
    bool? isMacOS,
    bool? isIOS,
  }) {
    // Explicit true overrides win even when the VM reports another OS; if no
    // explicit true flag is given, fall back to dart:io for unset flags.
    if (isAndroid == true) return HostPlatform.android;
    if (isWindows == true) return HostPlatform.windows;
    if (isLinux == true) return HostPlatform.linux;
    if (isMacOS == true) return HostPlatform.macOS;
    if (isIOS == true) return HostPlatform.iOS;
    if (isAndroid == null && Platform.isAndroid) return HostPlatform.android;
    if (isWindows == null && Platform.isWindows) return HostPlatform.windows;
    if (isLinux == null && Platform.isLinux) return HostPlatform.linux;
    if (isMacOS == null && Platform.isMacOS) return HostPlatform.macOS;
    if (isIOS == null && Platform.isIOS) return HostPlatform.iOS;
    return HostPlatform.other;
  }

  static HostPlatform parse(Object? value) {
    final raw = value?.toString().trim().toLowerCase();
    for (final platform in HostPlatform.values) {
      if (platform.id == raw || platform.name.toLowerCase() == raw) {
        return platform;
      }
    }
    return HostPlatform.other;
  }
}

/// Native WebView implementations the bridge can speak to.
enum PlatformWebViewKind {
  androidWebView(
    'android_webview',
    'Android WebView',
    HostPlatform.android,
  ),
  androidGeckoView(
    'android_geckoview',
    'Android GeckoView',
    HostPlatform.android,
  ),
  windowsWebView2(
    'windows_webview2',
    'Windows WebView2',
    HostPlatform.windows,
  ),
  linuxWebKitGTK(
    'linux_webkitgtk',
    'Linux WebKitGTK',
    HostPlatform.linux,
  ),
  linuxCEF(
    'linux_cef',
    'Linux CEF',
    HostPlatform.linux,
  ),
  macosWKWebView(
    'macos_wkwebview',
    'macOS WKWebView',
    HostPlatform.macOS,
  );

  const PlatformWebViewKind(this.id, this.label, this.platform);

  final String id;
  final String label;
  final HostPlatform platform;

  static PlatformWebViewKind? tryParse(Object? value) {
    final raw = value?.toString().trim().toLowerCase();
    if (raw == null || raw.isEmpty) return null;
    for (final kind in PlatformWebViewKind.values) {
      if (kind.id == raw || kind.name.toLowerCase() == raw) return kind;
    }
    return null;
  }
}

/// Async availability probe supplied by a native bridge or a fake in tests.
typedef WebViewAvailabilityProbe = FutureOr<bool> Function(
  PlatformWebViewKind kind,
);

/// Native WebView capabilities for one host platform.
///
/// [supportedKinds] lists every kind that can theoretically run on the
/// platform (ordered by preference, respecting environment/compile flags).
/// [availableKinds] lists the subset that is actually usable at runtime. In
/// this prototype no native plugin is bundled, so availability defaults to
/// false unless a runtime environment/compile hint or an explicit probe says
/// otherwise.
class PlatformWebViewCapabilities {
  const PlatformWebViewCapabilities({
    required this.platform,
    required this.supportedKinds,
    required this.availableKinds,
    this.reason,
  });

  static const bool _compiledNativeWebView = bool.fromEnvironment(
    'RUST_BROWSER_NATIVE_WEBVIEW',
    defaultValue: false,
  );
  static const String _compiledWebViewKind = String.fromEnvironment(
    'RUST_BROWSER_WEBVIEW_KIND',
    defaultValue: '',
  );

  final HostPlatform platform;
  final List<PlatformWebViewKind> supportedKinds;
  final List<PlatformWebViewKind> availableKinds;
  final String? reason;

  bool get hasNativeWebView => availableKinds.isNotEmpty;
  bool get hasSupportedWebView => supportedKinds.isNotEmpty;

  /// The kind that should actually be used on this device, or null when no
  /// native WebView is available.
  PlatformWebViewKind? get preferredKind =>
      availableKinds.isEmpty ? null : availableKinds.first;

  /// Recommended kind for [platform] (or for this capability's platform).
  ///
  /// This reflects the platform preference even when the native plugin has
  /// not been detected yet; use [preferredKind] / [availableKind] when
  /// choosing an implementation to instantiate.
  PlatformWebViewKind? recommendedKind([HostPlatform? platform]) {
    if (platform != null && platform != this.platform) {
      return recommendedKindFor(platform, environment: _currentEnvironment());
    }
    return supportedKinds.isEmpty ? null : supportedKinds.first;
  }

  bool isSupported(PlatformWebViewKind kind) => supportedKinds.contains(kind);
  bool isAvailable(PlatformWebViewKind kind) => availableKinds.contains(kind);

  /// Picks an available kind, preferring [requested] when it is available.
  /// Returns null when no native WebView is available on this device.
  PlatformWebViewKind? availableKind({PlatformWebViewKind? requested}) {
    if (availableKinds.isEmpty) return null;
    if (requested != null && availableKinds.contains(requested)) {
      return requested;
    }
    return availableKinds.first;
  }

  Map<String, dynamic> toJson() => {
        'platform': platform.id,
        'supportedKinds': supportedKinds.map((k) => k.id).toList(),
        'availableKinds': availableKinds.map((k) => k.id).toList(),
        if (reason != null) 'reason': reason,
      };

  @override
  String toString() {
    return 'PlatformWebViewCapabilities(platform: ${platform.id}, '
        'supported: ${supportedKinds.map((k) => k.id).toList()}, '
        'available: ${availableKinds.map((k) => k.id).toList()})';
  }

  /// Sync mapping of platform -> supported kinds, with environment/compile
  /// overrides applied. Availability is derived from runtime hints only; use
  /// [detect] with a probe (or `MethodChannelWebViewHost.detectCapabilities`)
  /// to ask the native side.
  static PlatformWebViewCapabilities forPlatform(
    HostPlatform platform, {
    Map<String, String>? environment,
  }) {
    final env = environment ?? Platform.environment;
    return _build(
      platform: platform,
      environment: env,
      probe: null,
    );
  }

  /// Async detection that probes each supported kind with [probe]. When no
  /// probe is supplied, runtime environment/compile hints are used.
  static Future<PlatformWebViewCapabilities> detect({
    HostPlatform? platform,
    Map<String, String>? environment,
    WebViewAvailabilityProbe? probe,
  }) async {
    final resolvedPlatform = platform ?? HostPlatform.current();
    final env = environment ?? Platform.environment;
    if (probe == null) {
      return _build(
        platform: resolvedPlatform,
        environment: env,
        probe: null,
      );
    }
    final supported = _supportedKinds(resolvedPlatform, env);
    if (supported.isEmpty) {
      return PlatformWebViewCapabilities(
        platform: resolvedPlatform,
        supportedKinds: const [],
        availableKinds: const [],
        reason: _noKindsReason(resolvedPlatform, env),
      );
    }
    final available = <PlatformWebViewKind>[];
    for (final kind in supported) {
      try {
        if (await probe(kind)) {
          available.add(kind);
        }
      } catch (_) {
        // A failing probe means unavailable, never a crash.
      }
    }
    return PlatformWebViewCapabilities(
      platform: resolvedPlatform,
      supportedKinds: List.unmodifiable(supported),
      availableKinds: List.unmodifiable(available),
      reason: available.isEmpty
          ? 'No native WebView plugin responded for ${resolvedPlatform.label}'
          : null,
    );
  }

  /// Recommended kind for a platform based on the static mapping and flags.
  static PlatformWebViewKind? recommendedKindFor(
    HostPlatform platform, {
    Map<String, String>? environment,
  }) {
    final supported = _supportedKinds(platform, environment ?? Platform.environment);
    return supported.isEmpty ? null : supported.first;
  }

  /// Supported kinds for a platform before availability probing, applying
  /// environment and compile-time preference/disable flags.
  static List<PlatformWebViewKind> supportedKindsFor(
    HostPlatform platform, {
    Map<String, String>? environment,
  }) {
    return List.unmodifiable(
      _supportedKinds(platform, environment ?? Platform.environment),
    );
  }

  static PlatformWebViewCapabilities _build({
    required HostPlatform platform,
    required Map<String, String> environment,
    required WebViewAvailabilityProbe? probe,
  }) {
    final supported = _supportedKinds(platform, environment);
    if (supported.isEmpty) {
      return PlatformWebViewCapabilities(
        platform: platform,
        supportedKinds: const [],
        availableKinds: const [],
        reason: _noKindsReason(platform, environment),
      );
    }
    final hints = _availabilityHints(environment);
    final available = <PlatformWebViewKind>[];
    for (final kind in supported) {
      if (hints.contains(kind)) available.add(kind);
    }
    return PlatformWebViewCapabilities(
      platform: platform,
      supportedKinds: List.unmodifiable(supported),
      availableKinds: List.unmodifiable(available),
      reason: available.isEmpty
          ? 'No native WebView plugin detected for ${platform.label} '
              '(native plugins are not bundled in this prototype)'
          : null,
    );
  }

  static String _noKindsReason(
    HostPlatform platform,
    Map<String, String> environment,
  ) {
    if (_globallyDisabled(environment)) {
      return 'Native WebView disabled by environment/compile flag';
    }
    if (platform == HostPlatform.iOS) {
      return 'iOS WKWebView is not part of this prototype; use the system browser';
    }
    return 'No supported native WebView kind on ${platform.label}';
  }

  static bool _globallyDisabled(Map<String, String> env) {
    if (const bool.fromEnvironment('RUST_BROWSER_DISABLE_WEBVIEW')) {
      return true;
    }
    return _truthy(env['RUST_BROWSER_DISABLE_WEBVIEW']) ||
        _truthy(env['RUST_BROWSER_WEBVIEW_DISABLE']);
  }

  static bool _truthy(String? value) {
    if (value == null) return false;
    final v = value.trim().toLowerCase();
    return v == '1' || v == 'true' || v == 'yes' || v == 'on' || v == 'all';
  }

  static Set<String> _disabledKindSet(Map<String, String> env) {
    final raw = [
      env['RUST_BROWSER_WEBVIEW_DISABLED_KINDS'],
      const String.fromEnvironment('RUST_BROWSER_WEBVIEW_DISABLED_KINDS'),
    ].whereType<String>().join(',');
    final result = <String>{};
    for (final token in raw.split(',')) {
      final value = token.trim().toLowerCase();
      if (value.isEmpty) continue;
      final kind = PlatformWebViewKind.tryParse(value);
      result.add(kind?.id ?? value);
    }
    return result;
  }

  static List<PlatformWebViewKind> _supportedKinds(
    HostPlatform platform,
    Map<String, String> env,
  ) {
    if (_globallyDisabled(env)) return const [];
    final base = _platformDefaultKinds(platform);
    if (base.isEmpty) return const [];

    final disabled = _disabledKindSet(env);
    var kinds = base.where((k) => !disabled.contains(k.id)).toList();

    // A forced kind (compile-time or runtime) restricts/prefers that kind.
    final forcedRaw = [
      const String.fromEnvironment('RUST_BROWSER_WEBVIEW_FORCE_KIND'),
      const String.fromEnvironment('RUST_BROWSER_WEBVIEW_KIND'),
      env['RUST_BROWSER_WEBVIEW_KIND'] ?? '',
    ].firstWhere((v) => v.trim().isNotEmpty, orElse: () => '');
    final forced = PlatformWebViewKind.tryParse(forcedRaw);
    if (forced != null) {
      kinds = kinds.where((k) => k == forced).toList();
    }

    // Platform-specific preference flags.
    final preference = _preferenceKind(platform, env);
    if (preference != null && kinds.contains(preference)) {
      kinds = [
        preference,
        ...kinds.where((k) => k != preference),
      ];
    }

    // A compile-time kind preference also moves the kind to the front.
    final compiled = PlatformWebViewKind.tryParse(_compiledWebViewKind);
    if (compiled != null && kinds.contains(compiled)) {
      kinds = [
        compiled,
        ...kinds.where((k) => k != compiled),
      ];
    }
    return kinds;
  }

  static List<PlatformWebViewKind> _platformDefaultKinds(HostPlatform platform) {
    switch (platform) {
      case HostPlatform.android:
        return const [
          PlatformWebViewKind.androidWebView,
          PlatformWebViewKind.androidGeckoView,
        ];
      case HostPlatform.windows:
        return const [PlatformWebViewKind.windowsWebView2];
      case HostPlatform.linux:
        return const [
          PlatformWebViewKind.linuxWebKitGTK,
          PlatformWebViewKind.linuxCEF,
        ];
      case HostPlatform.macOS:
        return const [PlatformWebViewKind.macosWKWebView];
      case HostPlatform.iOS:
      case HostPlatform.other:
        return const [];
    }
  }

  static PlatformWebViewKind? _preferenceKind(
    HostPlatform platform,
    Map<String, String> env,
  ) {
    final raw = switch (platform) {
      HostPlatform.android => env['RUST_BROWSER_ANDROID_WEBVIEW'],
      HostPlatform.windows => env['RUST_BROWSER_WINDOWS_WEBVIEW'],
      HostPlatform.linux => env['RUST_BROWSER_LINUX_WEBVIEW'],
      HostPlatform.macOS => env['RUST_BROWSER_MACOS_WEBVIEW'],
      HostPlatform.iOS || HostPlatform.other => null,
    };
    final value = raw?.trim().toLowerCase();
    if (value == null || value.isEmpty) return null;
    switch (platform) {
      case HostPlatform.android:
        if (value == 'geckoview' || value == 'android_geckoview') {
          return PlatformWebViewKind.androidGeckoView;
        }
        if (value == 'webview' || value == 'android_webview') {
          return PlatformWebViewKind.androidWebView;
        }
        break;
      case HostPlatform.windows:
        if (value == 'webview2' || value == 'windows_webview2') {
          return PlatformWebViewKind.windowsWebView2;
        }
        break;
      case HostPlatform.linux:
        if (value == 'cef' || value == 'linux_cef') {
          return PlatformWebViewKind.linuxCEF;
        }
        if (value == 'webkitgtk' || value == 'webkit' || value == 'linux_webkitgtk') {
          return PlatformWebViewKind.linuxWebKitGTK;
        }
        break;
      case HostPlatform.macOS:
        if (value == 'wkwebview' || value == 'macos_wkwebview') {
          return PlatformWebViewKind.macosWKWebView;
        }
        break;
      case HostPlatform.iOS:
      case HostPlatform.other:
        break;
    }
    return PlatformWebViewKind.tryParse(value);
  }

  /// Availability hints from environment/compile flags. Real deployments
  /// should use the MethodChannel probe instead.
  static Set<PlatformWebViewKind> _availabilityHints(
    Map<String, String> env,
  ) {
    final result = <PlatformWebViewKind>{};
    final runtimeRaw = [
      env['RUST_BROWSER_WEBVIEW_RUNTIME'],
      env['RUST_BROWSER_WEBVIEW_AVAILABLE_KINDS'],
      env['RUST_BROWSER_WEBVIEW_KINDS'],
    ].whereType<String>().join(',');
    for (final token in runtimeRaw.split(',')) {
      final value = token.trim().toLowerCase();
      if (value.isEmpty) continue;
      if (value == '1' || value == 'true' || value == 'yes' || value == 'all') {
        // "all" is expanded by callers to the platform's supported kinds.
        result.addAll(PlatformWebViewKind.values);
      } else {
        final kind = PlatformWebViewKind.tryParse(value);
        if (kind != null) result.add(kind);
      }
    }
    if (_compiledNativeWebView) {
      result.addAll(PlatformWebViewKind.values);
    }
    final compiledKind = PlatformWebViewKind.tryParse(_compiledWebViewKind);
    if (compiledKind != null) result.add(compiledKind);
    return result;
  }

  static Map<String, String> _currentEnvironment() {
    try {
      return Platform.environment;
    } catch (_) {
      return const {};
    }
  }
}

/// Normalizes a hostname: lowercase, trimmed, no trailing dot.
String normalizeHost(String value) {
  var host = value.trim().toLowerCase();
  if (host.endsWith('.')) host = host.substring(0, host.length - 1);
  return host;
}

/// Extracts a normalized hostname from a URL or returns an empty string.
String hostOfUrl(String urlOrHost) {
  var raw = urlOrHost.trim();
  if (raw.isEmpty) return '';
  if (raw.contains('://')) {
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty) return '';
    return normalizeHost(uri.host);
  }
  // Bare host, possibly with path/port.
  if (raw.contains('/')) {
    raw = raw.split('/').first;
  }
  if (raw.contains('@')) {
    raw = raw.split('@').last;
  }
  if (raw.startsWith('[')) {
    final end = raw.indexOf(']');
    if (end > 0) return normalizeHost(raw.substring(0, end + 1));
  }
  if (raw.contains(':')) {
    raw = raw.split(':').first;
  }
  return normalizeHost(raw);
}

/// Backwards/ergonomic alias for [hostOfUrl].
String extractHost(String urlOrHost) => hostOfUrl(urlOrHost);

String _normalizeRulePattern(String pattern) => pattern.trim().toLowerCase();

String _globToRegExp(String glob, {bool questionWildcard = false}) {
  final buffer = StringBuffer('^');
  for (final rune in glob.runes) {
    final ch = String.fromCharCode(rune);
    if (ch == '*') {
      buffer.write('.*');
    } else if (ch == '?' && questionWildcard) {
      buffer.write('.');
    } else {
      buffer.write(RegExp.escape(ch));
    }
  }
  buffer.write(r'$');
  return buffer.toString();
}

/// A persisted per-site engine mode override.
///
/// Patterns can be:
/// * exact host: `example.com`
/// * wildcard subdomain: `*.example.com` (matches subdomains, not apex)
/// * host glob: `www.*.example.*`, `ads?.example.com`
/// * URL glob: `https://example.com/app/*`
class SiteEngineRule {
  const SiteEngineRule({
    required this.pattern,
    required this.mode,
    required this.createdAt,
    required this.updatedAt,
    this.reason = 'Manual site override',
    this.webViewKind,
  });

  final String pattern;
  final EngineMode mode;
  final String reason;
  final PlatformWebViewKind? webViewKind;
  final DateTime createdAt;
  final DateTime updatedAt;

  String get normalizedPattern => _normalizeRulePattern(pattern);

  bool get isUrlPattern => normalizedPattern.contains('://');
  bool get isWildcard =>
      normalizedPattern.contains('*') || normalizedPattern.contains('?');

  SiteEngineRule copyWith({
    String? pattern,
    EngineMode? mode,
    String? reason,
    PlatformWebViewKind? webViewKind,
    bool clearWebViewKind = false,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return SiteEngineRule(
      pattern: pattern ?? this.pattern,
      mode: mode ?? this.mode,
      reason: reason ?? this.reason,
      webViewKind:
          clearWebViewKind ? null : (webViewKind ?? this.webViewKind),
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  /// Higher specificity wins. Longer literal patterns beat shorter ones and
  /// exact host rules beat globs of the same literal length.
  int get specificity {
    final p = normalizedPattern;
    var literal = p.replaceAll('*', '');
    if (p.contains('://')) {
      final schemeEnd = p.indexOf('://');
      literal = literal.replaceAll('?', '').substring(schemeEnd + 3);
      final slash = literal.indexOf('/');
      // A URL path pattern is more specific than a host-only wildcard of the
      // same literal length.
      return literal.length * 1000 + (slash >= 0 ? 1000 : 0) + p.length;
    }
    final exactHost = !p.contains('*') && !p.contains('?');
    literal = literal.replaceAll('?', '');
    return literal.length * 1000 + (exactHost ? 2000 : 0) + p.length;
  }

  bool matchesUrl(String urlOrHost) {
    final p = normalizedPattern;
    if (p.isEmpty) return false;
    if (p.contains('://')) {
      final raw = urlOrHost.trim().toLowerCase();
      if (!raw.contains('://')) return false;
      final normalizedUrl = _stripFragment(raw);
      final regex = RegExp(_globToRegExp(p));
      return regex.hasMatch(normalizedUrl);
    }

    final host = hostOfUrl(urlOrHost);
    if (host.isEmpty) return false;

    if (p.startsWith('*.')) {
      final suffix = p.substring(1); // ".example.com"
      return host.length > suffix.length && host.endsWith(suffix);
    }
    if (!p.contains('*') && !p.contains('?')) {
      return host == p;
    }
    return RegExp(_globToRegExp(p, questionWildcard: true)).hasMatch(host);
  }

  static String _stripFragment(String url) {
    final hash = url.indexOf('#');
    return hash >= 0 ? url.substring(0, hash) : url;
  }

  Map<String, dynamic> toJson() => {
        'pattern': pattern,
        'mode': mode.id,
        'reason': reason,
        if (webViewKind != null) 'webViewKind': webViewKind!.id,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'updatedAt': updatedAt.toUtc().toIso8601String(),
      };

  factory SiteEngineRule.fromJson(Map<String, dynamic> json) {
    final pattern = json['pattern']?.toString().trim();
    if (pattern == null || pattern.isEmpty) {
      throw const FormatException('SiteEngineRule.pattern is required');
    }
    final mode = EngineMode.tryParse(json['mode']);
    if (mode == null) {
      throw FormatException('Invalid SiteEngineRule.mode: ${json['mode']}');
    }
    final createdRaw = json['createdAt']?.toString();
    final updatedRaw = json['updatedAt']?.toString();
    final now = DateTime.now().toUtc();
    final createdAt = createdRaw == null
        ? now
        : (DateTime.tryParse(createdRaw)?.toUtc() ?? now);
    final updatedAt = updatedRaw == null
        ? createdAt
        : (DateTime.tryParse(updatedRaw)?.toUtc() ?? createdAt);
    final kindRaw = json['webViewKind'];
    return SiteEngineRule(
      pattern: _normalizeRulePattern(pattern),
      mode: mode,
      reason: json['reason']?.toString() ?? 'Manual site override',
      webViewKind: kindRaw == null ? null : PlatformWebViewKind.tryParse(kindRaw),
      createdAt: createdAt,
      updatedAt: updatedAt,
    );
  }

  @override
  String toString() =>
      'SiteEngineRule($pattern -> ${mode.id}${webViewKind == null ? '' : '/${webViewKind!.id}'})';
}

/// Why an automatic fallback was triggered.
enum FallbackTrigger {
  cloudflareChallenge('cloudflare_challenge', 'HTTP 403 / Cloudflare challenge'),
  challengeTitle('challenge_title', 'Challenge or CAPTCHA page title'),
  captcha('captcha', 'reCAPTCHA / human verification'),
  unsupportedJs('unsupported_js', 'Unsupported JavaScript error'),
  engineFailure('engine_failure', 'Rust engine load failure'),
  emptyDocument('empty_document', 'Empty or blank document'),
  knownSpaHost('known_spa_host', 'Known SPA host'),
  repeatedFailures('repeated_failures', 'Repeated engine failures (cooldown)');

  const FallbackTrigger(this.id, this.label);

  final String id;
  final String label;

  static FallbackTrigger? tryParse(Object? value) {
    final raw = value?.toString().trim().toLowerCase();
    if (raw == null || raw.isEmpty) return null;
    for (final trigger in FallbackTrigger.values) {
      if (trigger.id == raw || trigger.name.toLowerCase() == raw) {
        return trigger;
      }
    }
    return null;
  }
}

/// Result of checking the automatic fallback signals.
class FallbackAssessment {
  const FallbackAssessment({
    required this.shouldFallback,
    this.trigger,
    this.reason,
  });

  static const FallbackAssessment none = FallbackAssessment(shouldFallback: false);

  final bool shouldFallback;
  final FallbackTrigger? trigger;
  final String? reason;
}

/// The resolution of the policy for one URL/context.
class EngineModeDecision {
  const EngineModeDecision({
    required this.mode,
    required this.reason,
    required this.fallback,
    this.kind,
    this.host,
    this.rulePattern,
    this.trigger,
  });

  final EngineMode mode;
  final PlatformWebViewKind? kind;
  final String reason;
  final bool fallback;
  final String? host;
  final String? rulePattern;
  final FallbackTrigger? trigger;

  bool get isExplicitRule => rulePattern != null;

  EngineModeDecision copyWith({
    EngineMode? mode,
    PlatformWebViewKind? kind,
    bool clearKind = false,
    String? reason,
    bool? fallback,
    String? host,
    String? rulePattern,
    bool clearRulePattern = false,
    FallbackTrigger? trigger,
    bool clearTrigger = false,
  }) {
    return EngineModeDecision(
      mode: mode ?? this.mode,
      kind: clearKind ? null : (kind ?? this.kind),
      reason: reason ?? this.reason,
      fallback: fallback ?? this.fallback,
      host: host ?? this.host,
      rulePattern:
          clearRulePattern ? null : (rulePattern ?? this.rulePattern),
      trigger: clearTrigger ? null : (trigger ?? this.trigger),
    );
  }

  Map<String, dynamic> toJson() => {
        'mode': mode.id,
        if (kind != null) 'kind': kind!.id,
        'reason': reason,
        'fallback': fallback,
        if (host != null) 'host': host,
        if (rulePattern != null) 'rulePattern': rulePattern,
        if (trigger != null) 'trigger': trigger!.id,
      };

  factory EngineModeDecision.fromJson(Map<String, dynamic> json) {
    final mode = EngineMode.tryParse(json['mode']);
    if (mode == null) {
      throw FormatException('Invalid EngineModeDecision.mode: ${json['mode']}');
    }
    final kindRaw = json['kind'];
    final triggerRaw = json['trigger'];
    return EngineModeDecision(
      mode: mode,
      kind: kindRaw == null ? null : PlatformWebViewKind.tryParse(kindRaw),
      reason: json['reason']?.toString() ?? '',
      fallback: json['fallback'] == true,
      host: json['host']?.toString(),
      rulePattern: json['rulePattern']?.toString(),
      trigger: triggerRaw == null ? null : FallbackTrigger.tryParse(triggerRaw),
    );
  }

  @override
  String toString() {
    return 'EngineModeDecision(mode: ${mode.id}, kind: ${kind?.id}, '
        'fallback: $fallback, reason: $reason)';
  }
}

/// Mutable per-host failure counter used to drive cooldown fallback.
class HostFailureState {
  HostFailureState({
    this.count = 0,
    this.firstFailureAt,
    this.lastFailureAt,
    this.cooldownUntil,
    this.lastReason,
  });

  int count;
  DateTime? firstFailureAt;
  DateTime? lastFailureAt;
  DateTime? cooldownUntil;
  String? lastReason;

  Map<String, dynamic> toJson() => {
        'count': count,
        if (firstFailureAt != null)
          'firstFailureAt': firstFailureAt!.toUtc().toIso8601String(),
        if (lastFailureAt != null)
          'lastFailureAt': lastFailureAt!.toUtc().toIso8601String(),
        if (cooldownUntil != null)
          'cooldownUntil': cooldownUntil!.toUtc().toIso8601String(),
        if (lastReason != null) 'lastReason': lastReason,
      };

  factory HostFailureState.fromJson(Map<String, dynamic> json) {
    DateTime? parseDate(Object? value) {
      if (value == null) return null;
      return DateTime.tryParse(value.toString())?.toUtc();
    }

    return HostFailureState(
      count: (json['count'] as num?)?.toInt() ?? 0,
      firstFailureAt: parseDate(json['firstFailureAt']),
      lastFailureAt: parseDate(json['lastFailureAt']),
      cooldownUntil: parseDate(json['cooldownUntil']),
      lastReason: json['lastReason']?.toString(),
    );
  }
}

/// Per-site engine mode policy with automatic fallback rules.
///
/// Resolution order for [decide]:
/// 1. Explicit per-site rule (longest / most specific match wins). An explicit
///    user choice always wins, including an explicit `rustEngine` choice.
/// 2. If automatic fallback is disabled, `rustEngine`.
/// 3. Per-host failure cooldown (`repeatedFailures`).
/// 4. Live fallback signals (403/Cloudflare, challenge title, CAPTCHA,
///    unsupported JS error, empty document, known SPA host, forced failure).
/// 5. Default `rustEngine`.
class EngineModePolicy {
  EngineModePolicy({
    bool automaticFallbackEnabled = true,
    this.failureThreshold = 2,
    this.cooldownDuration = const Duration(minutes: 10),
    List<SiteEngineRule> rules = const [],
    DateTime Function()? clock,
    PlatformWebViewCapabilities? capabilities,
    this.spaHostsTriggerFallback = true,
  })  : _automaticFallbackEnabled = automaticFallbackEnabled,
        _clock = clock ?? DateTime.now,
        _capabilities = capabilities {
    for (final rule in rules) {
      _rules[_normalizeRulePattern(rule.pattern)] = rule;
    }
  }

  final int failureThreshold;
  final Duration cooldownDuration;
  final bool spaHostsTriggerFallback;
  final DateTime Function() _clock;
  PlatformWebViewCapabilities? _capabilities;

  bool _automaticFallbackEnabled;
  final Map<String, SiteEngineRule> _rules = {};
  final Map<String, HostFailureState> _failures = {};
  PlatformWebViewCapabilities? _lazyDefaultCapabilities;

  PlatformWebViewCapabilities? get capabilities => _capabilities;
  set capabilities(PlatformWebViewCapabilities? value) =>
      _capabilities = value;

  bool get automaticFallbackEnabled => _automaticFallbackEnabled;
  set automaticFallbackEnabled(bool value) =>
      _automaticFallbackEnabled = value;

  DateTime get _now => _clock();

  List<SiteEngineRule> get rules => List.unmodifiable(
        _rules.values.toList()
          ..sort((a, b) => a.pattern.compareTo(b.pattern)),
      );

  Map<String, HostFailureState> get failureStates => Map.unmodifiable(
        _failures.map((k, v) => MapEntry(k, HostFailureState.fromJson(v.toJson()))),
      );

  PlatformWebViewCapabilities get _effectiveCapabilities {
    final configured = _capabilities;
    if (configured != null) return configured;
    return _lazyDefaultCapabilities ??=
        PlatformWebViewCapabilities.forPlatform(HostPlatform.current());
  }

  PlatformWebViewKind? _resolveKind(PlatformWebViewKind? requested) {
    final caps = _effectiveCapabilities;
    if (requested != null) {
      // Preserve an explicitly requested/supported kind; HybridEngineHost
      // downgrades to the preferred available kind or system browser.
      if (caps.isSupported(requested) || caps.isAvailable(requested)) {
        return requested;
      }
      if (caps.hasNativeWebView) return caps.preferredKind;
      return caps.recommendedKind() ?? requested;
    }
    if (caps.hasNativeWebView) return caps.preferredKind;
    return caps.recommendedKind();
  }

  // ---------------------------------------------------------------------------
  // Site rules
  // ---------------------------------------------------------------------------

  SiteEngineRule? ruleForPattern(String pattern) {
    return _rules[_normalizeRulePattern(pattern)];
  }

  /// Returns the most specific rule matching [urlOrHost], or null.
  SiteEngineRule? ruleForUrl(String urlOrHost) {
    SiteEngineRule? best;
    for (final rule in _rules.values) {
      if (!rule.matchesUrl(urlOrHost)) continue;
      if (best == null || _isMoreSpecific(rule, best)) {
        best = rule;
      }
    }
    return best;
  }

  static bool _isMoreSpecific(SiteEngineRule candidate, SiteEngineRule current) {
    if (candidate.specificity != current.specificity) {
      return candidate.specificity > current.specificity;
    }
    if (candidate.updatedAt.isAfter(current.updatedAt)) return true;
    if (candidate.updatedAt.isBefore(current.updatedAt)) return false;
    return candidate.pattern.compareTo(current.pattern) < 0;
  }

  /// Adds or replaces a rule for [pattern]. If the pattern already existed its
  /// original `createdAt` is preserved.
  SiteEngineRule setSiteRule(
    String pattern,
    EngineMode mode, {
    String? reason,
    PlatformWebViewKind? webViewKind,
    DateTime? now,
  }) {
    final normalized = _normalizeRulePattern(pattern);
    if (normalized.isEmpty) {
      throw ArgumentError.value(pattern, 'pattern', 'Pattern must not be empty');
    }
    final timestamp = (now ?? _now).toUtc();
    final existing = _rules[normalized];
    final rule = SiteEngineRule(
      pattern: normalized,
      mode: mode,
      reason: reason ?? 'Manual override: ${mode.label}',
      webViewKind: webViewKind,
      createdAt: existing?.createdAt ?? timestamp,
      updatedAt: timestamp,
    );
    _rules[normalized] = rule;
    return rule;
  }

  /// Sets an exact-host rule for [urlOrHost].
  SiteEngineRule setSiteModeForUrl(
    String urlOrHost,
    EngineMode mode, {
    String? reason,
    PlatformWebViewKind? webViewKind,
    DateTime? now,
  }) {
    final host = hostOfUrl(urlOrHost);
    if (host.isEmpty) {
      throw ArgumentError.value(urlOrHost, 'urlOrHost', 'Cannot determine host');
    }
    return setSiteRule(
      host,
      mode,
      reason: reason ?? 'Manual override: ${mode.label} for $host',
      webViewKind: webViewKind,
      now: now,
    );
  }

  /// Manual switch alias: switches the current site to [mode] and persists it
  /// as an explicit override.
  SiteEngineRule switchMode(
    String urlOrHost,
    EngineMode mode, {
    String? reason,
    PlatformWebViewKind? webViewKind,
  }) {
    return setSiteModeForUrl(
      urlOrHost,
      mode,
      reason: reason ?? 'Manual switch to ${mode.label}',
      webViewKind: webViewKind,
    );
  }

  bool clearSiteRule(String pattern) {
    return _rules.remove(_normalizeRulePattern(pattern)) != null;
  }

  /// Removes the exact-host override for [urlOrHost]. Wildcard rules are left
  /// untouched.
  bool clearSiteRuleForUrl(String urlOrHost) {
    final host = hostOfUrl(urlOrHost);
    if (host.isEmpty) return false;
    return _rules.remove(host) != null;
  }

  /// Removes every rule matching [urlOrHost]; returns how many were removed.
  int clearMatchingRulesForUrl(String urlOrHost) {
    final toRemove = _rules.values
        .where((rule) => rule.matchesUrl(urlOrHost))
        .map((rule) => rule.normalizedPattern)
        .toList();
    for (final key in toRemove) {
      _rules.remove(key);
    }
    return toRemove.length;
  }

  /// Clears the per-site override so the automatic policy applies again.
  bool useAutomaticFallbackForUrl(String urlOrHost) =>
      clearSiteRuleForUrl(urlOrHost);

  // ---------------------------------------------------------------------------
  // Automatic fallback
  // ---------------------------------------------------------------------------

  static const Set<String> knownSpaHosts = {
    'docs.google.com',
    'drive.google.com',
    'mail.google.com',
    'maps.google.com',
    'meet.google.com',
    'calendar.google.com',
    'photos.google.com',
    'outlook.office.com',
    'office.com',
    'www.office.com',
    'teams.microsoft.com',
    'web.whatsapp.com',
    'web.telegram.org',
    'app.slack.com',
    'open.spotify.com',
    'github.com',
    'gitlab.com',
    'chatgpt.com',
    'claude.ai',
    'www.notion.so',
    'www.figma.com',
    'www.canva.com',
  };

  static const Set<String> knownSpaDomains = {
    'youtube.com',
    'twitter.com',
    'x.com',
    'instagram.com',
    'facebook.com',
    'reddit.com',
    'discord.com',
    'whatsapp.com',
    'telegram.org',
    'notion.so',
    'figma.com',
    'slack.com',
    'netflix.com',
    'spotify.com',
    'canva.com',
    'linkedin.com',
    'chatgpt.com',
    'claude.ai',
  };

  static const List<String> _challengeTitleSignals = [
    'just a moment',
    'checking your browser',
    'attention required',
    'verify you are human',
    'are you a robot',
    'challenge required',
    'security check',
    'ddos-guard',
    'cloudflare',
    'access denied',
    'cf-chl',
  ];

  static const List<String> _captchaSignals = [
    'captcha',
    'recaptcha',
    "i'm not a robot",
    'i am not a robot',
    'hcaptcha',
    'human verification',
  ];

  static const List<String> _unsupportedJsSignals = [
    'unsupported',
    'not supported',
    'not implemented',
    'engine failed',
    'webassembly',
    'wasm',
    'syntaxerror',
    'unexpected token',
    'module script',
    'es module',
    'esmodule',
    'dynamic import',
    'import(',
    'bigint',
    'resizeobserver',
    'intersectionobserver',
    'out of memory',
    'fatal',
  ];

  static bool isKnownSpaHost(String urlOrHost) {
    final host = hostOfUrl(urlOrHost);
    if (host.isEmpty) return false;
    if (knownSpaHosts.contains(host)) return true;
    for (final domain in knownSpaDomains) {
      if (host == domain || host.endsWith('.$domain')) return true;
    }
    return false;
  }

  static bool _containsAny(String haystack, List<String> needles) {
    for (final needle in needles) {
      if (haystack.contains(needle)) return true;
    }
    return false;
  }

  /// Evaluates the live automatic fallback signals.
  FallbackAssessment assessFallback({
    int? statusCode,
    String? title,
    String? jsError,
    int? htmlLength,
    String? url,
    bool forceFailure = false,
  }) {
    if (forceFailure) {
      return const FallbackAssessment(
        shouldFallback: true,
        trigger: FallbackTrigger.engineFailure,
        reason: 'Rust engine failed to load the page',
      );
    }
    if (statusCode == 403) {
      return const FallbackAssessment(
        shouldFallback: true,
        trigger: FallbackTrigger.cloudflareChallenge,
        reason: 'HTTP 403 challenge/forbidden response',
      );
    }

    final lowerTitle = (title ?? '').trim().toLowerCase();
    if (lowerTitle.isNotEmpty) {
      if (_containsAny(lowerTitle, _captchaSignals)) {
        return FallbackAssessment(
          shouldFallback: true,
          trigger: FallbackTrigger.captcha,
          reason: 'Page title indicates CAPTCHA/verification: "$title"',
        );
      }
      if (_containsAny(lowerTitle, _challengeTitleSignals)) {
        return FallbackAssessment(
          shouldFallback: true,
          trigger: FallbackTrigger.challengeTitle,
          reason: 'Challenge page title: "$title"',
        );
      }
    }

    final lowerError = (jsError ?? '').trim().toLowerCase();
    if (lowerError.isNotEmpty &&
        _containsAny(lowerError, _unsupportedJsSignals)) {
      return FallbackAssessment(
        shouldFallback: true,
        trigger: FallbackTrigger.unsupportedJs,
        reason: 'Unsupported JavaScript feature: "${jsError!.trim()}"',
      );
    }

    if (htmlLength != null && htmlLength < 32) {
      return FallbackAssessment(
        shouldFallback: true,
        trigger: FallbackTrigger.emptyDocument,
        reason: 'Empty or blank HTML document ($htmlLength bytes)',
      );
    }

    if (spaHostsTriggerFallback && url != null && isKnownSpaHost(url)) {
      return FallbackAssessment(
        shouldFallback: true,
        trigger: FallbackTrigger.knownSpaHost,
        reason: 'Known SPA host ${hostOfUrl(url)} needs a full browser engine',
      );
    }

    return FallbackAssessment.none;
  }

  /// Positional convenience wrapper for the automatic signal check.
  bool shouldFallback(
    int? statusCode,
    String? title,
    String? jsError,
    int? htmlLength, {
    String? url,
    bool forceFailure = false,
  }) {
    return assessFallback(
      statusCode: statusCode,
      title: title,
      jsError: jsError,
      htmlLength: htmlLength,
      url: url,
      forceFailure: forceFailure,
    ).shouldFallback;
  }

  /// Automatic fallback preview that also includes the failure cooldown.
  FallbackAssessment previewAutomaticFor(
    String url, {
    int? statusCode,
    String? title,
    String? jsError,
    int? htmlLength,
    bool forceFailure = false,
  }) {
    if (!_automaticFallbackEnabled) return FallbackAssessment.none;
    final host = hostOfUrl(url);
    if (host.isNotEmpty && isInCooldown(host)) {
      final state = _failures[host]!;
      return FallbackAssessment(
        shouldFallback: true,
        trigger: FallbackTrigger.repeatedFailures,
        reason: 'Engine failed ${state.count} times on $host; cooldown active',
      );
    }
    return assessFallback(
      statusCode: statusCode,
      title: title,
      jsError: jsError,
      htmlLength: htmlLength,
      url: url,
      forceFailure: forceFailure,
    );
  }

  // ---------------------------------------------------------------------------
  // Failure counters and cooldown
  // ---------------------------------------------------------------------------

  String _failureKey(String urlOrHost) {
    final host = hostOfUrl(urlOrHost);
    return host.isEmpty ? urlOrHost.trim().toLowerCase() : host;
  }

  HostFailureState recordFailure(String urlOrHost, {String? reason}) {
    final key = _failureKey(urlOrHost);
    final now = _now;
    final state = _failures.putIfAbsent(key, () => HostFailureState());
    // Start a fresh window if a previous cooldown expired.
    if (state.cooldownUntil != null && !now.isBefore(state.cooldownUntil!)) {
      state
        ..count = 0
        ..cooldownUntil = null
        ..firstFailureAt = null;
    }
    state.count += 1;
    state.firstFailureAt ??= now;
    state.lastFailureAt = now;
    state.lastReason = reason;
    if (state.count >= failureThreshold) {
      state.cooldownUntil = now.add(cooldownDuration);
    }
    return HostFailureState.fromJson(state.toJson());
  }

  void recordSuccess(String urlOrHost) {
    _failures.remove(_failureKey(urlOrHost));
  }

  void clearFailures(String urlOrHost) {
    _failures.remove(_failureKey(urlOrHost));
  }

  void resetFailures() {
    _failures.clear();
  }

  int failureCountFor(String urlOrHost) {
    final key = _failureKey(urlOrHost);
    final state = _failures[key];
    if (state == null) return 0;
    if (state.cooldownUntil != null && !_now.isBefore(state.cooldownUntil!)) {
      _failures.remove(key);
      return 0;
    }
    return state.count;
  }

  bool isInCooldown(String urlOrHost) {
    final key = _failureKey(urlOrHost);
    final state = _failures[key];
    if (state?.cooldownUntil == null) return false;
    if (_now.isBefore(state!.cooldownUntil!)) return true;
    _failures.remove(key);
    return false;
  }

  DateTime? cooldownUntilFor(String urlOrHost) {
    if (!isInCooldown(urlOrHost)) return null;
    return _failures[_failureKey(urlOrHost)]?.cooldownUntil;
  }

  // ---------------------------------------------------------------------------
  // Decisions
  // ---------------------------------------------------------------------------

  EngineModeDecision decide(
    String url, {
    int? statusCode,
    String? title,
    String? jsError,
    int? htmlLength,
    bool forceFailure = false,
  }) {
    final host = hostOfUrl(url);
    final rule = ruleForUrl(url);
    if (rule != null) {
      final kind = rule.mode == EngineMode.platformWebView
          ? _resolveKind(rule.webViewKind)
          : null;
      return EngineModeDecision(
        mode: rule.mode,
        kind: kind,
        reason: rule.reason,
        fallback: false,
        host: host,
        rulePattern: rule.pattern,
      );
    }

    if (!_automaticFallbackEnabled) {
      return EngineModeDecision(
        mode: EngineMode.rustEngine,
        reason: 'Automatic fallback disabled; using Rust engine',
        fallback: false,
        host: host,
      );
    }

    if (host.isNotEmpty && isInCooldown(host)) {
      final state = _failures[host]!;
      return EngineModeDecision(
        mode: EngineMode.platformWebView,
        kind: _resolveKind(null),
        reason: 'Engine failed ${state.count} times on $host; '
            'automatic fallback cooldown active until '
            '${state.cooldownUntil!.toUtc().toIso8601String()}',
        fallback: true,
        host: host,
        trigger: FallbackTrigger.repeatedFailures,
      );
    }

    final assessment = assessFallback(
      statusCode: statusCode,
      title: title,
      jsError: jsError,
      htmlLength: htmlLength,
      url: url,
      forceFailure: forceFailure,
    );
    if (assessment.shouldFallback) {
      return EngineModeDecision(
        mode: EngineMode.platformWebView,
        kind: _resolveKind(null),
        reason: assessment.reason ?? 'Automatic fallback',
        fallback: true,
        host: host,
        trigger: assessment.trigger,
      );
    }

    return EngineModeDecision(
      mode: EngineMode.rustEngine,
      reason: 'Default: Rust engine',
      fallback: false,
      host: host,
    );
  }

  // ---------------------------------------------------------------------------
  // Persistence
  // ---------------------------------------------------------------------------

  Map<String, dynamic> toJson() => {
        'version': 1,
        'automaticFallbackEnabled': _automaticFallbackEnabled,
        'failureThreshold': failureThreshold,
        'cooldownSeconds': cooldownDuration.inSeconds,
        'spaHostsTriggerFallback': spaHostsTriggerFallback,
        'rules': rules.map((rule) => rule.toJson()).toList(),
        'failures': {
          for (final entry in _failures.entries)
            entry.key: entry.value.toJson(),
        },
      };

  String toJsonString({bool pretty = false}) {
    final json = toJson();
    return pretty
        ? const JsonEncoder.withIndent('  ').convert(json)
        : jsonEncode(json);
  }

  factory EngineModePolicy.fromJson(
    Map<String, dynamic> json, {
    DateTime Function()? clock,
    PlatformWebViewCapabilities? capabilities,
  }) {
    final rawRules = json['rules'];
    final rules = <SiteEngineRule>[];
    if (rawRules is List) {
      for (final item in rawRules) {
        if (item is Map) {
          rules.add(SiteEngineRule.fromJson(
            Map<String, dynamic>.from(item),
          ));
        }
      }
    }
    final threshold = (json['failureThreshold'] as num?)?.toInt() ?? 2;
    final cooldownSeconds =
        (json['cooldownSeconds'] as num?)?.toInt() ?? 600;
    final policy = EngineModePolicy(
      automaticFallbackEnabled: json['automaticFallbackEnabled'] != false,
      failureThreshold: threshold < 1 ? 1 : threshold,
      cooldownDuration: Duration(seconds: cooldownSeconds < 0 ? 0 : cooldownSeconds),
      rules: rules,
      clock: clock,
      capabilities: capabilities,
      spaHostsTriggerFallback: json['spaHostsTriggerFallback'] != false,
    );
    final rawFailures = json['failures'];
    if (rawFailures is Map) {
      for (final entry in rawFailures.entries) {
        final value = entry.value;
        if (value is Map) {
          policy._failures[entry.key.toString()] =
              HostFailureState.fromJson(Map<String, dynamic>.from(value));
        }
      }
    }
    return policy;
  }

  factory EngineModePolicy.fromJsonString(
    String source, {
    DateTime Function()? clock,
    PlatformWebViewCapabilities? capabilities,
  }) {
    final decoded = jsonDecode(source);
    if (decoded is! Map) {
      throw const FormatException('EngineModePolicy JSON must be an object');
    }
    return EngineModePolicy.fromJson(
      Map<String, dynamic>.from(decoded),
      clock: clock,
      capabilities: capabilities,
    );
  }
}
