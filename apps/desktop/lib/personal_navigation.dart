import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'first_run_guide.dart';

part 'workbench_header.dart';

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
    this.appearanceButton,
    this.workbench = false,
    this.startInStudio = false,
    this.startOnDevices = false,
    required this.child,
  });
  final bool showModels;
  final bool guideEnabled;
  final Widget? appearanceButton;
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
        ? _Group.values.expand((g) => g.pages)
        : PersonalSection.values.take(10);
    final sections = order.where(
      (section) => widget.showModels || section != PersonalSection.models,
    );
    final mac = Theme.of(context).platform == TargetPlatform.macOS;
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
        child: Column(
          children: [
            _WorkbenchHeader(
              active: active,
              workbench: widget.workbench,
              width: width,
              sections: sections.toList(),
              mac: mac,
              jump: jump,
              appearance: widget.appearanceButton,
              showGuide: widget.guideEnabled
                  ? () => guide.currentState?.show()
                  : null,
            ),
            Expanded(
              key: const ValueKey('active-pane'),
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

class TaskDestination extends StatelessWidget {
  const TaskDestination({super.key});
  @override
  Widget build(BuildContext context) {
    final selected = PersonalNavigation.current(context);
    if (selected != PersonalSection.task) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 10,
        children: [
          const Text('工具和文件操作在本机执行。'),
          TextButton.icon(
            key: const ValueKey('destination-devices'),
            onPressed: () =>
                PersonalNavigation.jumpTo(context, PersonalSection.devices),
            icon: const Icon(Icons.devices_outlined, size: 18),
            label: const Text('管理自有设备'),
          ),
        ],
      ),
    );
  }
}
