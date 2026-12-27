import 'package:flutter/material.dart';

import 'src/rust/api/studio.dart';

StudioToolScope toolScope(StudioProject project, SessionHead? head) =>
    StudioToolScope(
      projectId: project.id,
      projectRevision: project.revision,
      sessionId: head?.id,
      sessionRevision: head?.revision,
    );

/// Read-only, foreground-only list. There is deliberately no retry affordance.
class StudioToolLog extends StatelessWidget {
  const StudioToolLog({
    super.key,
    required this.events,
    required this.inSession,
  });
  final List<StudioToolEvent> events;
  final bool inSession;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          inSession ? '本会话的工具记录' : '项目工具记录 · 不含会话',
          style: theme.textTheme.titleMedium,
        ),
        const Text('只显示最近的调用编号和状态，未确认项优先。这里不会发起调用。'),
        if (events.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Text('暂无工具记录。'),
          ),
        for (final e in events)
          ListTile(
            contentPadding: EdgeInsets.zero,
            isThreeLine: true,
            leading: Icon(switch (e.kind) {
              'sales' => Icons.table_view,
              'flow' => Icons.account_tree_outlined,
              _ => Icons.extension_outlined,
            }),
            title: Text(
              switch (e.kind) {
                'sales' => '销售报告 · Excel 和 Word',
                'flow' => '本机工作流',
                _ => 'MCP · ${e.name}',
              },
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _status(e),
                  style: TextStyle(
                    color: e.state == 'unknown'
                        ? theme.colorScheme.error
                        : null,
                  ),
                ),
                SelectableText(_identity(e), style: theme.textTheme.bodySmall),
              ],
            ),
          ),
      ],
    );
  }

  String _identity(StudioToolEvent e) {
    final time = DateTime.fromMillisecondsSinceEpoch(
      int.parse(e.issuedUnix) * 1000,
    );
    final pin = e.pin;
    return '${time.toString().split('.').first}${pin == null ? '' : ' · ${pin.substring(0, 12)}'}\n${e.id}';
  }

  String _status(StudioToolEvent e) => switch ((e.kind, e.state)) {
    ('flow', 'completed') => '工作流已完成',
    ('flow', 'ready') => '等待批准 · 在工作流中查看进度',
    ('flow', 'cancelled') => '已结束后续步骤',
    ('flow', 'tool_error') => '插件报告失败，工作流已停止',
    ('flow', _) => '工作流结果未确认，只核对原编号',
    ('sales', 'completed') => '已核对两份文件',
    ('sales', _) => '保存未确认，请到销售分析中只读核对原目录。',
    (_, 'completed') => '已收到工具结果',
    (_, 'tool_error') => '工具报告失败',
    _ => '结果未确认，请先核对原服务，避免重复调用。',
  };
}
