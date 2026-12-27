import 'package:flutter/material.dart';

import '../platform/engine_mode.dart';
import '../platform/webview_bridge.dart'
    show SystemBrowserFallback, kWebViewChannelName;

const Color _kSheetBg = Color(0xFF11161D);
const Color _kCardBg = Color(0xFF1A212B);
const Color _kCardSelected = Color(0xFF1E2C44);
const Color _kAccent = Color(0xFF4F8CFF);
const Color _kBorder = Color(0xFF2A3441);
const Color _kText = Color(0xFFC9D4E3);
const Color _kMuted = Color(0xFF8B98A9);
const Color _kWarn = Color(0xFFFFB454);

/// Opens the per-site engine mode sheet.
///
/// [onApply] receives the effective [EngineModeDecision] after the policy has
/// been updated (automatic fallback toggle, explicit site override or cleared
/// override). The caller is responsible for switching the active renderer and
/// persisting `policy.toJsonString()`.
Future<void> showEngineModeSheet(
  BuildContext context, {
  required String currentUrl,
  required EngineModePolicy policy,
  required Future<void> Function(EngineModeDecision) onApply,
  PlatformWebViewCapabilities? capabilities,
}) {
  final resolvedCaps = capabilities ??
      policy.capabilities ??
      PlatformWebViewCapabilities.forPlatform(HostPlatform.current());
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: _kSheetBg,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
    ),
    builder: (_) => EngineModeSheet(
      currentUrl: currentUrl,
      policy: policy,
      onApply: onApply,
      capabilities: resolvedCaps,
    ),
  );
}

/// Standalone sheet widget; also usable directly in widget tests.
class EngineModeSheet extends StatefulWidget {
  const EngineModeSheet({
    super.key,
    required this.currentUrl,
    required this.policy,
    required this.onApply,
    required this.capabilities,
  });

  final String currentUrl;
  final EngineModePolicy policy;
  final Future<void> Function(EngineModeDecision) onApply;
  final PlatformWebViewCapabilities capabilities;

  @override
  State<EngineModeSheet> createState() => _EngineModeSheetState();
}

