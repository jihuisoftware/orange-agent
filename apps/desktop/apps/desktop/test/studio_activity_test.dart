import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/studio_activity.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

void main() {
  testWidgets(
    'activity links to the original approval and omits tool arguments',
    (tester) async {
      var opened = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TaskProgress(
              view: const AgentRunView(
                runId: 'run',
                workspaceId: 'scope',
                modelId: 'm',
                phase: 'tools_pending',
                revision: 'r',
                steps: 3,
                invocations: 1,
                pending: [
                  ToolApprovalView(
                    operationId: 'op',
                    toolName: 'apply_patch',
                    argumentsJson: 'private edit body',
                    argumentDigest: 'private digest',
                  ),
                ],
              ),
              open: () => opened++,
            ),
          ),
        ),
      );
      expect(find.text('apply_patch'), findsOneWidget);
      expect(find.text('待批准 1 项'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      expect(find.text('批准'), findsNothing);
      expect(opened, 0);
      await tester.tap(find.text('回到任务页核对'));
      expect(opened, 1);
    },
  );
}
