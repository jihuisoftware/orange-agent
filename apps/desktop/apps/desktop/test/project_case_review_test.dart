import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/project_report_panel.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';

void main() {
  testWidgets(
    'review separates regressions, open failures and retained passes without an apply control',
    (t) async {
      final cases = [
        for (final (label, before, after) in [
          ('tax', true, true),
          ('discount', true, false),
          ('total', false, false),
          ('rounding', false, true),
        ])
          ProjectCaseResult(
            id: label,
            label: label,
            before: before,
            after: after,
          ),
      ];
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProjectCaseReview(cases: cases, attempts: 3),
            ),
          ),
        ),
      );
      expect(find.text('隔离复测 3 次 · 通过 2/4'), findsOneWidget);
      expect(find.text('修复 1 项 · 新增失败 1 项 · 仍失败 1 项'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('desk-case-results')));
      await t.pumpAndSettle();
      for (final (label, status) in [
        ('tax', '保持通过'),
        ('discount', '新增失败'),
        ('total', '仍失败'),
        ('rounding', '已修复'),
      ]) {
        expect(
          find.descendant(
            of: find.widgetWithText(ListTile, label),
            matching: find.text(status),
          ),
          findsOneWidget,
        );
      }
      expect(find.textContaining('未生成可写入的补丁'), findsOneWidget);
      expect(find.byType(FilledButton), findsNothing);
    },
  );
}
