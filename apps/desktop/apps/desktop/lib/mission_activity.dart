import 'dart:async';

import 'package:flutter/material.dart';

import 'mission_driver.dart';
import 'mission_editor.dart' show roles;
import 'mission_panel.dart' show phaseLabel, missionIssue, missionTime;
import 'src/rust/api/collaboration.dart';
import 'text_goal_session.dart';

/// Only summaries are shown here. Controls and outputs belong to the
/// revision-checked detail view. Reading this panel never starts the scheduler.
class MissionActivity extends StatefulWidget {
  const MissionActivity({
    super.key,
    required this.driver,
    required this.session,
    required this.open,
    required this.modelReady,
    this.projectId,
  });

  final MissionDriver driver;
  final TextGoalSession session;
  final VoidCallback open;
  final bool modelReady;
  final String? projectId;

  @override
  State<MissionActivity> createState() => _MissionActivityState();
}

class _MissionActivityState extends State<MissionActivity> {
  bool showing = false, loading = false, finished = false, expanded = false;
  String? issue;
  Timer? clock;
  int epoch = 0;
  MissionDriver get driver => widget.driver;
  bool get active => driver.visible && widget.session.matches(driver.handle);

  @override
  void initState() {
    super.initState();
    driver.addListener(changed);
  }

  @override
  void dispose() {
    epoch++;
    clock?.cancel();
    driver.removeListener(changed);
    super.dispose();
  }

  @override
  void didUpdateWidget(MissionActivity old) {
    super.didUpdateWidget(old);
    if (old.driver != driver || old.session != widget.session) {
      old.driver.removeListener(changed);
      driver.addListener(changed);
      reset();
    }
  }

  void reset() {
    epoch++;
    showing = loading = finished = expanded = false;
    issue = null;
    clock?.cancel();
    clock = null;
  }

  void changed() {
    if (!mounted) return;
    if (!active) {
      setState(reset);
      return;
    }
    if (showing) {
      setState(() {});
      scheduleClock();
    }
  }

  void scheduleClock() {
    clock?.cancel();
    if (!active ||
        !showing ||
        !driver.rows.any((r) => r.state == 'active' || r.state == 'paused')) {
      return;
    }
    // The clock only refreshes local time labels, never scheduler state.
    clock = Timer(const Duration(seconds: 15), changed);
  }

  Future<void> browse() async {
    if (loading || !active) return;
    final n = ++epoch;
    setState(() {
      showing = loading = true;
      issue = null;
    });
    try {
      await driver.browse();
    } catch (e) {
      if (mounted && epoch == n && active) issue = missionMessage(e);
    } finally {
      if (mounted && epoch == n && active) {
        setState(() => loading = false);
        scheduleClock();
      }
    }
  }

  bool done(MissionSummary row) =>
      const {'accepted', 'expired', 'cancelled'}.contains(row.state);

