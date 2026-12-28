import 'dart:async';

import 'package:flutter/material.dart';

import '../src/rust/api/studio.dart';
import 'sales_table.dart';
import 'sales_workflow.dart';

class SalesDesk extends StatefulWidget {
  const SalesDesk({
    super.key,
    required this.handle,
    required this.project,
    required this.head,
    required this.current,
    this.reportOnly,
  });
  final String handle;
  final StudioProject project;
  final SessionHead? head;
  final bool Function() current;
  final String? reportOnly;

  @override
  State<SalesDesk> createState() => _SalesDesk();
}

class _SalesDesk extends State<SalesDesk> with WidgetsBindingObserver {
  late final SalesWorkflow flow;
  late final Timer guard;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    flow = SalesWorkflow(
      handle: widget.handle,
      project: widget.project,
      head: widget.head,
      reportOnly: widget.reportOnly,
      current: () => mounted && widget.current(),
    );
    guard = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && !widget.current()) flow.revoke();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          widget.current() &&
          ModalRoute.of(context)?.isCurrent == true) {
        unawaited(flow.open());
      }
    });
  }

  @override
  void dispose() {
    guard.cancel();
    WidgetsBinding.instance.removeObserver(this);
    flow.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && state != AppLifecycleState.resumed) flow.revoke();
  }

  Widget selector(SalesTable table, SalesColumn col, int i) {
    final nullable = col == SalesColumn.date || col == SalesColumn.currency;
    return SizedBox(
      width: 204,
      child: DropdownButtonFormField<int>(
        key: ValueKey(('sales-col', i, col, table.columns[col])),
        isExpanded: true,
        initialValue: table.columns[col] ?? -1,
        decoration: InputDecoration(
          labelText: col.label,
          isDense: true,
          border: const OutlineInputBorder(),
        ),
        items: [
          DropdownMenuItem(
            value: -1,
            child: Text(
              !nullable
                  ? '请选择'
                  : col == SalesColumn.date
                  ? '不按月统计'
                  : '全部按美元',
            ),
          ),
          for (final (n, header) in table.headers.indexed)
            DropdownMenuItem(
              value: n,
              child: Text(header, overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: flow.busy || flow.finished
            ? null
            : (v) => flow.change(() {
                if (v == null || v < 0) {
                  table.columns.remove(col);
                } else {
                  table.columns[col] = v;
                }
              }),
      ),
    );
  }

  Widget source(SalesTable table, int index) {
    final labels = <String>[
      for (final k in table.active)
        if (table.columns[k] case final col?)
          '${k.label} = ${table.headers[col]}'
        else if (k == SalesColumn.currency)
          '全部按美元'
        else if (k != SalesColumn.date)
          '未选${k.label}',
    ];
    final hidden = table.hiddenColumns + table.hiddenRows;
    return ExpansionTile(
      key: ValueKey(table),
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 15),
      initiallyExpanded:
          table.issue == null &&
          table.active.any(
            (k) =>
                k != SalesColumn.currency &&
                k != SalesColumn.date &&
                !table.columns.containsKey(k),
          ),
      leading: Checkbox(
        key: ValueKey('sales-select-$index'),
        value: table.selected,
        onChanged: flow.busy || flow.finished
            ? null
            : (v) => flow.change(() => table.selected = v == true),
      ),
      title: Text(table.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        table.issue ??
            (!table.selected
                ? '未纳入本次报告'
                : '${table.rows.length} 条 · ${labels.join(" · ")}'
                      '${hidden == 0 ? "" : "\n已排除隐藏行 ${table.hiddenRows} 和隐藏列 ${table.hiddenColumns}"}'),
      ),
      children: [
        if (table.issue == null && table.selected) ...[
          Align(
            alignment: Alignment.centerLeft,
            child: Wrap(
              spacing: 8,
              children: [
                for (final method in [false, true])
                  ChoiceChip(
                    label: Text(method ? '数量 × 单价' : '使用金额列'),
                    selected: table.multiplied == method,
                    onSelected: flow.busy || flow.finished
                        ? null
                        : (_) => flow.change(() => table.multiplied = method),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Align(
            alignment: Alignment.centerLeft,
            child: Wrap(
              spacing: 12,
              runSpacing: 18,
              children: [
                for (final col in table.active) selector(table, col, index),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              'SHA-256  ${table.meta["digest"]}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],
      ],
    );
  }

  Widget statistic(String title, String value, {bool primary = false}) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      width: 167,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: primary ? colors.primaryContainer : colors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: theme.textTheme.labelMedium),
          const SizedBox(height: 5),
          SelectableText(
            value,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }

  Widget overview(String label, List<Map> rows, bool trend) {
    if (rows.isEmpty) return const SizedBox.shrink();
    final preview = trend
        ? rows.skip((rows.length - 12).clamp(0, rows.length))
        : rows.take(10);
    return ExpansionTile(
      initiallyExpanded: trend || rows.length <= 5,
      title: Text('$label · ${rows.length} 项'),
      tilePadding: EdgeInsets.zero,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: DataTable(
            columnSpacing: 22,
            horizontalMargin: 10,
            dataRowMinHeight: 38,
            dataRowMaxHeight: 56,
            columns: [
              DataColumn(label: Text(trend ? '月份' : '分组')),
              for (final field in [
                '记录数',
                '净额（美元）',
                if (trend) ...['净额变动', '环比'] else ...['正向销售', '退货及冲减'],
              ])
                DataColumn(numeric: true, label: Text(field)),
            ],
            rows: [
              for (final row in preview)
                DataRow(
                  cells: [
                    DataCell(
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 185),
                        child: Text(
                          row['label'] as String,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    for (final attr in [
                      'count',
                      'net',
                      if (trend) ...[
                        'change',
                        'rate',
                      ] else ...[
                        'positive',
                        'refund',
                      ],
                    ])
                      DataCell(Text('${row[attr] ?? "—"}')),
                  ],
                ),
            ],
          ),
        ),
        if (rows.length > preview.length)
          Text(trend ? '预览最近 12 个月，全部月份见 Excel。' : '预览排名前 10 的分组，全部分组见 Excel。'),
      ],
    );
  }

  List<Widget> review(SalesPreview p) {
    final t = p.totals;
    return [
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          statistic('净额 · USD', t['net'] as String, primary: true),
          statistic('正向销售', t['positive'] as String),
          statistic('退货及冲减', t['refund'] as String),
          statistic('记录数', '${t["count"]}'),
        ],
      ),
      const SizedBox(height: 12),
      ExpansionTile(
        key: const ValueKey('sales-source-breakdown'),
        title: Text('核对净额来源 · ${p.sources.length} 张表'),
        tilePadding: EdgeInsets.zero,
        children: [
          for (final (i, entry) in p.sources.indexed)
            ListTile(
              title: Text('${entry["name"]} · ${entry["sheet"]}'),
              subtitle: SelectableText(
                [
                  '${entry["totals"]["count"]} 条 · 净额 USD ${entry["totals"]["net"]}',
                  '销售 ${entry["totals"]["positive"]} · 冲减 ${entry["totals"]["refund"]}',
                  [
                    for (final col in SalesColumn.values)
                      if (entry["mapping"][col.name] case final header?)
                        '${col.label} = $header',
                  ].join('、'),
                  '已排除隐藏行 ${entry["hidden_rows"]}、隐藏列 ${entry["hidden_columns"]}',
                  'SHA-256 ${entry["digest"]}',
                ].join('\n'),
                key: ValueKey('sales-subtotal-$i'),
              ),
            ),
        ],
      ),
      for (final finding in p.findings)
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text(finding),
        ),
      overview('月度趋势', p.months, true),
      overview('分组排名', p.groups, false),
      const SizedBox(height: 10),
      if (flow.receipt case final saved?) ...[
        const Text('已保存并读回两份文件', key: ValueKey('sales-saved')),
        SelectableText(saved['directory']!),
        for (final ext in ['xlsx', 'docx'])
          SelectableText(
            '${ext.toUpperCase()}  SHA-256  ${saved[ext]}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
      ] else
        Text('将在所选位置新建 ${p.directory}。两份报告仅包含汇总、所选字段和来源信息，不附带其他列。'),
    ];
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: flow,
    builder: (ctx, _) {
      final color = Theme.of(ctx).colorScheme;
      return PopScope(
        canPop: !flow.busy,
        child: AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.insights_outlined),
              const SizedBox(width: 12),
              const Expanded(child: Text('销售分析')),
              Text(
                '仅本机',
                style: Theme.of(ctx).textTheme.labelLarge
                    ?.copyWith(color: color.primary),
              ),
            ],
          ),
          scrollable: true,
          content: SizedBox(
            width: 704,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.reportOnly != null)
                  const Text('仅核对原报告。选择已保存的文件夹后读取两个文件，不生成或补写。')
                else
                  const Text(
                    '选择 CSV、Excel 或一个目录。仅读取当前层，最多 8 张表，每张 2000 行。只计算可见数据，不运行公式。负金额计入冲减，未指定币种列时按美元计算。',
                  ),
                if (flow.history.isNotEmpty && flow.phase != SalesPhase.saved)
                  ExpansionTile(
                    initiallyExpanded: true,
                    tilePadding: EdgeInsets.zero,
                    title: Text('报告记录 · ${flow.history.length} 份'),
                    children: [
                      const Text('核对只读取指定文件夹里的 Excel 和 Word，不会补写文件。'),
                      for (final item in flow.history)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: Icon(
                            item.confirmed
                                ? Icons.check_circle_outline
                                : Icons.pending_actions_outlined,
                          ),
                          title: Text(
                            'Orange-Sales-${item.output.report.substring(0, 12)}',
                          ),
                          subtitle: Text(item.confirmed ? '已确认保存' : '保存结果待核对'),
                          trailing: OutlinedButton(
                            key: ValueKey('sales-verify-${item.output.report}'),
                            onPressed: flow.busy
                                ? null
                                : () => flow.verify(item),
                            child: const Text('核对文件'),
                          ),
                        ),
                    ],
                  ),
                for (final (i, t) in flow.tables.indexed) source(t, i),
                if (flow.busy) ...[
                  const SizedBox(height: 15),
                  const LinearProgressIndicator(),
                  Text(switch (flow.phase) {
                    SalesPhase.selecting => '正在读取已选择的文件…',
                    SalesPhase.checking => '正在核对报告回执…',
                    SalesPhase.calculating => '正在计算并核对来源、月份和分组…',
                    SalesPhase.choosing => '正在生成并核对报告…',
                    _ => '正在复核文件并保存…',
                  }),
                ],
                if (flow.problem case final issue?)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(
                      issue,
                      key: const ValueKey('sales-issue'),
                      style: TextStyle(color: color.error),
                    ),
                  ),
                if (flow.verification case final notice?)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(notice, style: TextStyle(color: color.primary)),
                  ),
                if (flow.preview case final p?) ...review(p),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: flow.busy ? null : () => Navigator.pop(ctx),
              child: const Text('关闭'),
            ),
            if (!flow.finished && widget.reportOnly == null) ...[
              TextButton.icon(
                key: const ValueKey('sales-files'),
                onPressed: flow.busy ? null : flow.select,
                icon: const Icon(Icons.folder_open_outlined),
                label: Text(flow.tables.isEmpty ? '选择文件' : '重新选择'),
              ),
              if (flow.preview == null && flow.tables.isNotEmpty)
                FilledButton(
                  key: const ValueKey('sales-calculate'),
                  onPressed: flow.busy ? null : flow.calculate,
                  child: const Text('重新计算'),
                ),
              if (flow.alreadyRecorded) const Text('这份报告已有保存记录，请在上方核对。'),
              if (flow.preview != null && !flow.alreadyRecorded)
                FilledButton.icon(
                  key: const ValueKey('sales-export'),
                  onPressed: flow.busy ? null : flow.save,
                  icon: const Icon(Icons.save_alt_outlined),
                  label: const Text('保存 Excel 和 Word'),
                ),
            ],
          ],
        ),
      );
    },
  );
}
