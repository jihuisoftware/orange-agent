import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/assistant_desk.dart';
import 'package:orange_desktop/assistant_model.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class _Planner extends AssistantModel {
  _Planner(String handle)
    : super(ChatGateway(handle), localId: 'fixture', title: 'test');
  final calls = <String>[];
  @override
  Future<String> ask(
    String question, {
    required bool Function() live,
    required Future<void> Function() check,
  }) async {
    await check();
    if (!live()) throw StateError('stale');
    calls.add(question);
    return calls.length == 1
        ? '{"steps":[{"tool":"database"},{"tool":"sales"}]}'
        : '有一条会话 [1]';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'plan uses only the request and grounded answers revalidate project records',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1100, 920);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      final temp = (await t.runAsync(
        () => Directory.systemTemp.createTemp('oa-desk-'),
      ))!;
      const question = '统计当前项目的会话数并汇总月度销售';
      final data = (await t.runAsync(() async {
        await RustLib.init(
          externalLibrary: ExternalLibrary.open(
            Platform.environment['ORANGE_GOAL_BRIDGE']!,
          ),
        );
        final h = (await initializeHost(
          applicationDataDirectory: '${temp.path}/p',
        )).handle;
        final s = await checkpointStudioEditor(
          handle: h,
          projectId: 'personal',
          draft: question,
          preferences: const StudioPreferences(
            localProfile: 'current',
            protocol: 'chat_completions',
            outputLimit: 0,
            recentDevice: false,
          ),
        );
        final p = (await studioProjects(handle: h)).single;
        return (
          h,
          StudioToolScope(
            projectId: p.id,
            projectRevision: p.revision,
            sessionId: s.head.id,
            sessionRevision: s.head.revision,
          ),
          s,
        );
      }))!;
      addTearDown(() async {
        await closeHost(handle: data.$1);
        RustLib.dispose();
        await temp.delete(recursive: true);
      });
      final model = _Planner(data.$1);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AssistantDesk(
              model: model,
              scope: data.$2,
              goal: question,
              current: () => true,
              hasFolder: false,
              desktop: true,
              code: false,
            ),
          ),
        ),
      );
      Future<void> wait(Finder f) async {
        for (int n = 0; n < 180; n++) {
          if (f.evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty) {
            return;
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await t.pump(const Duration(milliseconds: 60));
        }
        fail('missing $f');
      }

      await t.tap(find.byKey(const ValueKey('assistant-plan')));
      await t.pump();
      await wait(find.byType(CheckboxListTile));
      expect(find.text('汇总销售数据并生成报告'), findsOneWidget);
      expect(model.calls.single, contains(question));
      expect(model.calls.single, isNot(contains('可用会话')));
      await t.tap(find.byType(CheckboxListTile));
      await t.pumpAndSettle();
      final ask = find.text('引用 1 条资料回答');
      await t.ensureVisible(ask);
      await t.tap(ask);
      await t.pump();
      await wait(find.textContaining('有一条会话', findRichText: true));
      expect(model.calls.last, contains('可用会话 1 个'));
      expect(validCitations('invalid [2]', 1), isFalse);
      await t.runAsync(
        () => changeStudioSession(
          handle: data.$1,
          id: data.$3.head.id,
          revision: data.$3.head.revision,
          action: 'archive',
          value: '',
        ),
      );
      await t.tap(ask);
      await t.pump();
      await wait(find.textContaining('来源已改变'));
      expect(model.calls.length, 2);
      expect(find.byType(CheckboxListTile), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