  String reason(MissionSummary row) {
    if (driver.running == row.id) {
      return driver.pausing(row.id) ? '本步结束后暂停' : '正在执行当前步骤';
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (['active', 'paused', 'uncertain', 'failed'].contains(row.state) &&
        int.parse(row.expiresUnix) <= now) {
      return '执行窗口已结束';
    }
    switch (row.state) {
      case 'uncertain':
        return '结果未确认，需要单独核对，未自动重试';
      case 'failed':
        return row.issue == null ? '请检查未通过的步骤' : missionIssue(row.issue);
      case 'draft':
        return '等待核对计划和批准';
      case 'review':
        return '等待验收最终产出';
      case 'paused':
        return '已暂停，需要手动继续';
      case 'active':
        if (int.parse(row.startUnix) > now) return '等待定时启动';
        final blocked = driver.blockedReason(row.id, row.revision);
        if (blocked != null) return blocked;
        if (row.issue == 'budget') return '剩余预算不足';
        if (row.automatic && !widget.modelReady) return '等待本机通用模型';
        if (driver.busy) return '等待本机执行槽';
        if (row.issue == 'repair') {
          return row.automatic ? '下一步自动纠正' : '等待手动执行纠正步骤';
        }
        return row.automatic ? '等待前台调度' : '等待手动执行下一步';
      default:
        return phaseLabel(row.state);
    }
  }

  Widget card(BuildContext context, MissionSummary row) {
    final theme = Theme.of(context);
    final running = driver.running == row.id;
    final subtitle = reason(row);
    final terminal = done(row);
    return Card(
      clipBehavior: Clip.antiAlias,
      color: theme.colorScheme.surface,
      elevation: 0,
      margin: const EdgeInsets.symmetric(vertical: 5),
      child: InkWell(
        key: ValueKey('activity-mission-${row.id}'),
        onTap: () {
          if (!active || loading) return;
          if (widget.session.selectMission(driver.handle, row)) widget.open();
        },
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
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
                  const Icon(Icons.chevron_right, size: 18),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '${row.automatic ? "自动" : "手动"} · ${row.completed}/${row.total} 步 · #${row.id.split("-").first}',
                style: theme.textTheme.bodySmall,
              ),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: LinearProgressIndicator(
                  value: row.completed / row.total,
                  semanticsLabel: '已通过步骤',
                ),
              ),
              Text(
                subtitle,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
              if (!terminal && !running && row.nextRole != null)
                Text(
                  '下一步 · ${roles[row.nextRole] ?? row.nextRole}',
                  style: theme.textTheme.bodySmall,
                ),
              if (!terminal &&
                  !running &&
                  (row.ready > 1 || row.waiting > 0 || row.blocked > 0))
                Text(
                  '就绪 ${row.ready} · 等待上游 ${row.waiting} · 受阻 ${row.blocked}',
                  style: theme.textTheme.bodySmall,
                ),
              Text(
                '已用或预留 ${row.spent}/${row.budget} tokens · 余 ${row.budget - row.spent}',
                style: theme.textTheme.bodySmall,
              ),
              if (!terminal &&
                  row.state != 'draft' &&
                  row.state != 'review') ...[
                if (row.automatic &&
                    int.parse(row.startUnix) >
                        DateTime.now().millisecondsSinceEpoch ~/ 1000)
                  Text(
                    '开始 ${missionTime(row.startUnix)}',
                    style: theme.textTheme.bodySmall,
                  ),
                Text(
                  '截止 ${missionTime(row.expiresUnix)}',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final visible = driver.rows.where(
      (row) => row.origin == null || row.origin!.projectId == widget.projectId,
    );
    final rows = visible.where((row) => done(row) == finished).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '多 Agent 协作',
                style: Theme.of(context).textTheme.labelLarge,
              ),
            ),
            if (showing)
              IconButton(
                tooltip: '刷新协作进度',
                onPressed: loading ? null : browse,
                icon: const Icon(Icons.refresh, size: 19),
              ),
          ],
        ),
        if (!showing)
          TextButton(
            onPressed: active ? browse : null,
            child: const Text('查看协作进度'),
          )
        else if (loading)
          const LinearProgressIndicator()
        else if (issue != null)
          Text(issue!)
        else ...[
          if (finished || visible.any(done))
            Wrap(
              spacing: 5,
              children: [
                for (final mode in const [(false, '待处理'), (true, '已结束')])
                  ChoiceChip(
                    label: Text(mode.$2),
                    selected: finished == mode.$1,
                    onSelected: (_) => setState(() {
                      finished = mode.$1;
                      expanded = false;
                    }),
                  ),
              ],
            ),
          if (rows.isEmpty) Text(finished ? '暂无已结束的协作目标' : '暂无待处理的协作目标'),
          for (final row in rows.take(expanded ? rows.length : 4))
            card(context, row),
          if (rows.length > 4)
            TextButton(
              onPressed: () => setState(() => expanded = !expanded),
              child: Text(expanded ? '收起协作列表' : '查看其余 ${rows.length - 4} 项协作'),
            ),
          TextButton(
            onPressed: () => setState(reset),
            child: const Text('隐藏协作进度'),
          ),
        ],
      ],
    );
  }
}
