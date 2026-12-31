import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/personal_navigation.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/studio_tools.dart';
import 'package:orange_desktop/text_goal_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final loseReply = Platform.environment['OA_DELIVERY_REPLY'] != 'normal';
  testWidgets(
    'manual intent to report, lost receipt=$loseReply, restart and read-only recovery',
    (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1360, 1080);
      final root = Directory.systemTemp.createTempSync('orange-delivery-');
      final file = File('${root.path}/original.md');
      Future<String> start() async =>
          (await openPersonalProfile('${root.path}/client')).handle;
      var h = (await t.runAsync(() async {
        await RustLib.init(
          externalLibrary: ExternalLibrary.open(
            Platform.environment['ORANGE_GOAL_BRIDGE']!,
          ),
        );
        return start();
      }))!;
      var goal = TextGoalSession(h);
      var panel = GlobalKey<StudioPanelState>();
      Finder key(String k) => find.byKey(ValueKey(k));
      Future<void> wait(bool Function() ok, String label) async {
        final watch = Stopwatch()..start();
        while (!ok()) {
          if (watch.elapsed > const Duration(seconds: 12)) {
            fail('Timeout: $label');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await t.pump(const Duration(milliseconds: 60));
        }
      }

      Future<void> tap(Finder target) async {
        await wait(() => target.evaluate().isNotEmpty, target.toString());
        await t.ensureVisible(target);
        await t.pump(const Duration(milliseconds: 400));
        await t.tap(target.hitTestable());
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
      }

      Future<void> mount() async {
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
                      key: panel,
                      gateway: ChatGateway(h),
                      goalSession: goal,
                      modelReady: false,
                      workspaces: const [],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await wait(
          () =>
              panel.currentState?.c.project != null &&
              panel.currentState?.c.busy == false &&
              key('studio-input').evaluate().isNotEmpty,
          'editor',
        );
      }

      int writes = 0, picks = 0;
      bool changed = false;
      late StudioToolScope scope;
      String hash(String value) =>
          sha256.convert(utf8.encode(value)).toString();
      const channel = MethodChannel('orange_agent/platform');
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'selectResearchDocument') {
          final verify = (call.arguments as List).length == 1;
          final value = verify ? file.readAsStringSync() : '资料甲包含合成价格 72。';
          return {
            'name': 'test.md',
            'extension': 'md',
            'sha256': hash(value),
            'text': verify && changed ? '$value CHANGED' : value,
          };
        }
        if (call.method == 'chooseResearchDestination') {
          picks++;
          return 'one-use';
        }
        if (call.method == 'savePersonalAttachment') {
          final args = call.arguments as Map;
          expect(args['token'], 'one-use');
          final receipts = await studioDeliveries(handle: h, scope: scope);
          expect(receipts.single.state, 'unknown');
          final bytes = args['content'] as Uint8List;
          expect(receipts.single.digest, sha256.convert(bytes).toString());
          file.createSync(exclusive: true);
          file.writeAsBytesSync(bytes, flush: true);
          writes++;
          if (loseReply) throw PlatformException(code: 'LOST_ACK');
          return true;
        }
        throw StateError('Unexpected action ${call.method}');
      });
      try {
        await mount();
        const task = '整理销售表的说明';
        await t.enterText(key('studio-input'), task);
        await t.pump();
        await tap(key('studio-add'));
        await tap(key('studio-preview-task'));
        await tap(key('task-change-intent'));
        await tap(find.text('文档与网页').last);
        await tap(key('task-to-reader'));
        final c = panel.currentState!.c;
        scope = toolScope(c.project!, c.room!.head);
        expect(c.room!.draft, task);
        await tap(key('read-file'));
        await tap(key('paragraph-0'));
        await tap(find.text('加入多来源报告'));
        await tap(find.text('多来源报告 · 1 条'));
        await tap(find.text('另存报告 Markdown'));
        await wait(
          () => find
              .textContaining(loseReply ? '保存结果未确认' : '已另存为本机 MD 文件')
              .evaluate()
              .isNotEmpty,
          'save status',
        );
        expect(writes, 1);
        final expected = file.readAsStringSync();
        expect(expected, contains('合成价格 72'));
        await tap(find.text('另存报告 Markdown'));
        await wait(
          () => find.textContaining('未重复写入').evaluate().isNotEmpty,
          'duplicate blocked',
        );
        expect(picks, 1);
        await tap(key('research-return'));
        await wait(
          () => key('studio-deliveries').evaluate().isNotEmpty,
          'return to original session',
        );
        expect(c.room!.draft, task);
        expect(writes, 1);
        await t.pumpWidget(const SizedBox());
        goal.dispose();
        await t.runAsync(() async {
          await host.closeHost(handle: h);
          h = await start();
        });
        goal = TextGoalSession(h);
        panel = GlobalKey<StudioPanelState>();
        await mount();
        await t.runAsync(() => panel.currentState!.c.open(scope.sessionId!));
        await t.pump();
        expect(panel.currentState!.c.room!.draft, task);
        await t.runAsync(() async {
          final rows = await studioDeliveries(handle: h, scope: scope);
          expect(rows.single.state, loseReply ? 'unknown' : 'completed');
          final pending = await studioTaskRecovery(
            handle: h,
            projectId: scope.projectId,
            revision: scope.projectRevision,
          );
          if (loseReply) {
            expect(pending.tools.single.kind, 'markdown');
            expect(pending.tools.single.id, rows.single.id);
          } else {
            expect(pending.tools, isEmpty);
          }
          await expectLater(
            confirmResearchReport(
              handle: h,
              scope: scope,
              id: rows.single.id,
              content: '$expected changed',
            ),
            throwsA(
              isA<host.BridgeError>().having(
                (e) => e.code,
                'code',
                'REPORT_MISMATCH',
              ),
            ),
          );
        });
        await tap(key('studio-activity'));
        await wait(
          () => key('studio-deliveries').evaluate().isNotEmpty,
          'delivery list',
        );
        await tap(find.text('核对文件'));
        changed = true;
        await tap(key('research-verify'));
        await wait(
          () => find.textContaining('文件或授权不匹配').evaluate().isNotEmpty,
          'changed file rejected',
        );
        expect(key('research-verified'), findsNothing);
        changed = false;
        await tap(key('research-verify'));
        await wait(
          () => key('research-verified').evaluate().isNotEmpty,
          'verified',
        );
        expect(
          t.widget<SelectableText>(key('research-verified')).data,
          expected,
        );
        expect(writes, 1);
        await t.runAsync(() async {
          final record = (await studioDeliveries(
            handle: h,
            scope: scope,
          )).single;
          expect(record.state, 'completed');
          await expectLater(
            reserveResearchReportV2(handle: h, scope: scope, content: expected),
            throwsA(
              isA<host.BridgeError>().having(
                (e) => e.code,
                'code',
                'REPORT_RECORDED',
              ),
            ),
          );
          final other = await createStudioSession(
            handle: h,
            projectId: scope.projectId,
          );
          final project = (await studioProjects(handle: h)).single;
          final otherScope = toolScope(project, other.head);
          expect(await studioDeliveries(handle: h, scope: otherScope), isEmpty);
          await expectLater(
            confirmResearchReport(
              handle: h,
              scope: otherScope,
              id: record.id,
              content: expected,
            ),
            throwsA(
              isA<host.BridgeError>().having(
                (e) => e.code,
                'code',
                'REPORT_MISMATCH',
              ),
            ),
          );
          final second = await reserveResearchReportV2(
            handle: h,
            scope: otherScope,
            content: expected,
          );
          await confirmResearchReport(
            handle: h,
            scope: otherScope,
            id: second,
            content: expected,
          );
          expect(
            (await studioDeliveries(handle: h, scope: otherScope)).single.state,
            'completed',
          );
          await changeStudioSession(
            handle: h,
            id: scope.sessionId!,
            revision: scope.sessionRevision!,
            action: 'archive',
            value: '',
          );
          await expectLater(
            studioDeliveries(handle: h, scope: scope),
            throwsA(isA<host.BridgeError>()),
          );
        });
        await t.pump(const Duration(seconds: 3));
        await wait(
          () => key('research-verified').evaluate().isEmpty,
          'archive revoked preview',
        );
        expect(file.readAsStringSync(), expected);
        debugPrint(
          'DELIVERY reserved_before_write=true lost=$loseReply writes=1 restart=true mismatch=denied cross_session=denied revoked=true',
        );
      } finally {
        await t.pumpWidget(const SizedBox());
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
        goal.dispose();
        await t.runAsync(() => host.closeHost(handle: h));
        RustLib.dispose();
        root.deleteSync(recursive: true);
        debugDefaultTargetPlatformOverride = null;
        t.view.resetDevicePixelRatio();
        t.view.resetPhysicalSize();
      }
    },
  );
}
