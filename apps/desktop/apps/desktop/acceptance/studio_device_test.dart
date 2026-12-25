import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
    expect(t.widget<SwitchListTile>(key('studio-owned-scope')).value, isTrue);
    final digest =
        Platform.environment['ORANGE_TEST_MODEL'] ?? pairing.modelSha256;
    await click('studio-device-$peer-$digest');
    expect(state.currentState!.remote?.peer, peer);
    expect(state.currentState!.remote?.modelSha256, digest);
    expect(
      await native(() => node.listOwnedTasks(handle: handle, peer: peer)),
      isEmpty,
    );
    if (Platform.environment['ORANGE_TEST_QUEUE'] == '1') {
      final model = await native(
        () => host.connectLocalModel(
          handle: handle,
          selectedDirectory: '$folder/client/service',
        ),
      );
      final localDraft = await native(
        () => checkpointStudioEditor(
          handle: handle,
          projectId: 'personal',
          draft: 'List ten countries, one per line.',
          preferences: const StudioPreferences(
            localProfile: 'general',
            protocol: 'chat_completions',
            outputLimit: 256,
            recentDevice: false,
          ),
        ),
      );
      final codex = Platform.environment['ORANGE_QUEUE_CODEX'] == '1';
      await t.runAsync(
        () => host.controlHostDispatch(handle: handle, action: 'suspend'),
      );
      final localId = await native(
        () => enqueueStudioJobV2(
          codex: codex,
          handle: handle,
          id: localDraft.head.id,
          revision: localDraft.head.revision,
          modelId: model.modelId,
          selection: StudioContext(
            ordinals: Uint32List(0),
            protocol: 'chat_completions',
            outputLimit: 256,
          ),
          priority: false,
        ),
      );
      await t.runAsync(
        () => controlStudioJob(handle: handle, id: localId, action: 'pause'),
      );
      expect(await native(() => advanceStudioQueue(handle: handle)), isFalse);
      final held = await native(
        () => host.watchHostActivity(handle: handle, after: '0', waitMs: 0),
      );
      expect(held.suspended, isTrue);
      expect(held.activeJobs, 0);
      await t.runAsync(
        () => host.controlHostDispatch(handle: handle, action: 'resume'),
      );
      final pendingRows = await native(() => studioJobs(handle: handle));
      expect(pendingRows.singleWhere((j) => j.id == localId).phase, 'paused');
      expect(await native(() => advanceStudioQueue(handle: handle)), isFalse);
      await wait('saved prompt', () => !c.busy && c.room?.draft == prompt);
      final remoteId = c.room!.head.id;
      await click('studio-add');
      await click('studio-extra-queue');
      if (codex) await click('queue-use-codex');
      await click('studio-enqueue-confirm');
      final queue = state.currentState!.queue;
      await wait(
        'background dispatch',
        () =>
            !c.busy &&
            c.room == null &&
            queue.jobs.any((j) => j.session == remoteId),
      );
      await t.runAsync(
        () => controlStudioJob(handle: handle, id: localId, action: 'resume'),
      );
      // Do not advance from Flutter. The native dispatcher must claim
      // both turns, even while the workbench is not reading snapshots.
      await wait(
        'two live reservations',
        () => queue.jobs.where((j) => j.phase == 'running').length == 2,
      );
      await t.enterText(
        key('studio-input'),
        'Unrelated draft that must never be submitted',
      );
      await wait(
        'concurrent draft',
        () => c.room?.draft == 'Unrelated draft that must never be submitted',
      );
      await click('studio-background');
      await wait(
        'both receipts',
        () =>
            queue.jobs.length == 2 &&
            queue.jobs.every((v) => v.phase == 'done'),
      );
      expect(await native(() => advanceStudioQueue(handle: handle)), isFalse);
      expect(queue.jobs.every((j) => j.codex == codex), isTrue);
      final first = await native(
        () => openStudioSession(handle: handle, id: remoteId),
      );
      final second = await native(
        () => openStudioSession(handle: handle, id: localDraft.head.id),
      );
      expect(first.turns.single.question, prompt);
      expect(
        first.turns.single.usage?.selection.protocol,
        'owned:$peer:$digest',
      );
      expect(second.turns.single.question, localDraft.draft);
      expect(second.turns.single.usage?.selection.protocol, 'chat_completions');
      expect(c.room?.turns, isEmpty);
      expect(c.room?.draft, 'Unrelated draft that must never be submitted');
      final task = (await native(
        () => node.listOwnedTasks(handle: handle, peer: peer),
      )).single;
      await t.runAsync(
        () => node.forgetOwnedTask(handle: handle, peer: peer, id: task.id),
      );
      await t.runAsync(
        () => node.revokeOwnedDevice(handle: handle, peer: peer),
      );
      await t.pumpWidget(const SizedBox.shrink());
      debugPrint(
        'STUDIO_QUEUE dual=true independent=true parallel=true replay=false codex=$codex',
      );
      return;
    }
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
    final continuity = Platform.environment['ORANGE_TEST_CONTINUITY'] == '1';
    if (continuity) {
      expect(Platform.environment['ORANGE_TEST_TRUNCATION'], '1');
      Future<void> gate(String action) async {
        await t.runAsync(() async {
          final request = File('$folder/$action')..createSync(exclusive: true);
          final ack = File('${request.path}.ready');
          final end = DateTime.now().add(const Duration(seconds: 18));
          while (!ack.existsSync()) {
            if (DateTime.now().isAfter(end)) fail('route change not confirmed');
            await Future<void>.delayed(const Duration(milliseconds: 40));
          }
        });
      }

      const question = 'Name four fruits in a short English sentence.';
      state.currentState!.choices.outputLimit = 256;
      await t.enterText(key('studio-input'), question);
      await click('studio-send');
      await wait('accepted', () => c.room?.pendingPeer == peer || !c.busy);
      expect(c.room?.pendingPeer, peer, reason: c.notice);
      expect(c.room?.head.id, saved.head.id);
      final pending = (await native(
        () => node.listOwnedTasks(handle: handle, peer: peer),
      )).singleWhere((v) => v.phase == 'running');
      await gate('cut');
      await wait('response unconfirmed', () => !c.busy);
      expect(c.notice, contains('未自动重发'));
      expect(c.preview, isEmpty);
      expect(c.room?.head.unconfirmed, isTrue);
      expect(c.room?.pendingPeer, peer);
      expect(c.room?.draft, question);
      expect(c.room?.turns.length, 1);
      final disconnected = await native(
        () => openStudioSession(handle: handle, id: saved.head.id),
      );
      expect(disconnected.head.unconfirmed, isTrue);
      expect(disconnected.pendingPeer, peer);
      expect(disconnected.turns.length, 1);
      expect(disconnected.draft, question);
      expect(key('studio-send'), findsNothing);
      final before = (await native(
        () => node.listOwnedTasks(handle: handle, peer: peer),
      )).singleWhere((v) => v.id == pending.id);
      expect(before.approval, pending.approval);
      expect(before.result, isNull);
      await gate('restore');
      final button = find.text('查询原设备回答');
      await t.ensureVisible(button);
      await t.tap(button);
      await t.pump();
      await wait('recover original', () => !c.busy);
      expect(c.notice, isNull);
      final recovered = await native(
        () => openStudioSession(handle: handle, id: saved.head.id),
      );
      expect(recovered.head.unconfirmed, isFalse);
      expect(recovered.pendingPeer, isNull);
      expect(recovered.turns.length, 2);
      expect(recovered.turns.first.answer, saved.turns.single.answer);
      expect(recovered.turns.last.question, question);
      expect(recovered.turns.last.answer, isNotEmpty);
      expect(
        recovered.turns.last.usage?.selection.protocol,
        'owned:$peer:$digest',
      );
      expect(recovered.turns.last.usage?.selection.ordinals, [1]);
      final complete = (await native(
        () => node.listOwnedTasks(handle: handle, peer: peer),
      )).singleWhere((v) => v.id == pending.id);
      expect(complete.approval, pending.approval);
      expect(complete.phase, 'completed');
      await native(
        () => node.forgetOwnedTask(handle: handle, peer: peer, id: pending.id),
      );
      debugPrint(
        'STUDIO_RECOVER sameSession=true originalId=true sameApproval=true selectedHistory=1 partialSaved=false successfulTurns=2',
      );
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
    final submitted = continuity
        ? 3
        : Platform.environment['ORANGE_TEST_TRUNCATION'] == '1'
        ? 2
        : 1;
    debugPrint(
      'STUDIO_DEVICE persisted=true inactive=true approved=$submitted draft=true preview=${preview.length}',
    );
  });
}
