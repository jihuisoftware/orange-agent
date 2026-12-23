import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:orange_desktop/first_run_guide.dart';
import 'package:orange_desktop/main.dart';
import 'package:orange_desktop/model_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_markdown.dart';

import 'owned_model_fixture.dart';
import 'reopen_host.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());
  testWidgets('first local chat requires no folder and survives a restart', (
    t,
  ) async {
    await t.pumpWidget(const MaterialApp(home: Scaffold()));
    const platform = MethodChannel('orange_agent/platform');
    final env = (await platform.invokeMapMethod<String, dynamic>(
      'modelServiceEnvironment',
    ))!;
    final state = await managedFixtureState();
    final ipc = await Directory.systemTemp.createTemp('ofl');
    final prefs = LocalGuidePreference(() async => state.path);
    final messenger = t.binding.defaultBinaryMessenger;
    Object? primary;
    String? handle;
    var picked = 0, released = 0;
    final unexpected = <String>[];
    Finder key(String id) => find.byKey(ValueKey(id));
    Future<void> waitFor(String step, bool Function() ready) async {
      final until = DateTime.now().add(const Duration(seconds: 75));
      while (!ready()) {
        if (DateTime.now().isAfter(until)) fail('Timed out at $step');
        await t.pump(const Duration(milliseconds: 75));
      }
    }

    Future<void> tap(Finder finder) async {
      await waitFor('$finder', () => finder.evaluate().isNotEmpty);
      await t.ensureVisible(finder);
      await t.pumpAndSettle();
      await t.tap(finder);
      await t.pumpAndSettle();
    }

    Future<void> boot() async {
      final host = await reopenHost(state.path);
      handle = host.handle;
      await t.pumpWidget(
        OrangeDesktopApp(connect: () async => host, guidePreference: prefs),
      );
      await waitFor(
        'workbench',
        () => key('studio-input').evaluate().isNotEmpty,
      );
      await t.pumpAndSettle();
    }

    Future<StudioSession> session() async {
      final heads = await studioSessions(
        handle: handle!,
        projectId: 'personal',
        query: '',
        archived: false,
      );
      return openStudioSession(handle: handle!, id: heads.single.id);
    }

    Future<void> noGrants() async {
      expect(
        await listWorkspaces(handle: handle!, includeRevoked: true),
        isEmpty,
      );
      expect(unexpected, isEmpty);
      expect([picked, released], [1, 1]);
    }

    try {
      messenger.setMockMethodCallHandler(platform, (call) async {
        switch (call.method) {
          case 'modelServiceEnvironment':
            return {...env, 'ipcDirectory': ipc.path};
          case 'chooseModelFile':
            picked++;
            return {
              'selectionId': 'first-local-import',
              'path':
                  '${env['contentsDirectory']}/Resources/OrangeModelService/test-model.gguf',
            };
          case 'releaseModelSelection':
            if ((call.arguments as Map)['selectionId'] ==
                'first-local-import') {
              released++;
            }
            return null;
          default:
            unexpected.add(call.method);
            throw MissingPluginException();
        }
      });
      expect(await prefs.wasDismissed(), isFalse);
      await boot();
      // The workbench starts unobstructed. Open help through the actual header.
      expect(key('guide-path-local'), findsNothing);
      await tap(key('open-first-run-guide'));
      await tap(key('guide-path-local'));
      await waitFor(
        'missing model',
        () => find.textContaining('尚未导入模型').evaluate().isNotEmpty,
      );
      expect(picked, 0);
      await tap(key('guide-models'));
      final controller = t
          .widget<ModelPanel>(find.byType(ModelPanel))
          .controller;
      expect(controller.canInstall, isTrue);
      await tap(find.text('导入模型文件'));
      await waitFor('import', () => !controller.busy);
      expect(controller.canStart, isTrue);
      expect(controller.readyForStudio, isFalse);
      expect(key('model-open-studio'), findsNothing);
      await tap(find.text('启动本地模型'));
      await tap(key('model-open-studio'));
      expect(controller.readyForStudio, isTrue);
      const question = 'Repeat exactly this code: APPLE427';
      await t.enterText(key('studio-input'), question);
      await t.pumpAndSettle();
      final send = key('studio-send');
      await waitFor(
        'send enabled',
        () => t.widget<IconButton>(send).onPressed != null,
      );
      await tap(send);
      await waitFor(
        'assistant reply',
        () => t
            .widgetList<StudioMarkdown>(find.byType(StudioMarkdown))
            .any((w) => w.source.contains('APPLE427')),
      );
      final first = await session();
      expect(first.turns.single.question, question);
      expect(first.turns.single.answer, contains('APPLE427'));
      await noGrants();
      expect(await prefs.wasDismissed(), isTrue);
      debugPrint('FIRST_LOCAL import=true start=true reply=true workspaces=0');
      await controller.stop();
      expect(controller.view!.phase, 'stopped');
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
      await closeHost(handle: handle!);
      handle = null;
      await boot();
      final fresh = t
          .widget<ModelPanel>(find.byType(ModelPanel, skipOffstage: false))
          .controller;
      await waitFor('reopen model', () => fresh.canStart);
      expect(fresh.view!.phase, anyOf('idle', 'stopped'));
      expect(key('guide-path-local'), findsNothing);
      final restored = await session();
      expect(restored.head.id, first.head.id);
      expect(restored.turns.single.answer, first.turns.single.answer);
      await tap(key('open-first-run-guide'));
      await tap(key('guide-path-local'));
      await tap(key('guide-studio'));
      expect(key('studio-input'), findsOneWidget);
      expect(fresh.readyForStudio, isFalse);
      await noGrants();
      debugPrint('FIRST_REOPEN dismissed=true turns=1 autoStart=false');

      const draft = 'Keep this unsent text in the editor';
      // The reopened workbench autosaves new text into a separate draft.
      // Check both records so an accidental send or a duplicate cannot hide.
      Future<void> checkDraftAndOriginal() async {
        final heads = await studioSessions(
          handle: handle!,
          projectId: 'personal',
          query: '',
          archived: false,
        );
        expect(heads, hasLength(2));
        final saved = await openStudioSession(
          handle: handle!,
          id: heads.singleWhere((h) => h.id != first.head.id).id,
        );
        expect(saved.draft, draft);
        expect(saved.turns, isEmpty);
        expect(saved.head.unconfirmed, isFalse);
        final original = await openStudioSession(
          handle: handle!,
          id: heads.singleWhere((h) => h.id == first.head.id).id,
        );
        expect(original.turns.single.question, question);
        expect(original.turns.single.answer, first.turns.single.answer);
      }

      final input = key('studio-input');
      await t.enterText(input, draft);
      await t.pumpAndSettle();
      expect(t.widget<IconButton>(send).onPressed, isNull);
      final action = key('studio-model-action');
      expect(
        find.descendant(of: action, matching: find.text('启动本地模型')),
        findsOneWidget,
      );
      await tap(action);
      await waitFor(
        'workbench reconnect',
        () =>
            fresh.readyForStudio &&
            t.widget<IconButton>(send).onPressed != null,
      );
      expect(action, findsNothing);
      expect(t.widget<TextField>(input).controller!.text, draft);
      await checkDraftAndOriginal();
      await noGrants();
      debugPrint('FIRST_QUICK_START ready=true draftKept=true autoSend=false');
      await fresh.stop();

      // A saved folder can be unavailable after macOS drops session access.
      // Exercise a fresh host with that consent, without restoring file access.
      final external = await Directory.systemTemp.createTemp('ofw');
      var folder = external;
      try {
        final authorized = await authorizeWorkspace(
          handle: handle!,
          requestId: 'first-local-dormant',
          selectedDirectory: external.path,
        );
        expect(authorized.sessionAccess, isTrue);
        await t.pumpWidget(const SizedBox.shrink());
        await t.pumpAndSettle();
        await closeHost(handle: handle!);
        handle = null;
        folder = await external.rename('${external.path}-moved');
        await boot();
        final reopened = t
            .widget<ModelPanel>(find.byType(ModelPanel, skipOffstage: false))
            .controller;
        await waitFor(
          'reopened model preflight',
          () =>
              !reopened.configuring &&
              (reopened.view != null || reopened.error != null),
        );
        expect(reopened.error, isNull);
        expect(reopened.canStart, isTrue);
        await tap(action);
        await waitFor(
          'model without folder',
          () => reopened.readyForStudio && action.evaluate().isEmpty,
        );
        final locked = (await listWorkspaces(
          handle: handle!,
          includeRevoked: true,
        )).single;
        expect(locked.workspaceId, authorized.workspaceId);
        expect(locked.permissionActive, isTrue);
        expect(locked.sessionAccess, isFalse);
        expect(locked.sessionToken, isNull);
        await checkDraftAndOriginal();
        await reopened.stop();
        debugPrint('DORMANT_FOLDER ready=true locked=true unchanged=true');
      } finally {
        if (await folder.exists()) await folder.delete();
      }
    } catch (error) {
      primary = error;
      debugPrint('First local failure: ${failureFacts(error)}');
      rethrow;
    } finally {
      await t.pumpWidget(const SizedBox.shrink());
      messenger.setMockMethodCallHandler(platform, null);
      await cleanupAfter(
        primary,
        () => confirmedCleanup(handle, [state, ipc], retainFixtures: false),
      );
    }
  });
}
