import 'dart:async';

import 'package:flutter/material.dart';

import 'agent_controller.dart';
import 'device_plan_center.dart';
import 'personal_navigation.dart';
import 'personal_task.dart';
import 'project_progress.dart';
import 'project_activity.dart';
import 'run_phase.dart';
import 'recovery_index.dart';
import 'src/rust/api/goals.dart';
import 'src/rust/api/host.dart';
import 'src/rust/api/studio.dart' show SessionRecovery, ToolRecovery;
import 'studio_controller.dart';
import 'studio_deliveries.dart';
import 'studio_tools.dart' show toolScope;
import 'src/rust/api/studio.dart' show StudioDelivery;
import 'text_goal_session.dart';
import 'mission_driver.dart';
import 'mission_activity.dart';

/// Read-only. A pending action can only be approved on the original task page.
class StudioActivity extends StatefulWidget {
  const StudioActivity({
    super.key,
    required this.studio,
    required this.agent,
    required this.ready,
    this.coder = false,
    this.deviceLabel,
    this.onSources,
    this.onRecoverSession,
    this.onRecoverTool,
    this.onDelivery,
    this.deliveryRevision = 0,
    this.onTools,
    required this.close,
    this.goalSession,
    this.workspace,
    this.onProjectDesk,
    this.projectInput,
    this.onProjectDraft,
    this.toWorkspaceDraft,
    this.missions,
  });
  final StudioController studio;
  final WorkspaceView? workspace;
  final ValueChanged<WorkspaceView>? onProjectDesk;
  final ProjectInput? projectInput;
  final ValueChanged<ProjectDraft>? onProjectDraft;
  final TextGoalSession? goalSession;
  final bool Function(String)? toWorkspaceDraft;
  final MissionDriver? missions;
  final AgentController? agent;
  final bool ready;
  final bool coder;
  final String? deviceLabel;
  final VoidCallback? onSources, onTools;
  final ValueChanged<SessionRecovery>? onRecoverSession;
  final ValueChanged<ToolRecovery>? onRecoverTool;
  final ValueChanged<StudioDelivery>? onDelivery;
  final int deliveryRevision;
  final VoidCallback close;
  @override
  State<StudioActivity> createState() => _StudioActivityState();
}

