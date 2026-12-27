import 'package:flutter/material.dart';

import 'ledger_amount.dart';
import 'src/rust/api/personal_order.dart';

import 'token_cost.dart';

part 'network_routes.dart';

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

/// The lower bound is a single input token. A sample larger than the
/// actual prompt must never prohibit an otherwise feasible request.
bool fitsMinimumHold(OrderOffer offer, OrderDraft draft, BigInt remaining) {
  final minimum = estimateOrder(offer, 1, draft.outputLimit);
  return draft.outputLimit > 0 &&
      draft.outputLimit <= (int.tryParse(offer.outputLimit) ?? 0) &&
      minimum.toString() == offer.minimumHold &&
      minimum <= remaining &&
      minimum <= BigInt.parse(draft.ceiling);
}

/// Invert the independently rounded output charge after paying the rounded
/// sample input. This can only lower the user's token limit.
int affordableOutput(
  OrderOffer offer, {
  required int input,
  required int output,
  required int contextTokens,
  required BigInt ceiling,
  required BigInt remaining,
}) {
  final maximum = int.tryParse(offer.outputLimit) ?? 0;
  if (maximum < 1 || input < 1 || output < 1 || contextTokens <= input) {
    return 0;
  }
  final cap = output.clamp(1, maximum).clamp(1, contextTokens - input);
  final balance =
      (ceiling < remaining ? ceiling : remaining) -
      tokenCost(offer.inputPrice, BigInt.from(input));
  if (balance.isNegative) return 0;
  final rate = BigInt.parse(offer.outputPrice);
  if (rate == BigInt.zero) return cap;
  final tokens = balance * tokenPriceScale ~/ rate;
  return tokens < BigInt.from(cap) ? tokens.toInt() : cap;
}

/// Compare the same workload only within the already authorized snapshot.
/// No provider, price or approval is changed when the reference size changes.
class OfferComparison {
  const OfferComparison(
    this.cost,
    this.shortestMs,
    this.eligible,
    this.observed,
  );
  final BigInt? cost;
  final int? shortestMs;
  final int eligible, observed;

  static OfferComparison forSample(
    List<OrderOffer> offers, {
    required int input,
    required int output,
    required int contextTokens,
    required BigInt ceiling,
    required BigInt remaining,
  }) {
    BigInt? min;
    int? fastest;
    var count = 0, measured = 0;
    for (final o in offers) {
      final price = _sampleCost(
        o,
        input,
        output,
        contextTokens,
        ceiling,
        remaining,
      );
      if (price == null) continue;
      count++;
      if (min == null || price < min) min = price;
      final ms = o.estimatedMs;
      if (ms != null && ms > 0) {
        measured++;
        if (fastest == null || ms < fastest) fastest = ms;
      }
    }
    return OfferComparison(min, fastest, count, measured);
  }
}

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
    this.onReduce,
  });
  final List<OrderOffer> rows;
  final OrderOffer? selected;
  final ValueChanged<OrderOffer>? onChoose;
  final void Function(OrderOffer offer, int output)? onReduce;
  final OrderDraft draft;
  final BigInt remaining;
  final int contextTokens;
  @override
  State<OrderOffers> createState() => _Offers();
}

