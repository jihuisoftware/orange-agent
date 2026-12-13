import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_checkout_panel.dart';
import 'package:orange_desktop/personal_wallet_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory(Platform.environment['ORANGE_FUNDS_WORK']!);
  late host.HostView session;
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_FUNDS_BRIDGE']!,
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
    'unknown checkout, late duplicate credit and failed refund recover through authoritative reads',
    (t) async {
      t.view.physicalSize = const Size(1100, 1700);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      const channel = MethodChannel('orange_agent/platform');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'openPersonalTestCheckout') {
          File('${tmp.path}/unexpected-handoff').createSync();
          fail('An unknown effect must not launch checkout');
        }
        expect(call.method, 'openPersonalJobLogin');
        final launch = call.arguments as String;
        expect(launch.contains('op1.') || launch.contains('ov1.'), isFalse);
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
              child: PersonalCheckoutPanel(handle: session.handle),
            ),
          ),
        ),
      );
      await tap('个人测试充值');
      await waitFor(key('checkout-ca'));
      await t.pumpAndSettle();
      await t.enterText(
        key('checkout-ca'),
        File('${tmp.path}/ca.pem').readAsStringSync(),
      );
      await t.pump();
      await tap('单独授权测试充值');
      await waitFor(key('checkout-proof'));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      final proof = await file('confirmation');
      final data = jsonDecode(proof.readAsStringSync());
      proof.deleteSync();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await waitFor(key('checkout-proof'));
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == '配对编号 ${data["grant"]}',
        ),
        findsOneWidget,
      );
      await t.enterText(key('checkout-proof'), data['proof'] as String);
      await t.pump();
      await tap('确认测试充值配对');
      final offer = key('checkout-offer-dev-pack');
      await waitFor(offer);
      await t.ensureVisible(offer);
      await t.tap(offer);
      await t.pumpAndSettle();
      expect(find.textContaining('只创建测试订单'), findsOneWidget);

      void signal(String stage) =>
          File('${tmp.path}/$stage').createSync(exclusive: true);
      Future<void> waitIdle() async {
        final end = DateTime.now().add(const Duration(seconds: 18));
        while (find.byType(LinearProgressIndicator).evaluate().isNotEmpty) {
          if (DateTime.now().isAfter(end)) fail('financial read timed out');
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await t.pump(const Duration(milliseconds: 30));
        }
      }

      Future<void> doubleTap(Finder f) async {
        await waitFor(f);
        await t.ensureVisible(f);
        await t.pump();
        await t.tap(f);
        await t.tap(f);
        await t.pump();
      }

      await doubleTap(key('checkout-create'));
      await waitFor(key('checkout-open'));
      await doubleTap(key('checkout-open'));
      final unknown = find.text('支付会话待核对，请勿重复操作');
      await waitFor(unknown);
      final orderText = find.byWidgetPredicate(
        (w) => w is SelectableText && (w.data ?? '').startsWith('订单 '),
      );
      final original = t.widget<SelectableText>(orderText).data!.substring(3);
      expect(original, hasLength(36));
      expect(key('checkout-open'), findsNothing);
      expect(key('checkout-reconcile'), findsNothing);
      expect(key('checkout-create'), findsNothing);
      await tap('只读查询原单');
      await waitIdle();
      expect(unknown, findsOneWidget);
      signal('unknown-checked');
      await file('notice-only');
      await tap('只读查询原单');
      await waitIdle();
      expect(unknown, findsOneWidget);
      expect(find.text('服务端已确认入账'), findsNothing);
      signal('still-unknown');
      await file('credited');
      await t.pump(const Duration(seconds: 13));
      await waitFor(find.text('服务端已确认入账'));
      expect(t.widget<SelectableText>(orderText).data, '订单 $original');
      expect(key('checkout-open'), findsNothing);
      expect(File('${tmp.path}/unexpected-handoff').existsSync(), isFalse);
      await tap('断开测试充值授权');
      await waitFor(key('checkout-login'));
      signal('credit-observed');
      await file('hold');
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
      final handoff = await file('confirmation');
      final wallet = jsonDecode(handoff.readAsStringSync());
      handoff.deleteSync();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == '配对编号 ${wallet["grant"]}',
        ),
        findsOneWidget,
      );
      await t.enterText(key('activity-proof'), wallet['proof'] as String);
      await t.pump();
      await tap('确认流水只读配对');
      final total = key('activity-total');
      await waitFor(total);
      expect(t.widget<SelectableText>(total).data, '7200');
      expect(find.text('冻结合计 1800，其中退款冻结 1800。'), findsOneWidget);
      expect(find.text('购买入账'), findsOneWidget);
      expect(find.text('退款冻结'), findsOneWidget);
      await tap('退款状态');
      await waitFor(key('activity-page-refunds'));
      expect(find.textContaining('商户处理中'), findsOneWidget);
      signal('hold-observed');
      await file('restored');
      await t.pump(const Duration(seconds: 9));
      await waitFor(find.text('退款处理结果'));
      expect(t.widget<SelectableText>(total).data, '9000');
      expect(find.text('冻结合计 0，其中退款冻结 0。'), findsOneWidget);
      expect(find.textContaining('退款失败'), findsNWidgets(2));
      expect(find.text('退款处理结果'), findsOneWidget);
      await tap('退款处理结果');
      await t.pumpAndSettle();
      expect(find.text('购买可用  +1800'), findsOneWidget);
      expect(find.text('购买退款冻结  -1800'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == '购买订单 $original',
        ),
        findsOneWidget,
      );
      signal('revoke');
      await file('revoked');
      await t.pump(const Duration(seconds: 9));
      await waitFor(find.text('钱包流水授权已失效，请重新登录。'));
      expect(total, findsNothing);
      expect(find.text('退款处理结果'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    },
    timeout: const Timeout(Duration(minutes: 4)),
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
