import 'package:orange_desktop/model_activity.dart';

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

import 'local_summary_window.dart';
import 'owned_model_fixture.dart';
import 'reopen_host.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());
  testWidgets(
    'daily summary runs once and its receipt survives stopping the owned model',
    (tester) async {
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      final env = (await const MethodChannel('orange_agent/platform')
          .invokeMapMethod<String, dynamic>('modelServiceEnvironment'))!;
      final bundle = env['contentsDirectory'] as String;
      final state = await managedFixtureState();
      final ipc = await Directory.systemTemp.createTemp('oms');
      final folder = await Directory.systemTemp.createTemp('summary-work-');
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
        const importId = 'summary-local-import';
        final installed = await importModel(
          handle: handle,
          operationId: importId,
          selectedFile: '$bundle/Resources/OrangeModelService/test-model.gguf',
        );
        expect(installed.installed, isTrue);
        await closeModelImport(handle: handle, operationId: importId);
        final model = await startOwnedModel(
          handle: handle,
          requestId: 'summary-owned-first',
        );
        expect(model.phase, 'ready');
        final workspace = await authorizeWorkspace(
          handle: handle,
          requestId: 'summary-folder',
          selectedDirectory: folder.path,
        );
        final check = await exerciseLocalSummaryWindow(
          tester,
          handle,
          workspace,
          () async {
            expect(
              (await stopOwnedModel(
                handle: host.handle,
                instanceId: model.instanceId!,
              )).phase,
              'stopped',
            );
          },
        );
        final restarted = await startOwnedModel(
          handle: handle,
          requestId: 'summary-owned-second',
        );
        expect(restarted.phase, 'ready');
        expect(restarted.instanceId, isNot(model.instanceId));
        await check();
        expect(
          (await stopOwnedModel(
            handle: handle,
            instanceId: restarted.instanceId!,
          )).phase,
          'stopped',
        );
        debugPrint('SUMMARY_RESTART withdrawalEnforced=true');
      } catch (error) {
        primary = error;
        debugPrint('Summary fixture failed: ${failureFacts(error)}');
        rethrow;
      } finally {
        await cleanupAfter(
          primary,
          () => confirmedCleanup(handle, [
            state,
            ipc,
            folder,
          ], retainFixtures: primary != null),
        );
      }
    },
  );
}
