// Foreground projection of native records. No action here launches a model,
// replays an operation, recovers a grant or carries over a prior approval.
import 'dart:async';

import 'package:flutter/material.dart';

import 'src/rust/api/studio.dart';
import 'src/rust/api/host.dart' show RunSummary;
import 'src/rust/api/goals.dart';
import 'src/rust/api/collaboration.dart';
import 'run_phase.dart';
import 'mission_panel.dart' as mission show phaseLabel;

class RecoveryIndex extends StatefulWidget {
  const RecoveryIndex({
    super.key,
    required this.handle,
    required this.project,
    required this.current,
    this.goal,
    this.mission,
    this.run,
    this.batch,
    this.sources,
  });
  final String handle;
  final StudioProject project;
  final bool Function() current;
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
      final fresh = await studioRecovery(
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

  Widget row(
    String title,
    String status,
    bool Function(StudioRecovery) matches,
    VoidCallback? open,
  ) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(status),
      trailing: open == null ? null : const Icon(Icons.chevron_right),
      onTap: loading || open == null
          ? null
          : () => inspect(matches: matches, open: open),
    );
  }

  @override
  Widget build(BuildContext context) {
    final data = rows;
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
          if (data.batch case final b?)
            row(
              '项目修复 · ${b.completed}/${b.total} 步',
              '${b.uncertain ? "结果未确认，先核对调用" : "重新连接并运行原测试，核对文件后恢复"} · ${b.used}/${b.budget} 次',
              (r) => r.batch == b,
              widget.batch,
            ),
          for (final g in data.goals)
            row(
              '任务记忆 · ${g.title}',
              g.uncertain
                  ? '结果未确认，先核对原任务'
                  : '${g.completed}/${g.total} 步 · 记忆需另行授权',
              (r) => r.goals.contains(g),
              widget.goal == null ? null : () => widget.goal!(g),
            ),
          if (data.goals.isNotEmpty && widget.sources != null)
            TextButton(
              onPressed: loading ? null : widget.sources,
              child: const Text('预览任务记忆'),
            ),
          for (final run in data.runs)
            row(
              '工作区 · ${run.runId}',
              '${phaseLabel(run.phase)} · ${run.steps} 步',
              (r) => r.runs.contains(run),
              widget.run == null ? null : () => widget.run!(run),
            ),
          for (final m in data.missions)
            row(
              '个人协作 · ${m.title}',
              '${mission.phaseLabel(m.state)} · ${m.completed}/${m.total} 步 · ${m.spent}/${m.budget} tokens',
              (r) => r.missions.contains(m),
              widget.mission == null ? null : () => widget.mission!(m),
            ),
          if (data.goals.isEmpty &&
              data.batch == null &&
              data.missions.isEmpty &&
              data.runs.isEmpty)
            const Text('暂无已绑定目标、待继续的协作或关联工作区任务。'),
        ],
      ],
    );
  }
}
