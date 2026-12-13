import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_identity.dart';
import 'package:orange_desktop/personal_order_panel.dart';
import 'package:orange_desktop/src/rust/api/account.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;
import 'package:orange_desktop/src/rust/api/personal_jobs.dart';
import 'package:orange_desktop/src/rust/api/personal_order.dart';
import 'package:orange_desktop/src/rust/api/personal_result.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class Orders implements RustLibApi {
  PersonalIdentity? other;
  bool completed = false;
  int answerLogins = 0, answerReads = 0, answerRetired = 0;
  Completer<TextAnswer>? slowAnswer;
  static const answer = TextAnswer(
    commitId: 'commit',
    text: '<b>私有回复</b>',
    textSha256: 'test',
  );

  @override
  Future<JobLogin> crateApiPersonalResultBeginResultLogin({
    required String handle,
    String? localCertificatePem,
  }) async {
    expect(retired, 1);
    answerLogins++;
    const id = '51051332-54a6-4dc4-b417-4185eae17a4f';
    return JobLogin(
      pairingId: id,
      pairingHandle: 'only-read',
      loginUrl:
          'https://personal.invalid/api/v1/auth/desktop-text-result?grant=$id&verifier=${"a" * 64}',
    );
  }

  @override
  Future<int> crateApiPersonalResultConfirmResultLogin({
    required String handle,
    required String pairingHandle,
    required String proof,
  }) async {
    expect(pairingHandle, 'only-read');
    expect(proof, 'c' * 32);
    return 600;
  }

  @override
  Future<TextAnswer> crateApiPersonalResultReadTextAnswer({
    required String handle,
    required String pairingHandle,
    required TextResultKey key,
  }) async {
    expect(pairingHandle, 'only-read');
    expect(
      key,
      const TextResultKey(
        userId: 'alice',
        ownerId: 'personal',
        invocationId: 'original',
        jobId: 'job-1',
      ),
    );
    answerReads++;
    if (revoked) {
      throw const BridgeError(code: 'ACCOUNT_KEY_INACTIVE', correlationId: 'x');
    }
    if (slowAnswer != null) return slowAnswer!.future;
    return answer;
  }

  @override
  Future<void> crateApiPersonalResultDisconnectResultLogin({
    required String handle,
    required String pairingHandle,
  }) async {
    expect(pairingHandle, 'only-read');
    answerRetired++;
  }

  int uploads = 0, submits = 0, reads = 0, retired = 0, discarded = 0;
  bool expired = false,
      unconfirmed = false,
      revoked = false,
      wrongOrigin = false,
      changed = false;
  Completer<OrderReceipt>? pending;
  @override
  Future<PersonalApiEndpoint> crateApiAccountPersonalApiEndpoint({
    required String handle,
  }) async => const PersonalApiEndpoint(
    origin: 'https://personal.invalid',
    allowLocalDevelopmentCertificate: false,
  );
  @override
  Future<JobLogin> crateApiPersonalOrderBeginOrderLogin({
    required String handle,
    String? localCertificatePem,
  }) async {
    const id = '5f5d9997-e68a-428d-9638-d447f06b8352';
    return JobLogin(
      pairingId: id,
      pairingHandle: 'ticket',
      loginUrl:
          'https://personal.invalid/api/v1/auth/desktop-${wrongOrigin ? "job" : "text-order"}?grant=$id&verifier=${"a" * 64}',
    );
  }

  @override
  Future<int> crateApiPersonalOrderConfirmOrderLogin({
    required String handle,
    required String pairingHandle,
    required String proof,
  }) async {
    expect(proof, 'b' * 32);
    expect(pairingHandle, 'ticket');
    return 600;
  }

  @override
  Future<void> crateApiPersonalOrderDisconnectOrderLogin({
    required String handle,
    required String pairingHandle,
  }) async {
    retired++;
  }

  @override
  Future<OrderContext> crateApiPersonalOrderReadOrderContext({
    required String handle,
    required String pairingHandle,
    String? after,
  }) async {
    if (revoked) {
      throw const BridgeError(code: 'ACCOUNT_KEY_INACTIVE', correlationId: 'x');
    }
    return OrderContext(
      userId: 'alice',
      ownerId: 'personal',
      budgets: const [OrderBudget(id: 'b', label: '工作', remaining: '500')],
      recent: [
        if (submits > 0 || completed)
          const OrderReference(invocationId: 'original'),
      ],
    );
  }

  @override
  Future<List<OrderModel>> crateApiPersonalOrderListOrderModels({
    required String handle,
    required String pairingHandle,
  }) async => [
    OrderModel(
      modelVersion: 'qwen-05b',
      modelSha256: 'e' * 64,
      repository: 'Qwen',
      contextTokens: 4096,
    ),
  ];
  @override
  Future<OrderQuote> crateApiPersonalOrderPrepareTextOrder({
    required String handle,
    required String pairingHandle,
    required OrderDraft draft,
  }) async {
    expect(draft.consentToUpload, isTrue);
    expect(draft.prompt, '请总结这一段文本');
    expect(draft.region, 'jp');
    expect(draft.ceiling, '300');
    uploads++;
    return OrderQuote(
      confirmation: 'one-use',
      invocationId: 'original',
      userId: 'alice',
      ownerId: 'personal',
      budgetId: 'b',
      remaining: '500',
      modelVersion: 'qwen-05b',
      region: changed ? 'us' : 'jp',
      nodeId: 'device',
      inputUnits: '34',
      outputLimit: '128',
      inputPrice: '2000',
      outputPrice: '1500',
      maximum: '260',
      gift: '100',
      earned: '80',
      purchased: '80',
      remainingSeconds: expired ? 3 : 55,
    );
  }

  @override
  Future<void> crateApiPersonalOrderDiscardTextQuote({
    required String handle,
    required String pairingHandle,
  }) async {
    discarded++;
  }

  static const receipt = OrderReceipt(
    invocationId: 'original',
    jobId: 'job-1',
    reserved: '260',
    execution: 'queued',
    settlement: 'pending',
  );
  @override
  Future<OrderReceipt> crateApiPersonalOrderSubmitTextOrder({
    required String handle,
    required String pairingHandle,
    required String confirmation,
    required bool consentToHold,
  }) async {
    submits++;
    expect(confirmation, 'one-use');
    expect(consentToHold, isTrue);
    if (unconfirmed) {
      throw const BridgeError(code: 'ORDER_UNCONFIRMED', correlationId: 'x');
    }
    if (pending != null) return pending!.future;
    return receipt;
  }

  @override
  Future<OrderReceipt> crateApiPersonalOrderRecoverTextOrder({
    required String handle,
    required String pairingHandle,
    required String invocationId,
  }) async {
    expect(invocationId, 'original');
    reads++;
    if (completed) {
      return const OrderReceipt(
        invocationId: 'original',
        jobId: 'job-1',
        reserved: '260',
        charge: '100',
        execution: 'succeeded',
        settlement: 'settled',
      );
    }
    return receipt;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Finder key(String s) => find.byKey(ValueKey('order-$s'));
  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pump();
  }

  Future<Orders> start(
    WidgetTester t, {
    bool completed = false,
    bool wrong = false,
    bool conflict = false,
  }) async {
    final api = Orders()
      ..wrongOrigin = wrong
      ..completed = completed;
    if (conflict) api.other = (userId: 'bob', ownerId: 'personal');
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    const channel = MethodChannel('orange_agent/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'openPersonalJobLogin');
      expect(
        call.arguments,
        contains(
          api.answerLogins == 0
              ? 'desktop-text-order?'
              : 'desktop-text-result?',
        ),
      );
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PersonalOrderPanel(
              handle: 'host',
              otherIdentity: () => api.other,
            ),
          ),
        ),
      ),
    );
    await tap(t, find.text('个人远程文本任务'));
    await t.pumpAndSettle();
    await tap(t, key('login'));
    await t.pumpAndSettle();
    if (wrong) return api;
    await t.enterText(key('proof'), 'b' * 32);
    await tap(t, key('confirm-login'));
    await t.pumpAndSettle();
    return api;
  }

  Future<void> fill(WidgetTester t) async {
    await tap(t, find.text('推理设备地区'));
    await t.pumpAndSettle();
    await t.tap(find.text('日本').last);
    await t.pumpAndSettle();
    await t.enterText(key('ceiling'), '300');
    await t.enterText(key('prompt'), '请总结这一段文本');
    await tap(t, key('preview'));
    await t.pumpAndSettle();
    expect(key('exact-input'), findsOneWidget);
  }

  Future<void> finish(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump();
  }

  testWidgets(
    'two distinct decisions, no implicit submission, double tap creates one order',
    (t) async {
      final api = await start(t);
      await fill(t);
      expect(api.uploads, 0);
      expect(key('submit'), findsNothing);
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(api.uploads, 1);
      expect(api.submits, 0);
      expect(find.textContaining('赠送 100'), findsOneWidget);
      api.pending = Completer();
      await t.ensureVisible(key('submit'));
      await t.pumpAndSettle();
      await t.tap(key('submit'));
      await t.tap(key('submit'));
      await t.pump();
      expect(api.submits, 1);
      api.pending!.complete(Orders.receipt);
      await t.pumpAndSettle();
      expect(find.text('服务端订单回执'), findsOneWidget);
      await finish(t);
      expect(api.retired, 1);
    },
  );
  testWidgets(
    'lost reply is reconciled through a read, never a second submit',
    (t) async {
      final api = await start(t)
        ..unconfirmed = true;
      await fill(t);
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      await tap(t, key('submit'));
      await t.pumpAndSettle();
      expect(find.textContaining('不要重复下单'), findsOneWidget);
      expect(find.text('服务端订单回执'), findsNothing);
      await tap(t, key('read-original'));
      await t.pumpAndSettle();
      expect(api.reads, 1);
      expect(api.submits, 1);
      expect(find.text('服务端订单回执'), findsOneWidget);
      await finish(t);
    },
  );
  testWidgets('expiry retires a quote and revocation clears all text', (
    t,
  ) async {
    final api = await start(t)
      ..expired = true;
    await fill(t);
    await tap(t, key('upload'));
    await t.pumpAndSettle();
    expect(key('submit'), findsOneWidget);
    await t.pump(const Duration(seconds: 4));
    await t.pumpAndSettle();
    expect(key('submit'), findsNothing);
    expect(api.discarded, 1);
    expect(api.submits, 0);
    api.revoked = true;
    await t.pump(const Duration(seconds: 11));
    await t.pumpAndSettle();
    expect(key('prompt'), findsNothing);
    expect(find.textContaining('请总结'), findsNothing);
    expect(api.retired, 1);
    await finish(t);
  });
  testWidgets('a job recovery route cannot request order permission', (
    t,
  ) async {
    final api = await start(t, wrong: true);
    expect(api.retired, 1);
    expect(key('proof'), findsNothing);
    await finish(t);
  });
  testWidgets('other visible account blocks the order session', (t) async {
    final api = await start(t, conflict: true);
    expect(find.text(accountConflict), findsOneWidget);
    expect(api.retired, 1);
    expect(key('prompt'), findsNothing);
    await finish(t);
  });
  testWidgets('a mismatched quoted region prevents confirmation', (t) async {
    final api = await start(t)
      ..changed = true;
    await fill(t);
    await tap(t, key('upload'));
    await t.pumpAndSettle();
    expect(key('submit'), findsNothing);
    expect(api.retired, 1);
    expect(api.submits, 0);
    await finish(t);
  });

  Future<Orders> answerFlow(WidgetTester t, {bool slow = false}) async {
    final api = await start(t, completed: true);
    await tap(t, key('read-original'));
    await t.pumpAndSettle();
    await tap(t, key('view-answer'));
    await t.pumpAndSettle();
    expect(api.retired, 1);
    expect(api.answerReads, 0);
    expect(key('prompt'), findsNothing);
    await tap(t, key('login'));
    await t.pumpAndSettle();
    expect(api.answerLogins, 1);
    expect(api.answerReads, 0);
    await t.enterText(key('proof'), 'c' * 32);
    if (slow) api.slowAnswer = Completer();
    await tap(t, key('confirm-login'));
    await t.pump();
    expect(api.answerReads, 1);
    expect(api.submits, 0);
    expect(api.uploads, 0);
    return api;
  }

  testWidgets(
    'successful receipt switches to a separate read grant and wipes revoked text',
    (t) async {
      final api = await answerFlow(t);
      expect(find.text(Orders.answer.text), findsOneWidget);
      api.revoked = true;
      await t.pump(const Duration(seconds: 10));
      await t.pump();
      expect(api.answerReads, 2);
      expect(key('answer'), findsNothing);
      expect(api.answerRetired, 1);
      expect(api.submits, 0);
      await finish(t);
    },
  );

  testWidgets('losing foreground discards an answer still in flight', (
    t,
  ) async {
    final api = await answerFlow(t, slow: true);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    api.slowAnswer!.complete(Orders.answer);
    await t.pump();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    expect(api.answerRetired, 1);
    expect(key('answer'), findsNothing);
    await finish(t);
  });

  testWidgets('no stale answer while grant revalidation stalls', (t) async {
    final api = await answerFlow(t);
    expect(key('answer'), findsOneWidget);
    api.slowAnswer = Completer();
    await t.pump(const Duration(seconds: 10));
    await t.pump(const Duration(seconds: 5));
    expect(key('answer'), findsNothing);
    api.slowAnswer!.complete(Orders.answer);
    await t.pump();
    expect(key('answer'), findsNothing);
    expect(api.answerRetired, 1);
    await finish(t);
  });
  testWidgets('account conflict keeps a delayed reply out of the new session', (
    t,
  ) async {
    final api = await answerFlow(t, slow: true);
    api.other = (userId: 'another', ownerId: 'other');
    api.slowAnswer!.complete(Orders.answer);
    await t.pump();
    expect(key('answer'), findsNothing);
    expect(find.text(accountConflict), findsOneWidget);
    expect(api.answerRetired, 1);
    await finish(t);
  });
}
