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
import 'package:orange_desktop/supply_statement_view.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory(Platform.environment['ORANGE_STATEMENT_WORK']!);
  late host.HostView session;
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_STATEMENT_BRIDGE']!,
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
    'real signed-in statement distinguishes failed, cancelled and pending, then clears revoked data',
    (t) async {
      t.view.physicalSize = const Size(1100, 1700);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      const channel = MethodChannel('orange_agent/platform');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'openPersonalJobLogin');
        final launch = call.arguments as String;
        expect(launch.contains('oh1.'), isFalse);
        final pending = File('${tmp.path}/url.pending')
          ..writeAsStringSync(launch, flush: true);
        pending.renameSync('${tmp.path}/url');
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      Finder key(String k) => find.byKey(ValueKey(k));
      Future<void> waitFor(Finder finder) async {
        final end = DateTime.now().add(const Duration(seconds: 16));
        while (finder.evaluate().isEmpty) {
          if (DateTime.now().isAfter(end)) {
            fail('Missing statement control $finder');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await t.pump(const Duration(milliseconds: 40));
        }
      }

      Future<void> tap(String label) async {
        final f = find.text(label);
        await waitFor(f);
        await t.ensureVisible(f);
        await t.tap(f);
        await t.pump();
      }

      Future<File> file(String name) async {
        final f = File('${tmp.path}/$name');
        await t.runAsync(() async {
          final end = DateTime.now().add(const Duration(seconds: 70));
          while (!f.existsSync()) {
            if (DateTime.now().isAfter(end)) {
              fail('Local driver did not respond');
            }
            await Future<void>.delayed(const Duration(milliseconds: 35));
          }
        });
        return f;
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: PersonalSupplyPanel(handle: session.handle),
            ),
          ),
        ),
      );
      await tap('个人供给设备');
      await waitFor(key('supply-ca'));
      await t.pumpAndSettle();
      await t.enterText(
        key('supply-ca'),
        File('${tmp.path}/ca.pem').readAsStringSync(),
      );
      await t.pump();
      await tap('查看收益与失败任务');
      await waitFor(key('supply-proof'));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      final input = await file('confirmation');
      final data = jsonDecode(input.readAsStringSync());
      input.deleteSync();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await waitFor(key('supply-proof'));
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == '配对编号 ${data["grant"]}',
        ),
        findsOneWidget,
      );
      expect(find.byType(SupplyStatementView), findsNothing);
      await t.enterText(key('supply-proof'), data['proof'] as String);
      await t.pump();
      await tap('确认账单只读授权');
      await waitFor(find.byType(SupplyStatementView));
      expect(t.widget<Text>(key('statement-available')).data, '0 微积分');
      expect(t.widget<Text>(key('statement-reserved')).data, '0 微积分');
      expect(
        t.widget<Text>(key('statement-pending')).data,
        '${data["pending"]} 微积分',
      );
      expect(find.text('已入账'), findsNothing);
      expect(find.text('待确认'), findsOneWidget);
      expect(find.text('执行失败'), findsOneWidget);
      expect(find.text('已取消'), findsOneWidget);
      expect(find.textContaining('不可提现'), findsOneWidget);
      expect(find.text('立即暂停'), findsNothing);
      expect(find.text('刷新设备'), findsNothing);
      for (final ref in data['references']) {
        expect(
          find.byWidgetPredicate(
            (w) => w is SelectableText && w.data == '明细编号 $ref',
          ),
          findsOneWidget,
        );
      }
      await tap('失败与取消');
      await waitFor(find.text('执行失败'));
      expect(find.text('已取消'), findsOneWidget);
      expect(find.text('待确认'), findsNothing);
      expect(
        t.widget<Text>(key('statement-pending')).data,
        '${data["pending"]} 微积分',
      );
      await tap('已交付');
      await waitFor(find.text('待确认'));
      expect(find.text('执行失败'), findsNothing);
      expect(find.text('已取消'), findsNothing);
      File('${tmp.path}/withdraw').createSync();
      await file('revoked');
      await t.pump(const Duration(seconds: 6));
      await waitFor(find.text('账单授权已失效，请重新登录。'));
      expect(find.byType(SupplyStatementView), findsNothing);
      expect(find.textContaining('明细编号'), findsNothing);
      expect(key('statement-pending'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    },
    timeout: const Timeout(Duration(minutes: 3)),
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
