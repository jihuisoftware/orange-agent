import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/src/rust/api/studio.dart' as studio;
import 'package:orange_desktop/src/rust/api/goals.dart' show GoalOrigin;
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/owned_node.dart' as node;
import 'package:orange_desktop/src/rust/api/collaboration.dart' as agents;
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'three explicitly reviewed device steps resume by receipt and merge',
    () async {
      final linked = Platform.environment['ORANGE_MISSION_STUDIO'] == '1';
      final folder = Platform.environment['ORANGE_OWNED_FIXTURE']!;
      expect(folder, matches(RegExp(r'^/private/tmp/oa-own-[a-zA-Z0-9_-]+$')));
      final offer = File('$folder/pair.json').readAsStringSync();
      final wire = jsonDecode(offer);
      expect(wire['endpoint'], startsWith('https://127.0.0.1:'));
      expect(wire['model_sha256'], LocalWeights.nine);
      await RustLib.init(
        externalLibrary: ExternalLibrary.open(
          Platform.environment['ORANGE_OWNED_BRIDGE']!,
        ),
      );
      var handle = (await host.initializeHost(
        applicationDataDirectory: '$folder/client',
      )).handle;
      var stage = 'pair';
      final label = 'SUNRISE${DateTime.now().microsecondsSinceEpoch % 10000}';
      try {
        final pairing = await node.reviewOwnedModelPair(
          handle: handle,
          offerJson: offer,
        );
        await node.confirmOwnedAction(
          handle: handle,
          reviewId: pairing.reviewId,
          digest: pairing.digest,
        );
        final device = (await node.listOwnedDevices(handle: handle)).single;
        final peer = device.peer;
        agents.AgentAssignment part(
          String name,
          String instruction,
          String requiredText, {
          List<String> inputs = const [],
        }) => agents.AgentAssignment(
          slot: name,
          role: inputs.isEmpty ? 'writer' : 'editor',
          instruction: instruction,
          inputs: inputs,
          requiredText: requiredText,
          forbiddenText: '',
          limit: 128,
          repairOnce: false,
        );
        final plan = agents.MissionPlan(
          objective: 'Assemble the two components of a test label. Output only the requested label.',
          assignments: [
            part('first', 'Output only $label', label),
            part('second', 'Output only GARDEN21', 'GARDEN21'),
            part(
              'final_label',
              'Join both input labels in order with a single space, no punctuation.',
              label,
              inputs: ['first', 'second'],
            ),
          ],
          parallel: linked ? true : null,
          budget: 384,
          automatic: false,
          delaySeconds: 0,
          windowSeconds: 900,
        );
        stage = 'draft';
        late agents.Mission m;
        final denied = throwsA(isA<host.BridgeError>());
        Future<void> parent(String action) async {
          final head = (await studio.openStudioSession(
            handle: handle,
            id: m.origin!.sessionId,
          )).head;
          await studio.changeStudioSession(
            handle: handle,
            id: head.id,
            revision: head.revision,
            action: action,
            value: '',
          );
        }

        if (linked) {
          final room = await studio.checkpointStudioEditor(
            handle: handle,
            projectId: 'personal',
            draft: plan.objective,
            preferences: const studio.StudioPreferences(
              localProfile: 'current',
              protocol: 'chat_completions',
              outputLimit: 256,
              recentDevice: false,
            ),
          );
          final project = (await studio.studioProjects(handle: handle)).single;
          final source = GoalOrigin(
            projectId: project.id,
            projectRevision: project.revision,
            sessionId: room.head.id,
            sessionRevision: room.head.revision,
          );
          final row = await agents.saveStudioMission(
            handle: handle,
            origin: source,
            plan: plan,
          );
          final draft = await agents.loadMissionRevision(
            handle: handle,
            id: row.id,
            revision: row.revision,
          );
          expect(draft.nextSlots, ['first', 'second']);
          expect(draft.modelId, 'unassigned');
          m = await agents.assignMissionTarget(
            handle: handle,
            id: draft.id,
            revision: draft.revision,
            peer: peer,
          );
          expect(m.nextSlots, ['first']);
          expect(m.origin, source);
          expect(m.plan.parallel, isNot(true));
          expect(m.plan.automatic, isFalse);
          expect(m.approval, isNot(draft.approval));
          await expectLater(
            agents.approveMission(
              handle: handle,
              id: m.id,
              revision: m.revision,
              approval: draft.approval,
            ),
            denied,
          );
          expect(
            await node.listOwnedTasks(handle: handle, peer: peer),
            isEmpty,
          );
        } else {
          m = await agents.createDeviceMission(
            handle: handle,
            plan: plan,
            peer: peer,
          );
        }
        expect(m.modelId, 'owned-9b:$peer');
        stage = 'approve';
        m = await agents.approveMission(
          handle: handle,
          id: m.id,
          revision: m.revision,
          approval: m.approval,
        );
        Future<node.OwnedReview> preview() => agents.reviewDeviceAssignment(
          handle: handle,
          id: m.id,
          revision: m.revision,
        );
        Future<void> send(node.OwnedReview p) => node.confirmOwnedAction(
          handle: handle,
          reviewId: p.reviewId,
          digest: p.digest,
        );
        await expectLater(
          agents.advanceMission(
            handle: handle,
            id: m.id,
            revision: m.revision,
            automatic: false,
          ),
          denied,
        );
        stage = 'preview';
        final reject = await preview();
        await node.discardOwnedReview(
          handle: handle,
          reviewId: reject.reviewId,
        );
        await expectLater(send(reject), denied);
        stage = 'revision change';
        final stale = await preview();
        m = await agents.controlMission(
          handle: handle,
          id: m.id,
          revision: m.revision,
          action: 'pause',
        );
        await expectLater(send(stale), denied);
        m = await agents.controlMission(
          handle: handle,
          id: m.id,
          revision: m.revision,
          action: 'resume',
        );
        expect(m.spent, 0);
        expect(await node.listOwnedTasks(handle: handle, peer: peer), isEmpty);
        if (linked) {
          stage = 'archive';
          final approved = await preview();
          await parent('archive');
          await expectLater(send(approved), denied);
          await expectLater(
            agents.loadMission(handle: handle, id: m.id),
            denied,
          );
          await parent('restore');
          m = await agents.loadMission(handle: handle, id: m.id);
          expect(m.state, 'paused');
          await expectLater(send(approved), denied);
          m = await agents.controlMission(
            handle: handle,
            id: m.id,
            revision: m.revision,
            action: 'resume',
          );
          expect(
            await node.listOwnedTasks(handle: handle, peer: peer),
            isEmpty,
          );
        }
        final submitted = <String>{};
        for (var i = 0; i < 3; i++) {
          stage = 'review-$i';
          if (linked) expect(m.nextSlots, [plan.assignments[i].slot]);
          final request = await preview();
          expect(request.modelSha256, LocalWeights.nine);
          expect(request.outputLimit, 128);
          expect(request.peer, peer);
          expect(request.question, contains(plan.assignments[i].instruction));
          if (i == 0) expect(request.question, isNot(contains('GARDEN21')));
          if (i == 1) expect(request.question, isNot(contains(label)));
          if (i == 2) {
            expect(request.question, contains(label));
            expect(request.question, contains('GARDEN21'));
          }
          expect(submitted.add(request.reviewId), isTrue);
          stage = 'send-$i';
          await send(request);
          await expectLater(send(request), denied);
          if (i == 0) {
            stage = 'close';
            await host.closeHost(handle: handle);
            stage = 'reopen';
            handle = '';
            // Wait for the previous actor to release its SQLite lock. Never
            // retry the submission, even if the new process cannot start.
            final timer = Stopwatch()..start();
            while (handle.isEmpty) {
              try {
                handle = (await host.initializeHost(
                  applicationDataDirectory: '$folder/client',
                )).handle;
              } on host.BridgeError catch (e) {
                if (e.code != 'HOST_BUSY' ||
                    timer.elapsed >= const Duration(seconds: 8)) {
                  rethrow;
                }
                await Future<void>.delayed(const Duration(milliseconds: 50));
              }
            }
          }
          stage = 'load-$i';
          m = await agents.loadMission(handle: handle, id: m.id);
          expect(m.progress[i].request, request.reviewId);
          expect(m.spent, 128 * (i + 1));
          expect(m.state, 'uncertain');
          await expectLater(preview(), denied);
          await expectLater(
            agents.retryMissionAssignment(
              handle: handle,
              id: m.id,
              revision: m.revision,
              slot: plan.assignments[i].slot,
            ),
            denied,
          );
          final deadline = DateTime.now().add(const Duration(seconds: 80));
          while (m.state == 'uncertain' && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 850));
            stage = 'sync-$i';
            m = await agents.syncDeviceAssignment(
              handle: handle,
              id: m.id,
              revision: m.revision,
            );
          }
          expect(m.progress[i].state, 'passed', reason: 'step $i');
          expect(m.progress[i].attempts, 1);
          expect(m.progress[i].estimated, isTrue);
          expect(
            m.progress.skip(i + 1).every((p) => p.request == null),
            isTrue,
          );
          debugPrint('DEVICE_STEP index=$i verified=true');
        }
        expect(m.state, 'review');
        expect(m.progress.last.output, contains('GARDEN21'));
        m = await agents.controlMission(
          handle: handle,
          id: m.id,
          revision: m.revision,
          action: 'accept',
        );
        expect(m.state, 'accepted');
        expect(m.spent, 384);
        final tasks = await node.listOwnedTasks(handle: handle, peer: peer);
        expect(tasks.map((row) => row.id).toSet(), submitted);
        for (final task in tasks) {
          stage = 'forget';
          await node.forgetOwnedTask(handle: handle, peer: peer, id: task.id);
        }
        if (linked) {
          stage = 'delivery';
          final source = m.origin!;
          final original = await studio.openStudioSession(
            handle: handle,
            id: source.sessionId,
          );
          expect(original.draft, plan.objective);
          final project = (await studio.studioProjects(handle: handle)).single;
          final results = await agents.listStudioMissions(
            handle: handle,
            projectId: project.id,
            projectRevision: project.revision,
            sessionId: original.head.id,
          );
          expect(results.single.state, 'accepted');
          expect(results.single.spent, 384);
          await parent('delete');
          await expectLater(
            agents.loadMission(handle: handle, id: m.id),
            denied,
          );
          expect(await agents.listMissions(handle: handle), isEmpty);
          debugPrint(
            'STUDIO_DEVICE_MISSION assign=explicit stale=denied archive=paused budget=384 accepted=true delete=hidden',
          );
        }
        stage = 'revoke';
        await node.revokeOwnedDevice(handle: handle, peer: peer);
        expect(await node.listOwnedDevices(handle: handle), isEmpty);
        debugPrint(
          'DEVICE_MISSION submissions=3 restart=true merge=accepted replay=denied private_inputs=isolated',
        );
      } on host.BridgeError catch (error) {
        debugPrint('DEVICE_FAILURE stage=$stage code=${error.code}');
        rethrow;
      } finally {
        if (handle.isNotEmpty) await host.closeHost(handle: handle);
        RustLib.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
