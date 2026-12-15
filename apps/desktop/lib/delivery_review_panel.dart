import 'dart:async';

import 'package:flutter/material.dart';

import 'src/rust/api/personal_order.dart';

/// Only the current, authenticated buyer can request an assessment. No text
/// or model results are sent. Unknown writes are reconciled with a GET.
class DeliveryReviewPanel extends StatefulWidget {
  const DeliveryReviewPanel({
    super.key,
    required this.handle,
    required this.pairing,
    required this.user,
    required this.owner,
    required this.receipt,
    required this.allowed,
  });
  final String handle, pairing, user, owner;
  final OrderReceipt receipt;
  final bool Function() allowed;
  @override
  State<DeliveryReviewPanel> createState() => _DeliveryReviewPanelState();
}

class _DeliveryReviewPanelState extends State<DeliveryReviewPanel>
    with WidgetsBindingObserver {
  static const categories = {
    'charge': '费用计算',
    'delivery': '交付问题',
    'quality': '回答质量',
  };
  static const actions = {
    ...categories,
    'accepted': '接受核对结果',
    'withdrawn': '撤回复核',
  };
  int epoch = 0;
  bool busy = false;
  String? error;
  DeliveryAssessment? assessment;
  String category = 'charge';
  Timer? expiry;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    expiry?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void clear() {
    ++epoch;
    assessment = null;
    busy = false;
    error = null;
    expiry?.cancel();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) setState(clear);
  }

  bool live(int n) => mounted && n == epoch && widget.allowed();
  Future<void> choose(String action) async {
    final n = epoch, a = assessment;
    if (!live(n) || a == null || busy) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(actions[action]!),
        content: Text('仅处理当前测试订单 ${a.jobId} 的复核记录。不会重传文本、重跑模型或发起真实退款。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('返回'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('确认本次操作'),
          ),
        ],
      ),
    );
    if (!live(n) || yes != true || !identical(a, assessment)) return;
    await request(
      DeliveryDecision(
        jobId: a.jobId,
        action: action,
        ticket: a.review?.ticket,
        confirmed: true,
      ),
    );
  }

  Future<void> request([DeliveryDecision? change]) async {
    if (!widget.allowed() || busy) return;
    setState(() {
      clear();
      busy = true;
    });
    final ticket = epoch;
    final r = widget.receipt;
    try {
      final answer = await deliveryAssessment(
        handle: widget.handle,
        pairingHandle: widget.pairing,
        invocationId: r.invocationId,
        jobId: r.jobId,
        decision: change,
      );
      if (!live(ticket)) return;
      if (answer.userId != widget.user ||
          answer.ownerId != widget.owner ||
          answer.invocationId != r.invocationId ||
          answer.jobId != r.jobId ||
          answer.evidence.maximum != r.reserved ||
          answer.evidence.charge != r.charge) {
        throw const FormatException('Assessment scope mismatch');
      }
      setState(() {
        assessment = answer;
        expiry = Timer(const Duration(minutes: 2), () {
          if (mounted && ticket == epoch) setState(clear);
        });
      });
    } catch (_) {
      if (live(ticket)) {
        setState(
          () => error = change == null
              ? '无法核对该笔试点订单，请检查授权和订单状态。'
              : '回执未确认，请只查询原订单的复核状态。',
        );
      }
    } finally {
      if (mounted && ticket == epoch) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final a = assessment;
    final b = a?.evidence;
    final review = a?.review;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        OutlinedButton.icon(
          icon: const Icon(Icons.receipt_long_outlined),
          label: const Text('核对计量与复核状态'),
          onPressed: busy ? null : () => request(),
        ),
        if (busy) const LinearProgressIndicator(),
        if (error != null) Text(error!),
        if (a != null && b != null) ...[
          Text(switch (a.routeVerified) {
            true => '已与下单时批准的设备和费率核对。',
            false => '当前证据与原设备或费率不一致，请保留订单编号并发起复核。',
            null => '旧订单未保留设备与费率摘要，仅核对账单计算。',
          }),
          Text(a.verified ? '服务端与本机计算一致' : '计量或分账未能核实，请发起费用复核。'),
          SelectableText(
            '设备 ${b.nodeId} · 价格版本 ${b.priceVersion}\n'
            '输入 ${b.inputUnits} token，每千个 ${b.inputPrice} 微积分\n'
            '输出 ${b.outputUnits} token，每千个 ${b.outputPrice} 微积分\n'
            '冻结上限 ${b.maximum} · 实际结算 ${b.charge}\n'
            '供给方待入账 ${b.providerPending} · 平台费用 ${b.platformFee}',
          ),
          Text(b.resultAvailable ? '原结果仍在保留期内。' : '原结果当前不可用。'),
          if (review == null) ...[
            const Text('申请复核只提交类别和订单标识。交付及质量异议需人工核实。'),
            Wrap(
              spacing: 8,
              children: [
                for (final e in categories.entries)
                  ChoiceChip(
                    label: Text(e.value),
                    selected: category == e.key,
                    onSelected: (v) {
                      if (v) setState(() => category = e.key);
                    },
                  ),
              ],
            ),
            FilledButton.tonal(
              onPressed: () => choose(category),
              child: const Text('发起订单复核'),
            ),
          ] else ...[
            SelectableText(
              '复核编号 ${review.ticket} · ${categories[review.category]}',
            ),
            Text(switch (review.status) {
              'verified' => '已核对原始用量和账本，请确认结果。',
              'accepted' => '已接受核对结果。',
              'withdrawn' => '复核已撤回。',
              'resolved' => '双方已确认结案，原测试积分结算保持不变。',
              _ => '请在个人账户的“交付复核”中查看供给方答复。复核不会自动退款。',
            }),
            Wrap(
              spacing: 12,
              children: [
                if (review.status == 'verified' && a.verified)
                  FilledButton.tonal(
                    onPressed: () => choose('accepted'),
                    child: const Text('接受核对结果'),
                  ),
                if ({'verified', 'needs_review'}.contains(review.status))
                  TextButton(
                    onPressed: () => choose('withdrawn'),
                    child: const Text('撤回复核'),
                  ),
              ],
            ),
          ],
        ],
      ],
    );
  }
}
