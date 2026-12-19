import 'dart:convert';
import 'dart:io';

import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';

import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart' as node;
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final folder = Platform.environment['ORANGE_OWNED_FIXTURE']!;
  final offer = File('$folder/pair.json').readAsStringSync();
  final wire = jsonDecode(offer) as Map<String, dynamic>;
  late host.HostView session;
  setUpAll(() async {
    expect(folder, matches(RegExp(r'^/private/tmp/oa-own-[a-zA-Z0-9_-]+$')));
    expect(wire['endpoint'], startsWith('https://127.0.0.1:'));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_OWNED_BRIDGE']!,
      ),
    );
    session = await host.initializeHost(
      applicationDataDirectory: '$folder/client',
    );
  });
  tearDownAll(() async {
    await host.closeHost(handle: session.handle);
    RustLib.dispose();
  });
  testWidgets(
    'device turn survives focus changes and commits only after receipt',
    (t) async {
      t.view.physicalSize = const Size(1200, 850);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      Future<T> native<T>(Future<T> Function() f) async {
        final result = await t.runAsync(f);
        if (result == null) throw StateError('Native test operation failed');
        return result;
      }

      final handle = session.handle;
      final pairing = await native(
        () => node.reviewOwnedModelPair(handle: handle, offerJson: offer),
      );
      await t.runAsync(
        () => node.confirmOwnedAction(
          handle: handle,
          reviewId: pairing.reviewId,
          digest: pairing.digest,
        ),
      );
      final peer = pairing.peer;
      final capacity = await native(
        () => node.inspectOwnedReadiness(handle: handle, peer: peer),
      );
      debugPrint('STUDIO_PREFLIGHT ${capacity.state}');
      expect(capacity.state, 'idle');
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
      Finder key(String name) => find.byKey(ValueKey(name));
      Future<void> wait(String name, bool Function() ready) async {
        final watch = Stopwatch()..start();
        while (!ready()) {
          if (watch.elapsed.inSeconds > 70) {
            fail('Timeout $name: ${state.currentState?.c.notice}');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await t.pump(const Duration(milliseconds: 35));
        }
      }

      Future<void> click(String name) async {
        final target = key(name);
        await wait(name, () => target.evaluate().isNotEmpty);
        await t.ensureVisible(target);
        await t.pump(const Duration(milliseconds: 300));
        await t.tap(target);
        await t.pump();
        await t.pump(const Duration(milliseconds: 300));
      }

      final c = state.currentState!.c;
      await wait('init', () => !c.busy && c.project != null);
      const prompt =
          'Write a short numbered list of ten fruits, including apple.';
      await t.enterText(key('studio-input'), prompt);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(t.widget<TextField>(key('studio-input')).controller!.text, prompt);
      expect(find.text('重新显示项目与会话'), findsNothing);
      await click('studio-model');
      await click('studio-device-$peer');
      expect(state.currentState!.remote?.peer, peer);
      await click('studio-send');
      await wait(
        'consent',
        () => key('studio-approve-device').evaluate().isNotEmpty,
      );
      expect(
        await native(() => node.listOwnedTasks(handle: handle, peer: peer)),
        isEmpty,
      );
      await click('studio-approve-device');
      await wait('started', () => c.sending || !c.busy);
      expect(c.sending, isTrue, reason: c.notice);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      var preview = '';
      await wait('answer', () {
        if (c.preview.isNotEmpty) preview = c.preview;
        return !c.busy;
      });
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(c.notice, isNull);
      final saved = await native(
        () => openStudioSession(handle: handle, id: c.room!.head.id),
      );
      expect(saved.turns.single.question, prompt);
      expect(saved.turns.single.answer, isNotEmpty);
      expect(saved.turns.single.answer.startsWith(preview), isTrue);
      expect(saved.turns.single.usage!.selection.ordinals, isEmpty);
      expect(saved.pendingPeer, isNull);
      final tasks = await native(
        () => node.listOwnedTasks(handle: handle, peer: peer),
      );
      expect(tasks.single.phase, 'completed');
      await t.enterText(key('studio-input'), 'second question');
      await click('studio-send');
      await wait(
        'second consent',
        () => key('studio-approve-device').evaluate().isNotEmpty,
      );
      final full = t.widgetList<SelectableText>(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(SelectableText),
        ),
      );
      expect(full.single.data, 'second question');
      await t.pump(const Duration(milliseconds: 350));
      await t.tap(find.widgetWithText(TextButton, '取消'));
      await wait('decline', () => !c.busy);
      expect(
        t.widget<TextField>(key('studio-input')).controller!.text,
        'second question',
      );
      expect(
        (await native(() => node.listOwnedTasks(handle: handle, peer: peer)))
            .length,
        1,
      );
      await native(
        () => node.forgetOwnedTask(
          handle: handle,
          peer: peer,
          id: tasks.single.id,
        ),
      );
      await t.runAsync(
        () => node.revokeOwnedDevice(handle: handle, peer: peer),
      );
      debugPrint(
        'STUDIO_DEVICE persisted=true inactive=true approved=1 draft=true preview=${preview.length}',
      );
    },
  );
}
