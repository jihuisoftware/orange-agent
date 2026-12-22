import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_job_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory(Platform.environment['ORANGE_JOB_FIXTURE']!);
  final file = File('${tmp.path}/input.json');
  final input = jsonDecode(file.readAsStringSync());
  file.deleteSync();
  final job = input['job'] as String;
  late host.HostView session;
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_JOB_BRIDGE']!,
      ),
    );
    session = await host.initializeHost(
      applicationDataDirectory: '${tmp.path}/host',
    );
  });
  tearDownAll(() async {
    await host.closeHost(handle: session.handle);
    RustLib.dispose();
  });
  testWidgets(
    'authorized restore, local forget, explicit lookup and live revocation',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 1500);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      Future<void> visible(Finder finder) async {
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        while (finder.evaluate().isEmpty) {
          if (DateTime.now().isAfter(deadline)) {
            final labels = tester
                .widgetList<Text>(find.byType(Text))
                .map((v) => v.data)
                .whereType<String>()
                .where((s) => s.contains('。'))
                .toList();
            fail('Timed out waiting for $finder. Notices: $labels');
          }
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        expect(finder, findsOneWidget);
      }

      Future<void> tap(String text) async {
        await tester.ensureVisible(find.text(text));
        await tester.tap(find.text(text));
        await tester.pump();
      }

      Finder field(String key) => find.byKey(ValueKey(key));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: PersonalJobPanel(handle: session.handle),
            ),
          ),
        ),
      );
      await tap('恢复个人远程作业');
      await visible(field('job-ca'));
      await tester.pumpAndSettle();
      await tester.enterText(
        field('job-ca'),
        File('${tmp.path}/tls/ca.pem').readAsStringSync(),
      );
      expect(
        tester.widget<TextField>(field('job-ca')).controller!.text,
        File('${tmp.path}/tls/ca.pem').readAsStringSync(),
      );
      await tester.enterText(field('job-grant'), input['credential'] as String);
      await tester.pump();
      await tap('查询原作业');
      await visible(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == '作业编号 $job',
        ),
      );
      expect(find.text('执行 运行中 · 结算 待结算'), findsOneWidget);
      await tap('忘记本机作业记录');
      await visible(find.text('已清除本机记录，远程作业未改变。'));
      await tap('查询原作业');
      await visible(find.textContaining('此账户没有本机记录'));
      await tester.enterText(field('job-id'), job);
      await tester.pump();
      await tap('查询原作业');
      await visible(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == '作业编号 $job',
        ),
      );
      File('${tmp.path}/visible').writeAsStringSync('ready');
      await tester.runAsync(() async {
        final end = DateTime.now().add(const Duration(seconds: 15));
        while (!File('${tmp.path}/withdrawn').existsSync()) {
          if (DateTime.now().isAfter(end)) fail('Unconfirmed grant withdrawal');
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      });
      await tester.pump(const Duration(seconds: 6));
      await visible(find.textContaining('作业授权已失效'));
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == '作业编号 $job',
        ),
        findsNothing,
      );
      expect(find.textContaining('预留 '), findsNothing);
      expect(
        tester.widget<TextField>(field('job-grant')).controller!.text,
        isEmpty,
      );
      expect(
        tester.widget<TextField>(field('job-id')).controller!.text,
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
