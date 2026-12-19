import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_node_panel.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

// No device or network. The picker and FRB stand-ins record the approval boundary.
class _Reviews implements RustLibApi {
  final reviewed = <String>[];
  final discarded = <String>[];
  final sent = <String>[];
  final picker = Completer<String?>();
  Completer<void>? gate;
  bool wrongPurpose = false;
  @override
  Future<List<OwnedDevice>> crateApiOwnedNodeListOwnedDevices({
    required String handle,
  }) async => [];
  @override
  Future<OwnedReview> crateApiOwnedNodeReviewOwnedModelPair({
    required String handle,
    required String offerJson,
  }) async {
    reviewed.add(offerJson);
    await gate?.future;
    return OwnedReview(
      reviewId: 'fresh',
      digest: 'test-digest',
      question: wrongPurpose ? 'unexpected text' : null,
      device: 'fingerprint',
      peer: 'test',
      endpoint: 'https://127.0.0.1:43138',
      backend: 'cpu-llama.cpp',
      modelSha256: 'fixture',
      expiresUnix: '${DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60}',
    );
  }

  @override
  Future<void> crateApiOwnedNodeDiscardOwnedReview({
    required String handle,
    required String reviewId,
  }) async {
    discarded.add(reviewId);
  }

  @override
  Future<void> crateApiOwnedNodeConfirmOwnedAction({
    required String handle,
    required String reviewId,
    required String digest,
  }) async {
    sent.add('$reviewId/$digest');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected bridge call');
}

void main() {
  const channel = MethodChannel('orange_agent/platform');
  const secret = 'private-offer-fixture';
  final open = find.text('自有设备推理');
  final pick = find.byKey(const ValueKey('owned-pair-file'));
  final confirm = find.text('确认联网配对');
  Future<_Reviews> setup(WidgetTester t) async {
    final api = _Reviews();
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'browseNearbyNodes') return <Object>[];
      expect(call.method, 'chooseOwnedPair');
      expect(call.arguments, isNull);
      return api.picker.future;
    });
    await t.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.macOS),
        home: const Scaffold(
          body: SingleChildScrollView(child: OwnedNodePanel(handle: 'host')),
        ),
      ),
    );
    await t.tap(open);
    await t.pumpAndSettle();
    await t.tap(pick);
    await t.pump();
    return api;
  }

  testWidgets(
    'file is reviewed privately, only the approved digest can connect',
    (t) async {
      final api = await setup(t);
      api.picker.complete(secret);
      await t.pumpAndSettle();
      expect(api.reviewed, [secret]);
      expect(find.textContaining(secret), findsNothing);
      expect(find.textContaining('fingerprint'), findsOneWidget);
      expect(api.sent, isEmpty);
      await t.ensureVisible(confirm);
      await t.tap(confirm);
      await t.pumpAndSettle();
      expect(api.sent, ['fresh/test-digest']);
      expect(confirm, findsNothing);
      expect(
        t.widget<TextField>(find.byType(TextField).first).controller!.text,
        isEmpty,
      );
    },
  );
  testWidgets('picker cancellation does not create a review', (t) async {
    final api = await setup(t);
    api.picker.complete(null);
    await t.pumpAndSettle();
    expect(api.reviewed, isEmpty);
    expect(api.sent, isEmpty);
    expect(confirm, findsNothing);
    expect(pick, findsOneWidget);
  });
  testWidgets('native errors never print offer or path', (t) async {
    final api = await setup(t);
    api.picker.completeError(
      PlatformException(code: 'PAIR_FILE_UNAVAILABLE', message: secret),
    );
    await t.pumpAndSettle();
    expect(find.textContaining('无法读取配对文件'), findsOneWidget);
    expect(find.textContaining(secret), findsNothing);
    expect(api.reviewed, isEmpty);
    expect(api.sent, isEmpty);
  });
  testWidgets('text approval cannot replace a file review', (t) async {
    final api = await setup(t);
    api.wrongPurpose = true;
    api.picker.complete(secret);
    await t.pumpAndSettle();
    expect(api.discarded, ['fresh']);
    expect(api.sent, isEmpty);
    expect(confirm, findsNothing);
    expect(find.text('仅批准本次发送'), findsNothing);
  });
  testWidgets('panel close rejects late file before review', (t) async {
    final api = await setup(t);
    await t.tap(open);
    await t.pump();
    api.picker.complete(secret);
    await t.pumpAndSettle();
    expect(api.reviewed, isEmpty);
    expect(api.sent, isEmpty);
  });
  testWidgets('background discards late reviews without connecting', (t) async {
    final api = await setup(t);
    api.gate = Completer<void>();
    api.picker.complete(secret);
    await t.pump();
    expect(api.reviewed, [secret]);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    api.gate!.complete();
    await t.pumpAndSettle();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(api.discarded, ['fresh']);
    expect(api.sent, isEmpty);
    expect(confirm, findsNothing);
  });
}
