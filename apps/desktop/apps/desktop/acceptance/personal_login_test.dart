import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_job_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tmp = Directory(Platform.environment['ORANGE_PAIR_WORK']!);
  late host.HostView session;
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_PAIR_LIBRARY']!,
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
  testWidgets('confirm job-only pairing, read one status and disconnect', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1100, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const channel = MethodChannel('orange_agent/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'openPersonalJobLogin');
      final launch = call.arguments as String;
      expect(launch.contains('oj1.'), isFalse);
      File('${tmp.path}/start.pending').writeAsStringSync(launch, flush: true);
      File('${tmp.path}/start.pending').renameSync('${tmp.path}/start');
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Future<void> wait(Finder finder) async {
      final deadline = DateTime.now().add(const Duration(seconds: 25));
      while (finder.evaluate().isEmpty) {
        if (DateTime.now().isAfter(deadline)) {
          fail('Timed out waiting for $finder');
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(finder, findsOneWidget);
    }

    Future<void> tap(String label) async {
      final findLabel = find.text(label);
      await tester.ensureVisible(findLabel);
      await tester.tap(findLabel);
      await tester.pump();
    }

    Finder field(String name) => find.byKey(ValueKey(name));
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
    await wait(field('job-ca'));
    await tester.pumpAndSettle();
    await tester.enterText(
      field('job-ca'),
      File('${tmp.path}/tls/ca.pem').readAsStringSync(),
    );
    await tester.pump();
    await tap('登录并配对桌面端');
    await wait(field('job-proof'));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(field('job-proof'), findsNothing);
    final input = File('${tmp.path}/input.json');
    await tester.runAsync(() async {
      final deadline = DateTime.now().add(const Duration(seconds: 80));
      while (!input.existsSync()) {
        if (DateTime.now().isAfter(deadline)) {
          fail('Local identity confirmation missing');
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    });
    final data = jsonDecode(input.readAsStringSync());
    input.deleteSync();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await wait(field('job-proof'));
    expect(
      find.byWidgetPredicate(
        (w) => w is SelectableText && w.data == '配对编号 ${data["grant"]}',
      ),
      findsOneWidget,
    );
    expect(find.text('查询原作业'), findsNothing);
    await tester.enterText(field('job-proof'), data['proof'] as String);
    await tester.pump();
    await tap('确认只读授权');
    await wait(find.text('已连接个人作业服务 · 只读授权'));
    expect(field('job-grant'), findsNothing);
    await tester.enterText(field('job-id'), data['job'] as String);
    await tester.pump();
    await tap('查询原作业');
    await wait(find.text('执行 排队中 · 结算 待结算'));
    await tap('断开授权');
    await wait(find.text('本机配对已断开。'));
    expect(find.textContaining('排队中'), findsNothing);
    expect(
      tester.widget<TextField>(field('job-grant')).controller!.text,
      isEmpty,
    );
    expect(tester.widget<TextField>(field('job-id')).controller!.text, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
