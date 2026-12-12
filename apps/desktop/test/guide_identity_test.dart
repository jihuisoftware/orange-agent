import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_account_area.dart';
import 'package:orange_desktop/personal_account_panel.dart';
import 'package:orange_desktop/personal_identity.dart';
import 'package:orange_desktop/src/rust/api/account.dart';
import 'package:orange_desktop/src/rust/api/personal_jobs.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class DeferredReads implements RustLibApi {
  final wallets = <Completer<RemoteWalletView>>[];
  final jobs = <Completer<PersonalJobStatus>>[];
  @override
  Future<PersonalApiEndpoint> crateApiAccountPersonalApiEndpoint({
    required String handle,
  }) async => const PersonalApiEndpoint(
    origin: 'https://localhost',
    allowLocalDevelopmentCertificate: false,
  );
  @override
  Future<RemoteWalletView> crateApiAccountReadPersonalWallet({
    required String handle,
    required String credential,
    String? localCertificatePem,
  }) {
    final reply = Completer<RemoteWalletView>();
    wallets.add(reply);
    return reply.future;
  }

  @override
  Future<PersonalJobStatus> crateApiPersonalJobsReadPersonalJob({
    required String handle,
    required String credential,
    String? localCertificatePem,
    String? jobId,
  }) {
    final reply = Completer<PersonalJobStatus>();
    jobs.add(reply);
    return reply.future;
  }

  @override
  Future<void> crateApiPersonalJobsClearPersonalJobRead({
    required String handle,
  }) async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const wallet = RemoteWalletView(
    userId: 'user-a',
    ownerId: 'owner-a',
    gift: '81234',
    earned: '0',
    purchased: '0',
    reservedGift: '0',
    reservedEarned: '0',
    reservedPurchased: '0',
    pendingEarned: '0',
  );
  PersonalJobStatus job({String owner = 'owner-a', String user = 'user-a'}) =>
      PersonalJobStatus(
        ownerId: owner,
        userId: user,
        jobId: 'task-private',
        executionState: 'succeeded',
        settlementState: 'settled',
        reserved: '500',
        charge: '17839',
        version: '3',
      );
  Finder byId(String key) => find.byKey(ValueKey(key));
  final key = GlobalKey<PersonalAccountAreaState>();
  Future<DeferredReads> setup(WidgetTester tester) async {
    final api = DeferredReads();
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    await tester.binding.setSurfaceSize(const Size(820, 1450));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PersonalAccountArea(key: key, handle: 'h'),
          ),
        ),
      ),
    );
    key.currentState!.openScope(PersonalReadScope.wallet);
    key.currentState!.showRecovery();
    await tester.pumpAndSettle();
    expect(api.jobs, isEmpty);
    expect(api.wallets, isEmpty);
    await tester.enterText(byId('personal-account-key'), 'wallet');
    await tester.enterText(byId('job-grant'), 'job');
    await tester.pump();
    await tester.tap(find.text('读取账户'));
    await tester.tap(find.text('查询原作业'));
    await tester.pump();
    return api;
  }

  testWidgets(
    'same owner and user may see both reads and all data disappears on background',
    (tester) async {
      final api = await setup(tester);
      api.wallets.single.complete(wallet);
      api.jobs.single.complete(job());
      await tester.pumpAndSettle();
      expect(find.textContaining('81234'), findsOneWidget);
      expect(find.textContaining('17839'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == '作业归属账户 owner-a',
        ),
        findsOneWidget,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pumpAndSettle();
      expect(find.text('窗口未激活，账户信息已隐藏。'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.textContaining('81234'), findsNothing);
      expect(find.textContaining('17839'), findsNothing);
      expect(
        find.byWidgetPredicate(
          (w) => w is SelectableText && (w.data?.contains('owner-a') ?? false),
        ),
        findsNothing,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(api.wallets, hasLength(1));
      expect(api.jobs, hasLength(1));
    },
  );
  testWidgets(
    'delayed foreign job cannot join a visible wallet and is not polled',
    (tester) async {
      final api = await setup(tester);
      api.wallets.single.complete(wallet);
      await tester.pump();
      api.jobs.single.complete(job(owner: 'owner-b'));
      await tester.pumpAndSettle();
      expect(find.text(accountConflict), findsOneWidget);
      expect(find.textContaining('17839'), findsNothing);
      expect(find.textContaining('81234'), findsOneWidget);
      expect(
        tester.widget<TextField>(byId('job-grant')).controller!.text,
        isEmpty,
      );
      await tester.pump(const Duration(seconds: 6));
      expect(api.jobs, hasLength(1));
      expect(api.wallets, hasLength(2));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'matching owner alone cannot display another submitter’s balance',
    (tester) async {
      final api = await setup(tester);
      api.jobs.single.complete(job(user: 'user-b'));
      await tester.pump();
      api.wallets.single.complete(wallet);
      await tester.pumpAndSettle();
      expect(find.text(accountConflict), findsOneWidget);
      expect(find.textContaining('81234'), findsNothing);
      expect(find.textContaining('17839'), findsOneWidget);
      expect(
        tester.widget<TextField>(byId('personal-account-key')).controller!.text,
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'opening earnings invalidates a pending wallet and removes its key',
    (tester) async {
      final api = await setup(tester);
      key.currentState!.openScope(PersonalReadScope.earnings);
      api.wallets.single.complete(wallet);
      api.jobs.single.complete(job());
      await tester.pumpAndSettle();
      expect(find.textContaining('81234'), findsNothing);
      expect(find.textContaining('17839'), findsOneWidget);
      expect(
        tester
            .widget<DropdownButton<String>>(byId('personal-account-scope'))
            .value,
        'earnings',
      );
      expect(
        tester.widget<TextField>(byId('personal-account-key')).controller!.text,
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
