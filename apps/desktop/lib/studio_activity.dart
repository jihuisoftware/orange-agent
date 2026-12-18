import 'dart:async';

import 'package:flutter/material.dart';

import 'agent_controller.dart';
import 'device_plan_center.dart';
import 'personal_navigation.dart';
import 'run_phase.dart';
import 'src/rust/api/goals.dart';
import 'src/rust/api/host.dart';
import 'studio_controller.dart';

/// Read-only. A pending action can only be approved on the original task page.
class StudioActivity extends StatefulWidget {
  const StudioActivity({
    super.key,
    required this.studio,
    required this.agent,
    required this.ready,
    this.coder = false,
    required this.close,
  });
  final StudioController studio;
  final AgentController? agent;
  final bool ready;
  final bool coder;
  final VoidCallback close;
  @override
  State<StudioActivity> createState() => _StudioActivityState();
}

class _StudioActivityState extends State<StudioActivity> {
  Future<List<GoalSummary>>? summaries;
  StudioController get c => widget.studio;
  void go(PersonalSection section) {
    widget.close();
    PersonalNavigation.jumpTo(context, section);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final agent = widget.agent;
    final room = c.room;
    return ColoredBox(
      color: colors.surfaceContainerLow,
      child: ListView(
        primary: false,
        padding: const EdgeInsets.all(14),
        children: [
          Row(
            children: [
              Expanded(child: Text('任务进度', style: theme.textTheme.titleMedium)),
              IconButton(
                tooltip: '收起任务进度',
                onPressed: widget.close,
                icon: const Icon(Icons.close, size: 18),
              ),
            ],
          ),
          const Divider(),
          Text('当前会话', style: theme.textTheme.labelLarge),
          const SizedBox(height: 8),
          Text(
            c.sending
                ? (c.stopping
                      ? '正在停止'
                      : c.preview.isEmpty
                      ? '等待本机模型'
                      : '生成中 · ${c.preview.runes.length} 个字符')
                : room?.head.unconfirmed == true
                ? '上次回答未确认'
                : c.busy
                ? '正在核对记录'
                : '${room?.head.turnCount ?? 0} 轮完整问答',
          ),
          const SizedBox(height: 6),
          Text(
            widget.ready
                ? (widget.coder ? '本机代码模型已连接' : '本机通用模型已连接')
                : '本机模型未就绪',
            style: theme.textTheme.bodySmall,
          ),
          if (c.sending)
            TextButton(
              onPressed: c.stopping ? null : c.stop,
              child: const Text('停止本次回答'),
            ),
          const Divider(height: 28),
          Text('关联工作区任务', style: theme.textTheme.labelLarge),
          const SizedBox(height: 8),
          if (agent != null)
            ListenableBuilder(
              listenable: agent,
              builder: (context, _) {
                final run = agent.view;
                if (run == null ||
                    c.project?.locked != false ||
                    run.workspaceId != c.project?.workspaceId ||
                    !widget.studio.live(c.generation)) {
                  return const Text('暂无此项目的当前任务');
                }
                return TaskProgress(
                  view: run,
                  open: () => go(
                    run.phase == 'recovery_required'
                        ? PersonalSection.recovery
                        : PersonalSection.task,
                  ),
                );
              },
            ),
          const Divider(height: 28),
          DevicePlanCenter(key: ValueKey(c.handle), handle: c.handle),
          const Divider(height: 28),
          Text('个人文本目标', style: theme.textTheme.labelLarge),
          const SizedBox(height: 4),
          if (summaries == null)
            TextButton(
              onPressed: c.busy
                  ? null
                  : () {
                      final reading = listTextGoals(handle: c.handle);
                      setState(() {
                        summaries = reading;
                      });
                    },
              child: const Text('查看本机目标进度'),
            )
          else
            FutureBuilder<List<GoalSummary>>(
              future: summaries,
              builder: (context, state) {
                if (state.hasError) return const Text('无法读取目标进度');
                if (!state.hasData) return const LinearProgressIndicator();
                final rows = state.requireData
                    .where((g) => !g.accepted)
                    .take(5)
                    .toList();
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (rows.isEmpty) const Text('暂无待处理目标'),
                    for (final row in rows) ...[
                      const SizedBox(height: 12),
                      Text(
                        row.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (row.total > 0)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: LinearProgressIndicator(
                            value: row.completed / row.total,
                          ),
                        ),
                      Text(
                        row.uncertain
                            ? '结果待核对'
                            : row.total == 0
                            ? '计划草稿'
                            : row.total == row.completed
                            ? '待验收'
                            : '已完成 ${row.completed}/${row.total} 步',
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                    const SizedBox(height: 12),
                    TextButton(
                      onPressed: () => go(PersonalSection.goal),
                      child: const Text('打开文本目标'),
                    ),
                  ],
                );
              },
            ),
        ],
      ),
    );
  }
}

class TaskProgress extends StatelessWidget {
  const TaskProgress({super.key, required this.view, required this.open});
  final AgentRunView view;
  final VoidCallback open;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(phaseLabel(view.phase)),
      Text(
        '${view.steps} 步 · ${view.invocations} 次模型调用',
        style: Theme.of(context).textTheme.bodySmall,
      ),
      if (view.pending.isNotEmpty) ...[
        const SizedBox(height: 8),
        Text('待批准 ${view.pending.length} 项'),
        for (final op in view.pending.take(4))
          Text(
            op.toolName,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontFamily: 'monospace'),
          ),
      ],
      TextButton(
        onPressed: open,
        child: Text(view.pending.isEmpty ? '查看任务' : '回到任务页核对'),
      ),
    ],
  );
}
