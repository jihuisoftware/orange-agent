import 'package:flutter/material.dart';

import 'ledger_amount.dart';
import 'src/rust/api/personal_order.dart' show MeteredBill;
import 'src/rust/api/personal_supply.dart' show DeliveryEvidence;
import 'token_cost.dart';

/// Keep the two independently rounded amounts distinct from the payout split.
class DeliveryBill {
  DeliveryBill._(
    String inputUnits,
    String outputUnits,
    String inputPrice,
    String outputPrice,
    String maximum,
    String charge,
    String platformFee,
    String providerPending,
  ) : input = tokenCost(inputPrice, BigInt.parse(inputUnits)),
      output = tokenCost(outputPrice, BigInt.parse(outputUnits)),
      held = BigInt.parse(maximum),
      paid = BigInt.parse(charge),
      fee = BigInt.parse(platformFee),
      provider = BigInt.parse(providerPending);

  factory DeliveryBill.order(MeteredBill b) => DeliveryBill._(
    b.inputUnits,
    b.outputUnits,
    b.inputPrice,
    b.outputPrice,
    b.maximum,
    b.charge,
    b.platformFee,
    b.providerPending,
  );
  factory DeliveryBill.review(DeliveryEvidence b) => DeliveryBill._(
    b.inputUnits,
    b.outputUnits,
    b.inputPrice,
    b.outputPrice,
    b.maximum,
    b.charge,
    b.platformFee,
    b.providerPending,
  );

  final BigInt input, output, held, paid, fee, provider;
  bool get usageMatches => input + output == paid && paid <= held;
  bool get splitMatches => provider + fee == paid;
  bool get matches => usageMatches && splitMatches;
}

class DeliveryBillDetails extends StatelessWidget {
  const DeliveryBillDetails(this.bill, {super.key});
  final DeliveryBill bill;
  @override
  Widget build(BuildContext context) {
    final b = bill;
    final theme = Theme.of(context);
    Widget line(String label, BigInt value, {bool total = false}) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: total ? theme.textTheme.titleSmall : null,
            ),
          ),
          Flexible(
            child: Text(
              ledgerValue(value),
              textAlign: TextAlign.end,
              style: total ? theme.textTheme.titleMedium : null,
            ),
          ),
        ],
      ),
    );
    return Container(
      key: const ValueKey('delivery-bill'),
      margin: const EdgeInsets.symmetric(vertical: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('计费明细 · $ledgerUnit', style: theme.textTheme.titleSmall),
          const Text('输入与输出分别向上取整。'),
          line('输入费用', b.input),
          line('输出费用', b.output),
          line('本机计算合计', b.input + b.output, total: true),
          Text('冻结上限 ${ledgerValue(b.held)} · 实际结算 ${ledgerValue(b.paid)}'),
          if (b.held >= b.paid) line('原冻结额中未计费', b.held - b.paid),
          if (!b.usageMatches)
            Text(
              '计量金额或冻结上限不符，请核对原始报价。',
              style: TextStyle(color: theme.colorScheme.error),
            ),
          const Divider(),
          line('供给方待入账', b.provider),
          line('平台费用', b.fee),
          line('分账合计', b.provider + b.fee, total: true),
          Text(
            b.splitMatches ? '分账合计与实际结算一致。' : '分账合计与实际结算不符，请核对费用。',
            style: b.splitMatches
                ? theme.textTheme.bodySmall
                : TextStyle(color: theme.colorScheme.error),
          ),
        ],
      ),
    );
  }
}
