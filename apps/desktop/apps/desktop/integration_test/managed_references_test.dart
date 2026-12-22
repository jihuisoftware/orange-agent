import 'package:orange_desktop/model_activity.dart';

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';

import 'owned_model_fixture.dart';
import 'reopen_host.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());
  testWidgets(
    'managed app runs one local question over two project references',
    (tester) async {
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      final env = (await const MethodChannel('orange_agent/platform')
          .invokeMapMethod<String, dynamic>('modelServiceEnvironment'))!;
      final bundle = env['contentsDirectory'] as String;
      final state = await managedFixtureState();
      final ipc = await Directory.systemTemp.createTemp('oms');
      final folder = await Directory.systemTemp.createTemp('references-work-');
      String? handle;
      Object? primary;
      try {
        final host = await reopenHost(state.path);
        handle = host.handle;
        await configureModelService(
          handle: handle,
          contentsDirectory: bundle,
          ipcDirectory: ipc.path,
          osVersion: env['osVersion'] as String,
        );
        const importId = 'references-local-import';
        final installed = await importModel(
          handle: handle,
          operationId: importId,
          selectedFile: '$bundle/Resources/OrangeModelService/test-model.gguf',
        );
        expect(installed.installed, isTrue);
        await closeModelImport(handle: handle, operationId: importId);
        final model = await startOwnedModel(
          handle: handle,
          requestId: 'references-owned-first',
        );
        expect(model.phase, 'ready');
        final workspace = await authorizeWorkspace(
          handle: handle,
          requestId: 'references-folder',
          selectedDirectory: folder.path,
        );
        final one = File('${folder.path}/dispatch.md')
          ..writeAsStringSync('The route code is MAPLE.');
        File('${folder.path}/ticket.txt')
            .writeAsStringSync('The ticket code is 36481.');
        final scope = HostWorkspaceRef(
          workspaceId: workspace.workspaceId,
          permissionVersion: workspace.permissionVersion,
          sessionToken: workspace.sessionToken!,
        );
        final project = await createStudioProject(
          handle: handle,
          title: 'Native check',
          workspace: scope,
        );
        final selection = await studioReferences(
          handle: handle,
          projectId: project,
          scope: scope,
          paths: ['dispatch.md', 'ticket.txt'],
        );
        expect(selection.files, hasLength(2));
        final gateway = ChatGateway(handle);
        final modelId = (await gateway.localModel()).modelId;
        Future<String> ask() async => askStudioReferences(
          handle: host.handle,
          projectId: project,
          scope: scope,
          plan: selection,
          modelId: modelId,
          requestId: await gateway.prepareLocal(),
          question: 'What are the route code and ticket code? Copy both exact codes in order and nothing else.',
        );
        final output = await ask();
        expect(output, contains('MAPLE'));
        expect(output, contains('36481'));
        one.writeAsStringSync('changed');
        await expectLater(
          ask(),
          throwsA(
            isA<BridgeError>().having(
              (e) => e.code,
              'source',
              'STUDIO_FILE_CHANGED',
            ),
          ),
        );
        expect(
          await studioSessions(
            handle: handle,
            projectId: project,
            query: '',
            archived: false,
          ),
          isEmpty,
        );
        await revokeWorkspace(
          handle: handle,
          workspaceId: workspace.workspaceId,
          expectedVersion: workspace.permissionVersion,
        );
        expect(
          (await stopOwnedModel(
            handle: handle,
            instanceId: model.instanceId!,
          )).phase,
          'stopped',
        );
        debugPrint(
          'REFERENCES_NATIVE managed=true inputs=2 answer=true changedRejected=true saved=0 stopped=true',
        );
      } catch (error) {
        primary = error;
        debugPrint('References fixture failed: ${failureFacts(error)}');
        rethrow;
      } finally {
        await cleanupAfter(
          primary,
          () => confirmedCleanup(handle, [
            state,
            ipc,
            folder,
          ], retainFixtures: false),
        );
      }
    },
  );
}
