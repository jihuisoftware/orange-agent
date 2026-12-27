part of 'digest_panel.dart';

String _phase(String value) => switch (value) {
  'active' => '已启用',
  'paused' => '已暂停',
  'review' => '需重新核对',
  'revoked' => '已撤销',
  'completed' => '已结束',
  'queued' => '已排队',
  'running' => '执行中',
  'stopping' => '正在停止',
  'cancelled' => '已取消',
  'missed' => '已错过',
  'unchanged' => '资料未变，已跳过',
  'unknown' => '结果待核对',
  'failed' => '执行失败',
  'removed' => '任务已移除',
  'done' => '已完成',
  _ => '状态待核对',
};

extension _History on _Panel {
  Iterable<Widget> reviewWidgets(Map row) sync* {
    if (row['job'] case final String job) {
      yield Text('核对尚未发出的原任务', style: Theme.of(context).textTheme.titleLarge);
      yield SelectableText('$job\n${row["name"]} · 上限 ${row["limit"]} tokens');
      yield SelectableText(row['text'] as String);
      yield Wrap(
        spacing: 10,
        children: [
          TextButton(onPressed: busy ? null : back, child: const Text('放弃')),
          FilledButton(
            onPressed: busy ? null : () => confirmRenewal(row),
            child: const Text('批准原任务重新排队'),
          ),
        ],
      );
      return;
    }
    final spec = row['schedule'] as Map;
    final times = (spec['times'] as List).cast<int>();
    final files = (spec['files'] as List).cast<String>();
    final prompts = (row['prompts'] as List).cast<String>();
    final follows = spec['mode'] == 'changes';
    final series = spec['mode'] == 'series';
    final sending = (spec['target'] as String).startsWith('peer-');
    yield Text('核对执行范围', style: Theme.of(context).textTheme.titleLarge);
    yield const SizedBox(height: 12);
    yield SelectableText(
      'Orange · ${row["name"]}\n${times.length} 个时段 · 每次最多 ${spec["limit"]} tokens · 总计不超过 ${row["budget"]} tokens · 平台费用 0 美元',
    );
    yield const SizedBox(height: 10);
    yield Text(
      follows
          ? '批准后，本机可在所列时间读取选定文件的后续版本。没有变化就跳过。以下是当前内容示例。'
          : sending
          ? '批准后，后台会按以下时刻自动把预览内容发送到所选自有设备。未核对的新内容不会外发。'
          : '每次只读取已核对的版本，内容有变化时停止。',
    );
    yield const Text('每期最多延后 15 分钟，且不晚于下期。错过不补发。批准后计划独立保存，删除聊天不会撤销它。');
    if (!series) yield Text('文件 · ${files.join("、")}');
    for (final (index, at) in times.indexed) {
      yield Padding(
        padding: const EdgeInsets.only(top: 12, bottom: 6),
        child: Text(
          '${index + 1}  ·  ${DigestCalendar.stamp(at)}${series ? "  ·  ${files[index]}" : ""}',
          style: Theme.of(context).textTheme.titleSmall,
        ),
      );
      if (series || index == 0) {
        yield Container(
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(10),
          ),
          padding: const EdgeInsets.all(14),
          child: SelectableText(
            prompts[series ? index : 0],
            key: ValueKey('digest-body-$index'),
          ),
        );
      }
    }
    yield const SizedBox(height: 14);
    yield Wrap(
      spacing: 10,
      children: [
        TextButton(onPressed: busy ? null : back, child: const Text('返回编辑')),
        FilledButton(
          key: const ValueKey('digest-approve'),
          onPressed: busy ? null : () => act(approve),
          child: Text(
            sending
                ? '批准按计划发送并摘要'
                : follows
                ? '批准本机跟踪并摘要'
                : '批准本机摘要',
          ),
        ),
      ],
    );
  }

  Iterable<Widget> historyWidgets() sync* {
    yield Row(
      children: [
        Expanded(
          child: Text(
            '后台计划 · ${plans.length}',
            style: Theme.of(context).textTheme.titleMedium,
          ),
        ),
        TextButton.icon(
          key: const ValueKey('digest-refresh'),
          onPressed: busy || instance == null ? null : () => act(refresh),
          icon: const Icon(Icons.sync),
          label: const Text('刷新记录'),
        ),
      ],
    );
    for (final record in plans) {
      final spec = record['schedule'] as Map;
      final done =
          record['phase'] == 'completed' || record['phase'] == 'revoked';
      final runs = (record['occurrences'] as List).cast<Map>();
      final id = record['id'] as String;
      final next = record['next'] as int?;
      yield Card(
        key: ValueKey('digest-card-$id'),
        child: ExpansionTile(
          key: ValueKey('digest-plan-$id'),
          initiallyExpanded: expanded.contains(id),
          onExpansionChanged: (open) {
            if (open) {
              expanded.add(id);
            } else {
              expanded.remove(id);
              if (runs.any((r) => r['job'] == answerJob)) {
                answerJob = answer = null;
              }
            }
          },
          leading: Icon(done ? Icons.history : Icons.event_repeat),
          title: Text(
            spec['instruction'] as String,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '${_phase(record["phase"])} · ${runs.length}/${(spec["times"] as List).length} 期 · 已预留 ${record["reserved"]}/${record["budget"]} tokens${!done && next != null ? "\n下一时刻 · ${DigestCalendar.stamp(next)}" : ""}',
          ),
          expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
          childrenPadding: const EdgeInsets.all(16),
          children: [
            SelectableText(
              '$id\n${record["name"]}\n${(spec["files"] as List).join("、")}',
            ),
            if (record['issue'] case final String issue) Text(_message(issue)),
            if (!done)
              Text(
                '${spec["mode"] == "changes"
                    ? "本机跟踪更新"
                    : spec["mode"] == "series"
                    ? "每次一份"
                    : "合并摘要"} · ${(spec["times"] as List).cast<int>().map(DigestCalendar.stamp).join("、")}',
              ),
            Wrap(
              spacing: 8,
              children: [
                if (!done && record['phase'] != 'review')
                  TextButton(
                    onPressed: busy
                        ? null
                        : () => control(
                            record,
                            record['phase'] == 'active' ? 'pause' : 'resume',
                          ),
                    child: Text(
                      record['phase'] == 'active' ? '暂停后续时段' : '恢复后续时段',
                    ),
                  ),
                TextButton(
                  onPressed: busy
                      ? null
                      : () => control(record, done ? 'delete' : 'revoke'),
                  child: Text(done ? '删除计划和本机结果' : '撤销计划'),
                ),
              ],
            ),
            for (final run in runs) ...occurrence(spec, run),
          ],
        ),
      );
    }
    yield const Divider(height: 30);
  }

  Iterable<Widget> occurrence(Map spec, Map run) sync* {
    final job = run['job'] as String?;
    final index = run['slot'] as int;
    yield const Divider();
    yield Text(
      '${index + 1} · ${DigestCalendar.stamp(run["due"])} · ${_phase(run["phase"])}',
    );
    if (spec['mode'] == 'series') yield Text(spec['files'][index] as String);
    if (run['issue'] case final String issue) yield Text(_message(issue));
    if (job == null) return;
    yield SelectableText(
      '任务 $job',
      style: Theme.of(context).textTheme.bodySmall,
    );
    if (run['phase'] == 'done') {
      yield TextButton(
        key: ValueKey('digest-answer-$job'),
        onPressed: busy ? null : () => actOrHide(job),
        child: Text(answerJob == job ? '收起结果' : '查看摘要'),
      );
      if (answerJob == job && answer != null) {
        yield SelectableText(answer!, key: ValueKey('digest-result-$job'));
      }
    } else if (run['phase'] == 'unknown') {
      yield TextButton(
        onPressed: busy
            ? null
            : () => act((n) async {
                await call(n, 'check_device', {'job': job});
                await refresh(n);
              }),
        child: const Text('只查询原设备回执'),
      );
    } else if (run['phase'] == 'paused' && run['issue'] == 'APPROVAL_EXPIRED') {
      yield TextButton(
        onPressed: busy ? null : () => renew(spec, job),
        child: const Text('核对原任务'),
      );
    }
    if (const {'queued', 'running', 'paused'}.contains(run['phase'])) {
      yield TextButton(
        onPressed: busy
            ? null
            : () => act((n) async {
                await call(n, 'control', {'job': job, 'action': 'cancel'});
                await refresh(n);
              }),
        child: const Text('取消该期任务'),
      );
    }
  }
}
