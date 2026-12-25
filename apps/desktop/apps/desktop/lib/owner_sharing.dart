import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'ledger_amount.dart';
import 'src/rust/api/personal_supply.dart';

/// Read-only example of core/domain text_price and split_fee. Never used
/// as an order quote, a settlement or an input to the approval request.
({BigInt charge, BigInt fee, BigInt provider}) sharingExample(
  SharingRate rate, {
  required int input,
  required int output,
}) {
  if (input < 0 ||
      output < 0 ||
      output > rate.outputLimit ||
      rate.feeBps < 0 ||
      rate.feeBps > 10000) {
    throw const FormatException('计量范围无效');
  }
  final max = BigInt.parse('9223372036854775807');
  BigInt line(int amount, String price) {
    if (!RegExp(r'^(0|[1-9][0-9]{0,18})$').hasMatch(price) ||
        BigInt.parse(price) > max) {
      throw const FormatException('费率无效');
    }
    return (BigInt.from(amount) * BigInt.parse(price) + BigInt.from(999)) ~/
        BigInt.from(1000);
  }

  final charge = line(input, rate.inputPrice) + line(output, rate.outputPrice);
  if (charge > max) throw const FormatException('计量溢出');
  final fee = charge * BigInt.from(rate.feeBps) ~/ BigInt.from(10000);
  return (charge: charge, fee: fee, provider: charge - fee);
}

/// A refreshed account or page discards the pending confirmation and draft.
class OwnerSharingEditor extends StatefulWidget {
  const OwnerSharingEditor({
    super.key,
    required this.page,
    required this.onConfirm,
  });
  final OwnerSharing page;
  final ValueChanged<SharingIntent> onConfirm;
  @override
  State<OwnerSharingEditor> createState() => _Editor();
}

class _Editor extends State<OwnerSharingEditor> {
  final _buyer = TextEditingController();
  final _jobs = TextEditingController(text: '1');
  final _credits = TextEditingController();
  late final _clock = Stopwatch()..start();
  SharingRate? _selected;
  SharingRate? _peak;
  static const _rule = '该设备同一执行配置近 15 分钟有至少 3 笔正额结算时使用高档，否则使用基础价。已接单不改价。';
  List<SharingRate> _upperRates(SharingRate base) => _page.rates
      .where(
        (r) =>
            r.rateGroup == base.rateGroup &&
            r.nodeId == base.nodeId &&
            r.modelSha256 == base.modelSha256 &&
            r.modelVersion == base.modelVersion &&
            r.region == base.region &&
            r.outputLimit == base.outputLimit &&
            r.feeBps == base.feeBps &&
            r.priceVersion != base.priceVersion &&
            int.parse(r.inputPrice) >= int.parse(base.inputPrice) &&
            int.parse(r.outputPrice) >= int.parse(base.outputPrice) &&
            (r.inputPrice != base.inputPrice ||
                r.outputPrice != base.outputPrice),
      )
      .toList();
  bool _public = false;
  int _hours = 1;
  String? _error;
  SharingIntent? _pending;
  SharedSource? _closing;
  OwnerSharing get _page => widget.page;
  SharingRate? get _rate =>
      _selected ?? (_page.rates.length == 1 ? _page.rates.single : null);
  bool get _free => _rate?.inputPrice == '0' && _rate?.outputPrice == '0';
  int get _now => _page.observedUnix + _clock.elapsed.inSeconds;
  String _end(int unix) =>
      DateTime.fromMillisecondsSinceEpoch(unix * 1000)
          .toLocal()
          .toString()
          .split('.')
          .first;
  String _label(SharingRate r) =>
      '${r.modelVersion} · ${r.region.toUpperCase()} · ${r.nodeId} · ${r.priceVersion}';
  String _charge(SharingRate r) => r.inputPrice == '0' && r.outputPrice == '0'
      ? '免费，不产生收益'
      : '每千 token 输入 ${ledgerValue(r.inputPrice)}、输出 ${ledgerAmount(r.outputPrice)}，平台费 ${r.feeBps ~/ 100}.${(r.feeBps % 100).toString().padLeft(2, "0")}%';

  @override
  void dispose() {
    _buyer.dispose();
    _jobs.dispose();
    _credits.dispose();
    super.dispose();
  }

