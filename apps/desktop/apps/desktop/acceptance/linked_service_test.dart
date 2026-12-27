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
      if (original) {
        await t.enterText(key('studio-input'), text);
        await t.pump();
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
            await studioServiceRequest(
              handle: h,
              profile: profile,
              focus: done.tag,
              commandJson: '{"op":"status"}',
            ),
          );
          expect((frame['value']['jobs'] as List).single['id'], job);
          Future<String> query(String jobId) => studioServiceRequest(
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
      session.dispose();
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      t.view.resetPhysicalSize();
      t.view.resetDevicePixelRatio();
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
