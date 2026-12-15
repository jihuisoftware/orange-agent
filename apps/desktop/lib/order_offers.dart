import 'package:flutter/material.dart';

import 'src/rust/api/personal_order.dart';

/// Both token directions round up independently. This is only a comparison
/// scenario; the service meter produces the quote after explicit upload.
BigInt estimateOrder(OrderOffer offer, int input, int output) {
  BigInt amount(String price, int units) =>
      (BigInt.parse(price) * BigInt.from(units) + BigInt.from(999)) ~/
      BigInt.from(1000);
  return amount(offer.inputPrice, input) + amount(offer.outputPrice, output);
}

class OrderOffers extends StatefulWidget {
  const OrderOffers({
    super.key,
    required this.rows,
    required this.selected,
    required this.onChoose,
    required this.draft,
  });
  final List<OrderOffer> rows;
  final OrderOffer? selected;
  final ValueChanged<OrderOffer>? onChoose;
  final OrderDraft draft;
  @override
  State<OrderOffers> createState() => _Offers();
}

class _Offers extends State<OrderOffers> {
  int sample = 128;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    BigInt cost(OrderOffer o) =>
        estimateOrder(o, sample, widget.draft.outputLimit);
    final sorted = [...widget.rows]
      ..sort((a, b) {
        final order = cost(a).compareTo(cost(b));
        return order != 0 ? order : a.priceVersion.compareTo(b.priceVersion);
      });
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 22),
        Text(
          '可选报价 · ${sorted.length}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const Text('本次比较只查询设备和费率，不上传问题。按相同输入量和所选输出上限比较，不预留设备或积分。'),
        Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            const Text('参考输入量'),
            DropdownButton<int>(
              key: const ValueKey('order-sample'),
              value: sample,
              onChanged: widget.onChoose == null
                  ? null
                  : (n) => setState(() => sample = n!),
              items: [
                for (final n in [1, 64, 128, 512, 1024])
                  DropdownMenuItem(value: n, child: Text('$n tokens')),
              ],
            ),
          ],
        ),
        for (final o in sorted)
          Card(
            color: widget.selected == o
                ? colors.primaryContainer
                : colors.surfaceContainerLow,
            margin: const EdgeInsets.only(bottom: 8),
            elevation: 0,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '设备 ${o.nodeId}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  Text(
                    '每千 token · 输入 ${o.inputPrice}  /  输出 ${o.outputPrice} 微积分',
                  ),
                  Text(
                    '价格版本 ${o.priceVersion}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  Wrap(
                    spacing: 12,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '参考冻结 ${cost(o)} 微积分',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      if (cost(o) > BigInt.parse(widget.draft.ceiling))
                        Text(
                          '此示例超过您的上限',
                          style: TextStyle(color: colors.error),
                        ),
                      OutlinedButton.icon(
                        key: ValueKey('order-offer-${o.priceVersion}'),
                        onPressed:
                            widget.onChoose == null || widget.selected == o
                            ? null
                            : () => widget.onChoose!(o),
                        icon: Icon(
                          widget.selected == o
                              ? Icons.check_circle
                              : Icons.radio_button_unchecked,
                        ),
                        label: Text(widget.selected == o ? '已选择' : '选择此报价'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        if (widget.selected case final s?)
          Text('将按 ${s.nodeId} 的费率询价。设备不可用或价格变化时会停止，不自动改用其他设备。')
        else
          const Text('请选择一份报价，再决定是否上传。'),
      ],
    );
  }
}
