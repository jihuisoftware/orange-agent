import 'dart:convert';

/// Small local data sets. Cells are data, never spreadsheet expressions.
/// Monetary-looking amounts are added as fixed point, without binary floats.
class CsvSheet {
  CsvSheet._(this.head, this.rows);
  final List<String> head;
  final List<List<String>> rows;
  static const maxRows = 2000, maxColumns = 48;
  static CsvSheet parse(String input) {
    if (utf8.encode(input).length > 512 * 1024 ||
        RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F\u202a-\u202e\u2066-\u2069]')
            .hasMatch(input)) {
      throw const FormatException('CSV 文件过大或含控制字符。');
    }
    final all = <List<String>>[];
    var row = <String>[];
    final text = StringBuffer();
    bool quoting = false, closed = false;
    void field() {
      if (row.length >= maxColumns || text.length > 4096) {
        throw const FormatException('最多 48 列，单元格最多 4096 字符。');
      }
      row.add(text.toString());
      text.clear();
      closed = false;
    }

    void line() {
      field();
      if (all.length >= maxRows + 1) {
        throw const FormatException('最多 2000 行数据。');
      }
      if (all.isNotEmpty && row.length != all.first.length) {
        throw FormatException('CSV 第 ${all.length + 1} 行列数不符。');
      }
      all.add(List.unmodifiable(row));
      row = <String>[];
    }

    for (var i = input.startsWith('\uFEFF') ? 1 : 0; i < input.length; i++) {
      final ch = input[i];
      if (quoting) {
        if (ch != '"') {
          text.write(ch);
        } else if (i + 1 < input.length && input[i + 1] == '"') {
          i++;
          text.write('"');
        } else {
          quoting = false;
          closed = true;
        }
      } else if (ch == ',') {
        field();
      } else if (ch == '\r' || ch == '\n') {
        if (ch == '\r' && i + 1 < input.length && input[i + 1] == '\n') i++;
        line();
      } else if (closed) {
        throw const FormatException('CSV 引号后出现意外字符。');
      } else if (ch == '"') {
        if (text.isNotEmpty) throw const FormatException('CSV 引号位置错误。');
        quoting = true;
      } else {
        text.write(ch);
      }
    }
    if (quoting) throw const FormatException('CSV 引号没有闭合。');
    if (row.isNotEmpty || text.isNotEmpty || closed) line();
    if (all.length < 2) throw const FormatException('需要表头和至少一条记录。');
    final headers = all.removeAt(0).map((s) => s.trim()).toList();
    if (headers.any((h) => h.isEmpty || h.length > 128) ||
        headers.toSet().length != headers.length) {
      throw const FormatException('表头必须非空、互不重复且不超过 128 字符。');
    }
    return CsvSheet._(List.unmodifiable(headers), List.unmodifiable(all));
  }

  static final _number = RegExp(r'^([+-]?)([0-9]{1,24})(?:\.([0-9]{1,6}))?$');
  static final _scale = BigInt.from(1000000);
  static BigInt? decimal(String value) {
    final m = _number.firstMatch(value.trim());
    if (m == null) return null;
    final n =
        BigInt.parse(m[2]!) * _scale +
        BigInt.parse((m[3] ?? '').padRight(6, '0'));
    return m[1] == '-' ? -n : n;
  }

  static String amount(BigInt n) {
    final fraction = (n.abs() % _scale)
        .toString()
        .padLeft(6, '0')
        .replaceFirst(RegExp(r'0+$'), '');
    return '${n.isNegative ? "-" : ""}${n.abs() ~/ _scale}${fraction.isEmpty ? "" : ".$fraction"}';
  }

  List<List<String>> summarize(int group, int? numeric) {
    if (group < 0 ||
        group >= head.length ||
        numeric != null &&
            (numeric < 0 || numeric >= head.length || numeric == group)) {
      throw const FormatException('请选择不同的分组列和求和列。');
    }
    final totals = <String, ({int count, BigInt sum})>{};
    for (final (index, r) in rows.indexed) {
      final k = r[group];
      final delta = numeric == null ? BigInt.zero : decimal(r[numeric]);
      if (delta == null) {
        throw FormatException('第 ${index + 2} 行不是有效数字。仅支持最多 6 位小数，不会跳过空值。');
      }
      final value = totals[k] ?? (count: 0, sum: BigInt.zero);
      totals[k] = (count: value.count + 1, sum: value.sum + delta);
    }
    return [
      [head[group], '行数', if (numeric != null) '${head[numeric]}合计'],
      for (final e in totals.entries)
        [e.key, '${e.value.count}', if (numeric != null) amount(e.value.sum)],
    ];
  }

  static String analysisPayload(List<List<String>> rows, String digest) {
    if (rows.length < 2 ||
        rows.length > maxRows + 1 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest) ||
        !const [2, 3].contains(rows.first.length) ||
        rows.any(
          (row) =>
              row.length != rows.first.length ||
              row.any(
                (v) =>
                    v.length > 2048 ||
                    RegExp(
                      r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069\ufffe\uffff]',
                    ).hasMatch(v),
              ),
        )) {
      throw const FormatException('表格为空、字段过长或含不可安全显示的字符，请核对分组。');
    }
    if (rows.first.length == 3) {
      var magnitude = BigInt.zero;
      for (final row in rows.skip(1)) {
        final n = decimal(row.last);
        if (n == null) throw const FormatException('请检查汇总数值。');
        magnitude += n.abs();
      }
      if (magnitude >= BigInt.from(1000000000) * _scale) {
        throw const FormatException('汇总值绝对值之和达到十亿，请改用 CSV 以保留精度。');
      }
    }
    return jsonEncode({
      'kind': 'group-summary-v1',
      'source': digest,
      'rows': rows,
    });
  }

  static String encode(List<List<String>> data) {
    String quote(String value) {
      final safeNumber = decimal(value) != null && value == value.trim();
      final prefix =
          !safeNumber && RegExp(r'^[\s\uFEFF]*[=+@\-＝＋－＠]').hasMatch(value)
          ? "'"
          : "";
      return '"$prefix${value.replaceAll('"', '""')}"';
    }

    return '\uFEFF${data.map((row) => row.map(quote).join(',')).join("\r\n")}\r\n';
  }
}
