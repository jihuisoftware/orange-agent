import 'dart:async';

import 'personal_supply_test.dart' show SupplyApi;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_identity.dart';
import 'package:orange_desktop/personal_supply_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;
import 'package:orange_desktop/src/rust/api/personal_jobs.dart';
import 'package:orange_desktop/src/rust/api/personal_supply.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/supply_statement_view.dart';

const _cursor = '10854441-0279-4616-8c13-f3146cdd16b1';
const _amount = '9007199254740993';

StatementEntry entry(String state) {
  final earned = {'pending', 'review', 'on_hold', 'available'}.contains(state);
  return StatementEntry(
    reference: _cursor,
    category: {'failed', 'cancelled'}.contains(state)
        ? 'unsuccessful'
        : 'delivered',
    modality: 'text',
    state: state,
    recordedUnix: '1700000000',
    eligibleUnix: earned ? '1700086400' : null,
    releasedUnix: state == 'available' ? '1700086900' : null,
    units: earned
        ? '98'
        : {'reversed', 'unconfirmed'}.contains(state)
        ? null
        : '0',
  );
}

SupplyStatement statement({
  String user = 'user',
  String category = 'all',
  String? next,
  List<String> states = const ['pending'],
  String scope = 'supply:statement',
  bool withdrawable = false,
}) => SupplyStatement(
  userId: user,
  ownerId: 'owner',
  scope: scope,
  withdrawable: withdrawable,
  category: category,
  pending: _amount,
  reserved: '19',
  available: '7',
  data: states.map(entry).toList(),
  nextCursor: next,
);

class _Api extends SupplyApi {
  final queries = <({String category, String? after})>[];
  String user = 'user';
  bool withdrawable = false;
  Completer<SupplyStatement>? wait;
  String scope = 'supply:statement';
  @override
  Future<JobLogin> crateApiPersonalSupplyBeginSupplyLogin({
    required String handle,
    required SupplyAuthorization authorization,
    String? localCertificatePem,
  }) async {
    expect(authorization, SupplyAuthorization.statement);
    const id = '5f5d9997-e68a-428d-9638-d447f06b8352';
    return JobLogin(
      pairingId: id,
      pairingHandle: 'statement-local',
      loginUrl:
          'https://local.invalid/api/v1/auth/desktop-supply-statement?grant=$id&verifier=${"c" * 64}',
    );
  }

  @override
  Future<int> crateApiPersonalSupplyConfirmSupplyLogin({
    required String handle,
    required SupplyAuthorization authorization,
    required String pairingHandle,
    required String proof,
  }) async {
    expect(authorization, SupplyAuthorization.statement);
    return 60;
  }

  @override
  Future<SupplyStatement> crateApiPersonalSupplyReadSupplyStatement({
    required String handle,
    required String pairingHandle,
    required String category,
    String? after,
  }) async {
    queries.add((category: category, after: after));
    expect(pairingHandle, 'statement-local');
    if (revoked) {
      throw const BridgeError(
        code: 'ACCOUNT_KEY_INACTIVE',
        correlationId: 'not-for-display',
      );
    }
    if (wait != null) return wait!.future;
    return statement(
      user: user,
      category: category,
      scope: scope,
      withdrawable: withdrawable,
      next: after == null && category == 'all' ? _cursor : null,
      states: category == 'unsuccessful'
          ? ['failed', 'cancelled']
          : after == null
          ? ['pending']
          : ['available'],
    );
  }
}

