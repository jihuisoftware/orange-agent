import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'first_run_guide.dart';

enum PersonalSection {
  task('任务', Icons.chat_bubble_outline, LogicalKeyboardKey.digit1),
  workspace('工作区', Icons.folder_open_outlined, LogicalKeyboardKey.digit2),
  models('模型', Icons.memory_outlined, LogicalKeyboardKey.digit3),
  account(
    '个人账户',
    Icons.account_balance_wallet_outlined,
    LogicalKeyboardKey.digit4,
  ),
  knowledge('知识库', Icons.library_books_outlined, LogicalKeyboardKey.digit5),
  memory('记忆', Icons.psychology_outlined, LogicalKeyboardKey.digit6),
  recovery('运行恢复', Icons.restore, LogicalKeyboardKey.digit7),
  retention('保留原件', Icons.inventory_2_outlined, LogicalKeyboardKey.digit8),
  diagnostics('本机诊断', Icons.troubleshoot_outlined, LogicalKeyboardKey.digit9),
  updates('版本与更新', Icons.system_update_alt, LogicalKeyboardKey.digit0),
  devices('自有设备', Icons.devices_outlined, LogicalKeyboardKey.keyD),
  media('本地媒体', Icons.perm_media_outlined, LogicalKeyboardKey.keyM),
  chat('临时对话', Icons.forum_outlined, LogicalKeyboardKey.keyJ),
  goal('文本目标', Icons.flag_outlined, LogicalKeyboardKey.keyG),
  checks('验证与修复', Icons.fact_check_outlined, LogicalKeyboardKey.keyT),
  projects('项目验证', Icons.account_tree_outlined, LogicalKeyboardKey.keyP),
  studio('项目与会话', Icons.space_dashboard_outlined, LogicalKeyboardKey.keyH),
  extensions('工具与扩展', Icons.extension_outlined, LogicalKeyboardKey.keyU),
  resources('存储与备份', Icons.storage_outlined, LogicalKeyboardKey.keyB);

  const PersonalSection(this.label, this.icon, this.shortcut);
  final String label;
  final IconData icon;
  final LogicalKeyboardKey shortcut;
  String get shortcutLabel => switch (this) {
    PersonalSection.devices => 'D',
    PersonalSection.media => 'M',
    PersonalSection.chat => 'J',
    PersonalSection.goal => 'G',
    PersonalSection.checks => 'T',
    PersonalSection.projects => 'P',
    PersonalSection.studio => 'H',
    PersonalSection.extensions => 'U',
    PersonalSection.resources => 'B',
    _ => '${(index + 1) % 10}',
  };
}

/// Keeps every panel mounted so moving to another section preserves draft text
/// and native folder grants. Each host gets an independent set of focus nodes.
class PersonalNavigation extends StatefulWidget {
  const PersonalNavigation({
    super.key,
    required this.showModels,
    this.guideEnabled = false,
    this.workbench = false,
    this.startInStudio = false,
    this.startOnDevices = false,
    required this.child,
  });
  final bool showModels;
  final bool guideEnabled;
  final bool workbench;
  final bool startInStudio;
  final bool startOnDevices;
  static PersonalSection? current(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_SectionNodes>()?.active;
  static GlobalKey<FirstRunGuideState>? guideOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_SectionNodes>()?.guide;
  static void jumpTo(BuildContext context, PersonalSection section) {
    context.getInheritedWidgetOfExactType<_SectionNodes>()?.jump(section);
  }

  final Widget child;

  @override
  State<PersonalNavigation> createState() => _PersonalNavigationState();
}

class _PersonalNavigationState extends State<PersonalNavigation> {
  late PersonalSection active = widget.startOnDevices
      ? PersonalSection.devices
      : widget.startInStudio
      ? PersonalSection.studio
      : PersonalSection.task;
  final guide = GlobalKey<FirstRunGuideState>();
  final nodes = {
    for (final section in PersonalSection.values)
      section: FocusNode(debugLabel: section.label, skipTraversal: true),
  };

