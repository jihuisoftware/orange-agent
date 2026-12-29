import 'sales_table.dart';

/// Check the report that crosses the bridge, independently of the native
/// workbook writer. Rust alone interprets raw currencies, dates and formulas.
final class SalesAudit {
  static final _money = RegExp(r'^(-?)([0-9]{1,24})\.([0-9]{2,6})$');
  static Never _mismatch() =>
      throw FormatException(describeSalesIssue('mismatch'));

  static BigInt _micros(Object? value) {
    if (value is! String) _mismatch();
    final match = _money.firstMatch(value);
    if (match == null) _mismatch();
    final magnitude = BigInt.parse('${match[2]}${match[3]!.padRight(6, '0')}');
    return match[1]!.isEmpty ? magnitude : -magnitude;
  }

  static ({int rows, BigInt sales, BigInt refunds}) _check(Map row) {
    final rows = row['count'];
    final sales = _micros(row['positive']), refunds = _micros(row['refund']);
    if (rows is! int ||
        rows < 1 ||
        rows > 16000 ||
        sales.isNegative ||
        refunds.isNegative ||
        sales - refunds != _micros(row['net'])) {
      _mismatch();
    }
    return (rows: rows, sales: sales, refunds: refunds);
  }

  static void verify(SalesPreview report, List<SalesTable> tables) {
    if (report.data['version'] != 1 ||
        report.data['currency'] != 'USD' ||
        tables.isEmpty ||
        tables.length != report.sources.length) {
      _mismatch();
    }
    final total = _check(report.totals);
    final dated = tables.first.columns.containsKey(SalesColumn.date);
    final ids = <(String, String)>{};
    final groups = <String, int>{};
    for (final (i, table) in tables.indexed) {
      final source = report.sources[i];
      for (final key in [
        'name',
        'sheet',
        'digest',
        'hidden_rows',
        'hidden_columns',
      ]) {
        if (source[key] != table.meta[key]) _mismatch();
      }
      if (!ids.add((source['digest'] as String, source['sheet'] as String)) ||
          source['totals']['count'] != table.rows.length ||
          table.columns.containsKey(SalesColumn.date) != dated) {
        _mismatch();
      }
      final mapping = source['mapping'] as Map;
      for (final column in SalesColumn.values) {
        final index = table.active.contains(column)
            ? table.columns[column]
            : null;
        if (mapping[column.name] !=
            (index == null ? null : table.headers[index])) {
          _mismatch();
        }
      }
      final group = table.columns[SalesColumn.group];
      if (group == null) _mismatch();
      for (final row in table.rows) {
        final key = row.cells[group]?.trim();
        if (key == null || key.isEmpty) _mismatch();
        groups.update(key, (v) => v + 1, ifAbsent: () => 1);
      }
    }
    if (dated != report.months.isNotEmpty ||
        groups.length != report.groups.length) {
      _mismatch();
    }
    for (final group in report.groups) {
      if (groups[group['label']] != group['count']) _mismatch();
    }
    void reconcile(Iterable<Map> breakdown) {
      final labels = <String>{};
      var rows = 0, sales = BigInt.zero, refunds = BigInt.zero;
      for (final row in breakdown) {
        final value = _check(row);
        if (!labels.add(row['label'] as String)) _mismatch();
        rows += value.rows;
        sales += value.sales;
        refunds += value.refunds;
      }
      if ((rows: rows, sales: sales, refunds: refunds) != total) _mismatch();
    }

    reconcile(report.sources.map((s) => s['totals'] as Map));
    reconcile(report.groups);
    if (dated) reconcile(report.months);
  }

  static void verifyReadback(SalesReadback summary) {
    var rows = 0, net = BigInt.zero;
    final ids = <(String, String)>{};
    for (final source in summary.sources) {
      final count = int.tryParse(source.count);
      if (!ids.add((source.digest, source.sheet)) ||
          count == null ||
          count < 1 ||
          count > 2000) {
        _mismatch();
      }
      rows += count;
      net += _micros(source.net);
    }
    if (rows.toString() != summary.count || net != _micros(summary.net)) {
      _mismatch();
    }
  }
}
