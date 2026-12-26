import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/main.dart' show OrangeDesktopApp;
import 'package:orange_desktop/personal_navigation.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory home, repository;
  late HostView host;
  setUpAll(() async {
    home = await Directory('/private/tmp').createTemp('oa-workbench-app-');
    repository = await Directory('${home.path}/My Project').create();
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['OA_DESK_BRIDGE']!,
      ),
    );
    host = await initializeHost(
      applicationDataDirectory: '${home.path}/profile',
    );
  });

  tearDownAll(() async {
    await closeHost(handle: host.handle);
    RustLib.dispose();
    await home.delete(recursive: true);
  });
  testWidgets(
    'open a folder once, return to the same chat and preserve a draft',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1180, 760);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      var selections = 0;
      const channel = MethodChannel('orange_agent/platform');
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'chooseWorkspace') {
          return {
            'selectionId': 'selection-${++selections}',
            'path': repository.path,
          };
        }
        if (call.method == 'releaseWorkspaceSelection') return null;
        throw MissingPluginException(call.method);
      });
      Finder key(String id) => find.byKey(ValueKey(id));
      Future<void> wait(bool Function() test, String what) async {
        final end = DateTime.now().add(const Duration(seconds: 14));
        while (!test()) {
          if (DateTime.now().isAfter(end)) fail('Timed out: $what');
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 45)),
          );
          await t.pump(const Duration(milliseconds: 80));
        }
      }

      Future<void> tap(String id) async {
        final f = key(id);
        await wait(() => f.evaluate().isNotEmpty, id);
        await t.ensureVisible(f);
        await t.pump(const Duration(milliseconds: 360));
        await t.tap(f);
        await t.pump();
        await t.pump(const Duration(milliseconds: 350));
      }

      await t.pumpWidget(
        OrangeDesktopApp(
          connect: () async => host,
          modelServiceDirectory: () async => '${home.path}/offline',
        ),
      );
      await wait(
        () => key('studio-folder').evaluate().isNotEmpty,
        'initial workbench',
      );
      final studio = t.state<StudioPanelState>(find.byType(StudioPanel));
      await wait(
        () => !studio.c.busy && studio.c.project != null,
        'load personal projects',
      );
      expect(key('side-studio'), findsOneWidget);
      expect(key('side-workspace'), findsOneWidget);
      expect(key('side-devices'), findsOneWidget);
      expect(key('settings-menu'), findsOneWidget);
      expect(key('side-updates'), findsNothing);
      await tap('studio-folder');
      await wait(
        () => studio.c.project?.title == 'My Project' && !studio.c.busy,
        'linked directory',
      );
      final id = studio.c.projectId;
      expect(studio.c.project!.workspaceId, isNotNull);
      expect(selections, 1);
      await tap('studio-project-desk');
      await wait(
        () => key('desk-key').evaluate().isNotEmpty,
        'inline project desk',
      );
      expect(
        PersonalNavigation.current(t.element(key('desk-key'))),
        PersonalSection.studio,
      );
      expect(find.text(repository.path), findsOneWidget);
      await t.tap(find.text('返回会话'));
      await t.pumpAndSettle();
      await t.enterText(key('studio-input'), '这个草稿不要发出去');
      await t.pump(const Duration(milliseconds: 750));
      await wait(
        () => !studio.c.busy && studio.c.room?.draft == '这个草稿不要发出去',
        'saved draft',
      );
      await tap('studio-add');
      await tap('studio-extra-folder');
      await wait(
        () => selections == 2 && !studio.c.busy && studio.c.projectId == id,
        'reuse project',
      );
      final projects = (await t.runAsync(
        () => studioProjects(handle: host.handle),
      ))!;
      expect(
        projects.where((p) => p.workspaceId == studio.c.project?.workspaceId),
        hasLength(1),
      );
      expect(studio.c.room?.turns, isEmpty);
      expect(
        t.widget<TextField>(key('studio-input')).controller!.text,
        '这个草稿不要发出去',
      );
      await wait(
        () =>
            !studio.c.busy &&
            t.widget<TextButton>(key('studio-model')).onPressed != null,
        'model picker ready',
      );
      await tap('studio-project-desk');
      await wait(
        () => find.textContaining('已暂存单行需求 · 这个草稿不要发出去').evaluate().isNotEmpty,
        'original requirement staged',
      );
      expect(studio.c.room?.turns, isEmpty);
      await t.tap(find.text('返回会话'));
      await t.pumpAndSettle();
      await tap('studio-model');
      await wait(
        () => find.text('添加或管理设备').evaluate().isNotEmpty,
        'model choices',
      );
      expect(find.text('添加或管理设备'), findsOneWidget);
      await wait(
        () => key('studio-local-model').evaluate().isNotEmpty,
        'local model listing',
      );
      Navigator.of(t.element(key('studio-local-model'))).pop();
      await t.pumpAndSettle();
      await tap('studio-add');
      await tap('studio-extra-local-only');
      await t.pump(const Duration(milliseconds: 750));
      await wait(
        () => !studio.c.busy && studio.c.room?.draft == '[仅本机] 这个草稿不要发出去',
        'local marker saved with original draft',
      );
      expect(studio.c.room?.turns, isEmpty);
      await tap('studio-model');
      await wait(
        () => find.textContaining('只显示本机模型').evaluate().isNotEmpty,
        'local model selection only',
      );
      expect(key('studio-owned-scope'), findsNothing);
      expect(key('studio-public-models'), findsNothing);
      expect(find.text('外部 HTTPS 模型'), findsNothing);
      Navigator.of(t.element(find.textContaining('只显示本机模型'))).pop();
      await t.pumpAndSettle();
      for (final size in [
        const Size(850, 620),
        const Size(540, 540),
        const Size(360, 550),
      ]) {
        t.view.physicalSize = size;
        await t.pumpAndSettle();
        expect(key('studio-input'), findsOneWidget);
        expect(t.takeException(), isNull);
      }
      await t.pumpWidget(const SizedBox());
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 180)),
      );
    },
  );
}
