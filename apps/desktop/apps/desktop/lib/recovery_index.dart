// Foreground projection of native records. No action here launches a model,
// replays an operation, recovers a grant or carries over a prior approval.
import 'dart:async';

import 'package:flutter/material.dart';

import 'src/rust/api/studio.dart';
import 'src/rust/api/host.dart' show RunSummary;
import 'src/rust/api/goals.dart';
import 'src/rust/api/collaboration.dart';
import 'personal_task.dart';
import 'studio_tools.dart' show toolScope;
import 'run_phase.dart';
import 'mission_panel.dart' as mission show phaseLabel;

class RecoveryIndex extends StatefulWidget {
  const RecoveryIndex({
    super.key,
    required this.handle,
    required this.project,
    required this.current,
    this.session,
    this.tool,
    this.goal,
    this.mission,
    this.run,
    this.batch,
    this.sources,
  });
  final String handle;
  final StudioProject project;
  final bool Function() current;
  final ValueChanged<SessionRecovery>? session;
  final ValueChanged<ToolRecovery>? tool;
  final ValueChanged<GoalSummary>? goal;
  final ValueChanged<MissionSummary>? mission;
  final ValueChanged<RunSummary>? run;
  final VoidCallback? batch, sources;
  @override
  State<RecoveryIndex> createState() => _IndexState();
}

