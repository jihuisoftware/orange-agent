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
  updates('版本与更新', Icons.system_update_alt, LogicalKeyboardKey.digit0);

  const PersonalSection(this.label, this.icon, this.shortcut);
  final String label;
  final IconData icon;
  final LogicalKeyboardKey shortcut;
}

/// Keeps every panel mounted so moving to another section preserves draft text
/// and native folder grants. Each host gets an independent set of focus nodes.
class PersonalNavigation extends StatefulWidget {
  const PersonalNavigation({
    super.key,
    required this.showModels,
    this.guideEnabled = false,
    required this.child,
  });
  final bool showModels;
  final bool guideEnabled;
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
  Widget build(BuildContext context) {
    final sections = PersonalSection.values.where(
      (section) => widget.showModels || section != PersonalSection.models,
    );
    final mac = Theme.of(context).platform == TargetPlatform.macOS;
    return CallbackShortcuts(
      bindings: {
        for (final section in sections)
          SingleActivator(section.shortcut, meta: mac, control: !mac): () =>
              jump(section),
      },
      child: Focus(
        autofocus: true,
        skipTraversal: true,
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
                  if (widget.guideEnabled)
                    TextButton.icon(
                      key: const ValueKey('open-first-run-guide'),
                      onPressed: () => guide.currentState?.show(),
                      icon: const Icon(Icons.explore_outlined, size: 20),
                      label: const Text('使用指南'),
                    ),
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
                                '${mac ? "⌘" : "Ctrl+"}${(section.index + 1) % 10}',
                                style: Theme.of(context).textTheme.labelMedium,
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
    required this.nodes,
    required this.guide,
    required this.jump,
    required super.child,
  });
  final GlobalKey<FirstRunGuideState>? guide;
  final ValueChanged<PersonalSection> jump;
  final Map<PersonalSection, FocusNode> nodes;
  @override
  bool updateShouldNotify(_SectionNodes oldWidget) =>
      nodes != oldWidget.nodes || guide != oldWidget.guide;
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
