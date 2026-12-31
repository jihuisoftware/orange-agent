import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/studio_context.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'profile default binds new editor, survives reopen and never auto-reads token',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 960);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      final temp = (await t.runAsync(
        () => Directory.systemTemp.createTemp('oa-provider-'),
      ))!;
      final handle = (await t.runAsync(() async {
        await RustLib.init(
          externalLibrary: ExternalLibrary.open(
            Platform.environment['ORANGE_GOAL_BRIDGE']!,
          ),
        );
        return (await host.initializeHost(
          applicationDataDirectory: '${temp.path}/profile',
        )).handle;
      }))!;
      const channel = MethodChannel('orange_agent/platform');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() async {
        messenger.setMockMethodCallHandler(channel, null);
        await host.closeHost(handle: handle);
        RustLib.dispose();
        await temp.delete(recursive: true);
      });
      const id = '89a30981-9cbd-4311-9334-d33386b4da48';
      final route = 'a' * 64;
      final tag = 'https:$id:$route';
      final scopes = <String>{};
      final ops = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'personalExternalProviders') return null;
        final args = call.arguments as Map;
        scopes.add(args['scope'] as String);
        ops.add(args['op'] as String);
        return {
          'revision': 'rev',
          'preferred': tag,
          'providers': [
            {
              'name': 'Moyu',
              'origin': 'https://www.moyu.cn',
              'protocol': 'chat_completions',
              'id': 'c8efc336-d725-40ac-8833-b2dea2c71fe7',
              'protected': true,
              'limit': 512,
              'models': {
                'b' * 64: 'DeepSeek-V4.1-Flash-1017',
                'c' * 64: 'DeepSeek-V4.1-flash',
              },
            },
            {
              'name': 'Sample',
              'origin': 'https://api.example.org',
              'protocol': 'chat_completions',
              'id': id,
              'protected': true,
              'limit': 256,
              'models': {route: 'text'},
            },
          ],
        };
      });
      final state = GlobalKey<StudioPanelState>();
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StudioPanel(
              key: state,
              gateway: ChatGateway(handle),
              workspaces: const [],
              modelReady: false,
            ),
          ),
        ),
      );
      final panel = state.currentState!;
      Future<void> wait(bool Function() ok) async {
        final watch = Stopwatch()..start();
        while (!ok()) {
          if (watch.elapsed.inSeconds > 7) {
            fail('editor timeout: ${panel.c.notice}');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await t.pump(const Duration(milliseconds: 50));
        }
      }

      await wait(
        () =>
            panel.external?.id == tag &&
            panel.c.project != null &&
            !panel.c.busy,
      );
      final moyu = panel.providers!.models
          .where((m) => m.provider.name == 'Moyu')
          .toList();
      expect(
        moyu.map(
          (m) => (TurnChoices()..externalLimit = m.maxOutput).limitFor('hello'),
        ),
        [393216, 393216],
      );
      expect(moyu.map((m) => m.maxOutput), [393216, 393216]);
      expect(panel.canSend, isTrue);
      void quietComposer() {
        expect(find.textContaining('https://api.example.org'), findsNothing);
        expect(find.textContaining('tokens'), findsNothing);
        expect(find.textContaining('草稿已保存'), findsNothing);
        expect(find.textContaining('正在保存'), findsNothing);
        expect(find.textContaining('预览任务'), findsNothing);
        expect(find.textContaining('未发送，草稿已保留'), findsNothing);
        expect(find.byKey(const ValueKey('studio-context')), findsOneWidget);
      }

      quietComposer();
      await t.tap(find.byKey(const ValueKey('studio-context')));
      await t.pumpAndSettle();
      expect(find.text('https://api.example.org'), findsOneWidget);
      expect(find.textContaining('本轮最多 256 tokens'), findsOneWidget);
      await t.tap(find.text('返回对话'));
      await t.pumpAndSettle();
      quietComposer();
      await t.tap(find.byKey(const ValueKey('studio-new')));
      await wait(
        () => panel.c.room?.preferences?.localProfile == tag && !panel.c.busy,
      );
      final first = panel.c.room!.head.id;
      expect(panel.c.room!.preferences!.outputLimit, 256);
      expect(panel.c.room!.preferences!.recentDevice, isTrue);
      final field = find.byKey(const ValueKey('studio-input'));
      final y = t.getTopLeft(field).dy;
      await t.enterText(field, '你好');
      await t.pump();
      quietComposer();
      await wait(() => panel.c.room?.draft == '你好' && !panel.c.busy);
      quietComposer();
      expect(t.getTopLeft(field).dy, y);
      final longDraft = '提取报告第 2 节的关键数据🟠' * 300;
      await t.enterText(field, longDraft);
      await t.pump();
      await wait(() => panel.c.room?.draft == longDraft && !panel.c.busy);
      expect(panel.canSend, isTrue);
      expect(panel.c.notice, isNull);
      expect(t.widget<TextField>(field).focusNode!.hasFocus, isTrue);
      await t.enterText(
        find.byKey(const ValueKey('studio-input')),
        '[仅本机] test',
      );
      await t.pump();
      expect(panel.canSend, isFalse);
      await wait(() => panel.c.room?.draft == '[仅本机] test' && !panel.c.busy);
      await t.tap(find.byKey(const ValueKey('studio-new')));
      await wait(
        () =>
            panel.c.room?.head.id != first &&
            panel.c.room?.preferences?.localProfile == tag &&
            !panel.c.busy,
      );
      await t.runAsync(() => panel.open(first));
      await wait(() => panel.c.room?.head.id == first && !panel.c.busy);
      expect(panel.external?.id, tag);
      expect(panel.canSend, isFalse);
      expect(scopes.length, 1);
      expect(ops.toSet(), {'list'});
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump(const Duration(seconds: 1));
    },
  );
}
