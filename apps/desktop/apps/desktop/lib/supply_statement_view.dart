import 'package:flutter/material.dart';

import 'ledger_amount.dart';
import 'src/rust/api/personal_supply.dart';

/// Balances are always authoritative wallet buckets. An available statement
/// row is a historic posting and can already have been reserved or spent.
class SupplyStatementView extends StatelessWidget {
  const SupplyStatementView({super.key, required this.page});
  final SupplyStatement page;

  String _when(String unix) {
    final time = DateTime.fromMillisecondsSinceEpoch(
      int.parse(unix) * 1000,
      isUtc: true,
    );
    return '${time.toIso8601String().substring(0, 16).replaceFirst('T', ' ')} UTC';
  }

  Widget _balance(
    BuildContext context,
    String caption,
    String amount,
    String key,
  ) {
    final theme = Theme.of(context);
    return SizedBox(
      width: 185,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(caption, style: theme.textTheme.labelLarge),
          Text(
            ledgerAmount(amount),
            key: ValueKey('statement-$key'),
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.bold,
              color: key == 'available' ? theme.colorScheme.primary : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _entry(BuildContext context, StatementEntry item) {
    final (title, icon) = switch (item.state) {
      'pending' => ('待确认', Icons.schedule),
      'on_hold' => ('暂缓入账', Icons.pause_circle_outline),
      'review' => ('等待复核', Icons.fact_check_outlined),
      'available' => ('已入账', Icons.check_circle_outline),
      'zero' => ('交付无收益', Icons.remove_circle_outline),
      'cancelled' => ('已取消', Icons.cancel_outlined),
      'failed' => ('执行失败', Icons.error_outline),
      'reversed' => ('结算已冲正', Icons.undo),
      _ => ('记录待核实', Icons.help_outline),
    };
    final amount = item.units;
    final description = switch (item.state) {
      'pending' => '可复核时间 ${_when(item.eligibleUnix!)}，到期后仍需复核。',
      'on_hold' => '平台正在核对这笔结算，收益暂不可用。核对结束后仍需复核。',
      'review' => '已进入复核期，尚不可消费。',
      'available' => '入账时间 ${_when(item.releasedUnix!)}。当前可用金额以余额为准。',
      'zero' => '任务已交付，供给方本次入账为零。',
      'cancelled' || 'failed' => '未交付，已确认清理和解冻，本次无收益。',
      'reversed' => '原结算已冲正，请核对最新余额。',
      _ => '缺少完整结算依据，暂不显示金额。',
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Icon(icon, size: 18),
              Text(title, style: Theme.of(context).textTheme.titleSmall),
              if (amount != null)
                Text(
                  ledgerAmount(amount),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
            ],
          ),
          Text(
            '${item.modality == "text" ? "文本推理" : "语音转写"} · ${_when(item.recordedUnix)}',
          ),
          Text(description),
          SelectableText(
            '明细编号 ${item.reference}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('供给账户 ${page.ownerId}', style: theme.textTheme.bodySmall),
        const SizedBox(height: 8),
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainer,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  runSpacing: 10,
                  spacing: 16,
                  children: [
                    _balance(context, '可用收益', page.available, 'available'),
                    _balance(context, '已预留', page.reserved, 'reserved'),
                    _balance(context, '待确认（含待复核）', page.pending, 'pending'),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '仅可用收益可用于平台消费。预留和待确认金额暂不可用，${usdSandbox ? "测试额度" : "微积分"}不可提现。',
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Text('供给任务明细', style: theme.textTheme.titleMedium),
        const Text('按结算或解冻时间倒序排列。筛选只影响明细，余额始终显示整个账户。'),
        if (page.data.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Text('暂无符合条件的供给记录。'),
          ),
        for (final item in page.data) ...[
          const Divider(),
          _entry(context, item),
        ],
      ],
    );
  }
}
