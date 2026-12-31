import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:orange_desktop/research/document_editor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/research/document_diff.dart';
import 'package:orange_desktop/research/reader.dart';
import 'package:orange_desktop/research/report.dart';

ReadingPage page(String id, String text, {String? url}) => ReadingPage.snapshot(
  name: '$id.pdf',
  digest: id * 64,
  text: text,
  url: url == null ? null : Uri.parse(url),
);

void main() {
  testWidgets('a revoked editor cannot write after choosing a destination', (
    t,
  ) async {
    const native = MethodChannel('orange_agent/platform');
    final calls = <String>[];
    var active = true;
    final binding = t.binding.defaultBinaryMessenger;
    addTearDown(() => binding.setMockMethodCallHandler(native, null));
    binding.setMockMethodCallHandler(native, (call) async {
      calls.add(call.method);
      if (call.method == 'chooseMissionDestination') {
        expect(call.arguments['outline'], true);
        active = false;
        return 'draft-target';
      }
      return null;
    });
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DocumentEditor(
            source: page('a', 'original'),
            current: () => active,
            verify: () async => active,
          ),
        ),
      ),
    );
    await t.enterText(find.byType(TextField), '# 计划\n修改\n# 结论');
    await t.pumpAndSettle();
    await t.tap(find.text('另存 Word'));
    await t.pumpAndSettle();
    expect(calls, [
      'chooseMissionDestination',
      'discardPersonalAttachmentDestination',
    ]);
  });
  test('ordered local changes cite exact selected lines, never unchanged neighbours', () {
    final a = page('a', '第 1 页\n旧文\n费用：10 元\n内部\n重复\n重复');
    final b = page('b', '第 1 页\n旧文\n费用：12 元\n内部\n重复');
    final delta = DocumentDiff(a, b);
    expect(delta.changes, [
      (added: false, index: 2),
      (added: true, index: 2),
      (added: false, index: 5),
    ]);
    expect(() => delta.selected({0, 1}, [a]), throwsFormatException);
    final report = ResearchReport()..addAll(delta.selected({0, 1}, [a, b]));
    for (final output in [report.render(), report.office()]) {
      expect(output, contains('数值有分歧'));
      expect(output, contains('10元 [资料 1 · 段 3]'));
      expect(output, contains('12元 [资料 2 · 段 3]'));
      expect(output, isNot(contains('内部')));
      expect(output, isNot(contains('重复')));
    }
    final references = report.findings.single.citations;
    expect(report.resolve(references.first, [a, b]), '费用：10 元');
    expect(report.resolve(references.last, [a, b]), '费用：12 元');
    expect(report.resolve(references.last, [a]), isNull);
    expect(report.resolve(references.first, [page('a', '伪造文本')]), isNull);
    report.remove(0);
    expect(report.resolve(references.first, [a, b]), isNull);
    expect(report.render(), contains('证据不足'));
    expect(report.office(), isNot(contains('10元')));
  });
  test('agreement respects units, exact precision, host and does not count the answer', () {
    final a = page(
      'a',
      '价格为 12345678901234567.0100 USD\n运费 50 元\n数量 4',
      url: 'https://docs.python.org/3/',
    );
    final b = page(
      'b',
      '价格: 12345678901234567.01 USD\n运费 50 美元\n数量 4',
      url: 'https://dart.dev/',
    );
    final c = page(
      'c',
      '价格: 12345678901234567.02 USD',
      url: 'https://docs.python.org/3/library/',
    );
    final report = ResearchReport()
      ..add(ResearchNote(a, [0, 1, 2], answer: '数量 0'));
    expect(report.render(), isNot(contains('有分歧')));
    report.add(ResearchNote(b, [0, 1, 2]));
    expect(report.render(), contains('价格 · 不同来源数值一致'));
    expect(report.render(), contains('运费 · 单位不同'));
    expect(report.render(), contains('数量 · 不同来源数值一致'));
    report.add(ResearchNote(c, [0]));
    expect(report.render(), contains('价格 · 数值有分歧'));
    expect(() => DocumentDiff(a, b), throwsFormatException);
    final d = page('d', '数量 4', url: 'https://docs.python.org/3/reference/');
    report
      ..clear()
      ..addAll([
        ResearchNote(a, [2]),
        ResearchNote(d, [0]),
      ]);
    expect(report.render(), contains('同一来源'));
    expect(report.render(), isNot(contains('不同来源数值一致')));
  });
}
