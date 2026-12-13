import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_update_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/personal_supply.dart';
import 'package:orange_desktop/worker_drain.dart';

const _host = HostView(
  handle: 'test-host',
  contractVersion: 'desktop-host.v1',
  runtimeVersion: '0.1.0',
  runtimeSourceCommit: '0123456789abcdef0123456789abcdef01234567',
  availableReadTools: [],
  availableEditTools: [],
);

Map<String, String> current({bool trusted = false}) => {
  'state': 'current',
  'version': '0.1.0',
  'build': '2',
  'system': '27.2.1',
  'platform': 'macos-arm64',
  'protocol': '1',
  'identity': 'd' * 40,
  'runtime': _host.runtimeSourceCommit,
  'worker': 'c' * 40,
  'minimumOS': '12.0',
  'modelOS': '27.2',
  'appCompatible': 'yes',
  'modelCompatible': 'yes',
  'channel': trusted ? 'configured' : 'unconfigured',
  'signature': trusted ? 'publisher' : 'local',
};
Map<String, String> update(String state) => {
  'state': state,
  'version': '0.2.0',
  'build': '3',
  'archive': 'a' * 64,
  'manifest': 'f' * 64,
  'worker': 'b' * 64,
  'runtime': 'c' * 40,
  'size': '27000000',
  'minimumOS': '12.0',
  'modelOS': '27.2',
  'appCompatible': 'yes',
  'modelCompatible': 'yes',
  'currentAllowed': 'yes',
  'rollback': 'denied',
  'minProtocol': '1',
  'maxProtocol': '1',
  'expires': (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 1200).toString(),
};
SupplyDevice device({
  String mode = 'draining',
  String connection = 'live',
  String occupancy = 'idle',
}) => SupplyDevice(
  nodeId: 'private-node',
  region: 'jp',
  nodeState: 'online',
  connection: connection,
  occupancy: occupancy,
  mode: mode,
  revision: '1',
  nodeVersion: '1',
  ready: false,
  canResume: false,
);
SupplyPage page(
  List<SupplyDevice> devices, {
  String? next,
  String scope = 'supply:read',
}) => SupplyPage(
  userId: 'private-user',
  ownerId: 'private-owner',
  scope: scope,
  data: devices,
  nextCursor: next,
);

