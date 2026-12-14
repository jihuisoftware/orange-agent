import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_job_panel.dart';
import 'package:orange_desktop/agent_controller.dart';
import 'package:orange_desktop/agent_panel.dart';

import 'agent_panel_test.dart' as agent;

import 'package:orange_desktop/src/rust/api/account.dart';
import 'package:orange_desktop/src/rust/api/personal_jobs.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class PairApi implements RustLibApi {
  final grants = <String>[];
  final retired = <String>[];
  final confirm = Completer<int>();
  final launched = <String>[];
  String origin = 'https://login.invalid';
  bool offline = false;
  @override
  Future<PersonalApiEndpoint> crateApiAccountPersonalApiEndpoint({
    required String handle,
  }) async => const PersonalApiEndpoint(
    origin: 'https://login.invalid',
    allowLocalDevelopmentCertificate: false,
  );

  @override
  Future<JobLogin> crateApiPersonalJobsBeginJobLogin({
    required String handle,
    String? localCertificatePem,
  }) async {
    const id = '5f5d9997-e68a-428d-9638-d447f06b8352';
    return JobLogin(
      pairingId: id,
      loginUrl:
          '$origin/api/v1/auth/desktop-job?grant=$id&verifier=${"a" * 64}',
      pairingHandle: 'local-handle',
    );
  }

  @override
  Future<int> crateApiPersonalJobsConfirmJobLogin({
    required String handle,
    required String pairingHandle,
    required String proof,
  }) {
    grants.add(pairingHandle);
    return confirm.future;
  }

  @override
  Future<void> crateApiPersonalJobsDisconnectJobLogin({
    required String handle,
    required String pairingHandle,
  }) async {
    retired.add(pairingHandle);
    if (offline) throw StateError('unavailable');
  }

  @override
  Future<void> crateApiPersonalJobsClearPersonalJobRead({
    required String handle,
  }) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final code = find.byKey(const ValueKey('job-proof'));
  const channel = MethodChannel('orange_agent/platform');
  Future<PairApi> begin(
    WidgetTester tester, {
    bool foreign = false,
    AgentController? local,
  }) async {
    final api = PairApi();
    if (foreign) api.origin = 'https://elsewhere.invalid';
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'openPersonalJobLogin');
      api.launched.add(call.arguments as String);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                const PersonalJobPanel(handle: 'initial'),
                if (local != null)
                  AgentPanel(
                    controller: local,
                    workspaces: const [agent.workspace],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('恢复个人远程作业'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('登录并配对桌面端'));
    await tester.pumpAndSettle();
    return api;
  }

  Future<void> approve(WidgetTester tester) async {
    await tester.enterText(code, 'a' * 32);
    await tester.pump();
    await tester.ensureVisible(find.text('确认只读授权'));
    await tester.tap(find.text('确认只读授权'));
    await tester.pump();
  }

  testWidgets('unexpected origin never reaches the system opener', (
    tester,
  ) async {
    final api = await begin(tester, foreign: true);
    expect(api.launched, isEmpty);
    expect(api.retired, ['local-handle']);
    expect(find.textContaining('无法开始配对'), findsOneWidget);
  });
  testWidgets(
    'browser round trip clears proof without authorizing or revoking the pending login',
    (tester) async {
      final api = await begin(tester);
      expect(api.launched, hasLength(1));
      await tester.enterText(code, 'not-a-secret');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pumpAndSettle();
      expect(code, findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(code).controller!.text, isEmpty);
      expect(api.retired, isEmpty);
      expect(api.grants, isEmpty);
      await tester.pump(const Duration(minutes: 8));
      await tester.pumpAndSettle();
      expect(api.retired, ['local-handle']);
      expect(find.textContaining('配对已超时'), findsOneWidget);
      expect(code, findsNothing);
    },
  );
  testWidgets('cancelling during exchange invalidates its eventual success', (
    tester,
  ) async {
    final api = await begin(tester);
    await approve(tester);
    expect(api.grants, ['local-handle']);
    expect(tester.widget<TextField>(code).controller!.text, isEmpty);
    await tester.tap(find.text('取消配对'));
    await tester.pump();
    api.confirm.complete(300);
    await tester.pumpAndSettle();
    expect(api.retired, ['local-handle']);
    expect(find.textContaining('已连接个人'), findsNothing);
    expect(find.textContaining('本机配对已断开'), findsOneWidget);
  });
  testWidgets('authorization expiry clears the handle even without a query', (
    tester,
  ) async {
    final api = await begin(tester);
    await approve(tester);
    api.confirm.complete(30);
    await tester.pumpAndSettle();
    expect(find.text('断开授权'), findsOneWidget);
    await tester.pump(const Duration(seconds: 31));
    await tester.pumpAndSettle();
    expect(find.text('断开授权'), findsNothing);
    expect(api.retired, ['local-handle']);
    expect(find.textContaining('授权已到期'), findsOneWidget);
  });
  testWidgets(
    'disconnecting a paired account leaves the pending local operation and draft untouched',
    (tester) async {
      final fixture = agent.FixtureCommands();
      final local = AgentController(
        fixture,
        serviceDirectory: () async => '/private/fixture-service',
      );
      addTearDown(local.dispose);
      await local.connect();
      final account = await begin(tester, local: local);
      await approve(tester);
      account.confirm.complete(400);
      await tester.pumpAndSettle();
      const task = 'read proof.txt locally';
      final prompt = find.byKey(const ValueKey('personal-task-prompt'));
      await tester.enterText(prompt, task);
      await local.start(agent.workspace.workspaceId, task);
      await tester.pumpAndSettle();
      final pending = local.view!.pending.single;
      final originalId = local.runId;
      final disconnect = find.text('断开授权');
      await tester.ensureVisible(disconnect);
      await tester.pumpAndSettle();
      await tester.tap(disconnect);
      await tester.pumpAndSettle();
      expect(account.retired, ['local-handle']);
      expect(disconnect, findsNothing);
      expect(tester.widget<TextField>(prompt).controller!.text, task);
      expect(local.runId, originalId);
      expect(local.view!.pending.single.operationId, pending.operationId);
      expect(fixture.approved, isFalse);
      await local.approveFirst();
      await tester.pumpAndSettle();
      expect(local.view!.phase, 'completed');
      expect(local.view!.finalText, 'fixture result');
      expect(fixture.events.where((e) => e == 'approve'), hasLength(1));
    },
  );

  testWidgets('no false confirmation when disconnect is offline', (
    tester,
  ) async {
    final api = await begin(tester);
    await approve(tester);
    api.confirm.complete(400);
    await tester.pumpAndSettle();
    api.offline = true;
    await tester.tap(find.text('断开授权'));
    await tester.pumpAndSettle();
    expect(api.retired, ['local-handle']);
    expect(find.textContaining('尚未确认'), findsOneWidget);
    expect(find.text('断开授权'), findsNothing);
  });
}
