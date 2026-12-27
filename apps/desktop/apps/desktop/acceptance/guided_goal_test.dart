import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/goal_journal.dart';
import 'package:orange_desktop/src/rust/api/goals.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/text_goal_panel.dart';

// Only the local model label is substituted. No model load, dispatch or peer.
class PreviewOnly extends ChatGateway {
  PreviewOnly(super.handle);
  int prepares = 0;
  @override
  Future<host.ModelConnectionView> localModel() async =>
      host.ModelConnectionView(
        modelId: 'local-${"b" * 64}',
        displayName: 'preview only',
        contextTokens: 4096,
        verification: 'fixture',
      );
  @override
  Future<String> prepareLocal() async {
    prepares++;
    throw StateError('unauthorized model call');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late String h;
  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('oa-guide-ui-');
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_GOAL_BRIDGE']!,
      ),
    );
    h = (await openPersonalProfile('${temp.path}/client')).handle;
  });
  tearDownAll(() async {
    await host.closeHost(handle: h);
    RustLib.dispose();
    await temp.delete(recursive: true);
  });
  testWidgets(
    'desktop freezes, revises, previews and reopens without a model invocation',
    (t) async {
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1360, 1080);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      final api = PreviewOnly(h);
      final journal = GoalJournal(h);
      Finder key(String name) => find.byKey(ValueKey(name));
      Future<void> wait(Finder f) async {
        final time = Stopwatch()..start();
        while (f.evaluate().isEmpty ||
            find.byType(LinearProgressIndicator).evaluate().isNotEmpty) {
          if (time.elapsed > const Duration(seconds: 12)) {
            fail(
              'missing $f ${t.widgetList<Text>(find.byType(Text)).map((v) => v.data).toList().reversed.take(14)}',
            );
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await t.pump(const Duration(milliseconds: 40));
        }
      }

      Future<void> tap(Finder f) async {
        await wait(f);
        await t.ensureVisible(f);
        await t.pump(const Duration(milliseconds: 350));
        await t.tap(f.hitTestable());
        await t.pump();
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: TextGoalPanel(gateway: api, journal: journal),
            ),
          ),
        ),
      );
      await t.enterText(key('goal-objective'), '汇总测试订单');
      await tap(find.text('自己写步骤'));
      await wait(key('goal-proposal'));
      await t.enterText(key('goal-proposal'), '检查数量\n整理结论');
      await tap(key('goal-guide-start'));
      await tap(key('guide-freeze'));
      await wait(key('guide-tail'));
      await t.enterText(key('guide-tail'), '核对数量\n草拟\n整理结论');
      await t.pump();
      await tap(key('guide-revise'));
      await wait(key('guide-notice'));
      expect(
        t.widget<Text>(key('guide-notice')).data,
        '请输入 1 至 2 行不同的步骤，每行最多 420 字节。',
      );
      final initial = (await t.runAsync(
        () async => journal.load((await journal.list()).single.id),
      ))!;
      expect(initial.steps, ['检查数量', '整理结论']);
      expect(initial.guide!.amendments, isEmpty);
      await t.enterText(key('guide-tail'), '核对数量\n整理结论');
      await t.pump();
      await tap(key('guide-revise'));
      await tap(key('guide-next'));
      await wait(key('guide-prompt'));
      final input = t.widget<SelectableText>(key('guide-prompt')).data!;
      expect(input, contains('核对数量'));
      expect(input, isNot(contains('检查数量')));
      expect(key('guide-approve'), findsOneWidget);
      expect(api.prepares, 0);
      await tap(key('guide-close'));
      await wait(key('goal-guide-open'));
      expect(find.text('从第 1 步继续'), findsNothing);
      await tap(key('goal-guide-open'));
      await wait(key('guide-tail'));
      expect(key('guide-approve'), findsNothing);
      expect(
        t.widget<TextField>(key('guide-tail')).controller!.text,
        '核对数量\n整理结论',
      );
      final saved = (await t.runAsync(() async {
        final row = (await journal.list()).single;
        return loadTextGoalRevision(
          handle: h,
          id: row.id,
          revision: row.revision,
        );
      }))!;
      expect(saved.guide!.amendments.single.replaced, ['检查数量', '整理结论']);
      expect(saved.guide!.attempts, isEmpty);
      expect(api.prepares, 0);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pumpAndSettle();
      expect(key('guide-tail'), findsNothing);
      expect(find.text('汇总测试订单'), findsNothing);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpWidget(const SizedBox());
      stdout.writeln(
        'GUIDE_UI budget=2 edit=1 reopen=true approvals=0 local_model=0',
      );
    },
  );
}
