import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_supply_panel.dart';
import 'package:orange_desktop/contribution_settings.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory(Platform.environment['ORANGE_PAIR_WORK']!);
  final interruptJob = Platform.environment['ORANGE_TEST_INTERRUPT_JOB'] == '1';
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
        expect(RegExp(r'o[jsciw]1\.').hasMatch(launch), isFalse);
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
      Future<void> signalAndWait(String signal, String acknowledgement) async {
        File('${tmp.path}/$signal').createSync();
        await tester.runAsync(() async {
          final deadline = DateTime.now().add(const Duration(seconds: 40));
          while (!File('${tmp.path}/$acknowledgement').existsSync()) {
            if (DateTime.now().isAfter(deadline)) {
              fail('No acknowledgement for $signal');
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        });
      }

      Future<void> pair(
        bool manage, {
        bool interrupt = false,
        bool settings = false,
      }) async {
        await tester.enterText(
          field('supply-ca'),
          File('${tmp.path}/ca.pem').readAsStringSync(),
        );
        await tester.pump();
        await tap(
          settings
              ? '设置时段与最低净价'
              : interrupt
              ? '授权中断当前任务'
              : manage
              ? '管理接单策略'
              : '只读查看设备',
        );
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
        await tap(
          settings
              ? '确认供给设置授权'
              : interrupt
              ? '确认中断授权'
              : manage
              ? '确认设备管理授权'
              : '确认设备只读授权',
        );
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
        if (interruptJob && manage) {
          expect(find.text('已暂停接单 · 接单通道未就绪'), findsOneWidget);
        } else {
          expect(find.text('允许接单 · 接单通道就绪'), findsOneWidget);
        }
      }

      await pair(false, settings: true);
      expect(find.text('立即暂停'), findsNothing);
      expect(find.text('暂停接单'), findsNothing);
      Future<void> gateTap(String key) async {
        final f = field('gate-$key-desktop-device');
        await wait(f);
        await tester.ensureVisible(f);
        await tester.tap(f);
        await tester.pump();
      }

      Future<void> type(String key, String value) async {
        final f = field('gate-$key-desktop-device');
        await tester.ensureVisible(f);
        await tester.enterText(f, value);
        await tester.pump();
      }

      await gateTap('edit');
      await type('zone', 'Asia/Tokyo');
      await type('from', '00:00');
      await type('until', '24:00');
      await gateTap('review');
      await gateTap('save');
      await wait(find.textContaining('Asia/Tokyo · 时段开放'));
      await gateTap('text');
      final rate = find.descendant(
        of: find.byType(ContributionSettings).first,
        matching: find.text('编辑最低净价'),
      );
      await wait(rate);
      await tester.ensureVisible(rate);
      await tester.tap(rate);
      await tester.pump();
      await type('first', '1600');
      await type('output', '4800');
      await gateTap('rate-review');
      await gateTap('rate-save');
      await wait(field('policy-desktop-device'));
      await gateTap('text');
      await wait(find.textContaining('最低净价 输入 1600 / 输出 4800'));
      await tap('断开设备授权');
      await wait(field('supply-read'));
      await pair(false);
      expect(find.byType(ContributionSettings), findsNothing);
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
      await pair(false, interrupt: true);
      expect(find.text('设备中断授权'), findsOneWidget);
      expect(find.text('暂停接单'), findsNothing);
      expect(find.text('恢复接单'), findsNothing);
      if (live == null) {
        await tap('立即暂停');
        await tap('取消变更');
        await tap('立即暂停');
        await tap('确认立即暂停');
        await wait(find.textContaining('取消中，等待回收确认'));
        expect(find.text('立即暂停'), findsNothing);
        expect(find.textContaining('已请求取消并暂停接单'), findsOneWidget);
      } else if (interruptJob) {
        expect(find.text('立即暂停'), findsNothing);
        await signalAndWait('run-order', 'running-order');
        await tap('刷新设备');
        await wait(field('supply-interrupt-desktop-device'));
        await tap('立即暂停');
        expect(find.textContaining('未交付的任务可能没有收益'), findsOneWidget);
        await tap('确认立即暂停');
        await wait(find.textContaining('已请求取消并暂停接单'));
        await signalAndWait('cancel-order', 'order-cleaned');
        await wait(field('policy-desktop-device'));
        await tap('刷新设备');
        await wait(find.text('已暂停接单 · 接单通道未就绪'));
        expect(find.text('已上线 · 连接有效 · 无待处理派单'), findsOneWidget);
        expect(find.text('立即暂停'), findsNothing);
        expect(find.text('恢复接单'), findsNothing);
      } else {
        expect(find.text('立即暂停'), findsNothing);
      }
      await tap('断开设备授权');
      await wait(field('supply-manage'));
      await pair(true);
      expect(find.text('立即暂停'), findsNothing);
      expect(field('supply-resume-interrupt-device'), findsNothing);
      Future<void> choose(String action) async {
        final button = field('supply-$action-desktop-device');
        await wait(button);
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pump();
      }

      if (interruptJob) {
        await choose('resume');
        await tap('确认恢复接单');
        await wait(find.text('允许接单 · 接单通道就绪'));
      }
      await choose('drain');
      await tap('取消变更');
      await choose('pause');
      await tap('确认暂停接单');
      await wait(
        find.byWidgetPredicate(
          (w) =>
              w is Text &&
              w.key == const ValueKey('policy-desktop-device') &&
              w.data == '已暂停接单 · 接单通道未就绪',
        ),
      );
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
