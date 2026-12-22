import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_checkout_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory(Platform.environment['ORANGE_CHECKOUT_WORK']!);
  late host.HostView session;
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_CHECKOUT_BRIDGE']!,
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
    'desktop personal checkout reads its own order after a browser return',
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
          final destination = call.arguments as String;
          expect(
            RegExp(
              r'^https://checkout\.stripe\.com/c/pay/cs_test_[a-f0-9]{32}#test$',
            ).hasMatch(destination),
            isTrue,
          );
          // Deliberately never send a merchant URL to an external browser.
          File('${tmp.path}/handoff').createSync(exclusive: true);
          return true;
        }
        expect(call.method, 'openPersonalJobLogin');
        final launch = call.arguments as String;
        expect(launch.contains('op1.'), isFalse);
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
      File('${tmp.path}/before-create').createSync();
      await file('empty');
      await tap('确认创建测试订单');
      await waitFor(key('checkout-open'));
      File('${tmp.path}/before-open').createSync();
      final order = (await file('original')).readAsStringSync();
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == '订单 $order',
        ),
        findsOneWidget,
      );
      await tap('打开测试支付页');
      await waitFor(find.text('等待商户确认'));
      await file('handoff');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      expect(find.text('等待商户确认'), findsNothing);
      await file('forged-return');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await waitFor(find.text('等待商户确认'));
      expect(find.text('服务端已确认入账'), findsNothing);
      File('${tmp.path}/after-return').createSync();
      await file('zero-credits');
      await tap('核对商户凭证');
      await waitFor(find.text('服务端已确认入账'));
      expect(key('checkout-open'), findsNothing);
      expect(key('checkout-reconcile'), findsNothing);
      await tap('只读查询原单');
      await waitFor(find.text('服务端已确认入账'));
      File('${tmp.path}/withdraw').createSync();
      await file('revoked');
      await t.pump(const Duration(seconds: 13));
      await waitFor(key('checkout-login'));
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && (w.data ?? '').contains(order),
        ),
        findsNothing,
      );
      expect(find.text('服务端已确认入账'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
    },
    timeout: const Timeout(Duration(minutes: 3)),
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
