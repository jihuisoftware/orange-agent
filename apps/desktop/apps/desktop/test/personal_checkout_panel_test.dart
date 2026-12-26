import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_checkout_panel.dart';
import 'package:orange_desktop/checkout_amount.dart';
import 'package:orange_desktop/ledger_amount.dart';
import 'package:orange_desktop/personal_identity.dart';
import 'package:orange_desktop/src/rust/api/account.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;
import 'package:orange_desktop/src/rust/api/personal_checkout.dart';
import 'package:orange_desktop/src/rust/api/personal_jobs.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class SandboxApi implements RustLibApi {
  static final pack = CheckoutOffer(
    offerId: 'dev-pack',
    currency: 'usd',
    amountMinor: '500',
    microcredits: usdSandbox ? '5000000' : '9000',
  );
  List<CheckoutOffer> packs = [pack];
  int redemptions = 0;
  @override
  Future<String> crateApiPersonalCheckoutRedeemComputeCard({
    required String handle,
    required String pairingHandle,
    required String confirmation,
    required String code,
  }) async {
    expect(confirmation, 'ticket');
    expect(code, 'OC-${'A' * 32}');
    redemptions++;
    return '10000000';
  }

  int creates = 0,
      opens = 0,
      reads = 0,
      cancels = 0,
      reconciles = 0,
      retired = 0;
  String state = 'created',
      owner = 'personal',
      url = 'https://checkout.stripe.com/c/pay/cs_test_Example1#opaque';
  bool paused = false;
  bool revoked = false, wrongRoute = false, unknown = false;
  bool lostCreate = false;
  int recoveryReads = 0;
  Completer<CheckoutReply>? delayed;
  PersonalIdentity? other;
  final destinations = <String>[];
  CheckoutRecord get record =>
      CheckoutRecord(orderId: 'order-1', offer: pack, state: state);

  @override
  Future<PersonalApiEndpoint> crateApiAccountPersonalApiEndpoint({
    required String handle,
  }) async => const PersonalApiEndpoint(
    origin: 'https://personal.invalid',
    allowLocalDevelopmentCertificate: false,
  );
  @override
  Future<JobLogin> crateApiPersonalCheckoutBeginCheckoutLogin({
    required String handle,
    String? localCertificatePem,
  }) async {
    const id = '5f5d9997-e68a-428d-9638-d447f06b8352';
    return JobLogin(
      pairingId: id,
      pairingHandle: 'ref',
      loginUrl:
          'https://personal.invalid/api/v1/auth/desktop-${wrongRoute ? "text-order" : "test-checkout"}?grant=$id&verifier=${"a" * 64}',
    );
  }

  @override
  Future<int> crateApiPersonalCheckoutConfirmCheckoutLogin({
    required String handle,
    required String pairingHandle,
    required String proof,
  }) async {
    expect(proof, 'a' * 32);
    expect(pairingHandle, 'ref');
    return 600;
  }

  @override
  Future<void> crateApiPersonalCheckoutDisconnectCheckoutLogin({
    required String handle,
    required String pairingHandle,
  }) async {
    retired++;
  }

  @override
  Future<CheckoutPage> crateApiPersonalCheckoutReadCheckoutStatusCatalog({
    required String handle,
    required String pairingHandle,
    String? after,
  }) async => CheckoutPage(
    spendingPaused: paused,
    restrictedOrders: paused && creates > 0 ? [record.orderId] : [],
    userId: 'alice',
    ownerId: owner,
    merchantId: 'acct_merchant',
    confirmation: 'ticket',
    offers: packs,
    orders: [if (creates > 0) record],
  );
  @override
  Future<CheckoutRecord> crateApiPersonalCheckoutCreateTestCheckout({
    required String handle,
    required String pairingHandle,
    required String confirmation,
    required CheckoutOffer offer,
  }) async {
    creates++;
    expect(confirmation, 'ticket');
    expect(offer, pack);
    if (lostCreate) {
      throw const BridgeError(
        code: 'CHECKOUT_CREATION_PENDING',
        correlationId: 'lost',
      );
    }
    return record;
  }

  @override
  Future<CheckoutRecord> crateApiPersonalCheckoutReadUnconfirmedTestCheckout({
    required String handle,
    required String pairingHandle,
  }) async {
    recoveryReads++;
    if (revoked) {
      throw const BridgeError(
        code: 'ACCOUNT_KEY_INACTIVE',
        correlationId: 'revoked',
      );
    }
    if (recoveryReads == 1) {
      throw const BridgeError(
        code: 'CHECKOUT_CREATION_PENDING',
        correlationId: 'race',
      );
    }
    return record;
  }

  @override
  Future<CheckoutRecord> crateApiPersonalCheckoutReadTestCheckout({
    required String handle,
    required String pairingHandle,
    required String orderId,
  }) async {
    reads++;
    expect(orderId, 'order-1');
    if (revoked) {
      throw const BridgeError(code: 'ACCOUNT_KEY_INACTIVE', correlationId: 'x');
    }
    return record;
  }

  @override
  Future<CheckoutReply> crateApiPersonalCheckoutOpenTestCheckout({
    required String handle,
    required String pairingHandle,
    required String orderId,
  }) async {
    opens++;
    expect(orderId, 'order-1');
    if (delayed != null) return delayed!.future;
    if (unknown) {
      state = 'unknown';
      throw const BridgeError(code: 'CHECKOUT_UNCONFIRMED', correlationId: 'x');
    }
    state = 'open';
    return CheckoutReply(record: record, checkoutUrl: url);
  }

  @override
  Future<CheckoutRecord> crateApiPersonalCheckoutCancelTestCheckout({
    required String handle,
    required String pairingHandle,
    required String orderId,
  }) async {
    expect(orderId, 'order-1');
    cancels++;
    state = 'cancelled';
    return record;
  }

  @override
  Future<CheckoutRecord> crateApiPersonalCheckoutReconcileTestCheckout({
    required String handle,
    required String pairingHandle,
    required String orderId,
  }) async {
    expect(orderId, 'order-1');
    reconciles++;
    state = 'credited';
    return record;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Finder key(String id) => find.byKey(ValueKey('checkout-$id'));
  Future<void> tap(WidgetTester t, Finder target) async {
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    await t.tap(target);
    await t.pump();
  }

  Future<SandboxApi> start(
    WidgetTester t, {
    bool wrong = false,
    bool paused = false,
    bool conflict = false,
    List<CheckoutOffer>? offers,
  }) async {
    final api = SandboxApi()..wrongRoute = wrong;
    if (paused) {
      api.paused = true;
      api.creates = 1;
      api.state = 'credited';
    }
    if (offers != null) api.packs = offers;
    if (conflict) api.other = (userId: 'other', ownerId: 'different');
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    const channel = MethodChannel('orange_agent/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'openPersonalTestCheckout') {
        api.destinations.add(call.arguments as String);
        return true;
      }
      expect(call.method, 'openPersonalJobLogin');
      expect(call.arguments, contains('desktop-test-checkout?'));
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PersonalCheckoutPanel(
              handle: 'host',
              otherIdentity: () => api.other,
            ),
          ),
        ),
      ),
    );
    await tap(t, find.text('个人测试充值'));
    await t.pumpAndSettle();
    await tap(t, key('login'));
    await t.pumpAndSettle();
    if (wrong) return api;
    await t.enterText(key('proof'), 'a' * 32);
    await tap(t, find.text('确认测试充值配对'));
    await t.pumpAndSettle();
    return api;
  }

  Future<void> create(WidgetTester t, SandboxApi api) async {
    await tap(t, key('offer-dev-pack'));
    await t.pumpAndSettle();
    expect(api.creates, 0);
    expect(api.opens, 0);
    await tap(t, key('create'));
    await t.pumpAndSettle();
    expect(api.creates, 1);
    expect(api.opens, 0);
    expect(api.destinations, isEmpty);
  }

  Future<void> dispose(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump();
  }

  test('USD ledger is exact including sub-cent amounts and signed deltas', () {
    expect(usdAmount('-1'), '-USD 0.000001');
    expect(usdAmount('10000000'), 'USD 10.000000');
    expect(ledgerInput('0.000019', usd: true), '19');
    expect(
      ledgerInput('9223372036854.775807', usd: true),
      '9223372036854775807',
    );
    for (final bad in [
      '9223372036854.775808',
      '01',
      '1e2',
      '1.0000001',
      '-1',
      '1.',
    ]) {
      expect(ledgerInput(bad, usd: true), isNull);
    }
    expect(ledgerInput('9.5', usd: false), isNull);
  });

  testWidgets('a voucher uses the paired account without a merchant checkout', (
    t,
  ) async {
    final api = await start(t, offers: []);
    if (!usdSandbox) {
      expect(key('card-code'), findsNothing);
    } else {
      await t.enterText(key('card-code'), 'bad');
      await tap(t, key('card-redeem'));
      expect(api.redemptions, 0);
      await t.enterText(key('card-code'), 'OC-${'a' * 32}');
      await tap(t, key('card-redeem'));
      await t.pumpAndSettle();
      expect(api.redemptions, 1);
      expect(find.textContaining('USD 10.000000'), findsOneWidget);
      expect(t.widget<TextField>(key('card-code')).controller!.text, isEmpty);
      expect(api.destinations, isEmpty);
      expect(api.creates, 0);
    }
    await dispose(t);
  });

  test('six approved currencies retain integer precision', () {
    for (final tag in ['usd', 'eur', 'cny', 'hkd', 'sgd']) {
      expect(checkoutAmount(tag, '5'), '${tag.toUpperCase()} 0.05');
    }
    expect(checkoutAmount('usd', '500'), 'USD 5.00');
    expect(checkoutAmount('jpy', '500'), 'JPY 500');
    expect(
      checkoutAmount('usd', '9223372036854775807'),
      'USD 92233720368547758.07',
    );
    expect(checkoutAmount('xxx', '5'), 'XXX 5 最小货币单位');
    for (final bad in ['-1', '01', '0.99', '1e3', '9223372036854775808']) {
      expect(() => checkoutAmount('usd', bad), throwsFormatException);
    }
  });
  testWidgets(
    usdSandbox
        ? 'a mixed currency catalog cannot create a USD order'
        : 'switching currency clears prior approval and cannot create an order',
    (t) async {
      final api = await start(
        t,
        offers: [
          SandboxApi.pack,
          const CheckoutOffer(
            offerId: 'yen',
            currency: 'jpy',
            amountMinor: '500',
            microcredits: '2000',
          ),
          const CheckoutOffer(
            offerId: 'not-enabled',
            currency: 'xxx',
            amountMinor: '1',
            microcredits: '1',
          ),
        ],
      );
      expect(key('offer-not-enabled'), findsNothing);
      if (usdSandbox) {
        expect(api.retired, 1);
        expect(find.textContaining('报价与美元账本不一致'), findsOneWidget);
        expect(key('offer-dev-pack'), findsNothing);
        expect(key('currency-jpy'), findsNothing);
        expect(key('create'), findsNothing);
      } else {
        await tap(t, key('offer-dev-pack'));
        expect(key('create'), findsOneWidget);
        await tap(t, key('currency-jpy'));
        expect(key('create'), findsNothing);
        expect(key('offer-dev-pack'), findsNothing);
        expect(find.text('JPY 500 · 2000 测试微积分'), findsOneWidget);
      }
      expect(api.creates, 0);
      expect(api.opens, 0);
      await dispose(t);
    },
  );

  testWidgets(
    'chargeback keeps prior records readable and pauses purchase controls',
    (t) async {
      final api = await start(t, paused: true);
      expect(find.textContaining('已暂停充值'), findsOneWidget);
      expect(key('offer-dev-pack'), findsNothing);
      await tap(t, find.text('支付争议核对中'));
      await t.pumpAndSettle();
      expect(api.reads, 1);
      expect(find.textContaining('这笔订单正在核对'), findsOneWidget);
      expect(key('open'), findsNothing);
      expect(api.opens, 0);
      await dispose(t);
    },
  );
  if (usdSandbox) {
    testWidgets('one extra microdollar closes the quote before approval', (
      t,
    ) async {
      final api = await start(
        t,
        offers: const [
          CheckoutOffer(
            offerId: 'dev-pack',
            currency: 'usd',
            amountMinor: '500',
            microcredits: '5000001',
          ),
        ],
      );
      expect(find.textContaining('报价与美元账本不一致'), findsOneWidget);
      expect(key('offer-dev-pack'), findsNothing);
      expect((api.retired, api.creates, api.opens), (1, 0, 0));
      await dispose(t);
    });
  }

  test('refund input does not round fractional yen or cents', () {
    expect(checkoutMinorInput('usd', '1.25'), '125');
    expect(checkoutMinorInput('usd', '1.2'), '120');
    expect(checkoutMinorInput('jpy', '500'), '500');
    for (final invalid in [
      '0',
      '00',
      '01',
      '1.0',
      '-1',
      '1e2',
      '2.001',
      '100000000',
    ]) {
      expect(checkoutMinorInput('jpy', invalid), isNull);
    }
    expect(checkoutMinorInput('usd', '0.001'), isNull);
  });

  testWidgets('regional terms show the exact local breakdown before purchase', (
    t,
  ) async {
    final api = await start(
      t,
      offers: const [
        CheckoutOffer(
          offerId: 'yen',
          currency: 'jpy',
          amountMinor: '500',
          microcredits: '9000',
          regional: CheckoutRate(
            region: 'jp',
            sku: 'personal',
            entityId: 'fixture',
            channel: 'stripe_test',
            product: 'hosted_inference',
            baseUsdMinor: '500',
            fxSource: 'fixture_v1',
            fxNum: '9',
            fxDen: '10',
            taxMinor: '40',
            fxFeeMinor: '10',
            startsUnix: '1800000000',
            expiresUnix: '1800000300',
          ),
        ),
      ],
    );
    if (usdSandbox) {
      expect(find.textContaining('报价与美元账本不一致'), findsOneWidget);
      expect(key('offer-yen'), findsNothing);
      expect(key('snapshot'), findsNothing);
      expect(api.retired, 1);
    } else {
      await tap(t, key('offer-yen'));
      expect(key('snapshot'), findsOneWidget);
      expect(find.textContaining('换算后 JPY 450'), findsOneWidget);
      expect(find.textContaining('税费 JPY 40 · 换汇费 JPY 10'), findsOneWidget);
      expect(find.textContaining('合计 JPY 500'), findsOneWidget);
    }
    expect(api.creates, 0);
    expect(api.opens, 0);
    await dispose(t);
  });

  testWidgets(
    'lost checkout creation only offers an explicit read of the same order',
    (t) async {
      final api = await start(t)
        ..lostCreate = true;
      await create(t, api);
      await t.pump(const Duration(seconds: 25));
      expect(api.recoveryReads, 0);
      expect(key('offer-dev-pack'), findsNothing);
      expect(key('open'), findsNothing);
      await tap(t, key('recover-create'));
      await t.pumpAndSettle();
      expect(find.textContaining('原单暂时无法确认'), findsOneWidget);
      expect(key('create'), findsNothing);
      api.state = 'open';
      await tap(t, key('recover-create'));
      await t.pumpAndSettle();
      expect(find.text('订单 order-1'), findsOneWidget);
      expect(key('recover-create'), findsNothing);
      expect(key('open'), findsOneWidget);
      expect(
        (api.creates, api.recoveryReads, api.opens, api.reconciles),
        (1, 2, 0, 0),
      );
      expect(api.destinations, isEmpty);
      await dispose(t);
    },
  );

  testWidgets(
    'revoking the grant prevents recovery from showing the old order',
    (t) async {
      final api = await start(t)
        ..lostCreate = true;
      await create(t, api);
      api.revoked = true;
      await tap(t, key('recover-create'));
      await t.pumpAndSettle();
      expect(find.text('订单 order-1'), findsNothing);
      expect(key('recover-create'), findsNothing);
      expect(api.retired, 1);
      expect((api.creates, api.opens), (1, 0));
      await dispose(t);
    },
  );

  testWidgets(
    'return only reads the original order, never credits or opens another page',
    (t) async {
      final api = await start(t);
      await create(t, api);
      await tap(t, key('open'));
      await t.pumpAndSettle();
      expect(api.destinations, [api.url]);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      expect(find.text('等待商户确认'), findsNothing);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(api.reads, 1);
      expect(api.reconciles, 0);
      expect(api.opens, 1);
      expect(find.text('服务端已确认入账'), findsNothing);
      await tap(t, key('reconcile'));
      await t.pumpAndSettle();
      expect(find.text('服务端已确认入账'), findsOneWidget);
      expect(api.reconciles, 1);
      expect(key('reconcile'), findsNothing);
      expect(key('open'), findsNothing);
      api.revoked = true;
      await t.pump(const Duration(seconds: 13));
      await t.pumpAndSettle();
      expect(api.retired, 1);
      expect(find.text('服务端已确认入账'), findsNothing);
      await dispose(t);
    },
  );
  testWidgets('an unknown merchant effect cannot be dispatched again', (
    t,
  ) async {
    final api = await start(t)
      ..unknown = true;
    await create(t, api);
    await tap(t, key('open'));
    await t.pumpAndSettle();
    expect(key('open'), findsNothing);
    expect(api.destinations, isEmpty);
    await tap(t, key('read'));
    await t.pumpAndSettle();
    expect(find.textContaining('支付会话待核对'), findsOneWidget);
    expect(key('open'), findsNothing);
    expect(key('reconcile'), findsNothing);
    expect(api.creates, 1);
    expect(api.opens, 1);
    await dispose(t);
  });
  testWidgets('a live-mode destination never reaches the platform', (t) async {
    final api = await start(t)
      ..url = 'https://checkout.stripe.com/c/pay/cs_live_AAA';
    await create(t, api);
    await tap(t, key('open'));
    await t.pumpAndSettle();
    expect(api.destinations, isEmpty);
    expect(api.retired, 1);
    expect(find.textContaining('拒绝不受信任'), findsOneWidget);
    await dispose(t);
  });
  testWidgets('late session result is discarded after disconnect', (t) async {
    final api = await start(t)
      ..delayed = Completer<CheckoutReply>();
    await create(t, api);
    await t.ensureVisible(key('open'));
    await t.pumpAndSettle();
    await t.tap(key('open'));
    await t.tap(key('open'));
    await t.pump();
    expect(api.opens, 1);
    await t.ensureVisible(find.text('断开测试充值授权'));
    await t.pump();
    await t.tap(find.text('断开测试充值授权'));
    await t.pump();
    api.state = 'open';
    api.delayed!.complete(
      CheckoutReply(record: api.record, checkoutUrl: api.url),
    );
    await t.pumpAndSettle();
    expect(api.destinations, isEmpty);
    expect(api.retired, 1);
    await dispose(t);
  });
  testWidgets('cancel before dispatch avoids provider operations', (t) async {
    final api = await start(t);
    await create(t, api);
    await tap(t, find.text('取消未支付订单'));
    await t.pumpAndSettle();
    expect(find.text('已取消'), findsOneWidget);
    expect(api.cancels, 1);
    expect(api.opens, 0);
    expect(key('open'), findsNothing);
    await dispose(t);
  });
  testWidgets('checkout authorization cannot mix personal owners', (t) async {
    final api = await start(t, conflict: true);
    expect(find.text(accountConflict), findsOneWidget);
    expect(api.retired, 1);
    expect(key('offer-dev-pack'), findsNothing);
    await dispose(t);
  });
  testWidgets('a text-order challenge is not a checkout challenge', (t) async {
    final api = await start(t, wrong: true);
    expect(api.retired, 1);
    expect(key('proof'), findsNothing);
    await dispose(t);
  });

  testWidgets(
    'account changed while opening a session cannot hand off an old checkout',
    (t) async {
      final api = await start(t)
        ..delayed = Completer<CheckoutReply>();
      await create(t, api);
      await tap(t, key('open'));
      expect(api.opens, 1);
      api.other = (userId: 'other', ownerId: 'other-account');
      api.state = 'open';
      api.delayed!.complete(
        CheckoutReply(record: api.record, checkoutUrl: api.url),
      );
      await t.pumpAndSettle();
      expect(api.destinations, isEmpty);
      expect(find.textContaining('订单 order-1'), findsNothing);
      expect(key('open'), findsNothing);
      expect(api.retired, 1);
      expect(api.reconciles, 0);
      await dispose(t);
    },
  );
  testWidgets(
    'catalog owner change invalidates a selected offer before creation',
    (t) async {
      final api = await start(t);
      await tap(t, key('offer-dev-pack'));
      await t.pumpAndSettle();
      expect(key('create'), findsOneWidget);
      api.owner = 'different';
      await t.pump(const Duration(seconds: 13));
      await t.pumpAndSettle();
      expect(find.text(accountConflict), findsOneWidget);
      expect(api.retired, 1);
      expect(api.creates, 0);
      expect(key('create'), findsNothing);
      expect(key('offer-dev-pack'), findsNothing);
      await dispose(t);
    },
  );
  testWidgets(
    'a changed account during browser return suppresses all reads and old amounts',
    (t) async {
      final api = await start(t);
      await create(t, api);
      await tap(t, key('open'));
      await t.pumpAndSettle();
      expect(api.destinations, [api.url]);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      api.other = (userId: 'bob', ownerId: 'personal');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(api.reads, 0);
      expect(api.reconciles, 0);
      expect(api.retired, 1);
      expect(find.textContaining('9000'), findsNothing);
      expect(find.textContaining('USD 5.00'), findsNothing);
      expect(find.textContaining('订单 order-1'), findsNothing);
      expect(api.destinations, [api.url]);
      await dispose(t);
    },
  );
}