  void _review() {
    final rate = _rate;
    if (rate == null) return;
    final buyer = _buyer.text.trim();
    final count = int.tryParse(_jobs.text) ?? 0;
    final cap = int.tryParse(ledgerInput(_credits.text) ?? '') ?? 0;
    final deadline = math.min(_page.trialUntil ?? 0, _now + 3600 * _hours);
    if (!_public &&
        (!RegExp(r'^[A-Za-z0-9_.:-]{1,128}$').hasMatch(buyer) ||
            ['.', '..', _page.ownerId].contains(buyer))) {
      setState(() => _error = '请输入对方的个人账户编号。');
      return;
    }
    if (count < 1 ||
        count > 100000 ||
        (!_free && (cap < 1 || cap > 1000000000000))) {
      setState(() => _error = '请检查任务次数与累计额度上限。');
      return;
    }
    if (_clock.elapsed.inSeconds >= 300) {
      setState(() => _error = '费率快照已过期，请刷新后重新核对。');
      return;
    }
    if (deadline <= _now) {
      setState(() => _error = '试点已暂停或到期，请刷新。');
      return;
    }
    setState(() {
      _error = null;
      _pending = SharingIntent(
        userId: _page.userId,
        ownerId: _page.ownerId,
        nodeId: rate.nodeId,
        action: _public ? 'publish' : 'grant',
        buyer: _public ? null : buyer,
        rate: rate,
        peakRate: _peak,
        maxJobs: count,
        maxCredits: _free ? '0' : '$cap',
        endsUnix: deadline,
        approveFree: _free,
        confirmed: false,
      );
    });
  }

  void _stop(SharedSource row) {
    setState(() {
      _closing = row;
      _pending = SharingIntent(
        userId: _page.userId,
        ownerId: _page.ownerId,
        nodeId: row.nodeId,
        action: row.source == 'friend_grant' ? 'withdraw' : 'unlist',
        sourceId: row.sourceId,
        maxJobs: 0,
        maxCredits: '0',
        endsUnix: 0,
        approveFree: false,
        confirmed: false,
      );
    });
  }

  Widget _example(SharingRate rate, SharingIntent decision) {
    try {
      final result = sharingExample(
        rate,
        input: 1000,
        output: rate.outputLimit,
      );
      final fits = result.charge <= BigInt.parse(decision.maxCredits);
      return Text(
        '试算 · ${rate.priceVersion} · 输入 1000、输出 ${rate.outputLimit} tokens\n'
        '买家 ${ledgerValue(result.charge)}，平台费 ${ledgerValue(result.fee)}，供给方 ${ledgerAmount(result.provider, "测试微积分")}'
        '${fits ? "" : "\n示例超出累计上限，无法按此用量接单。"}',
      );
    } on FormatException {
      return const Text('本次用量无法试算，请核对费率。');
    }
  }

