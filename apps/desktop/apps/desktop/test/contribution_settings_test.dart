import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/contribution_settings.dart';
import 'package:orange_desktop/personal_identity.dart';
import 'package:orange_desktop/src/rust/api/personal_supply.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class _Prices implements RustLibApi {
  String user = 'user';
  String version = '3';
  final calls = <String?>[];
  Completer<SupplyRates>? pending;
  @override
  Future<SupplyRates> crateApiPersonalSupplyReadSupplyRates({
    required String handle,
    required String pairingHandle,
    required String nodeId,
    required String modality,
    String? after,
  }) async {
    calls.add(after);
    if (pending != null) return pending!.future;
    final text = modality == 'text';
    return SupplyRates(
      nodeId: nodeId,
      nodeVersion: version,
      userId: user,
      ownerId: 'owner',
      modality: modality,
      data: [
        SupplyRate(
          priceVersion: 'price',
          profile: 'profile',
          model: 'reviewed',
          revision: '8',
          feeBps: 2000,
          firstRate: '2000',
          outputRate: text ? '6000' : '0',
          minimumFirst: '0',
          minimumOutput: '0',
          meets: true,
        ),
      ],
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Prices api;
  final problems = <String>[];
  final windows = <SupplyWindowUpdate>[];
  final floors = <SupplyFloorUpdate>[];
  setUp(() {
    api = _Prices();
    problems.clear();
    windows.clear();
    floors.clear();
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
  });

  Future<void> open(
    WidgetTester t, {
    String revision = '4',
    String state = 'on_battery',
  }) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ContributionSettings(
              key: ValueKey(revision),
              person: (userId: 'user', ownerId: 'owner'),
              handle: 'host',
              pairing: 'local',
              busy: false,
              onInvalid: problems.add,
              onWindow: windows.add,
              onFloor: floors.add,
              device: SupplyDevice(
                nodeId: 'device',
                nodeVersion: '3',
                region: 'jp',
                nodeState: 'online',
                connection: 'live',
                occupancy: 'idle',
                mode: 'enabled',
                revision: '1',
                ready: false,
                canResume: false,
                settings: SupplySettings(
                  localState: state,
                  zone: 'Asia/Tokyo',
                  days: 1,
                  startMinute: 1320,
                  endMinute: 120,
                  windowOpen: false,
                  revision: revision,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await t.pump();
  }

  Future<void> tap(WidgetTester t, String label) async {
    final text = find.text(label);
    final chip = find.ancestor(of: text, matching: find.byType(FilterChip));
    final f = chip.evaluate().isEmpty ? text : chip;
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pumpAndSettle();
  }

  Future<void> enter(WidgetTester t, String field, String value) async {
    final f = find.byKey(ValueKey('gate-$field-device'));
    await t.ensureVisible(f);
    await t.enterText(f, value);
    await t.pump();
  }

  testWidgets(
    'weekly overnight draft has explicit confirmation and rejects empty days',
    (t) async {
      await open(t);
      expect(find.textContaining('未接交流电'), findsOneWidget);
      expect(find.textContaining('次日 02:00'), findsOneWidget);
      expect(api.calls, isEmpty);
      await tap(t, '编辑接单时段');
      await tap(t, '周一');
      await tap(t, '核对时段');
      expect(find.textContaining('至少选择'), findsOneWidget);
      await tap(t, '周日');
      await enter(t, 'from', '24:00');
      await tap(t, '核对时段');
      expect(find.textContaining('起止时间需要不同'), findsOneWidget);
      await enter(t, 'from', '23:30');
      await enter(t, 'zone', 'UTC+9');
      await tap(t, '核对时段');
      expect(find.textContaining('请输入 UTC'), findsOneWidget);
      await enter(t, 'zone', 'America/New_York');
      await tap(t, '核对时段');
      expect(windows, isEmpty);
      expect(find.textContaining('周日 · 23:30 至 次日 02:00'), findsOneWidget);
      await tap(t, '确认接单时段');
      expect(windows.single.days, 64);
      expect(windows.single.expectedRevision, '4');
      expect(windows.single.nodeVersion, '3');
      expect(windows.single.startMinute, 1410);
    },
  );
  testWidgets(
    'removing the window needs consent and stale confirmation disappears',
    (t) async {
      await open(t, state: 'idle_unavailable');
      expect(find.textContaining('自动接单已阻止'), findsOneWidget);
      await tap(t, '编辑接单时段');
      await tap(t, '取消时段限制');
      await open(t, revision: '5');
      expect(find.text('确认接单时段'), findsNothing);
      expect(windows, isEmpty);
      await tap(t, '编辑接单时段');
      await tap(t, '取消时段限制');
      await tap(t, '确认接单时段');
      expect(windows.single.days, 0);
      expect(windows.single.zone, 'UTC');
      expect(windows.single.expectedRevision, '5');
    },
  );
  testWidgets(
    'canonical net credits, no rounding or currency conversion, both dimensions',
    (t) async {
      await open(t);
      await tap(t, '文本净价');
      await tap(t, '编辑最低净价');
      for (final bad in ['00', '-5', '1.0', '9223372036854775808']) {
        await enter(t, 'first', bad);
        await tap(t, '核对净价');
        expect(find.textContaining('非负整数'), findsOneWidget);
      }
      await enter(t, 'first', '9007199254740993');
      await enter(t, 'output', '4801');
      await tap(t, '核对净价');
      expect(floors, isEmpty);
      await tap(t, '确认最低净价');
      expect(floors.single.minimumFirst, '9007199254740993');
      expect(floors.single.minimumOutput, '4801');
      expect(floors.single.expectedRevision, '8');
    },
  );
  testWidgets('price reads are scoped to the same identity and node version', (
    t,
  ) async {
    await open(t);
    api.user = 'other';
    await tap(t, '文本净价');
    expect(problems, [accountConflict]);
    expect(find.textContaining('reviewed'), findsNothing);
    api.user = 'user';
    api.version = '4';
    await tap(t, '转写净价');
    expect(find.textContaining('设备版本已变化'), findsOneWidget);
    expect(find.textContaining('reviewed'), findsNothing);
  });
  testWidgets('transcription is per minute and cannot set an output price', (
    t,
  ) async {
    await open(t);
    await tap(t, '转写净价');
    await tap(t, '编辑最低净价');
    expect(find.byKey(const ValueKey('gate-output-device')), findsNothing);
    await enter(t, 'first', '91');
    await tap(t, '核对净价');
    await tap(t, '确认最低净价');
    expect(floors.single.minimumFirst, '91');
    expect(floors.single.minimumOutput, '0');
    expect(floors.single.modality, 'transcription');
  });
  testWidgets('late prices are not rendered after disposal', (t) async {
    await open(t);
    final pending = Completer<SupplyRates>();
    api.pending = pending;
    await t.tap(find.text('文本净价'));
    await t.pump();
    await t.pumpWidget(const SizedBox.shrink());
    pending.completeError(StateError('private'));
    await t.pump();
    expect(t.takeException(), isNull);
    expect(problems, isEmpty);
  });
}
