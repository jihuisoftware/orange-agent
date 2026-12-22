import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_identity.dart';
import 'package:orange_desktop/personal_wallet_panel.dart';
import 'package:orange_desktop/src/rust/api/account.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;
import 'package:orange_desktop/src/rust/api/personal_jobs.dart';
import 'package:orange_desktop/src/rust/api/personal_wallet.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class Reader implements RustLibApi {
  PersonalIdentity? other;
  int reads = 0, retired = 0;
  bool wrong = false, denied = false;
  String owner = 'personal';
  Completer<WalletActivityPage>? delayed;
  final requests = <(String, String?)>[];
  @override
  Future<PersonalApiEndpoint> crateApiAccountPersonalApiEndpoint({
    required String handle,
  }) async => const PersonalApiEndpoint(
    origin: 'https://local.invalid',
    allowLocalDevelopmentCertificate: false,
  );
  @override
  Future<JobLogin> crateApiPersonalWalletBeginActivityLogin({
    required String handle,
    String? localCertificatePem,
  }) async {
    const id = '5f5d9997-e68a-428d-9638-d447f06b8352';
    return JobLogin(
      pairingId: id,
      pairingHandle: 'local',
      loginUrl:
          'https://local.invalid/api/v1/auth/desktop-${wrong ? "test-checkout" : "wallet-activity"}?grant=$id&verifier=${"a" * 64}',
    );
  }

  @override
  Future<int> crateApiPersonalWalletConfirmActivityLogin({
    required String handle,
    required String pairingHandle,
    required String proof,
  }) async {
    expect(proof, 'a' * 32);
    expect(pairingHandle, 'local');
    return 600;
  }

  @override
  Future<void> crateApiPersonalWalletDisconnectActivityLogin({
    required String handle,
    required String pairingHandle,
  }) async {
    retired++;
  }

  WalletActivityPage result(String category, String? after) =>
      WalletActivityPage(
        scope: 'wallet:activity',
        userId: 'alice',
        ownerId: owner,
        category: category,
        balances: const ActivityBalance(
          gift: '9007199254740993',
          earned: '34',
          purchased: '71',
          reservedGift: '3',
          reservedEarned: '7',
          reservedPurchased: '120',
          pendingEarned: '98',
          refundHeld: '100',
        ),
        data: category == 'refunds'
            ? []
            : [
                WalletMovement(
                  reference: after == null ? 'first' : 'last',
                  recordedUnix: '1789211172',
                  kind: 'settlement',
                  changes: const [
                    ActivityChange(bucket: 'gift:reserved', delta: '-100'),
                    ActivityChange(bucket: 'earned:reserved', delta: '-80'),
                    ActivityChange(bucket: 'earned:available', delta: '58'),
                  ],
                  netMicrocredits: '-122',
                  relatedReference: 'hold',
                ),
              ],
        nextCursor: after == null && category == 'all' ? 'first' : null,
      );
  @override
  Future<WalletActivityPage> crateApiPersonalWalletReadWalletActivity({
    required String handle,
    required String pairingHandle,
    required String category,
    String? after,
  }) async {
    expect(pairingHandle, 'local');
    reads++;
    requests.add((category, after));
    if (denied) {
      throw const BridgeError(
        code: 'ACCOUNT_KEY_INACTIVE',
        correlationId: 'none',
      );
    }
    if (delayed != null) return delayed!.future;
    return result(category, after);
  }

  @override
  dynamic noSuchMethod(Invocation intent) => super.noSuchMethod(intent);
}

void main() {
  Finder key(String value) => find.byKey(ValueKey(value));
  Future<void> tap(WidgetTester t, String label) async {
    final f = find.text(label);
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pump();
  }

  Future<Reader> start(
    WidgetTester t, {
    bool wrong = false,
    bool conflict = false,
    double scale = 1,
  }) async {
    final api = Reader()..wrong = wrong;
    if (conflict) api.other = (userId: 'another', ownerId: 'other');
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    const channel = MethodChannel('orange_agent/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'openPersonalJobLogin');
      expect(call.arguments, contains('desktop-wallet-activity?'));
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await t.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(scale)),
          child: Scaffold(
            body: SingleChildScrollView(
              child: PersonalWalletPanel(
                handle: 'host',
                otherIdentity: () => api.other,
              ),
            ),
          ),
        ),
      ),
    );
    await tap(t, '个人钱包流水');
    await t.pumpAndSettle();
    await tap(t, '只读查看钱包流水');
    await t.pumpAndSettle();
    if (wrong) return api;
    expect(api.reads, 0);
    await t.enterText(key('activity-proof'), 'a' * 32);
    await tap(t, '确认流水只读配对');
    await t.pumpAndSettle();
    return api;
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump();
  }

  testWidgets(
    'exact balance, pending excluded, refund hold counted once and query cursors stay scoped',
    (t) async {
      final api = await start(t);
      expect(
        t.widget<SelectableText>(key('activity-total')).data,
        '9007199254741098',
      );
      expect(find.text('冻结合计 130，其中退款冻结 100。'), findsOneWidget);
      expect(find.text('供给收益待确认 98，尚不可用。'), findsOneWidget);
      await tap(t, '任务结算');
      await t.pumpAndSettle();
      expect(find.text('赠送冻结  -100'), findsOneWidget);
      expect(find.text('供给收益可用  +58'), findsOneWidget);
      await tap(t, '更早的流水');
      await t.pumpAndSettle();
      expect(key('movement-last'), findsOneWidget);
      await tap(t, '退款状态');
      await t.pumpAndSettle();
      expect(find.text('暂无退款记录。'), findsOneWidget);
      expect(find.text('上一页流水'), findsNothing);
      expect(api.requests, [
        ('all', null),
        ('all', 'first'),
        ('refunds', null),
      ]);
      await close(t);
      expect(api.retired, 1);
    },
  );
  testWidgets('a different pairing route is refused before launching', (
    t,
  ) async {
    final api = await start(t, wrong: true);
    expect(api.retired, 1);
    expect(api.reads, 0);
    expect(key('activity-proof'), findsNothing);
    await close(t);
  });
  testWidgets('an existing panel under another owner prevents display', (
    t,
  ) async {
    final api = await start(t, conflict: true);
    expect(find.text(accountConflict), findsOneWidget);
    expect(key('activity-total'), findsNothing);
    expect(api.retired, 1);
    await close(t);
  });
  testWidgets(
    'identity change during refresh removes the entire financial view',
    (t) async {
      final api = await start(t)
        ..owner = 'different';
      await t.pump(const Duration(seconds: 9));
      await t.pumpAndSettle();
      expect(key('activity-total'), findsNothing);
      expect(api.retired, 1);
      expect(find.text(accountConflict), findsOneWidget);
      await close(t);
    },
  );
  testWidgets('late data cannot return after hiding the application', (
    t,
  ) async {
    final api = await start(t)
      ..delayed = Completer<WalletActivityPage>();
    await t.pump(const Duration(seconds: 9));
    expect(api.reads, 2);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    api.delayed!.complete(api.result('all', null));
    await t.pump();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(key('activity-total'), findsNothing);
    expect(api.retired, 1);
    await close(t);
  });
  testWidgets('narrow view with large type still clears revoked balances', (
    t,
  ) async {
    await t.binding.setSurfaceSize(const Size(350, 560));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final api = await start(t, scale: 1.65)
      ..denied = true;
    expect(key('activity-total'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pump(const Duration(seconds: 9));
    await t.pumpAndSettle();
    expect(key('activity-total'), findsNothing);
    expect(api.retired, 1);
    await close(t);
  });
}
