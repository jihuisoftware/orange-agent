import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/local_txt_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/local_txt.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class Peer implements RustLibApi {
  final approvals = <String>[],
      cancellations = <String>[],
      turns = <TextTurn>[];
  bool unavailable = false;
  String location = 'local-only';
  String? unknown;
  Completer<TextHistory>? delayed;
  bool expired = false;
  String get expires => expired
      ? "0"
      : (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 120).toString();
  TextHistory get snapshot => TextHistory(
    path: 'a.txt',
    version: 'hash',
    source: 'orange note',
    turns: turns.toList(),
    uncertainRequest: unknown,
  );
  @override
  Future<TextReview> crateApiLocalTxtPreviewLocalTxt({
    required String handle,
    required HostWorkspaceRef workspace,
    required String relativePath,
    required String question,
    String? previous,
  }) async {
    expect(previous, turns.lastOrNull?.requestId);
    return TextReview(
      requestId: 'op-${turns.length}',
      reviewDigest: 'review',
      path: relativePath,
      version: 'hash',
      bytes: 11,
      content: 'orange note',
      question: question,
      modelId: 'local',
      modelName: '小模型',
      location: location,
      expiresUnix: expires,
      history: turns.toList(),
    );
  }

  @override
  Future<TextHistory> crateApiLocalTxtConfirmLocalTxt({
    required String handle,
    required HostWorkspaceRef workspace,
    required String requestId,
    required String reviewDigest,
    required bool confirmed,
  }) async {
    expect(confirmed, isTrue);
    expect(reviewDigest, 'review');
    approvals.add(requestId);
    if (delayed != null) return delayed!.future;
    turns.add(
      TextTurn(
        requestId: requestId,
        question: '问',
        answer: 'answer-$requestId',
        modelId: 'local',
        expiresUnix: expires,
      ),
    );
    return snapshot;
  }

  @override
  Future<void> crateApiLocalTxtCancelLocalTxt({
    required String handle,
    required String requestId,
  }) async {
    cancellations.add(requestId);
  }

  @override
  Future<TextHistory> crateApiLocalTxtInspectLocalTxt({
    required String handle,
    required HostWorkspaceRef workspace,
    required String relativePath,
  }) async {
    if (unavailable) {
      throw const BridgeError(
        code: 'TXT_SOURCE_CHANGED',
        correlationId: 'fixture',
      );
    }
    return snapshot;
  }

  @override
  Future<void> crateApiLocalTxtForgetLocalTxt({
    required String handle,
    required HostWorkspaceRef workspace,
    required String relativePath,
    required String version,
    required String lastRequest,
  }) async {
    expect(lastRequest, turns.last.requestId);
    turns.clear();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final peer = Peer();
  setUpAll(() => RustLib.initMock(api: peer));
  setUp(() {
    peer.approvals.clear();
    peer.cancellations.clear();
    peer.turns.clear();
    peer.unavailable = false;
    peer.expired = false;
    peer.location = 'local-only';
    peer.unknown = null;
    peer.delayed = null;
  });
  Future<void> tap(WidgetTester t, String label) async {
    final button = find.text(label);
    await t.ensureVisible(button);
    await t.tap(button);
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
  }

  Future<void> start(WidgetTester t) async {
    t.view.physicalSize = const Size(1000, 1400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: LocalTxtPanel(
              handle: 'handle',
              workspace: HostWorkspaceRef(
                workspaceId: 'work',
                permissionVersion: 'v1',
                sessionToken: 'session',
              ),
              directory: '/a',
              modelId: 'local',
            ),
          ),
        ),
      ),
    );
    await tap(t, '本机 TXT 问答');
    await t.enterText(find.byType(TextField).first, 'a.txt');
    await t.pump();
  }

  Future<void> preview(WidgetTester t) async {
    await t.enterText(find.byType(TextField).last, '问');
    await t.pump();
    await tap(t, '预览本次请求');
  }

  testWidgets('independent consent, source, follow-up and erase', (t) async {
    await start(t);
    await tap(t, '核对原文与记录');
    await preview(t);
    expect(find.text('orange note'), findsOneWidget);
    expect(find.textContaining('本机 · 小模型'), findsOneWidget);
    expect(peer.approvals, isEmpty);
    await tap(t, '拒绝');
    expect(peer.cancellations, ['op-0']);
    expect(peer.approvals, isEmpty);
    for (var i = 0; i < 2; i++) {
      await preview(t);
      expect(peer.approvals.length, i);
      await tap(t, '仅批准本次本机问答');
      expect(find.textContaining('answer-op-$i'), findsOneWidget);
    }
    await tap(t, '清除问答');
    await tap(t, '确认清除');
    expect(peer.turns, isEmpty);
    expect(find.textContaining('answer-op'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('unexpected location and revoked source fail closed', (t) async {
    await start(t);
    peer.location = 'remote';
    await preview(t);
    expect(find.text('仅批准本次本机问答'), findsNothing);
    peer.location = 'local-only';
    await preview(t);
    peer.unavailable = true;
    await t.pump(const Duration(seconds: 3));
    await t.pump();
    expect(find.text('orange note'), findsNothing);
    expect(find.text('仅批准本次本机问答'), findsNothing);
    expect(peer.approvals, isEmpty);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('cancel drops a late result and only queries uncertain intent', (
    t,
  ) async {
    await start(t);
    await preview(t);
    peer.delayed = Completer<TextHistory>();
    await tap(t, '仅批准本次本机问答');
    await tap(t, '取消推理');
    peer.delayed!.complete(peer.snapshot);
    await t.pump();
    expect(find.text('orange note'), findsNothing);
    peer.unknown = 'op-0';
    await tap(t, '核对原文与记录');
    expect(find.textContaining('原操作结果未知'), findsOneWidget);
    expect(find.text('预览本次请求'), findsNothing);
    expect(peer.approvals, ['op-0']);
    expect(peer.cancellations, ['op-0']);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('an expired review never enables an approval', (t) async {
    await start(t);
    peer.expired = true;
    await preview(t);
    expect(find.text('仅批准本次本机问答'), findsNothing);
    expect(peer.cancellations, ['op-0']);
    expect(peer.approvals, isEmpty);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets(
    'inactive session hides prompt and file, fresh approval required',
    (t) async {
      await start(t);
      await preview(t);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(find.text('仅批准本次本机问答'), findsNothing);
      expect(find.text('orange note'), findsNothing);
      expect(peer.cancellations, ['op-0']);
      expect(peer.approvals, isEmpty);
      await t.pumpWidget(const SizedBox());
    },
  );
}
