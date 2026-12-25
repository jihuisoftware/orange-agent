import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/studio_lookup.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart' as node;
import 'package:orange_desktop/studio_search.dart';
import 'package:orange_desktop/bridge_symbol_search.dart';
import 'package:orange_desktop/src/rust/api/collaboration.dart'
    show listMissions;
import 'package:orange_desktop/project_report_panel.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

import 'package:orange_desktop/first_run_guide.dart';
import 'package:orange_desktop/main.dart' show OrangeDesktopApp;
import 'package:orange_desktop/src/rust/api/studio.dart';

// Point the test composer at the real socket host instead of requiring
// a managed, installed model in the user's application container.
class _QuestionGateway extends ChatGateway {
  _QuestionGateway(super.handle, this.model);
  final ModelConnectionView model;
  @override
  Future<ModelConnectionView> localModel() async => model;
}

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
  late ModelConnectionView local;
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
  Future<String> start(
    int index, {
    bool model = true,
    bool corrupt = false,
  }) async {
    final invalid = File('$base/bad.gguf');
    if (corrupt) {
      invalid.writeAsStringSync('GGUF-invalid-fixture');
    }
    final helper = env['OA_SYMBOL_HELPER'];
    final process = await Process.start(
      helper ?? '$base/tool/Orange-Project.command',
      helper == null ? [] : ['desk', root],
      workingDirectory: base,
      environment: {
        'HOME': '$base/home',
        if (corrupt) 'ORANGE_CODER_GGUF': invalid.path,
      },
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
    if (helper == null) {
      process.stdin.write('$index\n10\n${model ? "y" : "t"}\n');
    }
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
    final withModel = env['OA_QUESTION_MODEL'] == '1';
    profile = await initializeHost(
      applicationDataDirectory: withModel ? '$base/client' : '$base/profile',
    );
    handle = profile.handle;
    if (withModel) {
      local = await connectLocalModel(
        handle: handle,
        selectedDirectory: '$base/client/service',
      );
    }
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
    String? expectedTaskId,
    int limit = 6,
    String task = objective,
    String decl = '',
  }) => projectGoalV2(
    handle: handle,
    expectedTaskId: expectedTaskId,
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
  Finder by(String key) => find.byKey(ValueKey(key));
  Future<(Future<void> Function(Finder), Future<void> Function(Finder))>
  openLinkedProject(WidgetTester t, String title) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 960);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);

    Future<void> wait(Finder f) async {
      final end = DateTime.now().add(const Duration(seconds: 15));
      while (f.evaluate().isEmpty ||
          t
              .widgetList<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator),
              )
              .any((bar) => bar.value == null)) {
        if (DateTime.now().isAfter(end)) fail('Missing $f');
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await t.pump(const Duration(milliseconds: 70));
      }
    }

    Future<void> tap(Finder f) async {
      await wait(f);
      // The draft checkpoint can change layout while the requirement tile
      // is still expanding. Scroll to its final, visible hit target.
      // A live editor can keep animating even after this control is ready.
      // Require two matching, unobstructed positions before a single tap.
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      await t.pump(const Duration(milliseconds: 350));
      while (DateTime.now().isBefore(deadline)) {
        await wait(f);
        await t.ensureVisible(f);
        await t.pump(const Duration(milliseconds: 120));
        final target = f.hitTestable();
        final position = target.evaluate().length == 1
            ? t.getCenter(target)
            : null;
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await t.pump(const Duration(milliseconds: 120));
        if (position != null &&
            target.evaluate().length == 1 &&
            t.getCenter(target) == position &&
            !t
                .widgetList<LinearProgressIndicator>(
                  find.byType(LinearProgressIndicator),
                )
                .any((bar) => bar.value == null)) {
          await t.tap(target);
          await t.pump();
          return;
        }
      }
      fail('No stable hit target for $f');
    }

    await t.pumpWidget(
      OrangeDesktopApp(
        connect: () async => profile,
        guidePreference: const _NoGuide(),
        modelServiceDirectory: () async => '$base/profile/service',
      ),
    );
    await wait(by('studio-input'));
    await tap(by('studio-projects'));
    await tap(find.text(title).last);
    return (tap, wait);
  }

  if (env['OA_LIVE_LOOKUP'] == '1') {
    testWidgets('approved device selects one authorized local lookup', (
      t,
    ) async {
      root = '$base/source';
      w = (await t.runAsync(() => grant(root, 'lookup')))!;
      Future<X> native<X>(Future<X> Function() f) async {
        final x = await t.runAsync(f);
        if (x == null) throw StateError('No native result');
        return x;
      }

      final offer = File('$base/pair.json').readAsStringSync();
      final pairing = await native(
        () => node.reviewOwnedModelPair(handle: handle, offerJson: offer),
      );
      await t.runAsync(
        () => node.confirmOwnedAction(
          handle: handle,
          reviewId: pairing.reviewId,
          digest: pairing.digest,
        ),
      );
      final peer = pairing.peer, digest = env['OA_REMOTE_MODEL']!;
      final title = '设备规划与本地检索';
      final id = await native(
        () => createStudioProject(
          handle: handle,
          title: title,
          workspace: scope(w),
        ),
      );
      addTearDown(() async {
        final jobs = await node.listOwnedTasks(handle: handle, peer: peer);
        for (final job in jobs) {
          if (job.phase == 'completed') {
            await node.forgetOwnedTask(handle: handle, peer: peer, id: job.id);
          }
        }
        await node.revokeOwnedDevice(handle: handle, peer: peer);
      });
      final (tap, wait) = await openLinkedProject(t, title);
      await tap(by('studio-model'));
      expect(t.widget<SwitchListTile>(by('studio-owned-scope')).value, isTrue);
      await tap(by('studio-device-$peer-$digest'));
      final natural = env['OA_NATURAL_LOOKUP'] == '1';
      final text = natural
          ? '项目会话切换自有 GPU 时，获取可用设备模型列表的 Rust 接口在哪里？请定位声明。'
          : '请在 Rust 端定位 studio_device_models 函数，查看哪里加载了自有设备的模型列表。';
      await t.enterText(by('studio-input'), text);
      await t.pump();
      final c = t.state<StudioPanelState>(find.byType(StudioPanel)).c;
      Future<void> preview() async {
        await tap(by('studio-locate'));
        await t.enterText(by('lookup-rust'), 'crates/desktop-bridge/src');
        await t.enterText(by('lookup-dart'), 'apps/desktop/lib');
        await t.pump();
        await tap(by('lookup-preview'));
        final until = DateTime.now().add(const Duration(seconds: 32));
        while (by('lookup-approve').evaluate().isEmpty) {
          if (DateTime.now().isAfter(until)) {
            fail('Missing preview: ${c.notice}');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 45)),
          );
          await t.pump(const Duration(milliseconds: 80));
        }
        final card = t.widget<LookupApproval>(find.byType(LookupApproval));
        expect(card.review.modelSha256, digest);
        expect(card.review.question, endsWith(text));
        expect(card.review.question, isNot(contains('crates/desktop-bridge')));
        expect(card.review.question, isNot(contains('apps/desktop/lib')));
      }

      Future<void> press(String key) async {
        final target = by(key);
        await t.ensureVisible(target);
        await t.pump(const Duration(milliseconds: 400));
        await t.tap(target);
        await t.pump(const Duration(milliseconds: 350));
      }

      await preview();
      await press('lookup-cancel');
      await wait(by('studio-input'));
      expect(
        await native(() => node.listOwnedTasks(handle: handle, peer: peer)),
        isEmpty,
      );
      await preview();
      await press('lookup-approve');
      final deadline = DateTime.now().add(const Duration(seconds: 115));
      while (find.byType(LookupResults).evaluate().isEmpty) {
        if (DateTime.now().isAfter(deadline) || !c.busy && c.notice != null) {
          fail(
            'No lookup. User notice: ${c.notice}, turns: ${c.room?.turns.length}',
          );
        }
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await t.pump(const Duration(milliseconds: 90));
      }
      final response = t
          .widget<LookupResults>(find.byType(LookupResults))
          .response;
      if (natural) {
        expect(text, isNot(contains('studio_device_models')));
        expect(response.tool, anyOf('rust_symbol', 'rust_candidates'));
      } else {
        expect(response.tool, 'rust_symbol');
        expect(response.symbol, 'studio_device_models');
      }
      final hits = response.index.matches.hits;
      final hit = hits.indexWhere(
        (h) =>
            h.path.endsWith('/api/studio.rs') &&
            h.excerpt.contains('fn studio_device_models('),
      );
      debugPrint(
        'LOOKUP_CHOICE tool=${response.tool} symbol=${response.symbol} hits=${hits.length} position=$hit',
      );
      expect(hit, greaterThanOrEqualTo(0));
      final tasks = await native(
        () => node.listOwnedTasks(handle: handle, peer: peer),
      );
      expect(tasks.single.phase, 'completed');
      final room = c.room!;
      expect(room.head.projectId, id);
      expect(room.turns.single.question, text);
      expect(room.turns.single.usage!.selection.ordinals, isEmpty);
      await t.runAsync(() async {
        await expectLater(
          runStudioLookup(
            handle: handle,
            id: room.head.id,
            revision: room.head.revision,
            task: tasks.single.id,
            roots: StudioLookupScope(
              project: id,
              workspace: scope(w),
              rust: 'crates/desktop-bridge/src',
              dart: 'apps/desktop/lib',
            ),
          ),
          throwsA(isA<BridgeError>()),
        );
      });
      if (by('lookup-hit-$hit').evaluate().isEmpty) {
        await t.scrollUntilVisible(
          by('lookup-hit-$hit'),
          180,
          scrollable: find
              .descendant(
                of: find.byType(LookupResults),
                matching: find.byType(Scrollable),
              )
              .first,
          maxScrolls: 40,
        );
      }
      await tap(by('lookup-hit-$hit'));
      await wait(by('repo-context'));
      expect(
        find.textContaining(
          'pub async fn studio_device_models',
          findRichText: true,
        ),
        findsWidgets,
      );
      expect(by('repo-attach'), findsNothing);
      await t.pumpWidget(const SizedBox());
      debugPrint(
        'LOOKUP_LIVE previews=2 submissions=1 history=0 tool=${response.tool} replayDenied=true located=true',
      );
    }, timeout: const Timeout(Duration(minutes: 4)));
  }

  if (env['OA_SCOPE_CASE'] == '1') {
    testWidgets('bounded Flutter scope from linked project to rollback', (
      t,
    ) async {
      root = '$base/repo';
      w = (await t.runAsync(() => grant(root, 'scope-root')))!;
      await t.runAsync(() => edit('scope-write'));
      const title = '完整仓库';
      final id = (await t.runAsync(
        () => createStudioProject(
          handle: handle,
          title: title,
          workspace: scope(w),
        ),
      ))!;
      final chain = env['OA_CHAIN'] == '1';
      final reviewDir = env['OA_REVIEW_DIR'];
      final product = reviewDir != null;
      final memory = env['OA_MEMORY_CASE'] == '1';
      final uncertain = env['OA_UNCERTAIN_CASE'] == '1';
      final pauseCase = env['OA_PAUSE_CASE'] == '1';
      final prompt = pauseCase
          ? '请区分 Flutter 桌面两种暂停提示。把“已暂停，恢复后需再次确认”改为“本机调度已暂停，恢复后需再次确认”，把“此计划已暂停，截止时间不变”改为“设备计划已暂停，截止时间不变”。节点整体暂停的提示和实际调度行为不变。'
          : uncertain
          ? '请改进 Flutter 个人版的执行结果核对提示，避免重复提交。在“本次预留按上限计入。不会自动重试。”后追加“请核对原步骤，勿重复提交。”，在“执行结果未知，节点不会重跑”后追加“。请核对原设备，勿重复提交。”，其余状态和行为不变。'
          : memory
          ? '请改进 Flutter 桌面自有设备的显存提示。在设备状态“可用显存不足”和计划状态“等待显存释放”的标题后都追加（可用 N MiB），其中 N 使用实际可用显存，零也要显示。读不到数值时保留原文，其他状态保持不变。'
          : product
          ? '请修复 Flutter 桌面“服务端口”和“MCP 端口”粘贴时悄悄改变数字的问题。整段只要含非英文数字或超过五位就清空整个输入框，不能只删非法字符或截到五位，保留正常数字输入和原有范围检查。'
          : '请修复 Flutter 界面任务状态标签的中文提示，待确认和恢复状态都显示成了“未记录”，保留已完成状态。';
      late String peer;
      Future<List<node.OwnedTask>> jobs() =>
          node.listOwnedTasks(handle: handle, peer: peer);
      if (env['OA_REPAIR_DEVICE'] == '1') {
        final offer = File('$base/pair.json').readAsStringSync();
        final pairing = (await t.runAsync(
          () => node.reviewOwnedModelPair(handle: handle, offerJson: offer),
        ))!;
        peer = pairing.peer;
        await t.runAsync(
          () => node.confirmOwnedAction(
            handle: handle,
            reviewId: pairing.reviewId,
            digest: pairing.digest,
          ),
        );
        addTearDown(() async {
          for (final job in await jobs()) {
            if (job.phase == 'completed') {
              await node.forgetOwnedTask(
                handle: handle,
                peer: peer,
                id: job.id,
              );
            }
          }
          await node.revokeOwnedDevice(handle: handle, peer: peer);
        });
      }
      if (!chain) {
        final selected = (await t.runAsync(
          () => indexStudioSymbols(
            handle: handle,
            projectId: id,
            scope: scope(w),
            directory: 'apps/desktop/lib',
            language: 'dart',
            symbol: 'taskStateLabel',
          ),
        ))!;
        expect(selected.matches.hits, isNotEmpty);
        await t.runAsync(() async {
          await expectLater(
            suggestStudioTests(
              handle: handle,
              projectId: 'personal',
              scope: scope(w),
            ),
            throwsA(isA<BridgeError>()),
          );
        });
      }
      final (tap, wait) = await openLinkedProject(t, title);
      final suite = pauseCase
          ? 'apps/desktop/test/pause_labels_test.dart'
          : uncertain
          ? 'apps/desktop/test/uncertain_actions_test.dart'
          : memory
          ? 'apps/desktop/test/memory_heading_test.dart'
          : product
          ? 'apps/desktop/test/port_entry_test.dart'
          : 'apps/desktop/test/personal_labels_test.dart';
      if (chain) {
        final sha = env['OA_REMOTE_MODEL']!;
        await tap(by('studio-model'));
        expect(
          t.widget<SwitchListTile>(by('studio-owned-scope')).value,
          isTrue,
        );
        await tap(by('studio-device-$peer-$sha'));
        await t.enterText(by('studio-input'), prompt);
        await t.pump();
        await tap(by('studio-locate'));
        await tap(by('lookup-orange'));
        await tap(by('lookup-preview'));
        final startApproval = DateTime.now();
        while (by('lookup-approve').evaluate().isEmpty) {
          if (DateTime.now().difference(startApproval).inSeconds > 25) {
            fail('Missing lookup approval');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 80)),
          );
          await t.pump(const Duration(milliseconds: 80));
        }
        final approval = t.widget<LookupApproval>(find.byType(LookupApproval));
        expect(approval.review.question, endsWith(prompt));
        expect(approval.review.modelSha256, sha);
        await t.ensureVisible(by('lookup-approve'));
        await t.pump(const Duration(milliseconds: 400));
        await t.tap(by('lookup-approve'));
        await t.pump();
        final until = DateTime.now().add(const Duration(seconds: 105));
        final c = t.state<StudioPanelState>(find.byType(StudioPanel)).c;
        while (find.byType(LookupResults).evaluate().isEmpty) {
          if (DateTime.now().isAfter(until) || !c.busy && c.notice != null) {
            fail('No lookup. ${c.notice}');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 80)),
          );
          await t.pump(const Duration(milliseconds: 80));
        }
        final lookup = t.widget<LookupResults>(find.byType(LookupResults));
        debugPrint(
          'DEVICE_REPAIR tool=${lookup.response.tool} symbol=${lookup.response.symbol} hits=${lookup.response.index.matches.hits.length} transferable=${lookup.offerTests}',
        );
        await tap(by('lookup-tests'));
        await wait(by('desk-key'));
        expect(find.text(suite), findsOneWidget);
      } else {
        await tap(by('studio-activity'));
        await tap(by('activity-project-open'));
        await wait(by('desk-key'));
      }
      final secret = (await t.runAsync(() => start(0, model: false)))!;
      await t.enterText(by('desk-key'), secret);
      await tap(by('desk-pair'));
      if (!chain) {
        await tap(by('scope-tests'));
        await tap(by('scope-suggest'));
        await wait(find.textContaining('个相关测试'));
        expect(t.widget<TextField>(by('scope-paths')).controller!.text, suite);
        expect(by('desk-phase'), findsNothing);
      }
      final paths = pauseCase
          ? const [
              'apps/desktop/lib/project_progress.dart',
              'apps/desktop/lib/owned_run_dialog.dart',
            ]
          : uncertain
          ? const [
              'apps/desktop/lib/mission_panel.dart',
              'apps/desktop/lib/owned_run_dialog.dart',
            ]
          : memory
          ? const [
              'apps/desktop/lib/node_availability.dart',
              'apps/desktop/lib/owned_run_dialog.dart',
            ]
          : product
          ? const [
              'apps/desktop/lib/chat_routes.dart',
              'apps/desktop/lib/extensions_panel.dart',
            ]
          : const [
              'apps/desktop/lib/owned_task_status.dart',
              'apps/desktop/lib/run_phase.dart',
            ];
      const correct = ['尚未收到回执', '需要核对未确认的执行'];
      Map<String, String> read() => {
        for (final p in [...paths, suite])
          p: File('$root/$p').readAsStringSync(),
      };
      final before = read();
      Future<void> done(String label) async {
        final end = DateTime.now().add(const Duration(seconds: 150));
        while (find.text(label).evaluate().isEmpty) {
          if (by('desk-notice').evaluate().isNotEmpty ||
              product &&
                  label.startsWith('复测通过') &&
                  find.text('仍有失败，未写入源码').evaluate().isNotEmpty) {
            if (product) {
              await t.runAsync(() async {
                for (final job in await jobs()) {
                  if (job.phase == 'completed') {
                    final view = await node.inspectOwnedTask(
                      handle: handle,
                      peer: peer,
                      id: job.id,
                    );
                    if (view.result != null) {
                      File('$reviewDir/failed-${job.id}.txt')
                          .writeAsStringSync(view.result!);
                    }
                  }
                }
              });
            }
            if (by('desk-notice').evaluate().isEmpty) {
              fail('Error: 复测仍有失败，未写入源码');
            }
            fail('Error: ${t.widget<Text>(by('desk-notice')).data!}');
          }
          if (DateTime.now().isAfter(end)) fail('No completion $label');
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 90)),
          );
          await t.pump(const Duration(milliseconds: 90));
        }
      }

      final recovery = env['OA_RECOVER_REPAIR'] == '1';
      if (!chain) await tap(by('scope-check'));
      await done('原始测试通过 1，失败 2。');
      if (recovery) {
        // A local, deliberately incomplete proposal. It must not be written.
        final first = paths.first;
        await tap(by('scope-editor'));
        await tap(by('scope-select-$first'));
        await t.enterText(by('scope-from-$first'), '未记录');
        await t.enterText(by('scope-to-$first'), '错误候选');
        await t.pump();
        await tap(by('scope-preview'));
        await done('仍有失败，未写入源码');
        expect(read(), before);
      }
      if (env['OA_REPAIR_DEVICE'] == '1') {
        if (chain) {
          expect(
            t.widget<TextField>(by('repair-goal')).controller!.text,
            prompt,
          );
        } else {
          await t.enterText(by('repair-goal'), prompt);
        }
        final codexRepair = env['OA_CODEX_DEVICE_REPAIR'] == '1';
        if (codexRepair) {
          expect(product, isFalse);
          await tap(by('repair-codex'));
        }
        for (final cancel in [true, false]) {
          await tap(by('repair-preview'));
          final end = DateTime.now().add(const Duration(seconds: 30));
          while (by('repair-content').evaluate().isEmpty) {
            if (by('repair-message').evaluate().isNotEmpty) {
              fail('Error: ${t.widget<Text>(by('repair-message')).data}');
            }
            if (DateTime.now().isAfter(end)) fail('Missing repair preview');
            await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 75)),
            );
            await t.pump(const Duration(milliseconds: 75));
          }
          if (codexRepair) {
            expect(find.textContaining('Codex · Qwen3.5 9B'), findsOneWidget);
          }
          final text = t.widget<SelectableText>(by('repair-content')).data!;
          expect(text, contains(prompt));
          if (recovery) expect(text, contains('candidate rejected'));
          expect(text, isNot(contains(base)));
          final snippets = text
              .split('Candidate lines (ID file:line source):\n')
              .last
              .split('\n用户要求：')
              .first
              .trim()
              .split('\n');
          if (product) {
            // Verify the source of every candidate against the untouched
            // product archive before requesting review. Nothing is posted
            // unless an operator has approved this exact payload separately.
            for (final line in snippets) {
              final m = RegExp(r'^\d+ ([^:]+):(\d+) (.+)$').firstMatch(line)!;
              expect(paths, contains(m[1]));
              expect(
                before[m[1]]!.split('\n')[int.parse(m[2]!) - 1].trim(),
                m[3],
              );
            }
            if (!cancel) {
              final preview = File('$reviewDir/preview.txt'),
                  granted = File('$reviewDir/approved.txt');
              preview.createSync(exclusive: true);
              preview.writeAsStringSync(text, flush: true);
              await t.runAsync(() async {
                final limit = DateTime.now().add(const Duration(seconds: 95));
                while (!granted.existsSync() &&
                    DateTime.now().isBefore(limit)) {
                  await Future<void>.delayed(const Duration(milliseconds: 200));
                }
              });
              expect(granted.existsSync(), isTrue);
              expect(granted.readAsStringSync() == text, isTrue);
              expect(
                t.widget<SelectableText>(by('repair-content')).data == text,
                isTrue,
              );
            }
          } else {
            expect(snippets, hasLength(2));
            for (final p in paths) {
              expect(
                snippets.singleWhere((line) => line.contains(p)),
                endsWith(before[p]!.trim()),
              );
            }
          }
          expect(await t.runAsync(jobs), hasLength(chain ? 1 : 0));
          if (cancel) await tap(by('repair-discard'));
        }
        await tap(by('repair-approve'));
        if (recovery) {
          final pause = by('repair-pause');
          final deadline = DateTime.now().add(const Duration(seconds: 16));
          while (pause.evaluate().isEmpty) {
            if (DateTime.now().isAfter(deadline)) fail('Missing repair pause');
            await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 35)),
            );
            await t.pump(const Duration(milliseconds: 60));
          }
          await t.ensureVisible(pause);
          await t.pump();
          await t.tap(pause);
          await t.pump();
          await wait(by('repair-resume'));
          expect(read(), before);
          final task = (await t.runAsync(jobs))!.single;
          expect(find.textContaining(task.id.split('-').first), findsWidgets);
          await tap(by('repair-resume'));
          debugPrint(
            'DEVICE_REPAIR rejectedLocal=true paused=true resumedOriginal=true',
          );
        }
      } else {
        await tap(by('scope-editor'));
        for (final (i, path) in paths.indexed) {
          await tap(by('scope-select-$path'));
          await t.enterText(by('scope-from-$path'), '未记录');
          await t.enterText(by('scope-to-$path'), correct[i]);
          await t.pump();
        }
        await tap(by('scope-preview'));
      }
      await done('复测通过 · 等待逐文件核对');
      if (env['OA_REPAIR_DEVICE'] == '1') {
        final peers = (await t.runAsync(
          () => node.listOwnedDevices(handle: handle),
        ))!;
        final tasks = (await t.runAsync(
          () => node.listOwnedTasks(handle: handle, peer: peers.single.peer),
        ))!;
        expect(tasks, hasLength(chain ? 2 : 1));
        for (final task in tasks) {
          expect(task.phase, 'completed');
        }
        debugPrint(
          'DEVICE_REPAIR previews=2 submissions=1 codex=${env["OA_CODEX_DEVICE_REPAIR"] == "1"}',
        );
      }
      expect(read(), before);
      Future<void> select() async {
        for (final path in paths) {
          if (by('desk-accept-$path').evaluate().isEmpty) {
            await tap(by('desk-file-$path'));
          }
          await tap(by('desk-accept-$path'));
        }
        await tap(by('desk-review'));
      }

      await select();
      await tap(find.text('取消'));
      expect(read(), before);
      await tap(by('desk-review'));
      await tap(by('desk-confirm'));
      await done('已写入并复测通过');
      for (final (i, path) in paths.indexed) {
        if (product) {
          expect(read()[path], isNot(before[path]));
        } else {
          expect(read()[path], before[path]!.replaceFirst('未记录', correct[i]));
        }
      }
      expect(read()[suite], before[suite]);
      if (product) {
        // No visibility of the second test through the reviewed workspace
        // until after the original candidate has been published to the copy.
        const entry = 'apps/desktop/test/independent_test.dart';
        final check = File('$root/$entry')..createSync(exclusive: true);
        try {
          check.writeAsStringSync(
            File('$base/holdout.dart').readAsStringSync(),
          );
          final run = (await t.runAsync(
            () => Process.run(
              env['OA_SYMBOL_HELPER']!,
              ['check-set', root, entry],
              environment: {'HOME': '$base/home'},
              workingDirectory: base,
            ),
          ))!;
          expect(run.exitCode, 0);
          expect(run.stdout, contains('passed=3 failed=0'));
          debugPrint('DEVICE_REPAIR independent=3/3');
        } finally {
          check.deleteSync();
        }
      }
      await select();
      await tap(by('desk-confirm'));
      await done('已回滚并复测原件');
      expect(read(), before);
      await t.pumpWidget(const SizedBox());
      debugPrint(
        'SCOPE_UI baseline=1/3 candidate=3/3 edits=2 cancelled=true approved=true rollback=true',
      );
    }, timeout: const Timeout(Duration(minutes: 8)));
  }

  if (env['OA_SYMBOL_TEST'] == '1') {
    test('cross-language symbols on the complete desktop tree', () async {
      root = '$base/repository';
      w = await grant(root, 'symbols');
      final id = await createStudioProject(
        handle: handle,
        title: '全仓库',
        workspace: scope(w),
      );
      final pages = <StudioSymbolIndex>[];
      Future<StudioSearch> search(String project, String name) =>
          findBridgeSymbol(
            symbol: bridgeSymbol(name)!,
            rust: 'crates/desktop-bridge/src',
            dart: 'apps/desktop/lib',
            active: () => true,
            search: (dir, glob, term) async {
              final page = await indexStudioSymbols(
                handle: handle,
                projectId: project,
                scope: scope(w),
                directory: dir,
                language: glob == '**/*.rs' ? 'rust' : 'dart',
                symbol: term,
              );
              pages.add(page);
              return page.matches;
            },
          );
      Future<StudioAttachment> read(StudioMatch hit) => readStudioSource(
        handle: handle,
        projectId: id,
        scope: scope(w),
        hit: hit,
      );
      await expectLater(
        search('personal', 'studioDeviceModels'),
        throwsA(isA<BridgeError>()),
      );
      final desk = await pair(await start(0, model: false));
      Future<ProjectIndexDiff> compare(String project) => inspectIndexedHead(
        handle: handle,
        projectId: project,
        scope: scope(w),
        session: desk.id,
      );
      await denied(compare(id), 'DESK_INDEX_REQUIRED');
      final result = await search(id, 'studioDeviceModels');
      expect(result.files, greaterThan(200));
      expect(result.incomplete, isFalse);
      expect(pages, hasLength(2));
      expect(pages.every((p) => p.reused == 0), isTrue);
      final dependency = pages.last.imports.firstWhere(
        (m) => m.path.endsWith('/studio_panel.dart'),
      );
      expect((await read(dependency)).text, contains('import '));
      expect(int.parse(result.bytes), greaterThan(2 * 1024 * 1024));
      final rust = result.hits.singleWhere(
        (r) => r.path.endsWith('/api/studio.rs'),
      );
      final dart = result.hits.singleWhere(
        (r) => r.path.endsWith('/studio_panel.dart'),
      );
      final api = result.hits.singleWhere(
        (r) => r.path.endsWith('/api/studio.dart'),
      );
      expect(sourceHint(rust, 'studio_device_models'), '声明线索');
      expect(sourceHint(api, 'studioDeviceModels'), '声明线索');
      expect(sourceHint(dart, 'studioDeviceModels'), '调用线索');
      for (final hit in [rust, dart, api]) {
        final excerpt = await read(hit);
        final original = await File('$root/${hit.path}').readAsLines();
        expect(excerpt.text.split('\n').first, original[hit.line - 1]);
        expect(excerpt.sha256, hit.sha256);
      }
      final clean = await compare(id);
      expect(clean.checked, result.files);
      expect(clean.modified, isEmpty);
      expect(clean.added, isEmpty);
      await File('$root/${dart.path}')
          .writeAsString('\n', mode: FileMode.append);
      await denied(read(dart), 'STUDIO_FILE_CHANGED');
      final updated = await search(id, 'studio_device_models');
      expect(pages, hasLength(4));
      expect(pages[0].snapshot, pages[2].snapshot);
      expect(pages[1].snapshot, isNot(pages[3].snapshot));
      expect(pages[2].reused + pages[3].reused, result.files - 1);
      debugPrint(
        'INCREMENTAL reused=${pages[2].reused + pages[3].reused} reparsed=1 imports=true',
      );
      expect(
        updated.hits.singleWhere((r) => r.path == dart.path).sha256,
        isNot(dart.sha256),
      );
      const added = 'apps/desktop/lib/added_for_index.dart';
      await File('$root/$added').writeAsString('class NewIndexItem {}');
      final changed = await compare(id);
      expect(changed.head, clean.head);
      expect(changed.checked, clean.checked + 1);
      expect(changed.added.single.path, added);
      expect(changed.modified.single.path, dart.path);
      expect(
        changed.modified.single.sha256,
        updated.hits.singleWhere((r) => r.path == dart.path).sha256,
      );
      await expectLater(compare('personal'), throwsA(isA<BridgeError>()));
      await revokeWorkspace(
        handle: handle,
        workspaceId: w.workspaceId,
        expectedVersion: w.permissionVersion,
      );
      await expectLater(compare(id), throwsA(isA<BridgeError>()));
      debugPrint(
        'INDEX_GIT checked=${changed.checked} added=1 modified=1 revoked=true',
      );
      await expectLater(read(rust), throwsA(isA<BridgeError>()));
      await expectLater(
        search(id, 'studioDeviceModels'),
        throwsA(isA<BridgeError>()),
      );
      debugPrint(
        'BRIDGE_SYMBOL files=${result.files} bytes=${result.bytes} partial=${result.incomplete} rust=${rust.line} api=${api.line} dart=${dart.line} foreignDenied=true staleDenied=true revoked=true',
      );
    });
  }

  final replan = env['OA_REPLAN_TASK'];
  final external = replan != null && env['OA_REPLAN_LANGUAGE'] == 'external'
      ? jsonDecode(env['OA_EXPECTED_REVIEW']!) as Map<String, dynamic>
      : null;
  final blind = replan != null && env['OA_REPLAN_LANGUAGE'] == 'blind';
  final formatter = replan != null && env['OA_REPLAN_LANGUAGE'] == 'formatter';
  final methods =
      replan != null &&
      (formatter ||
          blind ||
          external != null ||
          env['OA_REPLAN_LANGUAGE'] == 'method-inputs');
  final baseline = external != null
      ? '原始测试通过 ${external["passed"]}，失败 ${external["failed"]}。'
      : blind
      ? '原始测试通过 13，失败 4。'
      : formatter
      ? '原始测试通过 77，失败 34。'
      : '原始测试通过 12，失败 2。';
  for (final planned in replan == null ? [false, true] : [false]) {
    testWidgets(
      external != null
          ? 'Review external project by behavior'
          : blind
          ? 'Rust blind diff export from an unchanged library'
          : formatter
          ? 'Rust display wrappers on the published formatter crate'
          : methods
          ? 'Rust associated methods on the published parser crate'
          : replan != null
          ? 'Rust project replans three files and rolls back after independent review'
          : planned
          ? 'Goal UI advances from failed suite to verified change'
          : 'Flutter review and deliberate publish then rollback',
      (t) async {
        final scheduled = planned && env['OA_SCHEDULE_UI'] == '1';
        root = replan == null
            ? '$base/tool/compile/dart'
            : '$base/tool/application';
        w = (await t.runAsync(() => grant(root, 'three-$planned')))!;
        final editor = (await t.runAsync(() => edit('editor-$planned')))!;
        final before = snapshot();
        final secret = (await t.runAsync(
          () => start(replan == null ? 9 : 10),
        ))!;
        if (!methods) {
          t.view.devicePixelRatio = 1;
          t.view.physicalSize = const Size(680, 1060);
          addTearDown(t.view.resetPhysicalSize);
          addTearDown(t.view.resetDevicePixelRatio);
        }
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

        if (methods) {
          final title = blind
              ? 'Change review'
              : formatter
              ? 'Linked formatter library'
              : 'Linked parser library';
          await t.runAsync(
            () => createStudioProject(
              handle: handle,
              title: title,
              workspace: scope(w),
            ),
          );
          final (tap, loaded) = await openLinkedProject(t, title);
          await loaded(by('studio-input'));
          await t.enterText(by('studio-input'), replan);
          await t.pump();
          await tap(by('studio-activity'));
          await tap(find.text('核对编程需求'));
          await tap(by('activity-stage-requirement'));
          await loaded(by('desk-key'));
          expect(find.textContaining('已暂存单行需求'), findsOneWidget);
          expect(t.widget<TextField>(by('desk-key')).controller!.text, isEmpty);
        } else {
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
        }
        await t.enterText(by('desk-key'), secret);
        await click(by('desk-pair'));
        await wait(by('desk-code'));
        expect(find.text(secret), findsNothing);
        if (methods) {
          expect(t.widget<TextField>(by('desk-goal')).controller!.text, replan);
          expect(
            t
                .widget<TextField>(
                  find.byKey(
                    const ValueKey('studio-input'),
                    skipOffstage: false,
                  ),
                )
                .controller!
                .text,
            replan,
          );
          expect(by('desk-phase'), findsNothing);
          expect(find.text('先运行原始测试'), findsOneWidget);
          await click(by('desk-check'));
          await wait(by('desk-phase'));
          expect(find.text('核对需求，生成候选修改'), findsOneWidget);
          expect(find.text(baseline), findsOneWidget);
          if (external?['assertion'] != null ||
              external?['assertions'] != null) {
            final multi = external!['assertions'] as List?;
            final paths =
                multi?.cast<String>() ?? [external['assertion'] as String];
            await click(by('desk-assertions'));
            await t.pumpAndSettle();
            for (final path in paths) {
              final entries = find.byWidgetPredicate(
                (w) =>
                    w is ListTile &&
                    w.key is ValueKey<String> &&
                    (w.key! as ValueKey<String>).value.startsWith(
                      'desk-assert-$path-',
                    ),
              );
              expect(
                entries,
                findsNWidgets(multi == null ? external['failed'] as int : 1),
              );
              final id =
                  (t.widget<ListTile>(entries.first).key! as ValueKey<String>)
                      .value;
              final line = int.parse(id.split('-').last);
              final text = File('$root/$path').readAsLinesSync()[line - 1];
              await click(entries.first);
              await wait(by('repo-context'));
              expect(
                t.widget<SelectableText>(by('repo-context')).data,
                startsWith('$line  $text'),
              );
              expect(by('repo-attach'), findsNothing);
              await click(
                find.descendant(
                  of: find.byType(AlertDialog),
                  matching: find.text('关闭'),
                ),
              );
              await t.pumpAndSettle();
              expect(by('desk-confirm'), findsNothing);
            }
            await click(by('desk-assertions'));
            await t.pumpAndSettle();
            debugPrint('ASSERTION_COUNT paths=${paths.length}');
            debugPrint(
              'ASSERTION_SOURCE checked=true linked=true approval=false',
            );
          }
          expect(snapshot(), before);
        } else {
          await t.enterText(by('desk-goal'), replan ?? objective);
        }
        if (planned) {
          await click(by('desk-check'));
          await wait(by('plan-options'));
          await click(by('plan-options'));
          await t.pumpAndSettle();
          if (scheduled) {
            await click(by('plan-limit'));
            await t.pumpAndSettle();
            await click(find.text('12 次').last);
            await t.pumpAndSettle();
          }
          await click(by('plan-create'));
          await wait(by('plan-generate'));
          await click(by('plan-pause'));
          await wait(by('plan-resume'));
          expect(find.text('项目目标 · 已暂停'), findsOneWidget);
          expect(by('plan-generate'), findsNothing);
          await click(by('plan-resume'));
          await wait(by('plan-generate'));
          if (scheduled) {
            await click(by('schedule-options'));
            await t.pumpAndSettle();
            await click(by('schedule-review'));
            await click(by('schedule-draft'));
            await wait(by('schedule-enable'));
            await t.pump(const Duration(seconds: 6));
            expect(find.text('前台调度 · 等待确认'), findsOneWidget);
            expect(find.textContaining('编程上限 9 次'), findsOneWidget);
            await click(by('plan-evidence'));
            await t.pumpAndSettle();
            expect(find.text('目标剩余 12 次，其中编程可用 9 次'), findsOneWidget);
            expect(
              find.textContaining('用例检查、代码审阅 → 汇总 → 人工核对'),
              findsOneWidget,
            );
            expect(by('plan-accept'), findsNothing);
            await click(by('plan-evidence'));
            await t.pumpAndSettle();
            expect(by('plan-generate'), findsNothing);
            expect(snapshot(), before);
            await click(by('schedule-enable'));
          } else {
            await click(by('plan-generate'));
          }
        } else {
          await click(by('desk-code'));
        }
        await wait(find.text('复测通过 · 等待逐文件核对'));
        expect(snapshot(), before);
        final files = external != null
            ? (external['paths'] as List).cast<String>()
            : blind
            ? ['src/lib.rs', 'src/sequencematcher.rs']
            : formatter
            ? ['src/kebab.rs', 'src/snake.rs']
            : methods
            ? ['src/date.rs', 'src/version.rs']
            : replan == null
            ? ['lib/label.dart', 'lib/review.dart', 'lib/size.dart']
            : ['query/src/lib.rs', 'src/main.rs', 'utils/elapsed/src/lib.rs'];
        if (external != null) {
          expect(find.text(baseline), findsOneWidget);
          expect(find.text('复测通过 ${external["total"]}，失败 0。'), findsOneWidget);
          final trace = t
              .widget<CodingReview>(find.byType(CodingReview))
              .report;
          expect(trace.goal, replan);
          expect(files.length, greaterThanOrEqualTo(2));
          expect(trace.steps.map((s) => s.path).toSet(), files.toSet());
          final useful = trace.steps.where(
            (s) => s.state == 'improved' || s.state == 'verified',
          );
          expect(
            useful.map((s) => s.symbol).toSet(),
            (external['symbols'] as List).toSet(),
          );
          expect(useful.last.state, 'verified');
          expect(useful.last.passed, external['total']);
          if (external['numeric'] == true) {
            expect(by('desk-numeric-review'), findsOneWidget);
            expect(useful.map((s) => s.method), ['regroup', 'regroup']);
            expect(useful.map((s) => s.passed), [1, 2]);
          }
          for (final step in trace.steps) {
            expect(replan, isNot(contains(step.symbol)));
            expect(replan, isNot(contains(step.path)));
          }
        } else if (blind) {
          expect(find.text(baseline), findsOneWidget);
          expect(find.text('复测通过 17，失败 0。'), findsOneWidget);
          final trace = t
              .widget<CodingReview>(find.byType(CodingReview))
              .report;
          expect(trace.goal, replan);
          expect(trace.steps.map((v) => v.path).toSet(), files.toSet());
          expect(trace.steps.every((v) => v.method == 'model_guard'), isTrue);
          for (final step in trace.steps) {
            expect(trace.goal, isNot(contains(step.path)));
            expect(trace.goal, isNot(contains(step.symbol)));
          }
          final useful = trace.steps.where(
            (v) => v.state == 'improved' || v.state == 'verified',
          );
          expect(useful.map((v) => v.symbol).toSet(), {
            'unified_diff',
            'context_diff',
            'get_grouped_opcodes',
          });
          expect(useful.last.passed, 17);
          expect(useful.last.state, 'verified');
        } else if (formatter) {
          expect(find.text(baseline), findsOneWidget);
          expect(find.text('复测通过 111，失败 0。'), findsOneWidget);
          final trace = t
              .widget<CodingReview>(find.byType(CodingReview))
              .report;
          expect(trace.goal, replan);
          expect(trace.steps.map((s) => s.path), files);
          expect(trace.steps.map((s) => s.symbol), [
            'to_kebab_case',
            'to_snake_case',
          ]);
          expect(trace.steps.map((s) => s.method), [
            'model_expression',
            'model_expression',
          ]);
          expect(trace.steps.map((s) => s.state), ['improved', 'verified']);
          expect(trace.steps.map((s) => s.passed), [88, 111]);
        } else if (methods) {
          expect(find.text(baseline), findsOneWidget);
          expect(find.text('复测通过 14，失败 0。'), findsOneWidget);
          final trace = t
              .widget<CodingReview>(find.byType(CodingReview))
              .report;
          expect(trace.goal, replan);
          expect(trace.steps.map((s) => s.path), files);
          expect(trace.steps.map((s) => s.symbol), ['parse', 'parse']);
          expect(trace.steps.map((s) => s.method), [
            'model_text',
            'model_text',
          ]);
          expect(trace.steps.map((s) => s.state), ['improved', 'verified']);
          expect(trace.steps.map((s) => s.passed), [13, 14]);
          expect(find.textContaining('本机模型 · 带文本处理提示'), findsNWidgets(2));
        } else if (replan != null) {
          expect(find.text('原始测试通过 17，失败 3。'), findsOneWidget);
          expect(find.text('复测通过 20，失败 0。'), findsOneWidget);
          final trace = t
              .widget<CodingReview>(find.byType(CodingReview))
              .report;
          expect(trace.goal, replan);
          final chinese = env['OA_REPLAN_LANGUAGE'] == 'zh';
          expect(trace.steps.map((s) => s.method), [
            'model',
            'model',
            'model',
            chinese ? 'model_text' : 'model_expression',
            'model_conversion',
            'model_conversion',
          ]);
          expect(trace.steps.map((s) => s.state), [
            'rejected',
            'rejected',
            'rejected',
            'improved',
            'improved',
            'verified',
          ]);
          expect(trace.steps.skip(3).map((s) => s.path), files);
          expect(trace.steps.skip(3).map((s) => s.passed), [18, 19, 20]);
          expect(find.textContaining('本机模型 · 带类型转换提示'), findsNWidgets(2));
          if (chinese) {
            expect(find.textContaining('本机模型 · 带文本处理提示'), findsOneWidget);
            debugPrint(
              'REPLAN_ZH original=true textHint=1 conversionHints=2 rules=0',
            );
          }
          debugPrint(
            chinese
                ? 'REPLAN_UI tests=17,18,19,20 calls=6 expressions=0 guided=3 rules=0'
                : 'REPLAN_UI tests=17,18,19,20 calls=6 expressions=1 guided=2 rules=0',
          );
        }
        Future<void> select({bool applied = false}) async {
          for (final f in files) {
            expect(t.widget<FilledButton>(by('desk-review')).onPressed, isNull);
            if (methods) {
              expect(find.text('查看下一份差异 · $f'), findsOneWidget);
              await click(by('desk-locate'));
              await t.pumpAndSettle();
              expect(
                by('desk-file-$f').hitTestable(at: Alignment.topCenter),
                findsOneWidget,
              );
            }
            await click(by('desk-file-$f'));
            await t.pumpAndSettle();
            if (blind || external != null) {
              final buttons = find.byWidgetPredicate(
                (widget) =>
                    widget is TextButton &&
                    widget.key is ValueKey<String> &&
                    (widget.key! as ValueKey<String>).value.startsWith(
                      'desk-source-$f-',
                    ),
              );
              expect(buttons, findsWidgets);
              final key =
                  (t.widget<TextButton>(buttons.first).key! as ValueKey<String>)
                      .value;
              final line = int.parse(key.split('-').last);
              final rows = File('$root/$f').readAsLinesSync();
              await click(buttons.first);
              await wait(by('repo-context'));
              expect(
                t.widget<SelectableText>(by('repo-context')).data,
                startsWith('$line  ${rows[line - 1]}'),
              );
              expect(by('repo-attach'), findsNothing);
              await click(
                find.descendant(
                  of: find.byType(AlertDialog),
                  matching: find.text('关闭'),
                ),
              );
              await t.pumpAndSettle();
              expect(
                t.widget<CheckboxListTile>(by('desk-accept-$f')).value,
                isFalse,
              );
            } else if (formatter) {
              final name = f == 'src/kebab.rs' ? 'AsKebabCase' : 'AsSnakeCase';
              final expected = applied ? name : 'crate::AsTitleCase';
              final rows = File('$root/$f').readAsLinesSync();
              final line =
                  rows.indexWhere(
                    (row) => row.trim() == '$expected(self).to_string()',
                  ) +
                  1;
              expect(line, greaterThan(0));
              await click(by('desk-source-$f-$line'));
              await wait(by('repo-context'));
              expect(
                t.widget<SelectableText>(by('repo-context')).data,
                startsWith('$line  ${rows[line - 1]}'),
              );
              expect(by('repo-attach'), findsNothing);
              await click(by('repo-pivot-$name'));
              await wait(by('repo-match-0'));
              expect(find.textContaining('声明线索'), findsWidgets);
              await click(by('repo-match-0'));
              await wait(by('repo-context'));
              await click(
                find.descendant(
                  of: find.byType(AlertDialog),
                  matching: find.text('关闭'),
                ),
              );
              await t.pumpAndSettle();
              expect(
                t.widget<CheckboxListTile>(by('desk-accept-$f')).value,
                isFalse,
              );
            }
            await click(by('desk-accept-$f'));
            await t.pumpAndSettle();
          }
          if (methods) {
            await click(by('desk-locate'));
            await t.pumpAndSettle();
            expect(by('desk-review').hitTestable(), findsOneWidget);
            expect(by('desk-confirm'), findsNothing);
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
          if (scheduled) {
            await wait(by('roles-approve'));
            expect(find.text('前台调度 · 请核对审阅计划或意见'), findsOneWidget);
          } else {
            await wait(by('plan-accept'));
            await click(by('roles-options'));
            await t.pumpAndSettle();
            await click(by('roles-draft'));
          }
          await wait(by('roles-approve'));
          expect(find.text('独立复测通过 3 项，测试清单一致。'), findsOneWidget);
          expect(by('plan-accept'), findsNothing);
          expect(by('roles-run'), findsNothing);
          await click(by('roles-approve'));
          await wait(by('roles-run'));
          await click(by('roles-run'));
          final pause = by('roles-pause-after');
          await t.ensureVisible(pause);
          await t.pump();
          await t.tap(pause);
          await t.pump();
          await wait(by('plan-resume'));
          await click(by('plan-resume'));
          await wait(by('plan-review'));
          await click(by('plan-review'));
          await wait(by('roles-run'));
          expect(by('roles-text-checks'), findsOneWidget);
          expect(by('roles-text-critique'), findsNothing);
          await click(by('roles-run'));
          await wait(by('roles-ack'));
          expect(by('plan-accept'), findsNothing);
          await click(by('roles-flag'));
          await wait(by('roles-attention'));
          expect(
            t.widget<OutlinedButton>(by('roles-resolve')).onPressed,
            isNull,
          );
          expect(t.widget<OutlinedButton>(by('roles-ack')).onPressed, isNull);
          await t.enterText(by('roles-note'), '人工核对空白输入和大小写测试');
          await t.pump();
          await click(by('roles-resolve'));
          await wait(by('roles-resolution'));
          expect(by('plan-accept'), findsNothing);
          for (final key in ['checks', 'critique', 'handoff']) {
            expect(by('roles-text-$key'), findsOneWidget);
            expect(t.widget<OutlinedButton>(by('roles-ack')).onPressed, isNull);
            await click(by('roles-seen-$key'));
          }
          await click(by('roles-ack'));
          await wait(by('plan-accept'));
          expect(find.text('多角色审阅 · 意见已核对'), findsOneWidget);
          debugPrint(
            'ROLE_UI conflictResolved=true explicitPlan=true stopBetweenSteps=true merged=2 verifiedSeparately=true',
          );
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
        if (replan != null) {
          for (final entry in after.entries) {
            final path = entry.key.substring(root.length + 1);
            final out = File('$base/verified/$path');
            out.parent.createSync(recursive: true);
            out.writeAsBytesSync(base64Decode(entry.value));
          }
        }
        await select(applied: true);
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
          if (scheduled) {
            debugPrint(
              'SCHEDULE_UI draftIdle=true automatic=true files=3 separateWrite=true verification=true roleGate=true restored=true',
            );
          }
          debugPrint(
            'GOAL_UI paused=true resumed=true written=3 freshSuite=3 accepted=true reverted=true deleted=true',
          );
          return;
        }
        await t.pumpWidget(const SizedBox());
        if (methods) {
          debugPrint(
            'STUDIO_REPAIR linked=true original=true baseline=true located=4 manualPair=true',
          );
          debugPrint(
            external != null
                ? 'EXTERNAL_REVIEW files=${files.length} hints=0 sourceLookups=${files.length * 2} cancelled=true approved=true rolledBack=true'
                : blind
                ? 'BLIND_REVIEW nameHints=0 files=2 functions=3 sourceLookups=4 cancelled=true applied=true rolledBack=true'
                : formatter
                ? 'FORMATTER_REVIEW cases=77,88,111 files=2 sourceLookups=4 cancelled=true applied=true rolledBack=true exported=false'
                : 'METHOD_REVIEW cases=12,13,14 files=2 cancelled=true applied=true rolledBack=true exported=false',
          );
          return;
        }
        if (replan != null) {
          debugPrint(
            'REPLAN_APPROVAL files=3 prematureWrites=0 cancelled=true applied=true rollback=true',
          );
          return;
        }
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
  if (env.containsKey('OA_GIT_BASE')) {
    testWidgets('Git comparison from project session', (t) async {
      root = '$base/tool/examples/rust';
      w = (await t.runAsync(() => grant(root, 'git-root')))!;
      final before = snapshot();
      final project = (await t.runAsync(() async {
        final id = await createStudioProject(
          handle: handle,
          title: 'Git example',
          workspace: scope(w),
        );
        return (await studioProjects(handle: handle))
            .singleWhere((p) => p.id == id);
      }))!;
      final (tap, wait) = await openLinkedProject(t, project.title);
      await wait(by('studio-input'));
      await tap(by('studio-activity'));
      await wait(find.textContaining('暂无已保存的编程目标'));
      await tap(by('activity-project-open'));
      await wait(by('desk-key'));
      expect(find.textContaining('已暂存单行需求'), findsNothing);
      expect(t.widget<TextField>(by('desk-key')).controller!.text, isEmpty);
      final code = (await t.runAsync(() => start(1, model: false)))!;
      await t.enterText(by('desk-key'), code);
      await tap(by('desk-pair'));
      await wait(by('desk-check'));

      await tap(by('desk-git'));
      await wait(by('git-summary'));
      final summary = t.widget<Text>(by('git-summary')).data!;
      expect(summary, contains(env['OA_GIT_BASE']!.substring(0, 12)));
      expect(summary, endsWith('差异 2'));
      expect(by('git-file-src/local.rs'), findsOneWidget);
      expect(by('desk-review'), findsNothing);
      await tap(by('git-file-src/sum.rs'));
      await tap(by('git-source-src/sum.rs-1'));
      await wait(by('repo-context'));
      expect(
        t.widget<SelectableText>(by('repo-context')).data,
        contains('a + b'),
      );
      expect(by('repo-attach'), findsNothing);
      Future<void> dismiss() async {
        await tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('关闭'),
          ),
        );
        await t.pumpAndSettle();
      }

      await dismiss();
      expect(snapshot(), before);
      final source = File('$root/src/sum.rs');
      final original = source.readAsStringSync();
      source.writeAsStringSync('$original// unrelated update\n');
      await tap(by('git-source-src/sum.rs-1'));
      await wait(find.text('授权或差异行已变化。请重新检查源码和候选。'));
      expect(by('repo-context'), findsNothing);
      await dismiss();
      source.writeAsStringSync(original);
      await t.runAsync(
        () => revokeWorkspace(
          handle: handle,
          workspaceId: w.workspaceId,
          expectedVersion: w.permissionVersion,
        ),
      );
      await t.pump(const Duration(seconds: 2));
      await wait(by('desk-key'));
      expect(by('git-summary'), findsNothing);
      expect(by('desk-review'), findsNothing);
      await t.pumpWidget(const SizedBox());
      expect(snapshot(), before);
      debugPrint(
        'DESK_GIT head=true changed=2 source=true staleRejected=true revoked=true unchanged=true',
      );
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
  if (env['OA_QUESTION_MODEL'] == '1') {
    testWidgets('completed question becomes a local project draft', (t) async {
      root = '$base/tool/examples/rust';
      w = (await t.runAsync(() => grant(root, 'question-root')))!;
      final before = snapshot();
      const title = '已回答的问题';
      const requirement = '请修复行数输入带首尾空格时的解析错误。';
      final id = (await t.runAsync(
        () => createStudioProject(
          handle: handle,
          title: title,
          workspace: scope(w),
        ),
      ))!;
      final state = GlobalKey<StudioPanelState>();
      t.view.physicalSize = const Size(1280, 960);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StudioPanel(
              key: state,
              gateway: _QuestionGateway(handle, local),
              workspaces: [w],
            ),
          ),
        ),
      );
      final c = state.currentState!.c;
      Future<void> until(bool Function() ready) async {
        final timeout = DateTime.now().add(const Duration(seconds: 75));
        while (!ready()) {
          if (DateTime.now().isAfter(timeout)) {
            fail('No completed answer: ${c.notice}');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await t.pump(const Duration(milliseconds: 80));
        }
      }

      await until(
        () => !c.busy && c.project != null && state.currentState!.canSend,
      );
      await t.runAsync(() => c.choose(id));
      await t.pumpAndSettle();
      await t.enterText(by('studio-input'), requirement);
      await t.pump();
      expect(t.widget<IconButton>(by('studio-send')).onPressed, isNotNull);
      await t.tap(by('studio-send'));
      await until(() => !c.busy && c.room?.turns.length == 1);
      final session = c.room!.head.id;
      expect(c.room!.turns.single.question, requirement);
      await t.pumpWidget(const SizedBox());
      final (tap, wait) = await openLinkedProject(t, title);
      await tap(by('studio-row-$session'));
      expect(t.widget<TextField>(by('studio-input')).controller!.text, isEmpty);
      await tap(by('studio-activity'));
      await tap(find.text('用上次问题编程'));
      await tap(by('activity-stage-requirement'));
      await wait(by('desk-key'));
      expect(find.textContaining('已暂存单行需求'), findsOneWidget);
      final secret = (await t.runAsync(() => start(1)))!;
      await t.enterText(by('desk-key'), secret);
      await tap(by('desk-pair'));
      await wait(by('desk-goal'));
      expect(
        t.widget<TextField>(by('desk-goal')).controller!.text,
        requirement,
      );
      expect(by('desk-phase'), findsNothing);
      final history = (await t.runAsync(() async {
        final sessions = await studioSessions(
          handle: handle,
          projectId: id,
          query: '',
          archived: false,
        );
        return openStudioSession(handle: handle, id: sessions.single.id);
      }))!;
      expect(history.turns.single.question, requirement);
      expect(history.turns.single.answer.trim(), isNotEmpty);
      expect(history.draft, isEmpty);
      expect(snapshot(), before);
      await t.pumpWidget(const SizedBox());
      debugPrint(
        'QUESTION_HANDOFF completed=1 original=true paired=true filesUnchanged=true',
      );
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  Future<void> composerCase(
    WidgetTester t, {
    required bool returnFromTerminal,
  }) async {
    root = '$base/tool/examples/rust';
    w = (await t.runAsync(() => grant(root, 'input-root')))!;
    final before = snapshot();
    final project = (await t.runAsync(() async {
      final id = await createStudioProject(
        handle: handle,
        title: returnFromTerminal ? 'Terminal example' : 'Input example',
        workspace: scope(w),
      );
      return (await studioProjects(handle: handle))
          .singleWhere((p) => p.id == id);
    }))!;
    const text = 'Trim surrounding spaces in the Rust label.';
    final (tap, wait) = await openLinkedProject(t, project.title);
    await wait(by('studio-input'));
    await t.enterText(by('studio-input'), text);
    await t.pump();
    await tap(by('studio-activity'));
    await tap(find.text('核对编程需求'));
    await tap(by('activity-stage-requirement'));
    await wait(by('desk-key'));
    expect(find.textContaining('已暂存单行需求'), findsOneWidget);
    expect(t.widget<TextField>(by('desk-key')).controller!.text, isEmpty);
    if (returnFromTerminal) {
      await t.enterText(by('desk-key'), 'discard-me');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      expect(find.textContaining('已暂存单行需求'), findsNothing);
      expect(by('desk-restore-input'), findsNothing);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await wait(by('desk-key'));
      expect(t.widget<TextField>(by('desk-key')).controller!.text, isEmpty);
      expect(find.textContaining('已暂存单行需求'), findsNothing);
      await tap(by('desk-restore-input'));
      await wait(find.textContaining('已暂存单行需求'));
      expect(by('desk-phase'), findsNothing);
    }
    final code = (await t.runAsync(() => start(1)))!;
    await t.enterText(by('desk-key'), code);
    await tap(by('desk-pair'));
    await wait(by('desk-goal'));
    expect(t.widget<TextField>(by('desk-goal')).controller!.text, text);
    expect(by('desk-phase'), findsNothing);
    await t.runAsync(() async {
      // Saving the first draft creates a session and advances the project.
      Future<ProjectActivityView?> check(String revision) =>
          inspectProjectActivity(
            handle: handle,
            project: project.id,
            revision: revision,
            scope: scope(w),
          );
      final current = (await studioProjects(handle: handle))
          .singleWhere((row) => row.id == project.id);
      expect(current.revision, isNot(project.revision));
      await denied(check(project.revision), 'PROJECT_GOAL_CHANGED');
      expect(await check(current.revision), isNull);
    });
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    expect(
      find.byKey(const ValueKey('desk-goal'), skipOffstage: false),
      findsNothing,
    );
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tap(find.text('返回会话'));
    await wait(by('studio-input'));
    expect(
      t
          .widget<TextField>(
            find.byKey(const ValueKey('studio-input'), skipOffstage: false),
          )
          .controller!
          .text,
      text,
    );
    await t.pumpWidget(const SizedBox());
    expect(snapshot(), before);
    debugPrint(
      'PROJECT_INPUT returned=$returnFromTerminal manualPair=true exact=true original=true idle=true unchanged=true backgroundCleared=true',
    );
  }

  testWidgets(
    'explicit studio input becomes an idle coding draft',
    (t) => composerCase(t, returnFromTerminal: false),
    timeout: const Timeout(Duration(minutes: 2)),
  );
  testWidgets(
    'Terminal handoff rechecks a saved draft before connecting',
    (t) => composerCase(t, returnFromTerminal: true),
    timeout: const Timeout(Duration(minutes: 2)),
  );

  testWidgets('workbench reads a detached project goal without dispatch', (
    t,
  ) async {
    root = '$base/tool/examples/rust';
    w = (await t.runAsync(() => grant(root, 'activity-root')))!;
    final before = snapshot();
    final project = (await t.runAsync(() async {
      final id = await createStudioProject(
        handle: handle,
        title: 'Activity example',
        workspace: scope(w),
      );
      return (await studioProjects(handle: handle))
          .singleWhere((p) => p.id == id);
    }))!;
    Future<ProjectActivityView?> inspect({String? revision}) =>
        inspectProjectActivity(
          handle: handle,
          project: project.id,
          revision: revision ?? project.revision,
          scope: scope(w),
        );
    final expected = await t.runAsync(() async {
      expect(await inspect(), isNull);
      final d = await pair(await start(1));
      final checked = await call(d, 'check');
      expect(checked.failed, 2);
      final g = (await manage(
        d,
        'create',
        task: 'Private example objective',
        checked: checked.fingerprint,
        limit: 4,
      ))!;
      Future<ProjectGoalView> schedule(ProjectGoalView goal, String action) =>
          configureProjectSchedule(
            handle: handle,
            command: ProjectScheduleCommand(
              scope: scope(w),
              session: d.id,
              revision: goal.revision,
              action: action,
              delaySeconds: action == 'draft' ? 600 : 0,
              includeReview: false,
              requireLinux: false,
              confirmation: goal.schedule?.confirmation ?? '',
            ),
          );
      final armed = await schedule(await schedule(g, 'draft'), 'enable');
      expect((await inspect())!.scheduleState, 'waiting');
      expect(armed.taskId, g.taskId);
      final linked = await manage(
        d,
        'load',
        rev: armed.revision,
        expectedTaskId: g.taskId,
      );
      expect(linked!.taskId, armed.taskId);
      await denied(
        manage(d, 'load', rev: g.revision, expectedTaskId: g.taskId),
        'PROJECT_GOAL_CHANGED',
      );
      await denied(
        manage(d, 'load', rev: armed.revision, expectedTaskId: 'other'),
        'PROJECT_GOAL_CHANGED',
      );
      await close(d);
      final saved = (await inspect())!;
      expect(saved.taskId, armed.taskId);
      expect(saved.revision, armed.revision);
      expect(saved.scheduleState, 'detached');
      expect(saved.used, 0);
      await denied(inspect(revision: 'obsolete'), 'PROJECT_GOAL_CHANGED');
      return saved;
    });
    expect(expected, isNotNull);
    final (tap, wait) = await openLinkedProject(t, project.title);
    await tap(by('studio-activity'));
    await wait(by('project-activity-stage'));
    expect(
      find.textContaining(expected!.taskId.split('-').first),
      findsOneWidget,
    );
    expect(find.text('等待生成候选'), findsOneWidget);
    expect(find.text('模型调用 0 / 4 次'), findsOneWidget);
    expect(find.textContaining('重新配对后需再次确认'), findsOneWidget);
    expect(find.textContaining('Private example objective'), findsNothing);
    await tap(by('activity-project-open'));
    await wait(by('desk-key'));
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    expect(find.textContaining(expected.taskId.split('-').first), findsNothing);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await wait(by('desk-key'));
    expect(find.text(root), findsOneWidget);
    expect(t.widget<TextField>(by('desk-key')).controller!.text, isEmpty);
    expect(
      find.textContaining(expected.taskId.split('-').first),
      findsOneWidget,
    );
    final secret = (await t.runAsync(() => start(1)))!;
    await t.enterText(by('desk-key'), secret);
    await tap(by('desk-pair'));
    await wait(by('plan-task-id'));
    expect(
      t.widget<SelectableText>(by('plan-task-id')).data,
      contains(expected.taskId.split('-').first),
    );
    await t.runAsync(() async {
      expect(await inspect(), expected);
      await revokeWorkspace(
        handle: handle,
        workspaceId: w.workspaceId,
        expectedVersion: w.permissionVersion,
      );
      await denied(inspect());
    });
    await t.pumpWidget(const SizedBox());
    expect(snapshot(), before);
    debugPrint(
      'PROJECT_ACTIVITY active=waiting closed=detached opened=manual calls=0 unchanged=true staleDenied=true revoked=true',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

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
  test('preflight failure and recovery keep the goal budget and require new consent', () async {
    root = '$base/tool/compile/dart';
    w = await grant(root, 'recovery-source');
    final ed = await edit('recovery-edit');
    final before = snapshot();
    var d = await pair(await start(9, corrupt: true));
    Future<ProjectGoalView> load() async => (await manage(d, 'load'))!;
    Future<ProjectGoalView> dismiss(ProjectGoalView g, String issue) =>
        acknowledgeProjectIssue(
          handle: handle,
          scope: scope(w),
          session: d.id,
          revision: g.revision,
          issue: issue,
        );
    final initial = await call(d, 'check');
    final g = (await manage(
      d,
      'create',
      checked: initial.fingerprint,
      limit: 12,
    ))!;
    await denied(
      call(d, 'generate', revision: g.revision),
      'DESK_MODEL_ARTIFACT',
    );
    final stopped = await load();
    expect(stopped.stage, 'model_failed');
    expect(stopped.pending, isNull);
    expect(stopped.used, 0);
    expect(stopped.modelIssue!.calls, 0);
    expect(stopped.modelIssue!.code, 'DESK_MODEL_ARTIFACT');
    expect(stopped.modelIssue!.checks, 0);
    expect(stopped.modelIssue!.role, isFalse);
    expect(snapshot(), before);
    await denied(call(d, 'generate', revision: stopped.revision));
    await close(d);
    d = await pair(await start(9));
    final fresh = await load();
    expect(fresh.modelIssue, stopped.modelIssue);
    await denied(dismiss(fresh, 'stale'));
    final ready = await dismiss(fresh, fresh.modelIssue!.id);
    expect(ready.modelIssue, isNull);
    expect(ready.used, 0);
    expect(ready.stage, 'ready');
    await denied(dismiss(fresh, fresh.modelIssue!.id));
    expect(snapshot(), before);
    final draft = await call(d, 'generate', revision: ready.revision);
    expect(draft.phase, 'proposed');
    final approval = await load();
    final applied = await call(
      d,
      'apply',
      revision: approval.revision,
      hash: draft.fingerprint,
      token: ed.sessionToken,
    );
    expect(applied.phase, 'applied');
    await call(d, 'verify', revision: (await load()).revision);
    final changed = snapshot();
    await close(d);
    d = await pair(await start(9, corrupt: true));
    final report = await call(d, 'review', revision: (await load()).revision);
    var plan = (await manage(
      d,
      'role_draft',
      rev: (await load()).revision,
      checked: report.fingerprint,
    ))!;
    plan = (await manage(
      d,
      'role_approve',
      rev: plan.revision,
      checked: plan.assessment!.confirmation,
    ))!;
    Future<ProjectGoalView> run(ProjectGoalView p) => advanceProjectReview(
      handle: handle,
      scope: scope(w),
      session: d.id,
      revision: p.revision,
      confirmation: p.assessment!.confirmation,
    );
    await denied(run(plan), 'DESK_MODEL_ARTIFACT');
    final paused = await load();
    expect(paused.modelIssue!.role, isTrue);
    expect(paused.modelIssue!.calls, 0);
    expect(paused.used, plan.used);
    expect(paused.assessment!.spent, 0);
    expect(paused.assessment!.steps.first.attempts, 0);
    await denied(run(paused));
    expect(snapshot(), changed);
    await close(d);
    d = await pair(await start(9));
    final loaded = await load();
    final next = await dismiss(loaded, loaded.modelIssue!.id);
    final review = await call(d, 'review', revision: next.revision);
    final accepted = await run(await load());
    expect(accepted.used, plan.used + 1);
    expect(accepted.assessment!.steps.first.state, 'passed');
    expect(snapshot(), changed);
    final undo = await call(
      d,
      'rollback',
      revision: accepted.revision,
      token: ed.sessionToken,
      hash: review.fingerprint,
    );
    expect(undo.phase, 'reverted');
    expect(snapshot(), before);
    await manage(d, 'delete', rev: (await load()).revision);
    await close(d);
    debugPrint(
      'MODEL_RECOVERY corruptDenied=true preflightCalls=0 restored=true roleReservationReleased=true noReplay=true rollback=true',
    );
  }, timeout: const Timeout(Duration(minutes: 5)));
  testWidgets('model incident survives re-pair without replaying the task', (
    t,
  ) async {
    root = '$base/tool/compile/dart';
    w = (await t.runAsync(() => grant(root, 'incident-view')))!;
    final original = snapshot();
    final secret = (await t.runAsync(() async {
      final broken = await pair(await start(9, corrupt: true));
      final checked = await call(broken, 'check');
      final g = (await manage(broken, 'create', checked: checked.fingerprint))!;
      await denied(
        call(broken, 'generate', revision: g.revision),
        'DESK_MODEL_ARTIFACT',
      );
      await close(broken);
      return start(9);
    }))!;
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(540, 880);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    Finder by(String key) => find.byKey(ValueKey(key));
    Future<void> wait(Finder f) async {
      final end = DateTime.now().add(const Duration(seconds: 15));
      while (f.evaluate().isEmpty) {
        if (DateTime.now().isAfter(end)) {
          fail('missing $f');
        }
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await t.pump(const Duration(milliseconds: 80));
      }
    }

    Future<void> tap(String key) async {
      await wait(by(key));
      await t.ensureVisible(by(key));
      await t.pumpAndSettle();
      await t.tap(by(key));
      await t.pump();
    }

    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProjectReportPanel(
              gateway: ChatGateway(handle),
              workspaces: [w],
              initialWorkspace: w,
            ),
          ),
        ),
      ),
    );
    await t.enterText(by('desk-key'), secret);
    await tap('desk-pair');
    await wait(by('goal-model-issue'));
    expect(by('plan-generate'), findsNothing);
    expect(find.textContaining('本次已用或保留 0 次额度'), findsOneWidget);
    expect(find.textContaining('未通过校验'), findsOneWidget);
    expect(find.textContaining('bad.gguf'), findsNothing);
    await tap('plan-issue_ack');
    await wait(by('plan-generate'));
    expect(by('goal-model-issue'), findsNothing);
    expect(find.textContaining('模型调用 0 / 6'), findsOneWidget);
    await tap('plan-remove');
    await tap('plan-delete');
    await wait(by('desk-code'));
    await t.pumpWidget(const SizedBox());
    expect(snapshot(), original);
    debugPrint(
      'MODEL_ISSUE_UI restored=true explicitAck=true spent=0 pathsHidden=true unchanged=true',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
  if (env['OA_SCHEDULE_PHASE'] case final phase?) {
    test('Durable project schedule across paired processes', () async {
      root = '$base/tool/application';
      w = await grant(root, 'schedule-$phase');
      final d = await pair(await start(10, model: phase != 'approve'));
      final marker = File('$base/schedule.json');
      const task =
          'cap_minutes should cap the number of minutes at u16::MAX instead of wrapping. Keep smaller numbers unchanged.';
      Future<ProjectGoalView> load() async => (await manage(d, 'load'))!;
      Future<ProjectGoalView> configure(
        ProjectGoalView g,
        String action, {
        int delay = 0,
        String? proof,
      }) => configureProjectSchedule(
        handle: handle,
        command: ProjectScheduleCommand(
          scope: scope(w),
          session: d.id,
          revision: g.revision,
          action: action,
          delaySeconds: delay,
          includeReview: true,
          requireLinux: false,
          confirmation: proof ?? g.schedule?.confirmation ?? '',
        ),
      );
      Future<ProjectReportView> advance(
        ProjectGoalView g, {
        String? token,
        String? proof,
      }) => call(
        d,
        'scheduled',
        revision: g.revision,
        token: token,
        hash: proof ?? g.schedule!.confirmation,
      );
      Future<ProjectGoalView> change(ProjectGoalView g, String action) async =>
          (await manage(
            d,
            action,
            rev: g.revision,
            checked: g.assessment?.confirmation ?? '',
          ))!;
      Future<ProjectGoalView> begin(int limit) async {
        final baseline = await call(d, 'check');
        expect(baseline.passed, 4);
        expect(baseline.failed, 1);
        return (await manage(
          d,
          'create',
          task: task,
          checked: baseline.fingerprint,
          limit: limit,
        ))!;
      }

      try {
        if (phase == 'draft') {
          final before = snapshot();
          final startGoal = await begin(5);
          final planned = await configure(startGoal, 'draft', delay: 300);
          expect(planned.schedule!.codingLimit, 2);
          await denied(advance(planned), 'PROJECT_SCHEDULE_NOT_DUE');
          await denied(configure(planned, 'enable', proof: 'different'));
          final armed = await configure(planned, 'enable');
          expect(armed.schedule!.state, 'waiting');
          await denied(advance(armed), 'PROJECT_SCHEDULE_NOT_DUE');
          await denied(
            call(d, 'generate', revision: armed.revision),
            'PROJECT_SCHEDULE_REQUIRED',
          );
          final paused = await change(armed, 'pause');
          expect(paused.schedule!.state, 'paused');
          final resumed = await change(paused, 'resume');
          expect(resumed.schedule!.state, 'draft');
          await denied(
            configure(resumed, 'enable', proof: armed.schedule!.confirmation),
          );
          final manual = await configure(resumed, 'cancel');
          expect(manual.schedule, isNull);
          final next = await configure(manual, 'draft', delay: 1);
          final waiting = await configure(next, 'enable');
          expect(waiting.used, 0);
          expect(snapshot(), before);
          marker.writeAsStringSync(
            jsonEncode({
              'before': before,
              'proof': waiting.schedule!.confirmation,
              'rev': waiting.revision,
            }),
          );
          debugPrint(
            'SCHEDULE_DRAFT earlyDenied=true paused=true manualBlocked=true cancelled=true used=0',
          );
          return;
        }
        final saved = jsonDecode(marker.readAsStringSync());
        if (phase == 'interrupt') {
          final draft = await configure(await begin(5), 'draft');
          final enabled = await configure(draft, 'enable');
          final waiting = denied(advance(enabled));
          final deadline = DateTime.now().add(const Duration(seconds: 12));
          while ((await load()).pending == null) {
            if (DateTime.now().isAfter(deadline)) fail('no scheduled claim');
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          await close(d);
          await waiting.timeout(const Duration(seconds: 20));
          expect(snapshot(), saved['before']);
          debugPrint('SCHEDULE_INTERRUPT claimed=true unchanged=true');
          return;
        }
        if (phase == 'revoke') {
          final pending = await load();
          expect(pending.pending, 'generate');
          expect(pending.schedule!.state, 'pending');
          await denied(advance(pending), 'PROJECT_SCHEDULE_NOT_DUE');
          await denied(configure(pending, 'enable'));
          expect((await load()).used, pending.used);
          await revokeWorkspace(
            handle: handle,
            workspaceId: w.workspaceId,
            expectedVersion: w.permissionVersion,
          );
          await denied(advance(pending));
          await denied(manage(d, 'load'));
          w = await grant(root, 'replacement-schedule');
          final next = await pair(await start(10, model: false));
          expect(await manage(next, 'load'), isNull);
          await close(next);
          expect(snapshot(), saved['before']);
          debugPrint(
            'SCHEDULE_REVOKE noReplay=true revoked=true newGrantEmpty=true',
          );
          return;
        }
        var g = await load();
        if (phase == 'generate') {
          expect(g.revision, saved['rev']);
          expect(g.schedule!.state, 'detached');
          await denied(advance(g), 'PROJECT_SCHEDULE_NOT_DUE');
          await denied(configure(g, 'enable', proof: saved['proof']));
          g = await configure(g, 'enable');
          expect(g.schedule!.next, 'generate');
          await denied(
            advance(g, token: (await edit('unrelated')).sessionToken),
          );
          await denied(advance(g, proof: 'tampered'));
          final first = advance(g);
          final second = denied(advance(g));
          final proposed = await first;
          await second;
          expect(proposed.phase, 'proposed');
          await denied(advance(g));
          g = await load();
          expect(g.schedule!.state, 'approval');
          expect(g.used, 2);
          await denied(advance(g), 'PROJECT_SCHEDULE_NOT_DUE');
          await denied(
            call(d, 'apply', revision: g.revision, hash: proposed.fingerprint),
          );
          expect(snapshot(), saved['before']);
          debugPrint(
            'SCHEDULE_GENERATE oneWinner=true oldPairDenied=true writeDenied=true calls=2 original=true',
          );
          return;
        }
        if (phase == 'approve') {
          expect(g.stage, 'review');
          final report = await call(d, 'review', revision: g.revision);
          g = await load();
          expect(report.phase, 'proposed');
          expect(g.used, 2);
          final editor = await edit('schedule-approve');
          await denied(
            call(
              d,
              'apply',
              revision: g.revision,
              hash: 'wrong',
              token: editor.sessionToken,
            ),
          );
          expect(snapshot(), saved['before']);
          final written = await call(
            d,
            'apply',
            revision: g.revision,
            hash: report.fingerprint,
            token: editor.sessionToken,
          );
          expect(written.phase, 'applied');
          g = await load();
          expect(g.schedule!.state, 'detached');
          await denied(advance(g), 'PROJECT_SCHEDULE_NOT_DUE');
          g = await configure(g, 'enable');
          expect(g.schedule!.next, 'verify');
          final fresh = await advance(g);
          expect(fresh.passed, 5);
          expect(fresh.failed, 0);
          await denied(advance(g));
          g = await load();
          expect(g.schedule!.next, 'review');
          await denied(change(g, 'accept'), 'PROJECT_REVIEW_REQUIRED');
          expect((await advance(g)).phase, 'applied');
          g = await load();
          expect(g.assessment!.state, 'draft');
          expect(g.schedule!.state, 'roles');
          expect(g.used, 2);
          expect(g.assessment!.steps.every((s) => s.output == null), isTrue);
          debugPrint(
            'SCHEDULE_APPROVE independent=true fresh=5 reviewedSeparately=true roleCalls=0',
          );
          return;
        }
        if (phase == 'finish') {
          expect(g.assessment!.state, 'locked');
          final report = await call(d, 'review', revision: g.revision);
          g = await load();
          expect(g.assessment!.state, 'draft');
          g = await change(g, 'role_approve');
          for (var i = 0; i < 3; i++) {
            final fresh = await advanceProjectReview(
              handle: handle,
              scope: scope(w),
              session: d.id,
              revision: g.revision,
              confirmation: g.assessment!.confirmation,
            );
            expect(fresh.used, g.used + 1);
            g = fresh;
          }
          expect(g.assessment!.state, 'review');
          expect(g.assessment!.steps.last.inputs, hasLength(2));
          expect(g.used, g.budget);
          await denied(change(g, 'accept'));
          g = await change(g, 'role_ack');
          g = await change(g, 'accept');
          expect(g.stage, 'accepted');
          final undo = await call(
            d,
            'rollback',
            revision: g.revision,
            hash: report.fingerprint,
            token: (await edit('undo')).sessionToken,
          );
          expect(undo.phase, 'reverted');
          expect(snapshot(), saved['before']);
          await manage(d, 'delete', rev: (await load()).revision);
          debugPrint(
            'SCHEDULE_FINISH shared=5 coding=2 roles=3 merged=2 accepted=true restored=true',
          );
          return;
        }
        fail('Unexpected schedule stage');
      } finally {
        await close(d);
      }
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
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
            limit: env['OA_REVIEW_SETUP'] == '1' ? 12 : 6,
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
  if (env['OA_ROLE_PHASE'] case final phase?) {
    test('Goal role checks with independent clients', () async {
      root = '$base/tool/create/rust';
      w = await grant(root, 'role-$phase');
      final d = await pair(await start(7));
      Future<ProjectGoalView> load() async => (await manage(d, 'load'))!;
      Future<ProjectGoalView> control(
        ProjectGoalView p,
        String op, {
        String? proof,
      }) async => (await manage(
        d,
        op,
        rev: p.revision,
        checked: proof ?? p.assessment?.confirmation ?? '',
      ))!;
      Future<ProjectGoalView> step(ProjectGoalView p) => advanceProjectReview(
        handle: handle,
        scope: scope(w),
        session: d.id,
        revision: p.revision,
        confirmation: p.assessment!.confirmation,
      );
      final state = File('$base/test-state.json');
      final saved = jsonDecode(state.readAsStringSync());
      final before = snapshot();
      try {
        var g = await load();
        final used = saved['used'] as int;
        final original = saved['before'];
        final path = File('$root/tests/behavior.rs');
        final tests = path.readAsBytesSync();
        if (phase == 'start') {
          expect(g.stage, 'verify');
          expect(g.used, used);
          await call(d, 'verify', revision: g.revision);
          g = await load();
        } else {
          expect(g.assessment!.state, 'locked');
          expect(g.assessment!.steps.every((r) => r.output == null), isTrue);
          expect(g.assessment!.confirmation, isEmpty);
          if (g.paused) {
            g = await control(g, 'resume');
          }
        }
        final review = await call(d, 'review', revision: g.revision);
        g = await load();
        if (phase == 'start') {
          await denied(control(g, 'role_draft', proof: '00'));
          g = await control(g, 'role_draft', proof: review.fingerprint);
          expect(g.assessment!.state, 'draft');
          expect(g.assessment!.steps.last.inputs, ['checks', 'critique']);
          await denied(step(g));
          await denied(control(g, 'role_approve', proof: 'bad'));
          await denied(control(g, 'accept'), 'PROJECT_REVIEW_REQUIRED');
          final active = await control(g, 'role_approve');
          path.writeAsBytesSync([...tests, 10]);
          try {
            await denied(step(active), 'PROJECT_CHANGED');
          } finally {
            path.writeAsBytesSync(tests);
          }
          expect((await load()).used, used);
          final results = await Future.wait<Object>([
            for (int i = 0; i < 2; i++)
              step(active).then<Object>((v) => v).catchError((Object e) => e),
          ]);
          expect(
            results.whereType<BridgeError>(),
            hasLength(1),
            reason: results
                .whereType<BridgeError>()
                .map((e) => e.code)
                .join(','),
          );
          g = results.whereType<ProjectGoalView>().single;
          expect(g.used, used + 1);
          expect(g.assessment!.steps.map((s) => s.state), [
            'passed',
            'ready',
            'waiting',
          ]);
          expect(g.assessment!.steps.first.output, isNotEmpty);
          await denied(step(active));
          final paused = await control(g, 'pause');
          await denied(step(paused));
          expect(paused.paused, isTrue);
          expect(await listMissions(handle: handle), isEmpty);
          saved['seal'] = g.assessment!.evidence;
          saved['first'] = g.assessment!.steps.first.output;
          state.writeAsStringSync(jsonEncode(saved));
          debugPrint(
            'ROLE_START distinctClaims=1 staleDenied=true driftDenied=true paused=true private=true',
          );
        } else if (phase == 'interrupt' || phase == 'revoke') {
          expect(g.assessment!.evidence, saved['seal']);
          expect(g.assessment!.steps.first.output, saved['first']);
          expect(g.used, used + 1);
          final pending = denied(step(g));
          final end = DateTime.now().add(const Duration(seconds: 5));
          while ((await load()).used == used + 1) {
            if (DateTime.now().isAfter(end)) {
              fail('missing persistent role claim');
            }
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          if (phase == 'revoke') {
            await revokeWorkspace(
              handle: handle,
              workspaceId: w.workspaceId,
              expectedVersion: w.permissionVersion,
            );
          } else {
            await close(d);
          }
          await pending.timeout(const Duration(seconds: 15));
          await children.last.exitCode.timeout(const Duration(seconds: 18));
          if (phase == 'revoke') {
            await denied(load());
            w = await grant(root, 'after-roles-revoked');
            final next = await pair(await start(7, model: false));
            try {
              expect(await manage(next, 'load'), isNull);
              await denied(call(next, 'review'));
              expect(await listMissions(handle: handle), isEmpty);
              expect(snapshot(), before);
            } finally {
              await close(next);
            }
            debugPrint(
              'ROLE_REVOKED inFlight=true lateDenied=true regrantHidden=true sourceUnchanged=true',
            );
          } else {
            debugPrint('ROLE_INTERRUPT afterClaim=true disconnected=true');
          }
        } else if (phase == 'finish') {
          expect(g.assessment!.evidence, saved['seal']);
          expect(g.used, used + 2);
          expect(g.assessment!.state, 'uncertain');
          expect(g.assessment!.steps.last.state, 'blocked');
          await denied(step(g));
          await denied(control(g, 'accept'));
          await denied(control(g, 'role_retry', proof: 'invalid'));
          expect((await load()).used, used + 2);
          g = await control(g, 'role_retry');
          g = await step(g);
          expect(g.assessment!.steps.map((s) => s.state), [
            'passed',
            'passed',
            'ready',
          ]);
          expect(g.assessment!.steps[1].attempts, 2);
          g = await step(g);
          final a = g.assessment!;
          expect(a.steps.map((s) => s.slot), ['checks', 'critique', 'handoff']);
          expect(a.state, 'review');
          expect(
            a.steps.every((s) => s.output?.trim().isNotEmpty == true),
            isTrue,
          );
          expect(a.steps.last.output, contains('Check'));
          expect(a.spent, greaterThanOrEqualTo(256));
          expect(g.used, used + 4);
          expect(g.used, lessThanOrEqualTo(g.budget));
          await denied(control(g, 'accept'), 'PROJECT_REVIEW_REQUIRED');
          await denied(control(g, 'role_ack', proof: 'invalid'));
          path.writeAsBytesSync([...tests, 10]);
          try {
            await denied(load(), 'PROJECT_CHANGED');
            await denied(control(g, 'role_ack'), 'PROJECT_CHANGED');
          } finally {
            path.writeAsBytesSync(tests);
          }
          Future<ProjectGoalView> dispute(ProjectGoalView x, [String? note]) =>
              recordReviewConflict(
                handle: handle,
                scope: scope(w),
                session: d.id,
                revision: x.revision,
                confirmation: x.assessment!.confirmation,
                resolution: note,
              );
          await denied(dispute(g, 'unrequested'));
          final flagged = await dispute(g);
          expect(flagged.assessment!.attention, isTrue);
          await denied(control(flagged, 'role_ack'), 'PROJECT_REVIEW_DISPUTED');
          await denied(dispute(flagged, ' '));
          await denied(dispute(g, 'stale'));
          g = await dispute(flagged, 'Checked empty input and Unicode.');
          expect(g.assessment!.attention, isFalse);
          expect(
            (await load()).assessment!.resolution,
            'Checked empty input and Unicode.',
          );
          expect(g.used, used + 4);
          await denied(control(g, 'role_ack', proof: a.confirmation));
          g = await control(g, 'role_ack');
          expect(g.stage, 'verified');
          expect(g.assessment!.state, 'accepted');
          g = await control(g, 'accept');
          expect(g.stage, 'accepted');
          expect(await listMissions(handle: handle), isEmpty);
          expect(snapshot(), before);
          final ed = await edit('review-edit');
          final add = await authorizeCreationAccess(
            handle: handle,
            workspaceId: w.workspaceId,
            requestId: 'review-add',
            selectedDirectory: root,
          );
          await call(
            d,
            'rollback',
            hash: review.fingerprint,
            revision: g.revision,
            token: ed.sessionToken,
            add: add.sessionToken,
          );
          g = await load();
          expect(g.assessment, isNull);
          expect(snapshot(), original);
          await manage(d, 'delete', rev: g.revision);
          expect(await manage(d, 'load'), isNull);
          debugPrint(
            'ROLE_FINISH disputeBlocked=true replays=0 chargedAttempts=4 merged=true ackSeparate=true rollback=true deleted=true',
          );
        } else {
          fail('unexpected phase');
        }
        if (phase != 'finish') {
          expect(snapshot(), before);
        }
      } finally {
        await close(d);
      }
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
}
