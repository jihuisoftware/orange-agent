import 'package:flutter/material.dart';

import 'workbook.dart';

class SheetView extends StatefulWidget {
  const SheetView({
    super.key,
    required this.sheet,
    required this.onExport,
    required this.busy,
  });
  final CsvSheet sheet;
  final ValueChanged<String> onExport;
  final bool busy;
  @override
  State<SheetView> createState() => _SheetViewState();
}

class _SheetViewState extends State<SheetView> {
  int group = 0;
  int? numeric;
  @override
  Widget build(BuildContext context) {
    final sheet = widget.sheet;
    List<List<String>> data = const [];
    String? error;
    try {
      data = sheet.summarize(group, numeric);
    } on FormatException catch (e) {
      error = e.message;
    }
    return ExpansionTile(
      initiallyExpanded: true,
      title: Text('表格汇总 · ${sheet.rows.length} 行 × ${sheet.head.length} 列'),
      children: [
        DropdownButtonFormField<int>(
          key: const ValueKey('csv-group'),
          initialValue: group,
          isExpanded: true,
          decoration: const InputDecoration(labelText: '分组列'),
          items: [
            for (final (i, h) in sheet.head.indexed)
              DropdownMenuItem(
                value: i,
                child: Text(h, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: widget.busy
              ? null
              : (v) => setState(() {
                  group = v!;
                  if (group == numeric) numeric = null;
                }),
        ),
        DropdownButtonFormField<int>(
          key: ValueKey('csv-numeric-$group'),
          initialValue: numeric ?? -1,
          isExpanded: true,
          decoration: const InputDecoration(labelText: '求和列'),
          items: [
            const DropdownMenuItem(value: -1, child: Text('仅计数')),
            for (final (i, h) in sheet.head.indexed)
              if (i != group)
                DropdownMenuItem(
                  value: i,
                  child: Text(h, overflow: TextOverflow.ellipsis),
                ),
          ],
          onChanged: widget.busy
              ? null
              : (v) => setState(() => numeric = v == -1 ? null : v),
        ),
        if (error != null)
          Text(error)
        else ...[
          SizedBox(
            width: double.infinity,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: DataTable(
                columns: [
                  for (final title in data.first)
                    DataColumn(label: Text(title)),
                ],
                rows: [
                  for (final row in data.skip(1).take(10))
                    DataRow(
                      cells: [
                        for (final item in row)
                          DataCell(
                            SizedBox(
                              width: 160,
                              child: Text(
                                item,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ),
          if (data.length > 11) Text('预览前 10 组，导出包含全部 ${data.length - 1} 组。'),
          TextButton.icon(
            onPressed: widget.busy
                ? null
                : () => widget.onExport(CsvSheet.encode(data)),
            icon: const Icon(Icons.table_view),
            label: const Text('另存汇总 CSV'),
          ),
        ],
      ],
    );
  }
}
