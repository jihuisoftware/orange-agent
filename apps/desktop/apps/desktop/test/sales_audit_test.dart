import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/research/sales_audit.dart';
import 'package:orange_desktop/research/sales_table.dart';

void main() {
  final input = {
    'name': 'orders.csv',
    'sheet': 'CSV',
    'digest': 'a' * 64,
    'hidden_rows': 0,
    'hidden_columns': 0,
  };
  final tables = SalesTable.parse(
    utf8.encode(
      jsonEncode([
        {
          ...input,
          'calendar': 'csv',
          'csv': '产品,金额,日期\nA,9007199254.740993,2026-01-02\nA,-0.000001,2026-01-03',
        },
      ]),
    ),
  );
  Map figures(String label) => {
    'label': label,
    'positive': '9007199254.740993',
    'refund': '0.000001',
    'net': '9007199254.740992',
    'count': 2,
  };
  SalesPreview make() => SalesPreview(
    jsonEncode({
      'version': 1,
      'currency': 'USD',
      'totals': figures('总计'),
      'groups': [figures('A')],
      'months': [figures('2026-01')],
      'sources': [
        {
          ...input,
          'mapping': tables.single.project()['mapping'],
          'totals': figures('1'),
        },
      ],
    }),
    'b' * 64,
  );
  test('reconciles microdollars above floating point precision and blocks inconsistent output', () {
    SalesAudit.verify(make(), tables);
    for (final corrupt in <void Function(SalesPreview)>[
      (r) => r.groups.single['net'] = '9007199254.740993',
      (r) => r.groups.single['label'] = 'B',
      (r) => r.sources.single['digest'] = 'b' * 64,
      (r) => r.sources.single['mapping']['group'] = '不相关',
      (r) => r.sources.single['totals']['count'] = 1,
      (r) => r.months.single['positive'] = '9007199254.7409931',
      (r) => r.months.clear(),
      (r) => r.months.single.addAll(<String, dynamic>{
        'positive': '9007199254.740994',
        'refund': '0.000002',
      }),
      (r) => r.data['currency'] = 'EUR',
    ]) {
      final edited = make();
      corrupt(edited);
      expect(() => SalesAudit.verify(edited, tables), throwsFormatException);
    }
  });
  test('a mismatched workbook cannot confirm a pending receipt', () {
    final report = SalesReadback.parse(
      'id',
      jsonEncode({
        'net': '1.00',
        'count': '2',
        'sources': [
          ['a', 'CSV', '2', '1.000001', 'product', '0', '0', 'a' * 64],
        ],
      }),
    );
    expect(() => SalesAudit.verifyReadback(report), throwsFormatException);
  });
}
