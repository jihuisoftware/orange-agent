import 'package:flutter/material.dart';

import 'ledger_amount.dart';
import 'src/rust/api/personal_order.dart';

/// Order review, cancellation and stream reads share the same interpretation.
/// A fee is not delivery evidence. Only a confirmed reply can expose text.
class OrderStatus extends StatelessWidget {
  const OrderStatus(this.receipt, {super.key});

  final OrderReceipt receipt;

  static const states = {
    'queued': '排队中',
    'running': '推理中',
    'cancelling': '取消中',
    'cancelled': '已取消',
    'failed': '失败',
    'succeeded': '成功',
  };
  static const settlements = {
    'pending': '未结算',
    'settled': '已结算',
    'reversed': '已冲正',
  };

  String? explanation(BigInt? fee) {
    final r = receipt;
    if (r.settlement == 'reversed') return '订单已冲正。请在个人账户核对$creditLabel流水。';
    if (r.execution == 'cancelling') return '正在取消，等待执行设备完成清理。冻结额尚未确认释放。';
    if (r.settlement == 'pending') {
      return switch (r.execution) {
        'cancelled' => '执行已取消，仍在等待结算。请按原编号查询，冻结额尚未确认释放。',
        'failed' => '执行失败，等待清理与结算。请核对原订单，不要重复提交。',
        'succeeded' => '回复已提交，最终费用待结算。',
        _ => null,
      };
    }
    if (fee == null) return '无法核对金额，请重新查询原订单。';
    return switch (r.execution) {
      'cancelled' when fee == BigInt.zero => '取消已确认，未扣费。',
      'cancelled' => '取消后有结算费用。回执无法证明是否已交付部分文本，请核对原订单和$creditLabel流水。',
      'failed' when fee == BigInt.zero => '执行失败，未扣费。',
      'failed' => '执行失败但存在结算费用，请核对原订单和$creditLabel流水。',
      _ => null,
    };
  }

  @override
  Widget build(BuildContext context) {
    final r = receipt;
    final hold = BigInt.tryParse(r.reserved);
    final charge = BigInt.tryParse(r.charge ?? '');
    final fee =
        r.settlement == 'settled' &&
            const {'cancelled', 'succeeded', 'failed'}.contains(r.execution) &&
            hold != null &&
            charge != null &&
            !charge.isNegative &&
            charge <= hold
        ? charge
        : null;
    final message = explanation(fee);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${states[r.execution] ?? "未知状态"} · ${settlements[r.settlement] ?? "待核对"} · 原冻结 ${ledgerValue(r.reserved)} · 实际费用 ${fee == null ? "待核对" : ledgerValue(fee)}',
        ),
        if (message != null)
          Semantics(
            liveRegion: true,
            child: Text(
              message,
              key: const ValueKey('order-settlement-status'),
            ),
          ),
        if (fee != null)
          Text(
            '原冻结额中未计费 ${ledgerAmount(hold! - fee, "开发微积分")}。',
            key: const ValueKey('order-unused-hold'),
          ),
      ],
    );
  }
}
