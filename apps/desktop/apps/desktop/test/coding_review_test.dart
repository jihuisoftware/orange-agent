import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/project_report_panel.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

ProjectReportView project({
  int passed = 12,
  int failed = 2,
  int? progress = 13,
  String state = 'improved',
  String phase = 'unresolved',
  String language = 'rust',
}) => ProjectReportView(
  language: language,
  phase: phase,
  paths: const ['src/field.rs'],
  fingerprint: 'snapshot',
  passed: passed,
  failed: failed,
  attempts: 1,
  diagnostics: '',
  diff: '',
  coding: ProjectCodingView(
    goal: '修复输入处理',
    modelSha256: 'model',
    suiteSha256: 'suite',
    created: const [],
    steps: [
      ProjectTrialView(
        path: language == 'rust' ? 'src/field.rs' : 'lib/field.dart',
        symbol: 'parse',
        method: 'model_text',
        state: state,
        passed: progress,
      ),
    ],
  ),
);

Future<void> desk(WidgetTester t, ProjectReportView result) async {
  Widget page(Widget body) => MaterialApp(
    home: Scaffold(body: SingleChildScrollView(child: body)),
  );
  await t.pumpWidget(
    page(
      ProjectDeskPanel(
        handle: 'offline',
        workspace: const WorkspaceView(
          workspaceId: 'root',
          displayPath: '/project',
          permissionVersion: '1',
          permissionActive: true,
          sessionAccess: true,
          sessionToken: 'read',
        ),
        editings: const [],
        creations: const [],
        onExit: () {},
      ),
    ),
  );
  final dynamic panel = t.state(find.byType(ProjectDeskPanel));
  final Widget review = panel.review(result) as Widget;
  await t.pumpWidget(page(review));
}

void main() {
  testWidgets('unsolved improvement keeps the original test count', (t) async {
    await desk(t, project());
    expect(find.text('仍有失败，未写入源码'), findsOneWidget);
    expect(find.text('通过数增加 · 13/14'), findsOneWidget);
    expect(find.textContaining('13/13'), findsNothing);
    expect(find.byKey(const ValueKey('desk-review')), findsNothing);
  });
  testWidgets('a partial attempt is never shown as a full suite', (t) async {
    await desk(t, project(state: 'partial', progress: 12));
    expect(find.textContaining('12/14'), findsOneWidget);
    expect(find.textContaining('12/12'), findsNothing);
  });
  testWidgets('compilation alone cannot establish a denominator', (t) async {
    await desk(
      t,
      project(passed: 0, failed: 0, progress: 3, state: 'compiled'),
    );
    expect(find.textContaining('通过 3 项'), findsOneWidget);
    expect(find.textContaining('3/3'), findsNothing);
  });
  testWidgets(
    'verified repair establishes the suite after initial compile failure',
    (t) async {
      for (final phase in ['proposed', 'applied', 'reverted']) {
        final r = project(
          passed: 0,
          failed: 0,
          progress: 4,
          state: 'verified',
          phase: phase,
          language: 'dart',
        );
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(child: CodingReview(project: r)),
            ),
          ),
        );
        expect(find.text('独立副本复测通过 · 4/4'), findsOneWidget);
      }
    },
  );

  testWidgets('a rejected candidate carries no invented pass count', (t) async {
    await desk(t, project(state: 'rejected', progress: null));
    expect(find.text('未得到可用的函数修改'), findsOneWidget);
    expect(find.textContaining('0/14'), findsNothing);
  });

  testWidgets('inconsistent imported counts are flagged', (t) async {
    final r = project(progress: 15);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: CodingReview(project: r)),
        ),
      ),
    );
    expect(find.textContaining('测试数量不一致'), findsOneWidget);
    expect(find.textContaining('15/14'), findsNothing);
  });
}
