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
import 'package:orange_desktop/delivery_dialogue.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory(Platform.environment['ORANGE_DIALOGUE_DIR']!);
  late host.HostView session;
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_DIALOGUE_LIB']!,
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
  testWidgets('real TLS review grant, guarded supplier and requester positions', (
    t,
  ) async {
    t.view.physicalSize = const Size(620, 830);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    const channel = MethodChannel('orange_agent/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var role = 'supplier';
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'openPersonalJobLogin');
      final launch = call.arguments as String;
      final uri = Uri.parse(launch);
      expect(uri.origin, 'https://127.0.0.1:43122');
      expect(uri.path, '/api/v1/auth/desktop-delivery-review');
      expect(uri.queryParameters.keys, unorderedEquals(['grant', 'verifier']));
      expect(
        uri.queryParameters['verifier'],
        matches(RegExp(r'^[a-f0-9]{64}$')),
      );
      final pending = File('${tmp.path}/pending-url')
        ..writeAsStringSync(jsonEncode(uri.queryParameters), flush: true);
      pending.renameSync('${tmp.path}/$role.json');
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Finder key(String k) => find.byKey(ValueKey(k));
    Future<void> waitFor(Finder finder) async {
      final end = DateTime.now().add(const Duration(seconds: 16));
      while (finder.evaluate().isEmpty) {
        if (DateTime.now().isAfter(end)) {
          fail('Missing review control $finder');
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
      FocusManager.instance.primaryFocus?.unfocus();
      await t.pumpAndSettle();
      await t.ensureVisible(f);
      await t.pumpAndSettle();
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
    for (final actor in ['supplier', 'requester']) {
      role = actor;
      final supply = role == 'supplier';
      await waitFor(key('supply-ca'));
      await t.pumpAndSettle();
      await t.enterText(
        key('supply-ca'),
        File('${tmp.path}/tls/ca.pem').readAsStringSync(),
      );
      await t.pump();
      await tap('交付复核');
      await waitFor(key('supply-proof'));
      final input = await file('$role.proof');
      await t.enterText(key('supply-proof'), input.readAsStringSync());
      input.deleteSync();
      await t.pump();
      await tap('确认交付复核授权');
      await waitFor(find.byType(DeliveryDialogue));
      final first = t
          .widget<DeliveryDialogue>(find.byType(DeliveryDialogue))
          .evidence;
      expect(first.party, role);
      expect(first.verified, isTrue);
      expect(key('delivery-bill'), findsOneWidget);
      expect(find.text('分账合计与实际结算一致。'), findsOneWidget);
      expect(first.state, supply ? 'awaiting_supplier' : 'answered');
      expect(first.supplierPosition, supply ? isNull : 'acknowledge_issue');
      final action = supply ? '确认存在问题' : '同意答复并结案';
      expect(find.text(supply ? '同意答复并结案' : '确认存在问题'), findsNothing);
      await tap(action);
      await tap('返回');
      await t.pumpAndSettle();
      expect(
        t
            .widget<DeliveryDialogue>(find.byType(DeliveryDialogue))
            .evidence
            .basis,
        first.basis,
      );
      await tap(action);
      await tap('确认提交决定');
      await waitFor(find.textContaining(supply ? '等待申请人确认' : '双方已结案'));
      final result = t
          .widget<DeliveryDialogue>(find.byType(DeliveryDialogue))
          .evidence;
      expect(result.ticket, first.ticket);
      expect(result.basis, isNot(first.basis));
      expect(result.charge, first.charge);
      expect(result.state, supply ? 'answered' : 'resolved');
      expect(find.text(action), findsNothing);
      await tap('断开复核授权');
      await t.pumpAndSettle();
      expect(find.byType(DeliveryDialogue), findsNothing);
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 350)),
      );
      await t.pump();
      debugPrint(
        'REVIEW_UI role=$role receipt=${result.state} noReplay=true hidden=true',
      );
    }
    await t.pumpWidget(const SizedBox());
  });
}
