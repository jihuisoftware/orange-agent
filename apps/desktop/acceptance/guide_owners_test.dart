import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/main.dart';
import 'package:orange_desktop/personal_identity.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory(Platform.environment['ORANGE_GUIDE_HOME']!);
  final input = File('${tmp.path}/private.json');
  final fixture = jsonDecode(input.readAsStringSync());
  input.deleteSync();
  final ca = File('${tmp.path}/tls/ca.pem').readAsStringSync();
  late HostView session;
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_GUIDE_BRIDGE']!,
      ),
    );
    session = await initializeHost(
      applicationDataDirectory: '${tmp.path}/host',
    );
  });
  tearDownAll(() async {
    await closeHost(handle: session.handle);
    RustLib.dispose();
  });
  testWidgets(
    'only co-owned wallet, budget, income and job status appear together',
    (tester) async {
      tester.view.physicalSize = const Size(920, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      Finder key(String id) => find.byKey(ValueKey(id));
      Finder exact(String text) =>
          find.byWidgetPredicate((w) => w is SelectableText && w.data == text);
      Future<void> wait(Finder target) async {
        final deadline = DateTime.now().add(const Duration(seconds: 16));
        while (target.evaluate().isEmpty) {
          if (DateTime.now().isAfter(deadline)) {
            fail('Guide selection did not reach the expected state');
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(target, findsOneWidget);
      }

      Future<void> tap(Finder target) async {
        await wait(target);
        await tester.ensureVisible(target);
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(target);
        await tester.pump(const Duration(milliseconds: 300));
      }

      Future<void> entry(String id, String text) async {
        await wait(key(id));
        await tester.ensureVisible(key(id));
        await tester.enterText(key(id), text);
        await tester.pump();
      }

      Future<void> guide(String path, String action) async {
        await tap(key('open-first-run-guide'));
        await tap(key('guide-path-$path'));
        await tap(key('guide-$action'));
        await tester.pump(const Duration(milliseconds: 400));
      }

      Future<void> funds(String name) async {
        await entry('personal-account-key', fixture[name] as String);
        await tap(find.text('读取账户'));
      }

      Future<void> job(String person) async {
        await entry('job-grant', fixture['key$person'] as String);
        await entry('job-id', fixture['job$person'] as String);
        await tap(find.text('查询原作业'));
      }

      await tester.pumpWidget(
        OrangeDesktopApp(
          connect: () async => session,
          modelServiceDirectory: () async => '${tmp.path}/model',
        ),
      );
      await guide('local', 'task');
      await entry('personal-task-prompt', '本机待办');
      await guide('remote', 'wallet');
      await tap(find.text('本机开发证书'));
      await entry('personal-account-ca', ca);
      await funds('walletA');
      await wait(find.textContaining('赠送 81111'));
      await guide('remote', 'jobs');
      await entry('job-ca', ca);
      await job('B');
      await wait(find.text(accountConflict));
      expect(exact('作业编号 ${fixture["jobB"]}'), findsNothing);
      expect(find.textContaining('赠送 81111'), findsOneWidget);
      expect(
        tester.widget<TextField>(key('job-grant')).controller!.text,
        isEmpty,
      );
      await job('A');
      await wait(exact('作业编号 ${fixture["jobA"]}'));
      expect(exact('作业归属账户 ${fixture["ownerA"]}'), findsOneWidget);
      expect(find.textContaining('赠送 81111'), findsOneWidget);
      await guide('remote', 'budgets');
      expect(
        tester.widget<TextField>(key('personal-account-key')).controller!.text,
        isEmpty,
      );
      await funds('budgetsB');
      await wait(find.text(accountConflict));
      expect(find.text('budget-B'), findsNothing);
      await funds('budgetsA');
      await wait(find.text('budget-A'));
      expect(exact('作业编号 ${fixture["jobA"]}'), findsOneWidget);
      await guide('provider', 'earnings');
      await funds('incomeB');
      await wait(find.text(accountConflict));
      expect(exact('供给账户 ${fixture["ownerB"]}'), findsNothing);
      await funds('incomeA');
      await wait(exact('供给账户 ${fixture["ownerA"]}'));
      await guide('remote', 'wallet');
      await funds('walletB');
      await wait(find.text(accountConflict));
      expect(find.textContaining('赠送 92222'), findsNothing);
      expect(exact('作业编号 ${fixture["jobA"]}'), findsOneWidget);
      await tap(find.text('清除作业密钥和结果'));
      await funds('walletB');
      await wait(find.textContaining('赠送 92222'));
      expect(exact('作业编号 ${fixture["jobA"]}'), findsNothing);
      await guide('local', 'task');
      expect(
        tester.widget<TextField>(key('personal-task-prompt')).controller!.text,
        '本机待办',
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(find.textContaining('赠送 92222'), findsNothing);
      expect(exact('个人账户 ${fixture["ownerB"]}'), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      debugPrint('GUIDE_OWNER_BOUNDARY_FOUR_CONFLICTS_CLEARED');
    },
  );
}
