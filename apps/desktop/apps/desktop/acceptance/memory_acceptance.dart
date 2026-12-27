import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/memory_controller.dart';
import 'package:orange_desktop/src/rust/api/memory.dart' as mem;
import 'package:orange_desktop/src/rust/api/goals.dart' as goals;
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;

void registerPersonalMemory(String stage, ChatGateway Function() get) {
  test('personal memory and real private chat · $stage', () async {
    final api = get();
    final c = MemoryController(NativeMemoryCommands(api.handle));
    addTearDown(() async {
      await c.closeAccess();
      c.dispose();
    });
    const scope = 'local-personal';
    const selected = 'The verification code is 62459.';
    const title = 'Verification note';
    const projectName = 'Weekly reports';
    Future<StudioProject> project() async =>
        (await studioProjects(handle: api.handle))
            .singleWhere((p) => p.title == projectName);
    Future<List<mem.GoalMemoryCard>> cards(
      StudioProject p, {
      bool all = false,
    }) => mem.listGoalMemoryCardsV3(
      handle: api.handle,
      projectId: p.id,
      projectRevision: p.revision,
      includeUnbound: all,
    );
    Future<mem.MemoryExcerpt> resolve(mem.GoalMemoryTarget target) =>
        mem.readGoalMemory(
          handle: api.handle,
          target: target,
          selection: c.selection!,
        );
    final denied = throwsA(isA<BridgeError>());
    final prefix = '私人资料🍊' * 400;
    final content = '$prefix$selected\nExcluded footer';
    await c.refresh();
    if (stage == 'memory-create') {
      expect(c.scopes, isEmpty);
      await c.createScope(scope, false);
      expect(c.error, isNull);
    }
    await c.chooseScope(scope);
    expect(c.scope?.shared, isFalse);
    expect(c.chatReference(), isNull);
    await c.open(write: stage != 'memory-removed');
    expect(c.error, isNull);
    expect(c.access, isNotNull);
    if (stage == 'memory-create') {
      c.beginNew();
      await c.prepare(title: title, content: content, enabled: true);
      expect(c.error, isNull);
      expect(c.preview?.content, content);
      expect(c.entries, isEmpty);
      await c.approve();
      expect(c.error, isNull);
      expect(c.receipt?.state, 'approved');
      expect(c.entries.single.title, title);
      final id = await createStudioProject(
        handle: api.handle,
        title: projectName,
      );
      await createStudioSession(handle: api.handle, projectId: id);
      final first = await project();
      final other = (await studioProjects(handle: api.handle))
          .singleWhere((p) => p.id == 'personal');
      final goal = await goals.createTextGoal(
        handle: api.handle,
        objective: 'Weekly report',
        criterion: 'progress',
      );
      final target = (await cards(first, all: true)).single.target;
      expect(target.goalId, goal.id);
      await c.readEntry(c.entries.single);
      expect(
        c.selectExcerpt(prefix.length, prefix.length + selected.length),
        isTrue,
      );
      final excerpt = c.chatReference()!.excerpt!;
      Future<String> bind(
        mem.GoalMemoryTarget task,
        mem.MemoryExcerpt e,
        bool confirmed,
      ) => mem.bindGoalMemoryV3(
        handle: api.handle,
        target: task,
        selection: c.selection!,
        excerpt: e,
        confirmed: confirmed,
      );
      await expectLater(bind(target, excerpt, false), denied);
      await expectLater(
        bind(
          target,
          mem.MemoryExcerpt(
            entryId: excerpt.entryId,
            version: excerpt.version,
            startByte: 0,
            text: excerpt.text,
          ),
          true,
        ),
        denied,
      );
      expect(await cards(first), isEmpty);
      final deadline = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 2;
      final temporary = await mem.bindGoalMemoryV3(
        handle: api.handle,
        target: target,
        selection: c.selection!,
        excerpt: excerpt,
        confirmed: true,
        pinned: true,
        expiresUnix: deadline.toString(),
      );
      final timed = (await cards(first)).single;
      expect(timed.target.binding, temporary);
      expect(timed.pinned, isTrue);
      expect(timed.expiresUnix, deadline.toString());
      expect(await resolve(timed.target), excerpt);
      await Future<void>.delayed(
        Duration(
          milliseconds:
              deadline * 1000 - DateTime.now().millisecondsSinceEpoch + 100,
        ),
      );
      expect((await cards(first)).single.expired, isTrue);
      await expectLater(resolve(timed.target), denied);
      await mem.unlinkGoalMemory(
        handle: api.handle,
        target: timed.target,
        confirmed: true,
      );
      expect(await cards(first), isEmpty);
      final binding = await bind(target, excerpt, true);
      expect((await cards(first)).single.pinned, isFalse);
      await expectLater(resolve(timed.target), denied);
      debugPrint('MEMORY_BINDING expired=denied pinned=true stale=denied');
      expect(await bind(target, excerpt, true), binding);
      final stored = (await cards(first)).single.target;
      expect(stored.binding, binding);
      expect(await resolve(stored), excerpt);
      expect(await cards(other, all: true), isEmpty);
      final forged = mem.GoalMemoryTarget(
        projectId: other.id,
        projectRevision: other.revision,
        goalId: goal.id,
        goalRevision: goal.revision,
        binding: binding,
      );
      await expectLater(resolve(forged), denied);
      await expectLater(bind(forged, excerpt, true), denied);
      await c.closeAccess();
      await expectLater(
        mem.readGoalMemory(
          handle: api.handle,
          target: stored,
          selection: const mem.MemorySelection(
            scopeId: scope,
            sessionToken: 'expired',
            sources: mem.MemorySources(workspaceIds: [], memoryTokens: []),
          ),
        ),
        denied,
      );
      return;
    }
    if (stage == 'memory-removed') {
      final target = (await cards(await project())).single.target;
      await expectLater(resolve(target), denied);
      await mem.unlinkGoalMemory(
        handle: api.handle,
        target: target,
        confirmed: true,
      );
      expect(await cards(await project()), isEmpty);
      await c.showDisabled(true);
      expect(c.error, isNull);
      expect(c.entries, isEmpty);
      expect(c.chatReference(), isNull);
      expect(
        await studioSessions(
          handle: api.handle,
          projectId: 'personal',
          query: '',
          archived: false,
        ),
        isEmpty,
      );
      return;
    }
    expect(stage, 'memory-recall');
    final before = await project();
    final prior = (await cards(before)).single.target;
    await createStudioSession(handle: api.handle, projectId: before.id);
    await expectLater(resolve(prior), denied);
    final current = await project();
    expect(current.sessions, 2);
    final target = (await cards(current)).single.target;
    final recalled = await resolve(target);
    expect(recalled.text, selected);
    final record = c.entries.single;
    await c.readEntry(record);
    expect(c.entry?.content, content);
    expect(
      c.selectExcerpt(prefix.length, prefix.length + selected.length),
      isTrue,
    );
    final reference = c.chatReference()!;
    expect(reference.text, selected);
    expect(await reference.valid(), isTrue);
    final model = await api.localModel();
    const question =
        'What is the verification code? Reply with only the digits.';
    mem.ProjectRecallQuery query(StudioProject p, String ask) =>
        mem.ProjectRecallQuery(
          projectId: p.id,
          projectRevision: p.revision,
          selection: c.selection!,
          question: ask,
        );
    Future<List<mem.ProjectRecallHit>> find(mem.ProjectRecallQuery q) =>
        mem.recallProjectMemoriesV2(handle: api.handle, query: q);
    final approved = query(current, question);
    final hits = await find(approved);
    expect(hits.single.excerpt, recalled);
    expect(hits.single.goalTitle, 'Weekly report');
    expect(hits.single.target, target);
    final conceptHits = await find(query(current, '每周总结'));
    expect(conceptHits.single.excerpt, recalled);
    expect(conceptHits.single.receipt, isNot(hits.single.receipt));
    expect(await find(query(current, 'unrelated oranges')), isEmpty);
    final other = (await studioProjects(handle: api.handle))
        .singleWhere((p) => p.id == 'personal');
    expect(await find(query(other, question)), isEmpty);
    expect(await find(query(other, '每周总结')), isEmpty);
    debugPrint(
      'CONCEPT_RECALL crossLanguage=true crossProject=false sourceBound=true',
    );
    final receipt = hits.single.receipt;
    Future<String> ask(mem.ProjectRecallQuery q, List<String> choices) async {
      final id = await api.prepareLocal();
      final response = await mem.askCodexWithRecall(
        handle: api.handle,
        requestId: id,
        modelId: model.modelId,
        protocol: 'chat_completions',
        query: q,
        receipts: choices,
      );
      expect(response.requestId, id);
      expect(response.route.location, 'managed');
      expect(response.route.identity, model.modelId);
      return response.text;
    }

    await expectLater(
      ask(query(current, 'Changed verification question'), [receipt]),
      denied,
    );
    await expectLater(ask(approved, [receipt, receipt]), denied);
    if (Platform.environment.containsKey('ORANGE_CODEX_BIN')) {
      final answer = await ask(approved, [receipt]);
      expect(answer, contains('62459'));
      expect(answer, isNot(contains('Excluded footer')));
      debugPrint(
        'RECALL_CODEX sessions=2 scope=local attribution=true stale=denied duplicate=denied',
      );
    }
    final input = ChatInput.compose(
      model.modelId,
      [],
      'What is the verification code? Reply with only the digits.',
      remote: false,
      includeHistory: false,
      localReference: recalled.text,
    );
    expect(input.wire, isNot(contains('私人资料')));
    expect(input.wire, isNot(contains('Excluded footer')));
    final reply = await api.localRouted(
      await api.prepareLocal(),
      model.modelId,
      input,
      'chat_completions',
      64,
    );
    expect(await reference.valid(), isTrue);
    expect(reply.text, contains('62459'));
    final previous = c.selection!;
    await c.closeAccess();
    await expectLater(
      mem.readGoalMemory(
        handle: api.handle,
        target: target,
        selection: previous,
      ),
      denied,
    );
    expect(await reference.valid(), isFalse);
    await expectLater(find(approved), denied);
    await c.open(write: true);
    await expectLater(ask(query(current, question), [receipt]), denied);
    expect(
      (await find(query(current, question))).single.receipt,
      isNot(receipt),
    );
    await c.readEntry(c.entries.single);
    expect(c.hasExcerpt, isFalse);
    expect(await reference.valid(), isFalse);
    await c.prepare(title: title, content: 'Modified version', enabled: true);
    await c.approve();
    expect(c.error, isNull);
    await expectLater(resolve(target), denied);
    expect(await find(query(current, question)), isEmpty);
    await c.readEntry(c.entries.single);
    final beforeDelete = c.chatReference()!;
    final newBinding = await mem.bindGoalMemoryV3(
      handle: api.handle,
      target: target,
      selection: c.selection!,
      excerpt: beforeDelete.excerpt!,
      confirmed: true,
    );
    expect(newBinding, isNot(target.binding));
    await expectLater(resolve(target), denied);
    await expectLater(
      mem.unlinkGoalMemory(handle: api.handle, target: target, confirmed: true),
      denied,
    );
    final replacement = (await cards(current)).single.target;
    expect((await resolve(replacement)).text, 'Modified version');
    expect(await beforeDelete.valid(), isTrue);
    await c.prepare(title: '', content: '', enabled: false, delete: true);
    expect(c.preview?.delete, isTrue);
    await c.approve();
    expect(c.error, isNull);
    expect(c.receipt?.state, 'approved');
    expect(c.entries, isEmpty);
    expect(await beforeDelete.valid(), isFalse);
    await expectLater(resolve(replacement), denied);
    await expectLater(
      c.commands.read(c.selection!, record.entryId, record.version, 0),
      throwsA(
        isA<BridgeError>().having(
          (e) => e.code,
          "code",
          anyOf("RUN_FORBIDDEN", "RUN_RECOVERY_REQUIRED"),
        ),
      ),
    );
  });
}
