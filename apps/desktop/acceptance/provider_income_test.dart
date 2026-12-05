import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_account_panel.dart';
import 'package:orange_desktop/src/rust/api/account.dart' as account;
import 'package:orange_desktop/src/rust/api/host.dart' as api;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final root = Platform.environment['ORANGE_TEST_ACCOUNT_DIRECTORY']!;
  final facts = jsonDecode(File('$root/income.json').readAsStringSync());
  final own = facts['own'];
  final credential = facts['credential'] as String;
  final ca = File('$root/ca.pem').readAsStringSync();
  late api.HostView host;
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_TEST_ACCOUNT_LIBRARY']!,
      ),
    );
    host = await api.initializeHost(
      applicationDataDirectory: Directory('$root/host')
          .resolveSymbolicLinksSync(),
    );
  });
  tearDownAll(() async {
    await api.closeHost(handle: host.handle);
    RustLib.dispose();
  });
  test('Rust bridge reads the original supplier settlement and rejects a foreign cursor', () async {
    final page = await account.readProviderEarnings(
      handle: host.handle,
      credential: credential,
      localCertificatePem: ca,
      limit: 1,
    );
    expect(page.ownerId, own['owner']);
    expect(page.userId, own['user']);
    expect(page.data.single.jobId, own['job']);
    expect(page.data.single.units, own['units']);
    expect(page.data.single.state, 'pending');
    final next = await account.readProviderEarnings(
      handle: host.handle,
      credential: credential,
      localCertificatePem: ca,
      after: page.data.single.jobId,
      limit: 1,
    );
    expect(next.data, isEmpty);
    await expectLater(
      account.readProviderEarnings(
        handle: host.handle,
        credential: credential,
        localCertificatePem: ca,
        after: facts['foreign_job'] as String,
        limit: 1,
      ),
      throwsA(
        isA<api.BridgeError>().having(
          (e) => e.code,
          'code',
          'ACCOUNT_CURSOR_INVALID',
        ),
      ),
    );
  });
  testWidgets(
    'visible provider earnings are cleared on live credential revocation',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: PersonalAccountPanel(handle: host.handle),
            ),
          ),
        ),
      );
      Future<void> visible(Finder finder) async {
        final until = DateTime.now().add(const Duration(seconds: 20));
        while (finder.evaluate().isEmpty) {
          if (DateTime.now().isAfter(until)) {
            fail('Income panel did not reach the expected state');
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 75)),
          );
          await tester.pump(const Duration(milliseconds: 400));
        }
      }

      await tester.tap(find.text('个人平台账户'));
      await tester.pump();
      await visible(find.text('本机开发证书'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('本机开发证书'));
      await tester.pumpAndSettle();
      final certificate = find.byKey(const ValueKey('personal-account-ca'));
      final key = find.byKey(const ValueKey('personal-account-key'));
      await tester.ensureVisible(certificate);
      await tester.enterText(certificate, ca);
      final choices = find.byKey(const ValueKey('personal-account-scope'));
      await tester.ensureVisible(choices);
      await tester.tap(choices);
      await tester.pumpAndSettle();
      await tester.tap(find.text('供给收益').last);
      await tester.pumpAndSettle();
      expect(tester.widget<DropdownButton<String>>(choices).value, 'earnings');
      await tester.ensureVisible(key);
      await tester.enterText(key, credential);
      await tester.pump();
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '读取账户'))
            .onPressed,
        isNotNull,
      );
      await tester.ensureVisible(find.text('读取账户'));
      await tester.tap(find.text('读取账户'));
      final amount = find.text('${own['units']} 微积分 · 待确认');
      await visible(amount);
      expect(find.text('作业 ${own['job']}'), findsOneWidget);
      expect(find.text('作业 ${facts['foreign_job']}'), findsNothing);
      File('$root/income-shown').writeAsStringSync('shown');
      await visible(find.text('收益密钥已失效，请重新登记供给收益密钥。'));
      expect(amount, findsNothing);
      expect(find.text('作业 ${own['job']}'), findsNothing);
      expect(tester.widget<TextField>(key).controller!.text, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
