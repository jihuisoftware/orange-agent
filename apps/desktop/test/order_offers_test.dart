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
