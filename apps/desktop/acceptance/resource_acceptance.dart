import 'dart:convert';
import 'dart:math';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/studio_controller.dart';
import 'package:orange_desktop/resources_panel.dart';
import 'package:orange_desktop/src/rust/api/resources.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';

void registerResources(String stage, String root, ChatGateway Function() api) {
  final marker = File('$root/backup.json');
  String handle() => api().handle;
  Future<List<SessionHead>> all() => studioSessions(
    handle: handle(),
    projectId: 'personal',
    query: '',
    archived: false,
  );
  Future<List<SessionBackup>> copies(String id) =>
      inspectSessionBackups(handle: handle(), session: id);
  Future<String> restore(SessionBackup b) => restoreSessionBackup(
    handle: handle(),
    id: b.id,
    revision: b.revision,
    sessionRevision: b.sessionRevision,
  );
  Matcher denied(String code) =>
      throwsA(isA<BridgeError>().having((e) => e.code, 'code', code));
  final legacy = File('$root/legacy-id');
  if (stage == 'resource-return') {
    test('rollback deletion fences the backup after upgrading again', () async {
      final s = await openStudioSession(
        handle: handle(),
        id: legacy.readAsStringSync(),
      );
      expect(s.draft, 'Updated after rollback');
      expect(await all(), isEmpty);
      final r = await inspectLocalResources(handle: handle());
      expect(r.backupCount, 0);
      expect(r.orphanCount, 2);
      final saved = jsonDecode(File('$root/rollback.json').readAsStringSync());
      await expectLater(
        restoreSessionBackup(
          handle: handle(),
          id: saved['id'],
          revision: saved['rev'],
          sessionRevision: saved['session'],
        ),
        denied('STUDIO_CHANGED'),
      );
      expect(
        await cleanOrphanBackups(handle: handle(), digest: r.orphanDigest),
        2,
      );
      await checkLocalResources(handle: handle());
      debugPrint(
        'RESOURCE_RETURN oldDraft=true deletedKeys=2 deletedRecoveryDenied=true',
      );
    });
    return;
  }
  if (stage == 'resource-create') {
    test('backup a real response and retain no executable intent', () async {
      if (legacy.existsSync()) {
        expect(
          (await openStudioSession(
            handle: handle(),
            id: legacy.readAsStringSync(),
          )).draft,
          'Saved by build 18',
        );
      }
      final c = StudioController(api());
      addTearDown(c.dispose);
      await c.refresh();
      final code = 'ORANGE_${Random.secure().nextInt(100000)}';
      await c.compose(
        'Repeat this exact code and nothing else: $code',
        send: true,
      );
      expect(c.room!.turns.single.answer, contains(code));
      await c.change(c.room!.head, 'rename', '周末分享会');
      await c.compose('Private unfinished draft', send: false);
      final s = c.room!.head;
      expect(s.hasDraft, isTrue);
      final id = await backupSession(
        handle: handle(),
        session: s.id,
        revision: s.revision,
      );
      expect((await copies(s.id)).single.valid, isTrue);
      await expectLater(
        backupSession(handle: handle(), session: s.id, revision: s.revision),
        denied('BACKUP_DUPLICATE'),
      );
      final report = await inspectLocalResources(handle: handle());
      expect(report.backupCount, 1);
      expect(report.orphanCount, 0);
      expect(int.parse(report.availableBytes!), greaterThan(0));
      final samples = <int>[];
      for (var i = 0; i < 20; i++) {
        final clock = Stopwatch()..start();
        final status = await inspectLocalResources(handle: handle());
        samples.add(clock.elapsedMicroseconds);
        expect(status.backupCount, 1);
      }
      samples.sort();
      debugPrint(
        'RESOURCE_LATENCY samples=20 fixture=oneBackup p50us=${samples[9]} p95us=${samples[18]} maxus=${samples.last}',
      );
      final ms = await checkLocalResources(handle: handle());
      marker.writeAsStringSync(
        jsonEncode({
          'session': s.id,
          'backup': id,
          'answer': c.room!.turns.single.answer,
        }),
      );
      debugPrint(
        'RESOURCE_CREATE model=0.5B measuredMs=${report.elapsedMs} checkedMs=$ms encrypted=true',
      );
    });
    return;
  }
  if (stage == 'resource-reopen') {
    test(
      'cold start after an interrupted writer restores the committed state',
      () async {
        final data = jsonDecode(marker.readAsStringSync());
        final head = (await all()).single;
        expect(head.id, data['session']);
        expect(head.title, '周末分享会');
        final b = (await copies(head.id)).single;
        expect(b.id, data['backup']);
        expect(b.valid, isTrue);
        expect(
          (await openStudioSession(handle: handle(), id: head.id)).draft,
          'Private unfinished draft',
        );
        await checkLocalResources(handle: handle());
        debugPrint(
          'RESOURCE_REOPEN original=true backup=true consistency=true',
        );
      },
    );
    resourceUi(api);
    test(
      'restore is a new branch, unlink revokes the key, cleanup cannot replay',
      () async {
        final data = jsonDecode(marker.readAsStringSync());
        final rows = await all();
        expect(rows, hasLength(2));
        final source = rows.singleWhere((s) => s.id == data['session']);
        final result = await openStudioSession(
          handle: handle(),
          id: rows.singleWhere((s) => s.id != source.id).id,
        );
        expect(result.turns.single.answer, data['answer']);
        expect(result.turns.single.usage, isNotNull);
        expect(result.head.unconfirmed, isFalse);
        expect(result.draft, isEmpty);
        final old = (await copies(source.id)).single;
        await changeStudioSession(
          handle: handle(),
          id: source.id,
          revision: source.revision,
          action: 'delete',
          value: '',
        );
        await expectLater(restore(old), denied('STUDIO_CHANGED'));
        final usage = await inspectLocalResources(handle: handle());
        expect(usage.orphanCount, 1);
        expect(usage.backupCount, 0);
        expect(
          await cleanOrphanBackups(
            handle: handle(),
            digest: usage.orphanDigest,
          ),
          1,
        );
        await expectLater(
          cleanOrphanBackups(handle: handle(), digest: usage.orphanDigest),
          denied('STUDIO_CHANGED'),
        );
        final copy = await backupSession(
          handle: handle(),
          session: result.head.id,
          revision: result.head.revision,
        );
        final backup = (await copies(result.head.id)).single;
        await forgetSessionBackup(
          handle: handle(),
          id: copy,
          revision: backup.revision,
        );
        await expectLater(restore(backup), denied('STUDIO_CHANGED'));
        expect((await all()).single.id, result.head.id);
        debugPrint(
          'RESOURCE_DELETE staleRestoreDenied=true staleCleanupDenied=true originalDraftCopied=false retainedBranches=1',
        );
      },
    );
    return;
  }
  test('a revoked project backup cannot be recovered through a new grant', () async {
    final h = handle();
    expect((await all()).single.title, startsWith('恢复 · '));
    expect((await inspectLocalResources(handle: h)).backupCount, 0);
    if (legacy.existsSync()) {
      final row = (await all()).single;
      await backupSession(handle: h, session: row.id, revision: row.revision);
      final item = (await copies(row.id)).single;
      File('$root/rollback.json').writeAsStringSync(
        jsonEncode({
          'id': item.id,
          'rev': item.revision,
          'session': item.sessionRevision,
        }),
      );
    }
    final wdir = Directory('$root/resource-area')..createSync();
    final w = await authorizeWorkspace(
      handle: h,
      requestId: 'resource-first',
      selectedDirectory: wdir.path,
    );
    final c = StudioController(api());
    addTearDown(c.dispose);
    await c.refresh();
    await c.addProject(
      'Release plan',
      HostWorkspaceRef(
        workspaceId: w.workspaceId,
        permissionVersion: w.permissionVersion,
        sessionToken: w.sessionToken!,
      ),
    );
    await c.compose('Reply with OK.', send: true);
    final s = c.room!.head;
    expect(s.turnCount, 1);
    await backupSession(handle: h, session: s.id, revision: s.revision);
    final b = (await copies(s.id)).single;
    await revokeWorkspace(
      handle: h,
      workspaceId: w.workspaceId,
      expectedVersion: w.permissionVersion,
    );
    await expectLater(restore(b), denied('STUDIO_LOCKED'));
    await authorizeWorkspace(
      handle: h,
      requestId: 'resource-another',
      selectedDirectory: wdir.path,
    );
    await expectLater(copies(s.id), denied('STUDIO_LOCKED'));
    await expectLater(restore(b), denied('STUDIO_LOCKED'));
    final p = (await studioProjects(handle: h))
        .singleWhere((p) => p.id == s.projectId);
    await changeStudioProject(
      handle: h,
      id: p.id,
      revision: p.revision,
      action: 'delete',
      value: '',
    );
    await expectLater(restore(b), denied('STUDIO_CHANGED'));
    expect((await inspectLocalResources(handle: h)).orphanCount, 1);
    await checkLocalResources(handle: h);
    debugPrint(
      'RESOURCE_GRANT revoked=true freshGrantRefused=true projectDeleted=true',
    );
  });
}

