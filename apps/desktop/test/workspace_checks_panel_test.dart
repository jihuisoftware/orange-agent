import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/workspace_checks_panel.dart';

const root = WorkspaceView(
  workspaceId: 'root',
  displayPath: '/project',
  permissionVersion: '1',
  permissionActive: true,
  sessionAccess: true,
  sessionToken: 'read-grant',
);
const write = EditingAccessView(
  consentId: 'write',
  workspaceId: 'root',
  displayPath: '/project',
  permissionVersion: '1',
  permissionActive: true,
  sessionToken: 'write-grant',
);

void main() {
  testWidgets(
    'source, suite and a separate edit selection are required before repair',
    (t) async {
      await t.binding.setSurfaceSize(const Size(720, 960));
      addTearDown(() => t.binding.setSurfaceSize(null));
      Future<void> show(List<EditingAccessView> edits) async {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: WorkspaceChecksPanel(
                  gateway: const ChatGateway('local'),
                  workspaces: const [root],
                  edits: edits,
                ),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
      }

      Future<void> choose() async {
        await t.tap(find.byType(DropdownButtonFormField<String>));
        await t.pumpAndSettle();
        await t.tap(find.text('/project').last);
        await t.pumpAndSettle();
        await t.enterText(find.byKey(const ValueKey('check-源文件')), 'sum.js');
        await t.enterText(
          find.byKey(const ValueKey('check-用例文件')),
          'sum.cases.json',
        );
        await t.enterText(find.byKey(const ValueKey('check-修复要求')), 'add');
        await t.pump();
      }

      bool enabled(String label) =>
          t
              .widget<ButtonStyleButton>(
                find.ancestor(
                  of: find.text(label),
                  matching: find.bySubtype<ButtonStyleButton>(),
                ),
              )
              .onPressed !=
          null;
      await show([]);
      expect(enabled('只运行测试'), isFalse);
      await choose();
      expect(enabled('只运行测试'), isTrue);
      expect(enabled('测试并尝试修复'), isFalse);
      await show([write]);
      expect(enabled('只运行测试'), isFalse);
      await choose();
      expect(enabled('测试并尝试修复'), isTrue);
      await show([]);
      expect(find.text('sum.js'), findsNothing);
      expect(enabled('测试并尝试修复'), isFalse);
    },
  );
}
