import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/task_preview.dart';

void main() {
  test('a reporting interval differs from a recurring job', () {
    expect(TaskIntent.infer('分析每月销售额，生成 Excel 和 Word'), TaskIntent.sales);
    expect(TaskIntent.infer('每月自动汇总销售额并发出提醒'), TaskIntent.recurring);
    expect(TaskIntent.infer('查阅 Python 官方文档并整理报告'), TaskIntent.research);
    expect(TaskIntent.infer('修复 Python 读取 CSV 的编译错误'), TaskIntent.engineering);
  });

  testWidgets(
    'capabilities are scoped to the selected task and available inputs',
    (t) async {
      Future<void> preview(String request, {bool files = false}) async {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TaskPreview(
                key: ValueKey(request),
                text: request,
                canUseProject: false,
                occupied: false,
                localFiles: files,
                canAnalyzeSales: files,
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
      }

      Finder tool(String name) => find.byKey(ValueKey('task-tool-$name'));
      await preview('调研网站并整理报告', files: true);
      expect(t.widget<Text>(tool('pages')).data, contains('3 页'));
      expect(t.widget<Text>(tool('askLocal')).data, contains('暂不可用'));
      expect(tool('patch'), findsNothing);
      await preview('分析销售额，只预览', files: true);
      expect(t.widget<Text>(tool('office')).data, contains('仅预览'));
      expect(tool('pages'), findsNothing);
      await preview('按月统计销售额');
      expect(find.byKey(const ValueKey('task-to-sales')), findsNothing);
      expect(t.widget<Text>(tool('tables')).data, contains('需 macOS'));
      await preview('修复编译错误');
      expect(find.byKey(const ValueKey('task-to-project')), findsNothing);
      expect(tool('patch'), findsNothing);
    },
  );
  testWidgets(
    'task actions and cancellation fit a small window with larger text',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(480, 470);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.25)),
            child: child!,
          ),
          home: const Scaffold(
            body: TaskPreview(
              text: '从项目中查找编译错误并尝试修复',
              canUseProject: true,
              canUseService: true,
              missionLinked: true,
              occupied: false,
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('task-to-project')).hitTestable(),
        findsOneWidget,
      );
      expect(find.text('取消').hitTestable(), findsOneWidget);
      expect(
        find.byKey(const ValueKey('task-change-intent')).hitTestable(),
        findsOneWidget,
      );
    },
  );
}
