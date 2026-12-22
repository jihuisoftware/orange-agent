import 'dart:io';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/workspace_checks_panel.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';

void registerWorkspaceChecks(
  String root,
  HostView Function() host,
  ChatGateway Function() gateway,
) {
  for (final js in [true, false]) {
    final ext = js ? 'js' : 'sql';
    test('real $ext failing test to verified, approved edit and independent retest', () async {
      final handle = host().handle;
      final dir = Directory('$root/project-$ext')..createSync();
      final path = 'sum.$ext';
      final src = File('${dir.path}/$path');
      final original = js
          ? 'function solve(a, b) { return a - b; }\n'
          : 'SELECT ?1 - ?2;\n';
      src.writeAsStringSync(original);
      final cases = File('${dir.path}/sum.cases.json');
      final suite = jsonEncode([
        for (final pair in [
          [2, 3],
          [-4, 1],
          [0, 8],
        ])
          {'args': pair, 'expected': pair[0] + pair[1]},
      ]);
      cases.writeAsStringSync(suite);
      final w = await authorizeWorkspace(
        handle: handle,
        requestId: 'check-read-$ext',
        selectedDirectory: dir.path,
      );
      final scope = HostWorkspaceRef(
        workspaceId: w.workspaceId,
        permissionVersion: w.permissionVersion,
        sessionToken: w.sessionToken!,
      );
      final selection = CheckSelection(
        scope: scope,
        source: path,
        cases: 'sum.cases.json',
      );
      final outside = File('$root/outside.$ext')..writeAsStringSync(original);
      Link('${dir.path}/linked.$ext').createSync(outside.path);
      for (final denied in ['../outside.$ext', 'linked.$ext', outside.path]) {
        await expectLater(
          checkWorkspaceCases(
            handle: handle,
            selection: CheckSelection(
              scope: scope,
              source: denied,
              cases: selection.cases,
            ),
          ),
          throwsA(isA<BridgeError>()),
        );
      }
      final bad = await checkWorkspaceCases(
        handle: handle,
        selection: selection,
      );
      expect(bad.results, hasLength(3));
      expect(bad.results.every((r) => !r.passed && r.error == null), isTrue);
      expect(src.readAsStringSync(), original);
      var edit = await authorizeEditingAccess(
        handle: handle,
        workspaceId: w.workspaceId,
        requestId: 'check-edit-$ext',
        selectedDirectory: dir.path,
      );
      final m = await gateway().localModel();
      RepairRequest request() => RepairRequest(
        selection: selection,
        edit: edit,
        modelId: m.modelId,
        sourceSha256: bad.sourceSha256,
        casesSha256: bad.casesSha256,
        instruction: js
            ? 'Return the sum of the two inputs. Keep the function name solve.'
            : 'Return the sum of both parameters, as a single SQL value.',
      );
      Future<RepairReview> propose() async {
        try {
          return await suggestWorkspaceRepair(
            handle: handle,
            request: request(),
          );
        } on BridgeError catch (e) {
          fail('repair failed: ${e.code}');
        }
      }

      Future<CheckReport> apply(RepairReview r) => applyWorkspaceRepair(
        handle: handle,
        runId: r.preview.runId,
        previewDigest: r.preview.previewDigest,
      );
      final stale = await propose();
      expect(stale.candidate.results.every((r) => r.passed), isTrue);
      expect(src.readAsStringSync(), original);
      expect(stale.preview.path, path);
      expect(stale.preview.diff, contains('-${original.trim()}'));
      cases.writeAsStringSync('$suite\n');
      await expectLater(apply(stale), throwsA(isA<BridgeError>()));
      expect(src.readAsStringSync(), original);
      cases.writeAsStringSync(suite);
      final staleSource = await propose();
      src.writeAsStringSync('$original\n');
      await expectLater(apply(staleSource), throwsA(isA<BridgeError>()));
      expect(src.readAsStringSync(), '$original\n');
      src.writeAsStringSync(original);
      final revoked = await propose();
      await suspendEditingSelection(
        handle: handle,
        requestId: edit.sessionToken!,
      );
      await expectLater(apply(revoked), throwsA(isA<BridgeError>()));
      expect(src.readAsStringSync(), original);
      edit = await authorizeEditingAccess(
        handle: handle,
        workspaceId: w.workspaceId,
        requestId: 'reopen-check-$ext',
        selectedDirectory: dir.path,
      );
      final dropped = await propose();
      await discardWorkspaceRepair(
        handle: handle,
        runId: dropped.preview.runId,
      );
      await expectLater(apply(dropped), throwsA(isA<BridgeError>()));
      expect(src.readAsStringSync(), original);
      final r = await propose();
      expect(r.candidate.results.every((item) => item.passed), isTrue);
      expect(src.readAsStringSync(), original);
      await expectLater(
        applyWorkspaceRepair(
          handle: handle,
          runId: r.preview.runId,
          previewDigest: '0' * 64,
        ),
        throwsA(isA<BridgeError>()),
      );
      expect(src.readAsStringSync(), original);
      await expectLater(
        approveEditingTool(
          handle: handle,
          runId: r.preview.runId,
          operationId: r.preview.operationId,
          previewDigest: r.preview.previewDigest,
        ),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'CHECK_REVIEW_REQUIRED',
          ),
        ),
      );
      expect(src.readAsStringSync(), original);
      final pending = await inspectRun(handle: handle, runId: r.preview.runId);
      await expectLater(
        advanceRun(
          handle: handle,
          runId: r.preview.runId,
          expectedRevision: pending.revision,
        ),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'CHECK_REVIEW_REQUIRED',
          ),
        ),
      );
      expect(src.readAsStringSync(), original);
      final after = await apply(r);
      expect(after.sourceSha256, r.preview.resultSha256);
      expect(after.results.every((item) => item.passed), isTrue);
      expect(src.readAsStringSync(), isNot(original));
      expect(cases.readAsStringSync(), suite);
      await expectLater(apply(r), throwsA(isA<BridgeError>()));
      final fresh = await checkWorkspaceCases(
        handle: handle,
        selection: selection,
      );
      expect(fresh.sourceSha256, after.sourceSha256);
      expect(fresh.results.every((item) => item.passed), isTrue);
      final extra = File('${dir.path}/extra.cases.json');
      extra.writeAsStringSync(
        '[{"args":[100,-17],"expected":83},{"args":[-16,-2],"expected":-18},{"args":[1.5,2.25],"expected":3.75},{"args":[0,0],"expected":0}]',
      );
      final independent = await checkWorkspaceCases(
        handle: handle,
        selection: CheckSelection(
          scope: scope,
          source: path,
          cases: 'extra.cases.json',
        ),
      );
      expect(independent.results, hasLength(4));
      expect(independent.results.every((item) => item.passed), isTrue);
      final run = await inspectRun(handle: handle, runId: r.preview.runId);
      expect(run.phase, 'completed');
      expect(run.invocations, 2);
      await revokeWorkspace(
        handle: handle,
        workspaceId: w.workspaceId,
        expectedVersion: w.permissionVersion,
      );
      await expectLater(
        checkWorkspaceCases(handle: handle, selection: selection),
        throwsA(isA<BridgeError>()),
      );
      debugPrint(
        'WORKSPACE_CHECK $ext attempts=${r.attempts} before=0/3 after=3/3 extra=4/4 staleSourceBlocked=true staleSuiteBlocked=true decline=true replayBlocked=true revoked=true',
      );
    }, timeout: const Timeout(Duration(minutes: 4)));
  }

  testWidgets(
    'workbench controls verify a real local file and only write after approval',
    (t) async {
      t.view.physicalSize = const Size(800, 632);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final handle = host().handle;
      final dir = Directory('$root/ui-sum')..createSync();
      final source = File('${dir.path}/sum.js');
      const before = 'function solve(a, b) { return a - b; }\n';
      source.writeAsStringSync(before);
      final cases = File('${dir.path}/sum.cases.json');
      cases.writeAsStringSync(
        '[{"args":[2,3],"expected":5},{"args":[-4,1],"expected":-3},{"args":[0,8],"expected":8}]\n',
      );
      final w = await t.runAsync(
        () => authorizeWorkspace(
          handle: handle,
          requestId: 'check-ui-read',
          selectedDirectory: dir.path,
        ),
      );
      final edit = await t.runAsync(
        () => authorizeEditingAccess(
          handle: handle,
          workspaceId: w!.workspaceId,
          requestId: 'check-ui-write',
          selectedDirectory: dir.path,
        ),
      );
      Future<void> wait(Finder f) async {
        final clock = Stopwatch()..start();
        while (f.evaluate().isEmpty) {
          if (clock.elapsed.inSeconds > 45) fail('Missing $f');
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 65)),
          );
          await t.pump(const Duration(milliseconds: 60));
        }
      }

      Future<void> tap(Finder f) async {
        await wait(f);
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump();
      }

      Future<void> enter(String label, String value) async {
        final field = find.byKey(ValueKey('check-$label'));
        await t.ensureVisible(field);
        await t.pump();
        await t.enterText(field, value);
        await t.pump();
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: WorkspaceChecksPanel(
                gateway: gateway(),
                workspaces: [w!],
                edits: [edit!],
              ),
            ),
          ),
        ),
      );
      await tap(find.byType(DropdownButtonFormField<String>));
      await t.pumpAndSettle();
      await tap(find.text(w.displayPath).last);
      await t.pumpAndSettle();
      await enter('源文件', 'sum.js');
      await enter('用例文件', 'sum.cases.json');
      await enter(
        '修复要求',
        'Return the sum of the two inputs. Keep the function name solve.',
      );
      await tap(find.text('只运行测试'));
      await wait(find.textContaining('磁盘测试 · 0 / 3'));
      await tap(find.text('测试并尝试修复'));
      await wait(find.text('批准此修改并复测'));
      expect(source.readAsStringSync(), before);
      expect(find.textContaining('尚未写入'), findsOneWidget);
      await tap(find.text('批准此修改并复测'));
      await wait(find.text('已写入，磁盘复测全部通过。'));
      expect(find.textContaining('磁盘测试 · 3 / 3'), findsOneWidget);
      expect(source.readAsStringSync(), isNot(before));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      expect(find.textContaining('磁盘测试'), findsNothing);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpWidget(const SizedBox());
      debugPrint('WORKSPACE_UI approved=true rechecked=true hidden=true');
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
