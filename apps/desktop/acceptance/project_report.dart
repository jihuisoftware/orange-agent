import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/project_report_panel.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

void registerProjectReport(
  String root,
  HostView Function() host,
  ChatGateway Function() gateway,
) {
  for (final name in ['rust', 'dart']) {
    test('real $name report is bound to all source and test inputs', () async {
      final handle = host().handle;
      final w = await authorizeWorkspace(
        handle: handle,
        requestId: 'project-$name',
        selectedDirectory: '$root/$name',
      );
      final scope = HostWorkspaceRef(
        workspaceId: w.workspaceId,
        permissionVersion: w.permissionVersion,
        sessionToken: w.sessionToken!,
      );
      Future<ProjectReportView> inspect() =>
          inspectProjectReport(handle: handle, scope: scope);
      final r = await inspect();
      expect(r.language, name);
      expect(r.phase, 'proposed');
      expect(r.failed, 2);
      expect(r.recheckedPassed, 2);
      expect(r.diff, contains('diff --git'));
      expect(r.paths, hasLength(name == 'rust' ? 6 : 5));
      final file = File(
        '$root/$name/${name == 'rust' ? 'src/sum.rs' : 'lib/sum.dart'}',
      );
      final body = file.readAsStringSync();
      file.writeAsStringSync('$body\n');
      await expectLater(inspect(), throwsA(isA<BridgeError>()));
      file.writeAsStringSync(body);
      final extra = File(
        '$root/$name/${name == 'rust' ? 'src/extra.rs' : 'lib/extra.dart'}',
      );
      extra.writeAsStringSync(body);
      await expectLater(inspect(), throwsA(isA<BridgeError>()));
      extra.deleteSync();
      expect((await inspect()).fingerprint, r.fingerprint);
      await revokeWorkspace(
        handle: handle,
        workspaceId: w.workspaceId,
        expectedVersion: w.permissionVersion,
      );
      await expectLater(inspect(), throwsA(isA<BridgeError>()));
      debugPrint('PROJECT_REPORT $name stale=true added=true revoked=true');
    });
  }
  testWidgets(
    'local model analyses a verified project, result withdrawn on mutation',
    (t) async {
      final handle = host().handle;
      final copy = Directory('$root/clone')..createSync();
      final origin = Directory('$root/rust');
      for (final f in origin.listSync(recursive: true).whereType<File>()) {
        final out = File(f.path.replaceFirst(origin.path, copy.path));
        out.parent.createSync(recursive: true);
        f.copySync(out.path);
      }
      final w = await t.runAsync(
        () => authorizeWorkspace(
          handle: handle,
          requestId: 'project-ui',
          selectedDirectory: copy.path,
        ),
      );
      Future<void> wait(Finder findMe) async {
        final deadline = DateTime.now().add(const Duration(seconds: 40));
        while (findMe.evaluate().isEmpty) {
          if (DateTime.now().isAfter(deadline)) {
            fail('Timed out waiting for $findMe');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 70)),
          );
          await t.pump(const Duration(milliseconds: 80));
        }
      }

      Future<void> tap(Finder f) async {
        await wait(f);
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump();
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProjectReportPanel(gateway: gateway(), workspaces: [w!]),
            ),
          ),
        ),
      );
      await tap(find.byType(DropdownButtonFormField<String>));
      await t.pumpAndSettle();
      await tap(find.text(w.displayPath).last);
      await t.pumpAndSettle();
      await tap(find.text('读取并核对报告'));
      await wait(find.textContaining('6 个文件已核对'));
      await tap(find.text('用本机模型拟定下一步'));
      await wait(find.byKey(const ValueKey('project-local-advice')));
      expect(
        t
            .widget<SelectableText>(
              find.byKey(const ValueKey('project-local-advice')),
            )
            .data,
        isNotEmpty,
      );
      File('${copy.path}/src/sum.rs').writeAsStringSync('// changed\n');
      await t.pump(const Duration(seconds: 6));
      await wait(find.textContaining('报告或权限已变化'));
      expect(find.byKey(const ValueKey('project-local-advice')), findsNothing);
      await t.pumpWidget(const SizedBox());
      debugPrint('PROJECT_ANALYSIS realModel=true hiddenAfterChange=true');
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
