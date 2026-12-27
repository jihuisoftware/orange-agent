import 'package:flutter/material.dart';

import 'mission_device_planner.dart';
import 'src/rust/api/collaboration.dart';
import 'src/rust/api/owned_node.dart';

/// Choosing a destination never dispatches a prompt. Saving it rotates the
/// draft revision; approval and each device preview are separate actions.
class MissionTarget extends StatefulWidget {
  const MissionTarget({
    super.key,
    required this.handle,
    required this.draft,
    required this.locked,
    required this.assign,
  });
  final Mission draft;
  final String handle;
  final bool locked;
  final ValueChanged<String?> assign;
  @override
  State<MissionTarget> createState() => _Target();
}

class _Target extends State<MissionTarget> {
  bool loading = false;
  String? note;
  List<OwnedDevice> choices = const [];

  Future<void> discover() async {
    if (loading || widget.locked) return;
    setState(() {
      loading = true;
      note = null;
      choices = const [];
    });
    try {
      final devices = (await listOwnedDevices(handle: widget.handle))
          .where(DevicePlanDraft.eligible)
          .toList();
      if (!mounted) return;
      setState(() {
        choices = devices;
        if (choices.isEmpty) note = '没有已配对且默认使用 9B 的自有设备。可以稍后再选择。';
      });
    } catch (_) {
      if (mounted) setState(() => note = '暂时无法读取配对记录，请重新核对设备。');
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final locked = widget.locked || loading;
    final pending = widget.draft.modelId == 'unassigned';
    return ExpansionTile(
      key: const ValueKey('mission-target'),
      initiallyExpanded: pending,
      tilePadding: EdgeInsets.zero,
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      title: Text(pending ? '选择执行模型' : '更改执行模型'),
      subtitle: const Text('只更新草稿，模型不会在此启动。'),
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            OutlinedButton.icon(
              key: const ValueKey('mission-use-local'),
              icon: const Icon(Icons.computer),
              onPressed: locked ? null : () => widget.assign(null),
              label: const Text('使用已连接的本机模型'),
            ),
            if (widget.draft.plan.engine == null)
              OutlinedButton.icon(
                key: const ValueKey('mission-browse-owned'),
                icon: const Icon(Icons.devices_outlined),
                onPressed: locked ? null : discover,
                label: const Text('查看自有设备'),
              ),
          ],
        ),
        if (widget.draft.plan.engine != null)
          const Text('此计划选择了本机 Codex。使用设备前请在草稿中改为 Orange。'),
        if (loading) const LinearProgressIndicator(),
        if (note != null) Text(note!),
        if (choices.isNotEmpty)
          const Text('选择设备后计划改为 Orange 手动串行，关闭并行和延时，发送前逐步核对。'),
        for (final d in choices)
          ListTile(
            key: ValueKey('mission-use-${d.peer}'),
            leading: const Icon(Icons.memory),
            title: const Text('Qwen3.5 9B'),
            subtitle: Text(d.endpoint),
            trailing: const Icon(Icons.chevron_right),
            onTap: locked ? null : () => widget.assign(d.peer),
          ),
      ],
    );
  }
}
