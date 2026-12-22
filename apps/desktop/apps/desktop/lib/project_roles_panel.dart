part of 'project_report_panel.dart';

typedef _ReviewAction = void Function(String action, {String? resolution});

class _ProjectRoles extends StatefulWidget {
  const _ProjectRoles({
    required this.goal,
    required this.hasCoder,
    required this.control,
    super.key,
  });
  final ProjectGoalView goal;
  final bool hasCoder;
  final _ReviewAction control;
  @override
  State<_ProjectRoles> createState() => _ProjectRolesState();
}

String roleTitle(String name) => switch (name) {
  'checks' => '用例检查',
  'critique' => '代码审阅',
  'handoff' => '验收准备',
  _ => '待核对',
};

class _ProjectRolesState extends State<_ProjectRoles> {
  final seen = <String>{};
  bool retry = false;
  String note = '';
  @override
  Widget build(BuildContext context) {
    final g = widget.goal;
    final a = g.assessment;
    final remaining = g.budget - g.used;
    final send = widget.control;
    final ready = widget.hasCoder && remaining >= 3;
    final theme = Theme.of(context);
    if (a == null) {
      return ExpansionTile(
        key: const ValueKey('roles-options'),
        tilePadding: EdgeInsets.zero,
        title: Text(
          g.schedule?.includeReview == true ? '计划要求 · 多角色审阅' : '可选 · 多角色审阅',
        ),
        children: [
          const Text('两个角色分别检查测试和修改片段，第三个汇总意见。使用本机 0.5B 编程模型。至少需要 3 次剩余额度。'),
          if (!widget.hasCoder)
            const Text('请使用操作 10 的 y 选项重新配对。')
          else if (!ready)
            Text('当前仅剩 $remaining 次，无法启动完整审阅。'),
          OutlinedButton(
            key: const ValueKey('roles-draft'),
            onPressed: ready ? () => send('role_draft') : null,
            child: const Text('核对已写入的修改并预览计划'),
          ),
        ],
      );
    }
    final locked = a.state == 'locked',
        conflict = a.state == 'conflict',
        draft = a.state == 'draft';
    final retryable = a.steps.any(
      (s) => s.state == 'failed' || s.state == 'uncertain',
    );
    final active = a.state == 'active';
    final enough =
        remaining >= a.steps.where((s) => s.state != 'passed').length;
    final header = switch (a.state) {
      'draft' => '等待批准计划',
      'active' => '待推进',
      'locked' => '需要重新核对修改',
      'conflict' => '依据已变化',
      'failed' => '有步骤未通过',
      'uncertain' => '上次执行未确认',
      'review' => '等待核对意见',
      'accepted' => '意见已核对',
      'expired' => '计划已过期',
      _ => '已暂停',
    };
    Widget button(String key, String label, {bool enabled = true}) =>
        OutlinedButton(
          key: ValueKey('roles-$key'),
          onPressed: enabled ? () => send('role_$key') : null,
          child: Text(label),
        );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '多角色审阅 · $header',
            key: const ValueKey('roles-state'),
            style: theme.textTheme.titleMedium,
          ),
          Text(
            '审阅已用或预留 ${a.spent} / ${a.tokenLimit} tokens · 目标剩余 $remaining 次',
          ),
          if (locked)
            const Text('先点“核对已保存的修改”。不会自动继续或重复上次调用。')
          else if (conflict || a.state == 'expired') ...[
            const Text('旧意见已隐藏。请先确认测试与远程依据仍有效。重建计划不会恢复已用额度。'),
            button('reset', '基于当前结果重新拟定计划', enabled: ready),
          ] else ...[
            if (draft)
              const Text(
                '仅本机只读分析。检查角色会看到需求、测试数量和有效步骤中的函数名，审阅角色会看到需求和按文件摘取的部分差异（最多 12 个文件、1150 字节），汇总角色会看到两份意见与复测概况。意见会保存在个人数据库中，可能包含代码。每次最多 256 tokens。计划有效期为 7 天。',
              ),
            if (a.resolution case final value?)
              SelectableText(
                '分歧处理说明 · $value',
                key: const ValueKey('roles-resolution'),
              ),
            if (a.attention)
              const Text(
                '已标记意见分歧。保存处理说明后才能确认意见。',
                key: ValueKey('roles-attention'),
              ),
            for (final role in a.steps)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '${roleTitle(role.slot)} · ${switch (role.state) {
                        'ready' => '就绪',
                        'waiting' => '等待两份意见',
                        'passed' => '已返回',
                        'uncertain' => '未确认',
                        'blocked' => '依赖未完成',
                        'repair' => '等待修订',
                        'failed' => '未满足输出要求',
                        _ => '待核对',
                      }}',
                      style: theme.textTheme.titleSmall,
                    ),
                    if (role.inputs.isNotEmpty)
                      Text('依赖 ${role.inputs.map(roleTitle).join("、")}'),
                    if (role.output case final text?)
                      SelectableText(
                        text,
                        key: ValueKey('roles-text-${role.slot}'),
                      ),
                    if (a.state == 'review')
                      CheckboxListTile(
                        key: ValueKey('roles-seen-${role.slot}'),
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: Text('已阅读${roleTitle(role.slot)}意见'),
                        value: seen.contains(role.slot),
                        onChanged: (v) => setState(() {
                          if (v == true) {
                            seen.add(role.slot);
                          } else {
                            seen.remove(role.slot);
                          }
                        }),
                      ),
                  ],
                ),
              ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('复测依据和本次确认摘要'),
              children: [SelectableText('${a.evidence}\n${a.confirmation}')],
            ),
            if (draft)
              Wrap(
                spacing: 8,
                children: [
                  button('approve', '批准只读审阅计划', enabled: widget.hasCoder),
                  button('discard', '放弃未批准的计划'),
                ],
              ),
            if (!widget.hasCoder && (active || retryable))
              const Text('当前配对未启用编程模型。请用操作 10 重新配对。'),
            if (active)
              Wrap(
                spacing: 8,
                children: [
                  button(
                    'step',
                    '运行下一角色',
                    enabled: widget.hasCoder && remaining > 0,
                  ),
                  button(
                    'run',
                    '连续运行到核对',
                    enabled: widget.hasCoder && remaining > 0 && !retryable,
                  ),
                ],
              ),
            if (retryable) ...[
              const Text('不会自动重试。已预留的额度不退回。重新执行将使用新请求和剩余额度。'),
              if (!enough)
                const Text('剩余调用额度不足以完成全部依赖，不会自动增加。')
              else if (!retry)
                TextButton(
                  key: const ValueKey('roles-retry-review'),
                  onPressed: () => setState(() => retry = true),
                  child: const Text('核对重新执行'),
                )
              else
                button(
                  'retry',
                  '确认准备新一次调用',
                  enabled: remaining > 0 && widget.hasCoder,
                ),
            ],
            if (a.state == 'review') ...[
              const Text('模型意见仅供参考。核对差异与实际测试后，再单独决定是否验收目标。'),
              if (a.attention) ...[
                TextField(
                  key: const ValueKey('roles-note'),
                  onChanged: (v) => setState(() => note = v.trim()),
                  decoration: const InputDecoration(
                    labelText: '分歧处理说明',
                    helperText: '保存到本机，不发送给模型。最多 480 个 UTF-8 字节。',
                  ),
                ),
                OutlinedButton(
                  key: const ValueKey('roles-resolve'),
                  onPressed: note.isNotEmpty && utf8.encode(note).length <= 480
                      ? () => send('role_resolve', resolution: note)
                      : null,
                  child: const Text('保存处理说明'),
                ),
              ] else if (a.resolution == null)
                button('flag', '标记意见分歧'),
              button(
                'ack',
                '已核对全部意见和分歧',
                enabled: !a.attention && seen.length == a.steps.length,
              ),
            ],
          ],
        ],
      ),
    );
  }
}
