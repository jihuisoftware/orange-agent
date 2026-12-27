part of 'order_offers.dart';

const _places = {'jp': '日本', 'us': '美国', 'hk': '中国香港', 'cn': '中国内地'};
String _location(OrderOffer o) => o.source == null
    ? providerLabel(o)
    : '${providerLabel(o)} · ${_places[o.region]}';

/// Check all rows together, including rows that will not be recommended.
/// Rate commitments, ownership and expiry are checked by the native host.
bool validOfferSnapshot(List<OrderOffer> rows, OrderDraft draft) {
  final network = draft.networkScope != null;
  if (rows.isEmpty ||
      network && rows.length > 10 ||
      draft.consentToUpload ||
      draft.selectionId != null ||
      draft.outputLimit < 1 ||
      draft.outputLimit > 4096) {
    return false;
  }
  final selections = <String>{};
  final devices = <String>{};
  final amount = RegExp(r'^(0|[1-9][0-9]{0,18})$');
  final maximum = BigInt.parse('9223372036854775807');
  bool money(String text) =>
      amount.hasMatch(text) && BigInt.parse(text) <= maximum;
  if (!money(draft.ceiling)) return false;
  final ceiling = BigInt.parse(draft.ceiling);
  for (final o in rows) {
    if (!withinScope(o, draft.networkScope) ||
        o.selectionId.isEmpty ||
        !selections.add(o.selectionId) ||
        o.priceVersion.isEmpty ||
        o.nodeId.isEmpty ||
        !devices.add(network ? o.nodeId : o.priceVersion) ||
        o.modelVersion != draft.modelVersion ||
        !_places.containsKey(o.region) ||
        o.region != draft.region &&
            !(network &&
                (draft.additionalRegions?.contains(o.region) ?? false)) ||
        !money(o.inputPrice) ||
        !money(o.outputPrice) ||
        !money(o.minimumHold) ||
        !RegExp(r'^[1-9][0-9]{0,9}$').hasMatch(o.outputLimit) ||
        !fitsMinimumHold(o, draft, ceiling)) {
      return false;
    }
    final free = o.inputPrice == '0' && o.outputPrice == '0';
    if (o.feeBps < 0 ||
        o.feeBps > 10000 ||
        usdSandbox && o.feeBps != (independentMarket || free ? 0 : 500)) {
      return false;
    }
  }
  return true;
}

BigInt? _sampleCost(
  OrderOffer offer,
  int input,
  int output,
  int contextTokens,
  BigInt ceiling,
  BigInt remaining,
) {
  if (input <= 0 ||
      output <= 0 ||
      input + output > contextTokens ||
      output > (int.tryParse(offer.outputLimit) ?? 0)) {
    return null;
  }
  final price = estimateOrder(offer, input, output);
  return price > ceiling || price > remaining ? null : price;
}

enum NetworkPriority {
  cost('预留最低', '没有符合参考用量的报价'),
  friend('好友中最低', '好友报价中没有符合参考用量的选项'),
  free('免费报价', '没有符合参考用量的免费报价'),
  speed('近期最快', '没有符合参考用量且有耗时记录的报价');

  const NetworkPriority(this.label, this.unavailable);
  final String label, unavailable;
}

typedef SampleRoute = ({OrderOffer offer, BigInt cost});

/// Local what-if analysis of a previously approved discovery scope. Do not
/// rearrange server rows or interpret a new priority as a selection.
SampleRoute? recommendRoute(
  List<OrderOffer> rows,
  OrderDraft draft, {
  required NetworkPriority priority,
  required int input,
  required int contextTokens,
  required BigInt remaining,
}) {
  if (draft.networkScope == null || !validOfferSnapshot(rows, draft)) {
    return null;
  }
  final ceiling = BigInt.parse(draft.ceiling);
  SampleRoute? best;
  for (final o in rows) {
    final price = _sampleCost(
      o,
      input,
      draft.outputLimit,
      contextTokens,
      ceiling,
      remaining,
    );
    if (price == null ||
        priority == NetworkPriority.friend && o.source != 'friend_grant' ||
        priority == NetworkPriority.free && price != BigInt.zero ||
        priority == NetworkPriority.speed && (o.estimatedMs ?? 0) <= 0) {
      continue;
    }
    // Keep the original catalogue order on ties, including ties across
    // regions. A missing latency never counts as a zero-duration delivery.
    final prior = best;
    if (prior != null) {
      if (priority == NetworkPriority.speed &&
          o.estimatedMs != prior.offer.estimatedMs) {
        if (o.estimatedMs! > prior.offer.estimatedMs!) continue;
      } else if (price >= prior.cost) {
        continue;
      }
    }
    best = (offer: o, cost: price);
  }
  return best;
}

Widget _routeAdvice(
  OrderOffers w,
  int sample,
  NetworkPriority priority,
  ValueChanged<NetworkPriority> change,
) {
  final tip = recommendRoute(
    w.rows,
    w.draft,
    priority: priority,
    input: sample,
    contextTokens: w.contextTokens,
    remaining: w.remaining,
  );
  final selected = w.selected;
  final cap = BigInt.parse(w.draft.ceiling);
  final prior = selected == null
      ? null
      : _sampleCost(
          selected,
          sample,
          w.draft.outputLimit,
          w.contextTokens,
          cap,
          w.remaining,
        );
  final ms = tip?.offer.estimatedMs;
  final saving = prior != null && tip != null ? prior - tip.cost : BigInt.zero;
  return Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: [
            for (final mode in NetworkPriority.values)
              if (mode != NetworkPriority.friend ||
                  w.draft.networkScope != 'public')
                ChoiceChip(
                  key: ValueKey('route-${mode.name}'),
                  label: Text(mode.label),
                  selected: mode == priority,
                  onSelected: w.onChoose == null ? null : (_) => change(mode),
                ),
          ],
        ),
        if (selected != null && tip?.offer != selected)
          Text(
            '仍选中 · ${_location(selected)} · ${selected.inputPrice == '0' && selected.outputPrice == '0' ? '免费' : '付费'}',
            key: const ValueKey('route-retained'),
          ),
        if (selected != null && prior == null)
          const Text('已选报价不满足当前参考用量。实际输入量以询价为准。'),
        if (tip == null)
          Text(
            '${priority.unavailable}。已选项不变。',
            key: const ValueKey('route-unavailable'),
          )
        else ...[
          Text(
            [
              '参考建议 · ${_location(tip.offer)}',
              '预计预留 ${ledgerAmount(tip.cost)}',
              if (ms != null && ms > 0) '交付中位数 $ms 毫秒',
              if (saving > BigInt.zero) '比已选少预留 ${ledgerAmount(saving)}',
              if (saving < BigInt.zero) '比已选多预留 ${ledgerAmount(-saving)}',
            ].join(' · '),
            key: const ValueKey('route-advice'),
          ),
          if (tip.offer != selected)
            OutlinedButton(
              key: const ValueKey('route-pick'),
              onPressed: w.onChoose == null
                  ? null
                  : () => w.onChoose!(tip.offer),
              child: const Text('仅选中这份报价'),
            )
          else
            const Text('当前选择符合建议。'),
        ],
        const Text('只比较本次选单。切换比较方式不会改选、上传或下单。'),
      ],
    ),
  );
}
