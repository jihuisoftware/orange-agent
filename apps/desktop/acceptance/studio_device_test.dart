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
  testWidgets('device turn survives focus changes and commits only after receipt', (
    t,
  ) async {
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
    final digest =
        Platform.environment['ORANGE_TEST_MODEL'] ?? pairing.modelSha256;
    await click('studio-device-$peer-$digest');
    expect(state.currentState!.remote?.peer, peer);
    expect(state.currentState!.remote?.modelSha256, digest);
    expect(
      await native(() => node.listOwnedTasks(handle: handle, peer: peer)),
      isEmpty,
    );
    await click('studio-send');
    expect(find.byType(AlertDialog), findsNothing);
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
    expect(saved.turns.single.usage!.selection.protocol, 'owned:$peer:$digest');
    expect(
      state.currentState!.choices
          .plan(saved.turns, 'second question')
          .selection
          .ordinals,
      isEmpty,
    );
    expect(
      (await native(() => node.listOwnedTasks(handle: handle, peer: peer)))
          .length,
      1,
    );
    await t.pump(const Duration(milliseconds: 800));
    await wait(
      'editor saved',
      () => !c.busy && c.room?.draft == 'second question',
    );
    expect(c.room!.preferences!.device!.modelSha256, digest);
    await click('studio-context');
    await click('studio-same-device-context');
    await t.pump(const Duration(milliseconds: 800));
    await wait(
      'context saved',
      () => !c.busy && c.room?.preferences?.recentDevice == true,
    );
    await t.tap(find.text('返回对话'));
    await t.pump();
    await click('studio-new');
    await wait(
      'new session',
      () => !c.busy && c.room?.head.id != saved.head.id,
    );
    expect(state.currentState!.remote, isNull);
    expect(state.currentState!.choices.recentDevice, isFalse);
    await click('studio-row-${saved.head.id}');
    await wait('restore', () => !c.busy && c.room?.head.id == saved.head.id);
    expect(
      t.widget<TextField>(key('studio-input')).controller!.text,
      'second question',
    );
    expect(state.currentState!.remote?.modelSha256, digest);
    expect(
      state.currentState!.choices
          .plan(saved.turns, 'second question')
          .selection
          .ordinals,
      [1],
    );
    expect(
      (await native(() => node.listOwnedTasks(handle: handle, peer: peer)))
          .length,
      1,
    );
    if (Platform.environment['ORANGE_TEST_TRUNCATION'] == '1') {
      state.currentState!.choices.outputLimit = 64;
      const longRequest =
          'List the numbers from 1 through 500, one number per line. Do not skip any number.';
      await t.enterText(key('studio-input'), longRequest);
      await click('studio-send');
      await wait('truncation', () => !c.busy);
      expect(c.notice, contains('达到输出上限'));
      final stored = await native(
        () => openStudioSession(handle: handle, id: saved.head.id),
      );
      expect(stored.turns.length, 1);
      expect(stored.draft, longRequest);
      expect(stored.head.unconfirmed, isFalse);
      final failed = (await native(
        () => node.listOwnedTasks(handle: handle, peer: peer),
      )).singleWhere((r) => r.phase == 'failed');
      expect(failed.result, isNull);
      await native(
        () => node.forgetOwnedTask(handle: handle, peer: peer, id: failed.id),
      );
      debugPrint('CAP_REACHED phase=failed draft=true partialCommitted=false');
    }
    await native(
      () =>
          node.forgetOwnedTask(handle: handle, peer: peer, id: tasks.single.id),
    );
    await t.runAsync(() => node.revokeOwnedDevice(handle: handle, peer: peer));
    final after = await native(
      () => openStudioSession(handle: handle, id: saved.head.id),
    );
    expect(after.preferences?.device?.state, 'unavailable');
    expect(after.preferences?.device?.endpoint, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
    debugPrint(
      'EDITOR_CHECKPOINT restored=true sameDevice=true freshLocal=true revokedBlocked=true noReplay=true',
    );
    final submitted = Platform.environment['ORANGE_TEST_TRUNCATION'] == '1'
        ? 2
        : 1;
    debugPrint(
      'STUDIO_DEVICE persisted=true inactive=true approved=$submitted draft=true preview=${preview.length}',
    );
  });
}
