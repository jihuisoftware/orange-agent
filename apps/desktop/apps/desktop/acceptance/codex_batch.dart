// Synthetic arithmetic fixture only. No writes outside the temporary test tree.
import 'dart:async';

import 'codex_roles.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';

void registerCodexBatch(
  String stage,
  String root,
  String Function() current,
  ChatGateway Function() gateway,
) {
  test('two file Codex repair $stage', () async {
    final dir = '$root/batch-repo';
    final env = Platform.environment;
    final handle = current();
    final resume = stage == 'batch-resume';
    final sessionFile = File('$root/batch-project');
    final grant = await authorizeWorkspace(
      handle: handle,
      requestId: 'read-$stage',
      selectedDirectory: dir,
    );
    final scope = HostWorkspaceRef(
      workspaceId: grant.workspaceId,
      permissionVersion: grant.permissionVersion,
      sessionToken: grant.sessionToken!,
    );
    final project = resume
        ? sessionFile.readAsStringSync()
        : await createStudioProject(
            handle: handle,
            title: 'Batch example',
            workspace: scope,
          );
    final proc = await Process.start(
      env['ORANGE_BATCH_RUNNER']!,
      ['desk', dir],
      workingDirectory: root,
      includeParentEnvironment: false,
      environment: {
        'HOME': '$root/batch-home',
        'PATH': '/usr/bin:/bin',
        'ORANGE_DART': env['ORANGE_DART']!,
        'PUB_CACHE': env['PUB_CACHE']!,
      },
    );
    final pair = Completer<String>();
    proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((
      line,
    ) {
      if (line.startsWith('OA1-') && !pair.isCompleted) pair.complete(line);
    });
    proc.stderr.drain<void>();
    await proc.stdin.close();
    String? linked;
    try {
      final desk = await pairProjectDesk(
        handle: handle,
        scope: scope,
        code: await pair.future.timeout(const Duration(seconds: 15)),
      );
      linked = desk.id;
      Future<ProjectReportView> operation(
        String op, {
        String reviewed = '',
        String draft = '',
        String? edit,
      }) => runProjectDesk(
        handle: handle,
        request: ProjectDeskRequest(
          scope: scope,
          session: desk.id,
          operation: op,
          goal: op == 'check_set' ? 'test/math_test.dart' : '',
          declarations: draft,
          reviewed: reviewed,
          editingToken: edit,
        ),
      );
      var report = await operation('check_set');
      expect([report.phase, report.passed, report.failed], ['checked', 1, 2]);
      final model = await gateway().localModel();
      const sum = 'Return the sum of a and b, not the difference.';
      const product = 'Return the product of a and b, not the difference.';
      const paths = ['lib/add.dart', 'lib/combine.dart'];
      final files = [for (final path in paths) File('$dir/$path')];
      final original = [for (final f in files) f.readAsStringSync()];
      expect(original, [
        'int add(int a, int b) => a - b;',
        'int combine(int a, int b) => a - b;',
      ]);
      Future<CodexRepairPlan?> call(
        String action, {
        String revision = '',
        int index = 0,
        List<CodexRepairChoice> choices = const [],
      }) async {
        final infer = const {'step', 'retry', 'revise'}.contains(action);
        return codexRepairBatch(
          handle: handle,
          command: CodexRepairCommand(
            context: ProjectRepairRequest(
              scope: scope,
              project: project,
              session: desk.id,
              reviewed: report.fingerprint,
              objective: '',
            ),
            action: action,
            revision: revision,
            index: index,
            choices: choices,
            modelId: model.modelId,
            requestId: infer ? await gateway().prepareLocal() : null,
          ),
        );
      }

      final denied = throwsA(isA<BridgeError>());
      final roles = RoleFixture(handle, project);
      await roles.setup(resume);
      if (!resume) {
        sessionFile.writeAsStringSync(project);
        expect(await call('load'), isNull);
        final tasks = <CodexRepairChoice>[];
        for (final path in paths) {
          final doc = (await studioReferences(
            handle: handle,
            projectId: project,
            scope: scope,
            paths: [path],
          )).files.single;
          tasks.add(
            CodexRepairChoice(
              path: path,
              before: doc.text,
              sha256: doc.sha256,
              goal: sum,
            ),
          );
        }
        await expectLater(
          call('create', choices: [tasks.first, tasks.first]),
          denied,
        );
        var plan = (await call('create', choices: tasks))!;
        expect([plan.used, plan.budget], [0, 4]);
        final first = plan.revision;
        await expectLater(call('step', revision: first, index: 1), denied);
        plan = (await call('step', revision: first))!;
        expect(plan.steps.map((s) => s.phase), ['proposed', 'ready']);
        expect(plan.steps.first.candidate, 'int add(int a, int b) => a + b;');
        expect(plan.used, 1);
        await expectLater(call('step', revision: first), denied);
        await expectLater(call('draft', revision: plan.revision), denied);
        expect(files.map((f) => f.readAsStringSync()), original);
        debugPrint(
          'BATCH_PAUSE selected=2 completed=1 no_writes=true stale_revision=denied',
        );
        return;
      }
      var plan = (await call('load'))!;
      expect(plan.stale, false);
      expect(plan.used, 1);
      expect(plan.steps.map((s) => s.phase), ['proposed', 'ready']);
      expect(plan.steps[0].candidate, 'int add(int a, int b) => a + b;');
      await expectLater(call('step', revision: plan.revision), denied);
      files[1].writeAsStringSync('${original[1]}\n');
      await expectLater(
        call('step', revision: plan.revision, index: 1),
        denied,
      );
      files[1].writeAsStringSync(original[1]);
      plan = (await call('step', revision: plan.revision, index: 1))!;
      expect(plan.used, 2);
      String draft(CodexRepairPlan v, String operator) {
        final edits = jsonDecode(v.draft!) as List;
        expect(edits, [
          {
            'key': paths[0],
            'before': original[0],
            'after': 'int add(int a, int b) => a + b;',
          },
          {
            'key': paths[1],
            'before': original[1],
            'after': 'int combine(int a, int b) => a $operator b;',
          },
        ]);
        return v.draft!;
      }

      final initial = draft(
        (await call('draft', revision: plan.revision))!,
        '+',
      );
      report = await operation(
        'patch_set',
        reviewed: report.fingerprint,
        draft: initial,
      );
      expect(report.phase, 'unresolved');
      expect(files.map((f) => f.readAsStringSync()), original);
      final old = plan.steps[1].choice;
      plan = (await call(
        'revise',
        revision: plan.revision,
        index: 1,
        choices: [
          CodexRepairChoice(
            path: old.path,
            before: old.before,
            sha256: old.sha256,
            goal: product,
          ),
        ],
      ))!;
      expect(plan.steps.map((s) => s.attempts), [1, 2]);
      expect(plan.used, 3);
      await expectLater(
        call('revise', revision: plan.revision, index: 1, choices: [old]),
        denied,
      );
      final finalDraft = draft(
        (await call('draft', revision: plan.revision))!,
        '*',
      );
      report = await operation(
        'patch_set',
        reviewed: report.fingerprint,
        draft: roles.verifyWriters(finalDraft),
      );
      expect(
        [report.phase, report.recheckedPassed, report.recheckedFailed],
        ['proposed', 3, 0],
      );
      await roles.finish(report);
      await expectLater(
        operation('apply', reviewed: report.fingerprint),
        denied,
      );
      final edit = await authorizeEditingAccess(
        handle: handle,
        workspaceId: grant.workspaceId,
        requestId: 'allow-test-only',
        selectedDirectory: dir,
      );
      await expectLater(
        operation('apply', reviewed: '0' * 64, edit: edit.sessionToken),
        denied,
      );
      expect(files.map((f) => f.readAsStringSync()), original);
      final approved = report.fingerprint;
      report = await operation(
        'apply',
        reviewed: approved,
        edit: edit.sessionToken,
      );
      expect(report.phase, 'applied');
      expect(files.map((f) => f.readAsStringSync()), [
        'int add(int a, int b) => a + b;',
        'int combine(int a, int b) => a * b;',
      ]);
      await expectLater(
        operation('apply', reviewed: approved, edit: edit.sessionToken),
        denied,
      );
      report = await operation(
        'rollback',
        reviewed: report.fingerprint,
        edit: edit.sessionToken,
      );
      expect(report.phase, 'reverted');
      expect(files.map((f) => f.readAsStringSync()), original);
      debugPrint(
        'BATCH_RESUMED steps=2 model_calls=3 recovered=1 changed_file=denied failed_candidate=1 revised=1 over_budget=denied passed=3 failed=0 unapproved=denied replay=denied',
      );
      await revokeWorkspace(
        handle: handle,
        workspaceId: grant.workspaceId,
        expectedVersion: grant.permissionVersion,
      );
      await expectLater(call('load'), denied);
      await expectLater(roles.index(), denied);
    } finally {
      if (linked != null) {
        try {
          await closeProjectDesk(handle: handle, session: linked);
        } on BridgeError catch (e) {
          if (e.code != 'DESK_DISCONNECTED') rethrow;
        }
      }
      try {
        await proc.exitCode.timeout(const Duration(seconds: 5));
      } on TimeoutException {
        proc.kill();
        await proc.exitCode;
        fail('Desk did not exit');
      }
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
