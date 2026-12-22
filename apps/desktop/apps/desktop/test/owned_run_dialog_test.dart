import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_run_dialog.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class _Runs implements RustLibApi {
  static const device = OwnedDevice(
    modelSha256:
        '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db',
    device: 'device',
    peer: 'mine',
    endpoint: 'https://127.0.0.1:43138',
    backend: 'nvidia-llama.cpp',
    state: 'ready',
  );
  final monitor = Completer<OwnedRun>();
  final listHandles = <String>[];
  int reads = 0, deletes = 0;
  final expires = (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 600)
      .toString();

  OwnedRun row({
    String? answer,
    String id = 'original',
    String state = 'completed',
  }) => OwnedRun(
    modelSha256: _Runs.device.modelSha256,
    id: id,
    peer: 'mine',
    fingerprint: 'pinned',
    state: state,
    total: 2,
    completed: 2,
    deadlineUnix: expires,
    expiresUnix: expires,
    result: answer,
  );

  @override
  Future<List<OwnedRun>> crateApiOwnedNodeListOwnedRuns({
    required String handle,
    required String peer,
  }) async {
    listHandles.add(handle);
    return handle == 'local' ? [row()] : [];
  }

  @override
  Future<OwnedRun> crateApiOwnedNodeSyncOwnedRun({
    required String handle,
    required String peer,
    required String id,
  }) async {
    expect(id, 'original');
    expect(peer, 'mine');
    reads++;
    if (reads == 2) return monitor.future;
    if (reads > 2 && !monitor.isCompleted) {
      throw const BridgeError(
        code: 'OWNED_CHANGED',
        correlationId: 'concurrent',
      );
    }
    return row(answer: 'private result');
  }

  @override
  Future<OwnedRun> crateApiOwnedNodeForgetOwnedRun({
    required String handle,
    required String peer,
    required String id,
  }) async {
    expect(id, 'original');
    expect(peer, 'mine');
    deletes++;
    return row(state: 'deleted');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _LostControl extends _Runs {
  _LostControl(this.applied);
  final bool applied;
  int controls = 0, progress = 0;
  OwnedRun pending(bool held) => OwnedRun(
    modelSha256: _Runs.device.modelSha256,
    id: 'original',
    peer: 'mine',
    fingerprint: 'pinned',
    state: 'queued',
    total: 2,
    completed: 0,
    deadlineUnix: expires,
    nextUnix: expires,
    waiting: OwnedRunWait(
      reason: held ? 'held' : 'scheduled',
      observedUnix: '1',
      controlRevision: held ? 1 : 0,
    ),
  );
  @override
  Future<List<OwnedRun>> crateApiOwnedNodeListOwnedRuns({
    required String handle,
    required String peer,
  }) async => [pending(false)];
  @override
  Future<OwnedRun> crateApiOwnedNodeSetOwnedRunPaused({
    required String handle,
    required String peer,
    required String id,
    required int completed,
    required int controlRevision,
    required bool pause,
  }) async {
    controls++;
    expect(
      (peer, id, completed, controlRevision, pause),
      ('mine', 'original', 0, 0, true),
    );
    throw const BridgeError(code: 'OWNED_UNCONFIRMED', correlationId: 'lost');
  }

  @override
  Future<OwnedRun> crateApiOwnedNodeInspectOwnedRunProgress({
    required String handle,
    required String peer,
    required String id,
  }) async {
    expect((peer, id), ('mine', 'original'));
    progress++;
    return pending(applied);
  }
}

void main() {
  final answer = find.byKey(const ValueKey('run-result'));
  Future<void> tap(WidgetTester t, String label) async {
    final button = find.text(label);
    await t.ensureVisible(button);
    await t.tap(button);
    await t.pump();
  }

  for (final applied in [false, true]) {
    testWidgets(
      'lost hold response reads only original metadata applied=$applied',
      (t) async {
        final api = _LostControl(applied);
        RustLib.initMock(api: api);
        addTearDown(RustLib.dispose);
        await t.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: OwnedRunDialog(handle: 'local', device: _Runs.device),
            ),
          ),
        );
        await t.pumpAndSettle();
        await tap(t, '暂停计划');
        await t.pumpAndSettle();
        await tap(t, '确认暂停');
        await t.pumpAndSettle();
        expect(find.text(applied ? '恢复计划' : '暂停计划'), findsOneWidget);
        expect(
          find.textContaining(applied ? '已核对原任务，计划已暂停' : '未确认本次变更'),
          findsOneWidget,
        );
        expect((api.controls, api.progress, api.reads), (1, 1, 0));
        expect(answer, findsNothing);
      },
    );
  }

  Future<_Runs> checking(WidgetTester t) async {
    final runs = _Runs();
    RustLib.initMock(api: runs);
    addTearDown(RustLib.dispose);
    t.view.physicalSize = const Size(1100, 1500);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: OwnedRunDialog(handle: 'local', device: _Runs.device),
        ),
      ),
    );
    await t.pumpAndSettle();
    await tap(t, '同步结果');
    await t.pumpAndSettle();
    expect(answer, findsOneWidget);
    await t.pump(const Duration(seconds: 5));
    expect(runs.reads, 2);
    return runs;
  }

  testWidgets(
    'display expires during a check, manual sync reads a fresh revision once',
    (t) async {
      final runs = await checking(t);
      await t.pump(const Duration(seconds: 116));
      expect(answer, findsNothing);
      await tap(t, '同步结果');
      expect(runs.reads, 2);
      expect(answer, findsNothing);
      runs.monitor.complete(runs.row(answer: 'private result'));
      await t.pumpAndSettle();
      expect(runs.reads, 3);
      expect(t.widget<SelectableText>(answer).data, 'private result');
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a stale check must never expose another run or trigger a queued read',
    (t) async {
      final runs = await checking(t);
      await tap(t, '隐藏回答');
      await tap(t, '同步结果');
      runs.monitor.complete(
        runs.row(id: 'different', answer: 'private result'),
      );
      await t.pumpAndSettle();
      expect(runs.reads, 2);
      expect(answer, findsNothing);
      expect(runs.deletes, 0);
    },
  );

  testWidgets(
    'a confirmed deletion waits for the same run and only dispatches once',
    (t) async {
      final runs = await checking(t);
      await tap(t, '删除设备回答');
      await tap(t, '确认删除设备回答');
      expect(answer, findsNothing);
      expect(runs.deletes, 0);
      runs.monitor.complete(runs.row(answer: 'private result'));
      await t.pumpAndSettle();
      expect(runs.deletes, 1);
      expect(find.text('同步结果'), findsNothing);
      expect(answer, findsNothing);
    },
  );

  for (final waitingDelete in [false, true]) {
    testWidgets(
      'host switch clears old task and delayed actions ($waitingDelete)',
      (t) async {
        final runs = await checking(t);
        if (waitingDelete) {
          await tap(t, '删除设备回答');
          await tap(t, '确认删除设备回答');
        }
        await t.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: OwnedRunDialog(handle: 'replacement', device: _Runs.device),
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(answer, findsNothing);
        expect(runs.listHandles, ['local', 'replacement']);
        expect(find.text('这台设备还没有计划任务。'), findsOneWidget);
        runs.monitor.complete(runs.row(answer: 'private result'));
        await t.pumpAndSettle();
        expect(answer, findsNothing);
        expect(find.text('同步结果'), findsNothing);
        expect(runs.deletes, 0);
        expect(runs.reads, 2);
      },
    );
  }

  for (final reason in ['background', 'revoked']) {
    testWidgets('waiting delete is abandoned after $reason', (t) async {
      final runs = await checking(t);
      await tap(t, '删除设备回答');
      await tap(t, '确认删除设备回答');
      if (reason == 'background') {
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        runs.monitor.complete(runs.row(answer: 'private result'));
        await t.pump();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      } else {
        runs.monitor.completeError(
          const BridgeError(code: 'OWNED_DENIED', correlationId: 'revoked'),
        );
      }
      await t.pumpAndSettle();
      expect(runs.deletes, 0);
      expect(answer, findsNothing);
      expect(runs.reads, 2);
    });
  }
}
