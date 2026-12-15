import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/goal_journal.dart';
import 'package:orange_desktop/mission_driver.dart';
import 'package:orange_desktop/text_goal_panel.dart';
import 'package:orange_desktop/src/rust/api/collaboration.dart';

void registerMissionUi(String Function() session) {
  testWidgets(
    'inspect a joined answer and build an unapproved graph in the real personal UI',
    (t) async {
      final handle = session();
      final driver = MissionDriver(handle)..start();
      addTearDown(driver.dispose);
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(510, 670);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      Future<void> wait(bool Function() check) async {
        final end = DateTime.now().add(const Duration(seconds: 20));
        while (!check()) {
          if (DateTime.now().isAfter(end)) {
            fail('missing expected mission state');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await t.pump(const Duration(milliseconds: 55));
        }
      }

      Future<void> tap(Finder f) async {
        await wait(() => f.evaluate().isNotEmpty);
        FocusManager.instance.primaryFocus?.unfocus();
        await t.pumpAndSettle();
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump();
      }

      final preview = Platform.environment['ORANGE_STUDIO_PREVIEW'];
      final shot = GlobalKey();
      if (preview != null) {
        await t.runAsync(() async {
          final font = FontLoader('Roboto')
            ..addFont(
              File('/System/Library/Fonts/STHeiti Light.ttc')
                  .readAsBytes()
                  .then((b) => ByteData.view(b.buffer)),
            );
          await font.load();
          final icons = FontLoader('MaterialIcons')
            ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
          await icons.load();
        });
      }
      Finder field(String id) => find.byKey(ValueKey('mission-$id'));
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: RepaintBoundary(
                key: shot,
                child: TextGoalPanel(
                  gateway: ChatGateway(handle),
                  journal: GoalJournal(handle),
                  missions: driver,
                ),
              ),
            ),
          ),
        ),
      );
      await tap(find.byKey(const ValueKey('open-missions')));
      await tap(find.text('Prepare a short verification ticket.'));
      await wait(() => find.text('验收最终产出').evaluate().isNotEmpty);
      expect(find.textContaining('已用或预留'), findsOneWidget);
      expect(find.textContaining('完整保留 source'), findsNWidgets(2));
      expect(
        t.widget<SelectableText>(field('output-3')).data,
        contains('Orange'),
      );
      if (preview != null) {
        t.view.physicalSize = const Size(765, 1450);
        await t.pumpAndSettle();
        final surface =
            shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await t.runAsync(() async {
          final image = await surface.toImage(pixelRatio: 1);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$preview/mission.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
        t.view.physicalSize = const Size(510, 670);
        await t.pumpAndSettle();
      }
      await tap(find.text('全部协作目标'));
      await tap(find.text('新建协作目标'));
      await t.enterText(field('objective'), 'A private test project');
      await t.enterText(field('must-3'), 'demo');
      await tap(find.text('保存并核对计划'));
      await wait(() => find.text('批准计划，手动逐步执行').evaluate().isNotEmpty);
      final rows = await t.runAsync(() => listMissions(handle: handle));
      final row = rows!.singleWhere((s) => s.state == 'draft');
      expect(row.completed, 0);
      expect(row.total, 4);
      await tap(find.text('批准计划，手动逐步执行'));
      await tap(find.text('暂停目标'));
      await wait(() => find.text('继续目标').evaluate().isNotEmpty);
      expect(
        (await t.runAsync(() => loadMission(handle: handle, id: row.id)))!
            .spent,
        0,
      );
      await tap(find.text('取消目标'));
      await tap(find.text('确认取消目标'));
      await wait(() => find.textContaining('已取消 ·').evaluate().isNotEmpty);
      await tap(find.text('删除协作目标'));
      await tap(find.text('确认删除协作目标'));
      await wait(() => driver.rows.length == 1);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      expect(driver.rows, isEmpty);
      expect(find.text('A private test project'), findsNothing);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpWidget(const SizedBox());
      debugPrint(
        'MISSION_UI review=true independentConsent=true pause=true cancelled=true cleared=true',
      );
    },
  );
}
