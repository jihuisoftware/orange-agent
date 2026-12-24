// Real Flutter bindings + local TLS. Only the browser sign-in and external
// merchant are fixtures. No raw bearer token or response is written to disk.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/gateway.dart'
    show codexSharedOffers;
import 'package:orange_desktop/src/rust/api/personal_jobs.dart' show JobLogin;
import 'package:orange_desktop/src/rust/api/personal_order.dart';
import 'package:orange_desktop/src/rust/api/personal_supply.dart';
import 'package:orange_desktop/src/rust/api/personal_checkout.dart';
import 'package:orange_desktop/src/rust/api/personal_result.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final settle = Platform.environment['ORANGE_TEST_SETTLE_PURCHASE'] == '1';
  final tmp = Directory(Platform.environment['ORANGE_DIALOGUE_DIR']!);
  final pem = File('${tmp.path}/tls/ca.pem').readAsStringSync();
  Future<String> readSignal(String name) async {
    final f = File('${tmp.path}/$name');
    final deadline = DateTime.now().add(const Duration(seconds: 130));
    while (!f.existsSync()) {
      if (DateTime.now().isAfter(deadline)) fail('Missing test barrier $name');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return f.readAsStringSync();
  }

  void signal(String name, Object content) {
    final pending = File('${tmp.path}/$name.pending');
    pending.writeAsStringSync(jsonEncode(content), flush: true);
    pending.renameSync('${tmp.path}/$name');
  }

  Future<String> proof(JobLogin login, String operation) async {
    final uri = Uri.parse(login.loginUrl);
    expect(uri.origin, 'https://127.0.0.1:43122');
    expect(
      uri.path,
      operation == 'statement'
          ? '/api/v1/auth/desktop-supply-statement'
          : operation == 'owner'
          ? '/api/v1/auth/desktop-supply-sharing'
          : operation == 'refund' || operation == 'remaining'
          ? '/api/v1/auth/desktop-test-refund'
          : operation == 'checkout' || operation == 'appeal'
          ? '/api/v1/auth/desktop-test-checkout'
          : operation == 'reconnect'
          ? '/api/v1/auth/desktop-text-order'
          : '/api/v1/auth/desktop-text-$operation',
    );
    expect(uri.queryParameters.keys, unorderedEquals(['grant', 'verifier']));
    signal('$operation.json', uri.queryParameters);
    return readSignal('$operation.proof');
  }

  test('paired desktop selects a reviewed source, spends only the test purchase and reads original output', () async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_DIALOGUE_LIB']!,
      ),
    );
    late final OwnerSharing listing;
    final provider = await host.initializeHost(
      applicationDataDirectory: (Directory(
        '${tmp.path}/provider',
      )..createSync()).path,
    );
    try {
      const auth = SupplyAuthorization.sharing;
      final login = await beginSupplyLogin(
        handle: provider.handle,
        authorization: auth,
        localCertificatePem: pem,
      );
      await confirmSupplyLogin(
        handle: provider.handle,
        authorization: auth,
        pairingHandle: login.pairingHandle,
        proof: await proof(login, 'owner'),
      );
      Future<OwnerSharing> page() => readOwnerSharing(
        handle: provider.handle,
        pairingHandle: login.pairingHandle,
      );
      final before = await page();
      listing = before;
      if (settle) expect(before.sources, isEmpty);
      final friend = settle ? null : before.sources.single;
      final rate = friend == null
          ? before.rates.single
          : before.rates.singleWhere(
              (r) => r.priceVersion == friend.priceVersion,
            );
      final upper = friend == null
          ? null
          : before.rates.singleWhere((r) => r.priceVersion == friend.peakPrice);
      if (friend != null) {
        expect(rate.rateGroup, upper!.rateGroup);
        expect(friend.source, 'friend_grant');
      }
      Future<String> write(String? id) => changePricedSharing(
        handle: provider.handle,
        pairingHandle: login.pairingHandle,
        intent: SharingIntent(
          ownerId: before.ownerId,
          userId: before.userId,
          nodeId: rate.nodeId,
          action: id == null ? 'publish' : 'unlist',
          rate: id == null ? rate : null,
          peakRate: id == null ? upper : null,
          sourceId: id,
          maxJobs: id == null ? 1 : 0,
          maxCredits: id == null ? '900' : '0',
          endsUnix: id == null ? before.observedUnix + 600 : 0,
          approveFree: false,
          confirmed: true,
        ),
      );
      final listed = await write(null);
      if (friend == null) {
        final active = (await page()).sources.single;
        expect(active.source, 'public_listing');
        expect(active.sourceId, listed);
        expect(active.priceVersion, rate.priceVersion);
      } else {
        expect(
          (await page()).sources
              .singleWhere((s) => s.sourceId == listed)
              .peakPrice,
          upper!.priceVersion,
        );
        expect(
          (await page()).sources.map((s) => s.sourceId),
          unorderedEquals([friend.sourceId, listed]),
        );
        expect(await write(listed), listed);
        expect((await page()).sources.single.sourceId, friend.sourceId);
      }
      await disconnectSupplyLogin(
        handle: provider.handle,
        authorization: auth,
        pairingHandle: login.pairingHandle,
      );
    } finally {
      await host.closeHost(handle: provider.handle);
    }
    final storage = Directory('${tmp.path}/host')..createSync();
    late final String originalOrder;
    late final int spent;
    final session = await host.initializeHost(
      applicationDataDirectory: storage.path,
    );
    var h = session.handle;
    var open = true;
    try {
      final purchase = await beginCheckoutLogin(
        handle: h,
        localCertificatePem: pem,
      );
      final buyer = purchase.pairingHandle;
      await confirmCheckoutLogin(
        handle: h,
        pairingHandle: buyer,
        proof: await proof(purchase, 'checkout'),
      );
      final catalog = await readCheckoutStatusCatalog(
        handle: h,
        pairingHandle: buyer,
      );
      expect(catalog.orders, isEmpty);
      final pack = catalog.offers.single;
      expect(pack.regional?.region, 'us');
      expect(pack.regional?.baseUsdMinor, '500');
      expect(pack.regional?.channel, 'stripe_test');
      expect(
        [pack.currency, pack.amountMinor, pack.microcredits],
        ['usd', '500', '9000'],
      );
      final record = await createTestCheckout(
        handle: h,
        pairingHandle: buyer,
        confirmation: catalog.confirmation,
        offer: pack,
      );
      originalOrder = record.orderId;
      expect(record.state, 'created');
      expect(record.offer.regional, pack.regional);
      final opened = await openTestCheckout(
        handle: h,
        pairingHandle: buyer,
        orderId: record.orderId,
      );
      expect(opened.record.state, 'open');
      // Check the hosted sandbox reference without navigating to any URL.
      expect(
        opened.checkoutUrl?.startsWith(
          'https://checkout.stripe.com/c/pay/cs_test_',
        ),
        true,
      );
      signal('opened.json', record.orderId);
      await readSignal('wrong-mode');
      Future<CheckoutRecord> reconcile() => reconcileTestCheckout(
        handle: h,
        pairingHandle: buyer,
        orderId: record.orderId,
      );
      await expectLater(
        reconcile(),
        throwsA(
          isA<host.BridgeError>().having(
            (e) => e.code,
            'code',
            'CHECKOUT_REJECTED',
          ),
        ),
      );
      await expectLater(
        reconcile(),
        throwsA(
          isA<host.BridgeError>().having(
            (e) => e.code,
            'code',
            'CHECKOUT_READ_REQUIRED',
          ),
        ),
      );
      signal('rejected.json', true);
      await readSignal('sandbox');
      Future<CheckoutRecord> lookup() => readTestCheckout(
        handle: h,
        pairingHandle: buyer,
        orderId: record.orderId,
      );
      expect((await lookup()).state, 'open');
      expect((await reconcile()).state, 'credited');
      expect((await lookup()).state, 'credited');
      await disconnectCheckoutLogin(handle: h, pairingHandle: buyer);

      final o = await beginOrderLogin(handle: h, localCertificatePem: pem);
      var pairing = o.pairingHandle;
      await confirmOrderLogin(
        handle: h,
        pairingHandle: pairing,
        proof: await proof(o, 'order'),
      );
      var user = await readOrderContext(handle: h, pairingHandle: pairing);
      if (settle) {
        expect(user.budgets, isEmpty);
        Future<void> create(String limit, {bool confirmed = true}) =>
            createFirstOrderBudget(
              handle: h,
              pairingHandle: pairing,
              userId: user.userId,
              ownerId: user.ownerId,
              limit: limit,
              confirmed: confirmed,
            );
        await expectLater(
          create('9000', confirmed: false),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'ORDER_INPUT_INVALID',
            ),
          ),
        );
        await expectLater(
          create('9001'),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'ORDER_BALANCE',
            ),
          ),
        );
        expect(
          (await readOrderContext(handle: h, pairingHandle: pairing)).budgets,
          isEmpty,
        );
        await create('9000');
        await create('9000');
        await expectLater(
          create('8999'),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'ORDER_REJECTED',
            ),
          ),
        );
        user = await readOrderContext(handle: h, pairingHandle: pairing);
        expect(user.budgets.single.remaining, '9000');
      }
      expect([user.userId, user.ownerId], [catalog.userId, catalog.ownerId]);
      final m = (await listOrderModelsV2(
        handle: h,
        pairingHandle: pairing,
      )).single;
      expect(m.networkEnabled, true);
      final quota = await readSharingStatusV2(
        handle: h,
        pairingHandle: pairing,
      );
      expect(quota.sandboxFunds, true);
      if (settle) {
        expect(
          quota.routes.map((r) => r.region),
          unorderedEquals(['us', 'jp']),
        );
        expect(
          quota.routes.every(
            (r) => r.source == 'public_listing' && r.jobsLeft == 1,
          ),
          true,
        );
        expect(user.ownerId, isNot(listing.ownerId));
        expect(user.userId, isNot(listing.userId));
      } else {
        expect(quota.routes.single.jobsLeft, 1);
      }
      OrderDraft draft({String? chosen}) => OrderDraft(
        userId: user.userId,
        ownerId: user.ownerId,
        budgetId: user.budgets.single.id,
        modelVersion: m.modelVersion,
        modelSha256: m.modelSha256,
        region: 'us',
        additionalRegions: const ['hk', 'jp'],
        preference: settle ? 'cost' : 'speed',
        outputLimit: 32,
        networkScope: settle ? 'public' : 'friends',
        prompt: 'Reply only with the word orange.',
        ceiling: '990',
        consentToUpload: chosen != null,
        selectionId: chosen,
      );
      final codex = Platform.environment.containsKey('ORANGE_CODEX_BIN');
      final discover = codex ? codexSharedOffers : discoverScopedTextOffers;
      Future<List<OrderOffer>> search() =>
          discover(handle: h, pairingHandle: pairing, draft: draft());
      if (settle) {
        final prior = await search();
        expect(prior.map((o) => o.region), ['us', 'jp']);
        expect(prior.first.inputPrice, '500');
        signal('selection.json', true);
        await readSignal('price-changed');
        await expectLater(
          prepareScopedTextOrder(
            handle: h,
            pairingHandle: pairing,
            draft: draft(chosen: prior.first.selectionId),
          ),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'ORDER_OFFER_CHANGED',
            ),
          ),
        );
        signal('stale.json', true);
        await readSignal('retry-match');
      }
      final matchesNow = await search();
      if (codex) {
        stdout.writeln(
          'CODEX_SHARED offers=${matchesNow.length} source=${draft().networkScope}',
        );
      }
      if (settle) {
        expect(matchesNow.map((o) => o.region), ['jp', 'us']);
        expect(matchesNow.last.inputPrice, '3500');
      }
      final offer = matchesNow.first;
      expect(offer.region, "jp");
      if (settle) {
        expect(offer.source, 'public_listing');
      } else {
        expect(offer.source, 'friend_grant');
        expect(offer.providerAlias, quota.routes.single.providerAlias);
      }
      final q = await prepareScopedTextOrder(
        handle: h,
        pairingHandle: pairing,
        draft: draft(chosen: offer.selectionId),
      );
      expect(q.region, offer.region);
      expect(q.nodeId, offer.nodeId);
      expect(q.priceVersion, offer.priceVersion);
      expect(q.nodeId, matches(RegExp(r'^offer\.[0-9a-f]{64}$')));
      expect(q.priceVersion, matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(q.purchased, q.maximum);
      expect(q.gift, '0');
      expect(q.earned, '0');
      expect(BigInt.parse(q.maximum) > BigInt.zero, true);
      final submitted = submitTextOrder(
        handle: h,
        pairingHandle: pairing,
        confirmation: q.confirmation,
        consentToHold: true,
      );
      final OrderReceipt job;
      if (settle) {
        await expectLater(
          submitted,
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'ORDER_UNCONFIRMED',
            ),
          ),
        );
        await disconnectOrderLogin(handle: h, pairingHandle: pairing);
        await host.closeHost(handle: h);
        open = false;
        // closeHost requests shutdown. The actor releases the workspace
        // lock asynchronously, even with no running model.
        for (var attempt = 0; ; attempt++) {
          try {
            h = (await host.initializeHost(
              applicationDataDirectory: storage.path,
            )).handle;
            open = true;
            break;
          } on host.BridgeError catch (e) {
            if (e.code != 'HOST_BUSY' || attempt >= 20) {
              fail('Reopen: ${e.code}');
            }
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        }
        final reconnect = await beginOrderLogin(
          handle: h,
          localCertificatePem: pem,
        );
        pairing = reconnect.pairingHandle;
        await confirmOrderLogin(
          handle: h,
          pairingHandle: pairing,
          proof: await proof(reconnect, 'reconnect'),
        );
        final restored = await readOrderContext(
          handle: h,
          pairingHandle: pairing,
        );
        expect(
          [restored.userId, restored.ownerId],
          [user.userId, user.ownerId],
        );
        final bookmark = restored.recent.single;
        expect(bookmark.invocationId, q.invocationId);
        expect(bookmark.jobId, isNull);
        job = await recoverTextOrder(
          handle: h,
          pairingHandle: pairing,
          invocationId: bookmark.invocationId,
        );
        final bound = (await readOrderContext(
          handle: h,
          pairingHandle: pairing,
        )).recent.single;
        expect(bound.jobId, job.jobId);
      } else {
        job = await submitted;
      }
      expect(job.invocationId, q.invocationId);
      expect(job.reserved, q.maximum);
      signal('submitted.json', {
        'invocation': job.invocationId,
        'job': job.jobId,
      });
      await readSignal('settled');
      final recovered = await recoverTextOrder(
        handle: h,
        pairingHandle: pairing,
        invocationId: job.invocationId,
      );
      expect(recovered.jobId, job.jobId);
      expect(recovered.settlement, 'settled');
      spent = int.parse(recovered.charge!);
      expect(
        int.parse(recovered.charge!),
        inInclusiveRange(1, int.parse(q.maximum)),
      );
      final r = await beginResultLogin(handle: h, localCertificatePem: pem);
      await confirmResultLogin(
        handle: h,
        pairingHandle: r.pairingHandle,
        proof: await proof(r, 'result'),
      );
      final answer = await readTextAnswer(
        handle: h,
        pairingHandle: r.pairingHandle,
        key: TextResultKey(
          userId: user.userId,
          ownerId: user.ownerId,
          invocationId: q.invocationId,
          jobId: job.jobId,
        ),
      );
      expect(answer.text.toLowerCase().contains('orange'), true);
      await disconnectResultLogin(handle: h, pairingHandle: r.pairingHandle);
      await disconnectOrderLogin(handle: h, pairingHandle: pairing);
      final refund = await beginRefundLogin(
        handle: h,
        localCertificatePem: pem,
      );
      await confirmRefundLogin(
        handle: h,
        pairingHandle: refund.pairingHandle,
        proof: await proof(refund, 'refund'),
      );
      Future<RefundSnapshot> status([String? minor]) => readTestRefund(
        handle: h,
        pairingHandle: refund.pairingHandle,
        orderId: record.orderId,
        amountMinor: minor,
      );
      final lot = await status("100");
      expect(lot.heldMicrocredits, '1800');
      expect(int.parse(lot.maximumMinor), lessThan(500));
      Future<RefundEntry> decide(RefundSnapshot value, {bool cancel = false}) =>
          decideTestRefund(
            handle: h,
            pairingHandle: refund.pairingHandle,
            snapshot: value,
            confirmed: true,
            cancel: cancel,
          );
      final requested = await decide(lot);
      expect(requested.state, 'held');
      final active = await status();
      expect(active.maximumMinor, '0');
      expect(active.latest?.refundId, requested.refundId);
      expect((await decide(active, cancel: true)).state, 'cancelled');
      final released = await status();
      expect(released.maximumMinor, lot.maximumMinor);
      expect(released.latest?.state, 'cancelled');
      await disconnectRefundLogin(
        handle: h,
        pairingHandle: refund.pairingHandle,
      );
    } on host.BridgeError catch (e) {
      fail('Buyer: ${e.code}');
    } finally {
      if (open) await host.closeHost(handle: h);
    }
    if (settle) {
      final income = await host.initializeHost(
        applicationDataDirectory: '${tmp.path}/provider',
      );
      final handle = income.handle;
      try {
        const auth = SupplyAuthorization.statement;
        final login = await beginSupplyLogin(
          handle: handle,
          authorization: auth,
          localCertificatePem: pem,
        );
        final pairing = login.pairingHandle;
        await confirmSupplyLogin(
          handle: handle,
          authorization: auth,
          pairingHandle: pairing,
          proof: await proof(login, 'statement'),
        );
        Future<StatementEntry> check(String state) async {
          final page = await readSupplyStatement(
            handle: handle,
            pairingHandle: pairing,
            category: 'delivered',
          );
          expect(
            [page.userId, page.ownerId],
            [listing.userId, listing.ownerId],
          );
          expect(page.withdrawable, false);
          expect(page.nextCursor, isNull);
          final entry = page.data.single;
          expect(entry.state, state);
          expect(entry.category, 'delivered');
          expect(entry.eligibleUnix, isNotNull);
          expect(entry.releasedUnix != null, state == 'available');
          expect(BigInt.parse(entry.units!), greaterThan(BigInt.zero));
          expect(page.reserved, '0');
          expect([
            page.pending,
            page.available,
          ], state == 'available' ? ['0', entry.units] : [entry.units, '0']);
          return entry;
        }

        final original = await check('pending');
        signal('pending.json', original.units!);
        for (final (state, ready, done) in [
          ('review', 'review-ready', 'reviewed.json'),
          ('on_hold', 'income-held', 'held-read.json'),
          ('review', 'income-reviewable', 'reviewable-read.json'),
          ('available', 'income-ready', 'credited-income.json'),
        ]) {
          await readSignal(ready);
          final entry = await check(state);
          expect(
            [entry.reference, entry.units, entry.eligibleUnix],
            [original.reference, original.units, original.eligibleUnix],
          );
          signal(done, true);
        }
        await disconnectSupplyLogin(
          handle: handle,
          authorization: auth,
          pairingHandle: pairing,
        );
      } finally {
        await host.closeHost(handle: handle);
      }

      // Reopen the buyer's original profile after the provider's credits have cleared.
      final buyer = await host.initializeHost(
        applicationDataDirectory: storage.path,
      );
      try {
        final appeal = await beginCheckoutLogin(
          handle: buyer.handle,
          localCertificatePem: pem,
        );
        await confirmCheckoutLogin(
          handle: buyer.handle,
          pairingHandle: appeal.pairingHandle,
          proof: await proof(appeal, 'appeal'),
        );
        final paused = await readCheckoutStatusCatalog(
          handle: buyer.handle,
          pairingHandle: appeal.pairingHandle,
        );
        expect(paused.spendingPaused, true);
        expect(paused.restrictedOrders, [originalOrder]);
        expect(paused.orders.single.orderId, originalOrder);
        expect(paused.orders.single.state, 'credited');
        await disconnectCheckoutLogin(
          handle: buyer.handle,
          pairingHandle: appeal.pairingHandle,
        );
        final login = await beginRefundLogin(
          handle: buyer.handle,
          localCertificatePem: pem,
        );
        final pairing = login.pairingHandle;
        await confirmRefundLogin(
          handle: buyer.handle,
          pairingHandle: pairing,
          proof: await proof(login, 'remaining'),
        );
        Future<RefundSnapshot> read([String? minor]) => readTestRefund(
          handle: buyer.handle,
          pairingHandle: pairing,
          orderId: originalOrder,
          amountMinor: minor,
        );
        final restricted = await read();
        expect(restricted.disputed, true);
        expect(restricted.maximumMinor, '0');
        await expectLater(
          read('1'),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'REFUND_CHANGED',
            ),
          ),
        );
        signal('refund-paused.json', true);
        await readSignal('refund-resumed');
        final latest = await read();
        expect(latest.disputed, false);
        expect(latest.latest?.state, 'cancelled');
        final minor = (9000 - spent) ~/ 18;
        expect(latest.maximumMinor, minor.toString());
        await expectLater(
          read((minor + 1).toString()),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'REFUND_CHANGED',
            ),
          ),
        );
        final quote = await read(latest.maximumMinor);
        expect(quote.heldMicrocredits, (minor * 18).toString());
        final pending = await decideTestRefund(
          handle: buyer.handle,
          pairingHandle: pairing,
          snapshot: quote,
          cancel: false,
          confirmed: true,
        );
        expect(pending.state, 'held');
        signal('return-held.json', pending.refundId);
        await readSignal('return-unknown');
        final uncertain = await read();
        expect(uncertain.latest?.refundId, pending.refundId);
        expect(uncertain.latest?.state, 'unknown');
        expect(uncertain.maximumMinor, '0');
        signal('unknown-read.json', true);
        await readSignal('return-complete');
        final done = await read();
        expect(done.latest?.refundId, pending.refundId);
        expect(done.latest?.state, 'succeeded');
        expect(done.latest?.amountMinor, minor.toString());
        expect(done.latest?.heldMicrocredits, quote.heldMicrocredits);
        expect(done.maximumMinor, '0');
        await disconnectRefundLogin(
          handle: buyer.handle,
          pairingHandle: pairing,
        );
      } finally {
        await host.closeHost(handle: buyer.handle);
      }
    }
    RustLib.dispose();
  }, timeout: const Timeout(Duration(minutes: 4)));
}
