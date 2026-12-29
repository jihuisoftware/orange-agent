import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/research/desk.dart';
import 'package:orange_desktop/research/reader.dart';
import 'package:orange_desktop/research/report.dart';
import 'package:orange_desktop/research/sheet_view.dart';
import 'package:orange_desktop/research/workbook.dart';

void main() {
  test('chart workbook uses only reviewed groups and refuses lossy sums', () {
    final sheet = CsvSheet.parse('城市,净额,其他\n=1+1,0.2,secret\n=1+1,0.1,x');
    final payload = CsvSheet.analysisPayload(sheet.summarize(0, 1), 'a' * 64);
    expect(payload, contains('["=1+1","2","0.3"]'));
    expect(payload, isNot(contains('secret')));
    final large = CsvSheet.parse('tag,total\nx,500000000\ny,-500000000');
    expect(
      () => CsvSheet.analysisPayload(large.summarize(0, 1), 'a' * 64),
      throwsFormatException,
    );
  });
  test('real CSV records include escaped quotes, embedded CRLF and exact signed decimals', () {
    final sheet = CsvSheet.parse(
      '\uFEFFregion,total,notes\r\n"West,1",0.1,"quote ""x"""\r\n"West,1",0.2,"a\r\nb"\r\nEast,-3.030001,ok\r\n',
    );
    expect(sheet.rows[0].last, 'quote "x"');
    expect(sheet.rows[1].last, 'a\r\nb');
    expect(sheet.summarize(0, 1), [
      ['region', '行数', 'total合计'],
      ['West,1', '2', '0.3'],
      ['East', '1', '-3.030001'],
    ]);
    expect(
      CsvSheet.amount(CsvSheet.decimal('9007199254740993.000001')!),
      '9007199254740993.000001',
    );
    expect(() => sheet.summarize(0, 2), throwsFormatException);
    expect(() => sheet.summarize(0, 0), throwsFormatException);
    expect(() => CsvSheet.parse('x,x\n1,2'), throwsFormatException);
    expect(() => CsvSheet.parse('x,y\n1'), throwsFormatException);
    expect(() => CsvSheet.parse('x,y\n1,"bad'), throwsFormatException);
    expect(
      CsvSheet.parse(CsvSheet.encode(sheet.summarize(0, 1))).rows.first.last,
      '0.3',
    );
  });
  test('untrusted spreadsheet cells are inert in exported text', () {
    final out = CsvSheet.encode([
      ['=1+2', ' +cmd', '@sum', '-not-a-number', '-3.5', '\t=12'],
    ]);
    for (final cell in ['=1+2', ' +cmd', '@sum', '-not-a-number', '\t=12']) {
      expect(out, contains("'$cell"));
    }
    expect(out, contains('"-3.5"'));
  });
  test(
    'multi-source report preserves selected evidence only, with inert links',
    () {
      final report = ResearchReport();
      final local = readDocument({
        'name': 'agenda.md',
        'text': 'Public notes\nPrivate detail',
        'sha256': 'b' * 64,
        'extension': 'md',
      });
      final source = ReadingPage.snapshot(
        name: 'manual',
        url: Uri.parse('https://docs.python.org/3/'),
        digest: 'c' * 64,
        text: 'chapter',
      );
      final first = ResearchNote(
        local,
        [0],
        answer: '![pixel](https://example.org/x)',
        question: 'summarize',
      );
      report.add(first);
      expect(first.match([source, local]), same(local));
      expect(first.match([source]), isNull);
      final changed = readDocument({
        'name': 'agenda.md',
        'text': 'Replaced text',
        'sha256': 'b' * 64,
        'extension': 'md',
      });
      expect(first.match([changed]), isNull);
      expect(first.paragraphs, [0]);
      expect(() => report.add(first), throwsFormatException);
      report.add(ResearchNote(source, [0]));
      expect(report.render(), contains('    ![pixel]'));
      expect(report.render(), contains('https://docs.python.org/3/'));
      expect(report.render(), contains('SHA-256 ${"c" * 64}'));
      expect(report.render(), isNot(contains('Private detail')));
      expect(report.office(), isNot(contains('Private detail')));
      expect(report.office(), contains('summarize'));
      expect(report.office(), contains('chapter'));
      report.remove(0);
      expect(report.render(), isNot(contains('Public notes')));
      report.clear();
      expect(report.items, isEmpty);
      expect(report.office, throwsFormatException);
    },
  );
  test('batch file index de-duplicates content and preserves file names', () {
    final record = {
      'name': 'b.md',
      'extension': 'md',
      'text': '# Team\n- [ ] Do this\nomitted',
      'sha256': 'd' * 64,
    };
    final index = ResearchReport.index([
      record,
      {...record, 'name': 'a.md'},
    ]);
    expect(index.indexOf('a.md'), lessThan(index.indexOf('b.md')));
    expect(index, contains('与文件 1 内容相同'));
    expect(index, isNot(contains('omitted')));
    expect('Do this'.allMatches(index), hasLength(1));
    expect(
      () => ResearchReport.index(List.filled(9, record)),
      throwsFormatException,
    );
  });
  testWidgets('group and export the full table through the UI', (t) async {
    final sheet = readDocument({
      'name': 'sample.csv',
      'text': 'city,amount\nHK,3.1\nHK,2.5\nJP,8',
      'sha256': 'a' * 64,
      'extension': 'csv',
    }).sheet!;
    String? result;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SheetView(
              sheet: sheet,
              busy: false,
              onExport: (value) => result = value,
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('仅计数'));
    await t.pumpAndSettle();
    await t.tap(find.text('amount').last);
    await t.pumpAndSettle();
    expect(find.text('5.6'), findsOneWidget);
    await t.ensureVisible(find.text('另存汇总 CSV'));
    await t.tap(find.text('另存汇总 CSV'));
    expect(CsvSheet.parse(result!).rows, [
      ['HK', '2', '5.6'],
      ['JP', '1', '8'],
    ]);
  });
}
