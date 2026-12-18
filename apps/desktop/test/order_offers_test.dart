import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/order_offers.dart';
import 'package:orange_desktop/src/rust/api/personal_order.dart';

void main() {
  OrderOffer offer(String input, String output) => OrderOffer(
    selectionId: 'selected',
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