  @override
  void dispose() {
    for (final node in nodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  void jump(PersonalSection section) {
    if (widget.workbench) {
      if (!widget.showModels && section == PersonalSection.models) return;
      FocusManager.instance.primaryFocus?.unfocus();
      setState(() => active = section);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || active != section) return;
        final target = nodes[section]!.context;
        if (target != null && target.mounted) Scrollable.ensureVisible(target);
      });
      return;
    }
    final node = nodes[section]!;
    final target = node.context;
    if (target == null || !target.mounted || !node.canRequestFocus) return;
    node.requestFocus();
    Scrollable.ensureVisible(
      target,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, size) => _layout(context, size.maxWidth),
  );

  Widget _layout(BuildContext context, double width) {
    final order = widget.workbench
        ? const [
            PersonalSection.studio,
            PersonalSection.chat,
            PersonalSection.task,
            PersonalSection.goal,
            PersonalSection.models,
            PersonalSection.devices,
            PersonalSection.workspace,
            PersonalSection.checks,
            PersonalSection.projects,
            PersonalSection.knowledge,
            PersonalSection.memory,
            PersonalSection.media,
            PersonalSection.extensions,
            PersonalSection.resources,
            PersonalSection.recovery,
            PersonalSection.retention,
            PersonalSection.account,
            PersonalSection.diagnostics,
            PersonalSection.updates,
          ]
        : PersonalSection.values.take(10);
    final sections = order.where(
      (section) => widget.showModels || section != PersonalSection.models,
    );
    final mac = Theme.of(context).platform == TargetPlatform.macOS;
    final rail = widget.workbench && width >= 700;
    final extended =
        width >= 1020 && MediaQuery.textScalerOf(context).scale(14) <= 19;

    return CallbackShortcuts(
      bindings: {
        for (final section in sections)
          SingleActivator(
            section.shortcut,
            meta: mac,
            control: !mac,
            shift: section.index >= 10,
          ): () =>
              jump(section),
      },
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (rail)
              SizedBox(
                width: extended ? 185 : 60,
                child: ListView(
                  padding: const EdgeInsets.only(top: 8, right: 8),
                  children: [
                    for (final section in sections) ...[
                      if (section == PersonalSection.workspace ||
                          section == PersonalSection.models ||
                          section == PersonalSection.account)
                        const Divider(height: 24),
                      _RailItem(
                        section: section,
                        extended: extended,
                        selected: active == section,
                        mac: mac,
                        onPressed: () => jump(section),
                      ),
                    ],
                  ],
                ),
              ),
            if (rail) const VerticalDivider(width: 1),
            Expanded(
              key: const ValueKey('active-pane'),
              child: Padding(
                padding: EdgeInsets.only(left: rail ? 16 : 0),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: double.infinity,
                      child: Wrap(
                        alignment: widget.guideEnabled
                            ? WrapAlignment.spaceBetween
                            : WrapAlignment.end,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (rail)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                vertical: 10,
                                horizontal: 4,
                              ),
                              child: Text(
                                active.label,
                                style: Theme.of(context).textTheme.titleLarge,
                              ),
                            ),
                          if (widget.guideEnabled)
                            TextButton.icon(
                              key: const ValueKey('open-first-run-guide'),
                              onPressed: () => guide.currentState?.show(),
                              icon: const Icon(
                                Icons.explore_outlined,
                                size: 20,
                              ),
                              label: const Text('使用指南'),
                            ),
                          if (!rail)
                            PopupMenuButton<PersonalSection>(
                              tooltip: '快速导航',
                              onSelected: jump,
                              itemBuilder: (context) => [
                                for (final section in sections)
                                  PopupMenuItem(
                                    key: ValueKey('navigate-${section.name}'),
                                    value: section,
                                    child: Row(
                                      children: [
                                        Icon(section.icon, size: 20),
                                        const SizedBox(width: 12),
                                        Expanded(child: Text(section.label)),
                                        const SizedBox(width: 8),
                                        Text(
                                          '${mac ? "⌘" : "Ctrl+"}${section.index >= 10 ? "⇧" : ""}${section.shortcutLabel}',
                                          style: Theme.of(context)
                                              .textTheme
                                              .labelMedium,
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                              child: const Padding(
                                padding: EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 12,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.menu_outlined, size: 20),
                                    SizedBox(width: 8),
                                    Text('快速导航'),
                                    Icon(Icons.arrow_drop_down),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    Flexible(
                      child: _SectionNodes(
                        active: widget.workbench ? active : null,
                        nodes: nodes,
                        guide: widget.guideEnabled ? guide : null,
                        jump: jump,
                        child: widget.child,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionNodes extends InheritedWidget {
  const _SectionNodes({
    required this.active,
    required this.nodes,
    required this.guide,
    required this.jump,
    required super.child,
  });
  final PersonalSection? active;
  final GlobalKey<FirstRunGuideState>? guide;
  final ValueChanged<PersonalSection> jump;
  final Map<PersonalSection, FocusNode> nodes;
  @override
  bool updateShouldNotify(_SectionNodes oldWidget) =>
      nodes != oldWidget.nodes ||
      guide != oldWidget.guide ||
      active != oldWidget.active;
}

class SectionTarget extends StatelessWidget {
  const SectionTarget(this.section, {super.key, required this.child});
  final PersonalSection section;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final nodes = context.dependOnInheritedWidgetOfExactType<_SectionNodes>();
    if (nodes == null) return child;
    return Focus(
      focusNode: nodes.nodes[section],
      skipTraversal: true,
      child: child,
    );
  }
}

/// Keep native file grants and unfinished drafts attached to the current host.
/// A hidden device panel is disposed to stop any opted-in network watch.
class WorkbenchPage extends StatelessWidget {
  const WorkbenchPage(this.section, {required this.child, super.key});
  final PersonalSection section;
  final Widget child;
  @override
  Widget build(BuildContext context) {
    final active = PersonalNavigation.current(context);
    final visible = active == null || active == section;
    if ((section == PersonalSection.devices ||
            section == PersonalSection.chat ||
            section == PersonalSection.extensions ||
            section == PersonalSection.resources ||
            section == PersonalSection.goal ||
            section == PersonalSection.checks ||
            section == PersonalSection.projects) &&
        !visible) {
      return const SizedBox.shrink();
    }
    return ExcludeFocus(
      excluding: !visible,
      child: Offstage(
        offstage: !visible,
        child: TickerMode(enabled: visible, child: child),
      ),
    );
  }
}

class _RailItem extends StatelessWidget {
  const _RailItem({
    required this.section,
    required this.extended,
    required this.selected,
    required this.mac,
    required this.onPressed,
  });
  final PersonalSection section;
  final bool extended, selected, mac;
  final VoidCallback onPressed;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final shortcut =
        '${mac ? "⌘" : "Ctrl+"}${section.index >= 10 ? "⇧" : ""}${section.shortcutLabel}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Tooltip(
        message: '${section.label}  $shortcut',
        child: Semantics(
          selected: selected,
          child: TextButton(
            key: ValueKey('side-${section.name}'),
            onPressed: onPressed,
            style: TextButton.styleFrom(
              alignment: Alignment.centerLeft,
              padding: const EdgeInsets.symmetric(vertical: 13, horizontal: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              backgroundColor: selected ? colors.primaryContainer : null,
              foregroundColor: selected
                  ? colors.onPrimaryContainer
                  : colors.onSurfaceVariant,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  section.icon,
                  size: 21,
                  semanticLabel: extended ? null : section.label,
                ),
                if (extended) ...[
                  const SizedBox(width: 12),
                  Expanded(child: Text(section.label)),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class TaskDestination extends StatelessWidget {
  const TaskDestination({super.key});
  @override
  Widget build(BuildContext context) {
    final selected = PersonalNavigation.current(context);
    if (selected != PersonalSection.task &&
        selected != PersonalSection.devices) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              ActionChip(
                key: const ValueKey('open-chat'),
                avatar: const Icon(Icons.forum_outlined, size: 18),
                label: const Text('多轮对话'),
                onPressed: () =>
                    PersonalNavigation.jumpTo(context, PersonalSection.chat),
              ),
              for (final s in [PersonalSection.task, PersonalSection.devices])
                ChoiceChip(
                  key: ValueKey('destination-${s.name}'),
                  selected: selected == s,
                  label: Text(s == PersonalSection.task ? '在本机执行' : '在自有设备问答'),
                  avatar: Icon(
                    s == PersonalSection.task
                        ? Icons.laptop_mac
                        : Icons.devices_outlined,
                    size: 18,
                  ),
                  onSelected: (value) {
                    if (value) PersonalNavigation.jumpTo(context, s);
                  },
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            selected == PersonalSection.task
                ? '工作区和工具留在本机。切换位置不会发送草稿。'
                : '仅发送逐次批准的文本。设备不可用时不会切换到其他模型。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
