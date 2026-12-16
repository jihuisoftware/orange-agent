part of 'project_report_panel.dart';

/// A project plan never carries a credential or a source file across sessions.
class _ProjectGoalPlan extends StatelessWidget {
  const _ProjectGoalPlan({
    required this.plan,
    required this.onRemote,
    required this.coder,
    required this.hasReport,
    required this.control,
    required this.schedule,
    required this.step,
    required this.deleting,
    required this.toggleDelete,
  });
  final ProjectGoalView plan;
  final VoidCallback? onRemote;
  final bool coder, hasReport, deleting;
  final _ReviewAction control;
  final _ScheduleAction schedule;
  final ValueChanged<String> step;
  final VoidCallback toggleDelete;

  @override
  Widget build(BuildContext context) {
    final g = plan;
    final status = g.paused
        ? '已暂停'
        : g.pending != null
        ? '结果未确认'
        : switch (g.stage) {
            'ready' => '等待生成候选',
            'model_failed' => '模型执行未完成',
            'review' => '等待逐文件批准',
            'verify' => '已写入，待独立验收',
            'verified' => '独立验收通过',
            'accepted' => '目标已验收',
            'failed' => '复测失败或用例发生变化',
            'exhausted' => '已用完可分配的编程额度',
            'unresolved' => '尚未得到通过的候选',
            'reverted' => '已恢复原始文件',
            _ => '等待核对',
          };
    final canReview =
        !g.paused &&
        g.stage != 'reverted' &&
        (g.pending != null ||
            const {
              'review',
              'verify',
              'verified',
              'accepted',
              'failed',
            }.contains(g.stage));
    final canVerify =
        !g.paused &&
        g.schedule == null &&
        (g.pending == null || g.pending == 'verify') &&
        const {'verify', 'failed', 'verified'}.contains(g.stage);
    final remote = g.remote;
    final remotePassed = remote == null
        ? !g.linuxRequired
        : remote.verdict == 'matched' && remote.state == 'completed';
    final bound =
        remote != null &&
        !const {'unavailable', 'expired', 'deleted'}.contains(remote.state);
    final remoteStatus = switch (remote?.state) {
      'ready' => '上传完成，仍需批准执行',
      'uploading' => '等待核对上传进度',
      'unconfirmed' => '执行未确认，只查询原任务',
      'queued' => '已排队',
      'running' => '执行中',
      'failed' => '运行失败',
      'unknown' => '执行结果未知，不会自动重试',
      'deleting' => '删除未确认',
      'deleted' => '副本已删除',
      'expired' => '结果已过期',
      'unavailable' => '原设备已不可用',
      'completed' => switch (remote?.verdict) {
        'matched' => '通过，测试名称和数量均一致',
        'mismatch' => '测试清单与本机不一致，无法验收',
        _ => '未通过，无法验收',
      },
      _ => '未选择',
    };
    final theme = Theme.of(context);
    Widget action(String text, String op, {bool task = false}) =>
        OutlinedButton(
          key: ValueKey('plan-$op'),
          onPressed: () => task ? step(op) : control(op),
          child: Text(text),
        );
    return Card.filled(
      margin: const EdgeInsets.symmetric(vertical: 14),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '项目目标 · $status',
              key: const ValueKey('plan-status'),
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            SelectableText(g.objective),
            if (g.declarations.isNotEmpty) SelectableText(g.declarations),
            const SizedBox(height: 10),
            Text(
              g.originalPassed + g.originalFailed == 0
                  ? '起点为编译失败，未运行测试。'
                  : '原始通过 ${g.originalPassed} 项，失败 ${g.originalFailed} 项。',
            ),
            Text(
              '模型调用 ${g.used} / ${g.budget} · 每次最多输出 384 tokens',
              key: const ValueKey('plan-budget'),
            ),
            if (g.verifiedPassed > 0 && g.stage != 'reverted')
              Text('独立复测通过 ${g.verifiedPassed} 项，测试清单一致。'),
            if (!deleting &&
                (g.schedule != null ||
                    (g.stage == 'ready' && !g.paused && g.pending == null)))
              _ScheduleCard(
                goal: g,
                coder: coder,
                rust: onRemote != null,
                update: schedule,
              ),
            if (g.linuxRequired && g.schedule == null && !remotePassed)
              const Text('此目标要求 Linux 复测通过才能审阅和验收。'),
            if (remote != null && g.stage != 'reverted') ...[
              Text(
                'Linux 复测 · $remoteStatus',
                key: const ValueKey('plan-remote-status'),
              ),
              if (remote.id.isNotEmpty) SelectableText('任务 ${remote.id}'),
              if (remote.verdict == 'matched' &&
                  !hasReport &&
                  g.stage == 'verified')
                const Text('请先核对已保存的修改，再确认验收。'),
              if (remote.state == 'deleted' ||
                  remote.state == 'expired' ||
                  remote.state == 'unavailable')
                if (g.stage == 'verified')
                  const Text('远程依据已失效，须重新选择设备并复测后才能验收。'),
              if (remote.resultSha256 != null)
                SelectableText('报告摘要 ${remote.resultSha256}'),
            ],
            if (g.pending != null)
              const Text('已停止自动推进。先核对上次操作，写入中断请用工具操作 3 检查。不会自动重试。'),
            if (!coder && g.stage == 'ready')
              const Text('需要编程模型。请使用操作 10 的 y 选项重新配对。'),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('计划与校验依据'),
              children: [
                const Text('验证起点 → 生成并复测候选 → 单独批准写入 → 独立复测 → 人工验收'),
                SelectableText(
                  '起点摘要\n${g.snapshot}\n测试清单\n${g.suite ?? "恢复编译后确定"}',
                ),
              ],
            ),
            if (g.modelIssue case final issue?)
              Card.outlined(
                key: const ValueKey('goal-model-issue'),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        issue.role ? '审阅模型中断' : '编程模型中断',
                        style: theme.textTheme.titleMedium,
                      ),
                      Text(_modelMessage(issue.code)),
                      Text(
                        '输入检查 ${issue.checks} 次 · 本次已用或保留 ${issue.calls} 次额度${issue.status == null ? "" : " · HTTP ${issue.status}"}',
                      ),
                      SelectableText(
                        '${issue.code} · ${issue.cause} · ${issue.id}',
                      ),
                      const Text('确认只收起提示，不会增加额度、再次调用或写入源码。'),
                      action('已核对，收起提示', 'issue_ack'),
                    ],
                  ),
                ),
              ),
            if (!deleting &&
                g.modelIssue == null &&
                remotePassed &&
                !g.paused &&
                g.pending == null &&
                (g.stage == 'verified' ||
                    (g.stage == 'accepted' && g.assessment != null)))
              _ProjectRoles(
                key: ValueKey(g.revision),
                goal: g,
                hasCoder: coder,
                control: control,
              ),
            if (deleting) ...[
              const Text(
                '仅删除桌面目标记录。已上传的副本需在设备中另行删除。源码不会回滚，工具中的私有恢复记录仍会保留。删除后需用独立工具核对、回滚或清理该记录。',
              ),
              Wrap(
                spacing: 8,
                children: [
                  TextButton(
                    onPressed: toggleDelete,
                    child: const Text('保留目标'),
                  ),
                  action('确认删除目标', 'delete'),
                ],
              ),
            ] else
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  if (!g.paused &&
                      g.pending == null &&
                      onRemote != null &&
                      (g.stage == 'verified' ||
                          (g.stage == 'accepted' && bound)))
                    OutlinedButton.icon(
                      key: const ValueKey('plan-remote'),
                      onPressed: onRemote,
                      icon: const Icon(Icons.dns_outlined),
                      label: Text(bound ? '核对 Linux 复测' : '选择 Linux 复测'),
                    ),
                  if (!g.paused &&
                      g.pending == null &&
                      g.stage == 'ready' &&
                      g.schedule == null &&
                      coder)
                    action('推进到待批准', 'generate', task: true),
                  if (canReview) action('核对已保存的修改', 'review', task: true),
                  if (canVerify) action('独立复测', 'verify', task: true),
                  if (!g.paused &&
                      g.pending == null &&
                      g.stage == 'verified' &&
                      remotePassed &&
                      (g.schedule?.includeReview != true ||
                          g.assessment != null) &&
                      (g.assessment == null ||
                          g.assessment?.state == "accepted") &&
                      hasReport)
                    action('确认验收目标', 'accept'),
                  if (g.paused)
                    action('恢复目标', 'resume')
                  else if (g.pending == null &&
                      const {
                        'ready',
                        'review',
                        'verify',
                        'verified',
                        'failed',
                      }.contains(g.stage))
                    action('暂停目标', 'pause'),
                  TextButton(
                    key: const ValueKey('plan-remove'),
                    onPressed: toggleDelete,
                    child: const Text('删除目标'),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

String _modelMessage(String code) => switch (code) {
  'DESK_MODEL_ARTIFACT' => '模型或运行程序未通过校验，请核对文件和版本后重新配对。',
  'DESK_MODEL_START' => '本机模型未能启动，请检查可用内存、磁盘和其他正在运行的模型。',
  'DESK_MODEL_CONTEXT' => '输入超过上下文容量，已在生成前停止。请缩小任务范围。',
  'DESK_MODEL_INPUT' => '输入检查未通过，本次请求未进入生成。请核对模型服务和输入。',
  'DESK_MODEL_SUBMISSION' => '未确认模型是否已接收请求，未自动重发。',
  'DESK_MODEL_STREAM' => '回复中断，已丢弃不完整内容，未自动重发。',
  'DESK_MODEL_COMPLETION' => '模型没有给出可验证的完整回复，未生成可批准的结果。',
  'DESK_MODEL_CLEANUP' => '进程回收未确认，请检查工具状态后再继续。',
  _ => '模型操作未完成，请检查本机工具。',
};
