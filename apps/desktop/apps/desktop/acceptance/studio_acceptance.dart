import 'dart:io';

import 'studio_extras.dart';

import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';

import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/first_run_guide.dart';
import 'package:orange_desktop/main.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/studio_controller.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/studio_context.dart';

class _Dismissed implements GuidePreference {
  const _Dismissed();
  @override
  Future<bool> wasDismissed() async => true;
  @override
  Future<void> dismiss() async {}
}

void registerStudio(
  String stage,
  String root,
  HostView Function() host,
  ChatGateway Function() gateway,
) {
  final marker = File('$root/studio.json');
  if (stage == 'studio-create') {
    registerStudioExtras(root, host, gateway);
    test(
      'personal conversations and project drafts commit independently',
      () async {
        final h = host().handle;
        final c = StudioController(gateway());
        addTearDown(c.dispose);
        await c.refresh();
        expect(c.project!.id, 'personal');
        final code = 'ORANGE_${Random.secure().nextInt(100000)}';
        await c.compose(
          'Repeat this exact code and nothing else: $code',
          send: true,
        );
        expect(c.notice, isNull);
        expect(c.room!.turns.single.answer, contains(code));
        final first = c.room!.head;
        await c.change(first, 'rename', 'Orange 方案');
        await expectLater(
          changeStudioSession(
            handle: h,
            id: first.id,
            revision: first.revision,
            action: 'delete',
            value: '',
          ),
          throwsA(isA<BridgeError>()),
        );
        await c.change(c.room!.head, 'pin');
        expect(c.room!.head.pinned, isTrue);
        final workspace = Directory('$root/workspace')..createSync();
        final w = await authorizeWorkspace(
          handle: h,
          requestId: 'studio-first',
          selectedDirectory: workspace.path,
        );
        final scope = HostWorkspaceRef(
          workspaceId: w.workspaceId,
          permissionVersion: w.permissionVersion,
          sessionToken: w.sessionToken!,
        );
        await c.addProject('本机项目 A', scope);
        expect(c.project!.workspaceId, w.workspaceId);
        expect(c.sessions, isEmpty);
        await c.compose('private draft 876', send: false);
        expect(c.notice, isNull);
        expect(c.room!.draft, 'private draft 876');
        expect(c.room!.modelId, (await gateway().localModel()).modelId);
        marker.writeAsStringSync(
          jsonEncode({
            'code': code,
            'first': first.id,
            'linked': c.projectId,
            'draft': c.room!.head.id,
          }),
        );
        debugPrint('STUDIO_CREATE answer=true draft=true staleRefused=true');
      },
    );
    return;
  }
  if (stage == 'studio-resume') {
    test('restore, search, continue, fork, archive and revoke', () async {
      final h = host().handle;
      final saved = jsonDecode(marker.readAsStringSync());
      final c = StudioController(gateway());
      addTearDown(c.dispose);
      await c.refresh();
      final locked = c.projects.singleWhere((p) => p.id == saved['linked']);
      expect(locked.locked, isTrue);
      expect(locked.title, isNot('本机项目 A'));
      await expectLater(
        openStudioSession(handle: h, id: saved['draft']),
        throwsA(isA<BridgeError>()),
      );
      await c.search(saved['code']);
      expect(c.sessions.single.id, saved['first']);
      await c.open(saved['first']);
      expect(c.room!.head.pinned, isTrue);
      final original = c.room!.turns.single.usage!;
      expect(original.selection.ordinals, isEmpty);
      expect(original.selection.protocol, 'chat_completions');
      expect(original.outputTokens, greaterThan(0));
      final selected = TurnChoices()
        ..protocol = 'responses'
        ..outputLimit = 64
        ..manual = {1};
      final tooLarge = '橙' * 999;
      await c.compose(tooLarge, send: true, choices: selected);
      expect(c.notice, contains('超出预算'));
      expect(c.room!.head.unconfirmed, isFalse);
      expect(c.room!.turns, hasLength(1));
      await c.compose(
        'Repeat the exact code from the previous answer and nothing else.',
        send: true,
        choices: selected,
      );
      expect(c.room!.turns, hasLength(2));
      expect(c.room!.turns.last.answer, contains(saved['code']));
      final usage = c.room!.turns.last.usage!;
      expect(usage.selection.protocol, 'responses');
      expect(usage.selection.ordinals, [1]);
      expect(usage.selection.outputLimit, 64);
      expect(usage.outputTokens, inInclusiveRange(1, 64));
      await c.branch(1);
      final fork = c.room!.head;
      expect(fork.id, isNot(saved['first']));
      expect(c.room!.turns, hasLength(1));
      expect(c.room!.turns.single.usage!.inputTokens, original.inputTokens);
      await c.compose(
        'Reply with just 48921.',
        send: true,
        choices: TurnChoices()..manual = {},
      );
      final independent = c.room!.turns.last;
      expect(independent.usage!.selection.ordinals, isEmpty);
      expect(independent.answer, contains('48921'));
      expect(independent.answer, isNot(contains(saved['code'])));
      await c.change(c.room!.head, 'archive');
      await c.archiveFilter(true);
      expect(c.sessions.single.archived, isTrue);
      await c.change(c.sessions.single, 'restore');
      await c.archiveFilter(false);
      expect(c.sessions, hasLength(2));
      await c.open(saved['first']);
      expect(c.room!.turns, hasLength(2));
      final w = await authorizeWorkspace(
        handle: h,
        requestId: 'studio-restore',
        selectedDirectory: '$root/workspace',
      );
      await c.choose(saved['linked']);
      await c.search('876');
      expect(c.sessions.single.id, saved['draft']);
      await c.open(saved['draft']);
      expect(c.room!.draft, 'private draft 876');
      await revokeWorkspace(
        handle: h,
        workspaceId: w.workspaceId,
        expectedVersion: w.permissionVersion,
      );
      await expectLater(
        openStudioSession(handle: h, id: saved['draft']),
        throwsA(isA<BridgeError>()),
      );
      await authorizeWorkspace(
        handle: h,
        requestId: 'studio-after-revoke',
        selectedDirectory: '$root/workspace',
      );
      await expectLater(
        openStudioSession(handle: h, id: saved['draft']),
        throwsA(isA<BridgeError>()),
      );
      await c.choose('personal');
      await c.editProject(
        c.projects.singleWhere((p) => p.id == saved['linked']),
        'delete',
      );
      expect(c.projects, hasLength(1));
      debugPrint(
        'STUDIO_RESUME codeRecovered=true independentBranch=true revocation=true',
      );
    });
    return;
  }
  testWidgets(
    'responsive workbench, editable draft, focus continuity and project deletion',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1180, 720);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      Finder key(String name) => find.byKey(ValueKey('studio-$name'));
      Future<void> wait(Finder f) async {
        final end = DateTime.now().add(const Duration(seconds: 15));
        while (f.evaluate().isEmpty) {
          if (DateTime.now().isAfter(end)) fail('Missing $f');
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 35)),
          );
          await t.pump(const Duration(milliseconds: 40));
        }
      }

      Future<void> settle() async {
        final limit = DateTime.now().add(const Duration(seconds: 15));
        do {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 45)),
          );
          await t.pump(const Duration(milliseconds: 135));
          if (DateTime.now().isAfter(limit)) fail('Native work did not settle');
        } while (t.binding.hasScheduledFrame ||
            find.byType(LinearProgressIndicator).evaluate().isNotEmpty);
      }

      Future<void> tap(Finder f) async {
        await wait(f);
        await t.ensureVisible(f);
        await settle();
        await t.tap(f);
        await settle();
      }

      // The isolated socket model belongs to this fixture's gateway. The
      // normal application intentionally requires a managed local model.
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StudioPanel(gateway: gateway(), workspaces: const []),
          ),
        ),
      );
      await wait(find.text('Orange 方案'));
      await tap(find.text('Orange 方案').first);
      await wait(find.byTooltip('复制回答').first);
      await tap(key('context'));
      final beforeSummary = await t.runAsync(
        () => studioSessions(
          handle: host().handle,
          projectId: 'personal',
          query: '',
          archived: false,
        ),
      );
      expect(beforeSummary, isNotNull);
      await tap(find.byKey(const ValueKey('context-sources')));
      await wait(find.byKey(const ValueKey('source-pick-0')));
      await tap(find.byKey(const ValueKey('source-pick-0')));
      await t.enterText(
        find.byKey(const ValueKey('sources-question')),
        'Summarize the selected exchange in one short sentence.',
      );
      await t.pump();
      final askButton = find.byKey(const ValueKey('sources-ask'));
      expect(
        t.widget<FilledButton>(askButton).onPressed,
        isNotNull,
        reason: 'Local summary should be enabled',
      );
      await tap(askButton);
      final summaryLabel = find.text('根据所选资料生成，请对照原文核实');
      final issue = find.byKey(const ValueKey('sources-notice'));
      await wait(
        find.byWidgetPredicate(
          (w) =>
              w is Text &&
              (w.key == const ValueKey('sources-notice') ||
                  w.data == '根据所选资料生成，请对照原文核实'),
        ),
      );
      if (issue.evaluate().isNotEmpty) {
        fail('Unexpected summary status: ${t.widget<Text>(issue).data}');
      }
      expect(summaryLabel, findsOneWidget);
      expect(find.textContaining('未取得完整回答'), findsNothing);
      await tap(find.widgetWithText(TextButton, '打开来源会话').first);
      await settle();
      expect(find.byKey(const ValueKey('context-sources')), findsNothing);
      expect(
        await t.runAsync(
          () => studioSessions(
            handle: host().handle,
            projectId: 'personal',
            query: '',
            archived: false,
          ),
        ),
        beforeSummary,
      );
      debugPrint('SOURCES_SUMMARY local=true temporary=true linked=true');
      await t.pumpWidget(const SizedBox.shrink());
      await settle();

      final shot = GlobalKey();
      final preview = Platform.environment['ORANGE_STUDIO_PREVIEW'];
      if (preview != null) {
        await t.runAsync(() async {
          final font = FontLoader('Roboto')
            ..addFont(
              File('/System/Library/Fonts/STHeiti Light.ttc')
                  .readAsBytes()
                  .then((data) => ByteData.view(data.buffer)),
            );
          await font.load();
          final icons = FontLoader('MaterialIcons')
            ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
          await icons.load();
        });
      }
      Future<void> take(String file) async {
        if (preview == null) return;
        await settle();
        final surface =
            shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await t.runAsync(() async {
          final image = await surface.toImage(pixelRatio: 1);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$preview/$file.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }

      await t.pumpWidget(
        RepaintBoundary(
          key: shot,
          child: OrangeDesktopApp(
            connect: () async => host(),
            guidePreference: const _Dismissed(),
            modelServiceDirectory: () async => '$root/client/service',
          ),
        ),
      );
      await wait(find.text('Orange 方案'));
      final spec = File('pubspec.yaml').readAsStringSync();
      final version = RegExp(
        r'^version: (\d+\.\d+)\.',
        multiLine: true,
      ).firstMatch(spec)!.group(1);
      expect(find.text('$version  PREVIEW'), findsOneWidget);
      await take('light');
      await tap(find.text('Orange 方案').first);
      await wait(find.byTooltip('复制回答').first);
      await take('thread');
      await tap(key('context'));
      expect(find.textContaining('引用 2 / 8 轮'), findsOneWidget);
      await tap(find.text('不引用历史'));
      expect(find.textContaining('引用 0 / 8 轮'), findsOneWidget);
      await tap(key('pick-1'));
      expect(find.textContaining('引用 1 / 8 轮'), findsOneWidget);
      await take('context');
      await tap(find.text('返回对话'));
      expect(find.textContaining('引用 1 轮 · 本机会话'), findsNothing);
      await tap(key('context'));
      expect(find.textContaining('引用 1 / 8 轮'), findsOneWidget);
      await tap(find.text('返回对话'));
      await tap(key('activity'));
      expect(find.text('2 轮完整问答'), findsOneWidget);
      expect(key('input'), findsOneWidget);
      await tap(find.text('查看本机目标进度'));
      await wait(find.text('暂无待处理目标'));
      await take('activity');
      await tap(find.byTooltip('收起任务进度'));
      await tap(find.byTooltip('编辑问题并另开会话').last);
      await settle();
      expect(
        t.widget<TextField>(key('input')).controller!.text,
        contains('previous answer'),
      );
      expect(find.byTooltip('复制回答'), findsOneWidget);
      await t.enterText(key('input'), '');
      await t.pump();
      await tap(key('add-project'));
      await wait(key('name'));
      await t.enterText(key('name'), '设计手册');
      await tap(key('name-ok'));
      await wait(find.text('设计手册'));
      await settle();
      await t.enterText(key('input'), '示例草稿');
      await t.pump();
      await t.pump(const Duration(milliseconds: 750));
      await settle();
      final editor = t.state<StudioPanelState>(find.byType(StudioPanel));
      expect(editor.c.room?.draft, '示例草稿');
      expect(find.text('草稿已保存在本机'), findsNothing);
      expect(t.widget<TextField>(key('input')).controller!.text, '示例草稿');
      await tap(key('more'));
      await tap(find.text('重命名会话'));
      await t.enterText(key('name'), '设计备忘');
      await tap(key('name-ok'));
      await wait(find.text('设计备忘'));
      await settle();
      await tap(key('new'));
      await wait(find.text('新会话'));
      await settle();
      await t.enterText(key('search'), '示例草稿');
      await t.pump(const Duration(milliseconds: 250));
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await t.pump();
      await tap(find.text('设计备忘').first);
      await wait(key('input'));
      expect(t.widget<TextField>(key('input')).controller!.text, '示例草稿');
      expect(t.widget<TextField>(key('search')).controller!.text, '示例草稿');
      await settle();
      for (final width in [800.0, 490.0, 1200.0]) {
        t.view.physicalSize = Size(width, 600);
        await settle();
        expect(t.widget<TextField>(key('input')).controller!.text, '示例草稿');
      }
      t.view.physicalSize = const Size(490, 600);
      await settle();
      await tap(key('activity'));
      expect(find.text('当前会话'), findsOneWidget);
      expect(key('input'), findsNothing);
      await tap(find.byTooltip('收起任务进度'));
      expect(t.widget<TextField>(key('input')).controller!.text, '示例草稿');
      t.view.physicalSize = const Size(1200, 600);
      await settle();
      await tap(find.byTooltip('外观'));
      await tap(find.text('深色'));
      await settle();
      expect(Theme.of(t.element(key('input'))).brightness, Brightness.dark);
      await take('dark');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await settle();
      expect(t.widget<TextField>(key('input')).controller!.text, '示例草稿');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(t.widget<TextField>(key('input')).controller!.text, '示例草稿');
      expect(find.text('重新显示项目与会话'), findsNothing);
      await wait(find.text('设计备忘'));
      await tap(find.byTooltip('管理项目'));
      await tap(find.text('删除项目'));
      await tap(find.widgetWithText(FilledButton, '删除项目'));
      await wait(find.text('Orange 方案'));
      await settle();
      expect(find.text('设计备忘'), findsNothing);
      await t.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyF);
      await t.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await settle();
      expect(t.widget<TextField>(key('search')).focusNode!.hasFocus, isTrue);
      await t.pumpWidget(const SizedBox());
      debugPrint(
        'STUDIO_UI sizes=3 draft=true focusKept=true dark=true search=true',
      );
    },
  );
}
