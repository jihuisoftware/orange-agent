part of 'personal_navigation.dart';

enum _Group {
  sessions('会话', Icons.forum_outlined, [
    PersonalSection.studio,
    PersonalSection.chat,
    PersonalSection.task,
    PersonalSection.goal,
    PersonalSection.media,
  ]),
  projects('项目', Icons.folder_outlined, [
    PersonalSection.workspace,
    PersonalSection.projects,
    PersonalSection.checks,
    PersonalSection.knowledge,
  ]),
  devices('我的设备', Icons.devices_rounded, [
    PersonalSection.devices,
    PersonalSection.models,
  ]),
  settings('设置', Icons.settings_outlined, [
    PersonalSection.account,
    PersonalSection.memory,
    PersonalSection.extensions,
    PersonalSection.resources,
    PersonalSection.recovery,
    PersonalSection.retention,
    PersonalSection.diagnostics,
    PersonalSection.updates,
  ]);

  const _Group(this.title, this.icon, this.pages);
  final String title;
  final IconData icon;
  final List<PersonalSection> pages;
}

class _WorkbenchHeader extends StatelessWidget {
  const _WorkbenchHeader({
    required this.active,
    required this.workbench,
    required this.width,
    required this.sections,
    required this.mac,
    required this.jump,
    this.showGuide,
    this.appearance,
  });

  final PersonalSection active;
  final List<PersonalSection> sections;
  final bool workbench, mac;
  final double width;
  final ValueChanged<PersonalSection> jump;
  final VoidCallback? showGuide;
  final Widget? appearance;

  String label(PersonalSection page) => switch (page) {
    PersonalSection.task => '工作区任务',
    PersonalSection.projects => '测试与编程',
    PersonalSection.devices => '自有设备',
    PersonalSection.models => '本机模型',
    _ => page.label,
  };
  Widget menu(
    Iterable<PersonalSection> items, {
    required String title,
    required Widget child,
    bool primary = false,
    Key? key,
  }) => PopupMenuButton<PersonalSection>(
    key: key,
    tooltip: title,
    position: PopupMenuPosition.under,
    onSelected: jump,
    itemBuilder: (context) => [
      for (final s in items.where(sections.contains))
        PopupMenuItem(
          key: ValueKey('navigate-${s.name}'),
          value: s,
          child: Row(
            children: [
              Icon(
                primary
                    ? _Group.values.firstWhere((g) => g.pages.first == s).icon
                    : s.icon,
                size: 18,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  primary
                      ? _Group.values
                            .firstWhere((g) => g.pages.first == s)
                            .title
                      : workbench
                      ? label(s)
                      : s.label,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${mac ? "⌘" : "Ctrl+"}${s.index >= 10 ? "⇧" : ""}${s.shortcutLabel}',
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ],
          ),
        ),
    ],
    child: child,
  );

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final group = _Group.values.firstWhere((g) => g.pages.contains(active));
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final desktop = workbench && width >= 690 && width >= 660 * scale;
    Widget tab(_Group g) {
      final selected = g == group;
      final ink = selected ? colors.primary : colors.onSurfaceVariant;
      final name = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(g.icon, size: 19, color: ink),
          const SizedBox(width: 7),
          Text(
            g.title,
            style: TextStyle(
              color: ink,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ],
      );
      return Material(
        color: selected
            ? colors.primaryContainer.withValues(alpha: .64)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        child: Semantics(
          selected: selected,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (g == _Group.settings)
                menu(
                  g.pages,
                  title: '打开设置',
                  key: const ValueKey('settings-menu'),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 11,
                    ),
                    child: name,
                  ),
                )
              else ...[
                TextButton(
                  key: ValueKey('side-${g.pages.first.name}'),
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.fromLTRB(
                      13,
                      10,
                      g == _Group.sessions ? 4 : 13,
                      10,
                    ),
                  ),
                  onPressed: () => jump(g.pages.first),
                  child: name,
                ),
                if (g == _Group.sessions)
                  menu(
                    g.pages.skip(1),
                    title: '更多会话工具',
                    key: const ValueKey('session-tools'),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(4, 11, 9, 11),
                      child: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: ink,
                        size: 18,
                      ),
                    ),
                  ),
              ],
            ],
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            if (workbench &&
                (desktop ? width > 865 * scale : width > 385 * scale)) ...[
              const Icon(
                Icons.bubble_chart_rounded,
                size: 28,
                color: Color(0xffed6b2d),
              ),
              const SizedBox(width: 7),
              const Text(
                'Orange Agent',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  letterSpacing: -.55,
                  fontSize: 18,
                ),
              ),
              if (width > 1020 * scale) ...[
                const SizedBox(width: 10),
                Text(
                  '0.5  PREVIEW',
                  style: TextStyle(
                    fontSize: 10,
                    letterSpacing: 1.1,
                    color: colors.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              const SizedBox(width: 26),
            ],
            if (desktop)
              for (final g in _Group.values)
                Padding(padding: const EdgeInsets.only(right: 4), child: tab(g))
            else
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: menu(
                    workbench
                        ? _Group.values.map((g) => g.pages.first)
                        : sections,
                    primary: workbench,
                    title: '快速导航',
                    child: const Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 12,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.menu_rounded, size: 20),
                          SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              '快速导航',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Icon(Icons.arrow_drop_down),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            if (desktop) const Spacer(),
            if (showGuide != null)
              IconButton(
                key: const ValueKey('open-first-run-guide'),
                tooltip: '使用指南',
                icon: const Icon(Icons.help_outline_rounded, size: 21),
                onPressed: showGuide,
              ),
            if (workbench && !desktop)
              menu(
                group.pages,
                title: '${group.title}工具',
                key: const ValueKey('section-tools'),
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(group.icon, size: 18),
                      const Icon(Icons.arrow_drop_down, size: 16),
                    ],
                  ),
                ),
              ),
            ?appearance,
          ],
        ),
        if (workbench && active != PersonalSection.studio && desktop)
          Padding(
            padding: const EdgeInsets.only(top: 5, bottom: 10),
            child: Wrap(
              spacing: 4,
              runSpacing: 2,
              children: [
                for (final s in group.pages.where(sections.contains))
                  ChoiceChip(
                    key: ValueKey(
                      'side-${s.name == group.pages.first.name && desktop ? "tab-" : ""}${s.name}',
                    ),
                    showCheckmark: false,
                    selected: active == s,
                    label: Text(label(s)),
                    onSelected: (_) => jump(s),
                  ),
              ],
            ),
          )
        else if (workbench)
          const SizedBox(height: 6),
      ],
    );
  }
}
