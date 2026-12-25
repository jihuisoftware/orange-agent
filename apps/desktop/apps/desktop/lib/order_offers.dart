import 'package:flutter/material.dart';

import 'ledger_amount.dart';
import 'src/rust/api/personal_order.dart';

import 'token_cost.dart';

bool freeOrder(OrderQuote q) =>
    q.maximum == '0' && q.inputPrice == '0' && q.outputPrice == '0';

String providerLabel(OrderOffer offer) {
  final source = switch (offer.source) {
    'friend_grant' => '好友授权',
    'public_listing' => '公共算力',
    _ => null,
  };
  if (source == null) return '设备 ${offer.nodeId}';
  final alias = offer.providerAlias;
  if (alias == null || alias.length != 64) return '来源待核对';
  return '$source · 提供者 ${alias.substring(0, 10)}';
}

bool withinScope(OrderOffer offer, String? scope) {
  if (scope == null) return offer.source == null && offer.providerAlias == null;
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(offer.providerAlias ?? '') ||
      !RegExp(r'^offer\.[0-9a-f]{64}$').hasMatch(offer.nodeId)) {
    return false;
  }
  return switch (offer.source) {
    'friend_grant' => scope == 'friends' || scope == 'both',
    'public_listing' => scope == 'public' || scope == 'both',
    _ => false,
  };
}

BigInt estimateOrder(OrderOffer offer, int input, int output) =>
    tokenCost(offer.inputPrice, BigInt.from(input)) +
    tokenCost(offer.outputPrice, BigInt.from(output));

/// Largest whole input that fits the selected reference budget and context.
/// This does not tokenize the prompt, reserve capacity or authorize an upload.
({int tokens, String limit}) inputAllowance(
  OrderOffer offer, {
  required int output,
  required int contextTokens,
  required BigInt ceiling,
  required BigInt remaining,
}) {
  final room = contextTokens - output;
  if (room <= 0) return (tokens: 0, limit: '模型上下文');
  final budget = remaining < ceiling;
  final available =
      (budget ? remaining : ceiling) -
      tokenCost(offer.outputPrice, BigInt.from(output));
  final limit = budget ? '预算余额' : '费用上限';
  if (available.isNegative) return (tokens: 0, limit: limit);
  final price = BigInt.parse(offer.inputPrice);
  if (price != BigInt.zero) {
    final affordable = available * tokenPriceScale ~/ price;
    if (affordable < BigInt.from(room)) {
      return (tokens: affordable.toInt(), limit: limit);
    }
  }
  return (tokens: room, limit: '模型上下文');
}

/// Only render a breakdown of a reconciled quote. The service and native
/// host still validate the meter, budget and authorization before submission.
({BigInt input, BigInt output, BigInt after})? quoteBreakdown(OrderQuote q) {
  for (final raw in [
    q.inputUnits,
    q.outputLimit,
    q.inputPrice,
    q.outputPrice,
    q.maximum,
    q.remaining,
  ]) {
    if (raw.length > 20 || !RegExp(r'^(0|[1-9][0-9]*)$').hasMatch(raw)) {
      return null;
    }
  }
  final input = tokenCost(q.inputPrice, BigInt.parse(q.inputUnits));
  final output = tokenCost(q.outputPrice, BigInt.parse(q.outputLimit));
  final maximum = BigInt.parse(q.maximum);
  final after = BigInt.parse(q.remaining) - maximum;
  if (input + output != maximum || after.isNegative) return null;
  return (input: input, output: output, after: after);
}

class OrderOffers extends StatefulWidget {
  const OrderOffers({
    super.key,
    required this.rows,
    required this.selected,
    required this.onChoose,
    required this.draft,
    required this.remaining,
    required this.contextTokens,
  });
  final List<OrderOffer> rows;
  final OrderOffer? selected;
  final ValueChanged<OrderOffer>? onChoose;
  final OrderDraft draft;
  final BigInt remaining;
  final int contextTokens;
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
    final ceiling = BigInt.parse(widget.draft.ceiling);
    Widget allowance(OrderOffer offer) {
      final estimate = inputAllowance(
        offer,
        output: widget.draft.outputLimit,
        contextTokens: widget.contextTokens,
        ceiling: ceiling,
        remaining: widget.remaining,
      );
      return Text(
        estimate.tokens == 0
            ? '按当前${estimate.limit}，不足以预留输出和 1 个输入 token。'
            : '预计最多输入 ${estimate.tokens} 个 token · 受${estimate.limit}限制',
        key: ValueKey('offer-allowance-${offer.priceVersion}'),
        style: TextStyle(
          color: estimate.tokens == 0 ? colors.error : colors.onSurfaceVariant,
        ),
      );
    }

    final sorted = [...widget.rows];
    if (widget.draft.networkScope == null) {
      sorted.sort((a, b) {
        final order = cost(a).compareTo(cost(b));
        return order != 0 ? order : a.priceVersion.compareTo(b.priceVersion);
      });
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 22),
        Text(
          '可选报价 · ${sorted.length}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const Text('本次比较只查询设备和费率，不上传问题。按相同输入量和所选输出上限比较，不预留设备或积分。'),
        Text(
          '费用上限 ${ledgerValue(ceiling)} · 预算可用 ${ledgerAmount(widget.remaining, "开发微积分")} · 预留输出 ${widget.draft.outputLimit} 个 token',
        ),
        const Text('输入上限按费率和模型上下文估算，未对原文分词。实际可用量以服务端询价为准。'),
        if (widget.draft.preference != null)
          const Text('推荐时按 1 个输入 token 和输出上限估算最低预留额。参考输入量仅用于比较，不会改变已选报价。'),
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
                    o.source == null
                        ? providerLabel(o)
                        : '${providerLabel(o)} · ${const {"jp": "日本", "us": "美国", "hk": "中国香港", "cn": "中国内地"}[o.region]}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  Text(
                    o.inputPrice == '0' && o.outputPrice == '0'
                        ? '免费 · 仍受次数和时段限制'
                        : '每千 token · 输入 ${ledgerValue(o.inputPrice)}  /  输出 ${ledgerAmount(o.outputPrice)}',
                  ),
                  Text(
                    o.source == null
                        ? '价格版本 ${o.priceVersion}'
                        : o.estimatedMs == null
                        ? '暂时没有足够的耗时记录'
                        : '近期交付耗时中位数 ${o.estimatedMs} 毫秒',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  allowance(o),
                  Wrap(
                    spacing: 12,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '参考冻结 ${ledgerAmount(cost(o))}',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      if (cost(o) > ceiling)
                        Text(
                          '此示例超过您的上限',
                          style: TextStyle(color: colors.error),
                        ),
                      OutlinedButton.icon(
                        key: ValueKey(
                          'order-offer-${o.source == null ? o.priceVersion : o.selectionId}',
                        ),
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
          Text('将按 ${providerLabel(s)} 的费率询价。设备不可用或价格变化时会停止，不自动改用其他设备。')
        else
          const Text('请选择一份报价，再决定是否上传。'),
      ],
    );
  }
}
