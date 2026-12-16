part of 'project_report_panel.dart';

typedef _ScheduleAction = void Function(
  String action,
  int delay,
  bool review,
  bool linux,
);

class _ScheduleCard extends StatefulWidget {
  const _ScheduleCard({
    required this.goal,
    required this.coder,
    required this.rust,
    required this.update,
  });
  final ProjectGoalView goal;
  final bool coder;
  final bool rust;
  final _ScheduleAction update;
  @override
  State<_ScheduleCard> createState() => _ScheduleCardState();
}

class _ScheduleCardState extends State<_ScheduleCard> {
  int delay = 0;
  bool review = false;
  bool linux = false;
  String localTime(String seconds) {
    final stamp = DateTime.fromMillisecondsSinceEpoch(
      int.parse(seconds) * 1000,
    );
    return stamp.toString().split('.').first;
  }

  @override
  Widget build(BuildContext context) {
    final g = widget.goal;
    final s = g.schedule;
    final slots = g.budget - g.used;
    final theme = Theme.of(context);
    if (s == null) {
      return ExpansionTile(
        tilePadding: EdgeInsets.zero,
        key: const ValueKey('schedule-options'),
        title: const Text('安排自动执行'),
        children: [
          const Text('仅在当前配对页面前台运行。自动生成并复测候选，等待你逐文件批准。写入后自动独立复测。'),
          const SizedBox(height: 10),
          DropdownButtonFormField<int>(
            key: const ValueKey('schedule-delay'),
            initialValue: delay,
            decoration: const InputDecoration(labelText: '最早启动时间'),
            items: const [
              DropdownMenuItem(value: 0, child: Text('确认后立即')),
              DropdownMenuItem(value: 60, child: Text('1 分钟后')),
              DropdownMenuItem(value: 300, child: Text('5 分钟后')),
              DropdownMenuItem(value: 3600, child: Text('1 小时后')),
              DropdownMenuItem(value: 86400, child: Text('24 小时后')),
            ],
            onChanged: (v) => setState(() => delay = v ?? 0),
          ),
          if (widget.rust)
            CheckboxListTile(
              key: const ValueKey('schedule-linux'),
              contentPadding: EdgeInsets.zero,
              value: linux || g.linuxRequired,
              title: const Text('验收前必须通过 Linux 复测'),
              subtitle: const Text('本机通过后再选设备，分别批准上传和执行。启用后取消调度仍保留此验收条件。'),
              onChanged: g.linuxRequired
                  ? null
                  : (value) => setState(() => linux = value ?? false),
            ),
          CheckboxListTile(
            key: const ValueKey('schedule-review'),
            contentPadding: EdgeInsets.zero,
            value: review,
            title: const Text('复测通过后准备多角色审阅'),
            subtitle: Text(
              slots < 4 ? '至少剩余 4 次调用才能启用。' : '预留 3 次调用。审核计划后另行批准模型调用。',
            ),
            onChanged: slots < 4
                ? null
                : (v) => setState(() => review = v ?? false),
          ),
          OutlinedButton(
            key: const ValueKey('schedule-draft'),
            onPressed: slots > (review ? 3 : 0)
                ? () => widget.update(
                    'draft',
                    delay,
                    review,
                    linux || g.linuxRequired,
                  )
                : null,
            child: const Text('预览调度计划'),
          ),
        ],
      );
    }

    final status = switch (s.state) {
      'draft' => '等待确认',
      'detached' => '重新配对后需再次确认',
      'paused' => '已暂停，恢复后需再次确认',
      'waiting' => '等待启动时间',
      'due' => switch (s.next) {
        'generate' => '准备生成候选',
        'verify' => '准备独立复测',
        'review' => '准备审阅计划',
        _ => '待核对',
      },
      'approval' => '等待逐文件批准',
      'select_device' => '等待选择 Linux 设备',
      'remote_approval' => '等待核对上传或单独批准执行',
      'syncing' => '正在核对原 Linux 任务',
      'remote_blocked' => '远端未通过或执行未确认，请核对原任务',
      'remote_invalid' => '原设备或结果已失效',
      'roles' => '请核对审阅计划或意见',
      'acceptance' => '等待人工验收',
      'pending' => '结果未确认，不会重放',
      'expired' => '已过期，未启动的步骤已停止',
      'finished' => '已结束',
      _ => '已停止，请核对结果',
    };
    final enable = s.state == 'draft' || s.state == 'detached';
    return Card.outlined(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '前台调度 · $status',
              key: const ValueKey('schedule-state'),
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 6),
            Text('最早 ${localTime(s.dueUnix)}\n截止 ${localTime(s.expiresUnix)}'),
            Text(
              '编程上限 ${s.codingLimit} 次${s.includeReview ? ' · 为审阅预留 3 次' : ''} · 共用 ${g.budget} 次总额度',
            ),
            Text(
              [
                '生成候选',
                '人工批准写入',
                '独立复测',
                if (s.requireLinux) 'Linux 复测',
                if (s.includeReview) ...['准备审阅计划', '单独批准审阅'],
                '人工验收',
              ].join(' → '),
            ),
            if (s.requireLinux)
              const Text(
                '前台仅自动查询已批准的原任务。查询失败最多连续尝试 3 次，执行不会重发。取消调度仍需通过 Linux 复测。',
              ),
            if (enable || s.state == 'waiting')
              const Text(
                '只在当前配对的前台页面推进。工具空闲约 10 分钟会断开。离开、暂停或断开后需重新确认。不会自动上传、写入或重跑任务。',
              ),
            if (enable && g.stage == 'ready' && !widget.coder)
              const Text('请先用编程模式重新配对。'),
            if (s.state == 'blocked') const Text('如需手动处理，可取消调度。原目标及已使用的额度会保留。'),
            Wrap(
              spacing: 10,
              children: [
                if (enable)
                  FilledButton(
                    key: const ValueKey('schedule-enable'),
                    onPressed: g.stage == 'ready' && !widget.coder
                        ? null
                        : () => widget.update(
                            'enable',
                            0,
                            s.includeReview,
                            s.requireLinux,
                          ),
                    child: const Text('确认并启用前台调度'),
                  ),
                if (s.state != 'finished')
                  TextButton(
                    key: const ValueKey('schedule-cancel'),
                    onPressed: () => widget.update(
                      'cancel',
                      0,
                      s.includeReview,
                      s.requireLinux,
                    ),
                    child: const Text('取消调度，保留目标'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
