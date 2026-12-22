import 'package:flutter/material.dart';

import 'src/rust/api/owned_node.dart';

String availabilityText(PoolObservation reading) => switch (reading.state) {
  'idle' => '当前可用',
  'busy' => '正在推理',
  'owner_wait' => '显卡使用中，可等待',
  'gpu_busy' => '显卡被占用',
  'memory_low' => '可用显存不足',
  'probe_unavailable' => '未能读取显卡状态',
  'scheduled' => '已批准的计划任务优先',
  'paused' => '节点已暂停',
  'closing' => '节点正在关闭',
  'quarantined' => '正在等待资源回收确认',
  'unsupported' => '节点不支持此检查',
  'unreachable' => '无法连接设备',
  _ => '设备信息异常',
};

String? availabilityHelp(String state) => switch (state) {
  'owner_wait' => '手动选择此设备后可等待最多 30 秒，不会中断正在执行的任务。',
  'gpu_busy' => '其他进程正在使用显卡。请等它结束后重新检查。',
  'memory_low' => '请释放显存，或手动选择已配对的较小模型。',
  'probe_unavailable' => '请在节点上检查 NVIDIA 驱动和显卡访问权限。',
  'unreachable' => '检查节点是否唤醒，核对本机网络和地址。不会自动改投其他设备。',
  'invalid' => '请先核对设备身份、模型配置和节点版本。',
  'quarantined' => '节点尚未确认资源已释放。请等待回收完成再检查。',
  'closing' => '节点正在关闭，恢复运行后再检查。',
  'paused' => '需要在原设备上恢复接单，再重新检查。',
  'scheduled' => '请等待已批准的计划任务结束，再检查空闲情况。',
  _ => null,
};

class NodeMemory extends StatelessWidget {
  const NodeMemory({super.key, required this.reading});
  final PoolObservation reading;

  @override
  Widget build(BuildContext context) {
    final free = reading.freeMib,
        total = reading.totalMib,
        minimum = reading.minimumMib;
    if (free == null ||
        total == null ||
        minimum == null ||
        total <= 0 ||
        free < 0 ||
        free > total ||
        minimum <= 0) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final low = free < minimum;
    final color = low ? theme.colorScheme.error : theme.colorScheme.primary;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('可用显存 $free / $total MiB', style: theme.textTheme.labelLarge),
          const SizedBox(height: 5),
          LinearProgressIndicator(
            value: free / total,
            color: color,
            borderRadius: BorderRadius.circular(4),
            semanticsLabel: '可用显存',
            // Flutter exposes the ratio as a numeric 0–100 progress value.
            // The adjacent text carries the full MiB reading.
          ),
          const SizedBox(height: 5),
          Text(
            '启动要求 $minimum MiB${low ? " · 还差 ${minimum - free} MiB" : ""}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: low ? color : null,
            ),
          ),
        ],
      ),
    );
  }
}
