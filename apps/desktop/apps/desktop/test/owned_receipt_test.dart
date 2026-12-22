import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_node_panel.dart';
import 'package:orange_desktop/owned_pool.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

// The Rust store separately verifies revision fences and redaction.
class _Receipts implements RustLibApi {
  String phase = 'unconfirmed';
  final events = <String>[];
  final peer = OwnedDevice(
    modelSha256:
        '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db',
    peer: 'peer',
    device: 'a' * 64,
    endpoint: 'https://127.0.0.1:4444',
    backend: 'cpu-llama.cpp',
    state: 'ready',
  );
  OwnedTask get row => OwnedTask(
    id: 'original',
    peer: peer.peer,
    approval: 'proof',
    phase: phase,
  );
  @override
  Future<List<OwnedDevice>> crateApiOwnedNodeListOwnedDevices({
    required String handle,
  }) async => [peer];
  @override
  Future<List<OwnedTask>> crateApiOwnedNodeListOwnedTasks({
    required String handle,
    required String peer,
  }) async => [row];
  @override
  Future<List<PoolMember>> crateApiOwnedNodeOwnedPoolMembers({
    required String handle,
  }) async => [
    PoolMember(device: peer, revision: 'one', label: 'local', included: true),
  ];
  @override
  Future<List<OwnedTask>> crateApiOwnedNodeListPoolTasks({
    required String handle,
  }) async => [row];
  @override
  Future<OwnedTask> crateApiOwnedNodeInspectOwnedTask({
    required String handle,
    required String peer,
    required String id,
  }) async {
    events.add('read:$peer/$id');
    if (phase == 'unconfirmed') phase = 'unknown';
    return row;
  }

  @override
  Future<OwnedTask> crateApiOwnedNodeForgetOwnedTask({
    required String handle,
    required String peer,
    required String id,
  }) async {
    events.add('delete:$peer/$id');
    if (phase != 'delete_pending') {
      phase = 'delete_pending';
      throw const BridgeError(
        code: 'OWNED_UNCONFIRMED',
        correlationId: 'example',
      );
    }
    phase = 'deleted';
    return row;
  }

  @override
  dynamic noSuchMethod(Invocation i) {
    events.add('unexpected');
    throw StateError('Unexpected action');
  }
}

void main() {
  Future<void> tap(WidgetTester t, String label) async {
    final f = find.text(label);
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pumpAndSettle();
  }

  for (final pool in [false, true]) {
    testWidgets(
      'unconfirmed, unknown and pending deletion stay separate, pool=$pool',
      (t) async {
        final api = _Receipts();
        RustLib.initMock(api: api);
        addTearDown(RustLib.dispose);
        t.view.physicalSize = const Size(1080, 1550);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: pool
                  ? const OwnedPool(handle: 'host')
                  : const SingleChildScrollView(
                      child: OwnedNodePanel(handle: 'host'),
                    ),
            ),
          ),
        );
        await t.pumpAndSettle();
        if (!pool) {
          await tap(t, '自有设备推理');
          await tap(t, api.peer.endpoint);
        }
        expect(find.textContaining('尚未确认原设备是否接收'), findsOneWidget);
        expect(find.text('清除任务内容'), findsNothing);
        expect(find.text('删除回答'), findsNothing);
        final query = pool ? '同步原设备' : '查询原任务';
        await tap(t, query);
        expect(find.textContaining('不会自动重跑'), findsOneWidget);
        expect(find.text('自动查询并重连'), findsNothing);
        expect(api.events, ['read:peer/original']);
        await tap(t, '清除任务内容');
        expect(find.textContaining('编号保留以防重复执行'), findsOneWidget);
        await tap(t, '返回');
        expect(api.events, hasLength(1));
        await tap(t, '清除任务内容');
        final confirm = pool ? '确认操作' : '确认';
        await tap(t, confirm);
        expect(find.textContaining('删除尚未确认'), findsOneWidget);
        await tap(t, query);
        await t.pump(const Duration(seconds: 30));
        expect(api.events, [
          'read:peer/original',
          'delete:peer/original',
          'read:peer/original',
        ]);
        expect(
          find.byKey(ValueKey(pool ? 'pool-answer' : 'device-answer')),
          findsNothing,
        );
        await tap(t, '再次请求删除');
        await tap(t, confirm);
        expect(api.events.last, 'delete:peer/original');
        expect(api.events, hasLength(4));
        expect(find.textContaining('已删除'), findsWidgets);
        expect(find.text('再次请求删除'), findsNothing);
        expect(find.text(query), findsNothing);
      },
    );
  }
}
