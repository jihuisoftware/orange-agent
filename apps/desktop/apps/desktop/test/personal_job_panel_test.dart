import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/personal_job_panel.dart';
import 'package:orange_desktop/src/rust/api/account.dart';
import 'package:orange_desktop/src/rust/api/personal_jobs.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class JobApi implements RustLibApi {
  final reads = <Completer<PersonalJobStatus>>[];
  final jobs = <String?>[];
  final cancelled = <String>[];
  @override
  Future<PersonalApiEndpoint> crateApiAccountPersonalApiEndpoint({
    required String handle,
  }) async => const PersonalApiEndpoint(
    origin: 'https://localhost',
    allowLocalDevelopmentCertificate: false,
  );
  @override
  Future<PersonalJobStatus> crateApiPersonalJobsReadPersonalJob({
    required String handle,
    required String credential,
    String? localCertificatePem,
    String? jobId,
  }) {
    jobs.add(jobId);
    final read = Completer<PersonalJobStatus>();
    reads.add(read);
    return read.future;
  }

  @override
  Future<void> crateApiPersonalJobsClearPersonalJobRead({
    required String handle,
  }) async {
    cancelled.add(handle);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final grant = find.byKey(const ValueKey('job-grant'));
  const status = PersonalJobStatus(
    userId: 'alice',
    ownerId: 'owner',
    jobId: 'prior',
    executionState: 'succeeded',
    settlementState: 'settled',
    reserved: '500',
    charge: '122',
    version: '2',
  );
  Widget app(String handle) => MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(child: PersonalJobPanel(handle: handle)),
    ),
  );
  Future<JobApi> start(WidgetTester tester) async {
    final api = JobApi();
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    await tester.pumpWidget(app('first'));
    await tester.tap(find.text('恢复个人远程作业'));
    await tester.pumpAndSettle();
    await tester.enterText(grant, 'fixture-key');
    await tester.pump();
    await tester.tap(find.text('查询原作业'));
    await tester.pump();
    expect(api.jobs, [null]);
    return api;
  }

  testWidgets('late responses cannot outlive a changed key or host', (
    tester,
  ) async {
    final api = await start(tester);
    await tester.enterText(grant, 'replacement');
    api.reads.single.complete(status);
    await tester.pump();
    expect(find.textContaining('122'), findsNothing);
    await tester.tap(find.text('查询原作业'));
    await tester.pump();
    await tester.pumpWidget(app('second'));
    api.reads.last.complete(status);
    await tester.pumpAndSettle();
    expect(find.textContaining('122'), findsNothing);
    expect(tester.widget<TextField>(grant).controller!.text, isEmpty);
    expect(api.cancelled, ['first', 'first']);
    await tester.pump(const Duration(seconds: 10));
    expect(api.reads, hasLength(2));
  });
  testWidgets(
    'refresh pins the prior job and clears all amounts on disconnect',
    (tester) async {
      final api = await start(tester);
      api.reads.single.complete(status);
      await tester.pumpAndSettle();
      expect(find.textContaining('122'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      expect(api.jobs, [null, 'prior']);
      api.reads.last.completeError(StateError('transport'));
      await tester.pumpAndSettle();
      expect(find.textContaining('122'), findsNothing);
      expect(find.textContaining('没有提交新订单'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      expect(api.reads, hasLength(2));
    },
  );
  testWidgets(
    'background clears grant and blocks replies until a fresh login',
    (tester) async {
      final api = await start(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      api.reads.single.complete(status);
      await tester.pumpAndSettle();
      expect(find.textContaining('122'), findsNothing);
      expect(grant, findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(grant).controller!.text, isEmpty);
      expect(api.cancelled, ['first']);
      expect(api.reads, hasLength(1));
    },
  );
}
