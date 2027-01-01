import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/task_preview.dart';
import 'package:orange_desktop/assistant_run.dart';
import 'package:orange_desktop/studio_routing.dart';

void main() {
  test('opening the primary review is distinct from chat and execution', () {
    const files = TaskAvailability(
      localFiles: true,
      canAnalyzeSales: true,
      canUseProject: true,
    );
    for (final (request, kind, destination) in [
      ('帮我修复这个项目中的错误', TaskEntry.project, TaskDestinationChoice.project),
      (
        '检查这个项目为什么测试失败，修好后告诉我改了什么',
        TaskEntry.project,
        TaskDestinationChoice.project,
      ),
      (
        '请分析销售明细，生成月度趋势和 Excel 与 Word 报告',
        TaskEntry.sales,
        TaskDestinationChoice.sales,
      ),
      ('分析这个目录下的销售数据', TaskEntry.sales, TaskDestinationChoice.sales),
      ('请帮我调研三个开源 Agent 框架', TaskEntry.reader, TaskDestinationChoice.reader),
      ('比较两个PDF文档的差异', TaskEntry.documents, TaskDestinationChoice.reader),
    ]) {
      expect(TaskEntry.suggest(request), kind, reason: request);
      final intent = TaskIntent.infer(request);
      expect(
        kind.resolve(TaskPlan(request, intent, files))?.destination,
        destination,
      );
      expect(
        kind.resolve(
          TaskPlan(
            request,
            intent,
            const TaskAvailability(
              localFiles: true,
              canAnalyzeSales: true,
              canUseProject: true,
              serviceLinked: true,
            ),
          ),
        ),
        isNull,
      );
      expect(TaskEntry.suggest(request, selected: TaskIntent.general), isNull);
    }
    for (final request in [
      '你好',
      '怎么分析销售数据',
      '请先讨论如何修复项目测试',
      '检查工程应该怎么做',
      '分析销售数据，只给建议，不要执行',
      '请解释怎么查看本项目的会话',
      '怎么在项目里查找文档？',
      '请问怎么修复这个项目',
      '调研资料是什么？',
      '不要分析销售数据',
      '解释这段 Rust 代码',
      '请帮我写一首诗',
      '请教我怎么整理文档',
    ]) {
      expect(TaskEntry.suggest(request), isNull, reason: request);
    }
    expect(TaskEntry.suggest('请记住，以后优先使用 Rust'), TaskEntry.memory);
    expect(TaskEntry.suggest('每天自动汇总销售额'), TaskEntry.plan);
    expect(TaskEntry.suggest('打开终端文本工具'), TaskEntry.terminal);
    expect(TaskEntry.suggest('怎么使用终端统计文本'), isNull);
    expect(
      TaskEntry.suggest('打开 https://doc.rust-lang.org/book/'),
      TaskEntry.browser,
    );
    expect(TaskEntry.suggest('调用 MCP 工具统计字数'), TaskEntry.plugin);
    expect(TaskEntry.suggest('搜索新能源汽车'), TaskEntry.search);
    expect(TaskEntry.suggest('核对上次月报差额'), TaskEntry.reviewSales);
    expect(TaskEntry.suggest('请规划并执行：查项目记录并生成月报'), TaskEntry.assistant);
    expect(TaskEntry.suggest('如何自动完成这项任务？'), isNull);
    expect(TaskEntry.suggest('自动完成每周汇总'), TaskEntry.plan);
    expect(TaskEntry.suggest('查看项目记忆'), TaskEntry.recall);
    expect(TaskEntry.suggest('请用 Codex 修复本工程测试失败'), TaskEntry.project);
    expect(TaskEntry.suggest('怎么用 Codex 修复本工程测试失败？'), isNull);
    expect(TaskEntry.suggest('在项目文件中查找「归档」'), TaskEntry.workspaceSearch);
    expect(retryLiteral('files', '「归档」', '查找归档'), '归档');
    expect(retryLiteral('web', '「归档」', '查找归档'), isNull);
    expect(retryLiteral('files', '「外部词」', '查找归档'), isNull);
    expect(TaskEntry.suggest('查看本项目的会话数量'), TaskEntry.records);
    expect(
      TaskEntry.suggest('查看本项目的会话数量', selected: TaskIntent.general),
      isNull,
    );
    expect(
      TaskEntry.suggest('调研新能源汽车市场，结合销售表，对比两份市场资料，生成带图表的 Word 报告'),
      TaskEntry.sales,
    );
    expect(
      TaskEntry.project.resolve(
        TaskPlan('修复项目错误', TaskIntent.engineering, const TaskAvailability()),
      ),
      isNull,
    );
    expect(
      TaskEntry.reader.resolve(
        TaskPlan('调研${'资料' * 101}', TaskIntent.research, files),
      ),
      isNull,
    );
  });
  test(
    'local file requests do not offer a website, model or independent service',
    () {
      for (final (request, label) in [
        ('批量重命名并去重文件', '整理文件'),
        ('比较两个PDF文档的差异', '对照文档'),
        ('新建 Word 文档', '编写文档'),
        ('CSV 分组合计并生成图表', '汇总表格'),
      ]) {
        final kind = TaskIntent.infer(request);
        final plan = TaskPlan(
          request,
          kind,
          const TaskAvailability(localFiles: true, canUseService: true),
        );
        expect(kind, TaskIntent.research);
        expect(plan.documentTask?.label, label);
        expect(plan.steps.join(), isNot(contains('网址')));
        expect(
          plan.offers.any(
            (o) => o.tool.name == 'pages' || o.tool.name.startsWith('ask'),
          ),
          isFalse,
        );
        expect(plan.permits(TaskDestinationChoice.service), isFalse);
        expect(plan.permits(TaskDestinationChoice.reader), isTrue);
        expect(
          TaskPlan(
            request,
            kind,
            const TaskAvailability(),
          ).permits(TaskDestinationChoice.reader),
          isFalse,
        );
      }
      const query = '调研两个网站并比较文档';
      expect(
        TaskPlan(
          query,
          TaskIntent.infer(query),
          const TaskAvailability(),
        ).documentTask,
        isNull,
      );
    },
  );
  test('one plan routes a documentation request and rechecks capability loss before handoff', () {
    const request = '调研 Python 官方文档';
    const allowed = TaskAvailability(canUseProject: true, canRecall: true);
    final inferred = TaskIntent.infer(request);
    final reading = TaskPlan(request, inferred, allowed);
    expect(inferred.route, RoutePurpose.reading);
    expect(inferred.modelTask, TextTask.reasoning);
    expect(reading.permits(TaskDestinationChoice.reader), isTrue);
    expect(reading.permits(TaskDestinationChoice.project), isFalse);
    final changed = TaskPlan(request, TaskIntent.engineering, allowed);
    expect(changed.intent.route, RoutePurpose.project);
    expect(changed.intent.modelTask, TextTask.coding);
    expect(changed.permits(TaskDestinationChoice.project), isTrue);
    expect(changed.permits(TaskDestinationChoice.recall), isTrue);
    final revoked = TaskPlan(
      request,
      changed.intent,
      const TaskAvailability(occupied: true),
    );
    expect(revoked.permits(TaskDestinationChoice.project), isFalse);
    expect(revoked.permits(TaskDestinationChoice.recall), isFalse);
    expect(revoked.permits(TaskDestinationChoice.text), isFalse);
    expect(revoked.permits(TaskDestinationChoice.existing), isTrue);
  });

  test(
    'handoff limits use UTF-8 bytes and recurring work does not start plugins',
    () {
      const available = TaskAvailability(canUseService: true, canRecall: true);
      TaskPlan plan(String text) =>
          TaskPlan(text, TaskIntent.recurring, available);
      expect(plan('每周工作流统计字数').permits(TaskDestinationChoice.flow), isFalse);
      expect(plan('测' * 200).permits(TaskDestinationChoice.digest), isTrue);
      expect(plan('测' * 201).permits(TaskDestinationChoice.digest), isFalse);
      expect(plan('测' * 401).permits(TaskDestinationChoice.recall), isFalse);
    },
  );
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
                available: TaskAvailability(
                  localFiles: files,
                  canAnalyzeSales: files,
                ),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        final limits = find.byKey(const ValueKey('task-limits'));
        if (limits.evaluate().isNotEmpty) {
          expect(find.byKey(const ValueKey('task-tool-pages')), findsNothing);
          await t.ensureVisible(limits);
          await t.tap(limits);
          await t.pumpAndSettle();
        }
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
              available: TaskAvailability(
                canUseProject: true,
                canUseService: true,
                missionLinked: true,
              ),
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
