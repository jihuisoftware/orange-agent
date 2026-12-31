import 'package:flutter/material.dart';

import 'personal_task.dart';
import 'src/rust/api/studio.dart';

/// Mounted only for the currently visible chat. These are last-known local
/// receipts. Choosing the original service directory is a separate action.
class StudioServiceStrip extends StatefulWidget {
  const StudioServiceStrip({
    super.key,
    required this.host,
    required this.project,
    required this.head,
    required this.open,
    required this.resume,
  });
  final String host;
  final SessionHead head;
  final StudioProject project;
  final ValueChanged<StudioServiceLink>? open;
  final ValueChanged<ToolRecovery>? resume;

  @override
  State<StudioServiceStrip> createState() => _ServiceStrip();
}

typedef _Links = ({List<StudioServiceLink> services, List<ToolRecovery> flows});

class _ServiceStrip extends State<StudioServiceStrip>
    with WidgetsBindingObserver {
  Future<_Links>? rows;
  int index = 0;

  Future<_Links> read() async {
    final host = widget.host, project = widget.project, head = widget.head;
    final services = await studioServiceJobs(
      handle: host,
      projectId: project.id,
      projectRevision: project.revision,
      sessionId: head.id,
    );
    if (!mounted || head.unconfirmed) {
      return (services: services, flows: <ToolRecovery>[]);
    }
    final snapshot = await studioTaskRecovery(
      handle: host,
      projectId: project.id,
      revision: project.revision,
    );
    return (
      services: services,
      flows: snapshot.tools
          .where((r) => r.kind == 'flow' && r.head == head)
          .toList(),
    );
  }

  void load() {
    rows = read();
    index = 0;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    load();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted) {
      setState(() {
        rows = null;
        if (state == AppLifecycleState.resumed) load();
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<_Links>(
    key: ObjectKey(rows),
    future: rows,
    builder: (context, snapshot) {
      final items = snapshot.data;
      if (items == null ||
          index >= items.services.length + items.flows.length) {
        return const SizedBox.shrink();
      }
      final count = items.services.length + items.flows.length;
      final Widget entry;
      if (index < items.services.length) {
        final row = items.services[index];
        if (row.sessionId != widget.head.id) return const SizedBox.shrink();
        final label = PersonalTask.serviceLabel(row);
        final status = PersonalTask.serviceStatus(row);
        final next = PersonalTask.serviceNext(row.phase);
        final detail = row.isDelegation
            ? '${row.device ? "自有 9B" : "本机"}后台协作 · 每步最多 ${row.outputLimit} token'
            : '${row.codex ? "Codex" : "Orange"} · ${row.device ? "自有设备" : "本机"} · 上限 ${row.outputLimit} tokens';
        entry = Tooltip(
          message: '$detail\n选择原后台资料目录，$next。',
          child: TextButton.icon(
            key: const ValueKey('studio-daemon-link'),
            style: TextButton.styleFrom(alignment: Alignment.centerLeft),
            onPressed: widget.open == null ? null : () => widget.open!(row),
            icon: const Icon(Icons.dns_outlined, size: 17),
            label: Text(
              '后台任务 · $label · $status',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        );
      } else {
        final row = items.flows[index - items.services.length];
        final status = PersonalTask.flowNext(row);
        entry = row.state == 'unknown'
            ? Tooltip(
                message: row.pendingCall ?? row.id,
                child: Text('插件工作流 · $status'),
              )
            : TextButton.icon(
                key: const ValueKey('studio-flow-link'),
                style: TextButton.styleFrom(alignment: Alignment.centerLeft),
                onPressed: widget.resume == null
                    ? null
                    : () => widget.resume!(row),
                icon: const Icon(Icons.account_tree_outlined, size: 17),
                label: Text(
                  '插件工作流 · $status',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              );
      }
      return Material(
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        child: Row(
          children: [
            Expanded(child: entry),
            if (count > 1)
              TextButton(
                onPressed: () => setState(() => index = (index + 1) % count),
                child: Text('${index + 1}/$count 下一项'),
              ),
          ],
        ),
      );
    },
  );
}
