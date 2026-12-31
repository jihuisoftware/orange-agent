import 'dart:convert';

import '../tool_capabilities.dart';
import 'workbook.dart';

enum SalesColumn {
  group('分组', [
    '产品',
    '产品名称',
    '商品名称',
    '商品',
    '品名',
    '分类',
    '品类',
    '地区',
    '渠道',
    'product',
    'productname',
    'item',
    'sku',
    'category',
    'region',
    'channel',
  ]),
  amount('销售金额', [
    '销售额',
    '销售金额',
    '金额',
    '实收金额',
    '净销售额',
    '净额',
    '收入',
    '成交金额',
    'amount',
    'total',
    'revenue',
    'sales',
    'salesamount',
    'netsales',
    'netamount',
  ]),
  quantity('数量', ['数量', '销量', '销售数量', '件数', 'qty', 'units', 'quantity']),
  unit('单价', ['单价', '销售单价', '价格', 'price', 'unitprice']),
  date('日期', [
    '日期',
    '销售日期',
    '交易日期',
    '订单日期',
    '月份',
    '年月',
    'date',
    'month',
    'orderdate',
    'saledate',
    'salesdate',
  ]),
  currency('币种', ['币种', '结算币种', '货币', 'currency', 'currencycode']);

  const SalesColumn(this.label, this.aliases);
  final String label;
  final List<String> aliases;
}

/// A workbook row keeps its physical column numbers until the user confirms
/// the mapping. Null cells are intentionally redacted formulas/errors.
class SalesTable {
  SalesTable._(this.meta, this.headers, this.rows, this.issue) {
    final cleaned = headers
        .map(
          (s) => s
              .toLowerCase()
              .replaceAll(RegExp(r'[ _\-/()（）]'), '')
              .replaceFirst(RegExp(r'(usd|美元|\$)$'), ''),
        )
        .toList();
    for (final col in SalesColumn.values) {
      for (final alias in col.aliases) {
        final matches = cleaned.indexed.where((e) => e.$2 == alias);
        if (matches.isEmpty) continue;
        if (matches.length == 1) columns[col] = matches.first.$1;
        break;
      }
    }
    multiplied =
        !columns.containsKey(SalesColumn.amount) &&
        columns.containsKey(SalesColumn.quantity) &&
        columns.containsKey(SalesColumn.unit);
    selected = true;
  }

  final Map<String, dynamic> meta;
  final List<String> headers;
  final List<({int number, List<String?> cells})> rows;
  final String? issue;
  final columns = <SalesColumn, int>{};
  late bool selected, multiplied;
  String get title => meta['calendar'] == 'csv'
      ? meta['name'] as String
      : '${meta["name"]} · ${meta["sheet"]}';
  int get hiddenRows => meta['hidden_rows'] as int;
  int get hiddenColumns => meta['hidden_columns'] as int;
  List<SalesColumn> get active => [
    SalesColumn.group,
    if (multiplied) ...[
      SalesColumn.quantity,
      SalesColumn.unit,
    ] else
      SalesColumn.amount,
    SalesColumn.date,
    SalesColumn.currency,
  ];

  static List<SalesTable> parse(List<int> bytes) {
    if (bytes.isEmpty || bytes.length > 8 * 1024 * 1024) {
      throw const FormatException('文件快照过大。');
    }
    final tables = jsonDecode(utf8.decode(bytes)) as List;
    if (tables.isEmpty || tables.length > PersonalTool.tables.limit) {
      throw const FormatException('每次可选择 1 至 8 张表。');
    }
    return [for (final item in tables) _decode(item as Map<String, dynamic>)];
  }

  static SalesTable _decode(Map<String, dynamic> data) {
    final meta = {
      for (final k in [
        'name',
        'sheet',
        'digest',
        'calendar',
        'hidden_rows',
        'hidden_columns',
      ])
        k: data[k],
    };
    try {
      if (meta['calendar'] == 'csv') {
        final parsed = CsvSheet.parse(data['csv'] as String);
        return SalesTable._(meta, parsed.head, [
          for (final (i, row) in parsed.rows.indexed)
            (number: i + 2, cells: row),
        ], null);
      }
      final all = (data['rows'] as List).cast<Map>();
      if (all.length < 2 || all.length > 2001) {
        throw const FormatException('需要表头和 1 至 2000 行数据。');
      }
      final header = (all.first['cells'] as Map).cast<String, String?>();
      final keys = header.keys.toList()
        ..sort((a, b) => int.parse(a).compareTo(int.parse(b)));
      final labels = [for (final key in keys) header[key]?.trim() ?? ''];
      if (keys.isEmpty ||
          keys.length > 48 ||
          labels.any((v) => v.isEmpty || v.length > 128) ||
          labels.toSet().length != labels.length) {
        throw const FormatException('首行表头需要非空、无公式且互不重复。');
      }
      final rows = <({int number, List<String?> cells})>[];
      for (final record in all.skip(1)) {
        final cells = (record['cells'] as Map).cast<String, String?>();
        final number = record['n'] as int;
        if (cells.keys.any((k) => !header.containsKey(k))) {
          throw FormatException('第 $number 行有数据列缺少表头。');
        }
        rows.add((
          number: number,
          cells: [for (final k in keys) cells.containsKey(k) ? cells[k] : ''],
        ));
      }
      return SalesTable._(meta, labels, rows, null);
    } on FormatException catch (e) {
      return SalesTable._(meta, const [], const [], e.message);
    }
  }