void main() {
  test('drain is conservative on incomplete, disconnected, busy or expired observations', () {
    final done = page([device()]);
    expect(observeDrain(done, Duration.zero), WorkerDrain.drained);
    expect(
      observeDrain(done, const Duration(seconds: 7)),
      WorkerDrain.unverified,
    );
    expect(
      observeDrain(done, Duration.zero, after: 'next'),
      WorkerDrain.partial,
    );
    expect(
      observeDrain(page([device()], next: 'more'), Duration.zero),
      WorkerDrain.partial,
    );
    expect(
      observeDrain(page([device()], scope: 'supply:statement'), Duration.zero),
      WorkerDrain.unverified,
    );
    expect(observeDrain(page([]), Duration.zero), WorkerDrain.none);
    expect(
      observeDrain(page([device(connection: 'expired')]), Duration.zero),
      WorkerDrain.stale,
    );
    expect(
      observeDrain(page([device(occupancy: 'unknown')]), Duration.zero),
      WorkerDrain.stale,
    );
    expect(
      observeDrain(page([device(mode: 'enabled')]), Duration.zero),
      WorkerDrain.accepting,
    );
    expect(
      observeDrain(page([device(mode: 'paused')]), Duration.zero),
      WorkerDrain.paused,
    );
    expect(
      observeDrain(
        page([device(), device(occupancy: 'running')]),
        Duration.zero,
      ),
      WorkerDrain.pending,
    );
    expect(
      observeDrain(page([device(occupancy: 'offered')]), Duration.zero),
      WorkerDrain.pending,
    );
    expect(
      observeDrain(page([device(occupancy: 'stopping')]), Duration.zero),
      WorkerDrain.reclaiming,
    );
  });
  const channel = MethodChannel('orange_agent/platform');
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  final calls = <MethodCall>[];
  WorkerDrain drain = WorkerDrain.unverified;
  int supply = 0;
  Finder key(String name) => find.byKey(ValueKey('update-$name'));
  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pumpAndSettle();
  }

  Future<void> start(
    WidgetTester t,
    Future<Object?> Function(MethodCall) handle, {
    double scale = 1,
  }) async {
    calls.clear();
    drain = WorkerDrain.unverified;
    supply = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return handle(call);
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await t.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(scale)),
          child: Scaffold(
            body: SingleChildScrollView(
              child: PersonalUpdatePanel(
                host: _host,
                drain: () => drain,
                showSupply: () {
                  supply++;
                },
              ),
            ),
          ),
        ),
      ),
    );
    expect(calls, isEmpty);
    await tap(t, find.text('版本与更新'));
  }

  Future<void> finish(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump();
    expect(
      calls.any((c) => c.method.toLowerCase().contains('install')),
      isFalse,
    );
  }

  testWidgets(
    'local build has no network action and no publisher trust from an archive',
    (t) async {
      await start(
        t,
        (call) async => switch (call.method) {
          'desktopUpdateStatus' => current(),
          'inspectDesktopPackage' =>
            {...update('localArchive'), 'label': 'wallet', 'worker': 'd' * 40}
              ..remove('rollback')
              ..remove('expires'),
          _ => throw StateError('unexpected action'),
        },
      );
      expect(find.textContaining('0.1.0（构建 2）'), findsOneWidget);
      expect(find.textContaining('未配置可信更新源'), findsOneWidget);
      expect(key('check'), findsNothing);
      await tap(t, key('local'));
      expect(find.textContaining('尚未核验解包后的应用签名'), findsOneWidget);
      expect(find.textContaining('钱包版'), findsOneWidget);
      expect(key('download'), findsNothing);
      expect(calls.map((m) => m.method), [
        'desktopUpdateStatus',
        'inspectDesktopPackage',
      ]);
      await finish(t);
    },
  );
  testWidgets(
    'authenticated check requires explicit confirmation of the whole manifest',
    (t) async {
      await start(
        t,
        (call) async => switch (call.method) {
          'desktopUpdateStatus' => current(trusted: true),
          'checkDesktopUpdate' => update('available'),
          'downloadDesktopUpdate' => update('downloaded'),
          _ => null,
        },
      );
      await tap(t, key('check'));
      expect(find.textContaining('不允许回退到当前构建'), findsOneWidget);
      expect(calls.length, 2);
      await tap(t, key('download'));
      expect(calls.last.arguments, 'f' * 64);
      expect(find.textContaining('已保存并核对下载文件'), findsOneWidget);
      expect(key('download'), findsNothing);
      await finish(t);
    },
  );
  testWidgets(
    'signature failures and incompatible, revoked or stale manifests cannot offer download',
    (t) async {
      var answer = update('available');
      await start(
        t,
        (call) async => call.method == 'desktopUpdateStatus'
            ? current(trusted: true)
            : answer,
      );
      for (final patch in [
        {'state': 'signatureInvalid'},
        {'state': 'revoked'},
        {'state': 'stale'},
        {'state': 'incompatible'},
        {'build': '2'},
        {'manifest': 'bad'},
        {'size': '9999999999'},
        {'appCompatible': 'no'},
        {'minProtocol': '2'},
        {'expires': '1'},
        {'version': 'private://token'},
      ]) {
        answer = {...update('available'), ...patch};
        await tap(t, key('check'));
        expect(key('download'), findsNothing);
        expect(find.textContaining('private://'), findsNothing);
      }
      await finish(t);
    },
  );
  testWidgets(
    'late confirmation for a different download cannot report success',
    (t) async {
      await start(
        t,
        (call) async => switch (call.method) {
          'desktopUpdateStatus' => current(trusted: true),
          'checkDesktopUpdate' => update('available'),
          'downloadDesktopUpdate' => {
            ...update('downloaded'),
            'manifest': 'e' * 64,
          },
          _ => null,
        },
      );
      await tap(t, key('check'));
      await tap(t, key('download'));
      expect(find.textContaining('已保存'), findsNothing);
      expect(find.textContaining('无法核对更新清单'), findsOneWidget);
      await finish(t);
    },
  );
  testWidgets(
    'unknown installation never exposes update control and does not leak channel errors',
    (t) async {
      await start(
        t,
        (call) async =>
            throw PlatformException(code: 'PRIVATE', message: '/private/key'),
      );
      expect(find.textContaining('无法提供更新核验'), findsOneWidget);
      expect(find.textContaining('/private/key'), findsNothing);
      expect(key('local'), findsNothing);
      expect(key('check'), findsNothing);
      await finish(t);
    },
  );
  testWidgets(
    'compact panel exposes only aggregate drain observations with explicit navigation',
    (t) async {
      await t.binding.setSurfaceSize(const Size(360, 640));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await start(t, (call) async => current(), scale: 1.6);
      for (final status in WorkerDrain.values) {
        drain = status;
        await t.pump(const Duration(seconds: 1));
        expect(find.text(status.label), findsOneWidget);
      }
      expect(find.textContaining('private-owner'), findsNothing);
      await tap(t, find.text('核对设备与接单策略'));
      expect(supply, 1);
      expect(calls.length, 1);
      expect(t.takeException(), isNull);
      await finish(t);
    },
  );
  testWidgets('closing the panel invalidates a late archive selection', (
    t,
  ) async {
    final pending = Completer<Map<String, String>?>();
    await start(
      t,
      (call) async =>
          call.method == 'desktopUpdateStatus' ? current() : pending.future,
    );
    await t.ensureVisible(key('local'));
    await t.pump();
    await t.tap(key('local'));
    await t.pump();
    await t.ensureVisible(find.text('版本与更新'));
    await t.pump();
    await t.tap(find.text('版本与更新'));
    await t.pump();
    pending.complete({'state': 'signatureInvalid'});
    await t.pumpAndSettle();
    await tap(t, find.text('版本与更新'));
    expect(find.textContaining('签名校验未通过'), findsNothing);
    await finish(t);
  });
}
