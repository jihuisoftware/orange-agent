import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/src/rust/api/goals.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('linked tasks survive reopen, remain session-scoped and disappear on revocation', () async {
    final temp = await Directory.systemTemp.createTemp('oa-linked-');
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_GOAL_BRIDGE']!,
      ),
    );
    Future<String> init() async {
      try {
        return (await openPersonalProfile('${temp.path}/profile')).handle;
      } on BridgeError catch (e) {
        fail('Could not open the test profile: ${e.code}');
      }
    }

    var handle = await init();
    var opened = true;
    addTearDown(() async {
      try {
        if (opened) await closeHost(handle: handle);
      } finally {
        RustLib.dispose();
        await temp.delete(recursive: true);
      }
    });
    final folder = await Directory('${temp.path}/project').create();
    Future<WorkspaceView> grant(String request) => authorizeWorkspace(
      handle: handle,
      requestId: request,
      selectedDirectory: folder.path,
    );
    final access = await grant('link-initial');
    final project = await createStudioProject(
      handle: handle,
      title: 'source',
      workspace: HostWorkspaceRef(
        workspaceId: access.workspaceId,
        permissionVersion: access.permissionVersion,
        sessionToken: access.sessionToken!,
      ),
    );
    Future<StudioProject> info(String id) async =>
        (await studioProjects(handle: handle)).singleWhere((r) => r.id == id);
    Future<StudioSession> draft(String text, {SessionHead? prior}) =>
        checkpointStudioEditor(
          handle: handle,
          projectId: project,
          id: prior?.id,
          revision: prior?.revision,
          draft: text,
          preferences: const StudioPreferences(
            localProfile: 'current',
            protocol: 'chat_completions',
            outputLimit: 256,
            recentDevice: false,
          ),
        );
    final session = await draft('first');
    final old = await info(project);
    final newer = await draft('revision two', prior: session.head);
    final active = await info(project);
    Future<GoalCheckpoint> create(StudioProject p, SessionHead head) =>
        createStudioTextGoal(
          handle: handle,
          origin: GoalOrigin(
            projectId: p.id,
            projectRevision: p.revision,
            sessionId: head.id,
            sessionRevision: head.revision,
          ),
          objective: 'reviewed objective',
          criterion: 'OK',
        );
    final denied = throwsA(isA<BridgeError>());
    await expectLater(create(old, session.head), denied);
    await expectLater(create(await info('personal'), newer.head), denied);
    final goal = await create(active, newer.head);
    expect(goal.origin!.sessionId, session.head.id);
    await expectLater(
      create(active, newer.head),
      throwsA(
        isA<BridgeError>().having(
          (e) => e.code,
          'duplicate',
          'GOAL_ALREADY_LINKED',
        ),
      ),
    );
    final other = await draft('other');
    Future<List<GoalSummary>> linked(String sessionId) async =>
        listStudioTextGoals(
          handle: handle,
          projectId: project,
          projectRevision: (await info(project)).revision,
          sessionId: sessionId,
        );
    expect(await linked(other.head.id), isEmpty);
    expect((await linked(newer.head.id)).single.id, goal.id);
    final saved = await editTextGoal(
      handle: handle,
      id: goal.id,
      revision: goal.revision,
      proposal: 'draft\nreview',
    );
    Future<StudioRecovery> recover() async => studioTaskRecovery(
      handle: handle,
      projectId: project,
      revision: (await info(project)).revision,
    );
    expect((await recover()).goals.single.revision, saved.revision);
    await closeHost(handle: handle);
    opened = false;
    handle = await init();
    opened = true;
    Future<GoalCheckpoint> load() => loadTextGoal(handle: handle, id: goal.id);
    expect(await listTextGoals(handle: handle), isEmpty);
    await expectLater(load(), denied);
    final fresh = await grant('link-reopen');
    expect((await load()).proposal, 'draft\nreview');
    expect((await recover()).goals.single.origin, goal.origin);
    final changed = await draft('future turn', prior: newer.head);
    expect((await linked(changed.head.id)).single.revision, saved.revision);
    await revokeWorkspace(
      handle: handle,
      workspaceId: fresh.workspaceId,
      expectedVersion: fresh.permissionVersion,
    );
    await expectLater(load(), denied);
    await expectLater(recover(), denied);
    await expectLater(linked(changed.head.id), denied);
    await expectLater(
      editTextGoal(
        handle: handle,
        id: goal.id,
        revision: saved.revision,
        proposal: 'revoked',
      ),
      denied,
    );
    await grant('link-after-revoke');
    await expectLater(load(), denied);
    expect(await listTextGoals(handle: handle), isEmpty);
  });
}
