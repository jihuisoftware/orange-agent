import 'dart:async';

import 'package:flutter/material.dart';

import 'memory_fact.dart';
import 'memory_purpose.dart';
import 'src/rust/api/goals.dart' show listStudioTextGoals;
import 'src/rust/api/memory.dart';
import 'src/rust/api/studio.dart';

class MemoryFactDialog extends StatefulWidget {
  const MemoryFactDialog({
    super.key,
    required this.facts,
    required this.handle,
    required this.scope,
    required this.selection,
    required this.access,
    required this.current,
  });
  final String handle;
  final StudioToolScope scope;
  final MemorySelection selection;
  final List<MemoryFact> facts;
  final bool Function() current;
  final MemorySelection? Function() access;

  @override
  State<MemoryFactDialog> createState() => _FactDialog();
}

class _FactDialog extends State<MemoryFactDialog> with WidgetsBindingObserver {
  late FactJournal journal;
  MemoryReview? review;
  MemoryExcerpt? saved;
  List<GoalMemoryCard> targets = const [];
  GoalMemoryCard? target;
  bool closed = false,
      busy = false,
      uncertain = false,
      bound = false,
      changed = false,
      conflict = false;
  int version = 0;
  int retentionDays = 30;
  Timer? guard;
  String? message;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    select(widget.facts.first);
    guard = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!journal.live) invalidate();
    });
  }

  void invalidate() {
    if (!mounted || closed) return;
    guard?.cancel();
    setState(() {
      version++;
      closed = true;
      review = null;
      saved = null;
      targets = const [];
      target = null;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) invalidate();
  }

  @override
  void dispose() {
    guard?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void select(MemoryFact fact) {
    journal = FactJournal(
      handle: widget.handle,
      selection: widget.selection,
      scope: widget.scope,
      current: widget.current,
      access: widget.access,
      fact: fact,
    );
    review = null;
    saved = null;
    targets = const [];
    retentionDays = 30;
    target = null;
    message = null;
    bound = uncertain = conflict = false;
    unawaited(check());
  }

  // Controller operations always refer to one immutable declaration. No
  // write or binding is attempted by opening this window or changing rows.
  Future<void> check({
    bool prepare = false,
    bool approve = false,
    bool bind = false,
  }) async {
    if (busy || closed || !mounted) return;
    final n = ++version;
    final j = journal;
    bool live() => mounted && !closed && n == version && j.live;
    busy = true;
    message = null;
    if (prepare || approve || bind) setState(() {});
    try {
      await j.check();
      if (!live()) return;
      if (bind) {
        await j.bind(saved!, target!.target, days: retentionDays);
        if (live()) {
          bound = true;
          message = '已关联任务，项目引用 $retentionDays 天后到期。';
        }
        return;
      }
      if (approve) {
        final shown = review!;
        review = null;
        uncertain = true;
        saved = await j.approve(shown);
        changed = true;
      } else if (prepare) {
        uncertain = true;
        review = await j.prepare();
        changed = true;
      } else {
        final previous = await j.lookup();
        if (!live()) return;
        if (previous != null) {
          if (previous.state == 'pending') {
            review = await j.prepare();
          } else {
            saved = await j.resolve(previous);
            message = '已有相同的个人记忆，未重复写入。';
          }
        } else if (uncertain) {
          message = '尚未确认写入结果。请在个人记忆中核对草稿。';
          return;
        }
      }
      if (!live()) return;
      uncertain = false;
      final scope = widget.scope;
      final query = ProjectRecallQuery(
        projectId: scope.projectId,
        projectRevision: scope.projectRevision,
        selection: widget.selection,
        question: j.fact.body,
      );
      final hits = await recallProjectMemoriesV2(
        handle: j.handle,
        query: query,
      );
      if (!live()) return;
      conflict = hits.any(
        (r) =>
            memoryBucket(r.purpose, r.excerpt.text) == j.fact.bucket &&
            r.excerpt.text != j.fact.body,
      );
      if (saved != null) {
        final goals = await listStudioTextGoals(
          handle: j.handle,
          projectId: scope.projectId,
          projectRevision: scope.projectRevision,
        );
        if (!live()) return;
        final cards = await listGoalMemoryCardsV3(
          handle: j.handle,
          projectId: scope.projectId,
          projectRevision: scope.projectRevision,
          includeUnbound: true,
        );
        if (!live()) return;
        final owned = {
          for (final g in goals)
            if (!g.uncertain && g.origin?.projectId == scope.projectId) g.id: g,
        };
        targets = cards
            .where(
              (v) =>
                  v.target.binding == null &&
                  !v.uncertain &&
                  owned[v.target.goalId]?.revision == v.target.goalRevision,
            )
            .toList();
        targets.sort((a, b) {
          int order(GoalMemoryCard row) =>
              owned[row.target.goalId]?.origin?.sessionId == scope.sessionId
              ? 0
              : 1;
          return order(a).compareTo(order(b));
        });
      }
    } catch (_) {
      if (!live()) return;
      if (bind) {
        target = null;
        targets = const [];
        message = '关联结果未确认，请到项目摘要核对原任务。未替换已有记忆。';
      } else {
        message = uncertain
            ? '保存状态待核对，请查看原记录，不会自动重试。'
            : '记忆、项目版本或授权已变化，请返回个人记忆核对。';
        if (!uncertain) {
          invalidate();
        }
      }
    } finally {
      if (mounted && n == version) {
        if (!j.live) {
          invalidate();
        } else {
          setState(() => busy = false);
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('记忆建议'),
    scrollable: true,
    content: SizedBox(
      width: 500,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (closed)
            const Text('原会话、授权或可见状态变化，请重新打开并核对。')
          else ...[
            if (busy) const LinearProgressIndicator(),
            if (widget.facts.length > 1 && review == null && !uncertain)
              Wrap(
                spacing: 6,
                children: [
                  for (final (index, fact) in widget.facts.indexed)
                    ChoiceChip(
                      label: Text('${index + 1} · ${fact.label}'),
                      selected: journal.fact == fact,
                      onSelected: busy
                          ? null
                          : (_) => setState(() => select(fact)),
                    ),
                ],
              ),
            const Text('来自当前输入'),
            SelectableText(journal.fact.original),
            const Divider(),
            Text(
              journal.fact.title,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            SelectableText(journal.fact.body),
            if (conflict) const Text('已授权的同主题记忆有不同内容。保存会新增一条，引用时需手动选择。'),
            if (message != null) Text(message!),
            if (saved == null) ...[
              Text('个人空间 · ${widget.selection.scopeId}'),
              const Text('生成草稿后还需确认保存。确认后启用独立的个人记忆，删除原会话不会删除该副本。不会发送给设备。'),
            ] else ...[
              Text(
                '已核对个人记忆 v${saved!.version}',
                key: const ValueKey('fact-saved'),
              ),
              if (!bound && targets.isNotEmpty) ...[
                const Text('可选 · 只列出本项目中未绑定记忆的目标。归档或删除来源目标的会话后不能再从该目标引用。'),
                DropdownButton<GoalMemoryCard>(
                  key: const ValueKey('fact-goal'),
                  value: target,
                  isExpanded: true,
                  hint: const Text('选择要关联的目标'),
                  items: [
                    for (final row in targets)
                      DropdownMenuItem(
                        value: row,
                        child: Text(row.title, overflow: TextOverflow.ellipsis),
                      ),
                  ],
                  onChanged: busy
                      ? null
                      : (row) => setState(() => target = row),
                ),
                if (target != null)
                  DropdownButton<int>(
                    key: const ValueKey('fact-retention'),
                    value: retentionDays,
                    isExpanded: true,
                    items: [
                      for (final days in const [7, 30, 90, 365])
                        DropdownMenuItem(
                          value: days,
                          child: Text('项目引用有效期 · $days 天'),
                        ),
                    ],
                    onChanged: busy
                        ? null
                        : (value) => setState(() => retentionDays = value!),
                  ),
                if (target != null) const Text('到期后停止项目引用，原记忆仍可在个人空间管理。'),
              ] else if (!bound && message == null)
                const Text('没有可关联的空闲目标。稍后可在项目摘要中绑定。'),
            ],
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, changed),
        child: const Text('关闭'),
      ),
      if (!closed && !busy)
        if (uncertain)
          FilledButton(
            onPressed: () {
              setState(() {});
              unawaited(check());
            },
            child: const Text('核对原记录'),
          )
        else if (review != null)
          FilledButton(
            key: const ValueKey('fact-approve'),
            onPressed: () => check(approve: true),
            child: const Text('确认保存并启用'),
          )
        else if (saved == null)
          FilledButton(
            key: const ValueKey('fact-prepare'),
            onPressed: () => check(prepare: true),
            child: const Text('生成个人草稿'),
          )
        else if (target != null && !bound)
          FilledButton(
            key: const ValueKey('fact-bind'),
            onPressed: () => check(bind: true),
            child: const Text('确认关联目标'),
          ),
    ],
  );
}
