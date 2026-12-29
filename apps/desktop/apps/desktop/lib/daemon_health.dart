import 'package:flutter/material.dart';

/// Display only aggregate signals from the selected private daemon. A device
/// flag means that the service can use pairing, not that a GPU is reachable.
class DaemonHealth {
  const DaemonHealth._(
    this.schedulerIssue,
    this.missionRunning,
    this.blocked,
    this.local,
  );
  final bool schedulerIssue, missionRunning;
  final int blocked;
  final String local;

  factory DaemonHealth.fromStatus(Map status) {
    final local = status['local'];
    final blocked = status['blocked'];
    return DaemonHealth._(
      status['scheduler_issue'] == true,
      status['mission_running'] == true,
      blocked is int && blocked >= 0 ? blocked : 0,
      local is Map ? local['state'] as String? ?? 'absent' : 'absent',
    );
  }

  DaemonHealth withModel(String state) =>
      DaemonHealth._(schedulerIssue, missionRunning, blocked, state);
  String get modelLabel => switch (local) {
    'attached' => '已连接外部本机模型',
    'ready' => '受管模型已启动',
    'idle' => '受管模型待启动',
    'changing' => '模型正在切换',
    'absent' => '未配置本机模型',
    _ => '模型状态待核对',
  };

  Widget summary({
    required bool paused,
    required bool owned,
    required bool missions,
    required List<Map> jobs,
  }) {
    final unknown = jobs.where((j) => j['phase'] == 'unknown').length;
    final problem =
        schedulerIssue || blocked > 0 || unknown > 0 || local == 'unconfirmed';
    return ExpansionTile(
      key: const ValueKey('daemon-health'),
      tilePadding: EdgeInsets.zero,
      dense: true,
      leading: Icon(
        problem
            ? Icons.warning_amber_rounded
            : paused
            ? Icons.pause_circle_outline
            : Icons.monitor_heart_outlined,
      ),
      title: Text(
        '${paused ? "调度已暂停" : "调度已启用"} · ${problem ? "需核对" : modelLabel}',
      ),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (schedulerIssue) const Text('调度器报告异常，请核对服务后刷新。不会自动重发任务。'),
        if (blocked > 0) Text('有 $blocked 项协作受阻，请在原任务中核对执行条件。'),
        if (unknown > 0) Text('有 $unknown 个单轮请求结果未知，只能按原编号核对。'),
        if (problem) Text(modelLabel),
        Text(owned ? '已启用自有设备。请在模型列表核对当前可用性。' : '仅本机执行，未开启自有设备。'),
        Text(
          missions
              ? (missionRunning ? '正在执行后台协作步骤' : '后台协作已开启')
              : '后台协作未开启，启动本机服务时可加 --missions。',
        ),
        const Text('退出窗口只断开连接。停止服务前，请先暂停领取并核对运行中的工作。'),
      ],
    );
  }
}
