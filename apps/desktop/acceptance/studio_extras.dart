import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/studio_controller.dart';
import 'package:orange_desktop/studio_attachment.dart';

void registerStudioExtras(
  String root,
  HostView Function() host,
  ChatGateway Function() gateway,
) {
  test(
    'only live prefixes of the same real response appear before commit',
    () async {
      final c = StudioController(gateway());
      addTearDown(c.dispose);
      await c.refresh();
      await c.newSession();
      final partial = <String>[];
      String? id;
      c.addListener(() {
        if (c.preview.isNotEmpty) {
          id = c.request;
          partial.add(c.preview);
        }
      });
      await c.compose(
        'List the integers 1 through 38 separated by commas. Output all 38 numbers and nothing else.',
        send: true,
      );
      expect(c.notice, isNull);
      expect(partial.length, greaterThanOrEqualTo(2));
      final answer = c.room!.turns.single.answer;
      expect(partial.first.length, lessThan(answer.length));
      for (final (i, part) in partial.indexed) {
        expect(answer.startsWith(part), isTrue);
        if (i > 0) expect(part.length, greaterThan(partial[i - 1].length));
      }
      expect(c.preview, isEmpty);
      expect(
        await studioPreview(handle: host().handle, requestId: id!),
        isNull,
      );
      await c.change(c.room!.head, 'delete');
      debugPrint('STUDIO_STREAM realPrefixes=${partial.length} transient=true');
    },
  );
  test(
    'stop drops partial response and leaves the original request unconfirmed',
    () async {
      final c = StudioController(gateway());
      addTearDown(c.dispose);
      await c.refresh();
      await c.newSession();
      var stopped = false;
      c.addListener(() {
        if (!stopped && c.preview.isNotEmpty) {
          stopped = true;
          c.stop();
        }
      });
      await c.compose(
        'Write a long numbered list of interesting facts about fifty cities around the world.',
        send: true,
      );
      expect(stopped, isTrue);
      expect(c.preview, isEmpty);
      final row = await openStudioSession(
        handle: host().handle,
        id: c.room!.head.id,
      );
      expect(row.head.unconfirmed, isTrue);
      expect(row.turns, isEmpty);
      await c.change(row.head, 'delete');
      debugPrint('STUDIO_CANCEL previewDropped=true turnsCommitted=0');
    },
  );

  testWidgets(
    'preview, ask and invalidate a temporary file answer with no saved transcript',
    (t) async {
      final h = host().handle;
      final dir = Directory('$root/attachments')..createSync();
      final file = File('${dir.path}/note.md')
        ..writeAsStringSync('Verification code: ORANGE_90431');
      File('${dir.path}/.private.txt').writeAsStringSync('hidden');
      File('${dir.path}/long.txt').writeAsStringSync('橙' * 1000);
      final w = (await t.runAsync(
        () => authorizeWorkspace(
          handle: h,
          requestId: 'studio-file',
          selectedDirectory: dir.path,
        ),
      ))!;
      final scope = HostWorkspaceRef(
        workspaceId: w.workspaceId,
        permissionVersion: w.permissionVersion,
        sessionToken: w.sessionToken!,
      );
      final project = (await t.runAsync(
        () => createStudioProject(handle: h, title: '临时资料', workspace: scope),
      ))!;
      Future<void> wait(Finder findMe) async {
        final clock = Stopwatch()..start();
        while (findMe.evaluate().isEmpty) {
          if (clock.elapsed.inSeconds > 35) fail('Missing $findMe');
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 45)),
          );
          await t.pump(const Duration(milliseconds: 50));
        }
      }

      Future<void> tap(String label) async {
        final f = find.text(label);
        await wait(f);
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump();
      }

      await t.runAsync(() async {
        final long = await studioAttachment(
          handle: h,
          projectId: project,
          scope: scope,
          path: 'long.txt',
        );
        expect(long.truncated, isTrue);
        expect(long.text, '橙' * 600);
        for (final bad in ['../outside.txt', '.private.txt']) {
          await expectLater(
            studioAttachment(
              handle: h,
              projectId: project,
              scope: scope,
              path: bad,
            ),
            throwsA(isA<BridgeError>()),
          );
        }
        await expectLater(
          studioAttachment(
            handle: h,
            projectId: 'personal',
            scope: scope,
            path: 'note.md',
          ),
          throwsA(isA<BridgeError>()),
        );
        final old = await studioAttachment(
          handle: h,
          projectId: project,
          scope: scope,
          path: 'note.md',
        );
        file.writeAsStringSync('Different text');
        final model = await gateway().localModel();
        await expectLater(
          askStudioAttachment(
            handle: h,
            projectId: project,
            scope: scope,
            attachment: old,
            requestId: await gateway().prepareLocal(),
            modelId: model.modelId,
            question: 'Read it',
          ),
          throwsA(
            isA<BridgeError>().having(
              (e) => e.code,
              'code',
              'STUDIO_FILE_CHANGED',
            ),
          ),
        );
        file.writeAsStringSync(old.text);
      });
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StudioAttachmentDialog(
              gateway: gateway(),
              projectId: project,
              scope: scope,
            ),
          ),
        ),
      );
      expect(find.text('note.md'), findsNothing);
      await tap('列出文件');
      await tap('note.md');
      await wait(find.byKey(const ValueKey('attachment-text')));
      await t.enterText(
        find.byKey(const ValueKey('attachment-question')),
        'Return only the exact verification code from the excerpt.',
      );
      await t.pump();
      await tap('仅批准本次本机问答');
      await wait(find.text('ORANGE_90431', findRichText: true));
      file.deleteSync();
      await t.pump(const Duration(seconds: 3));
      await wait(find.textContaining('访问权限已变化'));
      expect(
        find.textContaining('ORANGE_90431', findRichText: true),
        findsNothing,
      );
      await t.pumpWidget(const SizedBox());
      await t.runAsync(() async {
        expect(
          await studioSessions(
            handle: h,
            projectId: project,
            query: '',
            archived: false,
          ),
          isEmpty,
        );
        await revokeWorkspace(
          handle: h,
          workspaceId: w.workspaceId,
          expectedVersion: w.permissionVersion,
        );
        await expectLater(
          studioAttachment(
            handle: h,
            projectId: project,
            scope: scope,
            path: 'long.txt',
          ),
          throwsA(isA<BridgeError>()),
        );
        final p = (await studioProjects(handle: h))
            .singleWhere((e) => e.id == project);
        await changeStudioProject(
          handle: h,
          id: p.id,
          revision: p.revision,
          action: 'delete',
          value: '',
        );
      });
      debugPrint(
        'STUDIO_ATTACHMENT verified=true staleBlocked=true withdrawn=true savedSessions=0',
      );
    },
  );
}
