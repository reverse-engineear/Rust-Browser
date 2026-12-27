import 'package:flutter/material.dart';

import '../engine/engine.dart';
import 'a11y.dart';

/// Opens the in-app accessibility audit summary for the current scene.
Future<void> showAccessibilityAuditSheet(
  BuildContext context, {
  required EngineScene scene,
  String? pageTitle,
  String? pageUrl,
}) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: const Color(0xFF11161D),
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
    ),
    builder: (_) => AccessibilityAuditSheet(
      scene: scene,
      pageTitle: pageTitle,
      pageUrl: pageUrl,
    ),
  );
}

/// Read-only summary of [analyzeSceneAccessibility] for a rendered scene.
///
/// The audit is heuristic and based only on scene boxes; it does not replace
/// an on-device TalkBack/VoiceOver audit.
class AccessibilityAuditSheet extends StatelessWidget {
  final EngineScene scene;
  final String? pageTitle;
  final String? pageUrl;

  const AccessibilityAuditSheet({
    super.key,
    required this.scene,
    this.pageTitle,
    this.pageUrl,
  });

  Widget _statRow(BuildContext context, String label, String value,
      {Color? valueColor}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 5,
            child: Text(
              label,
              style: const TextStyle(
                color: Color(0xFFAAB7C8),
                fontSize: 12.5,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            flex: 7,
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: TextStyle(
                color: valueColor ?? Colors.white,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _issueTile(A11yIssue issue) {
    final Color color;
    final IconData icon;
    switch (issue.severity) {
      case A11ySeverity.error:
        color = const Color(0xFFFF8A80);
        icon = Icons.error_outline_rounded;
        break;
      case A11ySeverity.warning:
        color = const Color(0xFFFFB74D);
        icon = Icons.warning_amber_rounded;
        break;
      case A11ySeverity.info:
        color = const Color(0xFF8AB4F8);
        icon = Icons.info_outline_rounded;
        break;
    }
    final loc = issue.boxId == null
        ? ''
        : ' · box ${issue.boxId}${issue.domId == null ? '' : ' / dom ${issue.domId}'}';
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFF0B0E13),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0x1AFFFFFF)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  issue.message,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12.5,
                    height: 1.3,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '${issue.severityLabel} · ${issue.code}$loc',
                  style: const TextStyle(
                    color: Color(0xFF8B98A9),
                    fontSize: 10.5,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final report = analyzeSceneAccessibility(scene);
    final statusColor = report.errorCount > 0
        ? const Color(0xFFFF8A80)
        : (report.warningCount > 0
            ? const Color(0xFFFFB74D)
            : const Color(0xFF7EE787));
    final statusText = report.errorCount > 0
        ? '${report.errorCount} critical issue${report.errorCount == 1 ? '' : 's'}'
        : (report.warningCount > 0
            ? '${report.warningCount} warning${report.warningCount == 1 ? '' : 's'}'
            : 'No automated issues found');
    final subtitleParts = <String>[
      if (pageTitle != null && pageTitle!.trim().isNotEmpty) pageTitle!.trim(),
      if (pageUrl != null && pageUrl!.trim().isNotEmpty) pageUrl!.trim(),
    ];
    final duplicateLabelSummary = report.duplicateLabels.isEmpty
        ? '0'
        : '${report.duplicateLabelGroupCount} (${report.duplicateLabels.take(4).join(', ')}${report.duplicateLabels.length > 4 ? '…' : ''})';
    return SafeArea(
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 22),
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
          const SizedBox(height: 14),
          Row(
            children: [
              const Icon(Icons.accessibility_new_rounded,
                  color: Color(0xFF58A6FF), size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Semantics(
                  header: true,
                  child: const Text(
                    'Accessibility audit',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (subtitleParts.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                subtitleParts.join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Color(0xFF8B98A9), fontSize: 11),
              ),
            ),
          const SizedBox(height: 10),
          const Text(
            'Automated check of the rendered scene: accessible names, heading order, '
            'form labels, image alt text, contrast (approximate), touch targets and '
            'duplicate ids/labels. On-device TalkBack/VoiceOver audit is still required.',
            style: TextStyle(
              color: Color(0xFF8B98A9),
              fontSize: 11.5,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 12),
          Semantics(
            container: true,
            liveRegion: true,
            label: 'Audit summary: $statusText',
            child: Container(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
              decoration: BoxDecoration(
                color: const Color(0xFF0B0E13),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0x1AFFFFFF)),
              ),
              child: Column(
                children: [
                  Row(
                    children: [
                      Icon(
                        report.errorCount > 0
                            ? Icons.error_outline_rounded
                            : (report.warningCount > 0
                                ? Icons.warning_amber_rounded
                                : Icons.check_circle_outline_rounded),
                        color: statusColor,
                        size: 18,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          statusText,
                          style: TextStyle(
                            color: statusColor,
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      Text(
                        '${report.errorCount} err · ${report.warningCount} warn',
                        style: const TextStyle(
                            color: Color(0xFF8B98A9), fontSize: 10.5),
                      ),
                    ],
                  ),
                  const Divider(color: Colors.white12, height: 16),
                  _statRow(context, 'Headings', '${report.headingCount}'),
                  _statRow(
                    context,
                    'Links',
                    '${report.linkCount} (${report.linksWithoutText} without text)',
                    valueColor: report.linksWithoutText > 0
                        ? const Color(0xFFFF8A80)
                        : null,
                  ),
                  _statRow(
                    context,
                    'Buttons',
                    '${report.buttonCount} (${report.buttonsWithoutLabel} without name)',
                    valueColor: report.buttonsWithoutLabel > 0
                        ? const Color(0xFFFF8A80)
                        : null,
                  ),
                  _statRow(
                    context,
                    'Form fields',
                    '${report.formFieldCount} (${report.formFieldsWithoutLabel} without label)',
                    valueColor: report.formFieldsWithoutLabel > 0
                        ? const Color(0xFFFF8A80)
                        : null,
                  ),
                  _statRow(
                    context,
                    'Images',
                    '${report.imageCount} (${report.imagesWithoutAlt} missing alt)',
                    valueColor: report.imagesWithoutAlt > 0
                        ? const Color(0xFFFFB74D)
                        : null,
                  ),
                  _statRow(
                    context,
                    'Contrast warnings',
                    '${report.contrastWarnings} of ${report.contrastChecked} text checks',
                    valueColor: report.contrastWarnings > 0
                        ? const Color(0xFFFFB74D)
                        : null,
                  ),
                  _statRow(
                    context,
                    'Touch targets < 44×44',
                    '${report.touchTargetWarnings}',
                    valueColor: report.touchTargetWarnings > 0
                        ? const Color(0xFFFFB74D)
                        : null,
                  ),
                  _statRow(
                    context,
                    'Duplicate labels',
                    duplicateLabelSummary,
                    valueColor: report.duplicateLabelGroupCount > 0
                        ? const Color(0xFF8AB4F8)
                        : null,
                  ),
                  _statRow(context, 'Duplicate DOM ids',
                      '${report.duplicateDomIdCount}'),
                  _statRow(context, 'Focusable controls',
                      '${report.focusableCount}'),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
          const Text(
            'Issues',
            style: TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          if (report.issues.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text(
                'No automated issues detected in this scene.',
                style: TextStyle(color: Color(0xFF8B98A9), fontSize: 12),
              ),
            )
          else
            for (final issue in report.sortedIssues()) _issueTile(issue),
        ],
      ),
    );
  }
}
