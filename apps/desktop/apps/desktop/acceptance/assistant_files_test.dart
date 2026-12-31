import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'project assistant file excerpts bind content, project and live grant',
    () async {
      final root = await Directory.systemTemp.createTemp('oa-assistant-files-');
      final folder = await Directory('${root.path}/work').create();
      final file = File('${folder.path}/notes.md');
      await file.writeAsString('Intro\nProduct ORANGE_67\nplanned\n');
      await RustLib.init(
        externalLibrary: ExternalLibrary.open(
          Platform.environment['ORANGE_GOAL_BRIDGE']!,
        ),
      );
      final h = (await initializeHost(
        applicationDataDirectory: '${root.path}/profile',
      )).handle;
      try {
        final grant = await authorizeWorkspace(
          handle: h,
          requestId: 'assistant-documents',
          selectedDirectory: folder.path,
        );
        final id = await createStudioProject(
          handle: h,
          title: 'synthetic',
          workspace: HostWorkspaceRef(
            workspaceId: grant.workspaceId,
            permissionVersion: grant.permissionVersion,
            sessionToken: grant.sessionToken!,
          ),
        );
        final all = await studioProjects(handle: h);
        final work = all.singleWhere((p) => p.id == id);
        final other = all.singleWhere((p) => p.id == 'personal');
        Future<List<AssistantSource>> search(StudioProject p) =>
            queryStudioSources(
              handle: h,
              scope: StudioToolScope(
                projectId: p.id,
                projectRevision: p.revision,
              ),
              kind: 'files',
              term: 'ORANGE_67',
            );
        final hit = (await search(work)).single;
        expect(hit.locator, 'notes.md:2');
        expect(hit.body, contains('planned'));
        await expectLater(search(other), throwsA(isA<BridgeError>()));
        await file.writeAsString('Intro\nProduct ORANGE_67\n[仅本机] changed\n');
        final updated = (await search(work)).single;
        expect(updated.digest, isNot(hit.digest));
        expect(updated.localOnly, isTrue);
        await revokeWorkspace(
          handle: h,
          workspaceId: grant.workspaceId,
          expectedVersion: grant.permissionVersion,
        );
        await expectLater(search(work), throwsA(isA<BridgeError>()));
      } finally {
        await closeHost(handle: h);
        RustLib.dispose();
        await root.delete(recursive: true);
      }
    },
  );
}
