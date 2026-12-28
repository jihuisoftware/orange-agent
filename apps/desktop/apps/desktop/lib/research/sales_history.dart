import 'package:flutter/material.dart';

import '../src/rust/api/studio.dart';
import 'sales_table.dart';

/// Keyed by the visible project/session revisions. Only local receipt metadata
/// is read here. Opening a workbook always requires a fresh folder selection.
class SessionSalesButton extends StatefulWidget {
  const SessionSalesButton({
    super.key,
    required this.handle,
    required this.scope,
    required this.open,
  });
  final String handle;
  final StudioToolScope scope;
  final VoidCallback? open;

  @override
  State<SessionSalesButton> createState() => _SessionSalesButtonState();
}

class _SessionSalesButtonState extends State<SessionSalesButton> {
  late final rows = studioSalesDeliveries(
    handle: widget.handle,
    scope: widget.scope,
  );

  @override
  Widget build(BuildContext context) => FutureBuilder<List<SalesDelivery>>(
    future: rows,
    builder: (_, snapshot) {
      final items = snapshot.data;
      if (items == null || items.isEmpty) return const SizedBox.shrink();
      final pending = items.where((row) => !row.confirmed).length;
      return IconButton(
        key: const ValueKey('studio-sales-history'),
        tooltip: '本会话的销售报告 · ${items.length} 份',
        icon: Badge.count(
          count: pending,
          isLabelVisible: pending > 0,
          child: const Icon(Icons.receipt_long_outlined),
        ),
        onPressed: widget.open,
      );
    },
  );
}

class SalesReadbackView extends StatelessWidget {
  const SalesReadbackView({super.key, required this.report});
  final SalesReadback report;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('原报告 · Orange-Sales-${report.report.substring(0, 12)}'),
          SelectableText(
            '净额 USD ${report.net} · ${report.count} 条',
            key: const ValueKey('sales-readback-net'),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          for (final (i, source) in report.sources.indexed)
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text('${source.name} · ${source.sheet}'),
              subtitle: Text('${source.count} 条 · 净额 USD ${source.net}'),
              children: [
                SelectableText(
                  '${source.fields}\nSHA-256 ${source.digest}',
                  key: ValueKey('sales-readback-source-$i'),
                ),
              ],
            ),
        ],
      ),
    ),
  );
}
