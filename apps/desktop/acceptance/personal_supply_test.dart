import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_supply_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory(Platform.environment['ORANGE_PAIR_WORK']!);
  final live = Platform.environment['ORANGE_TEST_WORKER_PID'];
  late host.HostView session;
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_PAIR_LIBRARY']!,
      ),
    );
    session = await host.initializeHost(
      applicationDataDirectory: '${tmp.path}/host',
    );
  });
  tearDownAll(() async {
    await host.closeHost(handle: session.handle);
    RustLib.dispose();
  });
  testWidgets(
    'independent provider grants, status, pause, heartbeat and resume',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const channel = MethodChannel('orange_agent/platform');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (live != null && call.method == 'inspectLocalWorker') {
          expect(call.arguments, live);
          final probe = Process.runSync(
            Platform.environment['ORANGE_TEST_FILE_INSPECTOR']!,
            [
              Platform.environment['ORANGE_TEST_WORKER_LOCK']!,
              Platform.environment['ORANGE_TEST_WORKER_FILE']!,
              live,
            ],
          );
          expect(probe.exitCode, 0);
          return jsonDecode(probe.stdout as String);
        }
        expect(call.method, 'openPersonalJobLogin');
        final launch = call.arguments as String;
        expect(RegExp(r'o[jsc]1\.').hasMatch(launch), isFalse);
        File('${tmp.path}/start.pending')
            .writeAsStringSync(launch, flush: true);
        File('${tmp.path}/start.pending').renameSync('${tmp.path}/start');
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      Future<void> wait(Finder finder) async {
        final deadline = DateTime.now().add(const Duration(seconds: 25));
        while (finder.evaluate().isEmpty) {
          if (DateTime.now().isAfter(deadline)) {
            fail('Timed out waiting for $finder');
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(finder, findsOneWidget);
      }

      Future<void> tap(String label) async {
        final findLabel = find.text(label);
        await tester.ensureVisible(findLabel);
        await tester.tap(findLabel);
        await tester.pump();
      }

      Finder field(String name) => find.byKey(ValueKey(name));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: PersonalSupplyPanel(handle: session.handle),
            ),
          ),
        ),
      );
      await tap('个人供给设备');
      await wait(field('supply-ca'));
      await tester.pumpAndSettle();
      if (live != null) {
        await tap('同时核验进程');
        await tester.enterText(field('local-worker-pid'), live);
        await tester.pump();
        await tap('选择并核验程序');
        await wait(find.textContaining('指定进程的签名与所选文件均匹配'));
        expect(find.textContaining('desktop-device'), findsNothing);
      }
      Future<void> pair(bool manage) async {
        await tester.enterText(
          field('supply-ca'),
          File('${tmp.path}/ca.pem').readAsStringSync(),
        );
        await tester.pump();
        await tap(manage ? '管理接单策略' : '只读查看设备');
        await wait(field('supply-proof'));
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();
        expect(field('supply-proof'), findsNothing);
        final input = File('${tmp.path}/input.json');
        await tester.runAsync(() async {
          final deadline = DateTime.now().add(const Duration(seconds: 80));
          while (!input.existsSync()) {
            if (DateTime.now().isAfter(deadline)) {
              fail('No proof from local login');
            }
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        });
        final data = jsonDecode(input.readAsStringSync());
        input.deleteSync();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await wait(field('supply-proof'));
        expect(
          find.byWidgetPredicate(
            (w) => w is SelectableText && w.data == '配对编号 ${data["grant"]}',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('desktop-device'), findsNothing);
        await tester.enterText(field('supply-proof'), data['proof'] as String);
        await tester.pump();
        await tap(manage ? '确认设备管理授权' : '确认设备只读授权');
        await wait(field('policy-desktop-device'));
        expect(find.text('desktop-device · us'), findsOneWidget);
        if (live == null) {
          expect(find.textContaining('占用未知'), findsOneWidget);
        } else {
          expect(find.text('已上线 · 连接有效 · 无待处理派单'), findsOneWidget);
          expect(find.textContaining('指定进程的签名'), findsNothing);
        }
        expect(find.textContaining('hidden'), findsNothing);
        expect(find.textContaining('wrong-environment'), findsNothing);
        expect(find.text('允许接单 · 接单通道就绪'), findsOneWidget);
      }

      await pair(false);
      expect(find.text('暂停接单'), findsNothing);
      if (live == null) {
        await tap('下一页设备');
        await wait(find.text('回到设备首页'));
        await wait(find.text('z-9 · us'));
        expect(field('policy-desktop-device'), findsNothing);
        await tap('回到设备首页');
        await wait(field('policy-desktop-device'));
      } else {
        expect(find.text('下一页设备'), findsNothing);
      }
      await tap('断开设备授权');
      await wait(field('supply-manage'));
      await pair(true);
      Future<void> choose(String action) async {
        final button = field('supply-$action-desktop-device');
        await wait(button);
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pump();
      }

      await choose('drain');
      await tap('取消变更');
      await choose('pause');
      await tap('确认暂停接单');
      await wait(find.text('已暂停接单 · 接单通道未就绪'));
      if (live == null) {
        expect(field('supply-resume-desktop-device'), findsNothing);
        File('${tmp.path}/heartbeat').createSync();
      }
      await wait(field('supply-resume-desktop-device'));
      await choose('resume');
      await tap('确认恢复接单');
      await wait(find.text('允许接单 · 接单通道就绪'));
      if (live != null) {
        await choose('drain');
        await tap('确认排空任务');
        await wait(find.text('已要求排空 · 接单通道未就绪'));
        File('${tmp.path}/stop-worker').createSync();
        await wait(find.textContaining('离线 · '));
        expect(field('supply-resume-desktop-device'), findsNothing);
        expect(find.text('已要求排空 · 接单通道未就绪'), findsOneWidget);
        File('${tmp.path}/restart-worker').createSync();
        await wait(field('supply-resume-desktop-device'));
        expect(find.text('已上线 · 连接有效 · 无待处理派单'), findsOneWidget);
        expect(find.text('已要求排空 · 接单通道未就绪'), findsOneWidget);
        await choose('resume');
        await tap('确认恢复接单');
        await wait(find.text('允许接单 · 接单通道就绪'));
      }
      await tap('断开设备授权');
      await wait(field('supply-read'));
      expect(find.textContaining('desktop-device'), findsNothing);
      await tester.runAsync(() async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (!File('${tmp.path}/revoked').existsSync()) {
          if (DateTime.now().isAfter(deadline)) {
            fail('Provider grant not withdrawn');
          }
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
      });
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
