import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../src/rust/api/studio.dart';
import 'sales_brief.dart';
import 'sales_history.dart';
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
    this.assistantAttempt,
    this.onVerified,
    this.historyOnly = false,
    this.request = '',
    this.selectOnOpen = false,
  });
  final String handle;
  final StudioProject project;
  final SessionHead? head;
  final bool Function() current;
  final String? reportOnly, assistantAttempt;
  final bool historyOnly;
  final void Function(String digest, String net, bool wordOnly)? onVerified;
  final String request;
  final bool selectOnOpen;

  @override
  State<SalesDesk> createState() => _SalesDesk();
}

class _SalesDesk extends State<SalesDesk> with WidgetsBindingObserver {
  late final SalesWorkflow flow;
  late final Timer guard;
  late final TextEditingController request;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    request = TextEditingController(text: widget.request);
    flow = SalesWorkflow(
      handle: widget.handle,
      project: widget.project,
      head: widget.head,
      reportOnly: widget.reportOnly,
      assistantAttempt: widget.assistantAttempt,
      historyOnly: widget.historyOnly,
      brief: SalesBrief.fromText(widget.request),
      current: () => mounted && widget.current(),
    );
    guard = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && !widget.current()) flow.revoke();
    });
    // Load local receipts before the editor becomes interactive. No picker
    // may open until the user explicitly selects a file or a saved report.
    if (widget.current()) {
      unawaited(
        flow.open().then((_) {
          if (mounted &&
              widget.current() &&
              widget.selectOnOpen &&
              !flow.readOnly &&
              flow.phase == SalesPhase.empty &&
              flow.history.every((r) => r.confirmed)) {
            return flow.select();
          }
        }),
      );
    } else {
      flow.revoke();
    }
  }

  @override
  void dispose() {
    guard.cancel();
    WidgetsBinding.instance.removeObserver(this);
    flow.dispose();
    request.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted && state != AppLifecycleState.resumed) flow.revoke();
  }

  Widget selector(SalesTable table, SalesColumn col, int i) {
    final nullable =
        (col == SalesColumn.date && !flow.brief.monthly) ||
        col == SalesColumn.currency;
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
                (k != SalesColumn.date || flow.brief.monthly) &&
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
      Text(
        '核对通过 · ${p.sources.length} 张表 · ${p.groups.length} 个分组'
        '${p.months.isEmpty ? "" : " · ${p.months.length} 个月"}'
        '\n笔数、正向销售和冲减分别相符，净额精确到微美元。',
        key: const ValueKey('sales-audit'),
      ),
      if (p.reusedSources > 0)
        Text('沿用 ${p.reusedSources} 张未变动表的核验记录，已按本次明细重新汇总。'),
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
        Text(
          flow.brief.wordOnly ? '已保存并核对 Word 图表和内嵌数据' : '已保存并读回两份文件',
          key: const ValueKey('sales-saved'),
        ),
        SelectableText(saved['directory']!),
        ExpansionTile(
          title: const Text('文件校验值'),
          children: [
            for (final ext in ['xlsx', 'docx'])
              SelectableText(
                '${flow.brief.wordOnly && ext == "xlsx" ? "内嵌工作簿" : ext.toUpperCase()}  SHA-256  ${saved[ext]}',
              ),
          ],
        ),
      ] else if (!flow.brief.previewOnly)
        Text(
          flow.brief.wordOnly
              ? '仅保存一份 Word，图表内嵌汇总工作簿。'
              : '将在所选位置新建 ${p.directory}。报告只含汇总、所选字段和来源。',
        ),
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
                if (flow.readOnly)
                  const Text('仅核对原报告。选择已保存的文件夹后读取两个文件，不生成或补写。')
                else if (flow.phase != SalesPhase.revoked) ...[
                  if (flow.tables.isEmpty)
                    TextField(
                      key: const ValueKey('sales-request'),
                      controller: request,
                      enabled: !flow.busy && !flow.finished,
                      minLines: 1,
                      maxLines: 3,
                      decoration: const InputDecoration(
                        labelText: '分析需求',
                        hintText: '例如，按地区汇总销售额，生成月度趋势',
                      ),
                      onChanged: (text) {
                        final next = SalesBrief.fromText(text);
                        flow.reviseBrief(
                          SalesBrief(
                            group: next.group,
                            monthly: next.monthly,
                            wordOnly: next.wordOnly,
                            requiredNotes: next.requiredNotes,
                            previewOnly:
                                flow.brief.previewOnly || next.previewOnly,
                          ),
                        );
                      },
                    ),
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    children: [
                      Text(
                        [
                          flow.brief.group == null
                              ? '自动识别分组列'
                              : '建议按${flow.brief.group!.title}分组',
                          flow.brief.monthly ? '需要月度趋势' : '有日期时按月统计',
                        ].join(' · '),
                      ),
                      if (flow.tables.isNotEmpty && !flow.finished)
                        TextButton(
                          onPressed: flow.busy ? null : flow.backToBrief,
                          child: const Text('修改需求并重选'),
                        ),
                    ],
                  ),
                  if (flow.tables.isEmpty)
                    CheckboxListTile(
                      key: const ValueKey('sales-preview-only'),
                      contentPadding: EdgeInsets.zero,
                      value: flow.brief.previewOnly,
                      title: const Text('仅预览，不生成文件'),
                      subtitle: Text(
                        flow.brief.wordOnly
                            ? '仅保存 Word，图表数据嵌入文档。'
                            : '导出 Excel 和 Word。需求原文不写入报告。',
                      ),
                      onChanged: flow.busy || flow.finished
                          ? null
                          : (value) => flow.reviseBrief(
                              flow.brief.withPreview(value == true),
                            ),
                    )
                  else if (flow.brief.previewOnly)
                    const Text('仅预览，不生成文件'),
                  const Text(
                    '选择 CSV、Excel 或一个目录。仅读取当前层，最多 8 张表，每张 2000 行。只计算可见数据，不运行公式。负金额计入冲减，未指定币种列时按美元计算。',
                  ),
                ],
                if (flow.history.isNotEmpty && flow.phase != SalesPhase.saved)
                  ExpansionTile(
                    initiallyExpanded: true,
                    tilePadding: EdgeInsets.zero,
                    title: Text('报告记录 · ${flow.history.length} 份'),
                    children: [
                      const Text('核对只读取指定的原报告，不会补写文件。'),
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
                if (flow.tables.isNotEmpty &&
                    !flow.readOnly &&
                    !flow.finished) ...[
                  for (final (i, name) in flow.cited.indexed)
                    ListTile(
                      title: Text(name),
                      trailing: IconButton(
                        tooltip: '移除引用',
                        onPressed: flow.busy ? null : () => flow.removeNote(i),
                        icon: const Icon(Icons.close),
                      ),
                    ),
                  if (flow.candidate case final doc?) ...[
                    Text('${doc.name} · 选一段附在报告中，仅保留本次快照。'),
                    SizedBox(
                      height: 176,
                      child: ListView.builder(
                        itemCount: doc.blocks.length,
                        itemBuilder: (_, i) {
                          final text = doc.blocks[i];
                          final allowed = utf8.encode(text).length <= 384;
                          return ListTile(
                            key: ValueKey('market-paragraph-$i'),
                            title: Text(text),
                            subtitle: Text(
                              '第 ${i + 1} 段${allowed ? "" : " · 内容太长，请选较短的段落"}',
                            ),
                            enabled: allowed && !flow.busy,
                            onTap: () => flow.cite(doc, i),
                          );
                        },
                      ),
                    ),
                    TextButton(
                      onPressed: flow.busy ? null : flow.dismissNote,
                      child: const Text('取消选段'),
                    ),
                  ] else if (flow.cited.length < 2)
                    TextButton.icon(
                      key: const ValueKey('sales-market'),
                      icon: const Icon(Icons.add_link),
                      onPressed: flow.busy ? null : flow.chooseNote,
                      label: Text(flow.cited.isEmpty ? '引用市场资料' : '再选一份资料对照'),
                    ),
                ],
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
                if (flow.correction case final fix?)
                  OutlinedButton.icon(
                    key: const ValueKey('sales-correction'),
                    onPressed: flow.busy
                        ? null
                        : () => flow.adoptCorrection(fix),
                    icon: const Icon(Icons.calculate_outlined),
                    label: Text(
                      '将 ${fix.table.title} 改用数量 × 单价，报告净额为 ${fix.net} 美元',
                    ),
                  ),
                if (flow.verification case final notice?)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(notice, style: TextStyle(color: color.primary)),
                  ),
                if (flow.readback case final report?)
                  SalesReadbackView(report: report),
                if (flow.preview case final p?) ...review(p),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: flow.busy ? null : () => Navigator.pop(ctx),
              child: const Text('关闭'),
            ),
            if (!flow.readOnly &&
                widget.head != null &&
                (flow.phase == SalesPhase.saved ||
                    flow.phase == SalesPhase.unknown))
              FilledButton(
                key: const ValueKey('sales-return'),
                onPressed: () {
                  final result = flow.preview;
                  if (widget.current() &&
                      flow.phase == SalesPhase.saved &&
                      result != null &&
                      flow.receipt?['report'] == result.digest) {
                    widget.onVerified?.call(
                      result.digest,
                      result.totals['net'] as String,
                      flow.brief.wordOnly,
                    );
                  }
                  Navigator.pop(ctx, true);
                },
                child: const Text('返回原会话查看交付'),
              ),
            if (!flow.finished && !flow.readOnly) ...[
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
              if (flow.preview != null && flow.remainingNotes > 0)
                Text(
                  '还需引用 ${flow.remainingNotes} 份市场资料',
                  key: const ValueKey('market-needed'),
                ),
              if (flow.preview != null &&
                  flow.remainingNotes == 0 &&
                  !flow.alreadyRecorded &&
                  !flow.brief.previewOnly)
                FilledButton.icon(
                  key: const ValueKey('sales-export'),
                  onPressed: flow.busy || flow.candidate != null
                      ? null
                      : flow.save,
                  icon: const Icon(Icons.save_alt_outlined),
                  label: Text(
                    flow.brief.wordOnly ? '保存 Word 报告' : '保存 Excel 和 Word',
                  ),
                ),
            ],
          ],
        ),
      );
    },
  );
}