class _IndexState extends State<RecoveryIndex> with WidgetsBindingObserver {
  StudioRecovery? rows;
  String? notice;
  bool loading = false;
  Timer? expiry;
  int epoch = 0;
  bool expanded = false, attentionOnly = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    expiry?.cancel();
    ++epoch;
    super.dispose();
  }

  void clear() {
    expiry?.cancel();
    ++epoch;
    rows = null;
    expanded = attentionOnly = false;
    loading = false;
    notice = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && mounted) setState(clear);
  }

  @override
  void didUpdateWidget(RecoveryIndex old) {
    super.didUpdateWidget(old);
    if (widget.handle != old.handle || widget.project != old.project) clear();
  }

  Future<void> inspect({
    bool Function(StudioRecovery)? matches,
    VoidCallback? open,
    bool passive = false,
  }) async {
    if (loading || !widget.current()) return;
    final n = ++epoch;
    expiry?.cancel();
    if (!passive) {
      setState(() {
        loading = true;
        notice = null;
      });
    }
    try {
      final fresh = await studioTaskRecovery(
        handle: widget.handle,
        projectId: widget.project.id,
        revision: widget.project.revision,
      );
      if (!mounted || epoch != n) return;
      if (!widget.current()) {
        setState(clear);
        return;
      }
      final ok = matches?.call(fresh) ?? true;
      setState(() {
        rows = fresh;
        loading = false;
        if (!ok) notice = '记录已经变化，已刷新，请重新核对。';
      });
      expiry = Timer(const Duration(seconds: 5), () {
        if (!mounted || epoch != n) return;
        if (!widget.current()) {
          setState(clear);
          return;
        }
        unawaited(inspect(passive: true));
      });
      if (ok && open != null) open();
    } catch (_) {
      if (mounted && epoch == n) {
        setState(() {
          clear();
          notice = '无法确认项目版本或权限。请重新打开项目。';
        });
      }
    }
  }

  String sessionStatus(SessionRecovery entry) {
    final state = switch (entry.state) {
      'review' => '排队授权已失效，核对内容和路径后可重新批准',
      'device_pending' => '设备结果未确认，可回到原会话查询',
      'unknown' => '结果未确认，回到原会话核对',
      'queued' => '等待调度，查看队列',
      'running' => '执行中，查看进度',
      'stopping' => '正在停止，等待结果',
      'paused' => '已暂停，查看队列',
      'draft' => '继续编辑草稿',
      _ => '请核对原记录',
    };
    return '第 ${entry.head.turnCount + 1} 轮 · ${entry.device ? "自有设备 · " : ""}$state';
  }

  // Native progress rows are always looked up again on open. Only their
  // projection is sorted, never the underlying execution queue.
  Widget tile(_Entry entry) {
    final task = entry.task;
    return ListTile(
      key: ValueKey((task.source, task.scope, task.nativeId)),
      contentPadding: EdgeInsets.zero,
      title: Text(entry.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${task.stage.label} · ${task.source == TaskSource.repairRevision ? "版本 " : ""}${task.label}\n${entry.status}',
          ),
          if (entry.receipt case final ref?) SelectableText(ref),
        ],
      ),
      trailing: entry.open == null ? null : const Icon(Icons.chevron_right),
      onTap: loading || entry.open == null
          ? null
          : () => inspect(matches: entry.matches, open: entry.open),
    );
  }

  List<_Entry> collect(StudioRecovery data) => [
    for (final item in data.tools)
      _Entry(
        item.kind == 'service'
            ? PersonalTask.link(item)
            : PersonalTask.tool(
                toolScope(widget.project, item.head),
                item.kind,
                item.id,
                item.state,
              ),
        '${switch (item.kind) {
          'service' => '独立后台',
          'flow' => '插件工作流',
          'sales' => '销售报告',
          'markdown' => '研究报告',
          _ => 'MCP 调用',
        }} · ${item.head?.title ?? "项目"}',
        switch ((item.kind, item.state)) {
          ('service', _) =>
            '上次记录 · 选择原后台资料目录，${PersonalTask.serviceNext(item.state)}',
          ('sales', _) => '只读核对原目录中的 Excel 和 Word 文件',
          ('markdown', _) => '仅核对已保存的 Markdown 原文件，不重新生成',
          ('flow', _) => PersonalTask.flowNext(item),
          _ => '结果未确认，按原编号核对，不重发',
        },
        (r) => r.tools.contains(item),
        widget.tool == null ||
                item.kind == 'mcp' ||
                item.kind == 'flow' && item.state == 'unknown'
            ? null
            : () => widget.tool!(item),
        receipt: item.state == 'unknown' && item.kind != 'service'
            ? item.pendingCall ?? item.id
            : null,
      ),
    for (final item in data.sessions)
      _Entry(
        PersonalTask.session(item),
        '会话 · ${item.head.title}',
        sessionStatus(item),
        (r) => r.sessions.contains(item),
        widget.session == null ? null : () => widget.session!(item),
      ),
    if (data.batch case final b?)
      _Entry(
        PersonalTask.repair(widget.project.id, b),
        '项目修复 · ${b.completed}/${b.total} 步',
        '${b.uncertain ? "结果未确认，先核对调用" : "重新连接并运行原测试，核对文件后恢复"} · ${b.used}/${b.budget} 次',
        (r) => r.batch == b,
        widget.batch,
      ),
    for (final g in data.goals)
      _Entry(
        PersonalTask.goal(g),
        '${g.origin == null ? "任务记忆" : "会话目标"} · ${g.title}',
        g.execution != null
            ? '自有设备 · ${g.completed}/${g.total} 步 · 上限 ${g.execution!.tokenLimit} tokens'
            : g.uncertain
            ? '结果未确认，先核对原任务'
            : '${g.completed}/${g.total} 步 · 记忆需另行授权',
        (r) => r.goals.contains(g),
        widget.goal == null ? null : () => widget.goal!(g),
      ),
    for (final run in data.runs)
      _Entry(
        PersonalTask.run(run),
        '工作区 · ${run.runId}',
        '${phaseLabel(run.phase)} · ${run.steps} 步 · ${run.invocations} 次调用',
        (r) => r.runs.contains(run),
        widget.run == null ? null : () => widget.run!(run),
      ),
    for (final m in data.missions)
      _Entry(
        PersonalTask.mission(m),
        '${m.origin == null ? "个人协作" : "会话协作"} · ${m.title}',
        '${mission.phaseLabel(m.state)} · ${m.completed}/${m.total} 步 · ${m.spent}/${m.budget} tokens',
        (r) => r.missions.contains(m),
        widget.mission == null ? null : () => widget.mission!(m),
      ),
  ];

  @override
  Widget build(BuildContext context) {
    final data = rows;
    final entries = data == null ? <_Entry>[] : collect(data);
    final pending = entries.where((e) => e.task.stage.needsAttention).toList();
    final visible = [
      ...pending.where((e) => e.task.stage == TaskStage.uncertain),
      ...pending.where((e) => e.task.stage != TaskStage.uncertain),
      if (!attentionOnly) ...entries.where((e) => !e.task.stage.needsAttention),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OutlinedButton.icon(
          key: const ValueKey('resume-index'),
          icon: const Icon(Icons.history),
          label: Text(data == null ? '继续已有任务' : '收起待继续任务'),
          onPressed: loading
              ? null
              : data == null
              ? () => inspect()
              : () => setState(clear),
        ),
        if (loading) const LinearProgressIndicator(),
        if (notice != null) Text(notice!),
        if (data != null) ...[
          const Text('只核对进度。打开后仍需确认权限与下一步，不会重发请求。'),
          if (entries.isNotEmpty) ...[
            Wrap(
              spacing: 6,
              children: [
                ChoiceChip(
                  label: Text('全部 ${entries.length}'),
                  selected: !attentionOnly,
                  onSelected: (_) => setState(() {
                    attentionOnly = false;
                    expanded = false;
                  }),
                ),
                ChoiceChip(
                  key: const ValueKey('task-attention'),
                  label: Text('待处理 ${pending.length}'),
                  selected: attentionOnly,
                  onSelected: (_) => setState(() {
                    attentionOnly = true;
                    expanded = false;
                  }),
                ),
              ],
            ),
            if (visible.isEmpty) const Text('暂无需要你处理的任务。'),
            for (final entry in visible.take(expanded ? visible.length : 6))
              tile(entry),
            if (visible.length > 6)
              TextButton(
                onPressed: () => setState(() => expanded = !expanded),
                child: Text(expanded ? '收起列表' : '查看全部 ${visible.length} 项'),
              ),
          ],
          if (data.goals.isNotEmpty && widget.sources != null)
            TextButton(
              onPressed: loading ? null : widget.sources,
              child: const Text('预览任务记忆'),
            ),
          if (data.sessions.isEmpty &&
              data.tools.isEmpty &&
              data.goals.isEmpty &&
              data.batch == null &&
              data.missions.isEmpty &&
              data.runs.isEmpty)
            const Text('暂无待继续的草稿、任务或协作。'),
        ],
      ],
    );
  }
}

class _Entry {
  const _Entry(
    this.task,
    this.title,
    this.status,
    this.matches,
    this.open, {
    this.receipt,
  });
  final String? receipt;
  final PersonalTask task;
  final String title, status;
  final bool Function(StudioRecovery) matches;
  final VoidCallback? open;
}
