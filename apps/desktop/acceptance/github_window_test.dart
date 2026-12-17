// A real Flutter interaction using the release Rust bridge and the locked
// local model process. The test profile has no managed app bundle.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/github_reader.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class _Local extends ChatGateway {
  _Local(super.handle, this.connection);
  final ModelConnectionView connection;
  @override
  Future<ModelConnectionView> localModel() async => connection;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Local gateway;
  setUpAll(() async {
    expect(Platform.environment['ORANGE_GITHUB_PUBLIC_TEST'], 'yes');
    final profile = Platform.environment['ORANGE_GITHUB_PROFILE']!;
    expect(profile, matches(RegExp(r'^/private/tmp/oa-gh-[a-z0-9_]+/client$')));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_GITHUB_BRIDGE']!,
      ),
    );
    final h = await initializeHost(applicationDataDirectory: profile);
    final model = await connectLocalModel(
      handle: h.handle,
      selectedDirectory: '$profile/service',
    );
    gateway = _Local(h.handle, model);
  });
  tearDownAll(() async {
    await closeHost(handle: gateway.handle);
    RustLib.dispose();
  });
  testWidgets(
    'public repository to local summary with deliberate confirmation',
    (t) async {
      t.view.physicalSize = const Size(1120, 1120);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      Finder key(String name) => find.byKey(ValueKey('github-$name'));
      Future<void> tap(Finder control) async {
        await t.ensureVisible(control);
        await t.pumpAndSettle();
        await t.tap(control);
        await t.pump();
        final end = DateTime.now().add(const Duration(seconds: 90));
        while (find.byType(LinearProgressIndicator).evaluate().isNotEmpty) {
          if (DateTime.now().isAfter(end)) fail('GitHub UI timeout');
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await t.pump(const Duration(milliseconds: 50));
        }
        await t.pumpAndSettle();
        if (key('note').evaluate().isNotEmpty) {
          fail(t.widget<Text>(key('note')).data!);
        }
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: GithubReader(gateway: gateway)),
        ),
      );
      await t.enterText(key('repos'), 'octocat/Hello-World');
      await tap(key('review'));
      expect(key('confirm'), findsOneWidget);
      expect(key('token'), findsNothing);
      await tap(key('confirm'));
      await tap(find.text('读取文本文件'));
      await t.enterText(key('target'), 'README');
      await tap(key('review'));
      expect(find.text('版本 HEAD'), findsOneWidget);
      expect(key('show-excerpt'), findsNothing);
      await tap(key('confirm'));
      expect(find.textContaining('Hello World'), findsOneWidget);
      expect(key('summarize'), findsNothing);
      await tap(key('show-excerpt'));
      await tap(key('summarize'));
      expect(find.textContaining('本机摘要 · 请对照原文核实'), findsOneWidget);
      expect(
        t.widget<SelectableText>(key('summary')).data!.toLowerCase(),
        contains('hello'),
      );
      await tap(key('discard'));
      expect(find.textContaining('Hello'), findsNothing);
      expect(key('summary'), findsNothing);
      expect(key('show-excerpt'), findsNothing);
      expect(t.widget<TextField>(key('repos')).controller!.text, isEmpty);
      debugPrint(
        'PUBLIC_WINDOW repo=true file=true approvedSummary=true cleared=true',
      );
    },
  );
}
