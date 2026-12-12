import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_account_panel.dart';
import 'package:orange_desktop/src/rust/api/account.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;
import 'package:orange_desktop/src/rust/frb_generated.dart';

class DelayedAccountApi implements RustLibApi {
  final endpoints = <Completer<PersonalApiEndpoint>>[];
  final wallets = <Completer<RemoteWalletView>>[];

  @override
  Future<PersonalApiEndpoint> crateApiAccountPersonalApiEndpoint({
    required String handle,
  }) {
    final pending = Completer<PersonalApiEndpoint>();
    endpoints.add(pending);
    return pending.future;
  }

  @override
  Future<RemoteWalletView> crateApiAccountReadPersonalWallet({
    required String handle,
    required String credential,
    String? localCertificatePem,
  }) {
    final pending = Completer<RemoteWalletView>();
    wallets.add(pending);
    return pending.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
    'account retries discovery and ignores a wallet reply from an earlier key',
    (tester) async {
      final api = DelayedAccountApi();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      final keyField = find.byKey(const ValueKey('personal-account-key'));
      const endpoint = PersonalApiEndpoint(
        origin: 'https://localhost',
        allowLocalDevelopmentCertificate: false,
      );
      const wallet = RemoteWalletView(
        userId: 'user-1',
        ownerId: 'old-private-owner',
        gift: '50',
        earned: '0',
        purchased: '0',
        reservedGift: '0',
        reservedEarned: '0',
        reservedPurchased: '0',
        pendingEarned: '0',
      );
      Widget panel(String handle) => MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PersonalAccountPanel(handle: handle),
          ),
        ),
      );
      await tester.pumpWidget(panel('first'));
      await tester.tap(find.text('个人平台账户'));
      await tester.pump(const Duration(milliseconds: 300));
      api.endpoints.single.completeError(StateError('unavailable'));
      await tester.pumpAndSettle();
      expect(keyField, findsNothing);
      await tester.tap(find.text('重新核对服务地址').hitTestable());
      await tester.pump();
      expect(api.endpoints, hasLength(2));
      expect(keyField, findsNothing);
      api.endpoints.last.complete(endpoint);
      await tester.pumpAndSettle();
      await tester.enterText(keyField, 'old-key');
      await tester.pump();
      await tester.tap(find.text('读取账户'));
      await tester.pump();
      await tester.enterText(keyField, 'current-key');
      api.wallets.single.complete(wallet);
      await tester.pump();
      expect(find.textContaining('old-private-owner'), findsNothing);
      await tester.tap(find.text('读取账户'));
      await tester.pump();
      await tester.pumpWidget(panel('replacement'));
      api.wallets.last.complete(wallet);
      await tester.pump();
      expect(find.textContaining('old-private-owner'), findsNothing);
      expect(keyField, findsNothing);
      api.endpoints.last.complete(endpoint);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(keyField).controller!.text, isEmpty);
      await tester.pump(const Duration(seconds: 6));
      expect(api.wallets, hasLength(2));
    },
  );
  testWidgets(
    'failed wallet revalidation clears the balance and allows a fresh read',
    (tester) async {
      final api = DelayedAccountApi();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: PersonalAccountPanel(handle: 'host'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('个人平台账户'));
      await tester.pump(const Duration(milliseconds: 300));
      api.endpoints.single.complete(
        const PersonalApiEndpoint(
          origin: 'https://localhost',
          allowLocalDevelopmentCertificate: false,
        ),
      );
      await tester.pumpAndSettle();
      final field = find.byKey(const ValueKey('personal-account-key'));
      await tester.enterText(field, 'test-key');
      await tester.pump();
      await tester.tap(find.text('读取账户'));
      await tester.pump();
      api.wallets.single.complete(
        const RemoteWalletView(
          userId: 'user',
          ownerId: 'wallet-owner',
          gift: '12345',
          earned: '0',
          purchased: '0',
          reservedGift: '0',
          reservedEarned: '0',
          reservedPurchased: '0',
          pendingEarned: '0',
        ),
      );
      await tester.pump();
      expect(find.textContaining('12345'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      expect(api.wallets, hasLength(2));
      api.wallets.last.completeError(
        const BridgeError(
          code: 'ACCOUNT_CONNECTION_FAILED',
          correlationId: 'local',
        ),
      );
      await tester.pump();
      expect(find.textContaining('12345'), findsNothing);
      expect(find.textContaining('wallet-owner'), findsNothing);
      expect(find.textContaining('无法建立已验证的服务连接'), findsOneWidget);
      expect(tester.widget<TextField>(field).controller!.text, 'test-key');
      await tester.pump(const Duration(seconds: 6));
      expect(api.wallets, hasLength(2));
      await tester.tap(find.text('读取账户'));
      await tester.pump();
      expect(api.wallets, hasLength(3));
      api.wallets.last.completeError(
        const BridgeError(code: 'ACCOUNT_KEY_INACTIVE', correlationId: 'local'),
      );
      await tester.pump();
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    },
  );
}
