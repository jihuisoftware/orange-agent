import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_identity.dart';
import 'package:orange_desktop/personal_supply_panel.dart';
import 'package:orange_desktop/worker_drain.dart';
import 'package:orange_desktop/src/rust/api/account.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;
import 'package:orange_desktop/src/rust/api/personal_jobs.dart';
import 'package:orange_desktop/src/rust/api/personal_supply.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class SupplyApi implements RustLibApi {
  final writes = <SupplyChange>[];
  final launches = <String>[];
  final retired = <String>[];
  bool wrongRoute = false, revoked = false;
  String version = '7';
  bool control = false;
  bool interrupt = false;
  String? token = 'a' * 64;
  String occupancy = 'running';
  bool draining = false;
  int reads = 0;
  Completer<SupplyPage>? stalled;
  PersonalIdentity? other;
  @override
  Future<PersonalApiEndpoint> crateApiAccountPersonalApiEndpoint({
    required String handle,
  }) async => const PersonalApiEndpoint(
    origin: 'https://local.invalid',
    allowLocalDevelopmentCertificate: false,
  );
  @override
  Future<JobLogin> crateApiPersonalSupplyBeginSupplyLogin({
    required String handle,
    required SupplyAuthorization authorization,
    String? localCertificatePem,
  }) async {
    const id = '5f5d9997-e68a-428d-9638-d447f06b8352';
    control = authorization == SupplyAuthorization.manage;
    interrupt = authorization == SupplyAuthorization.interrupt;
    final route = interrupt
        ? 'supply-interrupt'
        : control != wrongRoute
        ? 'supply-control'
        : 'supply';
    return JobLogin(
      pairingId: id,
      pairingHandle: 'opaque',
      loginUrl:
          'https://local.invalid/api/v1/auth/desktop-$route?grant=$id&verifier=${"d" * 64}',
    );
  }

  @override
  Future<int> crateApiPersonalSupplyConfirmSupplyLogin({
    required String handle,
    required SupplyAuthorization authorization,
    required String pairingHandle,
    required String proof,
  }) async {
    expect(authorization == SupplyAuthorization.manage, control);
    expect(authorization == SupplyAuthorization.interrupt, interrupt);
    return 60;
  }

  @override
  Future<void> crateApiPersonalSupplyDisconnectSupplyLogin({
    required String handle,
    required SupplyAuthorization authorization,
    required String pairingHandle,
  }) async {
    retired.add(handle);
  }

  SupplyPage page() => SupplyPage(
    userId: 'user',
    ownerId: 'owner',
    scope: interrupt
        ? 'supply:interrupt'
        : control
        ? 'supply:manage'
        : 'supply:read',
    data: [
      SupplyDevice(
        nodeId: 'device',
        region: 'us',
        nodeState: 'online',
        connection: 'live',
        occupancy: interrupt || draining ? occupancy : 'unknown',
        interruptToken: interrupt ? token : null,
        mode: draining ? 'draining' : 'enabled',
        revision: '2',
        nodeVersion: version,
        ready: false,
        canResume: false,
      ),
    ],
  );
  @override
  Future<SupplyPage> crateApiPersonalSupplyReadPersonalSupply({
    required String handle,
    required String pairingHandle,
    String? after,
  }) async {
    reads++;
    if (revoked) {
      throw const BridgeError(
        code: 'ACCOUNT_KEY_INACTIVE',
        correlationId: 'private',
      );
    }
    if (stalled != null) return stalled!.future;
    return page();
  }

  @override
  Future<String> crateApiPersonalSupplyChangePersonalSupply({
    required String handle,
    required String pairingHandle,
    required SupplyChange change,
  }) async {
    writes.add(change);
    throw StateError('ambiguous network failure');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const channel = MethodChannel('orange_agent/platform');
  Future<void> tap(WidgetTester t, String label) async {
    await t.ensureVisible(find.text(label));
    await t.tap(find.text(label));
    await t.pump();
  }

  Future<SupplyApi> start(
    WidgetTester t, {
    bool manage = true,
    bool interrupt = false,
    bool wrongRoute = false,
    bool conflict = false,
  }) async {
    final api = SupplyApi()..wrongRoute = wrongRoute;
    if (conflict) api.other = (userId: 'other', ownerId: 'owner');
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      api.launches.add(call.arguments as String);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PersonalSupplyPanel(
              handle: 'host',
              otherIdentity: () => api.other,
            ),
          ),
        ),
      ),
    );
    await tap(t, '个人供给设备');
    await t.pumpAndSettle();
    await tap(
      t,
      interrupt
          ? '授权中断当前任务'
          : manage
          ? '管理接单策略'
          : '只读查看设备',
    );
    await t.pumpAndSettle();
    expect(api.reads, 0);
    if (wrongRoute) return api;
    await t.enterText(find.byKey(const ValueKey('supply-proof')), 'd' * 32);
    await t.pump();
    await tap(
      t,
      interrupt
          ? '确认中断授权'
          : manage
          ? '确认设备管理授权'
          : '确认设备只读授权',
    );
    await t.pumpAndSettle();
    return api;
  }

  testWidgets(
    'an interrupt requires current task confirmation and is never automatically replayed',
    (t) async {
      final api = await start(t, interrupt: true);
      expect(find.text('暂停接单'), findsNothing);
      expect(find.text('恢复接单'), findsNothing);
      expect(find.text('排空任务'), findsNothing);
      expect(find.textContaining('a' * 64), findsNothing);
      await tap(t, '立即暂停');
      expect(api.writes, isEmpty);
      expect(find.textContaining('未交付的任务可能没有收益'), findsOneWidget);
      await tap(t, '取消变更');
      await tap(t, '立即暂停');
      api.token = 'b' * 64;
      await t.pump(const Duration(seconds: 5));
      await t.pump();
      expect(find.text('确认立即暂停'), findsNothing);
      expect(api.writes, isEmpty);
      await tap(t, '立即暂停');
      await tap(t, '确认立即暂停');
      await t.pumpAndSettle();
      expect(api.writes.single.action, 'interrupt');
      expect(api.writes.single.interruptToken, 'b' * 64);
      expect(find.textContaining('未自动重试'), findsOneWidget);
      api.token = null;
      api.occupancy = 'stopping';
      await t.pump(const Duration(seconds: 5));
      await t.pump();
      expect(find.textContaining('等待回收确认'), findsOneWidget);
      expect(find.text('立即暂停'), findsNothing);
      expect(api.writes.length, 1);
      await tap(t, '断开设备授权');
      await t.pumpAndSettle();
    },
  );

  testWidgets(
    'update observation follows supply acknowledgement and revocation without a write',
    (t) async {
      final api = await start(t);
      final panel = t.state<PersonalSupplyPanelState>(
        find.byType(PersonalSupplyPanel),
      );
      expect(panel.drain, WorkerDrain.stale);
      api.draining = true;
      await t.pump(const Duration(seconds: 5));
      await t.pump();
      expect(panel.drain, WorkerDrain.pending);
      api.occupancy = 'idle';
      await t.pump(const Duration(seconds: 5));
      await t.pump();
      expect(panel.drain, WorkerDrain.drained);
      api.revoked = true;
      await t.pump(const Duration(seconds: 5));
      await t.pumpAndSettle();
      expect(panel.drain, WorkerDrain.unverified);
      expect(api.writes, isEmpty);
      expect(api.retired, ['host']);
    },
  );

  testWidgets('different purpose is refused before launch', (t) async {
    final api = await start(t, manage: false, wrongRoute: true);
    expect(api.launches, isEmpty);
    expect(api.retired, ['host']);
    expect(find.byKey(const ValueKey('supply-proof')), findsNothing);
  });
  testWidgets('read grant has no controls and revoked results disappear', (
    t,
  ) async {
    final api = await start(t, manage: false);
    expect(find.textContaining('占用未知'), findsOneWidget);
    for (final label in ['暂停接单', '排空任务', '恢复接单']) {
      expect(find.text(label), findsNothing);
    }
    api.revoked = true;
    await t.pump(const Duration(seconds: 5));
    await t.pump();
    expect(find.textContaining('device'), findsNothing);
    expect(api.retired, ['host']);
    expect(find.textContaining('设备授权已失效'), findsOneWidget);
  });
  testWidgets('same owner id with another subject is never displayed', (
    t,
  ) async {
    final api = await start(t, conflict: true);
    expect(find.text(accountConflict), findsOneWidget);
    expect(api.retired, ['host']);
    expect(find.textContaining('device'), findsNothing);
  });
  testWidgets(
    'confirmation invalidated after reconnect and unknown writes never replay',
    (t) async {
      final api = await start(t);
      expect(find.text('恢复接单'), findsNothing);
      await tap(t, '暂停接单');
      await tap(t, '取消变更');
      await tap(t, '排空任务');
      api.version = '8';
      await t.pump(const Duration(seconds: 5));
      await t.pump();
      expect(find.text('确认排空任务'), findsNothing);
      expect(api.writes, isEmpty);
      await tap(t, '暂停接单');
      await tap(t, '确认暂停接单');
      await t.pumpAndSettle();
      expect(find.textContaining('未自动重试'), findsOneWidget);
      await t.pump(const Duration(seconds: 5));
      await t.pump();
      expect(api.writes, [
        const SupplyChange(
          nodeId: 'device',
          nodeVersion: '8',
          expectedRevision: '2',
          action: 'pause',
        ),
      ]);
      await tap(t, '断开设备授权');
      await t.pumpAndSettle();
      expect(api.retired, ['host']);
    },
  );
  for (final mode in ['background', 'collapse', 'timeout']) {
    testWidgets('late response after $mode cannot restore device data', (
      t,
    ) async {
      final api = await start(t);
      api.stalled = Completer<SupplyPage>();
      await t.pump(const Duration(seconds: 5));
      expect(api.reads, 2);
      if (mode == 'background') {
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      } else if (mode == 'collapse') {
        await tap(t, '个人供给设备');
      } else {
        await t.pump(const Duration(seconds: 6));
      }
      api.stalled!.complete(api.page());
      await t.pumpAndSettle();
      expect(find.textContaining('device'), findsNothing);
      if (mode == 'timeout') await tap(t, '断开设备授权');
      expect(api.retired, ['host']);
    });
  }
}
