import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

class _Routed extends _Gateway {
  int placed = 0;
  @override
  Mission record(String revision) {
    final base = super.record(revision);
    final pending = revision == 'pending', draft = revision == 'start';
    return Mission(
      id: base.id,
      revision: revision,
      plan: base.plan,
      modelId: draft ? 'unassigned' : 'routed',
      modelLabel: draft ? '待选择' : '分步批准',
      approval: 'snapshot-$revision',
      state: pending || revision == 'settled' ? base.state : 'draft',
      startUnix: base.startUnix,
      expiresUnix: base.expiresUnix,
      spent: base.spent,
      mergeConflicts: base.mergeConflicts,
      progress: base.progress,
      nextSlots: pending ? null : [revision == 'settled' ? 'b' : 'a'],
      placements: draft
          ? null
          : const [
              MissionPlacement(
                slot: 'a',
                modelId: 'owned-9b:peer',
                label: '9B · desk',
                resource: 'd1',
              ),
              MissionPlacement(
                slot: 'b',
                modelId: 'local-abc',
                label: 'CPU · join',
                resource: 'd2',
              ),
            ],
    );
  }

  @override
  Future<Mission> crateApiCollaborationDistributeMissionDraft({
    required String handle,
    required String id,
    required String revision,
  }) async {
    expect(revision, 'start');
    placed++;
    return record('planned');
  }
}

class _Accepted extends _Gateway {
  bool deleted = false;
  @override
  Mission record(String revision) {
    if (deleted) {
      throw const BridgeError(code: 'MISSION_CHANGED', correlationId: 'gone');
    }
    final draft = super.record(revision);
    return Mission(
      id: draft.id,
      revision: revision,
      plan: draft.plan,
      modelId: draft.modelId,
      modelLabel: draft.modelLabel,
      approval: draft.approval,
      state: 'accepted',
      startUnix: draft.startUnix,
      expiresUnix: draft.expiresUnix,
      spent: 128,
      mergeConflicts: const ['label'],
      progress: [
        for (final line in ['branch only', 'OK old editor output'])
          AgentProgress(
            state: 'passed',
            spent: 64,
            estimated: true,
            attempts: 1,
            output: line,
          ),
      ],
      resolution: const MissionResolution(
        reviewRevision: 'prev',
        digest: 'accepted-digest',
        picks: [MissionPick(field: 'label', slot: 'a', line: 1)],
        output: 'OK merged',
      ),
    );
  }
}

void main() {
  testWidgets(
    'only export accepted text, invalidate the destination if deleted in the sheet',
    (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final api = _Accepted();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      final driver = _Driver();
      addTearDown(driver.dispose);
      var chooses = 0, saves = 0, discards = 0;
      const native = MethodChannel('orange_agent/platform');
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(native, (
        call,
      ) async {
        final args = call.arguments as Map;
        switch (call.method) {
          case 'chooseMissionDestination':
            expect(args, {
              'extension': 'docx',
              'sha256': sha256.convert(utf8.encode('OK merged')).toString(),
            });
            if (++chooses == 2) api.deleted = true;
            return 'selection-$chooses';
          case 'savePersonalAttachment':
            expect(args['token'], 'selection-1');
            expect(utf8.decode(args['content'] as List<int>), 'OK merged');
            saves++;
            return true;
          case 'discardPersonalAttachmentDestination':
            expect(args['token'], 'selection-2');
            discards++;
            return null;
          default:
            throw StateError('unexpected platform operation');
        }
      });
      try {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: MissionPanel(
                  driver: driver,
                  close: () {},
                  initial: (id: 'goal', revision: 'done'),
                ),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        Future<void> hit(Finder finder) async {
          await t.ensureVisible(finder);
          await t.pumpAndSettle();
          await t.tap(finder);
          await t.pumpAndSettle();
        }

        await hit(find.text('导出验收定稿'));
        final docx = find.byKey(const ValueKey('export-final-docx'));
        await hit(docx);
        expect((chooses, saves, discards), (1, 1, 0));
        await hit(docx);
        expect((chooses, saves, discards), (2, 1, 1));
        expect(find.text('导出验收定稿'), findsNothing);
        expect((api.reviews, api.approved, api.reads), (0, 0, 0));
      } finally {
        debugDefaultTargetPlatformOverride = null;
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(native, null);
      }
    },
  );
  testWidgets(
    'distribution only rotates the draft and a receipt routes the join back to local',
    (t) async {
      final api = _Routed();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      final driver = _Driver();
      addTearDown(driver.dispose);
      Future<void> show(String revision) async {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: MissionPanel(
                  key: ValueKey(revision),
                  driver: driver,
                  close: () {},
                  initial: (id: 'goal', revision: revision),
                ),
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
      }

      await show('start');
      final button = find.byKey(const ValueKey('mission-distribute'));
      await t.ensureVisible(button);
      await t.pumpAndSettle();
      await t.tap(button);
      await t.pumpAndSettle();
      expect(find.text('9B · desk'), findsOneWidget);
      expect(find.text('CPU · join'), findsOneWidget);
      expect((api.placed, api.reviews, api.approved), (1, 0, 0));
      await show('pending');
      final sync = find.byKey(const ValueKey('mission-device-sync'));
      expect(sync, findsOneWidget);
      await t.pump(const Duration(seconds: 2));
      expect(api.reads, 0); // Opening a saved task does not contact a device.
      await t.ensureVisible(sync);
      await t.pumpAndSettle();
      await t.tap(sync);
      await t.pumpAndSettle();
      expect(find.text('执行下一步'), findsOneWidget);
      expect(find.text('预览下一步发送内容'), findsNothing);
      expect((api.reads, api.reviews, api.approved), (1, 0, 0));
    },
  );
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