  @override
  void didUpdateWidget(covariant OwnerSharingEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(widget.page, oldWidget.page)) return;
    _clock.reset();
    _pending = null;
    _closing = null;
    _selected = null;
    _peak = null;
    _public = false;
    _hours = 1;
    _error = null;
    _buyer.clear();
    _jobs.text = '1';
    _credits.clear();
  }

  void _confirm(SharingIntent decision) {
    if (!identical(_pending, decision)) return;
    if (decision.rate != null &&
        (_now >= decision.endsUnix || _clock.elapsed.inSeconds >= 300)) {
      setState(() {
        _pending = null;
        _error = '授权预览或费率快照已过期，请刷新后重新核对。';
      });
      return;
    }
    setState(() => _pending = null);
    widget.onConfirm(
      SharingIntent(
        userId: decision.userId,
        ownerId: decision.ownerId,
        nodeId: decision.nodeId,
        action: decision.action,
        buyer: decision.buyer,
        rate: decision.rate,
        peakRate: decision.peakRate,
        sourceId: decision.sourceId,
        maxJobs: decision.maxJobs,
        maxCredits: decision.maxCredits,
        endsUnix: decision.endsUnix,
        approveFree: decision.approveFree,
        confirmed: true,
      ),
    );
  }

  Widget _pricing(SharingRate r) {
    final choices = _upperRates(r);
    if (choices.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<String>(
          key: ValueKey('pricing-${r.priceVersion}'),
          initialValue: _peak?.priceVersion ?? '',
          isExpanded: true,
          decoration: const InputDecoration(labelText: '定价方式'),
          items: [
            const DropdownMenuItem(value: '', child: Text('固定费率')),
            for (final upper in choices)
              DropdownMenuItem(
                value: upper.priceVersion,
                child: Text(
                  '自动 · 高档 ${upper.inputPrice} / ${upper.outputPrice} · ${upper.priceVersion}',
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          onChanged: (v) => setState(
            () => _peak = choices.where((p) => p.priceVersion == v).firstOrNull,
          ),
        ),
        if (_peak != null) const Text(_rule),
      ],
    );
  }

  Widget _number(TextEditingController control, String label, int length) =>
      TextField(
        controller: control,
        keyboardType: TextInputType.numberWithOptions(
          decimal: usdSandbox && control == _credits,
        ),
        inputFormatters: [
          if (!usdSandbox || control != _credits)
            FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(length),
        ],
        decoration: InputDecoration(labelText: label),
      );
  @override
  Widget build(BuildContext context) {
    final decision = _pending;
    if (decision != null) {
      final verb = switch (decision.action) {
        'grant' => '授权好友',
        'publish' => '公开挂牌',
        'withdraw' => '移除授权',
        _ => '停止挂牌',
      };
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('确认$verb', style: Theme.of(context).textTheme.titleMedium),
          SelectableText('本人账户 ${decision.ownerId}\n设备 ${decision.nodeId}'),
          if (decision.rate case final r?) ...[
            SelectableText(
              decision.buyer == null
                  ? '试点内的其他个人用户均可发现并下单。'
                  : '仅授权个人账户 ${decision.buyer}。',
            ),
            SelectableText('${_label(r)}\n模型摘要 ${r.modelSha256}'),
            Text('${_charge(r)}。单次最多输出 ${r.outputLimit} 个 token。'),
            if (decision.peakRate case final upper?) ...[
              Text('自动定价 · 高档 ${upper.priceVersion} · ${_charge(upper)}'),
              const Text(_rule),
            ],
            if (!decision.approveFree) ...[
              _example(r, decision),
              if (decision.peakRate case final upper?)
                _example(upper, decision),
              const Text('仅为单笔用量示例。实际以订单计量和交付复核为准，未提交订单或入账。'),
            ],
            Text(
              '最多 ${decision.maxJobs} 次 · 累计上限 ${ledgerAmount(decision.maxCredits, "测试微积分")}\n截止 ${_end(decision.endsUnix)}',
            ),
            const Text('只允许该模型推理。不会授权访问设备文件或终端。'),
          ] else ...[
            SelectableText(
              _closing?.buyer == null
                  ? '停止公开接单，保留好友授权。'
                  : '移除 ${_closing?.buyer} 的授权。若已公开挂牌，对方仍可通过公共算力下单。',
            ),
            const Text('已启动的任务需单独核对结束和回收状态。'),
          ],
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                onPressed: () => setState(() {
                  _closing = null;
                  _pending = null;
                }),
                child: const Text('返回'),
              ),
              FilledButton(
                key: const ValueKey('sharing-confirm'),
                onPressed: () => _confirm(decision),
                child: Text(decision.approveFree ? '确认免费$verb' : '确认$verb'),
              ),
            ],
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SelectableText('个人账户 ${_page.ownerId}'),
        for (final s in _page.sources)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SelectableText(
                    s.buyer == null
                        ? '公开挂牌 · ${s.nodeId}'
                        : '好友授权 · ${s.buyer}\n设备 ${s.nodeId}',
                  ),
                  Text(
                    '${s.free ? "免费" : "剩余 ${ledgerAmount(s.amountLeft)}"} · 余 ${s.jobsLeft} 次 · ${_end(s.endsUnix)} 到期',
                  ),
                  if (s.peakPrice != null)
                    Text('自动定价 · ${s.priceVersion} / ${s.peakPrice}'),
                  TextButton(
                    onPressed: () => _stop(s),
                    child: Text(s.buyer == null ? '停止公开挂牌' : '移除好友授权'),
                  ),
                ],
              ),
            ),
          ),
        if (_page.rates.isEmpty || (_page.trialUntil ?? 0) <= _now)
          const Text('暂无可开放的费率。请核对试点状态、设备接单策略与模型审核。')
        else ...[
          const Divider(),
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('授权好友')),
              ButtonSegment(value: true, label: Text('公开挂牌')),
            ],
            selected: {_public},
            onSelectionChanged: (v) => setState(() {
              _public = v.single;
              _error = null;
            }),
          ),
          if (!_public)
            TextField(
              key: const ValueKey('sharing-buyer'),
              controller: _buyer,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(labelText: '好友个人账户编号'),
            ),
          DropdownButtonFormField<SharingRate>(
            isExpanded: true,
            initialValue: _rate,
            decoration: const InputDecoration(labelText: '设备、模型与已审核费率'),
            items: [
              for (final r in _page.rates)
                DropdownMenuItem(
                  value: r,
                  child: Text(_label(r), overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (r) => setState(() {
              _selected = r;
              _peak = null;
              _credits.clear();
              _error = null;
            }),
          ),
          if (_page.moreRates) const Text('仅列出前 100 个费率。'),
          if (_rate case final r?) ...[
            Text(_charge(r)),
            if (!_free) _pricing(r),
            _number(_jobs, '最多接单次数', 6),
            if (!_free)
              _number(
                _credits,
                usdSandbox ? '累计上限（$inputUnit）' : '累计上限（测试微积分）',
                13,
              ),
            DropdownButtonFormField<int>(
              initialValue: _hours,
              decoration: const InputDecoration(labelText: '最长有效期'),
              items: [
                for (final h in [1, 4, 24, 168])
                  DropdownMenuItem(value: h, child: Text('$h 小时')),
              ],
              onChanged: (v) => setState(() => _hours = v ?? 1),
            ),
            if (_error case final message?)
              Text(
                message,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            OutlinedButton(
              key: const ValueKey('sharing-preview'),
              onPressed: _review,
              child: Text(_public ? '核对挂牌条件' : '核对授权条件'),
            ),
          ],
        ],
      ],
    );
  }
}
