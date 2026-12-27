import 'package:flutter/material.dart';

import 'permissions.dart';
import 'player_ui.dart' show kAccent;

const Color _kSheetPanel = Color(0xFF1B2430);
const Color _kSheetCard = Color(0xFF161D26);
const Color _kSheetMuted = Color(0xFF8B98A9);
const Color _kSheetBorder = Color(0x22FFFFFF);
const Color _kAllowColor = Color(0xFF3DDC97);
const Color _kBlockColor = Color(0xFFFF6B6B);

/// Bottom sheet for managing per-site permissions and triggering the real
/// permission prompt flow.
///
/// Mutations are applied to a local copy and mirrored to the parent through
/// [onChanged] so the parent can persist them to `browser_data.json`.
class SitePermissionsSheet extends StatefulWidget {
  final List<SitePermission> initialPermissions;

  /// Origin of the page currently open in the active tab, or `null` when the
  /// active tab is on an internal page (`engine://home`, `engine://demo`).
  final String? currentOrigin;

  /// Called whenever the local permission list changes.
  final ValueChanged<List<SitePermission>> onChanged;

  /// Invokes the host's permission prompt/query flow and returns one of
  /// `allow`, `block`, or `cancel`.
  final Future<String> Function(String origin, String permission)?
      onRequestPermission;

  /// Site used by the "Test permission prompt" card when no real site is open.
  final String fallbackOrigin;

  const SitePermissionsSheet({
    super.key,
    required this.initialPermissions,
    this.currentOrigin,
    required this.onChanged,
    this.onRequestPermission,
    this.fallbackOrigin = 'https://example.com',
  });

  @override
  State<SitePermissionsSheet> createState() => _SitePermissionsSheetState();
}

