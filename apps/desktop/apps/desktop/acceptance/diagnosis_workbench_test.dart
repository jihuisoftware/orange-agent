// A disposable, paired project only. No model, saved user directory or edit grant.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/main.dart' show OrangeDesktopApp;
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/studio_tools.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory home, repo;
  late HostView host;
  late Process runner;
  final pairing = Completer<String>();
  late String code;
  final stderr = <String>[];
  const files = {
    'pyproject.toml': '[project]\nname="order"\nversion="1.0.0"\n',
    'src/discount.py':
        'def total(price, discount):\n    return price + discount\n',
    'src/cap.py': 'def cap(value):\n    return max(value, 100)\n',
    'tests/test_order.py': '''import unittest
from discount import total
from cap import cap
class Price(unittest.TestCase):
    def test_total(self): self.assertEqual(total(20, 3), 17)
    def test_cap(self): self.assertEqual(cap(20), 20)
    def test_limit(self): self.assertEqual(cap(100), 100)
''',
  };
  setUpAll(() async {
    home = await Directory('/private/tmp').createTemp('oa-diagnose-');
    repo = await Directory('${home.path}/order').create();
    for (final e in files.entries) {
      final file = File('${repo.path}/${e.key}');
      await file.parent.create(recursive: true);
      await file.writeAsString(e.value);
    }
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['OA_DESK_BRIDGE']!,
      ),
    );
    host = await initializeHost(
      applicationDataDirectory: '${home.path}/profile',
    );
    runner = await Process.start(
      Platform.environment['OA_PROJECT_RUNNER']!,
      ['desk', repo.path],
      workingDirectory: home.path,
      includeParentEnvironment: false,
      environment: {
        'HOME': (await Directory('${home.path}/helper').create()).path,
        'PATH': '/usr/bin:/bin',
        'ORANGE_PYTHON': Platform.environment['ORANGE_PYTHON']!,
      },
    );
    runner.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          if (line.startsWith('OA1-') && !pairing.isCompleted) {
            pairing.complete(line);
          }
        });
    runner.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(stderr.add);
    await runner.stdin.close();
    code = await pairing.future.timeout(const Duration(seconds: 15));
  });
  tearDownAll(() async {
    runner.kill();
    await runner.exitCode.timeout(const Duration(seconds: 6));
    await closeHost(handle: host.handle);
    RustLib.dispose();
    await home.delete(recursive: true);
  });
  testWidgets(
    'chat → local diagnosis → one improvement → reviewed two-file patch',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1360, 1080);
      const channel = MethodChannel('orange_agent/platform');
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'chooseWorkspace') {
          return {'selectionId': 'order', 'path': repo.path};
        }
        if (call.method == 'releaseWorkspaceSelection') return null;
        throw MissingPluginException(call.method);
      });
      Finder key(String id) => find.byKey(ValueKey(id));
      Future<void> wait(Finder target) async {
        final watch = Stopwatch()..start();
        while (target.evaluate().isEmpty) {
          if (watch.elapsed > const Duration(seconds: 30)) {
            fail(
              'Missing $target: ${t.widgetList<Text>(key("desk-notice")).firstOrNull?.data}',
            );
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await t.pump(const Duration(milliseconds: 50));
        }
      }

      Future<void> tap(String id) async {
        final control = key(id);
        await wait(control);
        await t.ensureVisible(control);
        await t.pump(const Duration(milliseconds: 400));
        await t.tap(control.hitTestable());
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
      }

      try {
        await t.pumpWidget(
          OrangeDesktopApp(
            connect: () async => host,
            modelServiceDirectory: () async => '${home.path}/offline',
          ),
        );
        await wait(key('studio-folder'));
        final studio = t.state<StudioPanelState>(find.byType(StudioPanel));
        await wait(
          find.byWidgetPredicate(
            (w) =>
                w is StudioPanel && !studio.c.busy && studio.c.project != null,
          ),
        );
        await tap('studio-folder');
        await wait(
          find.byWidgetPredicate(
            (w) =>
                w is StudioPanel &&
                !studio.c.busy &&
                studio.c.project?.workspaceId != null,
          ),
        );
        const text = '检查这个项目为什么测试失败，修好后告诉我改了什么';
        await t.enterText(key('studio-input'), text);
        await t.pump();
        await tap('studio-add');
        await tap('studio-preview-task');
        await wait(key('task-to-project'));
        expect(find.textContaining('24 次候选试验'), findsOneWidget);
        expect(studio.c.room!.draft, text);
        final scope = toolScope(studio.c.project!, studio.c.room!.head);
        Future<List<StudioDelivery>> deliveries() =>
            studioDeliveries(handle: host.handle, scope: scope);
        expect(await t.runAsync(deliveries), isEmpty);
        await tap('task-to-project');
        await wait(key('desk-key'));
        await t.enterText(key('desk-key'), code);
        await tap('desk-pair');
        await wait(key('desk-diagnosis'));
        expect(await t.runAsync(deliveries), isEmpty);
        await tap('diagnose-project');
        await wait(find.text('复测通过 · 等待逐文件核对'));
        expect(key('desk-confirm'), findsNothing);
        expect(
          stderr.where((s) => s.startsWith('diagnosis revision=1')),
          hasLength(1),
        );
        final row = (await t.runAsync(deliveries))!.single;
        expect(row.state, 'proposed');
        expect(find.textContaining(row.id.split('-').first), findsWidgets);
        expect(studio.c.room!.draft, text);
        expect(studio.c.room!.turns, isEmpty);
        for (final e in files.entries) {
          expect(File('${repo.path}/${e.key}').readAsStringSync(), e.value);
        }
        debugPrint(
          'DIAGNOSIS_CHAT inputs=1 original=1/3 revised=3/3 revisions=1 files=2 writes=0 model=0',
        );
      } finally {
        await t.pumpWidget(const SizedBox());
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        );
        t.view.resetDevicePixelRatio();
        t.view.resetPhysicalSize();
      }
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
