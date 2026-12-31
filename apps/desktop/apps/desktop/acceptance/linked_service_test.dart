// A real, explicitly selected local service, the development bridge, and two
// separate desktop processes. Only the directory picker is replaced.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/daemon_receipts.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/personal_navigation.dart';
import 'package:orange_desktop/personal_task.dart';
import 'package:orange_desktop/mission_driver.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/text_goal_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['ORANGE_OWNED_FIXTURE']!;
  final mode = env['ORANGE_LINK_CASE'];
  final original = mode == 'submit';
  final delegation = env['OA_DELEGATION'] == '1';
  final profile = '$root/client', desktop = '$root/desktop';
  const marker = 'ORANGE_RECOVERY_924';
  const text = 'Write only this exact text with no other words: $marker';
  late String h;
  setUpAll(() async {
    expect(root, matches(RegExp(r'^/private/tmp/oa-goal-[a-zA-Z0-9_-]+$')));
    expect(mode, anyOf('submit', 'reopen'));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_OWNED_BRIDGE']!),
    );
    h = (await openPersonalProfile(desktop)).handle;
  });
  tearDownAll(() async {
    await host.closeHost(handle: h);
    RustLib.dispose();
  });
  testWidgets('associate a temporary service with exactly one visible chat', (
    t,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1360, 1300);
    final session = TextGoalSession(h);
    final driver = delegation ? MissionDriver(h) : null;
    const channel = MethodChannel('orange_agent/platform');
    var chosen = 0, released = 0;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'applicationSupportDirectory') return desktop;
      if (call.method == 'chooseAgentService') {
        chosen++;
        return {'selectionId': 'test-$chosen', 'path': profile};
      }
      if (call.method == 'releaseAgentService') {
        expect(call.arguments, {'selectionId': 'test-$chosen'});
        released++;
        return null;
      }
      throw StateError('Unrequested platform operation');
    });
    final studio = GlobalKey<StudioPanelState>();
    Finder key(String id) => find.byKey(ValueKey(id));
    Future<void> wait(bool Function() condition, String step) async {
      final watch = Stopwatch()..start();
      while (!condition()) {
        if (watch.elapsed > const Duration(seconds: 18)) {
          fail('LINK_WAIT $step');
        }
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await t.pump(const Duration(milliseconds: 40));
      }
    }

    Future<void> tap(Finder finder, String step) async {
      await wait(() => finder.evaluate().length == 1, step);
      await t.ensureVisible(finder);
      await t.pump(const Duration(milliseconds: 400));
      await wait(() => finder.hitTestable().evaluate().length == 1, step);
      await t.tap(finder);
      await t.pump();
    }

    Future<void> back() async {
      await tap(find.byType(BackButton), 'close');
      await t.pump(const Duration(milliseconds: 500));
      await wait(
        () =>
            released == chosen &&
            key('studio-daemon-link').evaluate().isNotEmpty,
        'receipt',
      );
    }

    try {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PersonalNavigation(
              showModels: true,
              workbench: true,
              startInStudio: true,
              child: WorkbenchPage(
                PersonalSection.studio,
                child: SectionTarget(
                  PersonalSection.studio,
                  child: StudioPanel(
                    key: studio,
                    gateway: ChatGateway(h),
                    modelReady: false,
                    workspaces: const [],
                    goalSession: session,
                    missions: driver,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await wait(
        () =>
            key('studio-input').evaluate().isNotEmpty &&
            studio.currentState?.c.busy == false,
        'editor',
      );
      final c = studio.currentState!.c;
      if (delegation) {
        const objective = '多 Agent 比较交付风险';
        if (original) {
          await t.enterText(key('studio-input'), objective);
          await t.pump();
          await tap(key('studio-add'), 'actions');
          await tap(key('studio-preview-task'), 'plan');
          await tap(
            key('mission-to-daemon'),
            'choose background collaboration',
          );
          await wait(
            () => key('daemon-mission-objective').evaluate().isNotEmpty,
            'fixed draft',
          );
          final field = t.widget<TextField>(key('daemon-mission-objective'));
          expect(field.readOnly, isTrue);
          expect(field.controller!.text, objective);
          await tap(find.text('预览分工和预算'), 'preview');
          await tap(key('mission-daemon-confirm'), 'approve');
          await wait(() => find.text('刷新进度').evaluate().isNotEmpty, 'recorded');
          await back();
        } else {
          await t.runAsync(() => c.open(c.sessions.single.id));
          await t.pump();
          await tap(key('studio-daemon-link'), 'reopen original');
          await tap(key('daemon-end-uncertain'), 'end lost receipt');
          await tap(key('daemon-end-confirm'), 'confirm ending');
          await wait(
            () => find.textContaining('后续步骤已结束').evaluate().isNotEmpty,
            'preserved',
          );
          expect(key('mission-daemon-confirm'), findsNothing);
          expect(key('daemon-mission-objective'), findsNothing);
          await back();
        }
        expect(c.room!.draft, objective);
        final row = (await t.runAsync(
          () => studioServiceJobs(
            handle: h,
            projectId: c.project!.id,
            projectRevision: c.project!.revision,
            sessionId: c.room!.head.id,
          ),
        ))!.single;
        expect(row.isDelegation, isTrue);
        expect(row.sameInput, isTrue);
        final index = (await t.runAsync(
          () => studioTaskRecovery(
            handle: h,
            projectId: c.project!.id,
            revision: c.project!.revision,
          ),
        ))!;
        if (original) {
          expect(index.tools.single.id, row.tag);
        } else {
          expect(row.phase, 'mission:cancelled');
          expect(index.tools, isEmpty);
          await t.runAsync(() async {
            final status = jsonDecode(
              await studioServiceRequestV2(
                handle: h,
                profile: profile,
                focus: row.tag,
                commandJson: jsonEncode({'op': 'status'}),
              ),
            ) as Map;
            Future<String> request(Map data) => studioServiceRequestV2(
              handle: h,
              profile: profile,
              instance: status['instance'] as String,
              focus: row.tag,
              commandJson: jsonEncode(data),
            );
            final scoped =
                jsonDecode(await request({'op': 'delegated_missions'})) as Map;
            final entry = (scoped['value'] as List).single;
            expect(entry['title'], objective);
            final blocked = throwsA(isA<host.BridgeError>());
            await expectLater(
              request({'op': 'inspect_mission', 'id': 'other'}),
              blocked,
            );
            await changeStudioSession(
              handle: h,
              id: c.room!.head.id,
              revision: c.room!.head.revision,
              action: 'archive',
              value: '',
            );
            await expectLater(
              request({'op': 'inspect_mission', 'id': entry['id']}),
              blocked,
            );
          });
        }
        expect(chosen, 1);
        expect(released, 1);
        debugPrint('LINKED_MISSION $mode verified');
        return;
      }
      if (original) {
        await t.enterText(key('studio-input'), text);
        await t.pump();
        await tap(key('studio-add'), 'actions');
        await tap(key('studio-preview-task'), 'plan');
        await tap(key('task-to-service'), 'select service');
        await wait(
          () => find.textContaining('已带入工作台草稿').evaluate().isNotEmpty,
          'handoff',
        );
        await tap(find.text('查看已配对设备'), 'models');
        await tap(key('daemon-recommend'), 'recommend');
        expect(find.textContaining('9B'), findsWidgets);
        await tap(find.text('核对目标与正文'), 'review');
        await tap(find.text('仅批准这次后台执行'), 'confirm');
        await wait(
          () => find.textContaining('已加入后台队列').evaluate().isNotEmpty,
          'acknowledgement',
        );
        await back();
      } else {
        final id = c.sessions.single.id;
        await t.runAsync(() => c.open(id));
        await t.pump();
        await wait(
          () => key('studio-daemon-link').evaluate().length == 1,
          'saved link',
        );
      }
      expect(c.room!.draft, text);
      expect(c.room!.turns, isEmpty);
      Future<StudioServiceLink> link() async => (await studioServiceJobs(
        handle: h,
        projectId: c.projectId,
        projectRevision: c.project!.revision,
        sessionId: c.room!.head.id,
      )).single;
      final before = (await t.runAsync(link))!;
      expect(before.scope, DaemonReceipts.scopeFor(profile));
      expect(before.sameInput, isTrue);
      expect(before.device, isTrue);
      expect(before.outputLimit, 256);
      expect(before.phase, 'queued');
      if (!original) {
        final job = File('$root/job').readAsStringSync();
        final actual = PersonalTask.daemon(
          profile: profile,
          id: job,
          phase: 'done',
        );
        expect(PersonalTask.serviceLabel(before), actual.label);
        await tap(key('studio-daemon-link'), 'open original');
        await tap(find.text('查看回答'), 'answer');
        await wait(
          () => find.byType(SelectableText).evaluate().isNotEmpty,
          'result',
        );
        expect(
          t.widget<SelectableText>(find.byType(SelectableText).first).data,
          contains(marker),
        );
        expect(find.text('查看已配对设备'), findsNothing);
        expect(find.text('仅批准这次后台执行'), findsNothing);
        await back();
        final done = (await t.runAsync(link))!;
        expect(done.tag, before.tag);
        expect(done.phase, 'done');
        await t.runAsync(() async {
          final frame = jsonDecode(
            await studioServiceRequestV2(
              handle: h,
              profile: profile,
              focus: done.tag,
              commandJson: '{"op":"status"}',
            ),
          );
          expect((frame['value']['jobs'] as List).single['id'], job);
          Future<String> query(String jobId) => studioServiceRequestV2(
            handle: h,
            profile: profile,
            focus: done.tag,
            instance: frame['instance'],
            commandJson: jsonEncode({'op': 'answer', 'job': jobId}),
          );
          final blocked = throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'scope',
              'STUDIO_SERVICE_DENIED',
            ),
          );
          await expectLater(query('other-job'), blocked);
          await changeStudioSession(
            handle: h,
            id: c.room!.head.id,
            revision: c.room!.head.revision,
            action: 'delete',
            value: '',
          );
          await expectLater(query(job), blocked);
        });
      }
      expect(chosen, 1);
      expect(released, 1);
      debugPrint('LINKED_SERVICE $mode verified');
    } finally {
      await t.pumpWidget(const SizedBox());
      driver?.dispose();
      session.dispose();
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      t.view.resetPhysicalSize();
      t.view.resetDevicePixelRatio();
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
