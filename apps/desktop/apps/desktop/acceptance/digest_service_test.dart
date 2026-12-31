// Only temporary identities created by scripts/check-digests.py. The chooser
// is substituted; the service socket, selected files and native host are real.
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
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/digest_panel.dart';
import 'package:orange_desktop/personal_navigation.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/text_goal_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['ORANGE_OWNED_FIXTURE']!, phase = env['ORANGE_DIGEST_CASE']!;
  final profile = '$root/client';
  const text =
      '每隔 1 分钟，Summarize the shipment status in one short sentence. Include its exact order code and number of crates.';
  late String h;
  setUpAll(() async {
    expect(root, matches(RegExp(r'^/private/tmp/oa-goal-[a-zA-Z0-9_-]+$')));
    expect(Directory(root).resolveSymbolicLinksSync(), root);
    expect(phase, anyOf('offline', 'submit', 'reopen'));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_OWNED_BRIDGE']!),
    );
    h = (await openPersonalProfile('$root/desk')).handle;
  });
  tearDownAll(() async {
    await host.closeHost(handle: h);
    RustLib.dispose();
  });
  testWidgets(
    'review the schedule from a draft and retrieve original digest receipts after restart',
    (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1390, 1850);
      final session = TextGoalSession(h);
      final studio = GlobalKey<StudioPanelState>();
      const channel = MethodChannel('orange_agent/platform');
      var released = false;
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'chooseAgentService') {
          return {'selectionId': 'fixture', 'path': profile};
        }
        if (call.method == 'applicationSupportDirectory') return '$root/desk';
        if (call.method == 'releaseAgentService') {
          expect(call.arguments, {'selectionId': 'fixture'});
          released = true;
          return null;
        }
        throw StateError('unexpected platform operation');
      });
      Finder key(String id) => find.byKey(ValueKey(id));
      Future<void> wait(bool Function() ready, String label) async {
        final clock = Stopwatch()..start();
        while (!ready()) {
          if (clock.elapsed > const Duration(seconds: 16)) {
            final note = t
                .widgetList<Text>(key('digest-notice'))
                .firstOrNull
                ?.data;
            fail('DIGEST_WAIT $label $note');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 35)),
          );
          await t.pump(const Duration(milliseconds: 45));
        }
      }

      Future<void> tap(String id) async {
        final f = key(id);
        await wait(
          () =>
              f.evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
          id.split('-').take(2).join('-'),
        );
        if (f.hitTestable().evaluate().isEmpty) {
          await t.pump(const Duration(milliseconds: 350));
          await t.ensureVisible(f);
          await t.pump(const Duration(milliseconds: 350));
        }
        await t.tap(f.hitTestable());
        await t.pump();
        await t.pump(const Duration(milliseconds: 360));
      }

      try {
        if (phase == 'reopen') {
          await t.pumpWidget(MaterialApp(home: DigestPanel(profile: profile)));
          final record = jsonDecode(File('$root/runs.json').readAsStringSync());
          await tap('digest-plan-${record["id"]}');
          for (final row in record['occurrences'] as List) {
            final job = row['job'] as String;
            await tap('digest-answer-$job');
            await wait(
              () => key('digest-result-$job').evaluate().isNotEmpty,
              'receipt',
            );
            final answer = t
                .widget<SelectableText>(key('digest-result-$job'))
                .data!;
            final first = row['slot'] == 0;
            expect(answer, contains(first ? 'CITRUS842' : 'GREEN613'));
            expect(answer, isNot(contains(first ? 'GREEN613' : 'CITRUS842')));
          }
          debugPrint('DIGEST_UI reopen original=2 isolated=true');
          return;
        }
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
        await t.enterText(key('studio-input'), text);
        await t.pump();
        await tap('studio-add');
        await tap('studio-preview-task');
        await tap('task-to-digest');
        await wait(
          () =>
              key('digest-instruction').evaluate().isNotEmpty &&
              t.widget<TextField>(key('digest-instruction')).controller!.text ==
                  text,
          'workbench input',
        );
        await tap('digest-inbox');
        await tap('digest-file-a.md');
        await tap('digest-file-b.txt');
        expect(key('digest-file-.hidden.txt'), findsNothing);
        expect(key('digest-file-nested.txt'), findsNothing);
        await tap('digest-models');
        if (phase == 'submit') {
          final target = File('$root/target').readAsStringSync();
          await tap('digest-model-$target');
          await tap('digest-preview');
          await wait(
            () => key('digest-body-1').evaluate().isNotEmpty,
            'preview',
          );
          for (final n in [0, 1]) {
            final prompt = t
                .widget<SelectableText>(key('digest-body-$n'))
                .data!;
            expect(prompt, contains(n == 0 ? 'CITRUS842' : 'GREEN613'));
            expect(prompt, isNot(contains(n == 0 ? 'GREEN613' : 'CITRUS842')));
            expect(prompt, isNot(contains('NONSCHEDULED')));
            expect(prompt, isNot(contains('每隔')));
          }
          await tap('digest-approve');
          await wait(
            () => find.textContaining('计划已启用').evaluate().isNotEmpty,
            'approval',
          );
          expect(key('digest-approve'), findsNothing);
        } else {
          await wait(
            () => find.textContaining('未发现已经就绪的模型').evaluate().isNotEmpty,
            'no model',
          );
          expect(
            t.widget<FilledButton>(key('digest-preview')).onPressed,
            isNull,
          );
        }
        Navigator.of(t.element(key('digest-instruction'))).pop();
        await t.pumpAndSettle();
        await wait(() => released, 'directory released');
        expect(studio.currentState!.c.room!.draft, text);
        debugPrint('DIGEST_UI $phase original_draft=true released=true');
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        session.dispose();
        t.view.resetPhysicalSize();
        t.view.resetDevicePixelRatio();
        debugDefaultTargetPlatformOverride = null;
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
