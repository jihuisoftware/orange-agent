import 'package:flutter/material.dart';

import 'owned_model.dart';
import 'owned_run_dialog.dart';
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/owned_node.dart';

/// Only local reads. The selected device is contacted after individual approvals.
class GoalDevicePicker extends StatefulWidget {
  const GoalDevicePicker({
    super.key,
    required this.handle,
    required this.id,
    required this.revision,
    required this.toWorkspaceDraft,
  });
  final String handle, id, revision;
  final bool Function(String)? toWorkspaceDraft;
  @override
  State<GoalDevicePicker> createState() => _PickerState();
}

class _PickerState extends State<GoalDevicePicker> {
  OwnedDevice? device;
  late final pending = read();

  Future<(List<OwnedRunStep>, List<OwnedDevice>)> read() async {
    final steps = await draftOwnedGoal(
      handle: widget.handle,
      id: widget.id,
      revision: widget.revision,
    );
    if (!mounted) return (steps, <OwnedDevice>[]);
    final peers = await listOwnedDevices(handle: widget.handle);
    return (steps, peers.where((p) => p.state == 'ready').toList());
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: pending,
    builder: (context, snapshot) {
      final data = snapshot.data;
      final selected = device;
      if (data != null && selected != null) {
        return OwnedRunDialog(
          toWorkspaceDraft: widget.toWorkspaceDraft,
          handle: widget.handle,
          device: selected,
          source: (id: widget.id, revision: widget.revision, steps: data.$1),
        );
      }
      return SimpleDialog(
        title: const Text('选择个人设备'),
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
            child: snapshot.hasError
                ? Text(switch (snapshot.error) {
                    BridgeError(code: 'GOAL_CHANGED') => '原目标已变更或删除，请重新打开。',
                    BridgeError(code: 'GOAL_LOCAL_CORRECTION') =>
                      '当前只批准了本机纠正，请先关闭自动纠正再选择设备。',
                    BridgeError(code: 'GOAL_INVALID') =>
                      '设备计划需要 1 至 4 行不同的步骤，每行最多 420 字节。检查词须为单行且首尾没有空白。请修改后保存。',
                    _ => '未能读取目标或设备，请重新打开。',
                  })
                : data == null
                ? const LinearProgressIndicator()
                : Text(
                    data.$2.isEmpty
                        ? '暂无可用设备。请先配对个人设备。'
                        : '将执行 ${data.$1.length} 步。只带目标、步骤和最终检查词。逐步批准并提交后，原目标会跟踪这份设备计划。',
                  ),
          ),
          if (data != null)
            for (final peer in data.$2)
              ListTile(
                key: ValueKey('goal-peer-${peer.peer}'),
                leading: const Icon(Icons.computer),
                title: Text(
                  '${peer.endpoint} · ${ownedModelLabel(peer.modelSha256)}',
                ),
                subtitle: Text('${peer.backend} · 设备指纹 ${peer.device}'),
                onTap: () => setState(() => device = peer),
              ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
        ],
      );
    },
  );
}
