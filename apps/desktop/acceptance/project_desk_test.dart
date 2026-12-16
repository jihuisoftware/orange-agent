import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/project_report_panel.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

import 'package:orange_desktop/first_run_guide.dart';
import 'package:orange_desktop/main.dart' show OrangeDesktopApp;
import 'package:orange_desktop/src/rust/api/studio.dart';

class _NoGuide implements GuidePreference {
  const _NoGuide();
  @override
  Future<bool> wasDismissed() async => true;
  @override
  Future<void> dismiss() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment,
      base = Platform.environment['OA_DESK_ROOT']!;
  late HostView profile;
  late String handle;
  late WorkspaceView w;
  late String root;
  final children = <Process>[];
  HostWorkspaceRef scope(WorkspaceView x) => HostWorkspaceRef(
    workspaceId: x.workspaceId,
    permissionVersion: x.permissionVersion,
    sessionToken: x.sessionToken!,
  );
  Future<WorkspaceView> grant(String dir, String id) =>
      authorizeWorkspace(handle: handle, requestId: id, selectedDirectory: dir);
  Future<EditingAccessView> edit(String id) => authorizeEditingAccess(
    handle: handle,
    workspaceId: w.workspaceId,
    requestId: id,
    selectedDirectory: root,
  );
  Future<String> start(int index, {bool model = true}) async {
    final process = await Process.start(
      '$base/tool/Orange-Project.command',
      [],
      workingDirectory: base,
      environment: {'HOME': '$base/home'},
    );
    children.add(process);
    final key = Completer<String>();
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((s) {
          if (s.startsWith('OA1-') && !key.isCompleted) key.complete(s);
        });
    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((s) {
          if (s.startsWith('项目任务') || s.startsWith('orange-project:')) {
            debugPrint(s);
          }
        });
    process.stdin.write('$index\n10\n${model ? "y" : "t"}\n');
    await process.stdin.close();
    return key.future.timeout(const Duration(seconds: 10));
  }

