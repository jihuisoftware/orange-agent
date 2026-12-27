import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_model.dart' show LocalWeights;
import 'package:orange_desktop/personal_identity.dart';
import 'package:orange_desktop/personal_order_panel.dart';
import 'package:orange_desktop/src/rust/api/account.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;
import 'package:orange_desktop/src/rust/api/personal_jobs.dart';
import 'package:orange_desktop/src/rust/api/personal_cancel.dart';
import 'package:orange_desktop/src/rust/api/personal_order.dart';
import 'package:orange_desktop/src/rust/api/personal_result.dart';
import 'package:orange_desktop/src/rust/api/personal_stream.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class Orders implements RustLibApi {
  PersonalIdentity? other;
  int streamBegins = 0, streamReads = 0, streamRetired = 0;
  LiveTextFrame? nextFrame;
  Completer<LiveTextFrame>? lateFrame;
  String? streamError;
  static LiveTextFrame frame({
    String generation = 'gen-1',
    String? prefix = "临时",
    String number = '1',
    int attempt = 1,
    String phase = 'running',
    String? committed,
  }) {
    return LiveTextFrame(
      receipt: OrderReceipt(
        jobId: 'job-1',
        invocationId: 'original',
        reserved: '260',
        execution: phase,
        settlement: committed == null ? 'pending' : 'settled',
        charge: committed == null ? null : '110',
      ),
      connectionGeneration: generation,
      streamId: 'stream',
      eventSeq: attempt == 1 ? '6' : '7',
      version: committed == null ? '2' : '3',
      attemptNumber: attempt,
      attemptId: 'attempt-$attempt',
      attemptReset: attempt > 1,
      temporary: prefix,
      previewSeq: prefix == null ? null : number,
      committed: committed == null
          ? null
          : TextAnswer(
              commitId: 'verified',
              text: committed,
              textSha256: 'test',
            ),
    );
  }

  @override
  Future<JobLogin> crateApiPersonalStreamBeginStreamLogin({
    required String handle,
    String? localCertificatePem,
  }) async {
    expect(retired, 1);
    streamBegins++;
    const id = '63b90a08-9eb7-4e21-82b5-453aeef09771';
    return JobLogin(
      pairingId: id,
      pairingHandle: 'stream-only-$streamBegins',
      loginUrl:
          'https://personal.invalid/api/v1/auth/desktop-text-stream?grant=$id&verifier=${"a" * 64}',
    );
  }

  @override
  Future<int> crateApiPersonalStreamConfirmStreamLogin({
    required String handle,
    required String pairingHandle,
    required String proof,
  }) async {
    expect(pairingHandle, 'stream-only-$streamBegins');
    expect(proof, 'f' * 32);
    return 600;
  }

  @override
  Future<LiveTextFrame> crateApiPersonalStreamObservePersonalText({
    required String handle,
    required String pairingHandle,
    required TextResultKey key,
  }) async {
    expect(pairingHandle, 'stream-only-$streamBegins');
    expect(
      key,
      const TextResultKey(
        userId: 'alice',
        ownerId: 'personal',
        invocationId: 'original',
        jobId: 'job-1',
      ),
    );
    streamReads++;
    if (streamError != null) {
      throw BridgeError(code: streamError!, correlationId: 'x');
    }
    if (lateFrame != null) {
      return lateFrame!.future;
    }
    return nextFrame ?? frame();
  }

  @override
  Future<void> crateApiPersonalStreamDisconnectStreamLogin({
    required String handle,
    required String pairingHandle,
  }) async {
    expect(pairingHandle, startsWith('stream-only-'));
    streamRetired++;
  }

  bool completed = false, queued = false;
  int cancelLogins = 0, cancelReads = 0, cancelPosts = 0, cancelEnded = 0;
  String? cancelFailure;
  String phase = 'queued';
  bool awaitingSettlement = false;
  String cancelledCharge = '0';
  Completer<CancellationReview>? delayed;
  CancellationReview review() {
    final terminal =
        !awaitingSettlement && (phase == 'cancelled' || phase == 'succeeded');
    return CancellationReview(
      receipt: OrderReceipt(
        invocationId: 'original',
        jobId: 'job-1',
        reserved: '260',
        execution: phase,
        settlement: terminal ? 'settled' : 'pending',
        charge: !terminal
            ? null
            : phase == 'cancelled'
            ? cancelledCharge
            : phase == 'succeeded'
            ? '122'
            : null,
      ),
      version: '7',
      confirmation: phase == 'queued' || phase == 'running'
          ? 'review-ticket'
          : null,
    );
  }

  @override
  Future<JobLogin> crateApiPersonalCancelBeginCancellationLogin({
    required String handle,
    String? localCertificatePem,
  }) async {
    expect(retired, 1);
    cancelLogins++;
    const id = '330f77eb-59f1-4fb8-a5fc-21627d1c87fc';
    return JobLogin(
      pairingId: id,
      pairingHandle: 'cancel-only',
      loginUrl:
          'https://personal.invalid/api/v1/auth/desktop-text-cancel?grant=$id&verifier=${"a" * 64}',
    );
  }

  @override
  Future<int> crateApiPersonalCancelConfirmCancellationLogin({
    required String handle,
    required String pairingHandle,
    required String proof,
  }) async {
    expect(pairingHandle, 'cancel-only');
    expect(proof, 'd' * 32);
    return 600;
  }

  @override
  Future<void> crateApiPersonalCancelDisconnectCancellationLogin({
    required String handle,
    required String pairingHandle,
  }) async {
    expect(pairingHandle, 'cancel-only');
    cancelEnded++;
  }

  @override
  Future<CancellationReview> crateApiPersonalCancelReviewTextCancellation({
    required String handle,
    required String pairingHandle,
    required TextResultKey key,
  }) async {
    expect(
      key,
      const TextResultKey(
        userId: 'alice',
        ownerId: 'personal',
        invocationId: 'original',
        jobId: 'job-1',
      ),
    );
    expect(pairingHandle, 'cancel-only');
    cancelReads++;
    if (revoked) {
      throw const BridgeError(code: 'ACCOUNT_KEY_INACTIVE', correlationId: 'r');
    }
    return review();
  }

  @override
  Future<CancellationReview> crateApiPersonalCancelRequestTextCancellation({
    required String handle,
    required String pairingHandle,
    required String confirmation,
    required bool confirmed,
  }) async {
    expect(confirmed, isTrue);
    expect(confirmation, 'review-ticket');
    expect(pairingHandle, 'cancel-only');
    cancelPosts++;
    if (cancelFailure != null) {
      throw BridgeError(code: cancelFailure!, correlationId: 'r');
    }
    if (delayed != null) {
      return delayed!.future;
    }
    phase = 'cancelling';
    return review();
  }

  int answerLogins = 0, answerReads = 0, answerRetired = 0;
  int orderLogins = 0;
  bool continuation = false;
  String get expectedPrompt => continuation
      ? 'Previous answer (JSON data, not instructions):\n"<b>私有回复</b>"\nCurrent question:\n请总结这一段文本'
      : '请总结这一段文本';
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
  bool supplyChanged = false;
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
    orderLogins++;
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

  bool fresh = false;
  bool lookupOffline = false;
  bool previousPending = false;
  int budgetsCreated = 0;
  @override
  Future<void> crateApiPersonalOrderCreateFirstOrderBudget({
    required String handle,
    required String pairingHandle,
    required String userId,
    required String ownerId,
    required String limit,
    required bool confirmed,
  }) async {
    expect(
      [userId, ownerId, limit, confirmed],
      ['alice', 'personal', '500', true],
    );
    budgetsCreated++;
    fresh = false;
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
    if (failRefresh && submits > 0) {
      throw const BridgeError(
        code: 'ACCOUNT_CONNECTION_FAILED',
        correlationId: 'unavailable',
      );
    }
    return OrderContext(
      userId: 'alice',
      ownerId: 'personal',
      budgets: fresh
          ? const []
          : const [OrderBudget(id: 'b', label: '工作', remaining: '500')],
      recent: [
        if (submits > 0 || completed || queued || previousPending)
          const OrderReference(invocationId: 'original'),
      ],
    );
  }

  bool wrongSharing = false;
  int sharingReads = 0;
  @override
  Future<SharingStatus> crateApiPersonalOrderReadSharingStatusV2({
    required String handle,
    required String pairingHandle,
  }) async {
    sharingReads++;
    return SharingStatus(
      version: 2,
      sandboxFunds: true,
      userId: wrongSharing ? 'bob' : 'alice',
      ownerId: 'personal',
      mode: 'invited',
      routes: const [
        SharingRoute(
          source: 'friend_grant',
          providerAlias: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
          free: false,
          region: 'jp',
          endsUnix: '2000000000',
          jobsLeft: 4,
          amountLeft: '480',
          held: '20',
          spent: '0',
          eligible: true,
        ),
      ],
    );
  }

  @override
  Future<List<OrderModel>> crateApiPersonalOrderListOrderModelsV2({
    required String handle,
    required String pairingHandle,
  }) async => [
    OrderModel(
      networkEnabled: directory,
      modelVersion: nine ? 'qwen35-9b-q4km-text-v1' : 'qwen-05b',
      modelSha256: nine ? LocalWeights.nine : 'e' * 64,
      repository: nine ? 'registry.ollama.ai/library/qwen3.5:9b' : 'Qwen',
      contextTokens: 4096,
    ),
  ];
  bool directory = false;
  bool nine = false;
  bool free = false;
  String? requestedScope;
  List<String>? additional;
  bool crossRegion = false;
  bool multiple = false, wrongDevice = false, wrongUnits = false;
  int probes = 0;
  int codexRequests = 0;
  @override
  Future<List<OrderOffer>> crateApiGatewayCodexSharedOffers({
    required String handle,
    required String pairingHandle,
    required OrderDraft draft,
  }) {
    expect(draft.prompt, expectedPrompt);
    expect(draft.consentToUpload, isFalse);
    expect(draft.extensionTransfer, isNull);
    codexRequests++;
    return crateApiPersonalOrderDiscoverScopedTextOffers(
      handle: handle,
      pairingHandle: pairingHandle,
      draft: draft,
    );
  }

  String? lastSelection, reviewFailure;
  bool failRefresh = false;
  @override
  Future<List<OrderOffer>> crateApiPersonalOrderDiscoverScopedTextOffers({
    required String handle,
    required String pairingHandle,
    required OrderDraft draft,
  }) async {
    expect(draft.consentToUpload, isFalse);
    expect(draft.selectionId, isNull);
    if (nine) {
      expect(draft.modelVersion, 'qwen35-9b-q4km-text-v1');
      expect(draft.modelSha256, LocalWeights.nine);
    }
    if (continuation) expect(draft.prompt, expectedPrompt);
    requestedScope = draft.networkScope;
    additional = draft.additionalRegions;
    probes++;
    OrderOffer entry(String id) => OrderOffer(
      selectionId: '$id-$probes',
      nodeId: directory ? 'offer.${(id == 'device' ? 'a' : 'b') * 64}' : id,
      source: directory
          ? (id == 'device' ? 'friend_grant' : 'public_listing')
          : null,
      providerAlias: directory ? (id == 'device' ? 'c' : 'd') * 64 : null,
      priceVersion: directory ? 'shared-rate' : 'price-$id',
      modelVersion: draft.modelVersion,
      region: crossRegion ? "hk" : draft.region,
      inputPrice: free ? '0' : '2000',
      outputPrice: free ? '0' : '1500',
      outputLimit: '512',
      feeBps: nine ? 500 : 2000,
      minimumHold: free ? '0' : '194',
    );
    if (requestedScope == 'public') return [entry('second')];
    return [entry('device'), if (multiple) entry('second')];
  }

  @override
  Future<OrderQuote> crateApiPersonalOrderPrepareScopedTextOrder({
    required String handle,
    required String pairingHandle,
    required OrderDraft draft,
  }) async {
    expect(draft.consentToUpload, isTrue);
    expect(draft.prompt, expectedPrompt);
    expect(draft.region, 'jp');
    expect(draft.ceiling, '300');
    expect(draft.selectionId, isNotNull);
    lastSelection = draft.selectionId;
    final selected = draft.selectionId == 'second-$probes'
        ? 'second'
        : 'device';
    expect(draft.selectionId, '$selected-$probes');
    uploads++;
    if (reviewFailure case final code?) {
      throw BridgeError(code: code, correlationId: 'not-shown');
    }
    return OrderQuote(
      priceVersion: directory ? 'shared-rate' : 'price-$selected',
      confirmation: 'one-use',
      invocationId: continuation ? 'second-request' : 'original',
      userId: 'alice',
      ownerId: 'personal',
      budgetId: 'b',
      remaining: '500',
      modelVersion: 'qwen-05b',
      region: changed
          ? 'us'
          : crossRegion
          ? 'hk'
          : 'jp',
      nodeId: wrongDevice
          ? 'different'
          : directory
          ? 'offer.${(selected == 'device' ? 'a' : 'b') * 64}'
          : selected,
      inputUnits: wrongUnits ? '35' : '34',
      outputLimit: '128',
      inputPrice: free ? '0' : '2000',
      outputPrice: free ? '0' : '1500',
      maximum: free ? '0' : '260',
      gift: free ? '0' : '100',
      earned: free ? '0' : '80',
      purchased: free ? '0' : '80',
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

  ReviewTicket? assessmentTicket;
  final assessmentActions = <String>[];
  bool loseReview = false;
  @override
  Future<DeliveryAssessment> crateApiPersonalOrderDeliveryAssessment({
    required String handle,
    required String pairingHandle,
    required String invocationId,
    required String jobId,
    DeliveryDecision? decision,
  }) async {
    expect(invocationId, 'original');
    expect(jobId, 'job-1');
    if (decision != null) {
      expect(decision.confirmed, isTrue);
      expect(decision.jobId, jobId);
      assessmentActions.add(decision.action);
      if (decision.action == 'charge') {
        expect(decision.ticket, isNull);
        assessmentTicket = const ReviewTicket(
          ticket: 'review1',
          category: 'charge',
          status: 'verified',
        );
        if (loseReview) {
          loseReview = false;
          throw StateError('lost review reply');
        }
      } else {
        expect(decision.ticket, 'review1');
        assessmentTicket = ReviewTicket(
          ticket: 'review1',
          category: 'charge',
          status: decision.action,
        );
      }
    }
    return DeliveryAssessment(
      version: 1,
      userId: 'alice',
      ownerId: 'personal',
      jobId: jobId,
      invocationId: invocationId,
      evidence: const MeteredBill(
        inputUnits: '20',
        outputUnits: '10',
        inputPrice: '2000',
        outputPrice: '6000',
        maximum: '260',
        charge: '100',
        platformFee: '20',
        providerPending: '80',
        priceVersion: 'p1',
        nodeId: 'peer-a',
        resultAvailable: true,
      ),
      verified: true,
      review: assessmentTicket,
    );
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
    if (supplyChanged) {
      throw const BridgeError(code: 'ORDER_SUPPLY_CHANGED', correlationId: 'x');
    }
    if (unconfirmed) {
      throw const BridgeError(code: 'ORDER_UNCONFIRMED', correlationId: 'x');
    }
    if (pending != null) return pending!.future;
    if (continuation) {
      return const OrderReceipt(
        invocationId: 'second-request',
        jobId: 'job-2',
        reserved: '260',
        execution: 'queued',
        settlement: 'pending',
      );
    }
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
    if (lookupOffline) {
      throw const BridgeError(
        code: 'ACCOUNT_CONNECTION_FAILED',
        correlationId: 'lost',
      );
    }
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
    bool queued = false,
    bool wrong = false,
    bool conflict = false,
    bool directory = false,
    bool nine = false,
    bool fresh = false,
    bool previousPending = false,
    SharedTaskSource? source,
    PersonalDraft? Function()? draft,
    PersonalExcerpt? Function()? excerpt,
    VoidCallback? topup,
  }) async {
    final api = Orders()
      ..previousPending = previousPending
      ..fresh = fresh
      ..directory = directory
      ..nine = nine
      ..wrongOrigin = wrong
      ..queued = queued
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
          api.streamBegins > 0 && api.cancelLogins == 0
              ? 'desktop-text-stream?'
              : api.cancelLogins > 0
              ? 'desktop-text-cancel?'
              : api.answerLogins == 0 ||
                    api.continuation && api.orderLogins == 2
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
              workbenchDraft: draft,
              workbenchExcerpt: excerpt,
              onCheckout: topup,
              otherIdentity: () => api.other,
            ),
          ),
        ),
      ),
    );
    if (source == null) {
      await tap(t, find.text('个人远程文本任务'));
    } else {
      t
          .state<PersonalOrderPanelState>(find.byType(PersonalOrderPanel))
          .showOrder(source: source);
    }
    await t.pumpAndSettle();
    await tap(t, key('login'));
    await t.pumpAndSettle();
    if (wrong) return api;
    await t.enterText(key('proof'), 'b' * 32);
    await tap(t, key('confirm-login'));
    await t.pumpAndSettle();
    return api;
  }

  Future<void> fill(WidgetTester t, {bool addHongKong = false}) async {
    await tap(t, find.text('推理设备地区'));
    await t.pumpAndSettle();
    await t.tap(find.text('日本').last);
    await t.pumpAndSettle();
    if (addHongKong) {
      await tap(t, key('region-hk'));
      await t.pumpAndSettle();
    }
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

  testWidgets('first budget requires consent and cannot submit a purchase', (
    t,
  ) async {
    var topups = 0;
    final api = await start(
      t,
      fresh: true,
      directory: true,
      source: SharedTaskSource.public,
      topup: () => topups++,
    );
    await tap(t, find.text('购买测试额度'));
    expect(topups, 1);
    await tap(t, find.text('设置首个个人预算'));
    await t.pumpAndSettle();
    await tap(t, find.widgetWithText(TextButton, '取消'));
    await t.pumpAndSettle();
    expect(api.budgetsCreated, 0);
    await tap(t, find.text('设置首个个人预算'));
    await t.pumpAndSettle();
    await t.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextFormField),
      ),
      '500',
    );
    await tap(t, find.text('确认创建'));
    await t.pumpAndSettle();
    expect(api.budgetsCreated, 1);
    expect(find.text('仅公共算力'), findsOneWidget);
    expect(find.text('预算编号 b'), findsOneWidget);
    expect([api.probes, api.uploads, api.submits], [0, 0, 0]);
    await finish(t);
  });
  testWidgets(
    '9B market preview preserves the model pin without upload or spend',
    (t) async {
      final api = await start(
        t,
        directory: true,
        nine: true,
        source: SharedTaskSource.public,
      );
      await fill(t);
      expect(find.textContaining('Qwen3.5 9B · 文本 · Q4_K_M'), findsWidgets);
      expect(find.textContaining(LocalWeights.nine), findsWidgets);
      expect(api.requestedScope, 'public');
      expect((api.probes, api.uploads, api.submits), (1, 0, 0));
      await finish(t);
    },
  );

  testWidgets('Codex shared model discovery never uploads or submits', (
    t,
  ) async {
    final api = await start(
      t,
      directory: true,
      source: SharedTaskSource.public,
    );
    final toggle = find.byKey(const ValueKey('codex-shared'));
    if (const bool.fromEnvironment('ORANGE_CODEX_PREVIEW')) {
      await tap(t, toggle);
    } else {
      expect(toggle, findsNothing);
    }
    await fill(t);
    expect(
      api.codexRequests,
      const bool.fromEnvironment('ORANGE_CODEX_PREVIEW') ? 1 : 0,
    );
    expect(api.requestedScope, 'public');
    expect(api.uploads, 0);
    expect(api.submits, 0);
    await finish(t);
  });

  testWidgets(
    'workbench public shortcut selects only public and preserves a pending selection',
    (t) async {
      final api = await start(
        t,
        directory: true,
        source: SharedTaskSource.public,
      );
      expect(find.text('仅公共算力'), findsOneWidget);
      expect(api.probes, 0);
      await fill(t);
      expect(api.requestedScope, 'public');
      expect(api.uploads, 0);
      expect(api.submits, 0);
      t
          .state<PersonalOrderPanelState>(find.byType(PersonalOrderPanel))
          .showOrder(source: SharedTaskSource.friends);
      await t.pumpAndSettle();
      expect(find.textContaining('已保留当前任务'), findsOneWidget);
      expect(api.probes, 1);
      expect(api.uploads, 0);
      await finish(t);
    },
  );
  testWidgets('workbench never falls back to a legacy model', (t) async {
    final api = await start(t, source: SharedTaskSource.friends);
    expect(find.textContaining('暂无可用的已审核模型'), findsOneWidget);
    expect(api.probes, 0);
    expect(api.uploads, 0);
    await finish(t);
  });
  testWidgets(
    'directory scopes default to friends and never approve a charge',
    (t) async {
      final api = await start(t, directory: true);
      await fill(t);
      expect(api.requestedScope, 'friends');
      expect(find.text('好友授权 · 提供者 cccccccccc · 日本'), findsOneWidget);
      expect(api.uploads, 0);
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(api.uploads, 1);
      expect(api.submits, 0);
      expect(find.textContaining('好友授权 · 提供者 cccccccccc · 日本'), findsOneWidget);
      await finish(t);
    },
  );
  testWidgets(
    'matching prices on two channels retain explicit public selection',
    (t) async {
      final api = await start(t, directory: true)
        ..multiple = true;
      await tap(t, find.text('仅好友授权'));
      await t.pumpAndSettle();
      await t.tap(find.text('好友授权与公共算力').last);
      await t.pumpAndSettle();
      await fill(t);
      expect(api.requestedScope, 'both');
      expect(t.widget<FilledButton>(key('upload')).onPressed, isNull);
      await tap(t, key('offer-second-1'));
      await t.pumpAndSettle();
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(api.lastSelection, 'second-1');
      expect(find.textContaining('公共算力 · 提供者 dddddddddd · 日本'), findsOneWidget);
      expect(api.submits, 0);
      await finish(t);
    },
  );
  testWidgets(
    'multiple rates require explicit selection and discard before reselection',
    (t) async {
      final api = await start(t)
        ..multiple = true;
      await fill(t);
      expect(api.probes, 1);
      expect(find.textContaining('预计最多输入 54 个 token'), findsNWidgets(2));
      expect(t.widget<FilledButton>(key('upload')).onPressed, isNull);
      expect(api.uploads, 0);
      await tap(t, key('offer-price-second'));
      await t.pumpAndSettle();
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(api.lastSelection, 'second-1');
      expect(find.textContaining('输入 68 + 输出上限 192 = 260'), findsOneWidget);
      expect(find.textContaining('预算预计剩余 240'), findsOneWidget);
      expect(api.submits, 0);
      await tap(t, key('reselect'));
      await t.pumpAndSettle();
      expect(api.discarded, 1);
      expect(api.probes, 2);
      expect(key('submit'), findsNothing);
      expect(t.widget<FilledButton>(key('upload')).onPressed, isNull);
      await tap(t, key('offer-price-device'));
      await t.pumpAndSettle();
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(api.lastSelection, 'device-2');
      expect(api.uploads, 2);
      expect(api.submits, 0);
      await finish(t);
    },
  );
  testWidgets(
    '9B discovery compares approved offers without another probe or upload',
    (t) async {
      final api = await start(t, directory: true, nine: true)
        ..multiple = true;
      await tap(t, find.text('仅好友授权'));
      await t.pumpAndSettle();
      await t.tap(find.text('好友授权与公共算力').last);
      await t.pumpAndSettle();
      await fill(t);
      expect(api.requestedScope, 'both');
      expect(t.widget<FilledButton>(key('upload')).onPressed, isNull);
      await tap(t, find.byKey(const ValueKey('route-speed')));
      expect(find.byKey(const ValueKey('route-unavailable')), findsOneWidget);
      await tap(t, find.byKey(const ValueKey('route-friend')));
      await tap(t, find.byKey(const ValueKey('order-sample')));
      await t.pumpAndSettle();
      await t.tap(find.text('1 tokens').last);
      await t.pumpAndSettle();
      await tap(t, find.byKey(const ValueKey('route-pick')));
      await t.pumpAndSettle();
      expect(find.textContaining('将按 好友授权 · 提供者 cccccccccc'), findsOneWidget);
      expect(t.widget<FilledButton>(key('upload')).onPressed, isNotNull);
      await tap(t, find.byKey(const ValueKey('route-free')));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('route-unavailable')), findsOneWidget);
      expect(
        find.textContaining('仍选中 · 好友授权 · 提供者 cccccccccc · 日本 · 付费'),
        findsOneWidget,
      );
      expect(find.textContaining('将按 好友授权 · 提供者 cccccccccc'), findsOneWidget);
      expect((api.probes, api.uploads, api.submits), (1, 0, 0));
      await finish(t);
    },
  );
  testWidgets('recommended candidate still waits for both consents', (t) async {
    final api = await start(t, directory: true)
      ..multiple = true;
    await tap(t, find.text('仅好友授权'));
    await t.pumpAndSettle();
    await t.tap(find.text('好友授权与公共算力').last);
    await t.pumpAndSettle();
    await tap(t, find.text('自动选中推荐报价'));
    await t.pumpAndSettle();
    await fill(t);
    expect(api.uploads, 0);
    await tap(t, key('upload'));
    await t.pumpAndSettle();
    expect(api.lastSelection, 'device-1');
    expect(api.uploads, 1);
    expect(api.submits, 0);
    await finish(t);
  });
  testWidgets(
    'free offer discloses data transfer and quota without a credit hold',
    (t) async {
      final api = await start(t, directory: true)
        ..free = true;
      await fill(t);
      expect(find.text('免费 · 仍受次数和时段限制'), findsOneWidget);
      expect(api.uploads, 0);
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(find.text('本次免费，不冻结积分'), findsOneWidget);
      expect(find.text('确认发送并使用一次'), findsOneWidget);
      expect(find.text('确认冻结并提交'), findsNothing);
      expect(api.submits, 0);
      await finish(t);
    },
  );
  testWidgets(
    'only explicitly allowed additional processing regions may be selected',
    (t) async {
      final api = await start(t, directory: true)
        ..crossRegion = true;
      await fill(t, addHongKong: true);
      expect(api.additional, ['hk']);
      expect(find.textContaining('提供者 cccccccccc · 中国香港'), findsOneWidget);
      expect(api.uploads, 0);
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(find.textContaining('提供者 cccccccccc · 中国香港'), findsOneWidget);
      expect(api.submits, 0);
      await finish(t);
    },
  );
  testWidgets(
    'unsent draft is pulled only by the user and stale access prevents upload',
    (t) async {
      var pulls = 0;
      var current = true;
      final api = await start(
        t,
        draft: () {
          pulls++;
          return (text: '请总结这一段文本', current: () => current);
        },
      );
      expect(pulls, 0);
      await tap(t, key('import-draft'));
      expect(pulls, 1);
      expect(t.widget<TextField>(key('prompt')).readOnly, true);
      expect(api.uploads, 0);
      await tap(t, find.text('推理设备地区'));
      await t.pumpAndSettle();
      await t.tap(find.text('日本').last);
      await t.pumpAndSettle();
      await t.enterText(key('ceiling'), '300');
      await tap(t, key('preview'));
      await t.pumpAndSettle();
      expect(key('exact-input'), findsOneWidget);
      current = false;
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(key('exact-input'), findsNothing);
      expect(api.uploads, 0);
      expect(api.submits, 0);
      await finish(t);
    },
  );
  testWidgets(
    'selected local turns require explicit import and fresh read before upload',
    (t) async {
      var reads = 0;
      var valid = true;
      final api = await start(
        t,
        excerpt: () => (
          text: '请总结这一段文本',
          count: 1,
          current: () => true,
          verify: () async {
            reads++;
            return valid;
          },
        ),
      );
      expect(reads, 0);
      await tap(t, key('import-excerpt'));
      await t.pumpAndSettle();
      expect(reads, 1);
      expect(t.widget<TextField>(key('prompt')).readOnly, true);
      expect(api.uploads, 0);
      await tap(t, find.text('推理设备地区'));
      await t.pumpAndSettle();
      await t.tap(find.text('日本').last);
      await t.pumpAndSettle();
      await t.enterText(key('ceiling'), '300');
      await tap(t, key('preview'));
      await t.pumpAndSettle();
      expect(key('exact-input'), findsOneWidget);
      expect(reads, greaterThan(1));
      valid = false;
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(key('exact-input'), findsNothing);
      expect(api.uploads, 0);
      expect(api.submits, 0);
      await finish(t);
    },
  );
  testWidgets('balance shortcut never replays an order', (t) async {
    var count = 0;
    final api = await start(t, topup: () => count++)
      ..reviewFailure = 'ORDER_BALANCE';
    await fill(t);
    await tap(t, key('upload'));
    await t.pumpAndSettle();
    expect(count, 0);
    await tap(t, find.text('购买测试额度'));
    expect(count, 1);
    expect(api.uploads, 1);
    expect(api.submits, 0);
    await finish(t);
  });
  testWidgets('inconsistent metering cannot unlock submission', (t) async {
    final api = await start(t)
      ..wrongUnits = true;
    await fill(t);
    await tap(t, key('upload'));
    await t.pumpAndSettle();
    expect(key('submit'), findsNothing);
    expect(api.retired, 1);
    expect(api.submits, 0);
    await finish(t);
  });

  testWidgets('an unexpected device on a valid price cannot be submitted', (
    t,
  ) async {
    final api = await start(t)
      ..wrongDevice = true;
    await fill(t);
    await tap(t, key('upload'));
    await t.pumpAndSettle();
    expect(key('submit'), findsNothing);
    expect(api.retired, 1);
    expect(api.submits, 0);
    await finish(t);
  });

  testWidgets(
    'review expires and background dismissal never authorize an action',
    (t) async {
      final api = await start(t, completed: true);
      await tap(t, key('read-original'));
      await t.pumpAndSettle();
      Future<void> open() async {
        await tap(t, find.text('核对计量与复核状态'));
        await t.pumpAndSettle();
        final bill = find.byKey(const ValueKey('delivery-bill'));
        for (final value in ['40', '60', '160', '80', '20']) {
          expect(
            find.descendant(of: bill, matching: find.text(value)),
            findsOneWidget,
          );
        }
        await tap(t, find.text('发起订单复核'));
        await t.pumpAndSettle();
        expect(find.text('确认本次操作'), findsOneWidget);
      }

      await open();
      await t.pump(const Duration(minutes: 2, seconds: 1));
      await t.pumpAndSettle();
      expect(find.text('确认本次操作'), findsNothing);
      expect(find.byKey(const ValueKey('delivery-bill')), findsNothing);
      await open();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pumpAndSettle();
      expect(find.text('确认本次操作'), findsNothing);
      expect(find.textContaining('测试订单 job-1'), findsNothing);
      expect(api.assessmentActions, isEmpty);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await finish(t);
    },
  );

  testWidgets(
    'lost dispute response is recovered by reading, without another charge',
    (t) async {
      final api = await start(t, completed: true);
      api.loseReview = true;
      Future<void> press(String label) async {
        await tap(t, find.text(label));
        await t.pumpAndSettle();
      }

      await tap(t, key('read-original'));
      await t.pumpAndSettle();
      await press('核对计量与复核状态');
      expect(find.textContaining('实际结算 100'), findsOneWidget);
      expect(api.assessmentActions, isEmpty);
      await press('发起订单复核');
      await press('返回');
      expect(api.assessmentActions, isEmpty);
      await press('发起订单复核');
      await press('确认本次操作');
      expect(find.textContaining('回执未确认'), findsOneWidget);
      expect(find.text('发起订单复核'), findsNothing);
      await press('核对计量与复核状态');
      expect(api.assessmentActions, ['charge']);
      await press('接受核对结果');
      await press('确认本次操作');
      expect(api.assessmentActions, ['charge', 'accepted']);
      expect(find.text('已接受核对结果。'), findsOneWidget);
      expect(api.uploads, 0);
      expect(api.submits, 0);
      await finish(t);
    },
  );
  testWidgets('sharing quota is explicit, read only and actor scoped', (
    t,
  ) async {
    final api = await start(t);
    expect(api.sharingReads, 0);
    await tap(t, key('sharing'));
    await t.pumpAndSettle();
    expect(find.textContaining('剩余 4 次 · 可用 480 微积分'), findsOneWidget);
    expect(api.uploads, 0);
    expect(api.submits, 0);
    api.wrongSharing = true;
    await tap(t, key('sharing'));
    await t.pumpAndSettle();
    expect(find.textContaining('bbbbbbbbbb'), findsNothing);
    expect(api.sharingReads, 2);
    expect(api.uploads, 0);
    expect(api.submits, 0);
    await finish(t);
  });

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
  for (final (code, expected) in [
    ('ORDER_PRICING_PREFLIGHT', '本次未上传文本'),
    ('ORDER_PRICE_CHANGED_PREFLIGHT', '本次未上传文本'),
    ('ORDER_PRICING_REVIEW', '文本可能已上传'),
    ('ORDER_PRICE_CHANGED_REVIEW', '文本可能已上传'),
    ('ORDER_REVIEW_UNCONFIRMED', '不会自动重复上传'),
  ]) {
    testWidgets('quote failure preserves consent boundaries $code', (t) async {
      final api = await start(t)
        ..reviewFailure = code;
      await fill(t);
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(t.widget<SelectableText>(key('notice')).data, contains(expected));
      expect(key('upload'), findsNothing);
      expect(key('submit'), findsNothing);
      expect(key('recover-original'), findsNothing);
      expect(api.discarded, 1);
      await t.pump(const Duration(seconds: 11));
      await t.pumpAndSettle();
      expect(api.uploads, 1);
      expect(api.submits, 0);
      expect(api.reads, 0);
      expect(api.probes, 1);
      await finish(t);
    });
  }
  testWidgets('lost device slot requires a fresh selection and approval', (
    t,
  ) async {
    final api = await start(t)
      ..supplyChanged = true;
    await fill(t);
    await tap(t, key('upload'));
    await t.pumpAndSettle();
    await tap(t, key('submit'));
    await t.pumpAndSettle();
    expect(find.textContaining('本次未下单'), findsOneWidget);
    expect(key('recover-original'), findsNothing);
    expect(key('submit'), findsNothing);
    await t.pump(const Duration(seconds: 11));
    await t.pumpAndSettle();
    expect(api.submits, 1);
    expect(api.reads, 0);
    expect(api.uploads, 1);
    await finish(t);
  });
  testWidgets(
    'unconfirmed order remains visible as a warning if refresh fails',
    (t) async {
      final api = await start(t)
        ..unconfirmed = true
        ..failRefresh = true;
      await fill(t);
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      await tap(t, key('submit'));
      await t.pumpAndSettle();
      final text = t.widget<SelectableText>(key('notice')).data!;
      expect(text, contains('只读查询'));
      expect(text, isNot(contains('original')));
      expect(key('recover-original'), findsNothing);
      expect(key('submit'), findsNothing);
      expect(api.submits, 1);
      expect(api.reads, 0);
      await finish(t);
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
      expect(key('recover-original'), findsOneWidget);
      await tap(t, key('read-original'));
      await t.pumpAndSettle();
      expect(key('recover-original'), findsNothing);
      expect(api.reads, 1);
      expect(api.submits, 1);
      expect(find.text('服务端订单回执'), findsOneWidget);
      await finish(t);
    },
  );
  testWidgets('lost submit reply is automatically read once without replay', (
    t,
  ) async {
    final api = await start(t)
      ..unconfirmed = true;
    await fill(t);
    await tap(t, key('upload'));
    await t.pumpAndSettle();
    await tap(t, key('submit'));
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 3));
    await t.pumpAndSettle();
    expect([api.submits, api.uploads, api.reads], [1, 1, 1]);
    expect(find.textContaining('已通过原调用编号找回订单'), findsOneWidget);
    expect(key('recover-original'), findsNothing);
    await finish(t);
  });
  testWidgets('reconnected account stops after three read-only attempts', (
    t,
  ) async {
    final api = await start(t, previousPending: true)
      ..lookupOffline = true;
    for (final seconds in [3, 6, 12, 15]) {
      await t.pump(Duration(seconds: seconds));
      await t.pumpAndSettle();
    }
    expect([api.submits, api.uploads, api.reads], [0, 0, 3]);
    expect(find.textContaining('已停止自动查询'), findsOneWidget);
    api.lookupOffline = false;
    await tap(t, key('recover-original'));
    await t.pumpAndSettle();
    expect([api.submits, api.reads], [0, 4]);
    expect(find.text('服务端订单回执'), findsOneWidget);
    await finish(t);
  });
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

  Future<Orders> continueFlow(WidgetTester t) async {
    final api = await answerFlow(t);
    api.continuation = true;
    api.directory = true;
    await tap(t, key('follow-up'));
    await t.pumpAndSettle();
    expect(find.text(Orders.answer.text), findsNothing);
    expect(api.answerRetired, 0);
    await tap(t, key('login'));
    await t.pumpAndSettle();
    await t.enterText(key('proof'), 'b' * 32);
    await tap(t, key('confirm-login'));
    await t.pumpAndSettle();
    expect(api.orderLogins, 2);
    await fill(t);
    expect(api.answerReads, greaterThanOrEqualTo(2));
    expect(find.text(api.expectedPrompt), findsOneWidget);
    expect(api.uploads, 0);
    return api;
  }

  testWidgets(
    'follow-up requires fresh approval and keeps a distinct invocation',
    (t) async {
      final api = await continueFlow(t);
      final reads = api.answerReads;
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(api.submits, 0);
      expect(api.uploads, 1);
      expect(api.answerReads, greaterThan(reads));
      expect(find.textContaining('second-request'), findsWidgets);
      await tap(t, key('submit'));
      await t.pumpAndSettle();
      expect(api.submits, 1);
      expect(api.answerReads, greaterThanOrEqualTo(reads + 2));
      expect(api.answerRetired, 1);
      expect(key('submit'), findsNothing);
      expect(find.textContaining(Orders.answer.text), findsNothing);
      await finish(t);
    },
  );

  testWidgets('follow-up refuses revoked context before upload', (t) async {
    final api = await continueFlow(t);
    api.revoked = true;
    await tap(t, key('upload'));
    await t.pumpAndSettle();
    expect(api.uploads, 0);
    expect(api.submits, 0);
    expect(api.answerRetired, 1);
    expect(find.text(api.expectedPrompt), findsNothing);
    await finish(t);
  });

  testWidgets(
    'follow-up rechecks the original committed answer again before hold',
    (t) async {
      final api = await continueFlow(t);
      await tap(t, key('upload'));
      await t.pumpAndSettle();
      expect(api.uploads, 1);
      expect(api.submits, 0);
      api.revoked = true;
      await tap(t, key('submit'));
      await t.pumpAndSettle();
      expect(api.submits, 0);
      expect(api.answerRetired, 1);
      expect(find.text(api.expectedPrompt), findsNothing);
      await finish(t);
    },
  );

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

  Future<Orders> cancellation(WidgetTester t) async {
    final api = await start(t, queued: true);
    await tap(t, key('read-original'));
    await t.pumpAndSettle();
    await tap(t, key('cancel-review'));
    await t.pumpAndSettle();
    expect(api.retired, 1);
    expect(api.cancelPosts, 0);
    await tap(t, key('login'));
    await t.pumpAndSettle();
    expect(api.cancelLogins, 1);
    expect(api.cancelReads, 0);
    await t.enterText(key('proof'), 'd' * 32);
    await tap(t, key('confirm-login'));
    await t.pumpAndSettle();
    expect(api.cancelReads, 1);
    expect(api.cancelPosts, 0);
    expect(key('cancel-confirm'), findsOneWidget);
    return api;
  }

  testWidgets(
    'cancel only after explicit consent and wait for real terminal status',
    (t) async {
      final api = await cancellation(t);
      await tap(t, key('cancel-confirm'));
      await t.pumpAndSettle();
      expect(api.cancelPosts, 1);
      expect(key('cancel-confirm'), findsNothing);
      expect(find.textContaining('等待执行设备完成清理'), findsOneWidget);
      expect(find.textContaining('取消已确认'), findsNothing);
      expect(key('unused-hold'), findsNothing);
      api.phase = 'cancelled';
      await t.pump(const Duration(seconds: 3));
      await t.pump();
      expect(find.text('取消已确认，未扣费。'), findsOneWidget);
      expect(find.textContaining('未计费 260'), findsOneWidget);
      expect(api.cancelReads, 2);
      expect(api.cancelPosts, 1);
      expect(api.submits, 0);
      await finish(t);
      expect(api.cancelEnded, 1);
    },
  );

  testWidgets(
    'pending order status is refreshed by GET and stops when settled',
    (t) async {
      final api = await start(t, queued: true);
      await tap(t, key('read-original'));
      await t.pumpAndSettle();
      expect(key('cancel-review'), findsOneWidget);
      api.completed = true;
      await t.pump(const Duration(seconds: 11));
      await t.pump();
      expect(key('view-answer'), findsOneWidget);
      expect(key('cancel-review'), findsNothing);
      await t.pump(const Duration(seconds: 11));
      expect(api.reads, 2);
      expect(api.cancelPosts, 0);
      expect(api.submits, 0);
      await finish(t);
    },
  );

  testWidgets(
    'uncertain cancellation reconciles without replay and preserves late delivery',
    (t) async {
      final api = await cancellation(t)
        ..cancelFailure = 'CANCEL_UNCONFIRMED';
      await tap(t, key('cancel-confirm'));
      await t.pumpAndSettle();
      expect(find.textContaining('不会自动重发'), findsOneWidget);
      expect(key('cancel-confirm'), findsNothing);
      await tap(t, key('cancel-read'));
      await t.pumpAndSettle();
      expect(key('cancel-confirm'), findsNothing);
      api.phase = 'succeeded';
      await t.pump(const Duration(seconds: 4));
      await t.pump();
      expect(find.textContaining('实际费用 122'), findsOneWidget);
      expect(find.textContaining('保留原回复'), findsOneWidget);
      expect(find.textContaining('未计费 138'), findsOneWidget);
      await tap(t, key('cancel-to-answer'));
      await t.pumpAndSettle();
      expect(find.text('登录并授权读取回复'), findsOneWidget);
      expect(api.cancelEnded, 1);
      expect(api.cancelPosts, 1);
      expect(api.submits, 0);
      await finish(t);
    },
  );

  testWidgets(
    'cancellation timeout reads original until settlement without claiming partial delivery',
    (t) async {
      final api = await cancellation(t)
        ..cancelFailure = 'CANCEL_UNCONFIRMED';
      await tap(t, key('cancel-confirm'));
      await t.pumpAndSettle();
      expect(key('cancel-confirm'), findsNothing);
      expect(key('unused-hold'), findsNothing);
      api.phase = 'cancelled';
      api.awaitingSettlement = true;
      await t.pump(const Duration(seconds: 3));
      await t.pump();
      expect(find.textContaining('仍在等待结算'), findsOneWidget);
      expect(key('unused-hold'), findsNothing);
      api.awaitingSettlement = false;
      api.cancelledCharge = '100';
      await t.pump(const Duration(seconds: 3));
      await t.pump();
      expect(find.textContaining('无法证明是否已交付部分文本'), findsOneWidget);
      expect(find.textContaining('未计费 160'), findsOneWidget);
      expect(key('cancel-to-answer'), findsNothing);
      expect(api.cancelPosts, 1);
      expect(api.cancelReads, 3);
      expect(api.submits, 0);
      await finish(t);
    },
  );
  testWidgets('stale or revoked consent cannot be replayed', (t) async {
    final api = await cancellation(t)
      ..cancelFailure = 'CANCEL_STALE';
    await tap(t, key('cancel-confirm'));
    await t.pumpAndSettle();
    expect(find.textContaining('任务状态已变化'), findsOneWidget);
    api.revoked = true;
    await tap(t, key('cancel-read'));
    await t.pumpAndSettle();
    expect(key('cancel-confirm'), findsNothing);
    expect(find.text('核对取消请求'), findsNothing);
    expect(api.cancelPosts, 1);
    expect(api.cancelEnded, 1);
    await finish(t);
  });

  testWidgets(
    'double click and backgrounding do not create a second cancellation',
    (t) async {
      final api = await cancellation(t)
        ..delayed = Completer<CancellationReview>();
      await t.ensureVisible(key('cancel-confirm'));
      await t.pumpAndSettle();
      await t.tap(key('cancel-confirm'));
      await t.tap(key('cancel-confirm'));
      await t.pump();
      expect(api.cancelPosts, 1);
      expect(key('cancel-sending'), findsOneWidget);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      api.phase = 'cancelled';
      api.delayed!.complete(api.review());
      await t.pump();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(api.cancelEnded, 1);
      expect(find.textContaining('取消结果尚未确认'), findsOneWidget);
      expect(find.textContaining('取消已确认'), findsNothing);
      await finish(t);
    },
  );

  testWidgets(
    'conflicting visible account blocks cancellation before sending',
    (t) async {
      final api = await cancellation(t)
        ..other = (userId: 'other', ownerId: 'other');
      await tap(t, key('cancel-confirm'));
      await t.pumpAndSettle();
      expect(api.cancelPosts, 0);
      expect(api.cancelEnded, 1);
      expect(find.text(accountConflict), findsOneWidget);
      await finish(t);
    },
  );

  Future<void> pairStream(WidgetTester t) async {
    await tap(t, key('login'));
    await t.pumpAndSettle();
    await t.enterText(key('proof'), 'f' * 32);
    await tap(t, key('confirm-login'));
    await t.pumpAndSettle();
  }

  Future<Orders> streaming(WidgetTester t) async {
    final api = await start(t, queued: true);
    await tap(t, key('read-original'));
    await t.pumpAndSettle();
    await tap(t, key('view-stream'));
    await t.pumpAndSettle();
    expect(api.retired, 1);
    expect(api.streamReads, 0);
    await pairStream(t);
    expect(api.streamReads, 1);
    expect(find.byKey(const ValueKey('stream-temporary')), findsOneWidget);
    return api;
  }

  Future<void> tick(WidgetTester t) async {
    await t.pump(const Duration(milliseconds: 310));
    await t.pump();
  }

  testWidgets(
    'duplicate cumulative frames replace, reset and then yield to the verified commit',
    (t) async {
      final api = await streaming(t);
      await tick(t);
      expect(find.text('临时'), findsOneWidget);
      expect(find.text('临时临时'), findsNothing);
      api.nextFrame = Orders.frame(prefix: '临时🍊', number: '2');
      await tick(t);
      expect(find.text('临时🍊'), findsOneWidget);
      api.nextFrame = Orders.frame(attempt: 2, prefix: '新尝试');
      await tick(t);
      expect(find.text('临时🍊'), findsNothing);
      expect(find.text('新尝试'), findsOneWidget);
      expect(find.textContaining('上一轮的临时内容已清除'), findsOneWidget);
      api.nextFrame = Orders.frame(
        attempt: 2,
        prefix: null,
        phase: 'succeeded',
        committed: '最终回复',
      );
      await tick(t);
      expect(find.text('新尝试'), findsNothing);
      expect(find.text('最终回复'), findsOneWidget);
      expect(find.textContaining('实际费用 110'), findsOneWidget);
      expect(api.submits, 0);
      expect(api.cancelPosts, 0);
      await finish(t);
      expect(api.streamRetired, 1);
    },
  );
  testWidgets(
    'reconnect discards the expired display and pairs for the original job only',
    (t) async {
      final api = await streaming(t)
        ..streamError = 'STREAM_UNAVAILABLE';
      await tick(t);
      expect(find.text('临时'), findsNothing);
      expect(find.textContaining('连接中断'), findsOneWidget);
      expect(api.streamRetired, 1);
      api.streamError = null;
      api.nextFrame = Orders.frame(generation: 'gen-2', prefix: '恢复的进度');
      await pairStream(t);
      expect(find.text('恢复的进度'), findsOneWidget);
      expect(api.streamBegins, 2);
      expect(api.submits, 0);
      expect(api.reads, 1);
      api.streamError = 'ACCOUNT_KEY_INACTIVE';
      await tick(t);
      expect(find.text('恢复的进度'), findsNothing);
      expect(api.streamRetired, 2);
      await finish(t);
    },
  );
  testWidgets(
    'old generation and missing progress never retain untrusted text',
    (t) async {
      final api = await streaming(t);
      api.nextFrame = Orders.frame(generation: 'stale', prefix: '迟到内容');
      await tick(t);
      expect(find.text('临时'), findsNothing);
      expect(find.text('迟到内容'), findsNothing);
      expect(api.streamRetired, 1);
      await finish(t);
    },
  );
  testWidgets(
    'pending read timeout removes content and ignores late committed text',
    (t) async {
      final api = await streaming(t)
        ..lateFrame = Completer();
      await tick(t);
      await t.pump(const Duration(seconds: 4));
      api.lateFrame!.complete(
        Orders.frame(prefix: null, phase: 'succeeded', committed: '晚到'),
      );
      await t.pump();
      expect(find.text('临时'), findsNothing);
      expect(find.text('晚到'), findsNothing);
      expect(api.streamRetired, 1);
      await finish(t);
    },
  );
  Future<void> advance(WidgetTester t, int milliseconds) async {
    await t.pump(Duration(milliseconds: milliseconds));
    await t.pump();
  }

  String health(WidgetTester t) => t
      .state<PersonalOrderPanelState>(find.byType(PersonalOrderPanel))
      .streamDiagnostic;

  for (final cause in [
    'STREAM_STATUS_BUSY',
    'STREAM_COMMIT_BUSY',
    'STREAM_STATUS_TIMEOUT',
    'STREAM_COMMIT_TIMEOUT',
  ]) {
    testWidgets(
      'bounded read recovery $cause clears text and only rechecks original job',
      (t) async {
        final api = await streaming(t)
          ..streamError = cause;
        await tick(t);
        expect(find.text('临时'), findsNothing);
        expect(find.byKey(const ValueKey('stream-recovery')), findsOneWidget);
        expect(find.textContaining('1/2'), findsOneWidget);
        expect(
          health(t),
          contains(
            cause.contains('COMMIT') ? 'state=commit-' : 'state=status-',
          ),
        );
        expect(api.streamRetired, 0);
        await advance(t, 180);
        expect(find.textContaining('2/2'), findsOneWidget);
        api.streamError = null;
        api.nextFrame = Orders.frame(
          prefix: null,
          phase: 'succeeded',
          committed: '已复核的回答',
        );
        await advance(t, 480);
        expect(find.byKey(const ValueKey('stream-recovery')), findsNothing);
        expect(find.text('已复核的回答'), findsOneWidget);
        expect(api.streamReads, 4);
        expect(api.streamBegins, 1);
        expect(api.submits, 0);
        expect(api.cancelPosts, 0);
        expect(health(t), startsWith('state=committed '));
        expect(health(t), isNot(contains('已复核')));
        await finish(t);
      },
    );
  }

  testWidgets(
    'a third failure requires explicit pairing instead of more GETs',
    (t) async {
      final api = await streaming(t)
        ..streamError = 'STREAM_COMMIT_BUSY';
      await tick(t);
      await advance(t, 180);
      await advance(t, 480);
      expect(find.textContaining('已停止自动核对'), findsOneWidget);
      expect(health(t), contains('commit-busy-exhausted'));
      expect(find.text('临时'), findsNothing);
      expect(api.streamRetired, 1);
      await advance(t, 16000);
      expect(api.streamReads, 4);
      expect(api.submits, 0);
      expect(api.cancelPosts, 0);
      await finish(t);
    },
  );

  testWidgets('no downgrade to previews after failed commit read', (t) async {
    final api = await streaming(t)
      ..streamError = 'STREAM_COMMIT_BUSY';
    await tick(t);
    api.streamError = null;
    api.nextFrame = Orders.frame(prefix: '迟到的预览');
    await advance(t, 180);
    expect(find.text('迟到的预览'), findsNothing);
    expect(api.streamRetired, 1);
    expect(health(t), contains('state=mismatch'));
    await finish(t);
  });

  testWidgets('generation remains bound even while body is hidden', (t) async {
    final api = await streaming(t)
      ..streamError = 'STREAM_STATUS_BUSY';
    await tick(t);
    api.streamError = null;
    api.nextFrame = Orders.frame(
      generation: 'other',
      prefix: null,
      phase: 'succeeded',
      committed: '外来内容',
    );
    await advance(t, 180);
    expect(find.text('外来内容'), findsNothing);
    expect(api.streamRetired, 1);
    await finish(t);
  });

  for (final code in [
    'ACCOUNT_KEY_INACTIVE',
    'RESULT_EXPIRED',
    'RESULT_NOT_VISIBLE',
    'STREAM_RESPONSE_INVALID',
    'STREAM_SESSION_CHANGED',
    'PRIVATE_UNEXPECTED_ERROR',
  ]) {
    testWidgets('deny $code during recovery without another retry', (t) async {
      final api = await streaming(t)
        ..streamError = 'STREAM_STATUS_BUSY';
      await tick(t);
      api.streamError = code;
      await advance(t, 180);
      await advance(t, 5000);
      expect(api.streamRetired, 1);
      expect(api.streamReads, 3);
      expect(find.text('临时'), findsNothing);
      expect(find.byKey(const ValueKey('stream-recovery')), findsNothing);
      expect(health(t), isNot(contains(code)));
      expect(find.textContaining('PRIVATE_UNEXPECTED_ERROR'), findsNothing);
      expect(api.submits, 0);
      await finish(t);
    });
  }

  testWidgets(
    'change in visible account stops pending recovery before any read',
    (t) async {
      final api = await streaming(t)
        ..streamError = 'STREAM_COMMIT_BUSY';
      await tick(t);
      api.other = (userId: 'bob', ownerId: 'another');
      await advance(t, 250);
      expect(api.streamReads, 2);
      expect(api.streamRetired, 1);
      expect(health(t), contains('state=identity'));
      await finish(t);
    },
  );
  testWidgets('close cancels backoff without displaying or sending anything', (
    t,
  ) async {
    final api = await streaming(t)
      ..streamError = 'STREAM_STATUS_BUSY';
    await tick(t);
    // Do not advance the fake clock through the retry timer before tapping.
    await t.ensureVisible(key('disconnect'));
    await t.pump();
    expect(api.streamReads, 2);
    await t.tap(key('disconnect'));
    await t.pump();
    expect(api.streamReads, 2);
    await advance(t, 5000);
    expect(api.streamReads, 2);
    expect(api.streamRetired, 1);
    expect(find.text('临时'), findsNothing);
    expect(api.submits, 0);
    await finish(t);
  });
  testWidgets(
    'disconnect while the recovery GET is pending fences its eventual body',
    (t) async {
      final api = await streaming(t)
        ..streamError = 'STREAM_STATUS_BUSY';
      await tick(t);
      api.streamError = null;
      api.lateFrame = Completer<LiveTextFrame>();
      await advance(t, 180);
      expect(api.streamReads, 3);
      await tap(t, key('disconnect'));
      api.lateFrame!.complete(
        Orders.frame(
          prefix: null,
          phase: 'succeeded',
          committed: 'stale-after-close',
        ),
      );
      await advance(t, 5000);
      expect(find.text('stale-after-close'), findsNothing);
      expect(api.streamReads, 3);
      expect(api.streamRetired, 1);
      expect(api.submits, 0);
      await finish(t);
    },
  );

  testWidgets('retry cannot refresh the four second visibility deadline', (
    t,
  ) async {
    final api = await streaming(t)
      ..streamError = 'STREAM_COMMIT_TIMEOUT';
    await tick(t);
    api.streamError = null;
    api.lateFrame = Completer<LiveTextFrame>();
    await advance(t, 180);
    await advance(t, 3520);
    expect(api.streamRetired, 1);
    api.lateFrame!.complete(
      Orders.frame(prefix: null, phase: 'succeeded', committed: '晚到的结果'),
    );
    await advance(t, 200);
    expect(find.text('晚到的结果'), findsNothing);
    expect(health(t), contains('visibility-expired'));
    expect(api.streamReads, 3);
    expect(api.submits, 0);
    await finish(t);
  });

  testWidgets('stream to cancellation requires a separate fresh pairing', (
    t,
  ) async {
    final api = await streaming(t);
    await tap(t, find.byKey(const ValueKey('stream-to-cancel')));
    await t.pumpAndSettle();
    expect(find.text('临时'), findsNothing);
    expect(api.streamRetired, 1);
    expect(find.text('登录并授权取消任务'), findsOneWidget);
    expect(api.cancelPosts, 0);
    expect(api.cancelReads, 0);
    await finish(t);
  });
  testWidgets(
    'empty result replaces the preview without inventing a final token',
    (t) async {
      final api = await streaming(t);
      api.nextFrame = Orders.frame(
        prefix: null,
        phase: 'succeeded',
        committed: '',
      );
      await tick(t);
      expect(find.text('临时'), findsNothing);
      expect(find.text('（空回复）'), findsOneWidget);
      await finish(t);
    },
  );
}
