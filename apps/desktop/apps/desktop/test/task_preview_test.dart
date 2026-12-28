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
