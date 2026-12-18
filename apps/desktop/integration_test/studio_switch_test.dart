import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/model_controller.dart';
import 'package:orange_desktop/model_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';

import 'owned_model_fixture.dart';
import 'reopen_host.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());
  testWidgets(
    'two pinned CPU models share a workbench without sharing a thread',
    (t) async {
      await t.pumpWidget(const MaterialApp(home: Scaffold()));
      final env = (await const MethodChannel('orange_agent/platform')
          .invokeMapMethod<String, dynamic>('modelServiceEnvironment'))!;
      final bundle = env['contentsDirectory'] as String;
      final state = await managedFixtureState();
      final ipc = await Directory.systemTemp.createTemp('oss');
      final folder = await Directory.systemTemp.createTemp('switch-work-');
      Object? primary;
      String? handle;
      try {
        final h = (await reopenHost(state.path)).handle;
        handle = h;
        final gateway = ChatGateway(h);
        final service = ModelController(h, beforeStop: () {});
        addTearDown(service.dispose);
        service.publish(
          await configureModelService(
            handle: h,
            contentsDirectory: bundle,
            ipcDirectory: ipc.path,
            osVersion: env['osVersion'] as String,
          ),
        );
        Future<ModelConnectionView> start(String name, String? fixture) async {
          if (service.view!.modelName != name) {
            await service.select(service.view!.modelName, name);
            expect(service.view!.modelName, name);
          }
          if (fixture != null) {
            final id = 'import-$fixture';
            final installed = await importModel(
              handle: h,
              operationId: id,
              selectedFile:
                  '$bundle/Resources/OrangeModelService/$fixture.gguf',
            );
            await closeModelImport(handle: h, operationId: id);
            service.publish(installed);
          }
          expect((await service.start()).phase, 'ready');
          return gateway.localModel();
        }

        Future<void> stop() async {
          await service.stop();
          expect(service.view!.phase, 'stopped');
          expect(service.error, isNull);
        }

        Future<void> inventory({required bool installed}) async {
          final before = await inspectModelService(handle: h);
          expect(before.phase, installed ? 'stopped' : 'idle');
          if (!installed) expect(before.instanceId, isNull);
          await t.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: ModelPanel(controller: service),
                ),
              ),
            ),
          );
          await t.pumpAndSettle();
          Future<void> tap(String key) async {
            final target = find.byKey(ValueKey(key));
            await t.ensureVisible(target);
            await t.pumpAndSettle();
            await t.tap(target);
            await t.pumpAndSettle();
          }

          await tap('setup-options');
          await tap('setup-models');
          final watch = Stopwatch()..start();
          while (find.text('正在校验文件…').evaluate().isNotEmpty) {
            if (watch.elapsed.inSeconds > 45) fail('Cache inventory timed out');
            await t.pump(const Duration(milliseconds: 100));
          }
          for (final file in [
            ModelController.generalFile,
            ModelController.coderFile,
          ]) {
            final row = t.widget<Text>(
              find.byKey(ValueKey('setup-status-$file')),
            );
            expect(row.data, installed ? equals('桌面缓存已校验') : contains('缺少文件'));
          }
          expect(await inspectModelService(handle: h), before);
          await t.pumpWidget(const MaterialApp(home: Scaffold()));
          await t.pump();
          debugPrint(
            'SETUP_MODELS installed=$installed unchanged=true started=false',
          );
        }

        await inventory(installed: false);
        final general = await start(ModelController.generalFile, 'test-model');
        final ws = await authorizeWorkspace(
          handle: h,
          requestId: 'studio-switch',
          selectedDirectory: folder.path,
        );
        final scope = HostWorkspaceRef(
          workspaceId: ws.workspaceId,
          permissionVersion: ws.permissionVersion,
          sessionToken: ws.sessionToken!,
        );
        final project = await createStudioProject(
          handle: h,
          title: 'Switch',
          workspace: scope,
        );
        final first = await createStudioSession(
          handle: h,
          projectId: 'personal',
        );
        Future<StudioSession> send(
          StudioSession s,
          String model,
          String question, {
          List<int> history = const [],
          String protocol = 'chat_completions',
        }) async {
          final id = await gateway.prepareLocal();
          return sendStudioTurn(
            handle: h,
            id: s.head.id,
            revision: s.head.revision,
            requestId: id,
            modelId: model,
            question: question,
            selection: StudioContext(
              ordinals: Uint32List.fromList(history),
              protocol: protocol,
              outputLimit: 128,
            ),
          );
        }

        final original = await send(
          first,
          general.modelId,
          'Repeat only this code: APPLE427',
        );
        expect(original.turns.single.answer, contains('APPLE427'));
        Finder key(String value) => find.byKey(ValueKey('studio-$value'));
        Future<void> waitFor(bool Function() ready, String label) async {
          final watch = Stopwatch()..start();
          while (!ready()) {
            if (watch.elapsed.inSeconds > 60) {
              fail('Studio UI did not reach $label');
            }
            await t.pump(const Duration(milliseconds: 90));
          }
        }

        Future<void> render() async {
          await t.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: StudioPanel(
                  gateway: gateway,
                  workspaces: [ws],
                  coder: service.coder,
                  modelInstance: service.view!.instanceId,
                ),
              ),
            ),
          );
          await t.pump();
          await waitFor(
            () => key('row-${first.head.id}').evaluate().isNotEmpty,
            'session list',
          );
        }

        await render();
        await t.tap(key('row-${first.head.id}'));
        await waitFor(
          () => find.byTooltip('复制回答').evaluate().isNotEmpty,
          'original session',
        );
        await stop();
        final code = await start(ModelController.coderFile, 'test-coder');
        expect(code.modelId, isNot(general.modelId));
        expect(code.displayName, 'orange-local-qwen-coder-v1');
        await render();
        await waitFor(
          () => key('new-model-session').evaluate().isNotEmpty,
          'model mismatch',
        );
        Matcher denied(String code) =>
            throwsA(isA<BridgeError>().having((e) => e.code, 'code', code));
        await expectLater(
          send(original, code.modelId, 'different source', history: [1]),
          denied('CHAT_MODEL_CHANGED'),
        );
        await expectLater(
          send(original, general.modelId, 'stale source'),
          denied('CHAT_MODEL_CHANGED'),
        );
        await expectLater(
          startRun(
            handle: h,
            workspaceId: ws.workspaceId,
            requestId: 'coder-denied',
            prompt: 'Use a tool',
          ),
          denied('MODEL_CAPABILITY_UNAVAILABLE'),
        );
        expect(
          (await gateway.routes()).where((r) => r.location == 'managed'),
          isEmpty,
        );
        await t.enterText(key('input'), 'private old draft');
        await t.pump();
        expect(t.widget<IconButton>(key('send')).onPressed, isNull);
        await t.enterText(key('input'), '');
        await t.pump();
        await t.tap(key('new-model-session'));
        await waitFor(
          () =>
              key('new-model-session').evaluate().isEmpty &&
              key('input').evaluate().isNotEmpty,
          'clean session',
        );
        expect(t.widget<TextField>(key('input')).controller!.text, isEmpty);
        expect(find.byTooltip('复制回答'), findsNothing);
        await t.enterText(key('input'), 'Repeat only this code: BLUE529');
        await t.pump();
        await t.tap(key('send'));
        await waitFor(
          () => find.byTooltip('复制回答').evaluate().isNotEmpty,
          'coder answer',
        );
        final rows = await studioSessions(
          handle: h,
          projectId: 'personal',
          query: '',
          archived: false,
        );
        expect(rows, hasLength(2));
        final fresh = await openStudioSession(
          handle: h,
          id: rows.singleWhere((e) => e.id != first.head.id).id,
        );
        expect(fresh.modelId, code.modelId);
        expect(fresh.turns.single.usage!.selection.ordinals, isEmpty);
        expect(fresh.turns.single.answer, contains('BLUE529'));
        expect(fresh.turns.single.answer, isNot(contains('APPLE427')));
        final ticket = await gateway.prepareLocal();
        Future<StudioSession> attempt(String identity) => sendStudioTurn(
          handle: h,
          id: fresh.head.id,
          revision: fresh.head.revision,
          requestId: ticket,
          modelId: identity,
          question: 'This request must never run.',
          selection: StudioContext(
            ordinals: Uint32List(0),
            protocol: 'chat_completions',
            outputLimit: 64,
          ),
        );
        await expectLater(
          attempt(general.modelId),
          denied('CHAT_MODEL_CHANGED'),
        );
        await expectLater(attempt(code.modelId), denied('CHAT_STALE'));
        expect(
          (await openStudioSession(handle: h, id: fresh.head.id)).head.revision,
          fresh.head.revision,
        );
        debugPrint('STUDIO_TICKET replayDenied=true journalUnchanged=true');
        debugPrint(
          'STUDIO_SWITCH original=true fresh=true isolated=true toolsDenied=true',
        );
        await expectLater(
          send(fresh, code.modelId, 'a' * 2999, history: [1]),
          denied('CHAT_LIMIT'),
        );
        final follow = await send(
          fresh,
          code.modelId,
          'Repeat the code from my previous question.',
          history: [1],
          protocol: 'responses',
        );
        expect(follow.turns.last.usage!.selection.ordinals, [1]);
        expect(follow.turns.last.usage!.selection.protocol, 'responses');
        expect(follow.turns.last.answer, contains('BLUE529'));
        final edit = await forkStudioSession(
          handle: h,
          id: follow.head.id,
          revision: follow.head.revision,
          turns: 0,
        );
        expect(edit.turns, isEmpty);
        expect(edit.modelId, code.modelId);
        final draft = await createStudioSession(
          handle: h,
          projectId: 'personal',
        );
        await changeStudioSession(
          handle: h,
          id: draft.head.id,
          revision: draft.head.revision,
          action: 'draft',
          value: 'bound before turn one',
        );
        final saved = await openStudioSession(handle: h, id: draft.head.id);
        expect(saved.modelId, code.modelId);
        expect(saved.turns, isEmpty);
        File('${folder.path}/note.txt').writeAsStringSync('private reference');
        final selection = await studioReferences(
          handle: h,
          projectId: project,
          scope: scope,
          paths: ['note.txt'],
        );
        await expectLater(
          askStudioReferences(
            handle: h,
            projectId: project,
            scope: scope,
            plan: selection,
            requestId: await gateway.prepareLocal(),
            modelId: code.modelId,
            question: 'Copy the file',
          ),
          denied('MODEL_CAPABILITY_UNAVAILABLE'),
        );
        final linked = await createStudioSession(handle: h, projectId: project);
        final scoped = await send(
          linked,
          code.modelId,
          'Repeat only this code: READ672',
        );
        expect(scoped.turns.single.answer, contains('READ672'));
        await revokeWorkspace(
          handle: h,
          workspaceId: ws.workspaceId,
          expectedVersion: ws.permissionVersion,
        );
        await expectLater(
          openStudioSession(handle: h, id: linked.head.id),
          throwsA(isA<BridgeError>()),
        );
        await t.pumpWidget(const MaterialApp(home: Scaffold()));
        await stop();
        await inventory(installed: true);
        final restored = await start(ModelController.generalFile, null);
        expect(restored.modelId, general.modelId);
        for (final protected in [edit, saved]) {
          await expectLater(
            send(protected, restored.modelId, 'crossing'),
            denied('CHAT_MODEL_CHANGED'),
          );
          final again = await openStudioSession(
            handle: h,
            id: protected.head.id,
          );
          expect(again.head.revision, protected.head.revision);
          expect(again.draft, protected.draft);
          expect(again.head.unconfirmed, isFalse);
        }
        debugPrint(
          'STUDIO_SOURCES firstEditBound=true draftBound=true referencesDenied=true',
        );
        await expectLater(
          send(follow, restored.modelId, 'crossing'),
          denied('CHAT_MODEL_CHANGED'),
        );
        final current = await openStudioSession(handle: h, id: first.head.id);
        expect(current.head.revision, original.head.revision);
        expect(current.turns.single.answer, original.turns.single.answer);
        final resumed = await send(
          current,
          restored.modelId,
          'Repeat the code from my previous question.',
          history: [1],
        );
        expect(resumed.turns.last.answer, contains('APPLE427'));
        expect(resumed.turns.last.answer, isNot(contains('BLUE529')));
        await stop();
        debugPrint(
          'STUDIO_RETURN unchanged=true budgetDenied=true revoked=true stopped=true',
        );
      } catch (error) {
        primary = error;
        debugPrint('Switching failed: ${failureFacts(error)}');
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