class _StudioActivityState extends State<StudioActivity> {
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
    final project = c.project;
    final workspace = widget.workspace;
    final section = PersonalNavigation.current(context);
    final body = ListView(
      primary: false,
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
      children: [
        if (project != null && !project.locked && !c.hidden)
          RecoveryIndex(
            key: ValueKey((
              'resume',
              project.id,
              project.revision,
              room?.head.id,
              widget.deliveryRevision,
              workspace,
            )),
            handle: c.handle,
            project: project,
            current: () =>
                mounted &&
                !c.busy &&
                !c.hidden &&
                c.project == project &&
                c.live(c.generation),
            sources: widget.onSources,
            session: widget.onRecoverSession,
            tool: widget.onRecoverTool,
            goal: widget.goalSession == null
                ? null
                : (row) {
                    if (widget.goalSession!.select(c.handle, row)) {
                      go(PersonalSection.goal);
                    }
                  },
            mission: widget.goalSession == null
                ? null
                : (row) {
                    if (widget.goalSession!.selectMission(c.handle, row)) {
                      go(PersonalSection.goal);
                    }
                  },
            run: agent == null || workspace == null
                ? null
                : (row) async {
                    if (row.workspaceId != workspace.workspaceId ||
                        agent.busy ||
                        agent.cancelling ||
                        (agent.active && agent.runId != row.runId)) {
                      return;
                    }
                    await agent.load(
                      row.runId,
                      reopen: true,
                      expectedWorkspace: workspace.workspaceId,
                      observedSummary: row,
                    );
                    if (!mounted ||
                        c.hidden ||
                        c.project != project ||
                        agent.runId != row.runId) {
                      return;
                    }
                    go(
                      row.phase == 'recovery_required'
                          ? PersonalSection.recovery
                          : PersonalSection.task,
                    );
                  },
            batch: workspace == null || widget.onProjectDraft == null
                ? null
                : () {
                    widget.onProjectDraft!((
                      handle: c.handle,
                      project: project.id,
                      revision: project.revision,
                      workspace: workspace,
                      tests: const [],
                      text: '',
                      origin: null,
                      checkpoint: null,
                      assistantAttempt: null,
                      repairReview: null,
                    ));
                  },
          ),
        Text('当前会话', style: theme.textTheme.labelLarge),
        if (room != null &&
            project != null &&
            !project.locked &&
            !c.hidden &&
            !room.head.archived &&
            !room.head.unconfirmed &&
            room.head.projectId == project.id &&
            widget.onDelivery != null &&
            (section == null || section == PersonalSection.studio))
          StudioDeliveries(
            key: ValueKey((
              'deliveries',
              widget.deliveryRevision,
              c.handle,
              toolScope(project, room.head),
            )),
            handle: c.handle,
            scope: toolScope(project, room.head),
            open: c.busy ? null : widget.onDelivery,
          ),
        const SizedBox(height: 8),
        Text(
          c.sending
              ? (c.stopping
                    ? '正在停止'
                    : c.preview.isEmpty
                    ? (c.deviceTurn ? '等待设备回答' : '等待本机模型')
                    : '生成中 · ${c.preview.runes.length} 个字符')
              : room?.head.unconfirmed == true
              ? '上次回答未确认'
              : c.busy
              ? '正在核对记录'
              : '${room?.head.turnCount ?? 0} 轮完整问答',
        ),
        const SizedBox(height: 6),
        Text(
          widget.deviceLabel ??
              (widget.ready
                  ? (widget.coder ? '本机代码模型已连接' : '本机通用模型已连接')
                  : '本机模型未就绪'),
          style: theme.textTheme.bodySmall,
        ),
        if (c.sending)
          TextButton(
            onPressed: c.stopping ? null : c.stop,
            child: const Text('停止本次回答'),
          ),
        if (widget.onTools != null)
          TextButton.icon(
            key: const ValueKey('studio-tools'),
            onPressed: c.busy ? null : widget.onTools,
            icon: const Icon(Icons.handyman_outlined, size: 18),
            label: const Text('项目工具与插件'),
          ),
        if (widget.onSources != null)
          TextButton.icon(
            key: const ValueKey('studio-sources'),
            onPressed: c.busy ? null : widget.onSources,
            icon: const Icon(Icons.library_books_outlined, size: 18),
            label: const Text('项目摘要与引用'),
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
        if (project != null &&
            project.workspaceId != null &&
            !c.hidden &&
            (section == null || section == PersonalSection.studio)) ...[
          if (project.locked ||
              workspace == null ||
              workspace.workspaceId != project.workspaceId ||
              !workspace.permissionActive ||
              !workspace.sessionAccess ||
              workspace.sessionToken == null)
            const Text('编程目标已隐藏，请先恢复关联目录的访问权限。')
          else
            ProjectActivity(
              key: ValueKey((
                c.handle,
                project.id,
                project.revision,
                workspace,
                room?.head.id,
              )),
              handle: c.handle,
              project: project,
              workspace: workspace,
              open: widget.onProjectDesk,
              input: widget.projectInput,
              copy: widget.onProjectDraft,
            ),
          const Divider(height: 28),
        ],
        DevicePlanCenter(
          key: ValueKey(('device-plans', c.handle)),
          handle: c.handle,
          toWorkspaceDraft: widget.toWorkspaceDraft,
        ),
        const Divider(height: 28),
        if (widget.missions != null &&
            widget.goalSession != null &&
            widget.missions!.handle == c.handle) ...[
          MissionActivity(
            key: ValueKey((widget.missions, widget.goalSession)),
            driver: widget.missions!,
            projectId: c.projectId,
            session: widget.goalSession!,
            modelReady: widget.ready && !widget.coder,
            open: () => go(PersonalSection.goal),
          ),
          const Divider(height: 28),
        ],
        _TextGoals(
          key: ValueKey((
            'text-goals',
            c.handle,
            project?.id,
            project?.revision,
            room?.head.id,
            workspace,
          )),
          studio: c,
          session: widget.goalSession,
          open: () => go(PersonalSection.goal),
        ),
      ],
    );
    return Material(
      color: colors.surfaceContainerLow,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 6, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text('任务进度', style: theme.textTheme.titleMedium),
                ),
                IconButton(
                  tooltip: '收起任务进度',
                  onPressed: widget.close,
                  icon: const Icon(Icons.close, size: 18),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(child: body),
        ],
      ),
    );
  }
}

class _TextGoals extends StatefulWidget {
  const _TextGoals({
    super.key,
    required this.studio,
    required this.session,
    required this.open,
  });
  final StudioController studio;
  final TextGoalSession? session;
  final VoidCallback open;
  @override
  State<_TextGoals> createState() => _TextGoalsState();
}

class _TextGoalsState extends State<_TextGoals> {
  List<GoalSummary>? records;
  int ticket = 0;
  bool listing = false, failed = false, finished = false, expanded = false;
  bool linkedOnly = false;

