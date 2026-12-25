import 'package:flutter/material.dart';

import 'delivery_bill.dart';
import 'ledger_amount.dart';
import 'src/rust/api/personal_supply.dart';

const deliveryPositions = {
  'stand_by_delivery': '维持交付说明',
  'acknowledge_issue': '确认存在问题',
  'agree': '同意答复并结案',
  'contest': '保留异议',
};

class DeliveryDialogue extends StatelessWidget {
  const DeliveryDialogue({
    super.key,
    required this.evidence,
    required this.submit,
  });
  final DeliveryEvidence evidence;
  final void Function(String)? submit;
  static const categories = {
    'quality': '回答质量',
    'delivery': '交付问题',
    'charge': '费用核对',
  };
  static const states = {
    'awaiting_supplier': '等待供给方答复',
    'answered': '等待申请人确认',
    'contested': '双方仍有异议',
    'resolved': '双方已结案',
    'withdrawn': '申请人已撤回',
  };
  @override
  Widget build(BuildContext context) {
    final e = evidence, supplier = e.party == 'supplier';
    final opened = DateTime.fromMillisecondsSinceEpoch(
      int.parse(e.opened) * 1000,
    ).toLocal().toString().split('.').first;
    final bill = DeliveryBill.review(e);
    final verified = e.verified && bill.matches;
    final actions = [
      if (supplier && e.state == 'awaiting_supplier') ...[
        'stand_by_delivery',
        'acknowledge_issue',
      ],
      if (!supplier && e.state == 'answered') ...[
        if (verified) 'agree',
        'contest',
      ],
    ];
    return Card(
      key: ValueKey(e.ticket),
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${categories[e.category]} · ${supplier ? "我提供算力" : "我申请复核"}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            Text('${states[e.state]} · $opened'),
            SelectableText('复核编号 ${e.ticket}'),
            const Divider(),
            Text('结算 ${ledgerAmount(e.charge)}，报价上限 ${ledgerValue(e.maximum)}'),
            DeliveryBillDetails(bill),
            if (!verified)
              Text(
                '用量或账本不一致，不能确认结案。',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              )
            else
              const Text('原用量及账本核对通过。计量核对不判断内容质量。'),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('查看计量证据'),
              expandedCrossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '输入 ${e.inputUnits} tokens，每千 ${ledgerAmount(e.inputPrice)}',
                ),
                Text(
                  '输出 ${e.outputUnits} tokens，每千 ${ledgerAmount(e.outputPrice)}',
                ),
                Text('分项向上取整 · 价格版本 ${e.priceVersion}'),
                SelectableText('证据版本 ${e.basis}'),
              ],
            ),
            if (e.supplierPosition != null)
              Text('供给方已答复 · ${deliveryPositions[e.supplierPosition]}'),
            if (e.requesterPosition != null)
              Text('申请人已选择 · ${deliveryPositions[e.requesterPosition]}'),
            if (e.state == 'contested') const Text('异议已留存，未达成一致。暂未接入仲裁。'),
            if (actions.isNotEmpty)
              Wrap(
                spacing: 10,
                runSpacing: 6,
                children: [
                  for (final key in actions)
                    OutlinedButton(
                      onPressed: submit == null ? null : () => submit!(key),
                      child: Text(deliveryPositions[key]!),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
