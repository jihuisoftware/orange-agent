import 'dart:async';
import 'dart:io';

import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/memory_controller.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/studio_sources.dart';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/knowledge_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/knowledge.dart' as api;
import 'package:orange_desktop/src/rust/frb_generated.dart';

import '../integration_test/reopen_host.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp, first, second;
  late host.HostView session;
  String? activeHandle;
  Directory? ownedTemp;
  late host.WorkspaceView origin, uiSpace;
  setUpAll(() async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_KNOWLEDGE_BRIDGE']!,
      ),
    );
    temp = await Directory.systemTemp.createTemp('orange-desktop-knowledge-');
    ownedTemp = temp;
    first = await Directory('${temp.path}/first').create();
    second = await Directory('${temp.path}/second').create();
    session = await host.initializeHost(
      applicationDataDirectory: '${temp.resolveSymbolicLinksSync()}/host',
    );
    activeHandle = session.handle;
    origin = await host.authorizeWorkspace(
      handle: session.handle,
      requestId: 'knowledge-workspace-first',
      selectedDirectory: first.resolveSymbolicLinksSync(),
    );
    uiSpace = await host.authorizeWorkspace(
      handle: session.handle,
      requestId: 'knowledge-workspace-second',
      selectedDirectory: second.resolveSymbolicLinksSync(),
    );
  });
  tearDownAll(() async {
    try {
      if (activeHandle != null) await host.closeHost(handle: activeHandle!);
    } finally {
      RustLib.dispose();
      if (ownedTemp != null) await ownedTemp!.delete(recursive: true);
    }
  });

  test('native selection binds files, actual OS access session and citation version', () async {
    final path = File('${first.path}/dispatch.txt');
    await path.writeAsString(
      'Copper passes inspection on Friday. Weekly report.',
    );
    await File('${first.path}/other.txt').writeAsString('Hidden source.');
    final binding = api.KnowledgeSelection(
      workspaceId: origin.workspaceId,
      sessionToken: origin.sessionToken!,
      collectionId: 'first-selection',
    );
    Future<void> open(List<String> names) => api.openKnowledgeCollection(
      handle: session.handle,
      selection: binding,
      relativeFiles: names,
    );
    Future<void> rejects(Future<dynamic> task, String code) async {
      try {
        await task;
      } on host.BridgeError catch (e) {
        expect(e.code, code);
        return;
      }
      fail('Expected $code');
    }

    final cancelled = api.KnowledgeSelection(
      workspaceId: origin.workspaceId,
      sessionToken: origin.sessionToken!,
      collectionId: 'cancelled-before-open',
    );
    await api.closeKnowledgeCollection(
      handle: session.handle,
      selection: cancelled,
    );
    await rejects(
      api.openKnowledgeCollection(
        handle: session.handle,
        selection: cancelled,
        relativeFiles: ['dispatch.txt'],
      ),
      'KNOWLEDGE_COLLECTION_CLOSED',
    );
    await open(['dispatch.txt']);
    await open(['dispatch.txt']);
    await rejects(open(['other.txt']), 'KNOWLEDGE_SELECTION_CONFLICT');
    Future<api.KnowledgePage> search(String query) =>
        api.searchSelectedKnowledge(
          handle: session.handle,
          selection: binding,
          query: query,
          limit: 2,
        );
    expect((await search('hidden')).hits, isEmpty);
    Future<api.KnowledgePage> related() => api.searchHybridKnowledge(
      handle: session.handle,
      selection: binding,
      query: '周报',
      limit: 2,
    );
    expect((await search('周报')).hits, isEmpty);
    final semantic = (await related()).hits.single;
    expect(semantic.path, 'dispatch.txt');
    final hit = (await search('copper')).hits.single;
    Future<api.KnowledgePassage> read() => api.readKnowledgeCitation(
      handle: session.handle,
      selection: binding,
      hitId: hit.hitId,
      expectedSha256: hit.sourceSha256,
    );
    final replay = await host.authorizeWorkspace(
      handle: session.handle,
      requestId: 'knowledge-workspace-first',
      selectedDirectory: first.resolveSymbolicLinksSync(),
    );
    expect(replay.sessionToken, origin.sessionToken);
    expect((await read()).text, contains('Friday'));
    await path.writeAsString('Copper now passes on Thursday.');
    await rejects(read(), 'KNOWLEDGE_CITATION_STALE');
    expect((await related()).hits, isEmpty);
    expect((await search('Thursday')).hits.single.hitId, isNot(hit.hitId));
    await host.revokeWorkspace(
      handle: session.handle,
      workspaceId: origin.workspaceId,
      expectedVersion: origin.permissionVersion,
    );
    await rejects(search('copper'), 'KNOWLEDGE_ACCESS_DENIED');
    await rejects(related(), 'KNOWLEDGE_ACCESS_DENIED');
    debugPrint('HYBRID bilingual=true changedSource=cleared revoked=denied');
    await api.closeKnowledgeCollection(
      handle: session.handle,
      selection: binding,
    );
    await api.closeKnowledgeCollection(
      handle: session.handle,
      selection: binding,
    );
  });
  testWidgets(
    'Flutter searches a real selected file and withdraws displayed text after deletion',
    (tester) async {
      const sentence = '蓝色包裹周四发货。';
      final file = File('${second.path}/shipping.txt')
        ..writeAsStringSync(sentence);
      Finder field(String label) => find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == label,
      );
      Future<void> visible(Finder f) async {
        final end = DateTime.now().add(const Duration(seconds: 15));
        while (f.evaluate().isEmpty) {
          if (DateTime.now().isAfter(end)) fail('Missing $f');
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await tester.pump(const Duration(milliseconds: 16));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: KnowledgePanel(
                handle: session.handle,
                workspaces: [uiSpace],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('本地文档检索'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text(uiSpace.displayPath).last);
      await tester.pumpAndSettle();
      await tester.enterText(field('授权文档'), 'shipping.txt');
      await tester.ensureVisible(find.text('启用所选文档'));
      await tester.tap(find.text('启用所选文档'));
      await tester.pump();
      await visible(
        find.byWidgetPredicate(
          (w) =>
              w is TextField &&
              w.decoration?.labelText == '查找内容' &&
              w.enabled == true,
        ),
      );
      await tester.enterText(field('查找内容'), '周四发货');
      await tester.pump();
      await tester.ensureVisible(find.text('检索所选文档'));
      await tester.tap(find.text('检索所选文档'));
      await tester.pump();
      final row = find.widgetWithText(ListTile, 'shipping.txt');
      await visible(row);
      await tester.ensureVisible(row);
      await tester.tap(row);
      await visible(find.text(sentence));
      expect(find.textContaining('SHA-256 '), findsOneWidget);
      final panel = tester.state<KnowledgePanelState>(
        find.byType(KnowledgePanel),
      );
      final ref = panel.chatReference()!;
      expect(ref.text, sentence);
      expect(await tester.runAsync(ref.valid), isTrue);
      // Keep the real document open while removing a *different* directory
      // used by the project. Both references must disappear even though the
      // original citation and personal note are still independently readable.
      final handle = session.handle;
      final memory = MemoryController(NativeMemoryCommands(handle));
      const note = 'Dispatch is at gate 37.';
      final target = (await tester.runAsync(() async {
        final dir = await Directory('${temp.path}/linked').create();
        final workspace = await host.authorizeWorkspace(
          handle: handle,
          requestId: 'linked-grant',
          selectedDirectory: dir.resolveSymbolicLinksSync(),
        );
        final scope = host.HostWorkspaceRef(
          workspaceId: workspace.workspaceId,
          permissionVersion: workspace.permissionVersion,
          sessionToken: workspace.sessionToken!,
        );
        final project = await createStudioProject(
          handle: handle,
          title: 'Dispatch',
          workspace: scope,
        );
        await memory.refresh();
        await memory.createScope('private-dispatch', false);
        await memory.chooseScope('private-dispatch');
        await memory.open(write: true);
        memory.beginNew();
        await memory.prepare(title: 'Gate', content: note, enabled: true);
        await memory.approve();
        await memory.readEntry(memory.entries.single);
        expect(memory.error, isNull);
        final view = (await studioProjects(handle: handle))
            .singleWhere((v) => v.id == project);
        return (view, scope);
      }))!;
      final (project, scope) = target;
      final selected = memory.chatReference()!;
      expect(await tester.runAsync(selected.valid), isTrue);
      if (!panel.mounted) fail('knowledge panel closed before review');
      unawaited(
        showDialog<void>(
          context: panel.context,
          builder: (_) => StudioSources(
            gateway: ChatGateway(handle),
            project: project,
            scope: scope,
            isCurrent: () => panel.mounted,
            localIdentity: null,
            protocol: 'chat_completions',
            knowledge: panel.chatReference,
            memory: memory.chatReference,
          ),
        ),
      );
      await tester.pump();
      await visible(find.text('还没有可用的会话摘录。'));
      await tester.pumpAndSettle();
      Finder inside(String text) => find.descendant(
        of: find.byType(StudioSources),
        matching: find.text(text),
      );
      expect(inside(note), findsNothing);
      expect(inside(sentence), findsNothing);
      for (final (action, value) in [
        ('引用已打开的个人记忆', note),
        ('引用已打开的知识片段', sentence),
      ]) {
        await tester.ensureVisible(inside(action));
        await tester.pumpAndSettle();
        await tester.tap(inside(action));
        await tester.pump();
        await visible(inside(value));
      }
      expect(find.textContaining('已选 2 条'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('sources-ask')))
            .onPressed,
        isNull,
      );
      await tester.runAsync(() async {
        expect(
          await studioSessions(
            handle: handle,
            projectId: project.id,
            query: '',
            archived: false,
          ),
          isEmpty,
        );
        await host.revokeWorkspace(
          handle: handle,
          workspaceId: scope.workspaceId,
          expectedVersion: scope.permissionVersion,
        );
        expect(
          (await studioProjects(handle: handle))
              .singleWhere((v) => v.id == project.id)
              .locked,
          isTrue,
        );
        expect(await selected.valid(), isTrue);
        expect(await ref.valid(), isTrue);
      });
      await tester.pump(const Duration(seconds: 3));
      await visible(inside('来源、项目或授权已变化，请重新读取。'));
      expect(inside(note), findsNothing);
      expect(inside(sentence), findsNothing);
      if (!panel.mounted) fail('knowledge panel closed during review');
      Navigator.of(panel.context).pop();
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await memory.closeAccess();
        expect(await selected.valid(), isFalse);
        memory.dispose();
      });
      debugPrint(
        'PROJECT_PRIVATE_SOURCES native=true memory=true knowledge=true explicit=true projectRevoked=true independentGrants=true hidden=true sessions=0',
      );
      file.deleteSync();
      expect(await tester.runAsync(ref.valid), isFalse);
      await tester.pump(const Duration(seconds: 3));
      await visible(find.text('来源已变化，请重新检索。'));
      expect(find.text(sentence), findsNothing);
      expect(row, findsNothing);
      await tester.tap(find.text('关闭文档集合'));
      await tester.pump();
      expect(find.text('启用所选文档'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  test('restart requires OS reselection before reading a saved citation, then permanent withdrawal survives restart', () async {
    final directory = await Directory('${temp.path}/saved').create();
    final document = File('${directory.path}/schedule.txt');
    await document.writeAsString('Orchard meeting in April.');
    final state = '${temp.resolveSymbolicLinksSync()}/host';
    var workspace = await host.authorizeWorkspace(
      handle: session.handle,
      requestId: 'saved-qa',
      selectedDirectory: directory.resolveSymbolicLinksSync(),
    );
    api.KnowledgeSelection selection(String id) => api.KnowledgeSelection(
      workspaceId: workspace.workspaceId,
      sessionToken: workspace.sessionToken!,
      collectionId: id,
    );
    Future<List<String>> names(String token) =>
        api.listSavedKnowledgeCollections(
          handle: session.handle,
          workspaceId: workspace.workspaceId,
          sessionToken: token,
        );
    Future<void> open(api.KnowledgeSelection binding) =>
        api.openSavedKnowledgeCollection(
          handle: session.handle,
          selection: binding,
          relativeFiles: ['schedule.txt'],
          name: 'calendar',
        );
    Future<void> denied(Future<dynamic> call, String code) async {
      await expectLater(
        call,
        throwsA(isA<host.BridgeError>().having((e) => e.code, 'code', code)),
      );
    }

    final first = selection('saved-first');
    await open(first);
    final hit = (await api.searchSelectedKnowledge(
      handle: session.handle,
      selection: first,
      query: 'Orchard',
      limit: 1,
    )).hits.single;
    final oldToken = workspace.sessionToken!;
    await host.closeHost(handle: session.handle);
    activeHandle = null;
    session = await reopenHost(state);
    activeHandle = session.handle;
    await denied(names(oldToken), 'KNOWLEDGE_ACCESS_DENIED');
    await denied(open(first), 'KNOWLEDGE_ACCESS_DENIED');
    workspace = await host.restoreWorkspaceAccess(
      handle: session.handle,
      workspaceId: workspace.workspaceId,
    );
    expect(workspace.sessionToken, isNot(oldToken));
    expect(await names(workspace.sessionToken!), ['calendar']);
    final second = selection('saved-second');
    await open(second);
    final passage = await api.readKnowledgeCitation(
      handle: session.handle,
      selection: second,
      hitId: hit.hitId,
      expectedSha256: hit.sourceSha256,
    );
    expect(passage.text, await document.readAsString());
    await api.retireSavedKnowledgeCollection(
      handle: session.handle,
      workspaceId: workspace.workspaceId,
      sessionToken: workspace.sessionToken!,
      name: 'calendar',
    );
    await denied(
      open(selection('saved-after-retirement')),
      'KNOWLEDGE_NAME_RETIRED',
    );
    await host.closeHost(handle: session.handle);
    activeHandle = null;
    session = await reopenHost(state);
    activeHandle = session.handle;
    workspace = await host.restoreWorkspaceAccess(
      handle: session.handle,
      workspaceId: workspace.workspaceId,
    );
    expect(await names(workspace.sessionToken!), isEmpty);
    await denied(
      open(selection('saved-after-reopen')),
      'KNOWLEDGE_NAME_RETIRED',
    );
  });
}
