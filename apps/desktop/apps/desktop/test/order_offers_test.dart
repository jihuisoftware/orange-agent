import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/order_offers.dart';
import 'package:orange_desktop/src/rust/api/personal_order.dart';

void main() {
  OrderOffer offer(String input, String output, {int? ms}) => OrderOffer(
    selectionId: 'selected',
    estimatedMs: ms,
    nodeId: 'node',
    priceVersion: 'price',
    modelVersion: 'version',
    region: 'jp',
    inputPrice: input,
    outputPrice: output,
    outputLimit: '512',
    feeBps: 2000,
    minimumHold: '1',
  );
  test('price and timing compare the same affordable sample only', () {
    final offers = [
      offer('1000', '1000', ms: 51),
      offer('100', '100', ms: 202),
      offer('9000', '3000', ms: 1),
      offer('0', '0'),
    ];
    OfferComparison rank(int qty) => OfferComparison.forSample(
      offers,
      input: qty,
      output: 128,
      contextTokens: 4096,
      ceiling: BigInt.from(900),
      remaining: BigInt.from(270),
    );
    final result = rank(128);
    expect(result.eligible, 3);
    expect(result.observed, 2);
    expect(result.shortestMs, 51);
    expect(result.cost, BigInt.zero);
    expect(rank(4000).eligible, 0);
    expect(rank(4000).cost, isNull);
    expect(rank(4000).shortestMs, isNull);
  });
  test('a lower output cap obeys the signed prices, remaining balance and original limit', () {
    int lower(OrderOffer o, int budget, {int context = 4096}) =>
        affordableOutput(
          o,
          input: 1,
          output: 128,
          contextTokens: context,
          ceiling: BigInt.from(194),
          remaining: BigInt.from(budget),
        );
    expect(lower(offer('1', '1501'), 194), 128);
    expect(lower(offer('1', '1501'), 193), 127);
    expect(lower(offer('1', '1501'), 1), 0);
    expect(lower(offer('0', '0'), 0, context: 10), 9);
    expect(lower(offer('0', '0'), 5000), 128);
    const draft = OrderDraft(
      userId: 'u',
      ownerId: 'o',
      budgetId: 'b',
      modelVersion: 'v',
      modelSha256: 'x',
      region: 'jp',
      prompt: 'test',
      outputLimit: 128,
      ceiling: '1',
      consentToUpload: false,
    );
    expect(fitsMinimumHold(offer('1', '0'), draft, BigInt.zero), isFalse);
    expect(fitsMinimumHold(offer('1', '0'), draft, BigInt.one), isTrue);
    expect(fitsMinimumHold(offer('1', '1'), draft, BigInt.one), isFalse);
  });
  test('input capacity respects directional rounding, budget, free rates and context', () {
    int capacity(String rate, String output, int ceiling, int remaining) =>
        inputAllowance(
          offer(rate, output),
          output: 128,
          contextTokens: 4096,
          ceiling: BigInt.from(ceiling),
          remaining: BigInt.from(remaining),
        ).tokens;
    expect(capacity('2000', '1500', 300, 500), 54);
    expect(capacity('1501', '1500', 500, 300), 71);
    expect(capacity('0', '1500', 500, 191), 0);
    expect(capacity('0', '0', 0, 0), 3968);
    expect(capacity('1', '0', 500, 500), 3968);
  });
  test(
    'both price components round up, no float or 64-bit intermediate overflow',
    () {
      expect(estimateOrder(offer('500', '500'), 1, 1), BigInt.from(2));
      expect(estimateOrder(offer('0', '0'), 1, 512), BigInt.zero);
      final max = BigInt.parse('9223372036854775807');
      expect(
        estimateOrder(offer(max.toString(), max.toString()), 1000, 4000),
        max * BigInt.from(5),
      );
    },
  );
}
