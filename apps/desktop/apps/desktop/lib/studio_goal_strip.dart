import 'package:flutter/material.dart';

import 'personal_navigation.dart';
import 'personal_task.dart';
import 'src/rust/api/goals.dart';
import 'src/rust/api/studio.dart';
import 'text_goal_session.dart';

/// Only a summary from this open chat. The task editor resolves the exact
/// revision on a click. There is no model input or automatic resume here.
class StudioGoalStrip extends StatefulWidget {
  const StudioGoalStrip({
    super.key,
    required this.host,
    required this.project,
    required this.head,
    required this.session,
    required this.enabled,
  });

  final String host;
  final StudioProject project;
  final SessionHead head;
  final TextGoalSession session;
  final bool enabled;

  @override
  State<StudioGoalStrip> createState() => _Strip();
}

class _Strip extends State<StudioGoalStrip> with WidgetsBindingObserver {
  Future<List<GoalSummary>>? snapshot;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    refresh();
  }

  void refresh() {
    final p = widget.project;
    snapshot =
        widget.session.matches(widget.host) &&
            !p.locked &&
            widget.head.projectId == p.id &&
            !widget.head.archived
        ? listStudioTextGoals(
            handle: widget.host,
            projectId: p.id,
            projectRevision: p.revision,
            sessionId: widget.head.id,
          )
        : null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    setState(() {
      snapshot = null;
      if (state == AppLifecycleState.resumed) refresh();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void open(GoalSummary item) {
    if (!widget.enabled ||
        item.origin?.projectId != widget.project.id ||
        item.origin?.sessionId != widget.head.id ||
        PersonalNavigation.current(context) != PersonalSection.studio) {
      return;
    }
    if (widget.session.select(widget.host, item)) {
      PersonalNavigation.jumpTo(context, PersonalSection.goal);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<GoalSummary>>(
    key: ObjectKey(snapshot),
    future: snapshot,
    builder: (context, state) {
      final entries = state.data;
      if (entries == null ||
          entries.isEmpty ||
          !widget.session.matches(widget.host)) {
        return const SizedBox.shrink();
      }
      final current =
          entries.where((e) => e.uncertain).firstOrNull ??
          entries
              .where((e) => e.origin?.sessionRevision == widget.head.revision)
              .firstOrNull ??
          entries.first;
      final stage = PersonalTask.goal(current).stage;
      final label = stage == TaskStage.completed ? '查看定稿' : stage.label;
      return Material(
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        child: Row(
          children: [
            Expanded(
              child: TextButton.icon(
                key: const ValueKey('studio-linked-goal'),
                style: TextButton.styleFrom(alignment: Alignment.centerLeft),
                onPressed: widget.enabled ? () => open(current) : null,
                icon: Icon(
                  current.accepted
                      ? Icons.task_alt
                      : Icons.account_tree_outlined,
                  size: 17,
                ),
                label: Text(
                  '$label · ${current.title}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            if (entries.length > 1)
              PopupMenuButton<GoalSummary>(
                tooltip: '本会话的 ${entries.length} 个目标',
                enabled: widget.enabled,
                onSelected: open,
                itemBuilder: (context) => [
                  for (final g in entries)
                    PopupMenuItem(
                      value: g,
                      child: Text(
                        '${PersonalTask.goal(g).stage.label} · ${g.title}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
          ],
        ),
      );
    },
  );
}
