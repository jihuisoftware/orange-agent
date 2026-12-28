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
    required this.sessionId,
    required this.open,
  });
  final String host, sessionId;
  final StudioProject project;
  final ValueChanged<StudioServiceLink>? open;

  @override
  State<StudioServiceStrip> createState() => _ServiceStrip();
}

class _ServiceStrip extends State<StudioServiceStrip>
    with WidgetsBindingObserver {
  Future<List<StudioServiceLink>>? rows;
  int index = 0;
  void load() {
    rows = studioServiceJobs(
      handle: widget.host,
      projectId: widget.project.id,
      projectRevision: widget.project.revision,
      sessionId: widget.sessionId,
    );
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
  Widget build(BuildContext context) => FutureBuilder<List<StudioServiceLink>>(
    key: ObjectKey(rows),
    future: rows,
    builder: (context, snapshot) {
      final items = snapshot.data;
      if (items == null || items.isEmpty || index >= items.length) {
        return const SizedBox.shrink();
      }
      final row = items[index];
      if (row.sessionId != widget.sessionId) return const SizedBox.shrink();
      final label = PersonalTask.serviceLabel(row);
      final status = PersonalTask.serviceStatus(row);
      final detail =
          '${row.codex ? "Codex" : "Orange"} · ${row.device ? "自有设备" : "本机"} · 上限 ${row.outputLimit} tokens';
      return Material(
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        child: Row(
          children: [
            Expanded(
              child: Tooltip(
                message: '$detail\n选择原后台资料目录，按原编号核对进度或管理任务。',
                child: TextButton.icon(
                  key: const ValueKey('studio-daemon-link'),
                  style: TextButton.styleFrom(alignment: Alignment.centerLeft),
                  onPressed: widget.open == null
                      ? null
                      : () => widget.open!(row),
                  icon: const Icon(Icons.dns_outlined, size: 17),
                  label: Text(
                    '独立后台 · 上次记录 $status · $label · $detail',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ),
            if (items.length > 1)
              TextButton(
                onPressed: () =>
                    setState(() => index = (index + 1) % items.length),
                child: Text('${index + 1}/${items.length} 下一项'),
              ),
          ],
        ),
      );
    },
  );
}