void resourceUi(ChatGateway Function() api) {
  testWidgets(
    'resource dashboard, inspect, cancel, approve and hide on background',
    (t) async {
      final gateway = api();
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(510, 670);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      Future<void> wait(bool Function() check) async {
        final end = DateTime.now().add(const Duration(seconds: 20));
        while (!check()) {
          if (DateTime.now().isAfter(end)) {
            fail(
              'missing resource state: ${t.widgetList<Text>(find.byType(Text)).map((w) => w.data).join(' ')}',
            );
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await t.pump(const Duration(milliseconds: 55));
        }
      }

      Future<void> tap(Finder f) async {
        await wait(
          () =>
              f.evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        FocusManager.instance.primaryFocus?.unfocus();
        await t.pumpAndSettle();
        if (Scrollable.maybeOf(t.element(f)) != null) {
          await t.ensureVisible(f);
        }
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump();
      }

      final preview = Platform.environment['ORANGE_STUDIO_PREVIEW'];
      final shot = GlobalKey();
      if (preview != null) {
        await t.runAsync(() async {
          final font = FontLoader('Roboto')
            ..addFont(
              File('/System/Library/Fonts/STHeiti Light.ttc')
                  .readAsBytes()
                  .then((b) => ByteData.view(b.buffer)),
            );
          await font.load();
          final icons = FontLoader('MaterialIcons')
            ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
          await icons.load();
        });
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: RepaintBoundary(
                key: shot,
                child: ColoredBox(
                  color: Colors.white,
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: ResourcesPanel(handle: gateway.handle),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tap(find.text('检查数据库'));
      await wait(() => find.textContaining('结构检查通过').evaluate().isNotEmpty);
      await tap(find.text('选择会话'));
      await tap(find.byKey(const ValueKey('pick-会话')));
      await t.pumpAndSettle();
      await tap(find.textContaining('周末分享会').last);
      await wait(() => find.text('已验证').evaluate().isNotEmpty);
      if (preview != null) {
        t.view.physicalSize = const Size(765, 1450);
        await t.pumpAndSettle();
        final surface =
            shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await t.runAsync(() async {
          final image = await surface.toImage(pixelRatio: 1);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$preview/resources.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
        t.view.physicalSize = const Size(510, 670);
        await t.pumpAndSettle();
      }

      await tap(find.text('恢复为新会话'));
      await tap(find.text('取消'));
      await t.pumpAndSettle();
      Future<List<SessionHead>> rows() async => (await t.runAsync(
        () => studioSessions(
          handle: gateway.handle,
          projectId: 'personal',
          query: '',
          archived: false,
        ),
      ))!;
      expect(await rows(), hasLength(1));
      await tap(find.text('恢复为新会话'));
      await tap(find.byKey(const ValueKey('storage-confirm')));
      await wait(() => find.textContaining('已恢复为新会话').evaluate().isNotEmpty);
      expect(await rows(), hasLength(2));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      expect(find.textContaining('周末分享会'), findsNothing);
      await t.pumpWidget(const SizedBox());
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      debugPrint('RESOURCE_UI canceledWrites=0 restored=1 hidden=true');
    },
  );
}
