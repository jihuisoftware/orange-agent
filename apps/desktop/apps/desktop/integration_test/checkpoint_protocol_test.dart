import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

import 'checkpoint_model_ui.dart';
import 'local_model_fixture.dart';
import 'reopen_host.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
  });
  testWidgets('checkpoint controls with an isolated protocol peer', (
    tester,
  ) async {
    final state = await Directory.systemTemp.createTemp('oa-checkpoint-');
    final ws = await Directory.systemTemp.createTemp('oa-checkpoint-files-');
    const expected = 'CHECKPOINT_VIEW_FIXTURE';
    await File('${ws.path}/proof.txt').writeAsString(expected);
    final model = await LocalModelFixture.start(state, expected);
    String? handle;
    try {
      final host = await reopenHost(state.path);
      handle = host.handle;
      final grant = await authorizeWorkspace(
        handle: handle,
        requestId: 'ui-fixture-grant',
        selectedDirectory: ws.path,
      );
      final connection = await connectLocalModel(
        handle: handle,
        selectedDirectory: model.root.path,
      );
      final run = await startRun(
        handle: handle,
        workspaceId: grant.workspaceId,
        requestId: 'ui-fixture-run',
        prompt: 'Read proof.txt.',
      );
      final result = await exerciseCheckpointPanel(
        tester,
        handle,
        grant,
        run,
        expected,
        connection: connection,
      );
      await exerciseForkWindow(tester, handle, result.run);
      expect(result.approvals, 1);
      expect(result.run.runId, run.runId);
      expect(model.calls, 2);
      expect(model.failures, isEmpty);
      debugPrint(
        'MACOS_CHECKPOINT_PROTOCOL controls=true native_bridge=true fixture_model_calls=2',
      );
    } finally {
      if (handle != null) await closeHost(handle: handle);
      await model.close();
      await state.delete(recursive: true);
      await ws.delete(recursive: true);
    }
  });
}
