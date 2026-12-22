import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/schedules.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

import '../integration_test/local_model_fixture.dart';
import '../integration_test/reopen_host.dart';

void main() {
  test('extracted native bridge keeps one original approval and checkpoint across a host restart', () async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_CHECKPOINT_BRIDGE']!,
      ),
    );
    final state = await Directory.systemTemp.createTemp('oa-cp-state-');
    final ws = await Directory.systemTemp.createTemp('oa-cp-work-');
    const contents = 'OWNED_CHECKPOINT_FILE';
    await File('${ws.path}/proof.txt').writeAsString(contents);
    final model = await LocalModelFixture.start(state, contents);
    var host = await reopenHost(state.path);
    String? handle = host.handle;
    try {
      final grant = await authorizeWorkspace(
        handle: host.handle,
        requestId: 'checkpoint-scope',
        selectedDirectory: ws.path,
      );
      await connectLocalModel(
        handle: host.handle,
        selectedDirectory: model.root.path,
      );
      final selected = ScheduleWorkspace(
        workspaceId: grant.workspaceId,
        permissionVersion: grant.permissionVersion,
        sessionToken: grant.sessionToken!,
      );
      expect(
        await listLocalSummaries(handle: host.handle, workspace: selected),
        isEmpty,
      );
      await expectLater(
        listLocalSummaries(
          handle: host.handle,
          workspace: ScheduleWorkspace(
            workspaceId: grant.workspaceId,
            permissionVersion: grant.permissionVersion,
            sessionToken: 'expired',
          ),
        ),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'WORKSPACE_SESSION_ACCESS_REQUIRED',
          ),
        ),
      );
      await expectLater(
        grantDailySummary(
          handle: host.handle,
          workspace: selected,
          request: const DailySummaryRequest(
            scheduleId: 'd756f36b-4381-49e7-8c72-292aa91fc415',
            grantId: '4ef94fd0-8899-4acf-b850-a992f224ba72',
            instruction: 'Fixture input',
            timeZone: 'UTC',
            minuteOfDay: 480,
            modelId: 'fixture',
            templateDigest: 'fixture',
            templateRevision: '1',
          ),
        ),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'MODEL_SERVICE_UNAVAILABLE',
          ),
        ),
      );
      expect(
        await listLocalSummaries(handle: host.handle, workspace: selected),
        isEmpty,
      );
      expect(
        (await listRuns(
          handle: host.handle,
          workspaceId: grant.workspaceId,
          limit: 1,
        )).runs,
        isEmpty,
      );
      stdout.writeln(
        'DESKTOP_SCHEDULE_BRIDGE emptyInventory=true staleWorkspaceDenied=true unmanagedModelDenied=true runs=0',
      );
      var run = await startRun(
        handle: host.handle,
        workspaceId: grant.workspaceId,
        requestId: 'checkpoint-run',
        prompt: 'Read the fixture file proof.txt.',
      );
      Future<RunCheckpointView> save(String id, String? parent) =>
          saveRunCheckpoint(
            handle: host.handle,
            runId: run.runId,
            checkpointId: id,
            expectedParent: parent,
            expectedRevision: run.revision,
          );
      final scope = HostWorkspaceRef(
        workspaceId: grant.workspaceId,
        permissionVersion: grant.permissionVersion,
        sessionToken: grant.sessionToken!,
      );
      Future<Map<String, dynamic>> kernel(
        Map<String, dynamic> cmd, {
        HostWorkspaceRef? scope,
        int version = 1,
      }) async {
        final response = jsonDecode(
          await hostRequestV1(
            handle: host.handle,
            workspace: scope,
            request: jsonEncode({'schema_version': version, 'command': cmd}),
          ),
        );
        expect(response['schema_version'], 1);
        return response['result'] as Map<String, dynamic>;
      }

      const bornThread = 'thread:installed';
      const target = {
        'thread_id': bornThread,
        'run_id': 'installed-kernel-run',
      };
      expect(
        (await kernel({'type': 'unknown'}, version: 2))['code'],
        'unsupported_version',
      );
      expect(
        (await kernel({
          'type': 'create_thread',
          'thread_id': bornThread,
        }))['thread_id'],
        bornThread,
      );
      final startCommand = {
        'type': 'start_run',
        'target': target,
        'instruction': 'Wait for explicit model advance',
      };
      final accepted = await kernel(startCommand, scope: scope);
      expect(accepted, {
        'type': 'run_receipt',
        'target': target,
        'phase': 'ready',
      });
      expect(await kernel(startCommand, scope: scope), accepted);
      expect(
        await kernel({
          'type': 'locate_run',
          'run_id': target['run_id'],
        }, scope: scope),
        accepted,
      );
      expect(
        (await kernel(
          {'type': 'status', 'target': target},
          scope: HostWorkspaceRef(
            workspaceId: scope.workspaceId,
            permissionVersion: scope.permissionVersion,
            sessionToken: 'closed',
          ),
        ))['code'],
        'forbidden',
      );
      expect(
        (await kernel({
          'type': 'cancel_run',
          'target': {...target, 'thread_id': 'thread:other'},
        }))['code'],
        'forbidden',
      );
      final setTools = {
        'type': 'select_tool_view',
        'target': target,
        'change_id': 'installed-view',
        'expected_revision': '0',
        'tools': <String>[],
      };
      expect((await kernel(setTools, scope: scope))['view']['revision'], '1');
      final hold = {
        'type': 'pause_run',
        'target': target,
        'pause_id': 'installed-pause',
      };
      expect((await kernel(hold, scope: scope))['receipt']['state'], 'paused');
      expect(
        (await kernel({
          'type': 'active_pause',
          'target': target,
        }, scope: scope))['receipt']['pause_id'],
        'installed-pause',
      );
      expect(
        (await kernel({
          ...hold,
          'type': 'resume_run',
        }, scope: scope))['receipt']['state'],
        'resumed',
      );
      expect(
        (await kernel({
          'type': 'read_tool_view',
          'target': target,
        }, scope: scope))['view']['tools'],
        isEmpty,
      );
      stdout.writeln(
        'INSTALLED_RUN_CONTROL exactPauseResumed=true emptyNextView=true modelCalls=0',
      );
      final addition = {
        'type': 'queue_input',
        'target': target,
        'input_id': 'installed-input',
        'text': 'pending private user input',
      };
      final queued = await kernel(addition, scope: scope);
      expect(queued['receipt']['state'], 'queued');
      expect(await kernel(addition, scope: scope), queued);
      final control = await kernel({
        'type': 'run_control',
        'target': target,
      }, scope: scope);
      expect(control['snapshot']['queued_inputs'], 1);
      expect(
        (await kernel({'type': 'cancel_run', 'target': target}))['phase'],
        'cancelled',
      );
      expect(
        (await inspectRun(
          handle: host.handle,
          runId: 'installed-kernel-run',
        )).invocations,
        0,
      );
      final page = await kernel({
        'type': 'input_history',
        'target': target,
        'limit': 8,
      }, scope: scope);
      expect(page['page']['receipts'].single['state'], 'discarded');
      expect(jsonEncode(page), isNot(contains('pending private user input')));
      stdout.writeln(
        'INSTALLED_RUN_INPUT duplicateQueuedOnce=true cancelledDiscarded=true historyTextAbsent=true',
      );
      stdout.writeln(
        'INSTALLED_AGENT_KERNEL versionRejected=true namedRun=true staleSessionDenied=true crossThreadDenied=true cancelledModelCalls=0',
      );
      final first = await save('initial', null);
      run = await advanceRunFromCheckpoint(
        handle: host.handle,
        runId: run.runId,
        checkpointId: first.checkpointId,
        expectedRevision: run.revision,
      );
      final pending = await save('pending', 'initial');
      final pendingRevision = run.revision;
      final history = await listRunCheckpoints(
        handle: host.handle,
        runId: run.runId,
        limit: 1,
      );
      expect(history.checkpoints.single.checkpointId, 'pending');
      expect(history.checkpoints.single.resumeStatus, 'historical');
      expect(history.nextCursor, isNotNull);
      expect(pending.recordedApprovals, 0);
      final op = run.pending.single;
      expect(op.toolName, 'read_file');
      expect(jsonDecode(op.argumentsJson)['path'], 'proof.txt');
      await expectLater(
        advanceRunFromCheckpoint(
          handle: host.handle,
          runId: run.runId,
          checkpointId: 'pending',
          expectedRevision: run.revision,
        ),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'TOOL_APPROVAL_REQUIRED',
          ),
        ),
      );
      run = await approveTool(
        handle: host.handle,
        runId: run.runId,
        operationId: op.operationId,
        expectedDigest: op.argumentDigest,
      );
      final approved = await save('approved', 'pending');
      expect(approved.recordedApprovals, 1);
      await closeHost(handle: host.handle);
      handle = null;
      host = await reopenHost(state.path);
      handle = host.handle;
      await expectLater(
        inspectRunCheckpoint(handle: host.handle, runId: run.runId),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'WORKSPACE_SESSION_ACCESS_REQUIRED',
          ),
        ),
      );
      await restoreWorkspaceAccess(
        handle: host.handle,
        workspaceId: grant.workspaceId,
      );
      await connectLocalModel(
        handle: host.handle,
        selectedDirectory: model.root.path,
      );
      final original = await inspectRunCheckpoint(
        handle: host.handle,
        runId: run.runId,
      );
      expect(original?.checkpointId, 'approved');
      expect(original?.resumeStatus, 'current');
      await expectLater(
        advanceRunFromCheckpoint(
          handle: host.handle,
          runId: run.runId,
          checkpointId: 'pending',
          expectedRevision: run.revision,
        ),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'CHECKPOINT_HEAD_CHANGED',
          ),
        ),
      );
      run = await advanceRunFromCheckpoint(
        handle: host.handle,
        runId: run.runId,
        checkpointId: 'approved',
        expectedRevision: run.revision,
      );
      expect(run.phase, 'ready');
      final read = await save('read', 'approved');
      run = await advanceRunFromCheckpoint(
        handle: host.handle,
        runId: run.runId,
        checkpointId: read.checkpointId,
        expectedRevision: run.revision,
      );
      expect(run.phase, 'completed');
      expect(run.finalText, contains(contents));
      expect(model.calls, 2);
      expect(model.failures, isEmpty);
      final done = await save('complete', 'read');
      expect(done.depth, '5');
      final recovered = await saveRunCheckpoint(
        handle: host.handle,
        runId: run.runId,
        checkpointId: 'pending',
        expectedParent: 'initial',
        expectedRevision: pendingRevision,
      );
      expect(recovered.checkpointId, 'pending');
      expect(recovered.resumeStatus, 'superseded');
      expect(recovered.recordedApprovals, 0);
      final historyReceipt = await readRunCheckpoint(
        handle: host.handle,
        runId: run.runId,
        checkpointId: 'pending',
      );
      expect(historyReceipt, recovered);
      final earlier = await listRunCheckpoints(
        handle: host.handle,
        runId: run.runId,
        limit: 2,
        cursor: history.nextCursor,
      );
      expect(earlier.anchorCheckpointId, 'pending');
      expect(earlier.checkpoints.single.checkpointId, 'initial');
      expect(earlier.nextCursor, isNull);
      expect(
        (await inspectRunCheckpoint(
          handle: host.handle,
          runId: run.runId,
        ))?.checkpointId,
        'complete',
      );
      await expectLater(
        saveRunCheckpoint(
          handle: host.handle,
          runId: run.runId,
          checkpointId: 'pending',
          expectedParent: 'wrong',
          expectedRevision: pendingRevision,
        ),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'CHECKPOINT_HEAD_CHANGED',
          ),
        ),
      );
      await expectLater(
        saveRunCheckpoint(
          handle: host.handle,
          runId: run.runId,
          checkpointId: 'never-created',
          expectedRevision: pendingRevision,
        ),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'CHECKPOINT_STATE_CHANGED',
          ),
        ),
      );
      expect(
        await readRunCheckpoint(
          handle: host.handle,
          runId: run.runId,
          checkpointId: 'never-created',
        ),
        isNull,
      );
      expect(run.steps, 3);
      ForkRunRequest branch(
        String id, {
        String head = 'complete',
        int steps = 4,
      }) => ForkRunRequest(
        parentRunId: run.runId,
        sourceCheckpointId: 'pending',
        reviewedHeadId: head,
        childRunId: id,
        instruction: 'Read proof.txt only on a separate approval.',
        maxSteps: steps,
        maxInvocations: 2,
      );
      final born = await forkRunAtCheckpoint(
        handle: host.handle,
        request: branch('child'),
      );
      expect(born.phase, 'ready');
      expect(born.steps, 0);
      expect(born.invocations, 0);
      expect(born.pending, isEmpty);
      final allocated = await save('allocated', 'complete');
      expect(allocated.depth, '6');
      expect(
        (await forkRunAtCheckpoint(
          handle: host.handle,
          request: branch('child'),
        )).runId,
        'child',
      );
      await expectLater(
        forkRunAtCheckpoint(
          handle: host.handle,
          request: branch('child', steps: 5),
        ),
        throwsA(
          isA<BridgeError>().having((e) => e.code, 'code', 'RUN_CONFLICT'),
        ),
      );
      await expectLater(
        forkRunAtCheckpoint(handle: host.handle, request: branch('other')),
        throwsA(
          isA<BridgeError>().having((e) => e.code, 'code', 'RUN_CONFLICT'),
        ),
      );
      expect(model.calls, 2);
      final family = await inspectForkFamily(
        handle: host.handle,
        runId: born.runId,
      );
      expect(
        [family.rootRunId, family.depth, family.children, family.occupied],
        [run.runId, 1, 1, 1],
      );
      final nestedOrigin = await saveRunCheckpoint(
        handle: host.handle,
        runId: born.runId,
        checkpointId: 'child-first',
        expectedRevision: born.revision,
      );
      ForkRunRequest nested(String parent, String source, String child) =>
          ForkRunRequest(
            parentRunId: parent,
            sourceCheckpointId: source,
            reviewedHeadId: source,
            childRunId: child,
            instruction: 'Independent child task',
            maxSteps: 1,
            maxInvocations: 1,
          );
      final leaf = await forkRunAtCheckpoint(
        handle: host.handle,
        request: nested(born.runId, nestedOrigin.checkpointId, 'grandchild'),
      );
      final leafCp = await saveRunCheckpoint(
        handle: host.handle,
        runId: leaf.runId,
        checkpointId: 'leaf-first',
        expectedRevision: leaf.revision,
      );
      await expectLater(
        forkRunAtCheckpoint(
          handle: host.handle,
          request: nested(leaf.runId, leafCp.checkpointId, 'too-deep'),
        ),
        throwsA(
          isA<BridgeError>().having((e) => e.code, 'code', 'FORK_DEPTH_LIMIT'),
        ),
      );
      await cancelRun(handle: host.handle, runId: born.runId);
      await closeHost(handle: host.handle);
      handle = null;
      host = await reopenHost(state.path);
      handle = host.handle;
      await restoreWorkspaceAccess(
        handle: host.handle,
        workspaceId: grant.workspaceId,
      );
      await connectLocalModel(
        handle: host.handle,
        selectedDirectory: model.root.path,
      );
      final fenced = await inspectRun(handle: host.handle, runId: leaf.runId);
      expect(fenced.phase, 'cancelled');
      expect(fenced.pending, isEmpty);
      final redrive = await advanceRun(
        handle: host.handle,
        runId: leaf.runId,
        expectedRevision: fenced.revision,
      );
      expect(redrive.invocations, 0);
      expect(redrive.phase, 'cancelled');
      expect(model.calls, 2);
      final afterFence = await inspectForkFamily(
        handle: host.handle,
        runId: run.runId,
      );
      expect([afterFence.children, afterFence.occupied], [2, 0]);
      stdout.writeln(
        'FORK_FAMILY_BRIDGE depthRejected=true parentCancelled=true reopenedChildDispatches=0 retainedChildren=2',
      );
      for (var i = 0; i < 2; i++) {
        final again = await cancelRun(handle: host.handle, runId: leaf.runId);
        expect(again.phase, 'cancelled');
        expect(again.failure, fenced.failure);
        expect(again.invocations, 0);
      }
      expect(fenced.failure, 'parent_revoked');
      final sibling = await forkRunAtCheckpoint(
        handle: host.handle,
        request: branch('surviving', head: 'allocated'),
      );
      expect(sibling.phase, 'ready');
      expect(sibling.invocations, 0);
      expect(
        (await inspectForkFamily(
          handle: host.handle,
          runId: sibling.runId,
        )).occupied,
        1,
      );
      stdout.writeln(
        'FORK_CANCEL_RETRY_BRIDGE originalReason=true siblingReady=true modelCallsOnRetry=0',
      );
      await File('${ws.path}/proof.txt').delete();
      await expectLater(
        inspectRunCheckpoint(handle: host.handle, runId: run.runId),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'RUN_SOURCE_UNAVAILABLE',
          ),
        ),
      );
      await expectLater(
        listRunCheckpoints(
          handle: host.handle,
          runId: run.runId,
          limit: 1,
          cursor: history.nextCursor,
        ),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'RUN_SOURCE_UNAVAILABLE',
          ),
        ),
      );
      await expectLater(
        forkRunAtCheckpoint(handle: host.handle, request: branch('child')),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'RUN_SOURCE_UNAVAILABLE',
          ),
        ),
      );
      await revokeWorkspace(
        handle: host.handle,
        workspaceId: grant.workspaceId,
        expectedVersion: grant.permissionVersion,
      );
      await expectLater(
        inspectRunCheckpoint(handle: host.handle, runId: run.runId),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'WORKSPACE_SESSION_ACCESS_REQUIRED',
          ),
        ),
      );
      await expectLater(
        readRunCheckpoint(
          handle: host.handle,
          runId: run.runId,
          checkpointId: 'pending',
        ),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'WORKSPACE_SESSION_ACCESS_REQUIRED',
          ),
        ),
      );
      await expectLater(
        inspectRun(handle: host.handle, runId: 'child'),
        throwsA(
          isA<BridgeError>().having(
            (e) => e.code,
            'code',
            'WORKSPACE_SESSION_ACCESS_REQUIRED',
          ),
        ),
      );
      stdout.writeln(
        'CHECKPOINT_FORK_BRIDGE childReady=true originalRetry=true staleHeadDenied=true sourceRevocationDenied=true',
      );
      stdout.writeln(
        'CHECKPOINT_HISTORY_BRIDGE superseded_save_recovered=true anchored_page=true unauthorized_history_denied=true',
      );
      expect(model.calls, 2);
      stdout.writeln(
        'INSTALLED_CHECKPOINT_BRIDGE depth=5 model_protocol_fixture=true committed_read=1 revoked_hidden=true',
      );
    } finally {
      if (handle != null) await closeHost(handle: handle);
      await model.close();
      await state.delete(recursive: true);
      await ws.delete(recursive: true);
    }
  });
}
