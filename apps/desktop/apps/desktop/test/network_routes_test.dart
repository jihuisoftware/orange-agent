import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/ledger_amount.dart';
import 'package:orange_desktop/order_offers.dart';
import 'package:orange_desktop/owned_model.dart' show LocalWeights;
import 'package:orange_desktop/src/rust/api/personal_order.dart';

const draft = OrderDraft(
  networkScope: 'both',
  region: 'jp',
  additionalRegions: ['hk'],
  modelVersion: 'qwen35-9b-q4km-text-v1',
  modelSha256: LocalWeights.nine,
  userId: 'test',
  ownerId: 'personal',
  budgetId: 'b',
  prompt: 'synthetic',
  outputLimit: 100,
  ceiling: '900',
  consentToUpload: false,
);

OrderOffer row(
  String id, {
  String region = 'jp',
  int? fee,
  int? ms,
  bool friend = false,
  String input = '1000',
  String output = '1000',
  String minimum = '101',
}) => OrderOffer(
  selectionId: id,
  priceVersion: 'commit-$id',
  nodeId: 'offer.${id * 64}',
  source: friend ? 'friend_grant' : 'public_listing',
  providerAlias: id * 64,
  region: region,
  modelVersion: draft.modelVersion,
  estimatedMs: ms,
  inputPrice: input,
  outputPrice: output,
  minimumHold: minimum,
  outputLimit: '512',
  feeBps: fee ?? (independentMarket || input == '0' && output == '0' ? 0 : 500),
);

void main() {
  final friend = row(
    'a',
    friend: true,
    input: '2000',
    output: '100',
    minimum: '12',
    ms: 50,
  );
  final fast = row('b', ms: 5, region: 'hk');
  final slow = row('c', ms: 33);
  final free = row('d', input: '0', output: '0', minimum: '0');
  final rows = [friend, fast, slow, free];
  SampleRoute? rank(
    NetworkPriority mode, {
    int input = 128,
    int remaining = 900,
    int context = 4096,
    List<OrderOffer>? offers,
  }) => recommendRoute(
    offers ?? rows,
    draft,
    priority: mode,
    input: input,
    contextTokens: context,
    remaining: BigInt.from(remaining),
  );

  test('priority and reference size respect scopes, rounded holds and actual evidence', () {
    expect(rank(NetworkPriority.friend)?.offer, same(friend));
    expect(rank(NetworkPriority.cost)?.offer, same(free));
    expect(rank(NetworkPriority.free, remaining: 0)?.cost, BigInt.zero);
    expect(rank(NetworkPriority.speed)?.offer, same(fast));
    expect(rank(NetworkPriority.speed, remaining: 227), isNull);
    expect(rank(NetworkPriority.free, context: 227), isNull);
    expect(rank(NetworkPriority.friend, offers: [fast, free]), isNull);
    expect(rank(NetworkPriority.speed, offers: [free]), isNull);
    expect(rank(NetworkPriority.free, offers: [friend, fast]), isNull);
    expect(
      rank(NetworkPriority.cost, input: 1, offers: [friend, fast])?.offer,
      same(friend),
    );
    expect(
      rank(NetworkPriority.cost, input: 128, offers: [friend, fast])?.offer,
      same(fast),
    );
    expect(rank(NetworkPriority.cost, offers: [slow, fast])?.offer, same(slow));
    expect(
      rank(
        NetworkPriority.cost,
        offers: [row('c', input: '1', output: '1', minimum: '2')],
      )?.cost,
      BigInt.two,
    );
    expect(rows, [friend, fast, slow, free]);
  });
  test(
    'an invalid row invalidates the snapshot before offering an alternative',
    () {
      for (final bad in [
        row('b', region: 'us'),
        row('b', minimum: '100'),
        row('b', input: '-1'),
        row('b', input: '01000'),
        row('b', input: '0x10'),
        row('b', output: '0.1'),
        row('b', fee: 10001),
        friend,
        if (usdSandbox) ...[
          row('b', fee: independentMarket ? 500 : 0),
          row('b', fee: independentMarket ? 500 : 0, friend: true),
          row('b', input: '0', output: '0', minimum: '0', fee: 500),
        ],
      ]) {
        expect(rank(NetworkPriority.free, offers: [friend, bad, free]), isNull);
      }
      expect(validOfferSnapshot(rows, draft), isTrue);
    },
  );
  testWidgets(
    'recommendation is reversible and requires a deliberate selection from the same snapshot',
    (t) async {
      final chosen = <OrderOffer>[];
      OrderOffer current = friend;
      final offers = [friend, fast, free];
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: StatefulBuilder(
                builder: (_, refresh) => OrderOffers(
                  rows: offers,
                  draft: draft,
                  contextTokens: 4096,
                  remaining: BigInt.from(900),
                  selected: current,
                  onChoose: (value) => refresh(() {
                    chosen.add(value);
                    current = value;
                  }),
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> tap(String name) async {
        final f = find.byKey(ValueKey('route-$name'));
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pumpAndSettle();
      }

      String advice() =>
          t.widget<Text>(find.byKey(const ValueKey('route-advice'))).data!;
      expect(advice(), contains('dddddddddd'));
      await tap('speed');
      expect(advice(), contains('中国香港'));
      expect(advice(), contains('比已选少预留 ${ledgerAmount(38)}'));
      expect(current, same(friend));
      expect(chosen, isEmpty);
      await tap('pick');
      expect(chosen.single, same(fast));
      await tap('friend');
      expect(advice(), contains('比已选多预留 ${ledgerAmount(38)}'));
      await tap('free');
      expect(find.textContaining('将按 公共算力 · 提供者 bbbbbbbbbb'), findsOneWidget);
      expect(chosen.single, same(fast));
    },
  );
}