class _SitePermissionsSheetState extends State<SitePermissionsSheet> {
  late List<SitePermission> _permissions;
  final TextEditingController _filterController = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    _permissions = List<SitePermission>.of(widget.initialPermissions);
  }

  @override
  void dispose() {
    _filterController.dispose();
    super.dispose();
  }

  void _apply(List<SitePermission> next) {
    setState(() => _permissions = next);
    widget.onChanged(next);
  }

  Future<void> _request(String origin, String permission) async {
    final callback = widget.onRequestPermission;
    if (callback == null) return;
    final decision = await callback(origin, permission);
    if (!mounted) return;
    if (decision == kPermissionDecisionAllow ||
        decision == kPermissionDecisionBlock) {
      final next = setSitePermission(
        _permissions,
        origin,
        permission,
        decision == kPermissionDecisionAllow
            ? PermissionState.allow
            : PermissionState.block,
      );
      setState(() => _permissions = next);
      widget.onChanged(next);
    } else {
      setState(() {});
    }
  }

  String get _testOrigin {
    final current = widget.currentOrigin?.trim() ?? '';
    if (current.isNotEmpty) return normalizePermissionOrigin(current);
    return normalizePermissionOrigin(widget.fallbackOrigin);
  }

  @override
  Widget build(BuildContext context) {
    final filtered = filterSitePermissions(_permissions, _query);
    final grouped = groupPermissionsByOrigin(filtered);
    final testOrigin = _testOrigin;
    final isCurrentSite = (widget.currentOrigin?.trim() ?? '').isNotEmpty;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      minChildSize: 0.4,
      maxChildSize: 0.94,
      builder: (_, scrollController) {
        return ListView(
          controller: scrollController,
          padding: const EdgeInsets.only(bottom: 22),
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(top: 10, bottom: 10),
                decoration: BoxDecoration(
                    color: Colors.white24,
                    borderRadius: BorderRadius.circular(2)),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 8, 2),
              child: Row(
                children: [
                  const Icon(Icons.verified_user_outlined,
                      color: kAccent, size: 20),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text('Site permissions',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.w700)),
                  ),
                  TextButton.icon(
                    onPressed: _permissions.isEmpty
                        ? null
                        : () => _apply(clearAllPermissions()),
                    icon: const Icon(Icons.delete_sweep_outlined, size: 17),
                    label:
                        const Text('Clear all', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                'Allow, block, or ask before sites use browser features. '
                'Saved in browser_data.json.',
                style: TextStyle(color: _kSheetMuted, fontSize: 11.5),
              ),
            ),
            Container(
              margin: const EdgeInsets.fromLTRB(14, 0, 14, 10),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: _kSheetPanel,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: _kSheetBorder),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.touch_app_rounded,
                          color: kAccent, size: 16),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          isCurrentSite
                              ? 'Request permission for this site'
                              : 'Test permission prompt',
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    testOrigin,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: kAccent,
                        fontSize: 11.5,
                        fontFamily: 'monospace'),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final permission in kKnownSitePermissions)
                        _requestChip(testOrigin, permission),
                    ],
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: TextField(
                controller: _filterController,
                style: const TextStyle(color: Colors.white, fontSize: 12.5),
                decoration: InputDecoration(
                  isDense: true,
                  prefixIcon: const Icon(Icons.search_rounded,
                      color: Colors.white54, size: 18),
                  hintText: 'Filter sites or permissions',
                  hintStyle:
                      const TextStyle(color: Colors.white38, fontSize: 12.5),
                  filled: true,
                  fillColor: _kSheetPanel,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
                onChanged: (value) => setState(() => _query = value),
              ),
            ),
            if (_permissions.isEmpty)
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 18, 16, 18),
                child: Text(
                  'No saved site permissions yet. Use the chips above to request one.',
                  style: TextStyle(color: _kSheetMuted, fontSize: 12.5),
                ),
              )
            else if (grouped.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 18, 16, 18),
                child: Text(
                  'No permissions match “${_query.trim()}”.',
                  style: const TextStyle(color: _kSheetMuted, fontSize: 12.5),
                ),
              )
            else
              for (final entry in grouped.entries)
                Container(
                  margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                  decoration: BoxDecoration(
                    color: _kSheetCard,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: _kSheetBorder),
                  ),
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 6, 4, 4),
                        child: Row(
                          children: [
                            const Icon(Icons.public_rounded,
                                color: Colors.white54, size: 16),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                entry.key,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    fontFamily: 'monospace'),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Clear permissions for this site',
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.delete_outline_rounded,
                                  color: Colors.white54, size: 18),
                              onPressed: () => _apply(clearOriginPermissions(
                                  _permissions, entry.key)),
                            ),
                          ],
                        ),
                      ),
                      const Divider(color: Color(0x18FFFFFF), height: 1),
                      for (final permission in entry.value)
                        _permissionRow(permission),
                    ],
                  ),
                ),
          ],
        );
      },
    );
  }

  Widget _requestChip(String origin, String permission) {
    final state = querySitePermission(_permissions, origin, permission);
    final color = _stateColor(state);
    return ActionChip(
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      backgroundColor: color.withValues(alpha: 0.14),
      side: BorderSide(color: color.withValues(alpha: 0.5)),
      label: Text(
        '${permissionLabel(permission)} · ${state.label}',
        style: const TextStyle(color: Colors.white, fontSize: 11),
      ),
      onPressed: () => _request(origin, permission),
    );
  }

  Widget _permissionRow(SitePermission permission) {
    final color = _stateColor(permission.state);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
      child: Row(
        children: [
          Icon(_permissionIcon(permission.permission),
              size: 17, color: Colors.white54),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  permissionLabel(permission.permission),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
                const SizedBox(height: 2),
                Text(
                  '${permission.state.description} · ${_formatUpdated(permission.updatedAt)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: _kSheetMuted, fontSize: 10.5),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Tooltip(
            message: 'Cycle Ask → Allow → Block',
            child: InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: () => _apply(cycleSitePermission(
                  _permissions, permission.origin, permission.permission)),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: color.withValues(alpha: 0.55)),
                ),
                child: Text(
                  permission.state.label,
                  style: TextStyle(
                      color: color, fontSize: 11, fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: 'Request permission',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.touch_app_outlined,
                size: 18, color: Colors.white60),
            onPressed: () => _request(permission.origin, permission.permission),
          ),
        ],
      ),
    );
  }

  Color _stateColor(PermissionState state) {
    switch (state) {
      case PermissionState.allow:
        return _kAllowColor;
      case PermissionState.block:
        return _kBlockColor;
      case PermissionState.ask:
        return kAccent;
    }
  }

  IconData _permissionIcon(String permission) {
    switch (permission) {
      case 'notifications':
        return Icons.notifications_none_rounded;
      case 'geolocation':
        return Icons.location_on_outlined;
      case 'camera':
        return Icons.photo_camera_outlined;
      case 'microphone':
        return Icons.mic_none_rounded;
      case 'clipboard':
        return Icons.content_paste_rounded;
      case 'popups':
        return Icons.open_in_new_rounded;
      case 'autoplay':
        return Icons.play_circle_outline_rounded;
      default:
        return Icons.security_rounded;
    }
  }

  String _formatUpdated(DateTime value) {
    final local = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }
}
