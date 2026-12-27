// Real local memory journal with a temporary personal identity. No model.
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/memory_controller.dart';
import 'package:orange_desktop/src/rust/api/goals.dart' show createTextGoal;
import 'package:orange_desktop/src/rust/api/host.dart'
    show BridgeError, closeHost;
import 'package:orange_desktop/src/rust/api/memory.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('project preference alternatives require new receipts after rebind, expiry, reopen and deletion', () async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_GOAL_BRIDGE']!,
      ),
    );
    final root = await Directory('/private/tmp').createTemp('oa-prefs-');
    late String h;
    late MemoryController c;
    const scope = 'prefs-personal';
    Future<void> start({bool create = false}) async {
      h = (await openPersonalProfile('${root.path}/profile')).handle;
      c = MemoryController(NativeMemoryCommands(h));
      await c.refresh();
      if (create) await c.createScope(scope, false);
      await c.chooseScope(scope);
      await c.open(write: true);
      expect(c.error, isNull);
      expect(c.selection, isNotNull);
    }

    Future<void> close() async {
      await c.closeAccess();
      c.dispose();
      await closeHost(handle: h);
    }

    await start(create: true);
    try {
      final projectId = await createStudioProject(
        handle: h,
        title: 'Writing desk',
      );
      Future<StudioProject> project(String id) async =>
          (await studioProjects(handle: h)).singleWhere((p) => p.id == id);
      final p = await project(projectId);
      final other = await project('personal');
      final denied = throwsA(isA<BridgeError>());
      Future<List<GoalMemoryCard>> cards() => listGoalMemoryCardsV3(
        handle: h,
        projectId: p.id,
        projectRevision: p.revision,
        includeUnbound: false,
      );
      Future<MemoryExcerpt> save(String title, String text) async {
        c.beginNew();
        await c.prepare(title: title, content: text, enabled: true);
        expect(c.error, isNull);
        expect(c.preview!.content, text);
        await c.approve();
        expect(c.error, isNull);
        final row = c.entries.singleWhere((e) => e.title == title);
        return MemoryExcerpt(
          entryId: row.entryId,
          version: row.version,
          startByte: 0,
          text: text,
        );
      }

      Future<GoalMemoryTarget> task(String label) async {
        final g = await createTextGoal(
          handle: h,
          objective: label,
          criterion: 'review',
        );
        return GoalMemoryTarget(
          projectId: p.id,
          projectRevision: p.revision,
          goalId: g.id,
          goalRevision: g.revision,
        );
      }

      Future<String> bind(
        GoalMemoryTarget target,
        MemoryExcerpt excerpt,
        String kind, {
        String? expires,
      }) => bindGoalMemoryV3(
        handle: h,
        target: target,
        selection: c.selection!,
        excerpt: excerpt,
        confirmed: true,
        purpose: kind,
        pinned: excerpt.text.contains('English'),
        expiresUnix: expires,
      );
      Future<List<ProjectRecallHit>> lookup({
        StudioProject? selected,
        MemorySelection? access,
      }) {
        final here = selected ?? p;
        return recallProjectMemoriesV2(
          handle: h,
          query: ProjectRecallQuery(
            projectId: here.id,
            projectRevision: here.revision,
            selection: access ?? c.selection!,
            question: '语言',
          ),
        );
      }

      final a = await save('A', 'Use English.');
      final b = await save('B', '请使用简体中文。');
      final x = await task('Prepare invoice');
      final y = await task('Review note');
      await expectLater(bind(x, a, 'unsupported'), denied);
      expect(await cards(), isEmpty);
      final first = await bind(x, a, 'language');
      expect(await bind(x, a, 'language'), first);
      final prior = (await lookup()).single;
      expect(prior.purpose, 'language');
      expect(prior.alternatives, 0);
      final temporary = await bind(
        y,
        b,
        'language',
        expires: (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3).toString(),
      );
      final pair = await lookup();
      expect(
        pair.map((i) => i.excerpt.text),
        unorderedEquals([a.text, b.text]),
      );
      expect(pair.every((v) => v.alternatives == 1), isTrue);
      expect(
        pair.firstWhere((v) => v.target.goalId == x.goalId).receipt,
        isNot(prior.receipt),
      );
      expect(await lookup(selected: other), isEmpty);
      final expiring = (await cards()).singleWhere(
        (row) => row.target.binding == temporary,
      );
      await Future<void>.delayed(
        Duration(
          milliseconds:
              int.parse(expiring.expiresUnix!) * 1000 -
              DateTime.now().millisecondsSinceEpoch +
              130,
        ),
      );
      expect((await lookup()).single.alternatives, 0);
      await expectLater(
        readGoalMemory(
          handle: h,
          target: expiring.target,
          selection: c.selection!,
        ),
        denied,
      );
      await bind(expiring.target, b, 'experience');
      final lesson = (await cards()).singleWhere(
        (row) => row.target.goalId == y.goalId,
      );
      expect(lesson.purpose, 'experience');
      final replaced = await bind(lesson.target, b, 'language');
      expect(replaced, isNot(lesson.target.binding));
      await expectLater(
        readGoalMemory(
          handle: h,
          target: lesson.target,
          selection: c.selection!,
        ),
        denied,
      );
      final duplicate = await task('Copy');
      await bind(duplicate, a, 'language');
      final merged = await lookup();
      expect(merged.length, 2);
      expect(merged.every((v) => v.alternatives == 1), isTrue);
      final oldAccess = c.selection!;
      await close();
      await start();
      await expectLater(lookup(access: oldAccess), denied);
      final reopened = await lookup();
      expect(reopened.length, 2);
      expect(
        reopened.every(
          (hit) => !merged.any((old) => old.receipt == hit.receipt),
        ),
        isTrue,
      );
      final originalB = reopened.singleWhere(
        (r) => r.excerpt.entryId == b.entryId,
      );
      await c.readEntry(c.entries.singleWhere((e) => e.entryId == b.entryId));
      await c.prepare(title: '', content: '', enabled: false, delete: true);
      expect(c.preview?.delete, true);
      await c.approve();
      expect(c.error, isNull);
      final remaining = (await lookup()).single;
      expect(remaining.excerpt.entryId, a.entryId);
      expect(remaining.alternatives, 0);
      expect(
        remaining.receipt,
        isNot(
          reopened.singleWhere((r) => r.excerpt.entryId == a.entryId).receipt,
        ),
      );
      await expectLater(
        readGoalMemory(
          handle: h,
          target: originalB.target,
          selection: c.selection!,
        ),
        denied,
      );
      for (final row in await cards()) {
        await unlinkGoalMemory(handle: h, target: row.target, confirmed: true);
      }
      expect(await lookup(), isEmpty);
      expect(await cards(), isEmpty);
      debugPrint(
        'PREFS conflicts=2 identical=merged expired=hidden other_project=denied reopen=renewed deleted=hidden unlinked=empty models=0',
      );
    } finally {
      await close();
      await root.delete(recursive: true);
      RustLib.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
