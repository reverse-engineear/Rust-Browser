import 'package:flutter/material.dart';

const Color kHomeBg = Color(0xFF15141B);
const Color kHomeSurface = Color(0xFF24232E);
const Color kHomeSurfaceSoft = Color(0xFF1D1C26);
const Color kHomeAccent = Color(0xFFFF8A00);
const Color kHomePurple = Color(0xFF8E7BFF);
const Color kHomePink = Color(0xFFFF2D55);

class _Shortcut {
  final String label;
  final String url;
  final Color color;
  final IconData? icon;
  final String? glyph;

  const _Shortcut({
    required this.label,
    required this.url,
    required this.color,
    this.icon,
    this.glyph,
  });
}

const List<_Shortcut> _popularSites = [
  _Shortcut(
    label: 'YouTube',
    url: 'https://m.youtube.com',
    color: Color(0xFFFF0033),
    icon: Icons.play_arrow_rounded,
  ),
  _Shortcut(
    label: 'Wikipedia',
    url: 'https://en.wikipedia.org',
    color: Color(0xFF3A3A45),
    glyph: 'W',
  ),
  _Shortcut(
    label: 'GitHub',
    url: 'https://github.com',
    color: Color(0xFF24292F),
    icon: Icons.code_rounded,
  ),
  _Shortcut(
    label: 'Reddit',
    url: 'https://www.reddit.com',
    color: Color(0xFFFF4500),
    icon: Icons.forum_rounded,
  ),
  _Shortcut(
    label: 'Facebook',
    url: 'https://www.facebook.com',
    color: Color(0xFF1877F2),
    icon: Icons.facebook,
  ),
  _Shortcut(
    label: 'Instagram',
    url: 'https://www.instagram.com',
    color: Color(0xFFE1306C),
    icon: Icons.photo_camera_outlined,
  ),
  _Shortcut(
    label: 'X',
    url: 'https://x.com',
    color: Color(0xFF0B0B0F),
    glyph: 'X',
  ),
  _Shortcut(
    label: 'YouTube Music',
    url: 'https://music.youtube.com',
    color: Color(0xFFE53935),
    icon: Icons.music_note_rounded,
  ),
  _Shortcut(
    label: 'Engine demo',
    url: 'engine://demo',
    color: Color(0xFFFF8A00),
    icon: Icons.memory_rounded,
  ),
];

String _hostOf(String url) {
  try {
    final u = Uri.parse(url);
    if (u.host.isNotEmpty) return u.host.replaceFirst('www.', '');
  } catch (_) {}
  return url;
}

Color _colorForUrl(String url) {
  const palette = [
    Color(0xFF6C5CE7),
    Color(0xFF00A8A8),
    Color(0xFFD35400),
    Color(0xFFC0392B),
    Color(0xFF2D7FF9),
    Color(0xFF8E44AD),
  ];
  var hash = 0;
  for (final c in url.codeUnits) {
    hash = (hash * 31 + c) & 0x7FFFFFFF;
  }
  return palette[hash % palette.length];
}

/// Firefox-inspired start page: gradient brand mark, large search field,
/// top-site shortcuts (bookmarks first, then popular sites), quick actions,
/// and recent browsing history.
class HomeScreen extends StatelessWidget {
  final TextEditingController searchController;
  final ValueChanged<String> onSearch;
  final ValueChanged<String> onOpenUrl;
  final VoidCallback onOpenBookmarks;
  final VoidCallback onOpenHistory;
  final VoidCallback onOpenTabs;
  final VoidCallback onOpenDrm;
  final List<Map<String, String>> bookmarks;
  final List<Map<String, dynamic>> history;
  final bool incognito;

  const HomeScreen({
    super.key,
    required this.searchController,
    required this.onSearch,
    required this.onOpenUrl,
    required this.onOpenBookmarks,
    required this.onOpenHistory,
    required this.onOpenTabs,
    required this.onOpenDrm,
    required this.bookmarks,
    required this.history,
    required this.incognito,
  });

  List<_Shortcut> _buildShortcuts() {
    final tiles = <_Shortcut>[];
    final seen = <String>{};
    if (!incognito) {
      for (final b in bookmarks) {
        final url = b['url'] ?? '';
        if (url.isEmpty || !seen.add(url)) continue;
        final title = (b['title'] ?? '').trim();
        final label = title.isEmpty ? _hostOf(url) : title;
        tiles.add(_Shortcut(
          label: label,
          url: url,
          color: _colorForUrl(url),
          icon: Icons.bookmark_rounded,
        ));
        if (tiles.length >= 4) break;
      }
    }
    for (final s in _popularSites) {
      if (tiles.length >= 8) break;
      if (seen.add(s.url)) tiles.add(s);
    }
    return tiles;
  }

