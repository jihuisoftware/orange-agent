import 'package:orange_desktop/model_activity.dart';

import 'checkpoint_model_ui.dart';
import 'local_summary_window.dart';
import 'owned_model_fixture.dart';
export 'owned_model_fixture.dart' show confirmedCleanup;

import 'package:orange_desktop/agent_panel.dart';
import 'package:orange_desktop/local_txt_panel.dart';
import 'package:orange_desktop/agent_controller.dart' show NativeAgentCommands;
import 'package:orange_desktop/workspace_history.dart';
import 'package:orange_desktop/src/rust/api/local_txt.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/main.dart';

Future<void> checkpointServiceFacts(
  String handle,
  Directory data,
  String stage,
) async {
  if (!const bool.fromEnvironment('ORANGE_CHECKPOINT_UI')) return;
  final facts = <String, Object?>{'stage': stage};
  try {
    final service = await inspectModelService(handle: handle);
    facts['phase'] = service.phase;
    facts['failure'] = service.failure;
  } on BridgeError catch (e) {
    facts['status_error'] = e.code;
  }
  for (final name in ['process', 'failure']) {
    final file = File('${data.path}/m/$name.json');
    if (!await file.exists()) continue;
    try {
      final record =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      final allowed = name == 'process'
          ? ['phase']
          : [
              'cause',
              'helper_classification',
              'helper_exit_code',
              'helper_exit_signal',
              'backend_phase',
            ];
      for (final key in allowed) {
        final value = record[key];
        if (value is int ||
            value is bool ||
            value is String &&
                RegExp(r'^[a-zA-Z0-9_]{1,96}$').hasMatch(value)) {
          facts['${name}_$key'] = value;
        }
      }
    } on FormatException {
      facts['${name}_read'] = 'invalid';
    } on FileSystemException {
      facts['${name}_read'] = 'unavailable';
    }
  }
  debugPrint('CHECKPOINT_SERVICE ${jsonEncode(facts)}');
}

