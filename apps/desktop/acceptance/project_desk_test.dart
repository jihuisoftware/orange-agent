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
  }) => runProjectDesk(
    handle: handle,
    request: ProjectDeskRequest(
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
  testWidgets('Flutter review and deliberate publish then rollback', (t) async {
    root = '$base/tool/compile/dart';
    w = (await t.runAsync(() => grant(root, 'dart-three')))!;
    final editor = (await t.runAsync(() => edit('dart-editor')))!;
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
    await click(by('desk-code'));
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
    await t.pumpWidget(const SizedBox());
    debugPrint(
      'DESK_UI paired=true model=0.5B files=3 approvalCancelled=true applied=true rollback=true exported=false',
    );
  }, timeout: const Timeout(Duration(minutes: 5)));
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
}