class _EngineModeSheetState extends State<EngineModeSheet> {
  late final String _host;
  late EngineMode? _selectedMode; // null = automatic (no exact-site override)
  late bool _autoFallback;
  late final EngineModeDecision _currentDecision;
  late final FallbackAssessment _preview;
  late final int _failureCount;
  late final DateTime? _cooldownUntil;
  late final SiteEngineRule? _matchingRule;

  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _host = hostOfUrl(widget.currentUrl);
    _autoFallback = widget.policy.automaticFallbackEnabled;
    _matchingRule = widget.policy.ruleForUrl(widget.currentUrl);
    _selectedMode = _matchingRule == null || _matchingRule.isWildcard
        ? null
        : _matchingRule.mode;
    _currentDecision = widget.policy.decide(widget.currentUrl);
    _preview = widget.policy.previewAutomaticFor(widget.currentUrl);
    _failureCount = widget.policy.failureCountFor(widget.currentUrl);
    _cooldownUntil = widget.policy.cooldownUntilFor(widget.currentUrl);
  }

  EngineMode get _effectiveCurrentMode => _currentDecision.mode;

  String _subtitleFor(EngineMode mode) {
    switch (mode) {
      case EngineMode.rustEngine:
        return 'Default renderer. HTML/DOM/layout stays in the Rust engine.';
      case EngineMode.platformWebView:
        final preferred = widget.capabilities.availableKind(
          requested: widget.capabilities.recommendedKind(),
        );
        if (preferred != null) {
          return 'Native ${preferred.label} (${preferred.id}) via '
              '$kWebViewChannelName.';
        }
        return 'No native WebView plugin detected on '
            '${widget.capabilities.platform.label}; applies as system browser.';
      case EngineMode.systemBrowser:
        return 'Open the URL outside the app — '
            '${SystemBrowserFallback(platform: widget.capabilities.platform).commandSummary}.';
    }
  }

  Future<void> _apply() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      widget.policy.automaticFallbackEnabled = _autoFallback;
      final mode = _selectedMode;
      if (mode == null) {
        widget.policy.clearSiteRuleForUrl(widget.currentUrl);
      } else if (_host.isNotEmpty) {
        widget.policy.setSiteModeForUrl(
          widget.currentUrl,
          mode,
          reason: 'User selected ${mode.label} for $_host',
          webViewKind: mode == EngineMode.platformWebView
              ? widget.capabilities.recommendedKind()
              : null,
        );
      }
      var decision = widget.policy.decide(widget.currentUrl);
      if (decision.mode == EngineMode.platformWebView) {
        final kind = widget.capabilities.availableKind(
              requested: decision.kind,
            ) ??
            decision.kind ??
            widget.capabilities.recommendedKind();
        decision = decision.copyWith(kind: kind);
      }
      await widget.onApply(decision);
      if (!mounted) return;
      Navigator.of(context).maybePop();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  Widget _currentModeChip(EngineMode mode) {
    final active = _effectiveCurrentMode == mode;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: active ? _kAccent.withValues(alpha: 0.20) : _kCardBg,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: active ? _kAccent : _kBorder),
      ),
      child: Text(
        mode.label,
        style: TextStyle(
          color: active ? Colors.white : _kMuted,
          fontSize: 11.5,
          fontWeight: active ? FontWeight.w600 : FontWeight.w400,
        ),
      ),
    );
  }

  Widget _modeOption({
    required Key key,
    required String title,
    required String subtitle,
    required IconData icon,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: selected ? _kCardSelected : _kCardBg,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          key: key,
          borderRadius: BorderRadius.circular(12),
          onTap: _busy ? null : onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: selected ? _kAccent : _kBorder,
                width: selected ? 1.5 : 1,
              ),
            ),
            child: Row(
              children: [
                Icon(icon, size: 19, color: selected ? _kAccent : _kMuted),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          color: _kText,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: const TextStyle(
                          color: _kMuted,
                          fontSize: 11.5,
                          height: 1.3,
                        ),
                      ),
                    ],
                  ),
                ),
                if (selected)
                  const Icon(Icons.check_circle, size: 19, color: _kAccent),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _sectionLabel(String text) {
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 8),
      child: Text(
        text.toUpperCase(),
        style: const TextStyle(
          color: _kMuted,
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.8,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final maxHeight = MediaQuery.sizeOf(context).height * 0.88;
    final hasHost = _host.isNotEmpty;
    return Theme(
      data: theme.copyWith(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: _kSheetBg,
      ),
      child: Material(
        color: _kSheetBg,
        child: SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(height: 10),
                Container(
                  width: 38,
                  height: 4,
                  decoration: BoxDecoration(
                    color: _kBorder,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(18, 14, 18, 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.public, color: _kAccent, size: 20),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                hasHost ? _host : widget.currentUrl,
                                key: const Key('engine_mode_host'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: _kText,
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          widget.currentUrl,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: _kMuted, fontSize: 11.5),
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            ...EngineMode.values.map(_currentModeChip),
                            if (_currentDecision.fallback)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 9,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: _kWarn.withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(20),
                                  border: Border.all(
                                    color: _kWarn.withValues(alpha: 0.6),
                                  ),
                                ),
                                child: const Text(
                                  'Auto fallback',
                                  style: TextStyle(
                                    color: _kWarn,
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _currentDecision.reason,
                          key: const Key('engine_mode_current_reason'),
                          style: const TextStyle(
                            color: _kMuted,
                            fontSize: 11.5,
                            height: 1.35,
                          ),
                        ),
                        if (_matchingRule != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              'Matched rule: ${_matchingRule.pattern}'
                              '${_matchingRule.isWildcard ? ' (wildcard)' : ''}',
                              style: const TextStyle(
                                color: _kAccent,
                                fontSize: 11,
                              ),
                            ),
                          ),
                        const SizedBox(height: 14),
                        _sectionLabel('Per-site engine choice'),
                        _modeOption(
                          key: const Key('engine_mode_option_automatic'),
                          title: 'Automatic (no site override)',
                          subtitle:
                              'Follow the automatic fallback policy for this site.',
                          icon: Icons.auto_mode,
                          selected: _selectedMode == null,
                          onTap: () => setState(() => _selectedMode = null),
                        ),
                        ...EngineMode.values.map(
                          (mode) => _modeOption(
                            key: Key('engine_mode_option_${mode.name}'),
                            title: mode.label,
                            subtitle: _subtitleFor(mode),
                            icon: switch (mode) {
                              EngineMode.rustEngine => Icons.memory,
                              EngineMode.platformWebView => Icons.web_asset,
                              EngineMode.systemBrowser => Icons.open_in_browser,
                            },
                            selected: _selectedMode == mode,
                            onTap: () => setState(() => _selectedMode = mode),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Material(
                          color: _kCardBg,
                          clipBehavior: Clip.antiAlias,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                            side: const BorderSide(color: _kBorder),
                          ),
                          child: SwitchListTile(
                            key: const Key('engine_mode_auto_fallback_switch'),
                            dense: true,
                            contentPadding:
                                const EdgeInsets.symmetric(horizontal: 12),
                            activeThumbColor: _kAccent,
                            title: const Text(
                              'Use automatic fallback',
                              style: TextStyle(
                                color: _kText,
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            subtitle: const Text(
                              'Switch to Platform WebView on engine failures, '
                              'Cloudflare/CAPTCHA challenges, unsupported JS or '
                              'known SPA hosts.',
                              style: TextStyle(
                                color: _kMuted,
                                fontSize: 11.5,
                                height: 1.3,
                              ),
                            ),
                            value: _autoFallback,
                            onChanged: _busy
                                ? null
                                : (value) =>
                                    setState(() => _autoFallback = value),
                          ),
                        ),
                        const SizedBox(height: 12),
                        _sectionLabel('Automatic fallback test info'),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: _kCardBg,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: _kBorder),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _preview.shouldFallback
                                    ? 'Would auto-switch now: ${_preview.reason}'
                                    : 'No automatic fallback signal for the current URL.',
                                key: const Key('engine_mode_preview'),
                                style: TextStyle(
                                  color: _preview.shouldFallback
                                      ? _kWarn
                                      : _kText,
                                  fontSize: 12,
                                  height: 1.35,
                                  fontWeight: _preview.shouldFallback
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                ),
                              ),
                              const SizedBox(height: 6),
                              const Text(
                                'Signals: HTTP 403 / challenge titles · '
                                'reCAPTCHA · unsupported JS error · empty HTML · '
                                'known SPA hosts · repeated failure cooldown.',
                                style: TextStyle(
                                  color: _kMuted,
                                  fontSize: 11,
                                  height: 1.35,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                _cooldownUntil != null
                                    ? 'Failure cooldown active: $_failureCount '
                                        'failure(s), until '
                                        '${_cooldownUntil.toUtc().toIso8601String()}'
                                    : 'Failure counter: $_failureCount / '
                                        '${widget.policy.failureThreshold} '
                                        '(cooldown ${widget.policy.cooldownDuration.inSeconds}s)',
                                style: const TextStyle(
                                  color: _kMuted,
                                  fontSize: 11,
                                  height: 1.35,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                widget.capabilities.hasNativeWebView
                                    ? 'Native WebView available: '
                                        '${widget.capabilities.availableKinds.map((k) => k.id).join(', ')}'
                                    : 'Native WebView unavailable on '
                                        '${widget.capabilities.platform.label} — '
                                        'Platform WebView falls back to the system browser.',
                                key: const Key('engine_mode_capabilities'),
                                style: TextStyle(
                                  color: widget.capabilities.hasNativeWebView
                                      ? _kText
                                      : _kWarn,
                                  fontSize: 11,
                                  height: 1.35,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (!hasHost)
                          const Padding(
                            padding: EdgeInsets.only(top: 10),
                            child: Text(
                              'This URL has no host, so per-site overrides '
                              'cannot be saved.',
                              style: TextStyle(color: _kWarn, fontSize: 11.5),
                            ),
                          ),
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: Text(
                              _error!,
                              style: const TextStyle(
                                color: Color(0xFFFF6B6B),
                                fontSize: 11.5,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
                  decoration: const BoxDecoration(
                    border: Border(top: BorderSide(color: _kBorder)),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextButton(
                          key: const Key('engine_mode_cancel'),
                          onPressed: _busy
                              ? null
                              : () => Navigator.of(context).maybePop(),
                          child: const Text(
                            'Cancel',
                            style: TextStyle(color: _kMuted),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        flex: 2,
                        child: FilledButton(
                          key: const Key('engine_mode_apply'),
                          style: FilledButton.styleFrom(
                            backgroundColor: _kAccent,
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                          ),
                          onPressed: _busy || !hasHost ? null : _apply,
                          child: _busy
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Text(
                                  'Save & apply',
                                  style: TextStyle(fontWeight: FontWeight.w600),
                                ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