  Future<ProjectDeskView> pair(String code) =>
      pairProjectDesk(handle: handle, scope: scope(w), code: code);
  Future<ProjectReportView> call(
    ProjectDeskView desk,
    String op, {
    String goal = '',
    String decl = '',
    String hash = '',
    String? token,
    String? add,
    String? revision,
  }) => runProjectDesk(
    handle: handle,
    request: ProjectDeskRequest(
      goalRevision: revision,
      scope: scope(w),
      session: desk.id,
      operation: op,
      goal: goal,
      declarations: decl,
      reviewed: hash,
      editingToken: token,
      creationToken: add,
    ),
  );
  Future<void> close(ProjectDeskView d) =>
      closeProjectDesk(handle: handle, session: d.id);
  Future<void> denied(Future<Object?> f, [String? reason]) => expectLater(
    f,
    throwsA(
      reason == null
          ? isA<BridgeError>()
          : isA<BridgeError>().having((e) => e.code, 'code', reason),
    ),
  );
  Map<String, String> snapshot() => {
    for (final f in Directory(root).listSync(recursive: true).whereType<File>())
      f.path: base64Encode(f.readAsBytesSync()),
  };
  setUpAll(() async {
    expect(
      base,
      matches(RegExp(r'^/private/tmp/oa-desk-case-[a-zA-Z0-9_-]+$')),
    );
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['OA_DESK_BRIDGE']!),
    );
    profile = await initializeHost(applicationDataDirectory: '$base/profile');
    handle = profile.handle;
  });
  tearDown(() async {
    for (final p in children) {
      try {
        await p.exitCode.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        p.kill();
        await p.exitCode;
        fail('companion did not stop after disconnect');
      }
    }
    children.clear();
  });
  tearDownAll(() async {
    await closeHost(handle: handle);
    RustLib.dispose();
  });
  test('one use pairing and directory binding', () async {
    root = '$base/tool/examples/dart';
    w = await grant(root, 'wrong-directory');
    final before = snapshot();
    await denied(pair(await start(9, model: false)), 'DESK_PAIR_FAILED');
    final key = await start(2, model: false);
    await denied(
      pair(
        '${key.substring(0, key.length - 1)}${key.endsWith("f") ? "a" : "f"}',
      ),
      'DESK_PAIR_FAILED',
    );
    await denied(pair(key), 'DESK_PAIR_FAILED');
    final actual = await pair(await start(2, model: false));
    expect(actual.coder, isFalse);
    await denied(call(actual, 'code', goal: 'fake'), 'DESK_INVALID');
    await denied(call(actual, 'shell'), 'DESK_INVALID');
    await denied(call(actual, 'apply', hash: '00'), 'DESK_INVALID');
    await denied(call(actual, 'review'), 'DESK_EMPTY');
    expect((await call(actual, 'check')).failed, 2);
    await close(actual);
    await denied(call(actual, 'check'));
    expect(snapshot(), before);
    debugPrint(
      'DESK_BOUND wrongRoot=true wrongSecret=true oneUse=true noModel=true noShell=true',
    );
  });
  const objective =
      'normalizeLabel trims whitespace and converts to lowercase. labelSize returns the length after trimming whitespace. needsReview returns true only if the input is empty after trimming whitespace.';
  Future<ProjectGoalView?> manage(
    ProjectDeskView d,
    String action, {
    String rev = '',
    String checked = '',
    int limit = 6,
    String task = objective,
    String decl = '',
  }) => projectGoal(
    handle: handle,
    command: ProjectGoalCommand(
      scope: scope(w),
      session: d.id,
      action: action,
      revision: rev,
      objective: action == 'create' ? task : '',
      declarations: decl,
      budget: limit,
      checked: checked,
    ),
  );
  for (final planned in [false, true]) {
    testWidgets(
      planned
          ? 'Goal UI advances from failed suite to verified change'
          : 'Flutter review and deliberate publish then rollback',
      (t) async {
        root = '$base/tool/compile/dart';
        w = (await t.runAsync(() => grant(root, 'dart-three-$planned')))!;
        final editor = (await t.runAsync(() => edit('dart-editor-$planned')))!;
        final before = snapshot();
        final secret = (await t.runAsync(() => start(9)))!;
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(680, 1060);
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        Finder by(String key) => find.byKey(ValueKey(key));
        Future<void> click(Finder f) async {
          await t.ensureVisible(f);
          await t.pumpAndSettle();
          await t.tap(f);
          await t.pump(const Duration(milliseconds: 350));
          await t.pump();
        }

        Future<void> wait(Finder f) async {
          final end = DateTime.now().add(const Duration(seconds: 160));
          while (f.evaluate().isEmpty) {
            if (by('desk-notice').evaluate().isNotEmpty) {
              fail(t.widget<Text>(by('desk-notice')).data!);
            }
            if (DateTime.now().isAfter(end)) fail('timeout $f');
            await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 80)),
            );
            await t.pump(const Duration(milliseconds: 40));
          }
        }

        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: ProjectReportPanel(
                  gateway: ChatGateway(handle),
                  workspaces: [w],
                  initialWorkspace: w,
                  editings: [editor],
                ),
              ),
            ),
          ),
        );
        await t.enterText(by('desk-key'), secret);
        await click(by('desk-pair'));
        await wait(by('desk-code'));
        expect(find.text(secret), findsNothing);
        await t.enterText(
          by('desk-goal'),
          'normalizeLabel trims whitespace and converts to lowercase. labelSize returns the length after trimming whitespace. needsReview returns true only if the input is empty after trimming whitespace.',
        );
        if (planned) {
          await click(by('desk-check'));
          await wait(by('plan-options'));
          await click(by('plan-options'));
          await t.pumpAndSettle();
          await click(by('plan-create'));
          await wait(by('plan-generate'));
          await click(by('plan-pause'));
          await wait(by('plan-resume'));
          expect(find.text('项目目标 · 已暂停'), findsOneWidget);
          expect(by('plan-generate'), findsNothing);
          await click(by('plan-resume'));
          await wait(by('plan-generate'));
          await click(by('plan-generate'));
        } else {
          await click(by('desk-code'));
        }
        await wait(find.text('复测通过 · 等待逐文件核对'));
        expect(snapshot(), before);
        final files = ['lib/label.dart', 'lib/review.dart', 'lib/size.dart'];
        Future<void> select() async {
          for (final f in files) {
            expect(t.widget<FilledButton>(by('desk-review')).onPressed, isNull);
            await click(by('desk-file-$f'));
            await t.pumpAndSettle();
            await click(by('desk-accept-$f'));
            await t.pumpAndSettle();
          }
          await click(by('desk-review'));
        }

        await select();
        expect(snapshot(), before);
        await click(find.text('取消'));
        expect(snapshot(), before);
        await click(by('desk-review'));
        await click(by('desk-confirm'));
        if (planned) {
          await wait(by('plan-accept'));
          expect(find.text('独立复测通过 3 项，测试清单一致。'), findsOneWidget);
          await click(by('plan-accept'));
          await wait(find.text('项目目标 · 目标已验收'));
          await click(by('plan-review'));
        }
        await wait(find.text('已写入并复测通过'));
        final after = snapshot();
        expect(after.keys.toSet(), before.keys.toSet());
        expect(
          after.keys.where((p) => after[p] != before[p]).toSet(),
          files.map((s) => '$root/$s').toSet(),
        );
        await select();
        await click(by('desk-confirm'));
        await wait(find.text('已回滚并复测原件'));
        expect(snapshot(), before);
        if (planned) {
          expect(find.text('项目目标 · 已恢复原始文件'), findsOneWidget);
          await click(by('plan-remove'));
          await click(by('plan-delete'));
          await wait(by('desk-code'));
          expect(by('plan-status'), findsNothing);
          await t.pumpWidget(const SizedBox());
          debugPrint(
            'GOAL_UI paused=true resumed=true written=3 freshSuite=3 accepted=true reverted=true deleted=true',
          );
          return;
        }
        await t.pumpWidget(const SizedBox());
        debugPrint(
          'DESK_UI paired=true model=0.5B files=3 approvalCancelled=true applied=true rollback=true exported=false',
        );
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
  test('Goal budget, drift and interrupted intent fence', () async {
    root = '$base/tool/compile/dart';
    w = await grant(root, 'goal-limit');
    final before = snapshot();
    var d = await pair(await start(9));
    final checked = await call(d, 'check');
    await denied(manage(d, 'create', checked: '00'), 'PROJECT_GOAL_CHANGED');
    var plan = (await manage(
      d,
      'create',
      checked: checked.fingerprint,
      limit: 1,
    ))!;
    final test = File('$root/test/labels_test.dart');
    final saved = test.readAsBytesSync();
    test.writeAsBytesSync([...saved, 10]);
    await denied(
      call(d, 'generate', revision: plan.revision),
      'PROJECT_CHANGED',
    );
    test.writeAsBytesSync(saved);
    final fresh = (await manage(d, 'load'))!;
    expect(fresh.used, 0);
    expect(fresh.stage, 'ready');
    await denied(
      call(d, 'generate', revision: plan.revision),
      'PROJECT_GOAL_CHANGED',
    );
    await denied(call(d, 'code', goal: objective), 'PROJECT_GOAL_CHANGED');
    await denied(
      call(d, 'generate', revision: fresh.revision),
      'PROJECT_GOAL_BUDGET',
    );
    plan = (await manage(d, 'load'))!;
    expect(plan.stage, 'exhausted');
    expect(plan.used, 1);
    expect(plan.pending, isNull);
    await denied(call(d, 'generate', revision: plan.revision));
    expect(snapshot(), before);
    await manage(d, 'delete', rev: plan.revision);
    final again = await call(d, 'check');
    plan = (await manage(d, 'create', checked: again.fingerprint))!;
    final waiting = denied(call(d, 'generate', revision: plan.revision));
    final stop = DateTime.now().add(const Duration(seconds: 3));
    while ((await manage(d, 'load'))!.pending == null) {
      if (DateTime.now().isAfter(stop)) {
        fail('intent was not persisted');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await close(d);
    await waiting.timeout(const Duration(seconds: 10));
    await children.last.exitCode.timeout(const Duration(seconds: 15));
    d = await pair(await start(9));
    final interrupted = (await manage(d, 'load'))!;
    expect(interrupted.pending, 'generate');
    await denied(
      call(d, 'generate', revision: interrupted.revision),
      'PROJECT_GOAL_PENDING',
    );
    await denied(
      call(d, 'apply', revision: interrupted.revision, hash: again.fingerprint),
      'PROJECT_GOAL_PENDING',
    );
    await denied(manage(d, 'accept', rev: interrupted.revision));
    expect(snapshot(), before);
    await revokeWorkspace(
      handle: handle,
      workspaceId: w.workspaceId,
      expectedVersion: w.permissionVersion,
    );
    await denied(manage(d, 'load'));
    w = await grant(root, 'goal-new-grant');
    d = await pair(await start(9, model: false));
    expect(await manage(d, 'load'), isNull);
    await close(d);
    debugPrint(
      'GOAL_LIMIT budget=1 exhausted=true driftDenied=true staleDenied=true interruptedHidden=true noReplay=true revokeIsolated=true',
    );
  }, timeout: const Timeout(Duration(minutes: 3)));
  test('Rust creation, stale proof, restore and revoke', () async {
    root = '$base/tool/create/rust';
    w = await grant(root, 'rust-module');
    final editor = await edit('rust-editor');
    final add = await authorizeCreationAccess(
      handle: handle,
      workspaceId: w.workspaceId,
      requestId: 'rust-new',
      selectedDirectory: root,
    );
    final before = snapshot();
    final desk = await pair(await start(7));
    final draft = await call(
      desk,
      'create',
      goal: 'normalize must trim surrounding whitespace and lowercase the input. word_count counts words with split_whitespace().',
      decl: 'src/labels.rs | pub fn normalize(s: &str) -> String;',
    );
    expect(draft.coding!.created.single.path, 'src/labels.rs');
    expect(draft.phase, 'proposed');
    await denied(
      call(desk, 'apply', hash: draft.fingerprint),
      'DESK_NEED_EDIT',
    );
    await denied(
      call(desk, 'apply', hash: draft.fingerprint, token: editor.sessionToken),
      'DESK_NEED_CREATE',
    );
    await denied(
      call(
        desk,
        'apply',
        hash: '00',
        token: editor.sessionToken,
        add: add.sessionToken,
      ),
      'DESK_INVALID',
    );
    final file = File('$root/tests/behavior.rs');
    final original = file.readAsBytesSync();
    file.writeAsBytesSync([...original, 10]);
    await denied(
      call(
        desk,
        'apply',
        hash: draft.fingerprint,
        token: editor.sessionToken,
        add: add.sessionToken,
      ),
      'PROJECT_CHANGED',
    );
    file.writeAsBytesSync(original);
    expect(snapshot(), before);
    await close(desk);
    final current = await pair(await start(7, model: false));
    await denied(
      call(
        current,
        'apply',
        hash: draft.fingerprint,
        token: editor.sessionToken,
        add: add.sessionToken,
      ),
    );
    final restored = await call(current, 'review');
    expect(restored.fingerprint, draft.fingerprint);
    final published = await call(
      current,
      'apply',
      hash: restored.fingerprint,
      token: editor.sessionToken,
      add: add.sessionToken,
    );
    expect(published.phase, 'applied');
    expect(File('$root/src/labels.rs').existsSync(), isTrue);
    await denied(
      call(
        current,
        'apply',
        hash: restored.fingerprint,
        token: editor.sessionToken,
        add: add.sessionToken,
      ),
    );
    final reverted = await call(
      current,
      'rollback',
      hash: published.fingerprint,
      token: editor.sessionToken,
      add: add.sessionToken,
    );
    expect(reverted.phase, 'reverted');
    expect(snapshot(), before);
    await denied(
      call(
        current,
        'rollback',
        hash: published.fingerprint,
        token: editor.sessionToken,
        add: add.sessionToken,
      ),
    );
    await revokeWorkspace(
      handle: handle,
      workspaceId: w.workspaceId,
      expectedVersion: w.permissionVersion,
    );
    await denied(call(current, 'review'));
    await close(current);
    debugPrint(
      'DESK_RUST permissions=true modifiedDenied=true restored=true duplicateDenied=true revoked=true',
    );
  }, timeout: const Timeout(Duration(minutes: 5)));
  test('revocation while the test suite is running closes the channel', () async {
    root = '$base/tool/examples/dart';
    w = await grant(root, 'dart-interrupt');
    final slow = File('$root/test/product_test.dart');
    final old = slow.readAsStringSync();
    slow.writeAsStringSync(
      "import 'dart:io';\n${old.replaceFirst('void main() {', 'void main() { sleep(const Duration(seconds:12));')}",
    );
    try {
      final before = snapshot();
      final desk = await pair(await start(2, model: false));
      final waiting = denied(call(desk, 'check'));
      await Future<void>.delayed(const Duration(seconds: 2));
      await denied(call(desk, 'check'), 'DESK_BUSY');
      await revokeWorkspace(
        handle: handle,
        workspaceId: w.workspaceId,
        expectedVersion: w.permissionVersion,
      );
      await waiting.timeout(const Duration(seconds: 3));
      await children.last.exitCode.timeout(const Duration(seconds: 4));
      expect(snapshot(), before);
      debugPrint(
        'DESK_INTERRUPT secondRejected=true lateResultHidden=true processStopped=true unchanged=true',
      );
    } finally {
      slow.writeAsStringSync(old);
    }
  });
  testWidgets(
    'real workbench opens paired project without carrying conversation content',
    (t) async {
      root = '$base/tool/examples/rust';
      w = (await t.runAsync(() => grant(root, 'workbench-root')))!;
      final before = snapshot();
      await t.runAsync(
        () => createStudioProject(
          handle: handle,
          title: 'Desk test project',
          workspace: scope(w),
        ),
      );
      final key = (await t.runAsync(() => start(1, model: false)))!;
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1180, 800);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      Finder by(String key) => find.byKey(ValueKey(key));
      Future<void> wait(Finder f) async {
        final end = DateTime.now().add(const Duration(seconds: 25));
        do {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 60)),
          );
          await t.pump(const Duration(milliseconds: 100));
          if (DateTime.now().isAfter(end)) {
            fail('Missing $f');
          }
        } while (f.evaluate().isEmpty ||
            find.byType(LinearProgressIndicator).evaluate().isNotEmpty);
      }

      Future<void> tap(Finder f) async {
        await wait(f);
        await t.ensureVisible(f);
        await t.pump();
        await t.tap(f);
        await t.pump();
        await t.pump(const Duration(milliseconds: 350));
      }

      await t.pumpWidget(
        OrangeDesktopApp(
          connect: () async => profile,
          guidePreference: const _NoGuide(),
          modelServiceDirectory: () async => '$base/profile/service',
        ),
      );
      await wait(by('studio-input'));
      expect(by('studio-project-desk'), findsNothing);
      await tap(by('studio-projects'));
      await tap(find.text('Desk test project').last);
      await tap(by('studio-project-desk'));
      await wait(by('desk-key'));
      expect(find.text(root), findsOneWidget);
      await t.enterText(by('desk-key'), key);
      await tap(by('desk-pair'));
      await tap(by('desk-check'));
      await wait(by('desk-phase'));
      expect(find.text('原始测试通过 0，失败 2。'), findsOneWidget);
      expect(by('desk-code'), findsNothing);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      expect(by('desk-phase'), findsNothing);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      await t.pumpWidget(const SizedBox());
      expect(snapshot(), before);
      debugPrint(
        'DESK_WORKBENCH linked=true manualTest=true hiddenOnBackground=true unchanged=true',
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  if (env['OA_GOAL_PHASE'] case final phase?) {
    test('Project goal across process boundaries', () async {
      root = '$base/tool/create/rust';
      w = await grant(root, 'rust-$phase');
      final desk = await pair(await start(7, model: phase == 'plan'));
      final state = File('$base/test-state.json');
      const task =
          'normalize must trim surrounding whitespace and lowercase the input. word_count counts words with split_whitespace().';
      Future<ProjectGoalView> load() async => (await manage(desk, 'load'))!;
      try {
        if (phase == 'plan') {
          expect(await manage(desk, 'load'), isNull);
          final before = snapshot();
          final report = await call(desk, 'check');
          final created = (await manage(
            desk,
            'create',
            task: task,
            checked: report.fingerprint,
            limit: 6,
            decl: 'src/labels.rs | pub fn normalize(s: &str) -> String;',
          ))!;
          final draft = await call(
            desk,
            'generate',
            revision: created.revision,
          );
          expect(draft.phase, 'proposed');
          final plan = await load();
          expect(plan.stage, 'review');
          expect(plan.used, inInclusiveRange(1, 6));
          expect(plan.suite, hasLength(64));
          expect(plan.pending, isNull);
          await denied(manage(desk, 'accept', rev: plan.revision));
          expect(snapshot(), before);
          state.writeAsStringSync(
            jsonEncode({
              'before': before,
              'used': plan.used,
              'rev': plan.revision,
              'fingerprint': draft.fingerprint,
              'suite': plan.suite,
            }),
          );
        } else {
          final saved = jsonDecode(state.readAsStringSync());
          var current = await load();
          expect(current.objective, task);
          expect(current.used, saved['used']);
          expect(current.suite, saved['suite']);
          expect(current.revision, saved['rev']);
          expect(current.pending, isNull);
          expect(desk.coder, isFalse);
          final initial = phase == 'publish';
          expect(current.stage, initial ? 'review' : 'verify');
          await denied(
            call(
              desk,
              initial ? 'apply' : 'rollback',
              revision: current.revision,
              hash: saved['fingerprint'],
            ),
          );
          final restored = await call(
            desk,
            'review',
            revision: current.revision,
          );
          current = await load();
          final editor = await edit('edit-$phase');
          final creator = await authorizeCreationAccess(
            handle: handle,
            workspaceId: w.workspaceId,
            requestId: 'add-$phase',
            selectedDirectory: root,
          );
          if (initial) {
            expect(restored.fingerprint, saved['fingerprint']);
            await denied(
              call(
                desk,
                'apply',
                revision: current.revision,
                token: editor.sessionToken,
                hash: restored.fingerprint,
              ),
              'DESK_NEED_CREATE',
            );
            final applied = await call(
              desk,
              'apply',
              revision: current.revision,
              token: editor.sessionToken,
              add: creator.sessionToken,
              hash: restored.fingerprint,
            );
            expect(applied.phase, 'applied');
            final updated = await load();
            expect(updated.stage, 'verify');
            expect(updated.used, saved['used']);
            await denied(manage(desk, 'accept', rev: updated.revision));
            await denied(
              call(
                desk,
                'apply',
                revision: updated.revision,
                hash: restored.fingerprint,
                token: editor.sessionToken,
                add: creator.sessionToken,
              ),
            );
            saved['rev'] = updated.revision;
            saved['fingerprint'] = applied.fingerprint;
            state.writeAsStringSync(jsonEncode(saved));
          } else {
            expect(phase, 'verify');
            final file = File('$root/tests/behavior.rs');
            final bytes = file.readAsBytesSync();
            file.writeAsBytesSync([...bytes, 10]);
            await denied(
              call(desk, 'verify', revision: current.revision),
              'PROJECT_CHANGED',
            );
            file.writeAsBytesSync(bytes);
            current = await load();
            expect(current.stage, 'verify');
            final checked = await call(
              desk,
              'verify',
              revision: current.revision,
            );
            expect(checked.passed, 3);
            expect(checked.failed, 0);
            final verified = await load();
            expect(verified.verifiedPassed, 3);
            expect(verified.stage, 'verified');
            file.writeAsBytesSync([...bytes, 10]);
            await denied(
              manage(desk, 'accept', rev: verified.revision),
              'PROJECT_CHANGED',
            );
            file.writeAsBytesSync(bytes);
            final accepted = (await manage(
              desk,
              'accept',
              rev: verified.revision,
            ))!;
            expect(accepted.stage, 'accepted');
            final result = await call(
              desk,
              'review',
              revision: accepted.revision,
            );
            current = await load();
            expect(current.used, saved['used']);
            final undo = await call(
              desk,
              'rollback',
              revision: current.revision,
              hash: result.fingerprint,
              token: editor.sessionToken,
              add: creator.sessionToken,
            );
            expect(undo.phase, 'reverted');
            expect(snapshot(), saved['before']);
            final done = await load();
            expect(done.stage, 'reverted');
            expect(await manage(desk, 'delete', rev: done.revision), isNull);
            expect(await manage(desk, 'load'), isNull);
          }
        }
        debugPrint(
          'GOAL_PROCESS $phase persisted=true approvedSeparately=true',
        );
      } finally {
        await close(desk);
      }
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
}
