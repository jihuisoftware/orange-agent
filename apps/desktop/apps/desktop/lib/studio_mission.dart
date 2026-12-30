import 'package:flutter/material.dart';

import 'mission_driver.dart';
import 'mission_editor.dart' show roles;
import 'personal_task.dart';
import 'personal_navigation.dart';
import 'src/rust/api/collaboration.dart';
import 'src/rust/api/studio.dart' show SessionHead;
import 'text_goal_session.dart';

/// A plan is a proposal, never approval to contact a device or load a model.
class StudioMissionPreview extends StatelessWidget {
  const StudioMissionPreview({
    super.key,
    required this.plan,
    required this.save,
    required this.back,
    this.delegate,
    this.delegated = false,
  });
  final MissionPlan plan;
  final VoidCallback save, back;
  final bool delegated;
  final VoidCallback? delegate;

  @override
  Widget build(BuildContext context) {
    final numbers = {
      for (final (i, row) in plan.assignments.indexed) row.slot: i + 1,
    };
    final reserved = plan.assignments.fold<int>(0, (n, s) => n + s.limit);
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('多 Agent 分工预览'),
      scrollable: true,
      content: SizedBox(
        width: 550,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(plan.objective, style: theme.textTheme.titleMedium),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                Chip(label: Text('${plan.assignments.length} 步')),
                Chip(
                  label: Text(plan.parallel == true ? '本机最多 2 路并行' : '顺序执行'),
                ),
                Chip(label: Text('首次最多 $reserved / ${plan.budget} tokens')),
              ],
            ),
            const SizedBox(height: 8),
            const Text('每个角色只读目标、本步指令及列出的上游结果。保存不会启动模型、发送内容或授予文件权限。'),
            if (plan.automatic)
              const Text('本机批准后在前台按计划分工、复核并合并。独立后台须另行委托，设备任务逐步确认。'),
            const Divider(height: 24),
            for (final (i, step) in plan.assignments.indexed)
              Padding(
                padding: const EdgeInsets.only(bottom: 14),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    CircleAvatar(
                      radius: 14,
                      child: Text(
                        '${i + 1}',
                        style: theme.textTheme.labelMedium,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${roles[step.role]} · ${step.limit} tokens · ${step.inputs.isEmpty ? "无上游" : "读取第 ${step.inputs.map((s) => numbers[s]).join("、")} 步"}',
                            style: theme.textTheme.labelLarge,
                          ),
                          const SizedBox(height: 3),
                          Text(step.instruction),
                          if (step.requiredText.isNotEmpty)
                            Text('验收需包含「${step.requiredText}」'),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            if (!delegated) const Text('保存前台协作草稿后可编辑分工、选择模型并批准。前台协作随原会话归档或删除。'),
            if (delegate != null)
              Text(
                delegated
                    ? '该草稿已有委托，请从原后台核对实际分工与进度。'
                    : '独立后台按目标生成只读分工，在一个执行位置依次处理。核对分工和预算后再委托。',
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(onPressed: back, child: const Text('其他任务方式')),
        if (delegate != null)
          OutlinedButton(
            key: const ValueKey('mission-to-daemon'),
            onPressed: delegate,
            child: Text(delegated ? '核对原后台协作' : '预览后台协作'),
          ),
        if (!delegated)
          FilledButton(
            key: const ValueKey('mission-save-studio'),
            onPressed: save,
            child: const Text('保存协作草稿'),
          ),
      ],
    );
  }
}

/// Mission summaries are refreshed by the profile driver. Opening the detail
/// requires the original session grant and an exact mission revision in Rust.
class StudioMissionStrip extends StatelessWidget {
  const StudioMissionStrip({
    super.key,
    required this.session,
    required this.driver,
    required this.head,
    required this.enabled,
  });
  final TextGoalSession session;
  final MissionDriver driver;
  final SessionHead head;
  final bool enabled;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: driver,
    builder: (context, _) {
      if (!driver.visible || !session.matches(driver.handle)) {
        return const SizedBox.shrink();
      }
      final entries = driver.rows.where(
        (e) =>
            e.origin?.projectId == head.projectId &&
            e.origin?.sessionId == head.id,
      );
      final entry =
          entries.where((e) => e.state == 'uncertain').firstOrNull ??
          entries
              .where((e) => e.origin!.sessionRevision == head.revision)
              .firstOrNull ??
          entries.firstOrNull;
      if (entry == null) return const SizedBox.shrink();
      final continuation = MissionContinuation(entry);
      return Material(
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        child: ListTile(
          key: const ValueKey('studio-linked-mission'),
          dense: true,
          leading: const Icon(Icons.groups_outlined),
          title: Text(
            '协作 · ${continuation.stage.label} · ${entry.completed}/${entry.total} 步 · ${entry.spent}/${entry.budget} tokens',
          ),
          subtitle: Text(
            '${entry.title} · ${continuation.next}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: !enabled
              ? null
              : () {
                  if (PersonalNavigation.current(context) ==
                          PersonalSection.studio &&
                      session.selectMission(driver.handle, entry)) {
                    PersonalNavigation.jumpTo(context, PersonalSection.goal);
                  }
                },
        ),
      );
    },
  );
}
