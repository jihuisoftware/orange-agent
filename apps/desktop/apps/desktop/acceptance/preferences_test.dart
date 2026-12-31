// Real local memory journal with a temporary personal identity. No model.
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/memory_controller.dart';
import 'package:orange_desktop/memory_fact.dart';
import 'package:orange_desktop/studio_tools.dart' show toolScope;
import 'package:orange_desktop/src/rust/api/goals.dart'
    show createTextGoal, createStudioTextGoal, GoalOrigin;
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
      Future<StudioSession> revise(String input, [SessionHead? prior]) =>
          checkpointStudioEditor(
            handle: h,
            projectId: projectId,
            id: prior?.id,
            revision: prior?.revision,
            draft: input,
            preferences: const StudioPreferences(
              localProfile: 'current',
              protocol: 'chat_completions',
              outputLimit: 256,
              recentDevice: false,
            ),
          );
      Future<List<ProjectRecallHit>> facts() async => recallProjectMemoriesV2(
        handle: h,
        query: ProjectRecallQuery(
          projectId: projectId,
          projectRevision: (await project(projectId)).revision,
          selection: c.selection!,
          question: '部署地区 约束 决定 待办',
        ),
      );
      Future<StudioSession> fact(String kind, String body) async {
        final memory = await save(body, body);
        final room = await revise(body);
        final active = await project(projectId);
        final g = await createStudioTextGoal(
          handle: h,
          origin: GoalOrigin(
            projectId: projectId,
            projectRevision: active.revision,
            sessionId: room.head.id,
            sessionRevision: room.head.revision,
          ),
          objective: body,
          criterion: 'OK',
        );
        await bind(
          GoalMemoryTarget(
            projectId: projectId,
            projectRevision: active.revision,
            goalId: g.id,
            goalRevision: g.revision,
          ),
          memory,
          kind,
        );
        return room;
      }

      const declaration = '约束：部署地区=日本';
      var room = await revise(declaration);
      final owner = await project(projectId);
      final origin = GoalOrigin(
        projectId: projectId,
        projectRevision: owner.revision,
        sessionId: room.head.id,
        sessionRevision: room.head.revision,
      );
      final firstGoal = await createStudioTextGoal(
        handle: h,
        origin: origin,
        objective: declaration,
        criterion: 'OK',
      );
      final statement = MemoryFact.suggest(declaration).single;
      final journal = FactJournal(
        handle: h,
        selection: c.selection!,
        scope: toolScope(owner, room.head),
        current: () => true,
        access: () => c.selection,
        fact: statement,
      );
      expect(await journal.lookup(), isNull);
      final proposed = await journal.prepare();
      expect((await journal.prepare()).draftId, proposed.draftId);
      expect(await facts(), isEmpty);
      final savedFact = await journal.approve(proposed);
      expect(savedFact.text, '部署地区=日本');
      expect(
        (await journal.resolve((await journal.lookup())!)).version,
        savedFact.version,
      );
      await expectLater(journal.prepare(), throwsStateError);
      expect(await facts(), isEmpty);
      final firstTarget = GoalMemoryTarget(
        projectId: projectId,
        projectRevision: owner.revision,
        goalId: firstGoal.id,
        goalRevision: firstGoal.revision,
      );
      await expectLater(
        journal.bind(savedFact, firstTarget, days: 0),
        throwsStateError,
      );
      final at = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await journal.bind(savedFact, firstTarget);
      final linked = (await listGoalMemoryCardsV3(
        handle: h,
        projectId: owner.id,
        projectRevision: owner.revision,
        includeUnbound: false,
      )).singleWhere((v) => v.target.goalId == firstTarget.goalId);
      expect(
        int.parse(linked.expiresUnix!),
        inInclusiveRange(at + 30 * 86400, at + 30 * 86400 + 15),
      );
      expect(linked.expired, isFalse);
      debugPrint(
        'DECLARATION unapproved=hidden duplicate=read_only link=explicit',
      );

      final previous = (await facts()).single;
      for (var i = 0; i < 12; i++) {
        room = await revise('第 ${i + 1} 次修改', room.head);
      }
      await fact('constraint', '部署地区=美国');
      await fact('constraint', '预算=零');
      await fact('decision', '桌面=Flutter');
      await fact('todo', '发布=等待确认');
      final otherSession = await revise('另一个会话');
      await openStudioSession(handle: h, id: otherSession.head.id);
      final found = await facts();
      expect(found.length, 5);
      final hint = await recallHint(
        h,
        await project(projectId),
        '部署地区 约束 决定 待办',
        () => c.selection,
        () => true,
      );
      expect(hint, (count: 5, conflict: true));
      expect(
        await recallHint(
          h,
          await project(projectId),
          '[仅本机] 部署地区',
          () => c.selection,
          () => true,
        ),
        isNull,
      );
      await expectLater(journal.lookup(), throwsA(isA<BridgeError>()));
      expect(
        found.where((r) => r.alternatives == 1).map((r) => r.excerpt.text),
        unorderedEquals(['部署地区=日本', '部署地区=美国']),
      );
      expect(found.where((r) => r.alternatives == 0), hasLength(3));
      expect(found.every((r) => !r.clipped), isTrue);
      final original = found.singleWhere(
        (r) => r.target.goalId == previous.target.goalId,
      );
      await close();
      await start();
      expect(
        (await facts()).map((r) => r.excerpt.text),
        contains(previous.excerpt.text),
      );
      Future<void> change(String action) async {
        await changeStudioSession(
          handle: h,
          id: room.head.id,
          revision: room.head.revision,
          action: action,
          value: '',
        );
        if (action != 'delete') {
          room = await openStudioSession(handle: h, id: room.head.id);
        }
      }

      await change('archive');
      expect(
        (await facts()).map((r) => r.excerpt.text),
        isNot(contains(previous.excerpt.text)),
      );
      expect((await facts()).every((r) => r.alternatives == 0), isTrue);
      await expectLater(
        readGoalMemory(
          handle: h,
          target: original.target,
          selection: c.selection!,
        ),
        denied,
      );
      await change('restore');
      expect(
        (await facts()).map((r) => r.excerpt.text),
        isNot(contains(previous.excerpt.text)),
      );
      await expectLater(
        readGoalMemory(
          handle: h,
          target: original.target,
          selection: c.selection!,
        ),
        denied,
      );
      await change('delete');
      expect(
        (await facts()).map((r) => r.excerpt.text),
        isNot(contains(previous.excerpt.text)),
      );
      debugPrint(
        'FACTS revisions=12 switched=true conflict=2 reopened=true archive=hidden delete=hidden',
      );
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