  /// A single alternative projection, never a substitution in the selected
  /// files. Only offer it when the existing amount column fails validation.
  SalesTable? alternative() {
    if (!selected || multiplied || issue != null) return null;
    final indices = [
      columns[SalesColumn.amount],
      columns[SalesColumn.quantity],
      columns[SalesColumn.unit],
    ];
    if (indices.contains(null) || indices.toSet().length != 3) return null;
    final candidate = SalesTable._(meta, headers, rows, issue)
      ..multiplied = true;
    candidate.columns
      ..clear()
      ..addAll(columns);
    return candidate;
  }

  Map<String, dynamic> project() {
    final chosen = <SalesColumn, int>{};
    for (final k in active) {
      final i = columns[k];
      if (i == null) {
        if (k == SalesColumn.date || k == SalesColumn.currency) continue;
        throw FormatException('$title 缺少${k.label}列，请调整字段。');
      }
      if (chosen.containsValue(i) || i < 0 || i >= headers.length) {
        throw FormatException('$title 的计算列不能重复。');
      }
      chosen[k] = i;
    }
    String field(SalesColumn k, int row, String? value) {
      if (value == null) {
        throw FormatException('$title 第 $row 行的${k.label}包含公式或错误，请转为值后重新导入。');
      }
      return value;
    }

    return {
      ...meta,
      'mapping': {for (final e in chosen.entries) e.key.name: headers[e.value]},
      'rows': [
        for (final row in rows)
          {
            'row': row.number,
            for (final e in chosen.entries)
              e.key.name: field(e.key, row.number, row.cells[e.value]),
          },
      ],
    };
  }
}

/// Only populated after the selected pair of files matches its receipt.
class SalesReadback {
  SalesReadback._(this.report, this.net, this.count, this.sources);
  final String report, net, count;
  final List<
    ({
      String name,
      String sheet,
      String count,
      String net,
      String fields,
      String digest,
    })
  >
  sources;

  factory SalesReadback.parse(String report, String? summary) {
    if (summary == null || summary.length > 65536) {
      throw const FormatException('缺少报告概览。');
    }
    final data = jsonDecode(summary) as Map;
    final rows = data['sources'] as List;
    if (rows.isEmpty || rows.length > PersonalTool.tables.limit) {
      throw const FormatException('来源数量异常。');
    }
    return SalesReadback._(
      report,
      data['net'] as String,
      data['count'] as String,
      [
        for (final row in rows.cast<List>())
          (
            name: row[0] as String,
            sheet: row[1] as String,
            count: row[2] as String,
            net: row[3] as String,
            fields: row[4] as String,
            digest: row[7] as String,
          ),
      ],
    );
  }
}

class SalesPreview {
  final int reusedSources;
  SalesPreview(this.json, this.digest, {this.reusedSources = 0})
    : data = jsonDecode(json) as Map<String, dynamic>;
  final String json, digest;
  final Map<String, dynamic> data;
  Map get totals => data['totals'] as Map;
  List<Map> get sources => (data['sources'] as List).cast<Map>();
  List<Map> get months => (data['months'] as List).cast<Map>();
  List<Map> get groups => (data['groups'] as List).cast<Map>();
  List<String> get findings => (data['findings'] as List).cast<String>();
  String get directory => 'Orange-Sales-${digest.substring(0, 12)}';
}

String describeSalesIssue(String? issue) => switch (issue) {
  'currency' => '币种不是 USD 或为空。不会自动换汇。',
  'group_limit' => '分组或月份超过 2000 项，请减少数据范围。',
  'amount' => '请检查金额或数量与单价。金额最多 6 位小数，数量须为整数，单价不能为负。',
  'date' => '日期无效。请使用年、月、日顺序，或 Excel 日期单元格。',
  'date_scope' => '请为所有选中表指定日期列，或全部选择不按月统计。',
  'group' => '分组值为空、过长或含控制字符。',
  'duplicate' => '同一份数据只能计算一次。',
  'mapping' => '请检查所选列，列名不可重复。',
  'mismatch' => '不同汇总的记录数或金额不一致，已阻止导出。',
  'limit' => '输入超出本机处理范围，请减少表格数量。',
  _ => '无法核对表格，请检查表头、内容和文件格式。',
};