  @override
  Widget build(BuildContext context) {
    final shortcuts = _buildShortcuts();
    final recent = incognito
        ? const <Map<String, dynamic>>[]
        : history.take(4).toList(growable: false);
    return ColoredBox(
      color: kHomeBg,
      child: Stack(
        children: [
          Positioned(
            top: -110,
            right: -90,
            child: Container(
              width: 290,
              height: 290,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(colors: [
                  kHomePurple.withValues(alpha: 0.32),
                  kHomePurple.withValues(alpha: 0.0),
                ]),
              ),
            ),
          ),
          Positioned(
            top: 90,
            left: -120,
            child: Container(
              width: 300,
              height: 300,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(colors: [
                  kHomeAccent.withValues(alpha: 0.18),
                  kHomeAccent.withValues(alpha: 0.0),
                ]),
              ),
            ),
          ),
          SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(18, 20, 18, 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Text(
                      incognito ? 'Private browsing' : 'New Tab',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.2,
                      ),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: incognito
                            ? kHomePurple.withValues(alpha: 0.22)
                            : Colors.white.withValues(alpha: 0.06),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: incognito
                              ? kHomePurple.withValues(alpha: 0.55)
                              : Colors.white.withValues(alpha: 0.08),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            incognito
                                ? Icons.privacy_tip_rounded
                                : Icons.local_fire_department_rounded,
                            size: 13,
                            color: incognito ? kHomePurple : kHomeAccent,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            incognito ? 'Incognito' : 'Rust Browser',
                            style: TextStyle(
                              color: incognito ? const Color(0xFFD6CFFF) : Colors.white70,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 26),
                const Center(child: _HomeLogo()),
                const SizedBox(height: 14),
                const Center(
                  child: Text(
                    'Rust Browser',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.4,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Center(
                  child: Text(
                    incognito
                        ? 'Search without saving history'
                        : 'Fast, private browsing powered by the Rust engine',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Color(0xFF9C9AA9), fontSize: 12),
                  ),
                ),
                const SizedBox(height: 22),
                _SearchBox(
                  controller: searchController,
                  incognito: incognito,
                  onSearch: onSearch,
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: _QuickAction(
                        icon: Icons.bookmark_rounded,
                        label: 'Bookmarks',
                        onTap: onOpenBookmarks,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _QuickAction(
                        icon: Icons.history_rounded,
                        label: 'History',
                        onTap: onOpenHistory,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _QuickAction(
                        icon: Icons.tab_rounded,
                        label: 'Tabs',
                        onTap: onOpenTabs,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _QuickAction(
                        icon: Icons.download_rounded,
                        label: 'DRM',
                        onTap: onOpenDrm,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 26),
                _SectionHeader(
                  title: 'Shortcuts',
                  action: 'Bookmarks',
                  onAction: onOpenBookmarks,
                ),
                const SizedBox(height: 12),
                LayoutBuilder(
                  builder: (context, constraints) {
                    const spacing = 12.0;
                    final tileW = ((constraints.maxWidth - spacing * 3) / 4).clamp(66.0, 110.0);
                    return Wrap(
                      spacing: spacing,
                      runSpacing: 16,
                      children: [
                        for (final s in shortcuts)
                          SizedBox(
                            width: tileW,
                            child: _ShortcutTile(
                              shortcut: s,
                              onTap: () => onOpenUrl(s.url),
                            ),
                          ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 28),
                _SectionHeader(
                  title: incognito ? 'Private session' : 'Recent history',
                  action: incognito ? null : 'See all',
                  onAction: onOpenHistory,
                ),
                const SizedBox(height: 10),
                if (incognito)
                  const _InfoCard(
                    icon: Icons.privacy_tip_rounded,
                    iconColor: kHomePurple,
                    title: 'You are in private browsing',
                    subtitle:
                        'Pages you open in this tab will not be added to history or bookmarks.',
                  )
                else if (recent.isEmpty)
                  const _InfoCard(
                    icon: Icons.history_toggle_off_rounded,
                    title: 'No recent history yet',
                    subtitle: 'Pages you visit will appear here for quick access.',
                  )
                else
                  Column(
                    children: [
                      for (final h in recent)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: _HistoryRow(
                            title: '${h['title'] ?? h['url']}',
                            url: '${h['url']}',
                            onTap: () => onOpenUrl('${h['url']}'),
                          ),
                        ),
                    ],
                  ),
                const SizedBox(height: 18),
                if (!incognito && bookmarks.isNotEmpty) ...[
                  _SectionHeader(
                    title: 'Bookmarks',
                    action: 'Open',
                    onAction: onOpenBookmarks,
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 72,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: bookmarks.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 9),
                      itemBuilder: (_, i) {
                        final b = bookmarks[i];
                        final url = b['url'] ?? '';
                        return _BookmarkCard(
                          title: (b['title'] ?? '').trim().isEmpty
                              ? _hostOf(url)
                              : b['title']!,
                          host: _hostOf(url),
                          onTap: () => onOpenUrl(url),
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 18),
                ],
                Center(
                  child: Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 6,
                    children: const [
                      _FooterChip(label: 'Rust engine'),
                      _FooterChip(label: 'Flutter shell'),
                      _FooterChip(label: 'FFmpeg player'),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _HomeLogo extends StatelessWidget {
  const _HomeLogo();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 82,
      height: 82,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: const SweepGradient(
          colors: [
            Color(0xFFFF8A00),
            Color(0xFFFF2D55),
            Color(0xFF8E7BFF),
            Color(0xFF4D7CFF),
            Color(0xFFFF8A00),
          ],
        ),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFFFF5A2D).withValues(alpha: 0.38),
            blurRadius: 30,
            spreadRadius: 2,
          ),
          BoxShadow(
            color: kHomePurple.withValues(alpha: 0.25),
            blurRadius: 46,
            spreadRadius: 4,
          ),
        ],
      ),
      padding: const EdgeInsets.all(4),
      child: Container(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: kHomeBg.withValues(alpha: 0.72),
        ),
        child: const Icon(
          Icons.local_fire_department_rounded,
          color: Colors.white,
          size: 42,
        ),
      ),
    );
  }
}

class _SearchBox extends StatelessWidget {
  final TextEditingController controller;
  final bool incognito;
  final ValueChanged<String> onSearch;

  const _SearchBox({
    required this.controller,
    required this.incognito,
    required this.onSearch,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 54,
      padding: const EdgeInsets.only(left: 16, right: 6),
      decoration: BoxDecoration(
        color: kHomeSurface,
        borderRadius: BorderRadius.circular(27),
        border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.32),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Row(
        children: [
          Icon(
            incognito ? Icons.search_rounded : Icons.search_rounded,
            size: 20,
            color: incognito ? kHomePurple : kHomeAccent,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: TextField(
              controller: controller,
              style: const TextStyle(color: Colors.white, fontSize: 13.5),
              cursorColor: kHomeAccent,
              textInputAction: TextInputAction.search,
              onSubmitted: onSearch,
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                hintText: incognito
                    ? 'Search privately or enter address'
                    : 'Search the web or enter address',
                hintStyle: const TextStyle(color: Color(0xFF8E8C9C), fontSize: 13),
              ),
            ),
          ),
          GestureDetector(
            onTap: () => onSearch(controller.text),
            child: Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: incognito
                    ? const LinearGradient(colors: [kHomePurple, Color(0xFF5D4BD6)])
                    : const LinearGradient(colors: [kHomeAccent, kHomePink]),
              ),
              child: const Icon(Icons.arrow_forward_rounded, color: Colors.white, size: 18),
            ),
          ),
        ],
      ),
    );
  }
}

class _QuickAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _QuickAction({required this.icon, required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: kHomeSurfaceSoft,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          height: 58,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: kHomeAccent, size: 18),
              const SizedBox(height: 4),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70, fontSize: 10.5),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;
  final String? action;
  final VoidCallback? onAction;

  const _SectionHeader({required this.title, this.action, this.onAction});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Text(
          title,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 14,
            fontWeight: FontWeight.w700,
          ),
        ),
        const Spacer(),
        if (action != null)
          GestureDetector(
            onTap: onAction,
            child: Text(
              action!,
              style: const TextStyle(
                color: kHomeAccent,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
      ],
    );
  }
}

class _ShortcutTile extends StatelessWidget {
  final _Shortcut shortcut;
  final VoidCallback onTap;

  const _ShortcutTile({required this.shortcut, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Column(
        children: [
          Container(
            width: 50,
            height: 50,
            decoration: BoxDecoration(
              color: shortcut.color,
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white.withValues(alpha: 0.10)),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.28),
                  blurRadius: 10,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            alignment: Alignment.center,
            child: shortcut.icon != null
                ? Icon(shortcut.icon, color: Colors.white, size: 25)
                : Text(
                    shortcut.glyph ?? shortcut.label.substring(0, 1).toUpperCase(),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 21,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
          ),
          const SizedBox(height: 7),
          Text(
            shortcut.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white70, fontSize: 10.5),
          ),
        ],
      ),
    );
  }
}

class _HistoryRow extends StatelessWidget {
  final String title;
  final String url;
  final VoidCallback onTap;

  const _HistoryRow({required this.title, required this.url, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: kHomeSurfaceSoft,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
          ),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: kHomePurple.withValues(alpha: 0.16),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.public_rounded, color: kHomePurple, size: 17),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _hostOf(url),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Color(0xFF8E8C9C), fontSize: 10.5),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right_rounded, color: Colors.white30, size: 20),
            ],
          ),
        ),
      ),
    );
  }
}

class _InfoCard extends StatelessWidget {
  final IconData icon;
  final Color? iconColor;
  final String title;
  final String subtitle;

  const _InfoCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    this.iconColor,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: kHomeSurfaceSoft,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: iconColor ?? kHomeAccent, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  subtitle,
                  style: const TextStyle(color: Color(0xFF9C9AA9), fontSize: 11, height: 1.35),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _BookmarkCard extends StatelessWidget {
  final String title;
  final String host;
  final VoidCallback onTap;

  const _BookmarkCard({required this.title, required this.host, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: kHomeSurfaceSoft,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          width: 150,
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
          ),
          child: Row(
            children: [
              const Icon(Icons.bookmark_rounded, color: kHomeAccent, size: 16),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      host,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Color(0xFF8E8C9C), fontSize: 9.5),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FooterChip extends StatelessWidget {
  final String label;

  const _FooterChip({required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: const TextStyle(color: Color(0xFF777587), fontSize: 9.5),
      ),
    );
  }
}
