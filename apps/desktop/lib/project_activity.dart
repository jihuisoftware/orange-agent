import 'dart:async';

import 'package:flutter/material.dart';

import 'project_progress.dart';
import 'src/rust/api/checks.dart';
import 'src/rust/api/host.dart';
import 'src/rust/api/studio.dart';

/// Local snapshot only. Never pair with a helper or dispatch a schedule here.
class ProjectActivity extends StatefulWidget {
  const ProjectActivity({
    required super.key,
    required this.handle,
    required this.project,
    required this.workspace,
    required this.open,
  });
  final String handle;
  final StudioProject project;
  final WorkspaceView workspace;
  final ValueChanged<WorkspaceView>? open;
  @override
  State<ProjectActivity> createState() => _ProjectActivityState();
}

class _ProjectActivityState extends State<ProjectActivity>
    with WidgetsBindingObserver {
  ProjectActivityView? snapshot;
  bool busy = false, hidden = false;
  String? issue;
  int epoch = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(read());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      hidden = false;
      unawaited(read());
    } else {
      setState(() {
        epoch++;
        busy = false;
        hidden = true;
        snapshot = null;
        issue = null;
      });
    }
  }

  Future<void> read({bool open = false}) async {
    if (hidden || busy) return;
    final ticket = ++epoch;
    final old = snapshot;
    final w = widget.workspace;
    setState(() {
      busy = true;
      issue = null;
      snapshot = null;
    });
    try {
      final row = await inspectProjectActivity(
        handle: widget.handle,
        project: widget.project.id,
        revision: widget.project.revision,
        scope: HostWorkspaceRef(
          workspaceId: w.workspaceId,
          permissionVersion: w.permissionVersion,
          sessionToken: w.sessionToken!,
        ),
      );
      if (!mounted || epoch != ticket) return;
      setState(() {
        snapshot = row;
        busy = false;
        if (open && old != row) issue = '进度已更新，请重新核对。';
      });
      if (open && old == row) widget.open?.call(w);
    } catch (_) {
      if (mounted && ticket == epoch) {
        setState(() {
          busy = false;
          snapshot = null;
          issue = '无法核对项目或目录授权。请刷新项目并检查访问权限。';
        });
      }
    }
  }

  String next(ProjectActivityView g) {
    if (g.pending != null) return '先核对上次操作结果，不要重复执行。';
    if (g.paused) return '在项目工具中核对后恢复。';
    if (g.modelIssue) return '检查模型故障并确认已用额度。';
    if (g.scheduleState case final state?) {
      if (state == 'due') return '已到执行时间，请在项目工具中核对。';
      if (state == 'syncing') return '等待核对原 Linux 任务。';
      return '前台调度 · ${scheduleLabel(state, null)}';
    }
    return switch (g.stage) {
      'ready' => '连接编程工具后生成候选。',
      'review' => '重新核对候选差异，再决定是否写入。',
      'verify' => '请独立复测已写入的文件。',
      'verified' when g.remoteState != null => '请核对 Linux 复测结果和验收条件。',
      'verified' when g.linuxRequired => '先选 Linux 设备并单独批准复测。',
      'verified' when g.assessment => '核对审阅意见与验收条件。',
      'verified' => '核对复测结果后手动验收。',
      'failed' => '核对失败原因，决定是否回滚。',
      'accepted' || 'reverted' => '可在项目工具中查看记录。',
      _ => '请在项目工具中核对当前状态和预算。',
    };
  }

  @override
  Widget build(BuildContext context) {
    if (hidden) return const SizedBox.shrink();
    final g = snapshot;
    final due = int.tryParse(g?.dueUnix ?? '');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '编程目标',
                style: Theme.of(context).textTheme.labelLarge,
              ),
            ),
            IconButton(
              tooltip: '刷新编程进度',
              icon: const Icon(Icons.refresh, size: 19),
              onPressed: busy ? null : () => read(),
            ),
          ],
        ),
        if (busy) const LinearProgressIndicator(),
        if (issue != null) Text(issue!),
        if (g != null) ...[
          Text(
            projectStageLabel(g.stage, g.paused, g.pending),
            key: const ValueKey('project-activity-stage'),
          ),
          Text('模型调用 ${g.used} / ${g.budget} 次'),
          LinearProgressIndicator(value: g.used / g.budget),
          if (g.verifiedPassed > 0 && g.stage != 'reverted')
            Text('独立复测通过 ${g.verifiedPassed} 项'),
          const SizedBox(height: 6),
          Text(next(g)),
          if (due != null &&
              due >= 0 &&
              due <= 8640000000000 &&
              const {'draft', 'waiting', 'detached'}.contains(g.scheduleState))
            Text(
              '最早 ${DateTime.fromMillisecondsSinceEpoch(due * 1000).toString().split(".").first}',
            ),
          Text('本机记录 · 未检查文件或远端', style: Theme.of(context).textTheme.bodySmall),
        ] else if (!busy && issue == null)
          const Text('暂无已保存的编程目标。请在关联目录中手动配对项目工具。'),
        if (widget.open != null && (issue == null || g != null))
          TextButton.icon(
            key: const ValueKey('activity-project-open'),
            onPressed: busy ? null : () => read(open: true),
            icon: const Icon(Icons.code),
            label: const Text('打开项目工具'),
          ),
      ],
    );
  }
}
