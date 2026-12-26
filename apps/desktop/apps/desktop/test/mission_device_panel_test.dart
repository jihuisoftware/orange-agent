import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/mission_driver.dart';
import 'package:orange_desktop/mission_panel.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/src/rust/api/collaboration.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class _Driver extends MissionDriver {
  _Driver() : super('test');
  @override
  Future<void> refresh({bool retry = false}) async {}
  @override
  Future<void> browse() async {}
}

class _Gateway implements RustLibApi {
  int reviews = 0, approved = 0, discarded = 0, reads = 0;
  Mission record(String revision) {
    final pending = revision == 'pending', done = revision == 'settled';
    return Mission(
      id: 'goal',
      revision: revision,
      modelId: 'owned-9b:peer',
      modelLabel: '9B',
      approval: 'fixture',
      state: pending ? 'uncertain' : 'active',
      startUnix: '1',
      expiresUnix: '2000000000',
      plan: const MissionPlan(
        objective: 'Label',
        assignments: [
          AgentAssignment(
            slot: 'a',
            role: 'writer',
            instruction: 'Draft',
            inputs: [],
            requiredText: '',
            forbiddenText: '',
            limit: 64,
            repairOnce: false,
          ),
          AgentAssignment(
            slot: 'b',
            role: 'editor',
            instruction: 'Edit',
            inputs: ['a'],
            requiredText: 'OK',
            forbiddenText: '',
            limit: 64,
            repairOnce: false,
          ),
        ],
        budget: 128,
        automatic: false,
        delaySeconds: 0,
        windowSeconds: 900,
      ),
      progress: [
        AgentProgress(
          state: done
              ? 'passed'
              : pending
              ? 'uncertain'
              : 'ready',
          spent: approved * 64,
          estimated: done,
          attempts: approved,
          request: approved > 0 ? 'step2' : null,
          output: done ? 'Draft result' : null,
        ),
        AgentProgress(
          state: done
              ? 'ready'
              : pending
              ? 'blocked'
              : 'waiting',
          spent: 0,
          estimated: false,
          attempts: 0,
        ),
      ],
      mergeConflicts: const [],
      spent: approved * 64,
    );
  }

  @override
  Future<Mission> crateApiCollaborationLoadMissionRevision({
    required String handle,
    required String id,
    required String revision,
  }) async => record(revision);
  @override
  Future<OwnedReview> crateApiCollaborationReviewDeviceAssignment({
    required String handle,
    required String id,
    required String revision,
  }) async => OwnedReview(
    reviewId: 'step${++reviews}',
    digest: 'approved-$reviews',
    device: 'device',
    peer: 'peer',
    endpoint: 'https://127.0.0.1:1234',
    backend: 'nvidia-llama.cpp',
    modelSha256: LocalWeights.nine,
    expiresUnix: '4000000000',
    question: 'Send exactly this text',
    outputLimit: 64,
  );
  @override
  Future<void> crateApiOwnedNodeDiscardOwnedReview({
    required String handle,
    required String reviewId,
  }) async {
    expect(reviewId, 'step1');
    discarded++;
  }

  @override
  Future<void> crateApiOwnedNodeConfirmOwnedAction({
    required String handle,
    required String reviewId,
    required String digest,
  }) async {
    expect(reviewId, 'step2');
    expect(digest, 'approved-2');
    approved++;
    throw const BridgeError(
      code: 'OWNED_UNCONFIRMED',
      correlationId: 'fixture',
    );
  }

  @override
  Future<Mission> crateApiCollaborationLoadMission({
    required String handle,
    required String id,
  }) async => record('pending');
  @override
  Future<Mission> crateApiCollaborationSyncDeviceAssignment({
    required String handle,
    required String id,
    required String revision,
  }) async {
    expect(revision, 'pending');
    reads++;
    return record('settled');
  }

  @override
  dynamic noSuchMethod(Invocation i) =>
      throw StateError('unexpected ${i.memberName}');
}

void main() {
  testWidgets(
    'preview cancel sends nothing and a lost acknowledgement polls only the committed assignment',
    (t) async {
      final api = _Gateway();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      final driver = _Driver();
      addTearDown(driver.dispose);
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: MissionPanel(
                driver: driver,
                close: () {},
                initial: (id: 'goal', revision: 'start'),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      Future<void> preview() async {
        final button = find.text('预览下一步发送内容');
        await t.ensureVisible(button);
        await t.pumpAndSettle();
        await t.tap(button);
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        expect(find.text('Send exactly this text'), findsOneWidget);
      }

      await preview();
      await t.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('返回'),
        ),
      );
      await t.pumpAndSettle();
      expect((api.approved, api.discarded), (0, 1));
      await preview();
      await t.tap(find.byKey(const ValueKey('mission-device-send')));
      await t.pumpAndSettle();
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.text('预览下一步发送内容'), findsOneWidget);
      expect((api.reviews, api.approved, api.reads), (2, 1, 1));
    },
  );
}
