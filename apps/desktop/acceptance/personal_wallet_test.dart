import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_wallet_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory(Platform.environment['ORANGE_ACTIVITY_WORK']!);
  late host.HostView session;
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_ACTIVITY_BRIDGE']!,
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
    'wallet activity preserves exact balances, cursors, refund source and revocation',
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
        expect(launch.contains('ov1.'), isFalse);
        final pending = File('${tmp.path}/url.pending')
          ..writeAsStringSync(launch, flush: true);
        pending.renameSync('${tmp.path}/url');
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      Finder key(String k) => find.byKey(ValueKey(k));
      Future<void> waitFor(Finder finder) async {
        final end = DateTime.now().add(const Duration(seconds: 24));
        while (finder.evaluate().isEmpty) {
          if (DateTime.now().isAfter(end)) {
            fail('Missing order control $finder');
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
              child: PersonalWalletPanel(handle: session.handle),
            ),
          ),
        ),
      );
      await tap('个人钱包流水');
      await waitFor(key('activity-ca'));
      await t.pumpAndSettle();
      await t.enterText(
        key('activity-ca'),
        File('${tmp.path}/ca.pem').readAsStringSync(),
      );
      await t.pump();
      await tap('只读查看钱包流水');
      await waitFor(key('activity-proof'));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      final proof = await file('confirmation');
      final data = jsonDecode(proof.readAsStringSync());
      proof.deleteSync();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await waitFor(key('activity-proof'));
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == '配对编号 ${data["grant"]}',
        ),
        findsOneWidget,
      );
      await t.enterText(key('activity-proof'), data['proof'] as String);
      await t.pump();
      await tap('确认流水只读配对');
      await waitFor(key('activity-total'));
      expect(
        t.widget<SelectableText>(key('activity-total')).data,
        '9007199254741793',
      );
      expect(find.text('冻结合计 100，其中退款冻结 100。'), findsOneWidget);
      final first = key('movement-${data["first"]}');
      final last = key('movement-${data["last"]}');
      expect(first, findsOneWidget);
      expect(last, findsNothing);
      await tap('更早的流水');
      await waitFor(last);
      expect(first, findsNothing);
      await tap('上一页流水');
      await waitFor(first);
      await tap('退款状态');
      await waitFor(key('activity-page-refunds'));
      await waitFor(find.textContaining('退款已取消'));
      await t.pumpAndSettle();
      expect(find.text('退款冻结'), findsNWidgets(4));
      expect(find.text('退款处理结果'), findsNWidgets(3));
      expect(find.textContaining('已退款'), findsNWidgets(2));
      expect(find.textContaining('退款失败'), findsNWidgets(2));
      expect(find.textContaining('结果待核对'), findsOneWidget);
      final row = key('movement-${data["failed"]}');
      await t.ensureVisible(row);
      await t.pumpAndSettle();
      await t.tap(find.descendant(of: row, matching: find.text('退款处理结果')));
      await t.pumpAndSettle();
      expect(find.text('购买可用  +100'), findsOneWidget);
      expect(find.text('购买退款冻结  -100'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == '购买订单 ${data["order"]}',
        ),
        findsOneWidget,
      );
      File('${tmp.path}/withdraw').createSync();
      await file('revoked');
      await t.pump(const Duration(seconds: 9));
      await waitFor(find.text('钱包流水授权已失效，请重新登录。'));
      expect(key('activity-total'), findsNothing);
      expect(row, findsNothing);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is SelectableText &&
              (w.data ?? '').contains(data['order'] as String),
        ),
        findsNothing,
      );
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    },
    timeout: const Timeout(Duration(minutes: 3)),
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
