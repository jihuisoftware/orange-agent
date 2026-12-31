// Driven only by scripts/check-script-projects.py --desktop --coupled --chain --panel.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/project_report_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['OA_LANGUAGE_ROOT']!;
  final dir = '$root/python';
  late WorkspaceView w;
  late EditingAccessView edit;
  late StudioProject project;
  late StudioSession chat;
  late StudioToolScope origin;
  late String handle, secret, attempt;
  late Process tool;
  const files = {
    'src/pricing.py': ('units + cents', 'units * cents'),
    'src/limit.py': ('max(value, 250)', 'min(value, 250)'),
    'src/floor.py': ('min(amount, 0)', 'max(amount, 0)'),
  };
  Map<String, String> read() => {
    for (final key in files.keys) key: File('$dir/$key').readAsStringSync(),
  };
  Future<void> launchTool() async {
    tool = await Process.start(
      env['OA_LANGUAGE_RUNNER']!,
      ['desk', dir],
      workingDirectory: root,
      includeParentEnvironment: false,
      environment: {
        'HOME': (Directory('$root/agent')..createSync()).path,
        'PATH': '/usr/bin:/bin',
        'ORANGE_PYTHON': env['ORANGE_PYTHON']!,
      },
    );
    final ticket = Completer<String>();
    tool.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((
      line,
    ) {
      if (line.startsWith('OA1-') && !ticket.isCompleted) ticket.complete(line);
    });
    tool.stderr.drain<void>();
    await tool.stdin.close();
    secret = await ticket.future.timeout(const Duration(seconds: 12));
  }

  setUpAll(() async {
    expect(root, matches(RegExp(r'^/private/tmp/oa-languages-[a-z0-9_]+$')));
    expect(Directory(dir).resolveSymbolicLinksSync(), dir);
    expect(env['OA_LANGUAGE_CHAIN'], '1');
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['OA_LANGUAGE_BRIDGE']!),
    );
    handle = (await initializeHost(applicationDataDirectory: '$root/client'))
        .handle;
    w = await authorizeWorkspace(
      handle: handle,
      requestId: 'read-python',
      selectedDirectory: dir,
    );
    final id = await createStudioProject(
      handle: handle,
      title: '核对计算',
      workspace: HostWorkspaceRef(
        workspaceId: w.workspaceId,
        permissionVersion: w.permissionVersion,
        sessionToken: w.sessionToken!,
      ),
    );
    chat = await checkpointStudioEditor(
      handle: handle,
      projectId: id,
      draft: 'Repair subtotal and charge',
      preferences: const StudioPreferences(
        protocol: 'chat_completions',
        outputLimit: 256,
        recentDevice: false,
        localProfile: 'current',
      ),
    );
    project = (await studioProjects(handle: handle))
        .singleWhere((p) => p.id == id);
    origin = StudioToolScope(
      projectId: id,
      projectRevision: project.revision,
      sessionId: chat.head.id,
      sessionRevision: chat.head.revision,
    );
    final plan = await startStudioAssistant(
      handle: handle,
      scope: origin,
      location: 'local',
      target: 'a' * 64,
      budget: 512,
    );
    final adopted = await adoptStudioAssistant(
      handle: handle,
      scope: origin,
      id: plan.id,
      revision: plan.revision,
      proposal: '{"steps":[{"tool":"code"}]}',
    );
    attempt = (await updateStudioAssistant(
      handle: handle,
      scope: origin,
      id: plan.id,
      revision: adopted.revision,
      slot: 0,
      command: 'claim',
    )).revision;
    edit = await authorizeEditingAccess(
      handle: handle,
      workspaceId: w.workspaceId,
      requestId: 'temporary-patch-python',
      selectedDirectory: dir,
    );
    await launchTool();
  });
  tearDownAll(() async {
    tool.kill();
    await tool.exitCode.timeout(const Duration(seconds: 5));
    await revokeWorkspace(
      handle: handle,
      workspaceId: w.workspaceId,
      expectedVersion: w.permissionVersion,
    );
    await closeHost(handle: handle);
    RustLib.dispose();
  });
  testWidgets(
    'manually refine the same failing 3-file patch, inspect every diff, cancel, approve, restore',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1120, 1180);
      Finder key(String k) => find.byKey(ValueKey(k));
      Future<void> wait(Finder f) async {
        final start = Stopwatch()..start();
        while (f.evaluate().isEmpty) {
          if (start.elapsed > const Duration(seconds: 30)) {
            final message = t
                .widgetList<Text>(key('desk-notice'))
                .firstOrNull
                ?.data;
            fail(
              'missing $f ${t.widgetList<Text>(key("desk-phase")).firstOrNull?.data} $message',
            );
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 45)),
          );
          await t.pump(const Duration(milliseconds: 50));
        }
      }

      Future<void> tap(Finder f) async {
        await wait(f);
        await t.pump(const Duration(milliseconds: 400));
        await t.ensureVisible(f);
        await t.pump(const Duration(milliseconds: 420));
        await t.tap(f.hitTestable());
        await t.pump();
      }

      Future<void> fill(String path, String from, String to) async {
        await tap(key('scope-select-$path'));
        await t.enterText(key('scope-from-$path'), from);
        await t.enterText(key('scope-to-$path'), to);
        await t.pump();
      }

      Future<void> review() async {
        expect(t.widget<FilledButton>(key('desk-review')).onPressed, isNull);
        for (final path in files.keys) {
          if (key('desk-accept-$path').evaluate().isEmpty) {
            await tap(key('desk-file-$path'));
          }
          await tap(key('desk-accept-$path'));
        }
        await tap(key('desk-review'));
        await wait(key('desk-confirm'));
      }

      Future<void> mount([String? resume]) async {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: ProjectDeskPanel(
                  handle: handle,
                  workspace: w,
                  editings: [edit],
                  creations: const [],
                  onExit: () {},
                  savedInput: (request) => (
                    project: project.id,
                    revision: project.revision,
                    session: (id: chat.head.id, revision: chat.head.revision),
                    question: false,
                  ),
                  takeDraft: () => (
                    handle: handle,
                    workspace: w,
                    project: project.id,
                    revision: project.revision,
                    checkpoint: null,
                    assistantAttempt: resume == null ? attempt : null,
                    repairReview: resume == null
                        ? null
                        : (scope: origin, digest: resume),
                    tests: <String>[],
                    text: resume == null ? chat.draft : '',
                    origin: null,
                  ),
                ),
              ),
            ),
          ),
        );
        await t.enterText(key('desk-key'), secret);
        await tap(key('desk-pair'));
      }

      Future<void> checkStage(String state) async {
        final item = (await t.runAsync(
          () => studioAssistantRuns(handle: handle, scope: origin),
        ))!.single.stages.single;
        final receipt = (await t.runAsync(
          () => studioDeliveries(handle: handle, scope: origin),
        ))!.single;
        expect(item.phase, state);
        expect(item.report, receipt.digest);
      }

      final original = read();
      try {
        await mount();
        if (env['OA_GUIDED_DIAGNOSIS'] == '1') {
          await tap(key('diagnose-only'));
          await wait(find.text('继续隔离修复'));
          expect(read(), original);
          final before = (await t.runAsync(
            () async =>
                (await studioDeliveries(handle: handle, scope: origin)).single,
          ))!;
          expect(before.state, 'tests_failed');
          await checkStage('tests_failed');
          await tap(key('diagnose-project'));
          await wait(find.text('复测通过 · 等待逐文件核对'));
          final after = (await t.runAsync(
            () async =>
                (await studioDeliveries(handle: handle, scope: origin)).single,
          ))!;
          expect(after.id, before.id);
          expect(after.state, 'proposed');
          await checkStage('proposed');
          expect(read(), original);
          debugPrint('DIAGNOSIS_PANEL preview=true resumed=true original=true');
        } else {
          await tap(key('desk-check'));
          await wait(key('desk-repair'));
          await tap(key('desk-source-device'));
          await wait(key('repair-goal'));
          await t.enterText(key('repair-goal'), 'Repair subtotal and charge');
          await tap(key('repair-preview'));
          await wait(find.text('请先配对有 9B 模型的自有 GPU 设备。'));
          expect(key('repair-approve'), findsNothing);
          expect(read(), original);
          await tap(key('desk-source-device'));
          await tap(key('scope-editor'));
          expect(key('scope-select-tests/test_basket.py'), findsNothing);
          await fill('src/pricing.py', 'absent value', 'units * cents');
          await tap(key('scope-preview'));
          await wait(find.textContaining('请核对原文是否唯一'));
          await wait(key('scope-from-src/pricing.py'));
          await t.enterText(key('scope-from-src/pricing.py'), 'units + cents');
          await t.pump();
          await tap(key('scope-preview'));
          await wait(find.text('仍有失败，未写入源码'));
          expect(read(), original);
          expect(key('desk-review'), findsNothing);
          await wait(key('scope-to-src/pricing.py'));
          expect(
            t
                .widget<TextFormField>(key('scope-to-src/pricing.py'))
                .initialValue,
            'units * cents',
          );
          await tap(find.text('查看已核对的源码'));
          await wait(
            find.byWidgetPredicate(
              (w) =>
                  w is SelectableText && w.data == original['src/pricing.py'],
            ),
          );
          for (final e in files.entries.skip(1)) {
            await fill(e.key, e.value.$1, e.value.$2);
          }
          await tap(key('scope-preview'));
          await wait(find.text('复测通过 · 等待逐文件核对'));
        }
        expect(read(), original);
        await review();
        await tap(find.text('取消'));
        expect(read(), original);
        await tap(key('desk-review'));
        await tap(key('desk-confirm'));
        await wait(find.text('已写入并复测通过'));
        final receipt = (await t.runAsync(
          () async =>
              (await studioDeliveries(handle: handle, scope: origin)).single,
        ))!;
        expect(receipt.state, 'applied');
        await checkStage('applied');
        await t.pumpWidget(const SizedBox());
        await t.runAsync(() async {
          tool.kill();
          await tool.exitCode.timeout(const Duration(seconds: 5));
          await launchTool();
        });
        await mount(receipt.digest);
        await wait(find.textContaining('已核对原工程差异'));
        expect(t.widget<FilledButton>(key('desk-review')).onPressed, isNull);
        debugPrint(
          'PATCH_RESUME reconnected=true diff=matched previous_approval=false',
        );
        for (final e in files.entries) {
          expect(
            read()[e.key],
            original[e.key]!.replaceFirst(e.value.$1, e.value.$2),
          );
        }
        await review();
        await tap(key('desk-confirm'));
        await wait(find.text('已回滚并复测原件'));
        await checkStage('reverted');
        expect(read(), original);
        debugPrint(
          'PATCH_PANEL files=3 missing=blocked partial=retained cancel=clean explicit=applied rollback=verified',
        );
      } finally {
        await t.pumpWidget(const SizedBox());
        t.view.resetPhysicalSize();
        t.view.resetDevicePixelRatio();
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
