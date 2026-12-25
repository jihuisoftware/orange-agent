import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owner_sharing.dart';
import 'package:orange_desktop/src/rust/api/personal_supply.dart';

void main() {
  test('sandbox examples conserve fee and match domain rounding', () {
    SharingRate price(String a, String b) => SharingRate(
      rateGroup: 'group',
      nodeId: 'node',
      region: 'us',
      modelVersion: 'small',
      modelSha256: 'model',
      priceVersion: 'base',
      inputPrice: a,
      outputPrice: b,
      outputLimit: 128,
      feeBps: 200,
      basis: 'test',
    );
    final sample = sharingExample(
      price('2000', '6000'),
      input: 512,
      output: 128,
    );
    expect(sample.charge, BigInt.from(1792));
    expect(sample.fee, BigInt.from(35));
    expect(sample.provider + sample.fee, sample.charge);
    expect(
      sharingExample(price('1', '1'), input: 1, output: 1).charge,
      BigInt.two,
    );
    expect(
      sharingExample(
        price('9007199254740993', '0'),
        input: 1000,
        output: 0,
      ).charge.toString(),
      '9007199254740993',
    );
    expect(
      () => sharingExample(
        price('9223372036854775807', '1'),
        input: 1000,
        output: 1,
      ),
      throwsFormatException,
    );
    expect(
      () => sharingExample(price('1', '1'), input: 1, output: 129),
      throwsFormatException,
    );
  });

  final page = OwnerSharing(
    userId: 'supplier',
    ownerId: 'owner',
    trialUntil: 7200,
    observedUnix: 100,
    moreRates: false,
    rates: [
      SharingRate(
        nodeId: 'node',
        region: 'jp',
        modelVersion: 'small',
        modelSha256: 'a' * 64,
        priceVersion: 'zero',
        rateGroup: 'a' * 64,
        inputPrice: '0',
        outputPrice: '0',
        feeBps: 0,
        outputLimit: 32,
        basis: 'b' * 64,
      ),
    ],
    sources: const [
      SharedSource(
        source: 'friend_grant',
        sourceId: 'a',
        nodeId: 'node',
        buyer: 'friend',
        free: true,
        jobsLeft: 2,
        amountLeft: '0',
        endsUnix: 400,
      ),
      SharedSource(
        source: 'public_listing',
        sourceId: 'b',
        nodeId: 'node',
        free: false,
        jobsLeft: 3,
        amountLeft: '70',
        endsUnix: 400,
      ),
    ],
  );
  Future<List<SharingIntent>> start(
    WidgetTester t, [
    OwnerSharing? data,
  ]) async {
    final writes = <SharingIntent>[];
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: OwnerSharingEditor(
              page: data ?? page,
              onConfirm: writes.add,
            ),
          ),
        ),
      ),
    );
    return writes;
  }

  Future<void> tap(WidgetTester t, Finder finder) async {
    await t.ensureVisible(finder);
    await t.pumpAndSettle();
    await t.tap(finder);
    await t.pumpAndSettle();
  }

  testWidgets(
    'publishing free capacity requires a distinct, explicit confirmation',
    (t) async {
      final changes = await start(t);
      await tap(t, find.text('公开挂牌'));
      await tap(t, find.byKey(const ValueKey('sharing-preview')));
      expect(changes, isEmpty);
      expect(find.textContaining('试点内的其他个人用户'), findsOneWidget);
      await tap(t, find.text('确认免费公开挂牌'));
      expect(changes.single.confirmed, true);
      expect(changes.single.action, 'publish');
      expect(changes.single.buyer, isNull);
      expect(changes.single.approveFree, true);
      expect(changes.single.maxCredits, '0');
    },
  );
  testWidgets(
    'two approved paid rates require review and matching execution group',
    (t) async {
      SharingRate paid(String version, int input, {String group = 'a'}) =>
          SharingRate(
            nodeId: 'node',
            region: 'jp',
            modelVersion: 'small',
            modelSha256: 'a' * 64,
            priceVersion: version,
            inputPrice: '$input',
            outputPrice: '20',
            feeBps: 200,
            outputLimit: 32,
            rateGroup: group * 64,
            basis: 'c' * 64,
          );
      final changes = await start(
        t,
        OwnerSharing(
          userId: 'supplier',
          ownerId: 'owner',
          trialUntil: 7200,
          observedUnix: 100,
          moreRates: false,
          rates: [
            paid('base', 10),
            paid('peak', 15),
            paid('other', 25, group: 'z'),
          ],
          sources: const [],
        ),
      );
      await tap(t, find.text('公开挂牌'));
      await tap(t, find.byType(DropdownButtonFormField<SharingRate>));
      await tap(t, find.textContaining(' · base').last);
      await tap(t, find.text('固定费率'));
      expect(find.textContaining('高档 25'), findsNothing);
      await tap(t, find.textContaining('高档 15').last);
      await t.enterText(find.byType(TextField).last, '800');
      await tap(t, find.byKey(const ValueKey('sharing-preview')));
      expect(changes, isEmpty);
      expect(find.textContaining('自动定价 · 高档 peak'), findsOneWidget);
      expect(find.textContaining('15 分钟'), findsOneWidget);
      expect(find.textContaining('试算 · base'), findsOneWidget);
      expect(find.textContaining('供给方 16 测试微积分'), findsOneWidget);
      await tap(t, find.byKey(const ValueKey('sharing-confirm')));
      expect(changes.single.rate?.priceVersion, 'base');
      expect(changes.single.peakRate?.priceVersion, 'peak');
      expect(changes.single.approveFree, isFalse);
    },
  );
  testWidgets('withdrawing a friend retains the separate public listing', (
    t,
  ) async {
    final changes = await start(t);
    await tap(t, find.text('移除好友授权'));
    expect(changes, isEmpty);
    expect(find.textContaining('仍可通过公共算力下单'), findsOneWidget);
    await tap(t, find.byKey(const ValueKey('sharing-confirm')));
    expect(changes.single.action, 'withdraw');
    expect(changes.single.sourceId, 'a');
    expect(changes.single.rate, isNull);
  });
}