void main() {
  test('page totals exclude reversals and uncertain receipts and never double count', () {
    StatementEntry row(String id, String state, String? units) =>
        StatementEntry(
          reference: id,
          category: 'delivered',
          modality: 'text',
          state: state,
          recordedUnix: '1700000000',
          units: units,
        );
    final settled = row('1', 'available', _amount);
    final result = SupplyTotals.summarize([
      settled,
      row('2', 'available', '3'),
      row('3', 'pending', '10'),
      row('4', 'on_hold', '7'),
      row('5', 'unconfirmed', null),
      row('6', 'reversed', null),
      row('7', 'zero', '0'),
    ])!;
    expect(result.released.toString(), '9007199254740996');
    expect(result.awaiting, BigInt.from(17));
    expect(result.delivered, 5);
    expect(result.reversed, 1);
    expect(result.unconfirmed, 1);
    expect(SupplyTotals.summarize([settled, settled]), isNull);
    expect(SupplyTotals.summarize([row('8', 'reversed', '9')]), isNull);
  });
  Future<void> tap(WidgetTester t, String label) async {
    final f = find.text(label);
    await t.ensureVisible(f);
    await t.tap(f);
    await t.pump();
    await t.pump();
  }

  Future<_Api> start(WidgetTester t, {bool conflict = false}) async {
    final api = _Api();
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    const channel = MethodChannel('orange_agent/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'openPersonalJobLogin');
      expect(call.arguments, contains('/auth/desktop-supply-statement?grant='));
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PersonalSupplyPanel(
              handle: 'local',
              otherIdentity: () =>
                  conflict ? (userId: 'other', ownerId: 'owner') : null,
            ),
          ),
        ),
      ),
    );
    await tap(t, '个人供给设备');
    await t.pumpAndSettle();
    await tap(t, '查看收益与失败任务');
    expect(api.queries, isEmpty);
    await t.enterText(find.byKey(const ValueKey('supply-proof')), 'e' * 32);
    await t.pump();
    await tap(t, '确认账单只读授权');
    await t.pumpAndSettle();
    expect(api.reads, 0);
    expect(api.writes, isEmpty);
    return api;
  }

  testWidgets('wallet buckets are independent of release history and filters', (
    t,
  ) async {
    final api = await start(t);
    expect(find.text('7 微积分'), findsOneWidget);
    expect(find.text('$_amount 微积分'), findsOneWidget);
    expect(find.text('19 微积分'), findsOneWidget);
    expect(find.textContaining('不可提现'), findsOneWidget);
    expect(find.text('暂停接单'), findsNothing);
    await tap(t, '下一页明细');
    expect(api.queries.last.after, _cursor);
    expect(find.text('已入账'), findsOneWidget);
    expect(find.text('7 微积分'), findsOneWidget);
    await tap(t, '上一页明细');
    expect(api.queries.last.after, isNull);
    await tap(t, '失败与取消');
    expect(api.queries.last, (category: 'unsuccessful', after: null));
    expect(find.text('执行失败'), findsOneWidget);
    expect(find.text('已取消'), findsOneWidget);
    expect(find.text('0 微积分'), findsNWidgets(2));
    expect(find.text('上一页明细'), findsNothing);
    await tap(t, '断开账单授权');
    expect(find.byType(SupplyStatementView), findsNothing);
    expect(api.retired, ['local']);
  });

  testWidgets('foreign account refuses even the first result', (t) async {
    final api = await start(t, conflict: true);
    expect(find.text(accountConflict), findsOneWidget);
    expect(api.retired, ['local']);
    expect(find.byType(SupplyStatementView), findsNothing);
  });

  for (final reason in ['owner', 'scope', 'withdrawal', 'revoked', 'offline']) {
    testWidgets('refresh clears prior balance after $reason', (t) async {
      final api = await start(t);
      switch (reason) {
        case 'owner':
          api.user = 'other';
        case 'scope':
          api.scope = 'supply:manage';
        case 'withdrawal':
          api.withdrawable = true;
        case 'revoked':
          api.revoked = true;
        case 'offline':
          api.wait = Completer<SupplyStatement>();
      }
      await t.pump(const Duration(seconds: 5));
      if (reason == 'offline') {
        await t.pump(const Duration(seconds: 6));
        api.wait!.complete(statement());
      }
      await t.pumpAndSettle();
      expect(find.byType(SupplyStatementView), findsNothing);
      expect(find.textContaining('not-for-display'), findsNothing);
      if (reason == 'offline') await tap(t, '断开账单授权');
      expect(api.retired, ['local']);
    });
  }
  testWidgets('backgrounding during paging cannot restore a late statement', (
    t,
  ) async {
    final api = await start(t);
    api.wait = Completer<SupplyStatement>();
    await tap(t, '下一页明细');
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    api.wait!.complete(statement(states: ['available']));
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(find.byType(SupplyStatementView), findsNothing);
    expect(api.retired, ['local']);
  });

  testWidgets(
    'unverified and reversed rows have no fabricated income; maturity is not release',
    (t) async {
      await t.binding.setSurfaceSize(const Size(340, 520));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SupplyStatementView(
                page: statement(
                  states: [
                    'review',
                    'on_hold',
                    'reversed',
                    'unconfirmed',
                    'zero',
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.text('等待复核'), findsOneWidget);
      expect(find.text('暂缓入账'), findsOneWidget);
      expect(find.textContaining('尚不可消费'), findsOneWidget);
      expect(find.text('结算已冲正'), findsOneWidget);
      expect(find.text('记录待核实'), findsOneWidget);
      expect(find.text('0 微积分'), findsOneWidget);
      expect(find.text('已入账'), findsNothing);
      expect(t.takeException(), isNull);
    },
  );
}