class _Offers extends State<OrderOffers> {
  int sample = 128;
  late NetworkPriority priority = switch (widget.draft.preference) {
    'speed' => NetworkPriority.speed,
    'balanced' when widget.draft.networkScope != 'public' =>
      NetworkPriority.friend,
    _ => NetworkPriority.cost,
  };
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    BigInt cost(OrderOffer o) =>
        estimateOrder(o, sample, widget.draft.outputLimit);
    bool eligible(OrderOffer o) =>
        fitsMinimumHold(o, widget.draft, widget.remaining);
    final ceiling = BigInt.parse(widget.draft.ceiling);
    final comparison = OfferComparison.forSample(
      widget.rows,
      input: sample,
      output: widget.draft.outputLimit,
      contextTokens: widget.contextTokens,
      ceiling: ceiling,
      remaining: widget.remaining,
    );
    Widget allowance(OrderOffer offer) {
      final estimate = inputAllowance(
        offer,
        output: widget.draft.outputLimit,
        contextTokens: widget.contextTokens,
        ceiling: ceiling,
        remaining: widget.remaining,
      );
      final lower = affordableOutput(
        offer,
        input: sample,
        output: widget.draft.outputLimit,
        contextTokens: widget.contextTokens,
        ceiling: ceiling,
        remaining: widget.remaining,
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            estimate.tokens == 0
                ? '按当前${estimate.limit}，不足以预留输出和 1 个输入 token。'
                : '预计最多输入 ${estimate.tokens} 个 token · 受${estimate.limit}限制',
            key: ValueKey('offer-allowance-${offer.priceVersion}'),
            style: TextStyle(
              color: estimate.tokens == 0
                  ? colors.error
                  : colors.onSurfaceVariant,
            ),
          ),
          if (lower == 0)
            Text('按 $sample 个输入 token 估算，无法预留 1 个输出 token。')
          else if (lower < widget.draft.outputLimit && widget.onReduce != null)
            TextButton(
              key: ValueKey('offer-lower-${offer.selectionId}'),
              onPressed: widget.onChoose == null
                  ? null
                  : () => widget.onReduce!(offer, lower),
              child: Text('按参考量将输出降至 $lower tokens，返回编辑'),
            ),
        ],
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
        Text('本次比较只查询设备和费率，不上传问题。按相同输入量和所选输出上限比较，不预留设备或$creditLabel。'),
        Text(
          '费用上限 ${ledgerValue(ceiling)} · 预算可用 ${ledgerAmount(widget.remaining, "开发微积分")} · 预留输出 ${widget.draft.outputLimit} 个 token',
        ),
        const Text('输入上限按费率和模型上下文估算，未对原文分词。实际可用量以服务端询价为准。'),
        if (widget.draft.preference != null)
          const Text('推荐时按 1 个输入 token 和输出上限估算最低预留额。参考输入量仅用于比较，不会改变已选报价。'),
        if (widget.draft.networkScope != null)
          const Text('耗时取最近 7 天内最多 32 笔成功交付的中位数，不足 3 笔时不估时。该指标不代表成功率或本次交付承诺。'),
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
        if (sorted.length > 1)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              comparison.eligible == 0
                  ? '参考用量下无符合上下文和预算的报价。'
                  : '参考用量内可选 ${comparison.eligible} 份 · 最低预留 ${ledgerAmount(comparison.cost!)}'
                        '${comparison.observed == 0 ? "" : " · ${comparison.observed} 份有近期交付记录"}',
              key: const ValueKey('offer-comparison'),
            ),
          ),
        if (widget.draft.networkScope != null && sorted.length > 1)
          _routeAdvice(
            widget,
            sample,
            priority,
            (value) => setState(() => priority = value),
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
                    _location(o),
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
                  if (sorted.length > 1 &&
                      comparison.cost != null &&
                      sample + widget.draft.outputLimit <=
                          widget.contextTokens &&
                      widget.draft.outputLimit <=
                          (int.tryParse(o.outputLimit) ?? 0) &&
                      cost(o) <= ceiling &&
                      cost(o) <= widget.remaining)
                    Text(
                      [
                        if (cost(o) == comparison.cost)
                          '参考预留最低'
                        else
                          '比最低多 ${ledgerAmount(cost(o) - comparison.cost!)}',
                        if (comparison.observed >= 2 &&
                            o.estimatedMs == comparison.shortestMs)
                          '已观测交付中位数最短',
                      ].join(' · '),
                      style: TextStyle(color: colors.primary),
                    ),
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
                            widget.onChoose == null ||
                                widget.selected == o ||
                                !eligible(o)
                            ? null
                            : () => widget.onChoose!(o),
                        icon: Icon(
                          widget.selected == o
                              ? Icons.check_circle
                              : Icons.radio_button_unchecked,
                        ),
                        label: Text(
                          !eligible(o)
                              ? '不满足最低预留'
                              : widget.selected == o
                              ? '已选择'
                              : '选择此报价',
                        ),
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
