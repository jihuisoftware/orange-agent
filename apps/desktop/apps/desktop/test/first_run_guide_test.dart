import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/first_run_guide.dart';
import 'package:orange_desktop/personal_navigation.dart';

class Preferences implements GuidePreference {
  Preferences({this.hidden = false, this.deny = false, this.pending});
  final bool deny;
  final Completer<bool>? pending;
  bool hidden;
  int saves = 0;
  @override
  Future<bool> wasDismissed() async {
    if (deny) throw StateError('private read failure');
    return pending?.future ?? hidden;
  }

  @override
  Future<void> dismiss() async {
    saves++;
    if (deny) throw StateError('private write failure');
    hidden = true;
  }
}

void main() {
  Finder key(String value) => find.byKey(ValueKey(value));
  final paths = <GuideTarget>[];
  setUp(paths.clear);
  Widget guide({
    GuidePreference? store,
    LocalModelState model = LocalModelState.missing,
    bool workspace = false,
    double scale = 1,
    String host = 'test',
  }) => MaterialApp(
    home: Scaffold(
      body: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: PersonalNavigation(
          key: ValueKey(host),
          guideEnabled: true,
          showModels: model != LocalModelState.external,
          child: Builder(
            builder: (context) => SingleChildScrollView(
              child: Column(
                children: [
                  FirstRunGuide(
                    key: PersonalNavigation.guideOf(context),
                    preference: store,
                    model: model,
                    hasWorkspace: workspace,
                    onSelect: paths.add,
                  ),
                  const SizedBox(height: 900),
                  const Text('本地任务编辑器'),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
  Future<void> tap(WidgetTester tester, String name) async {
    final button = key(name);
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
  }

  test(
    'a standalone local marker persists no data and never follows links',
    () async {
      final dir = await Directory.systemTemp.createTemp('orange-welcome-');
      try {
        final store = LocalGuidePreference(() async => dir.path);
        expect(await store.wasDismissed(), isFalse);
        await store.dismiss();
        await store.dismiss();
        final marker = dir.listSync().single as File;
        expect(marker.lengthSync(), 0);
        final fresh = LocalGuidePreference(() async => dir.path);
        expect(await fresh.wasDismissed(), isTrue);
        marker.writeAsStringSync('foreign');
        await expectLater(store.dismiss(), throwsA(isA<FileSystemException>()));
        expect(marker.readAsStringSync(), 'foreign');
        if (!Platform.isWindows) {
          final original = marker.renameSync('${dir.path}/owned-by-user');
          await Link('${dir.path}/welcome-v1.dismissed').create(original.path);
          await expectLater(
            fresh.wasDismissed(),
            throwsA(isA<FileSystemException>()),
          );
          await expectLater(
            fresh.dismiss(),
            throwsA(isA<FileSystemException>()),
          );
          expect(original.readAsStringSync(), 'foreign');
        }
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );
  testWidgets(
    'choosing a route has no side effects until a destination is selected',
    (tester) async {
      final store = Preferences();
      await tester.pumpWidget(guide(store: store));
      await tester.pumpAndSettle();
      for (final id in ['local', 'remote', 'provider']) {
        await tap(tester, 'guide-path-$id');
        expect(paths, isEmpty);
        expect(store.saves, 0);
        if (id == 'local') {
          expect(find.textContaining('尚未导入模型'), findsOneWidget);
          expect(find.textContaining('无需登录或联网'), findsOneWidget);
          expect(find.textContaining('导入模型文件'), findsOneWidget);
          expect(key('guide-models'), findsOneWidget);
        } else if (id == 'remote') {
          expect(find.textContaining('WSL'), findsNothing);
          expect(find.textContaining('先确认上传文本，再确认费用和下单'), findsOneWidget);
          expect(key('guide-orders'), findsOneWidget);
          expect(key('guide-models'), findsNothing);
        } else {
          expect(find.textContaining('供给状态未知'), findsOneWidget);
          expect(find.textContaining('不会启用或停止供给'), findsOneWidget);
        }
        await tester.tap(find.text('返回选择'));
        await tester.pumpAndSettle();
      }
      await tap(tester, 'guide-path-remote');
      await tap(tester, 'guide-jobs');
      expect(paths, [GuideTarget.jobs]);
      expect(store.saves, 1);
      await tester.pumpWidget(guide(store: store, host: 'next'));
      await tester.pumpAndSettle();
      expect(find.text('想先做什么？'), findsNothing);
      await tap(tester, 'open-first-run-guide');
      await tap(tester, 'guide-path-provider');
      await tap(tester, 'guide-earnings');
      expect(paths, [GuideTarget.jobs, GuideTarget.earnings]);
      expect(store.saves, 1);
    },
  );
  testWidgets(
    'first action enters chat without starting a model or provisioning a node',
    (tester) async {
      await tester.pumpWidget(guide(store: Preferences()));
      await tester.pumpAndSettle();
      expect(paths, isEmpty);
      expect(find.textContaining('项目助手'), findsOneWidget);
      await tap(tester, 'guide-studio');
      expect(paths, [GuideTarget.studio]);
    },
  );

  testWidgets('explicit reopening wins over a stale preference lookup', (
    tester,
  ) async {
    final pending = Completer<bool>();
    await tester.pumpWidget(guide(store: Preferences(pending: pending)));
    await tap(tester, 'open-first-run-guide');
    pending.complete(true);
    await tester.pumpAndSettle();
    expect(key('guide-path-local'), findsOneWidget);
    await tap(tester, 'guide-skip');
    expect(paths, isEmpty);
    expect(key('guide-path-local'), findsNothing);
  });
  testWidgets(
    'read and write errors still allow local navigation without exposing storage errors',
    (tester) async {
      await tester.pumpWidget(guide(store: Preferences(deny: true)));
      await tester.pumpAndSettle();
      expect(find.textContaining('未能读取指南偏好'), findsOneWidget);
      await tap(tester, 'guide-path-local');
      await tap(tester, 'guide-task');
      expect(paths, [GuideTarget.task]);
      expect(find.textContaining('未能保存指南偏好'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
    },
  );
  testWidgets(
    'local readiness changes update guidance without discarding the selection',
    (tester) async {
      await tester.pumpWidget(guide());
      await tap(tester, 'guide-path-local');
      await tester.pumpWidget(
        guide(model: LocalModelState.ready, workspace: true),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('模型服务已就绪'), findsOneWidget);
      expect(find.textContaining('已有可用的只读工作区'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '填写任务'), findsOneWidget);
      await tester.pumpWidget(guide(model: LocalModelState.external));
      await tester.pumpAndSettle();
      expect(key('guide-models'), findsNothing);
      await tap(tester, 'guide-workspace');
      expect(paths, [GuideTarget.workspace]);
    },
  );
  testWidgets('ready model offers a chat without any workspace', (
    tester,
  ) async {
    final store = Preferences();
    await tester.pumpWidget(guide(store: store, model: LocalModelState.ready));
    await tester.pumpAndSettle();
    await tap(tester, 'guide-path-local');
    expect(find.textContaining('纯文字对话无需授权工作区'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '开始本机对话'), findsOneWidget);
    await tap(tester, 'guide-studio');
    expect(paths, [GuideTarget.studio]);
    expect(store.saves, 1);
  });
  testWidgets('a narrow desktop with large text can reach all actions', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(350, 450));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(guide(scale: 1.75));
    const destinations = {
      'local': ['models', 'studio', 'workspace', 'task', 'knowledge', 'media'],
      'owned': ['devices'],
      'remote': ['orders', 'jobs', 'wallet', 'activity', 'checkout', 'budgets'],
      'provider': ['earnings', 'supply'],
    };
    for (final page in destinations.entries) {
      for (final button in page.value) {
        await tap(tester, 'open-first-run-guide');
        await tap(tester, 'guide-path-${page.key}');
        await tap(tester, 'guide-$button');
        expect(tester.takeException(), isNull);
      }
    }
    expect(paths, GuideTarget.values);
  });
}