Future<HostView> reopen(String root) async {
  for (var i = 0; i < 100; i++) {
    try {
      return await initializeHost(applicationDataDirectory: root);
    } on BridgeError catch (e) {
      if (e.code != 'HOST_BUSY') rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
  throw StateError('Host did not release its owned journal');
}

Future<void> until(
  WidgetTester tester,
  bool Function() condition, {
  String? handle,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 150));
  var refreshes = 0;
  var resumes = 0;
  List<Object> counts(List<RunSummary> rows) =>
      rows.map((r) => [r.runId, r.phase, r.steps, r.invocations]).toList();
  while (!condition() && DateTime.now().isBefore(deadline)) {
    if (handle != null &&
        refreshes < 3 &&
        find.text('内容已隐藏，重新查看时会再次验证访问权限。').evaluate().isNotEmpty) {
      final button = find.widgetWithText(OutlinedButton, '核对状态');
      if (button.evaluate().isNotEmpty &&
          tester.widget<OutlinedButton>(button).onPressed != null) {
        final before = (await listRuns(
          handle: handle,
          limit: 100,
        ).timeout(deadline.difference(DateTime.now()))).runs;
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pump(const Duration(milliseconds: 100));
        final after = (await listRuns(
          handle: handle,
          limit: 100,
        ).timeout(deadline.difference(DateTime.now()))).runs;
        expect(
          counts(after),
          counts(before),
          reason: 'authorized state refresh must not dispatch a model or tool',
        );
        refreshes++;
        debugPrint(
          jsonEncode({
            'managedVisibilityRecovery': true,
            'refreshes': refreshes,
            'noDispatchFromRefresh': true,
          }),
        );
      }
    }
    if (handle != null && refreshes > 0 && resumes < 2 && !condition()) {
      final resume = find.widgetWithText(OutlinedButton, '继续执行');
      if (resume.evaluate().isNotEmpty &&
          tester.widget<OutlinedButton>(resume).onPressed != null) {
        // Resume only through the same visible product action available to the
        // owner. No approval command is invoked, and unknown is not resumable.
        await tester.ensureVisible(resume);
        await tester.tap(resume);
        resumes++;
      }
    }
    final binding = tester.binding;
    if (binding is LiveTestWidgetsFlutterBinding &&
        binding.framePolicy ==
            LiveTestWidgetsFlutterBindingFramePolicy.fullyLive) {
      // Fully-live windows use OS frame delivery. Poll product state on a real timer
      // even for read-only assertions that do not request Host recovery actions.
      binding.scheduleFrame();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    } else {
      await tester
          .pump(const Duration(milliseconds: 100))
          .timeout(
            deadline.difference(DateTime.now()),
            onTimeout: () => throw TestFailure(
              'native frame deadline while waiting for product state',
            ),
          );
    }
  }
  expect(
    condition(),
    isTrue,
    reason:
        'bounded native model/UI transition (lifecycle=${tester.binding.lifecycleState}, framesEnabled=${tester.binding.framesEnabled})',
  );
}

// A native ExpansionTile can attach children before its clip and scroll offset settle.
Future<void> tapRendered(WidgetTester tester, Finder finder) async {
  final deadline = DateTime.now().add(const Duration(seconds: 150));
  Rect? previous;
  while (DateTime.now().isBefore(deadline)) {
    if (finder.evaluate().length == 1) {
      await Scrollable.ensureVisible(tester.element(finder), alignment: 0.5);
      tester.binding.scheduleFrame();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (finder.evaluate().length == 1) {
        final target = tester.getRect(finder);
        final widget = tester.widget(finder);
        if (target == previous &&
            finder.hitTestable().evaluate().length == 1 &&
            (widget is! ButtonStyleButton || widget.onPressed != null)) {
          await tester.tap(finder.hitTestable());
          return;
        }
        previous = target;
      }
    } else {
      previous = null;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
  throw TestFailure(
    'Native control did not become visible, stable and hit-testable: $finder',
  );
}

Future<void> untilVisibleResult(
  WidgetTester tester,
  String handle,
  String text,
) async {
  await until(
    tester,
    () => find.textContaining(text).evaluate().isNotEmpty,
    handle: handle,
  );
  final rows = (await listRuns(handle: handle, limit: 100)).runs;
  expect(rows, isNotEmpty);
  expect(
    rows.every(
      (r) => r.phase == 'completed' && r.steps == 3 && r.invocations == 2,
    ),
    isTrue,
    reason: 'Each fixture Run must have exactly model→one approved tool→model, including visibility recovery',
  );
}

Future<void> enterEditablePrompt(WidgetTester tester, String value) async {
  await until(
    tester,
    () => !tester
        .widget<TextField>(
          find.descendant(
            of: find.byType(AgentPanel),
            matching: find.byType(TextField),
          ),
        )
        .readOnly,
  );
  await tester.ensureVisible(
    find.descendant(
      of: find.byType(AgentPanel),
      matching: find.byType(TextField),
    ),
  );
  // A readonly transition closes native text input while the test binding can
  // retain the same focusedEditable. Reopen through the real tap gesture.
  await tester.tap(
    find.descendant(
      of: find.byType(AgentPanel),
      matching: find.byType(TextField),
    ),
  );
  await tester.pump();
  expect(
    tester
        .widget<EditableText>(
          find.descendant(
            of: find.descendant(
              of: find.byType(AgentPanel),
              matching: find.byType(TextField),
            ),
            matching: find.byType(EditableText),
          ),
        )
        .focusNode
        .hasFocus,
    isTrue,
    reason: 'typing requires focus on the actual editable field',
  );
  await tester.enterText(
    find.descendant(
      of: find.byType(AgentPanel),
      matching: find.byType(TextField),
    ),
    value,
  );
  await tester.pump();
  expect(
    tester
        .widget<TextField>(
          find.descendant(
            of: find.byType(AgentPanel),
            matching: find.byType(TextField),
          ),
        )
        .controller!
        .text,
    value,
    reason: 'the exact new prompt must be visible before starting a run',
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());
  testWidgets(
    'actual packaged model installs, survives idle heartbeat, fences instance stop and restores completed command history',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: Text('真实受管模型验证'))),
      );
      final environment = (await const MethodChannel('orange_agent/platform')
          .invokeMapMethod<String, dynamic>('modelServiceEnvironment'))!;
      final contents = environment['contentsDirectory'] as String;
      final manifest = jsonDecode(
        await File('$contents/Resources/OrangeModelService/manifest.json')
            .readAsString(),
      ) as Map<String, dynamic>;
      expect(
        manifest['test_model_included'],
        isTrue,
        reason: 'explicit fixed-weight acceptance payload required; never skip real inference',
      );
      final data = await managedFixtureState();
      final ipc = await Directory.systemTemp.createTemp('om');
      final workspace = await Directory.systemTemp.createTemp('om-work-');
      final sentinel = 'MANAGED_${DateTime.now().microsecondsSinceEpoch}';
      await File('${workspace.path}/proof.txt').writeAsString(sentinel);
      String? handle;
      String? activeInstance;
      Object? primaryFailure;
      try {
        var host = await reopen(data.path);
        handle = host.handle;
        Future<ModelServiceView> configure() async {
          for (var attempt = 0; attempt < 100; attempt++) {
            try {
              return await configureModelService(
                handle: host.handle,
                contentsDirectory: contents,
                ipcDirectory: ipc.path,
                osVersion: environment['osVersion'] as String,
              );
            } on BridgeError catch (error) {
              if (error.code != 'MODEL_SERVICE_BUSY') rethrow;
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
          }
          throw StateError('Previous model owner did not drain');
        }

        var service = await configure();
        expect(service.phase, 'idle');
        expect(service.installed, isFalse);
        service = await importModel(
          handle: host.handle,
          operationId: 'managed-import-1',
          selectedFile:
              '$contents/Resources/OrangeModelService/test-model.gguf',
        );
        await closeModelImport(
          handle: host.handle,
          operationId: 'managed-import-1',
        );
        expect(service.installed, isTrue);
        service = await startOwnedModel(
          handle: host.handle,
          requestId: 'managed-start-1',
        );
        activeInstance = service.instanceId;
        expect(service.phase, 'ready');
        expect(activeInstance, isNotNull);
        debugPrint(
          'Managed model ready; checking35 seconds with no Journal commands',
        );
        await Future<void>.delayed(const Duration(seconds: 35));
        expect((await inspectModelService(handle: host.handle)).phase, 'ready');
        expect(
          (await startOwnedModel(
            handle: host.handle,
            requestId: 'managed-start-1',
          )).instanceId,
          activeInstance,
        );
        await expectLater(
          stopOwnedModel(handle: host.handle, instanceId: 'wrong-instance'),
          throwsA(
            isA<BridgeError>().having(
              (e) => e.code,
              'code',
              'MODEL_INSTANCE_CHANGED',
            ),
          ),
        );
        await checkpointServiceFacts(
          host.handle,
          data,
          'after_wrong_instance_denial',
        );
        final grant = await authorizeWorkspace(
          handle: host.handle,
          requestId: 'managed-workspace',
          selectedDirectory: workspace.path,
        );
        var run =
            await startRun(
              handle: host.handle,
              workspaceId: grant.workspaceId,
              requestId: 'managed-run',
              prompt: 'Use read_file to read proof.txt with the relative path proof.txt. Do not guess its content. After the tool result is returned answer with the exact file text.',
            ).onError<BridgeError>((error, stack) async {
              await checkpointServiceFacts(
                host.handle,
                data,
                'start_run_refused',
              );
              Error.throwWithStackTrace(
                StateError('Actual managed start rejected: ${error.code}'),
                stack,
              );
            });
        await checkpointServiceFacts(host.handle, data, 'run_created');
        var approvals = 0;
        String? savedHead;
        if (const bool.fromEnvironment('ORANGE_CHECKPOINT_UI')) {
          final result = await exerciseCheckpointPanel(
            tester,
            host.handle,
            grant,
            run,
            sentinel,
          );
          run = result.run;
          approvals = result.approvals;
          savedHead = result.head;
        }
        for (var step = 0; step < 16 && run.phase != 'completed'; step++) {
          expect(['ready', 'tools_pending'], contains(run.phase));
          if (run.pending.isNotEmpty) {
            await expectLater(
              advanceRun(
                handle: host.handle,
                runId: run.runId,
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
            for (final tool in run.pending.toList()) {
              final args =
                  jsonDecode(tool.argumentsJson) as Map<String, dynamic>;
              expect(tool.toolName, 'read_file');
              expect(args['path'], 'proof.txt');
              run = await approveTool(
                handle: host.handle,
                runId: run.runId,
                operationId: tool.operationId,
                expectedDigest: tool.argumentDigest,
              );
              approvals++;
            }
          }
          run = await advanceRun(
            handle: host.handle,
            runId: run.runId,
            expectedRevision: run.revision,
          );
        }
        expect(run.phase, 'completed');
        expect(run.finalText, contains(sentinel));
        expect(approvals, greaterThan(0));
        Future<void> stopCurrent() async {
          expect(
            (await stopOwnedModel(
              handle: host.handle,
              instanceId: activeInstance!,
            )).phase,
            'stopped',
          );
        }

        Future<void> Function()? verifyWithdrawal;
        if (const bool.fromEnvironment('ORANGE_LOCAL_SCHEDULE_UI')) {
          verifyWithdrawal = await exerciseLocalSummaryWindow(
            tester,
            host.handle,
            grant,
            stopCurrent,
          );
        } else {
          await stopCurrent();
        }
        final first = activeInstance;
        activeInstance = null;
        service =
            await startOwnedModel(
              handle: host.handle,
              requestId: 'managed-start-2',
            ).onError<BridgeError>((error, stack) async {
              await checkpointServiceFacts(
                host.handle,
                data,
                'second_model_start_refused',
              );
              Error.throwWithStackTrace(
                StateError(
                  'Second managed model start rejected: ${error.code}',
                ),
                stack,
              );
            });
        activeInstance = service.instanceId;
        expect(service.phase, 'ready');
        expect(activeInstance, isNot(first));
        if (verifyWithdrawal != null) await verifyWithdrawal();
        expect(
          (await cancelModelStart(
            handle: host.handle,
            requestId: 'managed-start-1',
          )).instanceId,
          activeInstance,
        );
        expect((await inspectModelService(handle: host.handle)).phase, 'ready');
        await closeHost(handle: host.handle);
        handle = null;
        final receipt = File('${data.path}/m/process.json');
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        var stopped = false;
        while (DateTime.now().isBefore(deadline)) {
          final value =
              jsonDecode(await receipt.readAsString()) as Map<String, dynamic>;
          if (value['phase'] == 'stopped' &&
              value['instance_id'] == activeInstance) {
            stopped = true;
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(
          stopped,
          isTrue,
          reason: 'Host close must request actual owned helper/model cleanup',
        );
        activeInstance = null;
        host = await reopen(data.path);
        handle = host.handle;
        if (savedHead != null) {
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
          final restored = await inspectRunCheckpoint(
            handle: host.handle,
            runId: run.runId,
          );
          expect(restored?.checkpointId, savedHead);
          expect(restored?.resumeStatus, 'current');
          expect(restored?.phase, 'completed');
          debugPrint(
            'DESKTOP_CHECKPOINT_REOPEN originalHead=true explicitAccess=true',
          );
          await exerciseForkWindow(tester, host.handle, run);
        }
        service = await configure();
        expect(service.phase, 'stopped');
        expect(service.installed, isTrue);
        expect(
          (await startOwnedModel(
            handle: host.handle,
            requestId: 'managed-start-2',
          )).phase,
          'stopped',
          reason: 'completed start request must not launch again after reopen',
        );
        await cancelModelStart(
          handle: host.handle,
          requestId: 'cancel-before-start',
        );
        await expectLater(
          startOwnedModel(
            handle: host.handle,
            requestId: 'cancel-before-start',
          ),
          throwsA(
            isA<BridgeError>().having(
              (e) => e.code,
              'code',
              'MODEL_START_CANCELLED',
            ),
          ),
        );
        await closeHost(handle: host.handle);
        handle = null;
        final prior = await receipt.readAsString();
        final unowned = jsonDecode(prior) as Map<String, dynamic>;
        unowned['phase'] = 'ready';
        unowned['pid'] = pid;
        await receipt.writeAsString(jsonEncode(unowned));
        host = await reopen(data.path);
        handle = host.handle;
        service = await configure();
        expect(service.phase, 'recovery_required');
        await expectLater(
          startOwnedModel(
            handle: host.handle,
            requestId: 'unowned-must-not-start',
          ),
          throwsA(
            isA<BridgeError>().having(
              (e) => e.code,
              'code',
              'MODEL_RECOVERY_REQUIRED',
            ),
          ),
        );
        await expectLater(
          stopOwnedModel(handle: host.handle, instanceId: service.instanceId!),
          throwsA(
            isA<BridgeError>().having(
              (e) => e.code,
              'code',
              'MODEL_RECOVERY_REQUIRED',
            ),
          ),
        );
        await closeHost(handle: host.handle);
        handle = null;
        // Restore the exact confirmed receipt altered only by this fixture;
        // product code never synthesizes a stopped record or signals stored PID.
        await receipt.writeAsString(prior);
        host = await reopen(data.path);
        handle = host.handle;
        service = await configure();
        expect(service.phase, 'stopped');
        await expectLater(
          startOwnedModel(
            handle: host.handle,
            requestId: 'cancel-before-start',
          ),
          throwsA(
            isA<BridgeError>().having(
              (e) => e.code,
              'code',
              'MODEL_START_CANCELLED',
            ),
          ),
        );
        debugPrint(
          jsonEncode({
            'managedModelAcceptance': true,
            'realWeightsImported': true,
            'idleHeartbeatSeconds': 35,
            'actualModelResultMatched': true,
            'approvals': approvals,
            'restartNoReplay': true,
            'modelStopped': true,
          }),
        );
      } catch (error) {
        primaryFailure = error;
        debugPrint(
          jsonEncode({
            'managedPrimaryFailure': failureFacts(error),
            'fixtureState': data.path,
          }),
        );
        rethrow;
      } finally {
        await cleanupAfter(
          primaryFailure,
          () => confirmedCleanup(
            handle,
            [data, ipc, workspace],
            noHandleStopped: activeInstance == null,
            retainFixtures: primaryFailure != null,
          ),
        );
      }
    },
  );
  Future<void> runManagedWindow(
    WidgetTester tester, {
    required bool quoteOnly,
  }) async {
    const platform = MethodChannel('orange_agent/platform');
    final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
    final previousPolicy = binding.framePolicy;
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
    addTearDown(() {
      binding.framePolicy = previousPolicy;
    });
    final environment = (await platform.invokeMapMethod<String, dynamic>(
      'modelServiceEnvironment',
    ))!;
    final contents = environment['contentsDirectory'] as String;
    final data = await managedFixtureState();
    final ipc = await Directory.systemTemp.createTemp('omu');
    final workspace = await Directory.systemTemp.createTemp('omu-work-');
    final sentinel = 'MANAGED_UI_${DateTime.now().microsecondsSinceEpoch}';
    await File('${workspace.path}/proof.txt').writeAsString(sentinel);
    String? handle;
    var uiCompleted = false;
    Object? primaryFailure;
    var stage = 'setup';
    try {
      final host = await reopen(data.path);
      handle = host.handle;
      final released = <String>[];
      var pickCoder = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(platform, (call) async {
            switch (call.method) {
              case 'modelServiceEnvironment':
                return {...environment, 'ipcDirectory': ipc.path};
              case 'chooseModelFile':
                return {
                  'selectionId': pickCoder
                      ? 'managed-coder-import'
                      : 'managed-ui-import',
                  'path': pickCoder
                      ? '$contents/Resources/OrangeModelService/test-coder.gguf'
                      : '$contents/Resources/OrangeModelService/test-model.gguf',
                };
              case 'chooseLocalTxt':
                expectSync(call.arguments, workspace.path);
                return 'proof.txt';
              case 'chooseWorkspace':
                return {
                  'selectionId': 'managed-ui-work',
                  'path': workspace.path,
                };
              case 'releaseModelSelection':
                try {
                  await importModel(
                    handle: host.handle,
                    operationId: pickCoder
                        ? 'managed-coder-import'
                        : 'managed-ui-import',
                    selectedFile: pickCoder
                        ? '$contents/Resources/OrangeModelService/test-coder.gguf'
                        : '$contents/Resources/OrangeModelService/test-model.gguf',
                  );
                  throw StateError('Closed import scope was reused');
                } on BridgeError catch (error) {
                  expectSync(error.code, 'MODEL_IMPORT_CLOSED');
                }
                released.add('model');
                return null;
              case 'releaseWorkspaceSelection':
                expectSync(
                  (await listWorkspaces(
                    handle: host.handle,
                    includeRevoked: false,
                  )).every((row) => !row.sessionAccess),
                  isTrue,
                );
                released.add('workspace');
                return null;
              default:
                throw StateError('unexpected platform fixture callback');
            }
          });
      await tester.pumpWidget(OrangeDesktopApp(connect: () async => host));
      await until(tester, () => find.text('导入模型文件').evaluate().isNotEmpty);
      Future<void> guideAction(String name) async {
        final button = find.byKey(ValueKey(name));
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      await guideAction('guide-path-local');
      expect(find.textContaining('尚未导入模型'), findsOneWidget);
      await guideAction('guide-models');
      expect(find.text('本地模型').hitTestable(), findsOneWidget);
      expect(released, isEmpty);
      expect(
        (await inspectModelService(handle: host.handle)).instanceId,
        isNull,
      );
      debugPrint('GUIDE_NO_IMPLICIT_MODEL_OR_GRANT');
      Future<void> press(String label) async {
        final button = find.text(label);
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pump();
      }

      await press('核对权重缓存');
      await until(tester, () => find.text('缓存中尚无权重').evaluate().isNotEmpty);
      final emptyCache = await inspectModelCache(handle: host.handle);
      expect(emptyCache.state, 'absent');
      final cacheRoot = Directory('${data.path}/models');
      final prefix = File('${cacheRoot.path}/${emptyCache.sha256}.part');
      final localImport = File('${cacheRoot.path}/${emptyCache.sha256}.import');
      final unrelated = File('${cacheRoot.path}/${'a' * 64}.part');
      await prefix.writeAsBytes([1, 2, 3, 4, 5]);
      await localImport.writeAsBytes([6, 7, 8]);
      await unrelated.writeAsBytes([9]);
      await press('核对权重缓存');
      await until(
        tester,
        () => find
            .text('下载暂存 5 / ${emptyCache.expectedBytes} 字节')
            .evaluate()
            .isNotEmpty,
      );
      expect(
        find.text('导入暂存 3 / ${emptyCache.expectedBytes} 字节'),
        findsOneWidget,
      );
      await press('清除未完成的模型文件');
      await press('保留暂存');
      await tester.pumpAndSettle();
      expect(await prefix.exists(), isTrue);
      await press('清除未完成的模型文件');
      await press('确认清除');
      await until(
        tester,
        () => find.text('已核对，本机没有该模型的暂存数据。').evaluate().isNotEmpty,
      );
      expect(await prefix.exists(), isFalse);
      expect(await localImport.exists(), isFalse);
      expect(await unrelated.readAsBytes(), [9]);
      await tester.ensureVisible(find.text('导入模型文件'));
      await tester.tap(find.text('导入模型文件'));
      await until(
        tester,
        () => find.text('模型文件已校验并保存到本机。').evaluate().isNotEmpty,
      );
      expect(released, contains('model'));
      await tester.ensureVisible(find.text('启动本地模型'));
      await tester.tap(find.text('启动本地模型'));
      await until(tester, () => find.text('服务已就绪').evaluate().isNotEmpty);
      await press('核对权重缓存');
      await until(
        tester,
        () => find.text('检测到权重文件正在被读取').evaluate().isNotEmpty,
      );
      expect(find.text('权重摘要已核验'), findsOneWidget);
      await guideAction('open-first-run-guide');
      await guideAction('guide-path-local');
      expect(find.textContaining('模型服务已就绪'), findsOneWidget);
      await guideAction('guide-workspace');
      expect(find.text('选择文件夹').hitTestable(), findsOneWidget);
      expect(
        await listWorkspaces(handle: host.handle, includeRevoked: false),
        isEmpty,
      );
      debugPrint('GUIDE_READY_MODEL_EXPLICIT_WORKSPACE');
      await tester.ensureVisible(find.text('选择文件夹'));
      await tester.tap(find.text('选择文件夹'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('连接本地模型'));
      await tester.tap(find.text('连接本地模型'));
      await tester.pumpAndSettle();
      expect(find.text('orange-local-qwen-v1'), findsOneWidget);
      await tester.ensureVisible(
        find.descendant(
          of: find.byType(AgentPanel),
          matching: find.byType(DropdownButtonFormField<String>),
        ),
      );
      await tester.tap(
        find.descendant(
          of: find.byType(AgentPanel),
          matching: find.byType(DropdownButtonFormField<String>),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(workspace.path).last);
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.descendant(
          of: find.byType(AgentPanel),
          matching: find.byType(TextField),
        ),
      );
      final currentScope =
          (await listWorkspaces(
            handle: host.handle,
            includeRevoked: false,
          )).singleWhere(
            (row) => row.sessionAccess && row.displayPath == workspace.path,
          );
      final selectedScope = HostWorkspaceRef(
        workspaceId: currentScope.workspaceId,
        permissionVersion: currentScope.permissionVersion,
        sessionToken: currentScope.sessionToken!,
      );
      Future<Map<String, dynamic>> wire(
        Map<String, dynamic> command, {
        HostWorkspaceRef? scope,
      }) async {
        final raw = await hostRequestV1(
          handle: host.handle,
          workspace: scope,
          request: jsonEncode({'schema_version': 1, 'command': command}),
        );
        final reply = jsonDecode(raw) as Map<String, dynamic>;
        expect(reply['schema_version'], 1);
        return reply['result'] as Map<String, dynamic>;
      }

      if (const bool.fromEnvironment('ORANGE_TXT_UI')) {
        stage = 'local-txt';
        Future<void> tap(String text) async {
          await tapRendered(tester, find.text(text));
          await tester.pump();
        }

        Future<TextHistory> read() => inspectLocalTxt(
          handle: host.handle,
          workspace: selectedScope,
          relativePath: 'proof.txt',
        );
        await tap('本机 TXT 问答');
        await tap('选择 TXT');
        bool shows(String fragment) => find
            .byWidgetPredicate(
              (w) =>
                  w is SelectableText && (w.data?.contains(fragment) ?? false),
            )
            .evaluate()
            .isNotEmpty;
        await until(tester, () => shows(sentinel));
        final first = await read();
        expect(first.turns, isEmpty);
        expect(first.source, sentinel);
        expect(shows(first.version), isTrue);
        for (var i = 0; i < 3; i++) {
          final input = find
              .descendant(
                of: find.byType(LocalTxtPanel),
                matching: find.byType(TextField),
              )
              .last;
          await tester.ensureVisible(input);
          await tester.enterText(
            input,
            i < 2
                ? 'What is the exact file content? Copy the entire code verbatim.'
                : 'Repeat that entire code exactly as written.',
          );
          await tester.pump();
          await tap('预览本次请求');
          await until(
            tester,
            () => find.text('仅批准本次本机问答').evaluate().isNotEmpty,
          );
          expect(shows(first.version), isTrue);
          expect(find.textContaining('处理位置  本机').evaluate(), isNotEmpty);
          if (i == 0) {
            await tap('拒绝');
            final refused = await read();
            expect(refused.turns, isEmpty);
            expect(refused.uncertainRequest, isNull);
            continue;
          }
          await tap('仅批准本次本机问答');
          await until(tester, () => find.text('取消推理').evaluate().isEmpty);
          final after = await read();
          expect(after.turns.length, i);
          expect(after.turns.last.answer, contains(sentinel));
          expect(shows(after.turns.last.answer), isTrue);
          expect(after.version, first.version);
        }
        await tap('本机 TXT 问答');
        await tap('本机 TXT 问答');
        await tap('选择 TXT');
        await until(tester, () => shows('答  '));
        expect((await read()).turns.length, 2);
        await tap('清除问答');
        await tap('确认清除');
        await until(tester, () => find.text('已清除本机问答。').evaluate().isNotEmpty);
        expect((await read()).turns, isEmpty);
        await tap('本机 TXT 问答');
        debugPrint(
          'TXT_UI declined=true approvals=2 sourceMatched=true restored=true erased=true selector=fixture',
        );
      }
      if (!quoteOnly) {
        stage = 'primary-read';
        debugPrint('managed-window: primary read');
        await enterEditablePrompt(
          tester,
          'Use read_file to read proof.txt with relative path proof.txt. After the tool result, answer with the exact file text.',
        );
        await tester.pump();
        await tester.ensureVisible(find.text('开始会话'));
        await tester.tap(find.text('开始会话'));
        await until(
          tester,
          () => find.text('批准这一次读取').evaluate().isNotEmpty,
          handle: host.handle,
        );
        expect(find.textContaining(sentinel), findsNothing);
        await tester.ensureVisible(find.text('追加运行指令'));
        await tester.tap(find.text('追加运行指令'));
        await tester.pumpAndSettle();
        final addition = find.widgetWithText(TextField, '下一步指令');
        await tester.ensureVisible(addition);
        await tester.enterText(
          addition,
          'The preceding tool result contains the answer. Reply now with its exact text. Do not call any more tools.',
        );
        await tester.ensureVisible(find.text('加入队列'));
        await tester.tap(find.text('加入队列'));
        await until(
          tester,
          () => find.text('已排队').evaluate().isNotEmpty,
          handle: host.handle,
        );
        expect(find.text('批准这一次读取'), findsOneWidget);
        await tester.ensureVisible(find.text('追加运行指令'));
        await tester.tap(find.text('追加运行指令'));
        await tester.pumpAndSettle();
        final controls = find.text('运行控制');
        await tester.ensureVisible(controls);
        await tester.tap(controls);
        await tester.pumpAndSettle();
        await until(
          tester,
          () => find.text('下一步的读取工具 · 修订 0').evaluate().isNotEmpty,
          handle: host.handle,
        );
        await tester.ensureVisible(find.text('请求暂停'));
        await tester.tap(find.text('请求暂停'));
        debugPrint('managed-window: awaiting pause receipt');
        await until(
          tester,
          () => find.text('宿主已确认暂停。').evaluate().isNotEmpty,
          handle: host.handle,
        );
        final pausedRun = tester
            .widget<AgentPanel>(find.byType(AgentPanel))
            .controller
            .runId!;
        final held = await inspectRun(handle: host.handle, runId: pausedRun);
        expect(held.phase, 'paused');
        expect(held.invocations, 1);
        expect(held.pending, hasLength(1));
        final reads = NativeAgentCommands(host.handle);
        final thread = await reads.locateThread(selectedScope, pausedRun);
        final active = await reads.activePause(
          selectedScope,
          thread,
          pausedRun,
        );
        expect(active?.state, 'paused');
        final instruction = (await reads.inputHistory(
          selectedScope,
          thread,
          pausedRun,
        )).receipts.single;
        for (var attempt = 0; attempt < 2; attempt++) {
          final p = await reads.pauseStatus(
            selectedScope,
            thread,
            pausedRun,
            active!.id,
          );
          expect(p.state, 'paused');
          final original = await reads.inputStatus(
            selectedScope,
            thread,
            pausedRun,
            instruction.id,
          );
          expect(original.state, 'queued');
        }
        final inspected = await inspectRun(
          handle: host.handle,
          runId: pausedRun,
        );
        expect(inspected.invocations, held.invocations);
        expect(inspected.revision, held.revision);
        expect(
          inspected.pending.single.operationId,
          held.pending.single.operationId,
        );
        debugPrint(
          'READ_ONLY_RECEIPTS checks=2 sameRevision=true sameTool=true',
        );
        stage = 'review-paused-tool-selection';
        debugPrint('managed-window: paused tool selection');
        final panelController = tester
            .widget<AgentPanel>(find.byType(AgentPanel))
            .controller;
        await until(
          tester,
          () =>
              !panelController.busy &&
              panelController.view?.runId == pausedRun &&
              panelController.view?.phase == 'paused',
          handle: host.handle,
        );
        if (find.widgetWithText(TextButton, '核对运行控制').evaluate().isEmpty) {
          await tester.ensureVisible(controls);
          await tester.tap(controls);
          await tester.pumpAndSettle();
        }
        for (final label in ['读取文件', '列举目录', '搜索文件名', '搜索文本']) {
          final chip = find.widgetWithText(FilterChip, label);
          await until(
            tester,
            () =>
                chip.evaluate().length == 1 &&
                tester.widget<FilterChip>(chip).onSelected != null,
            handle: host.handle,
          );
          expect(
            tester.widget<FilterChip>(chip).selected,
            isTrue,
            reason: 'owner sees the original selected tool',
          );
          await tester.ensureVisible(chip);
          await tester.tap(chip);
          await tester.pumpAndSettle();
        }
        await tester.ensureVisible(find.text('应用到下一步'));
        await tester.tap(find.text('应用到下一步'));
        await until(
          tester,
          () => find.text('下一步的读取工具 · 修订 1').evaluate().isNotEmpty,
          handle: host.handle,
        );
        await tester.ensureVisible(find.text('解除当前暂停'));
        await tester.tap(find.text('解除当前暂停'));
        await until(
          tester,
          () => find.text('请求暂停').evaluate().isNotEmpty,
          handle: host.handle,
        );
        await tester.ensureVisible(controls);
        await tester.tap(controls);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('批准这一次读取'));
        await tester.tap(find.text('批准这一次读取'));
        stage = 'await-read-result';
        await untilVisibleResult(tester, host.handle, sentinel);
        await tester.ensureVisible(find.text('运行指令回执'));
        await tester.tap(find.text('运行指令回执'));
        await until(
          tester,
          () => find.text('已进入模型步骤').evaluate().isNotEmpty,
          handle: host.handle,
        );
        await tester.ensureVisible(find.text('运行指令回执'));
        await tester.tap(find.text('运行指令回执'));
        await tester.pumpAndSettle();

        await until(
          tester,
          () => find.text('在同一线程中开始下一次运行').evaluate().isNotEmpty,
          handle: host.handle,
        );
        await tester.ensureVisible(find.text('在同一线程中开始下一次运行'));
        await tester.tap(find.text('在同一线程中开始下一次运行'));
        await tester.pump();
        final firstId = tester
            .widget<AgentPanel>(find.byType(AgentPanel))
            .controller
            .runId!;
        final firstTarget = (await wire({
          'type': 'locate_run',
          'run_id': firstId,
        }, scope: selectedScope))['target'];
        expect(firstTarget, {
          'thread_id': 'thread:$firstId',
          'run_id': firstId,
        });
        stage = 'history-lookup';
        final after = await reads.inputStatus(
          selectedScope,
          thread,
          pausedRun,
          instruction.id,
        );
        expect(after.state, 'applied');
        expect(
          (await reads.inputHistory(
            selectedScope,
            thread,
            pausedRun,
          )).receipts.length,
          1,
        );
        await tapRendered(tester, find.byTooltip('运行记录'));
        await until(
          tester,
          () => find.byType(WorkspaceHistory).evaluate().isNotEmpty,
        );
        final filter = find.descendant(
          of: find.byType(WorkspaceHistory),
          matching: find.byType(TextField),
        );
        await tester.enterText(filter, firstId);
        await until(
          tester,
          () => find.byKey(ValueKey(firstId)).evaluate().isNotEmpty,
        );
        await tapRendered(tester, find.byTooltip('关闭记录'));
        await tester.pumpAndSettle();
        debugPrint('HISTORY_LOOKUP originalRun=true appliedOnce=true');
        stage = 'prepare-second-search';
        final searchSentinel =
            'ORANGE_EVIDENCE_${DateTime.now().microsecondsSinceEpoch}';
        await File('${workspace.path}/proof.txt')
            .writeAsString('$searchSentinel\n');
        final priorController = tester
            .widget<AgentPanel>(find.byType(AgentPanel))
            .controller;
        final completedId = priorController.runId!;
        await until(
          tester,
          () => !priorController.busy && !priorController.cancelling,
        );
        await priorController.load(completedId);
        await tester.pump();
        expect(
          priorController.view,
          isNull,
          reason: 'a changed source must keep its original text hidden',
        );
        expect(
          priorController.active,
          isFalse,
          reason: 'the confirmed terminal Run has no active work',
        );
        expect(find.textContaining(sentinel), findsNothing);
        debugPrint(
          'TERMINAL_REDACTION completed=true sourceHidden=true retainedContent=false',
        );
        await tester.ensureVisible(
          find.descendant(
            of: find.byType(AgentPanel),
            matching: find.byType(TextField),
          ),
        );
        await enterEditablePrompt(
          tester,
          'Call search_text with exactly these arguments: {"path":".","query":"ORANGE_EVIDENCE_"}. Do not add optional fields. Do not call read_file. Wait for the search result. Then answer with the exact complete matching line text from its excerpt. Do not invent or shorten the content.',
        );
        await tester.pump();
        await tester.ensureVisible(find.text('开始会话'));
        stage = 'start-second-search';
        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '开始会话'))
              .onPressed,
          isNotNull,
          reason: 'a completed first run must allow a new search',
        );
        await tester.tap(find.text('开始会话'));
        stage = 'await-search-approval';
        await until(
          tester,
          () =>
              find.text('批准这一次搜索').evaluate().isNotEmpty &&
              tester
                      .widget<FilledButton>(
                        find.widgetWithText(FilledButton, '批准这一次搜索'),
                      )
                      .onPressed !=
                  null,
          handle: host.handle,
        );
        expect(find.text('搜索文本'), findsOneWidget);
        expect(find.textContaining(searchSentinel), findsNothing);
        final searchRun = (await listRuns(
          handle: host.handle,
          limit: 100,
        )).runs.where((run) => run.phase == 'tools_pending').single;
        final searchPreview = await inspectRun(
          handle: host.handle,
          runId: searchRun.runId,
        );
        final searchTarget = (await wire({
          'type': 'locate_run',
          'run_id': searchRun.runId,
        }, scope: selectedScope))['target'];
        expect(searchTarget, {
          'thread_id': 'thread:${searchRun.runId}',
          'run_id': searchRun.runId,
        });
        final proposed = await wire({
          'type': 'review_tool',
          'target': searchTarget,
          'operation_id': searchPreview.pending.single.operationId,
        }, scope: selectedScope);
        expect(proposed['type'], 'tool_review');
        final wrongBinding = {
          ...proposed['binding'] as Map<String, dynamic>,
          'target': {
            'thread_id': firstTarget['thread_id'],
            'run_id': searchRun.runId,
          },
        };
        expect(
          (await wire({
            'type': 'approve_tool',
            'binding': wrongBinding,
            'expires_unix': (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60)
                .toString(),
          }, scope: selectedScope))['code'],
          'forbidden',
        );
        expect(searchPreview.pending.length, 1);
        expect(searchPreview.pending.single.toolName, 'search_text');
        final searchArguments = jsonDecode(
          searchPreview.pending.single.argumentsJson,
        ) as Map<String, dynamic>;
        expect(searchArguments['path'], '.');
        expect(searchArguments['query'], 'ORANGE_EVIDENCE_');
        expect(searchArguments['regular_expression'] == true, isFalse);
        await tester.ensureVisible(find.text('批准这一次搜索'));
        await tester.tap(find.text('批准这一次搜索'));
        stage = 'await-search-result';
        await untilVisibleResult(tester, host.handle, searchSentinel);
        expect(
          (await inspectRun(
            handle: host.handle,
            runId: searchRun.runId,
          )).finalText,
          contains(searchSentinel),
        );
        final followup = {
          'thread_id': searchTarget['thread_id'],
          'run_id': 'ui-thread-continuation',
        };
        final request = {
          'type': 'start_run',
          'target': followup,
          'instruction': 'Wait for explicit advance',
        };
        final receipt = await wire(request, scope: selectedScope);
        expect(receipt, {
          'type': 'run_receipt',
          'target': followup,
          'phase': 'ready',
        });
        expect(await wire(request, scope: selectedScope), receipt);
        expect(
          (await wire({'type': 'cancel_run', 'target': followup}))['phase'],
          'cancelled',
        );
        expect(
          (await inspectRun(
            handle: host.handle,
            runId: 'ui-thread-continuation',
          )).invocations,
          0,
        );
        stage = 'source-deletion-refresh';
        await File('${workspace.path}/proof.txt').delete();
        await tester.ensureVisible(find.text('核对状态'));
        await tester.tap(find.text('核对状态'));
        await until(
          tester,
          () => find.textContaining('来源文件已改变').evaluate().isNotEmpty,
        );
        expect(find.textContaining(searchSentinel), findsNothing);
      }
      debugPrint('managed-window: ordered files');
      stage = 'ordered-files';
      final seed = DateTime.now().microsecondsSinceEpoch & 0xffffff;
      String code(int n) =>
          'ORANGE${(n & 0xffffff).toRadixString(16).toUpperCase().padLeft(6, '0')}';
      final texts = {'alpha.txt': code(seed), 'beta.txt': code(seed + 1)};
      for (final entry in texts.entries) {
        await File('${workspace.path}/${entry.key}')
            .writeAsString('${entry.value}\n');
      }
      await enterEditablePrompt(
        tester,
        'Call read_file twice. Use exactly {"path":"alpha.txt"} and exactly {"path":"beta.txt"}. Omit all optional fields.',
      );
      await tester.ensureVisible(find.text('逐字引用文件'));
      await tester.tap(find.text('逐字引用文件'));
      await until(
        tester,
        () => find.byType(AlertDialog).evaluate().length == 1,
      );
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ),
        'alpha.txt\nbeta.txt',
      );
      final submitQuote = find.widgetWithText(FilledButton, '开始引用');
      await until(
        tester,
        () =>
            submitQuote.evaluate().length == 1 &&
            tester.widget<FilledButton>(submitQuote).onPressed != null,
      );
      expect(
        tester.widget<FilledButton>(submitQuote).onPressed,
        isNotNull,
        reason: 'valid ordered paths enable the explicit dialog action',
      );
      debugPrint('managed-window: confirmed ordered path form');
      await tester.ensureVisible(submitQuote);
      await tester.tap(submitQuote);
      await until(
        tester,
        () => find.byType(AlertDialog).evaluate().isEmpty,
        handle: host.handle,
      );
      final quoteController = tester
          .widget<AgentPanel>(find.byType(AgentPanel))
          .controller;
      final approvedPaths = <String>{};
      final reviewed = <String>{};
      while (approvedPaths.length < 2) {
        await until(
          tester,
          () =>
              !quoteController.busy &&
              quoteController.view?.pending.isNotEmpty == true &&
              !reviewed.contains(
                quoteController.view!.pending.first.operationId,
              ),
          handle: host.handle,
        );
        final op = quoteController.view!.pending.first;
        debugPrint(
          'managed-window: reviewing ordered read ${approvedPaths.length + 1}',
        );
        final args = jsonDecode(op.argumentsJson) as Map<String, dynamic>;
        expect(op.toolName, 'read_file');
        expect(texts.containsKey(args['path']), isTrue);
        expect(
          args.entries.where((e) => e.key != 'path' && e.value != null),
          isEmpty,
        );
        final runId = quoteController.runId!;
        final button = find.byKey(
          ValueKey((runId, op.operationId, op.argumentDigest)),
        );
        await until(
          tester,
          () =>
              button.evaluate().length == 1 &&
              tester.widget<FilledButton>(button).onPressed != null,
          handle: host.handle,
        );
        await tapRendered(tester, button);
        await until(
          tester,
          () =>
              !quoteController.busy &&
              quoteController.view != null &&
              quoteController.view!.pending.every(
                (current) => current.operationId != op.operationId,
              ),
          handle: host.handle,
        );
        final binding = (await wire({
          'type': 'locate_run',
          'run_id': runId,
        }, scope: selectedScope))['target'];
        final page = (await wire({
          'type': 'reconnect',
          'target': binding,
          'limit': 100,
          'cursor': null,
        }, scope: selectedScope))['page'];
        final completed = (page['events'] as List).where(
          (event) =>
              event['event_name'] == 'operation.succeeded' &&
              event['operation_id'] == op.operationId,
        );
        expect(
          completed.length,
          1,
          reason: 'count each read only after its original operation succeeds',
        );
        expect(approvedPaths.add(args['path'] as String), isTrue);
        reviewed.add(op.operationId);
      }
      final expected = texts.values.join('\n');
      await until(
        tester,
        () =>
            quoteController.view?.phase == 'completed' &&
            quoteController.view?.finalText == expected,
        handle: host.handle,
      );
      final quoteRun = quoteController.runId!;
      final quoteTarget = (await wire({
        'type': 'locate_run',
        'run_id': quoteRun,
      }, scope: selectedScope))['target'];
      final quoteReceipt = (await wire({
        'type': 'quote_proof',
        'target': quoteTarget,
      }, scope: selectedScope))['receipt'];
      expect(quoteReceipt['source_count'], 2);
      expect(quoteReceipt['answer_sha256'], matches(RegExp(r'^[a-f0-9]{64}$')));
      final usageEvents =
          (await wire({
                'type': 'reconnect',
                'target': quoteTarget,
                'limit': 24,
                'cursor': null,
              }, scope: selectedScope))['page']['events']
              as List;
      final usageId =
          usageEvents.firstWhere(
                (e) => e['event_name'] == 'model.dispatched',
              )['invocation_id']
              as String;
      final usageReceipt = (await wire({
        'type': 'invocation_attribution',
        'target': quoteTarget,
        'invocation_id': usageId,
      }, scope: selectedScope))['receipt'];
      expect(usageReceipt['run_id'], quoteRun);
      expect(usageReceipt['state'], 'committed');
      final nativeFact = usageReceipt['usage'];
      expect(
        BigInt.parse(nativeFact['input_tokens']),
        greaterThan(BigInt.zero),
      );
      expect(
        BigInt.parse(nativeFact['output_tokens']),
        greaterThan(BigInt.zero),
      );
      await tapRendered(tester, find.text('模型调用用量'));
      await until(
        tester,
        () => find.widgetWithText(TextButton, usageId).evaluate().isNotEmpty,
        handle: host.handle,
      );
      final usageButton = find.widgetWithText(TextButton, usageId);
      await tapRendered(tester, usageButton);
      final usageLabel =
          "输入 ${nativeFact['input_tokens']} tokens · 输出 ${nativeFact['output_tokens']} tokens";
      await until(
        tester,
        () => find.textContaining(usageLabel).evaluate().isNotEmpty,
        handle: host.handle,
      );
      await File('${workspace.path}/alpha.txt').writeAsString('changed\n');
      await tapRendered(tester, find.widgetWithText(OutlinedButton, '核对状态'));
      await until(
        tester,
        () => find.textContaining('来源文件已改变').evaluate().isNotEmpty,
      );
      expect(find.text(expected), findsNothing);
      await tapRendered(tester, find.widgetWithText(TextButton, '停止本地模型'));
      await until(tester, () => find.text('服务已停止').evaluate().isNotEmpty);
      final stoppedCache = await inspectModelCache(handle: host.handle);
      expect(stoppedCache.state, 'verified');
      expect(stoppedCache.readLeaseObserved, isFalse);
      expect(stoppedCache.sha256, emptyCache.sha256);
      if (const bool.fromEnvironment('ORANGE_CODER_UI')) {
        stage = 'switch-code-model';
        const coder = 'qwen2.5-coder-0.5b-instruct-q4_k_m.gguf';
        const original = 'qwen2.5-0.5b-instruct-q4_k_m.gguf';
        await tapRendered(tester, find.text('切换到代码模型'));
        await until(tester, () => find.text(coder).evaluate().isNotEmpty);
        expect(find.text('下载审核模型'), findsNothing);
        expect(
          (await inspectModelService(handle: host.handle)).installed,
          isFalse,
        );
        pickCoder = true;
        await tapRendered(tester, find.text('导入模型文件'));
        await until(
          tester,
          () => find.text('模型文件已校验并保存到本机。').evaluate().isNotEmpty,
        );
        final coderCache = await inspectModelCache(handle: host.handle);
        expect(
          coderCache.sha256,
          '1d9614638d18024d0fbb36575a15f1302a3adf044df10345688ec4f6e1c4ff32',
        );
        expect(coderCache.sha256, isNot(emptyCache.sha256));
        await tapRendered(tester, find.text('启动本地模型'));
        await until(tester, () => find.text('服务已就绪').evaluate().isNotEmpty);
        final connected = await currentModelConnection(handle: host.handle);
        expect(connected.displayName, 'orange-local-qwen-coder-v1');
        try {
          await chooseLocalModel(
            handle: host.handle,
            expectedFile: coder,
            file: original,
          );
          fail('active model switch was accepted');
        } on BridgeError catch (e) {
          expect(e.code, 'MODEL_SERVICE_BUSY');
        }
        try {
          await startRun(
            handle: host.handle,
            workspaceId: selectedScope.workspaceId,
            requestId: 'coder-must-refuse',
            prompt: 'Use a tool',
          );
          fail('tool run was accepted with TXT-only capability');
        } on BridgeError catch (e) {
          expect(e.code, 'MODEL_CAPABILITY_UNAVAILABLE');
        }
        final source =
            'const project = "ORANGE_${DateTime.now().microsecondsSinceEpoch}";';
        await File('${workspace.path}/sample.txt').writeAsString(source);
        final reviewed = await previewLocalTxt(
          handle: host.handle,
          workspace: selectedScope,
          relativePath: 'sample.txt',
          question: 'Copy the entire line of code exactly as written.',
        );
        expect(reviewed.content, source);
        expect(reviewed.modelId, connected.modelId);
        final answer = await confirmLocalTxt(
          handle: host.handle,
          workspace: selectedScope,
          requestId: reviewed.requestId,
          reviewDigest: reviewed.reviewDigest,
          confirmed: true,
        );
        expect(answer.turns.single.answer, contains(source.split('"')[1]));
        await tapRendered(tester, find.widgetWithText(TextButton, '停止本地模型'));
        await until(tester, () => find.text('服务已停止').evaluate().isNotEmpty);
        await tapRendered(tester, find.text('切换到通用模型'));
        await until(tester, () => find.text(original).evaluate().isNotEmpty);
        expect(
          (await inspectModelCache(handle: host.handle)).sha256,
          emptyCache.sha256,
        );
        await tapRendered(tester, find.text('启动本地模型'));
        await until(tester, () => find.text('服务已就绪').evaluate().isNotEmpty);
        expect(
          (await currentModelConnection(handle: host.handle)).modelId,
          isNot(connected.modelId),
        );
        try {
          await previewLocalTxt(
            handle: host.handle,
            workspace: selectedScope,
            relativePath: 'sample.txt',
            question: 'repeat',
            previous: reviewed.requestId,
          );
          fail('prior model context must not be silently included');
        } on BridgeError catch (e) {
          expect(e.code, 'TXT_MODEL_CHANGED');
        }
        await tapRendered(tester, find.widgetWithText(TextButton, '停止本地模型'));
        await until(tester, () => find.text('服务已停止').evaluate().isNotEmpty);
        debugPrint(
          'MODEL_SWITCH localOnly=true differentDigest=true toolsDenied=true txtMatched=true switchBack=true',
        );
      }

      debugPrint(
        'PASS actual Flutter cache inspection, confirmed staging cleanup, unrelated bytes retained and active model lease released on stop',
      );
      expect((await inspectModelService(handle: host.handle)).phase, 'stopped');
      await tester.pumpWidget(const SizedBox.shrink());
      await until(tester, () => released.contains('workspace'));
      debugPrint(
        jsonEncode({
          'managedUiAcceptance': true,
          'actualOrderedQuote': true,
          'displayedNativeUsageFact': nativeFact['fact_id'],
          'orderedQuoteApprovedPaths': approvedPaths.length,
          'actualWeights': true,
          'actualModel': true,
          'resultMatched': true,
          'explicitToolApproval': true,
          'quoteFromFreshWorkspace': quoteOnly,
          if (!quoteOnly) ...{
            'sharedKernelNamedThreads': true,
            'queuedInputAppliedNextStep': true,
            'pauseConfirmedBeforeTool': true,
            'emptyNextToolView': true,
            'crossThreadApprovalDenied': true,
            'cancelledContinuationModelCalls': 0,
            'actualTextSearch': true,
            'exactSearchScopeApproved': true,
            'deletedSearchSourceCleared': true,
          },
          'modelStopped': true,
          'nativeSelectorCallbacks':
              'explicit test-owned file/directory fixtures',
        }),
      );
      uiCompleted = true;
    } catch (error) {
      primaryFailure = error;
      debugPrint(
        jsonEncode({
          'managedPrimaryFailure': failureFacts(error),
          'stage': stage,
          'fixtureState': data.path,
        }),
      );
      try {
        final runs = handle == null
            ? <RunSummary>[]
            : (await listRuns(
                handle: handle,
                limit: 20,
              ).timeout(const Duration(seconds: 2))).runs;
        final details = <Map<String, Object?>>[];
        for (final row in runs) {
          final detail = <String, Object?>{
            'run': row.runId,
            'phase': row.phase,
            'steps': row.steps,
            'invocations': row.invocations,
          };
          try {
            final view = await inspectRun(
              handle: handle!,
              runId: row.runId,
            ).timeout(const Duration(seconds: 2));
            detail['failure'] = view.failure;
            detail['pending'] = view.pending
                .map((p) => {'tool': p.toolName, 'arguments': p.argumentsJson})
                .toList();
          } on BridgeError catch (failure) {
            detail['viewError'] = failure.code;
          }
          details.add(detail);
        }
        final labels = tester
            .widgetList<Text>(find.byType(Text))
            .map((w) => w.data)
            .whereType<String>()
            .where(
              (text) => RegExp('操作|来源|授权|隐藏|停止|已完成|需要|未知|没有').hasMatch(text),
            )
            .take(30)
            .toList();
        final service = handle == null
            ? null
            : await inspectModelService(handle: handle)
                  .timeout(const Duration(seconds: 2));
        final evidenceFile = File('${data.path}/m/failure.json');
        final failureEvidence = await evidenceFile.exists()
            ? jsonDecode(await evidenceFile.readAsString())
            : null;
        debugPrint(
          jsonEncode({
            'modelService': service == null
                ? null
                : {'phase': service.phase, 'failure': service.failure},
            'modelFailureEvidence': failureEvidence,
            'managedUiFailureStage': stage,
            'exceptionType': error.runtimeType.toString(),
            'runs': details,
            'statusLabels': labels,
          }),
        );
      } catch (diagnosticError) {
        debugPrint(
          'Managed UI diagnostics unavailable at $stage: ${diagnosticError.runtimeType}',
        );
      }
      rethrow;
    } finally {
      try {
        await cleanupAfter(primaryFailure, () async {
          await tester.pumpWidget(const SizedBox.shrink());
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(platform, null);
        });
      } finally {
        await cleanupAfter(
          primaryFailure,
          () => confirmedCleanup(handle, [
            data,
            ipc,
            workspace,
          ], retainFixtures: !uiCompleted),
        );
      }
    }
  }

  testWidgets(
    'ordered file quotation in a fresh managed model window',
    (tester) => runManagedWindow(tester, quoteOnly: true),
  );
  testWidgets(
    'production model buttons import and start a real packaged model before explicit Agent tool approval',
    (tester) => runManagedWindow(tester, quoteOnly: false),
  );
}