  Future<void> refresh({bool? linked}) async {
    final current = ++ticket;
    final studio = widget.studio;
    final generation = studio.generation;
    final project = studio.project, head = studio.room?.head;
    final only = linked ?? linkedOnly;
    if (studio.hidden ||
        studio.busy ||
        project == null ||
        project.locked ||
        (only && (head == null || head.archived))) {
      return;
    }
    setState(() {
      listing = true;
      failed = false;
      records = null;
      linkedOnly = only;
      expanded = false;
    });
    try {
      final rows = only
          ? await listStudioTextGoals(
              handle: studio.handle,
              projectId: project.id,
              projectRevision: project.revision,
              sessionId: head!.id,
            )
          : await listTextGoals(handle: studio.handle);
      if (!mounted || ticket != current) return;
      if (!identical(studio, widget.studio) ||
          !studio.live(generation) ||
          studio.project != project ||
          studio.room?.head != head) {
        return;
      }
      if (!only) widget.session?.reconcile(studio.handle, rows);
      final scoped = rows
          .where((r) => r.origin == null || r.origin!.projectId == project.id)
          .toList();
      setState(() {
        records = scoped;
        finished = scoped.isNotEmpty && scoped.every((r) => r.accepted);
      });
    } catch (_) {
      if (mounted && ticket == current) setState(() => failed = true);
    } finally {
      if (mounted && ticket == current) setState(() => listing = false);
    }
  }

  void jump(GoalSummary row) {
    final studio = widget.studio;
    if (studio.hidden || !studio.live(studio.generation)) return;
    if (widget.session?.select(studio.handle, row) == true) {
      widget.open();
    }
  }

  String status(GoalSummary row) {
    if (row.deliveryState == 'failed') return '定稿未通过检查';
    if (row.deliveryState == 'correcting' && !row.uncertain) {
      return '已保留原稿，等待继续纠正';
    }
    if (row.execution case final run?) {
      return '自有设备 · ${PersonalTask.executionStage(run).label} · ${run.completed}/${run.total} 步 · 上限 ${run.tokenLimit} tokens';
    }
    if (row.uncertain) return '结果待核对';
    if (row.accepted) return '已验收';
    if (row.total == 0) return '计划草稿';
    if (row.completed == row.total) return '待验收';
    return '已完成 ${row.completed}/${row.total} 步';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final list = records;
    final visible =
        list?.where((row) => row.accepted == finished).toList() ??
        const <GoalSummary>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                linkedOnly ? '本会话目标' : '个人文本目标',
                style: theme.textTheme.labelLarge,
              ),
            ),
            if (list != null)
              IconButton(
                tooltip: '刷新本机目标',
                icon: const Icon(Icons.refresh, size: 19),
                onPressed: refresh,
              ),
          ],
        ),
        if (widget.studio.room?.head.archived == false && !listing)
          TextButton(
            key: const ValueKey('session-goals'),
            onPressed: widget.studio.busy
                ? null
                : () => refresh(linked: !linkedOnly),
            child: Text(linkedOnly ? '查看个人与本项目目标' : '查看本会话目标'),
          ),
        if (listing)
          const LinearProgressIndicator()
        else if (list == null) ...[
          if (failed) const Text('无法读取目标进度'),
          TextButton(
            onPressed: widget.studio.busy ? null : refresh,
            child: const Text('查看本机目标进度'),
          ),
        ] else ...[
          if (list.any((r) => r.accepted))
            Wrap(
              spacing: 6,
              children: [
                for (final entry in const [(false, '待处理'), (true, '已验收')])
                  ChoiceChip(
                    label: Text(entry.$2),
                    selected: finished == entry.$1,
                    onSelected: (_) => setState(() {
                      finished = entry.$1;
                      expanded = false;
                    }),
                  ),
              ],
            ),
          if (visible.isEmpty) Text(finished ? '暂无已验收目标' : '暂无待处理目标'),
          for (final row in visible.take(expanded ? visible.length : 5))
            Card(
              color: theme.colorScheme.surface,
              elevation: 0,
              margin: const EdgeInsets.symmetric(vertical: 4),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: ValueKey('activity-goal-${row.id}'),
                onTap: widget.session == null ? null : () => jump(row),
                child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              row.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (widget.session != null)
                            const Icon(Icons.chevron_right, size: 17),
                        ],
                      ),
                      if (row.total > 0)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: LinearProgressIndicator(
                            value: row.completed / row.total,
                          ),
                        ),
                      const SizedBox(height: 6),
                      Text(status(row), style: theme.textTheme.bodySmall),
                      if (widget.session?.hasEdit(row) == true)
                        Text(
                          '有未保存的修改',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.primary,
                          ),
                        ),
                      Text(
                        '${PersonalTask.goalLabel(row.id)}${row.origin == null ? "" : " · 会话关联"}',
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (visible.length > 5)
            TextButton(
              onPressed: () => setState(() => expanded = !expanded),
              child: Text(expanded ? '收起列表' : '查看其余 ${visible.length - 5} 项'),
            ),
          TextButton(onPressed: widget.open, child: const Text('打开文本目标')),
        ],
      ],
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
