import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:orange_desktop/first_run_guide.dart';
import 'package:orange_desktop/main.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'native guide preserves drafts, isolates read credentials and persists only dismissal',
    (tester) async {
      final root = await Directory.systemTemp.createTemp('orange-first-guide-');
      final directory = await root.resolveSymbolicLinks();
      final prefs = LocalGuidePreference(() async => directory);
      HostView? session;
      Finder field(String name) => find.byKey(ValueKey(name));
      Future<void> ready(Finder finder) async {
        final end = DateTime.now().add(const Duration(seconds: 20));
        while (finder.evaluate().isEmpty) {
          if (DateTime.now().isAfter(end)) {
            fail('Missing control: $finder');
          }
          await tester.pump(const Duration(milliseconds: 70));
        }
        await tester.pumpAndSettle();
      }

      Future<void> tap(String key) async {
        final button = field(key);
        await ready(button);
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      Future<void> choose(String route, String action) async {
        await tap('open-first-run-guide');
        await tap('guide-path-$route');
        await tap('guide-$action');
        await tester.pumpAndSettle();
      }

      Future<void> boot() async {
        final end = DateTime.now().add(const Duration(seconds: 8));
        while (true) {
          try {
            session = await initializeHost(applicationDataDirectory: directory);
            break;
          } on BridgeError catch (error) {
            if (error.code != 'HOST_BUSY' || DateTime.now().isAfter(end)) {
              rethrow;
            }
            await Future<void>.delayed(const Duration(milliseconds: 60));
          }
        }
        await tester.pumpWidget(
          OrangeDesktopApp(
            connect: () async => session!,
            guidePreference: prefs,
          ),
        );
        await ready(find.text('本地记录已连接'));
      }

      Future<void> stop() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        if (session != null) {
          await closeHost(handle: session!.handle);
          session = null;
        }
      }

      try {
        await RustLib.init();
        expect(await prefs.wasDismissed(), isFalse);
        await boot();
        await ready(find.text('想先做什么？'));
        await tap('guide-path-local');
        await ready(find.textContaining('尚未导入模型'));
        await tap('guide-models');
        expect(find.text('本地模型').hitTestable(), findsOneWidget);
        expect(await prefs.wasDismissed(), isTrue);
        final before = await inspectModelService(handle: session!.handle);
        expect(before.installed, isFalse);
        expect(before.instanceId, isNull);
        await choose('local', 'workspace');
        expect(find.text('选择文件夹').hitTestable(), findsOneWidget);
        await choose('local', 'task');
        final prompt = field('personal-task-prompt');
        expect(prompt.hitTestable(), findsOneWidget);
        const draft = '不提交的本机草稿';
        await tester.enterText(prompt, draft);
        await tester.pumpAndSettle();
        await choose('remote', 'jobs');
        await ready(field('job-login'));
        expect(find.text('恢复个人远程作业').hitTestable(), findsOneWidget);
        expect(field('job-proof'), findsNothing);
        expect(
          tester.widget<TextField>(field('job-grant')).controller!.text,
          isEmpty,
        );
        await tester.enterText(field('job-grant'), 'not-a-real-credential');
        await tester.pump();
        await tester.ensureVisible(find.text('查询原作业'));
        await tester.tap(find.text('查询原作业'));
        await ready(find.textContaining('请输入作业专用'));
        await choose('remote', 'wallet');
        await ready(field('personal-account-scope'));
        expect(find.text('个人平台账户').hitTestable(), findsOneWidget);
        expect(
          tester
              .widget<DropdownButton<String>>(field('personal-account-scope'))
              .value,
          'wallet',
        );
        await tester.enterText(
          field('personal-account-key'),
          'unused-wallet-test',
        );
        await tester.pump();
        await choose('remote', 'budgets');
        expect(
          tester
              .widget<DropdownButton<String>>(field('personal-account-scope'))
              .value,
          'budgets',
        );
        expect(
          tester
              .widget<TextField>(field('personal-account-key'))
              .controller!
              .text,
          isEmpty,
        );
        await choose('provider', 'supply');
        await ready(field('supply-read'));
        expect(find.text('个人供给设备').hitTestable(), findsOneWidget);
        expect(field('supply-manage'), findsOneWidget);
        expect(field('inspect-local-worker'), findsOneWidget);
        expect(field('local-worker-pid'), findsNothing);
        expect(find.textContaining('所选文件与 Worker 开发版'), findsNothing);
        expect(field('supply-proof'), findsNothing);
        await choose('provider', 'earnings');
        expect(
          tester
              .widget<DropdownButton<String>>(field('personal-account-scope'))
              .value,
          'earnings',
        );
        expect(
          tester
              .widget<TextField>(field('personal-account-key'))
              .controller!
              .text,
          isEmpty,
        );
        await choose('local', 'task');
        expect(tester.widget<TextField>(prompt).controller!.text, draft);
        expect(
          await listWorkspaces(handle: session!.handle, includeRevoked: false),
          isEmpty,
        );
        final after = await inspectModelService(handle: session!.handle);
        expect(after.instanceId, isNull);
        expect(after.installed, isFalse);
        debugPrint('GUIDE_NATIVE_EIGHT_ACTIONS_DRAFT_SAFE');
        final previous = session!.handle;
        await stop();
        await boot();
        expect(session!.handle, isNot(previous));
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text('想先做什么？'), findsNothing);
        expect(await prefs.wasDismissed(), isTrue);
        await tap('open-first-run-guide');
        await ready(find.text('想先做什么？'));
        expect(File('$directory/welcome-v1.dismissed').lengthSync(), 0);
        await tap('guide-skip');
        debugPrint('GUIDE_NATIVE_HOST_REOPENED');
      } finally {
        await stop();
        if (RustLib.instance.initialized) RustLib.dispose();
        await root.delete(recursive: true);
      }
    },
  );
}
