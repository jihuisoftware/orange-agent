import 'package:flutter/material.dart';

import 'src/rust/api/studio.dart';

/// One action for the saved draft. No source content or permissions are
/// carried by this widget. A revision change replaces its key and future.
class AssistantResume extends StatefulWidget {
  const AssistantResume({
    super.key,
    required this.handle,
    required this.scope,
    required this.draft,
    required this.onOpen,
  });
  final String handle, draft;
  final StudioToolScope scope;
  final ValueChanged<AssistantRun> onOpen;
  @override
  State<AssistantResume> createState() => _AssistantResumeState();
}

class _AssistantResumeState extends State<AssistantResume> {
  late final Future<List<AssistantRun>> rows = studioAssistantRuns(
    handle: widget.handle,
    scope: widget.scope,
  );

  @override
  Widget build(BuildContext context) => FutureBuilder<List<AssistantRun>>(
    future: rows,
    builder: (_, snapshot) {
      final run = snapshot.data
          ?.where((r) => widget.draft.isEmpty || r.objective == widget.draft)
          .firstOrNull;
      if (run == null) return const SizedBox.shrink();
      final stages = run.stages;
      final unknown = stages.any(
        (s) =>
            s.phase == 'unknown' ||
            (s.phase == 'started' &&
                {'mcp', 'write', 'web'}.contains(s.step.tool)),
      );
      final remaining = stages.where(
        (s) => !const {
          'verified',
          'observed',
          'passed',
          'applied',
          'reverted',
        }.contains(s.phase),
      );
      final label = switch (run.phase) {
        'planning' => '核对请求',
        'invalid' => '调整任务',
        _ when unknown => '核对原结果',
        _ when remaining.isNotEmpty => '继续任务',
        _ when stages.any((s) => s.report != null) => '查看交付',
        _ => '查看来源',
      };
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(
          children: [
            Icon(
              unknown
                  ? Icons.pending_actions_outlined
                  : Icons.assignment_outlined,
              size: 17,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                remaining.firstOrNull?.step.title ?? run.objective,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            TextButton(
              key: const ValueKey('studio-resume-assistant'),
              onPressed: () => widget.onOpen(run),
              child: Text(label),
            ),
          ],
        ),
      );
    },
  );
}
