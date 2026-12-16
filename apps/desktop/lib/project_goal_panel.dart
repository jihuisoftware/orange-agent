part of 'project_report_panel.dart';

/// A project plan never carries a credential or a source file across sessions.
class _ProjectGoalPlan extends StatelessWidget {
  const _ProjectGoalPlan({
    required this.plan,
    required this.coder,
    required this.hasReport,
    required this.control,
    required this.step,
    required this.deleting,
    required this.toggleDelete,
  });
  final ProjectGoalView plan;
  final bool coder, hasReport, deleting;
  final ValueChanged<String> control, step;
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
            'review' => '等待逐文件批准',
            'verify' => '已写入，待独立验收',
            'verified' => '独立验收通过',
            'accepted' => '目标已验收',
            'failed' => '复测失败或用例发生变化',
            'exhausted' => '已用完模型调用额度',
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
        (g.pending == null || g.pending == 'verify') &&
        const {'verify', 'failed', 'verified'}.contains(g.stage);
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
            if (deleting) ...[
              const Text(
                '仅删除桌面目标记录。源码不会回滚，工具中的私有恢复记录仍会保留。删除后需用独立工具核对、回滚或清理该记录。',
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
                      g.stage == 'ready' &&
                      coder)
                    action('推进到待批准', 'generate', task: true),
                  if (canReview) action('核对已保存的修改', 'review', task: true),
                  if (canVerify) action('独立复测', 'verify', task: true),
                  if (!g.paused &&
                      g.pending == null &&
                      g.stage == 'verified' &&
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
