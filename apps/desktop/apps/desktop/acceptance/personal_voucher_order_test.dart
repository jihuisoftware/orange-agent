// Run with check-personal-order.py --voucher --order-desktop … --order-bridge …
// Local TLS, a disposable identity and the pinned CPU model. No merchant.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/ledger_amount.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/personal_checkout.dart';
import 'package:orange_desktop/src/rust/api/personal_jobs.dart' show JobLogin;
import 'package:orange_desktop/src/rust/api/personal_order.dart';
import 'package:orange_desktop/src/rust/api/personal_result.dart';
import 'package:orange_desktop/src/rust/api/personal_wallet.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final root = Platform.environment['ORANGE_DIALOGUE_DIR']!;
  final pem = File('$root/tls/ca.pem').readAsStringSync();
  Future<String> waitFor(String name) async {
    final file = File('$root/$name');
    final end = DateTime.now().add(const Duration(seconds: 90));
    while (!file.existsSync()) {
      if (DateTime.now().isAfter(end)) fail('Timed out waiting for $name');
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    return file.readAsStringSync();
  }

  void signal(String name, Object content) {
    final tmp = File('$root/$name.pending');
    tmp.writeAsStringSync(jsonEncode(content), flush: true);
    tmp.renameSync('$root/$name');
  }

  Future<String> proof(JobLogin login, String scope) async {
    final uri = Uri.parse(login.loginUrl);
    expect(uri.origin, 'https://127.0.0.1:43122');
    expect(uri.queryParameters.keys, unorderedEquals(['grant', 'verifier']));
    signal('$scope.json', uri.queryParameters);
    return waitFor('$scope.proof');
  }

  test(
    'one USD wallet from redemption through CPU delivery and partial refund',
    () async {
      expect(usdSandbox, isTrue);
      await RustLib.init(
        externalLibrary: ExternalLibrary.open(
          Platform.environment['ORANGE_DIALOGUE_LIB']!,
        ),
      );
      final dir = Directory('$root/host')..createSync();
      final session = await host.initializeHost(
        applicationDataDirectory: dir.path,
      );
      final h = session.handle;
      try {
        final checkout = await beginCheckoutLogin(
          handle: h,
          localCertificatePem: pem,
        );
        final buyer = checkout.pairingHandle;
        await confirmCheckoutLogin(
          handle: h,
          pairingHandle: buyer,
          proof: await proof(checkout, 'checkout'),
        );
        final catalog = await readCheckoutStatusCatalog(
          handle: h,
          pairingHandle: buyer,
        );
        expect(catalog.orders, isEmpty);
        expect(catalog.offers, isEmpty);
        final card = await waitFor('test-card');
        File('$root/test-card').deleteSync();
        final amount = ledgerInput('10.00')!;
        for (var n = 0; n < 2; n++) {
          expect(
            await redeemComputeCard(
              handle: h,
              pairingHandle: buyer,
              confirmation: catalog.confirmation,
              code: card,
            ),
            amount,
          );
        }
        await disconnectCheckoutLogin(handle: h, pairingHandle: buyer);

        final order = await beginOrderLogin(
          handle: h,
          localCertificatePem: pem,
        );
        final pairing = order.pairingHandle;
        await confirmOrderLogin(
          handle: h,
          pairingHandle: pairing,
          proof: await proof(order, 'order'),
        );
        await waitFor('verified-credit');
        Future<OrderContext> context() =>
            readOrderContext(handle: h, pairingHandle: pairing);
        final user = await context();
        expect([user.ownerId, user.userId], [catalog.ownerId, catalog.userId]);
        expect(user.budgets, isEmpty);
        Future<void> budget(String limit) => createFirstOrderBudget(
          handle: h,
          pairingHandle: pairing,
          userId: user.userId,
          ownerId: user.ownerId,
          limit: limit,
          confirmed: true,
        );
        await expectLater(
          budget(ledgerInput('10.000001')!),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'ORDER_BALANCE',
            ),
          ),
        );
        await budget(amount);
        await budget(amount);
        final rootBudget = (await context()).budgets.single;
        expect(rootBudget.remaining, amount);
        final model = (await listOrderModelsV2(
          handle: h,
          pairingHandle: pairing,
        )).single;
        final quota = await readSharingStatusV2(
          handle: h,
          pairingHandle: pairing,
        );
        expect(quota.sandboxFunds, isTrue);
        expect(quota.routes.single.jobsLeft, 1);
        OrderDraft draft([String? selection]) => OrderDraft(
          userId: user.userId,
          ownerId: user.ownerId,
          budgetId: rootBudget.id,
          modelVersion: model.modelVersion,
          modelSha256: model.modelSha256,
          region: 'jp',
          additionalRegions: const [],
          preference: 'speed',
          outputLimit: 32,
          networkScope: 'friends',
          prompt: 'Reply only with the word orange.',
          ceiling: ledgerInput('0.000990')!,
          consentToUpload: selection != null,
          selectionId: selection,
        );
        final offer = (await discoverScopedTextOffers(
          handle: h,
          pairingHandle: pairing,
          draft: draft(),
        )).single;
        expect(offer.source, 'friend_grant');
        expect(offer.feeBps, independentMarket ? 0 : 500);
        final quote = await prepareScopedTextOrder(
          handle: h,
          pairingHandle: pairing,
          draft: draft(offer.selectionId),
        );
        expect(quote.purchased, quote.maximum);
        expect(quote.earned, '0');
        expect(quote.gift, '0');
        final job = await submitTextOrder(
          handle: h,
          pairingHandle: pairing,
          confirmation: quote.confirmation,
          consentToHold: true,
        );
        expect(job.invocationId, quote.invocationId);
        expect(job.reserved, quote.maximum);
        signal('submitted.json', {
          'job': job.jobId,
          'invocation': job.invocationId,
        });
        await waitFor('settled');
        final recovered = await recoverTextOrder(
          handle: h,
          pairingHandle: pairing,
          invocationId: job.invocationId,
        );
        expect(recovered.jobId, job.jobId);
        expect(recovered.settlement, 'settled');
        final charge = int.parse(recovered.charge!);
        expect(charge, inInclusiveRange(1, int.parse(quote.maximum)));
        final result = await beginResultLogin(
          handle: h,
          localCertificatePem: pem,
        );
        await confirmResultLogin(
          handle: h,
          pairingHandle: result.pairingHandle,
          proof: await proof(result, 'result'),
        );
        final response = await readTextAnswer(
          handle: h,
          pairingHandle: result.pairingHandle,
          key: TextResultKey(
            userId: user.userId,
            ownerId: user.ownerId,
            invocationId: job.invocationId,
            jobId: job.jobId,
          ),
        );
        expect(response.text.toLowerCase().contains('orange'), isTrue);
        await disconnectResultLogin(
          handle: h,
          pairingHandle: result.pairingHandle,
        );
        await disconnectOrderLogin(handle: h, pairingHandle: pairing);

        final history = await beginActivityLogin(
          handle: h,
          localCertificatePem: pem,
        );
        await confirmActivityLogin(
          handle: h,
          pairingHandle: history.pairingHandle,
          proof: await proof(history, 'history'),
        );
        final page = await readWalletActivity(
          handle: h,
          pairingHandle: history.pairingHandle,
          category: 'all',
        );
        expect(page.ownerId, user.ownerId);
        final unspent = int.parse(amount) - charge;
        expect(page.balances.purchased, (unspent % 10000).toString());
        expect(page.balances.refundHeld, '0');
        expect(page.balances.reservedPurchased, '0');
        expect(
          page.data.map((e) => e.kind),
          unorderedEquals([
            'voucher',
            'reservation',
            'settlement',
            'refund_hold',
            'refund_end',
          ]),
        );
        final refund = page.data
            .singleWhere((m) => m.kind == 'refund_end')
            .refund!;
        expect(refund.state, 'succeeded');
        expect(refund.amountMinor, (unspent ~/ 10000).toString());
        await disconnectActivityLogin(
          handle: h,
          pairingHandle: history.pairingHandle,
        );
        signal('verified-wallet', true);
      } finally {
        await host.closeHost(handle: h);
        RustLib.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
