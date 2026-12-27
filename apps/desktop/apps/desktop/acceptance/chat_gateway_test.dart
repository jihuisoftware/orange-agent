// Real bridge against a private local socket or an explicitly supplied test peer.
// Never reuse the application profile. The caller owns the disposable pairing.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/project_suggestion.dart';
import 'package:orange_desktop/research/reader.dart';
import 'package:orange_desktop/research/analysis.dart';

import 'workspace_checks.dart';
import 'gateway_acceptance.dart';
import 'memory_acceptance.dart';
import 'codex_roles.dart' show registerParallelCodex;

import 'package:orange_desktop/mission_planner.dart';
import 'package:orange_desktop/src/rust/api/collaboration.dart' as graph;

import 'mission_acceptance.dart';
import 'extension_acceptance.dart';
import 'resource_acceptance.dart';
import 'studio_acceptance.dart';
import 'studio_references.dart';
import 'codex_batch.dart';
import 'project_report.dart';

import 'package:orange_desktop/text_goal.dart';
import 'package:orange_desktop/goal_journal.dart';
import 'package:orange_desktop/text_goal_panel.dart';
import 'package:orange_desktop/chat_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/studio.dart' as studio;
import 'package:orange_desktop/src/rust/api/owned_node.dart' as owned;
import 'package:orange_desktop/src/rust/frb_generated.dart';

class SocketGateway extends ChatGateway {
  SocketGateway(super.handle, this.model);
  final host.ModelConnectionView model;
  @override
  Future<host.ModelConnectionView> localModel() async => model;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['ORANGE_CHAT_FIXTURE']!;
  final remote = env['ORANGE_CHAT_LAN'] == 'yes';
  final stage = env['ORANGE_GOAL_STAGE'] ?? 'chat';
  late host.HostView session;
  late ChatGateway gateway;
  String? peer;
  setUpAll(() async {
    expect(
      root,
      matches(RegExp(r'^/private/tmp/oa-chat-test-[a-zA-Z0-9_-]+$')),
    );
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_CHAT_BRIDGE']!),
    );
    session = await host.initializeHost(
      applicationDataDirectory: '$root/client',
    );
    final handle = session.handle;
    if (remote) {
      final text = File('$root/pair.json').readAsStringSync();
      final offer = jsonDecode(text);
      expect(offer['device'], env['ORANGE_CHAT_DEVICE']);
      expect(offer['endpoint'], env['ORANGE_CHAT_ENDPOINT']);
      final r = await owned.reviewOwnedModelPair(
        handle: handle,
        offerJson: text,
      );
      expect(r.backend, 'nvidia-llama.cpp');
      peer = r.peer;
      await owned.confirmOwnedAction(
        handle: handle,
        reviewId: r.reviewId,
        digest: r.digest,
      );
      gateway = ChatGateway(handle);
    } else if (stage == 'loopback') {
      gateway = ChatGateway(handle);
    } else {
      final model = await host.connectLocalModel(
        handle: handle,
        selectedDirectory: '$root/client/service',
      );
      gateway = SocketGateway(handle, model);
    }
  });
  tearDownAll(() async {
    try {
      if (peer != null) {
        await owned.revokeOwnedDevice(handle: session.handle, peer: peer!);
        expect(await gateway.devices(), isEmpty);
      }
    } finally {
      await host.closeHost(handle: session.handle);
      RustLib.dispose();
    }
  });
  if (stage.startsWith('batch-')) {
    registerCodexBatch(stage, root, () => session.handle, () => gateway);
    return;
  }
  if (stage == 'codex') {
    test('local model delegates a draft without executing or approving it', () async {
      final draft = await MissionPlanner.propose(
        gateway,
        'Draft a report comparing apples and oranges. Research each fruit separately.',
        'Fruit',
        true,
        () => true,
      );
      expect(draft.automatic, isFalse);
      expect(draft.assignments.length, inInclusiveRange(3, 5));
      expect(draft.assignments.last.role, 'editor');
      expect(draft.assignments.last.requiredText, 'Fruit');
      final saved = await graph.createMission(
        handle: session.handle,
        plan: draft,
      );
      expect(saved.state, 'draft');
      expect(saved.spent, 0);
      expect(saved.progress.every((v) => v.attempts == 0), isTrue);
      await graph.deleteMission(
        handle: session.handle,
        id: saved.id,
        revision: saved.revision,
      );
      debugPrint(
        'MODEL_DELEGATION draft=true approvals=0 steps=${draft.assignments.length} dispatches=0',
      );
    });
    registerParallelCodex(root, () => session.handle);
    test('Codex requests a bounded document lookup before answering', () async {
      final record = ReadingPage.snapshot(
        name: 'brief.md',
        digest: 'a' * 64,
        text: 'See the launch section for the verification number.\nThe launch verification number is 62459.\nOther secret not requested.',
      );
      final model = await gateway.localModel();
      final log = <String>[];
      final task = ReadingSession(
        api: gateway,
        page: record,
        identity: model.modelId,
        codex: true,
        current: () => true,
        progress: log.add,
      );
      final result = await task.run(
        'What is the launch verification number? Reply only with the digits.',
        {0},
        allowFind: true,
      );
      expect(
        result.search?.toLowerCase(),
        'launch',
        reason: 'Synthetic first or second response: ${result.answer}',
      );
      expect(log.length, 2);
      expect(result.sources, [0, 1]);
      expect(result.answer, contains('62459'));
      expect(result.answer, isNot(contains('Other secret')));
      debugPrint('RESEARCH_CODEX turns=2 find=literal cited=2 excluded=1');
    }, timeout: const Timeout(Duration(minutes: 3)));
    test(
      'Codex delegates one local text turn through the pinned desktop bridge',
      () async {
        final model = await gateway.localModel();
        final id = await gateway.prepareLocal();
        final reply = await gateway.codexLocal(
          id,
          model.modelId,
          'Reply only with the word orange.',
          'chat_completions',
          64,
        );
        expect(reply.text.toLowerCase(), contains('orange'));
        expect(reply.requestId, id);
        expect(reply.route.location, 'managed');
        expect(reply.route.identity, model.modelId);
        expect(reply.outputLimit, 64);
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
    test(
      'Codex MCP only reads current approved excerpts and honors revocation',
      () async {
        final dir = Directory('$root/mcp-reference')..createSync();
        final selected = File('${dir.path}/a.txt')
          ..writeAsStringSync('Project fruit: orange.');
        File('${dir.path}/b.txt').writeAsStringSync('Other answer: banana.');
        File('${dir.path}/c.md').writeAsStringSync('Project fruit: orange.');
        final handle = session.handle;
        final grant = await host.authorizeWorkspace(
          handle: handle,
          requestId: 'codex-read',
          selectedDirectory: dir.path,
        );
        final scope = host.HostWorkspaceRef(
          workspaceId: grant.workspaceId,
          permissionVersion: grant.permissionVersion,
          sessionToken: grant.sessionToken!,
        );
        final project = await studio.createStudioProject(
          handle: handle,
          title: 'MCP project',
          workspace: scope,
        );
        final model = await gateway.localModel();
        Future<studio.StudioReferencePlan> plan(List<String> paths) =>
            studio.studioReferences(
              handle: handle,
              projectId: project,
              scope: scope,
              paths: paths,
            );
        final approved = await plan(['a.txt', 'b.txt', 'c.md']);
        Future<String> ask(String query, {String? token}) async =>
            studio.searchStudioReferences(
              handle: handle,
              projectId: project,
              scope: scope,
              plan: approved,
              requestId: token ?? await gateway.prepareLocal(),
              modelId: model.modelId,
              term: query,
              question: 'What is the project fruit? Reply with only its name.',
            );
        final rejected = throwsA(isA<host.BridgeError>());
        await expectLater(plan(['../client/service/profile.json']), rejected);
        final id = await gateway.prepareLocal();
        final output = await ask('Project fruit', token: id);
        expect(output.toLowerCase(), contains('orange'));
        expect(output.toLowerCase(), isNot(contains('banana')));
        await expectLater(ask('Project fruit', token: id), rejected);
        await expectLater(
          ask('not-found'),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'missing',
              'STUDIO_NO_MATCHES',
            ),
          ),
        );
        const broken = 'int add(int a, int b) => a - b;';
        final source = File('${dir.path}/math.dart')..writeAsStringSync(broken);
        final code = await plan(['math.dart']);
        final line = repairLines(code.files.single.text).single;
        final candidate = await studio.searchStudioReferences(
          handle: handle,
          projectId: project,
          scope: scope,
          plan: code,
          requestId: await gateway.prepareLocal(),
          modelId: model.modelId,
          term: line,
          question: repairQuestion(
            line,
            'Return the sum of a and b, not the difference.',
          ),
        );
        final replacement = replacementLine(line, candidate);
        expect(replacement?.replaceAll(' ', ''), 'intadd(inta,intb)=>a+b;');
        expect(source.readAsStringSync(), broken);
        if (env['ORANGE_CODEX_RECHECK'] == 'yes') {
          final artifact = File('$root/codex-draft.json')
            ..createSync(exclusive: true);
          artifact.writeAsStringSync(
            jsonEncode({'before': line, 'after': replacement}),
            flush: true,
          );
        }
        debugPrint('CODEX_DRAFT single_line=true original_unchanged=true');
        selected.writeAsStringSync('Changed after approval.');
        await expectLater(
          ask('Project fruit'),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'changed',
              'STUDIO_FILE_CHANGED',
            ),
          ),
        );
        selected.writeAsStringSync('Project fruit: orange.');
        expect(
          await studio.studioSessions(
            handle: handle,
            projectId: project,
            query: '',
            archived: false,
          ),
          isEmpty,
        );
        await host.revokeWorkspace(
          handle: handle,
          workspaceId: grant.workspaceId,
          expectedVersion: grant.permissionVersion,
        );
        await expectLater(ask('Project fruit'), rejected);
        debugPrint(
          'CODEX_PROJECT approved=3 matched=2 replay=denied stale=denied revoked=denied sessions=0',
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
    return;
  }
  if (stage.startsWith('resource-')) {
    registerResources(stage, root, () => gateway);
    return;
  }
  if (stage.startsWith('extension-')) {
    registerExtensions(stage, root, () => gateway);
    return;
  }
  if (stage.startsWith('mission-')) {
    registerMissions(stage, root, () => session.handle);
    return;
  }
  if (stage == 'loopback') {
    registerLoopback(() => gateway, int.parse(env['ORANGE_TEST_LISTENER']!));
    return;
  }
  if (stage.startsWith('memory-')) {
    registerPersonalMemory(stage, () => gateway);
    return;
  }
  if (stage == 'gateway') {
    registerGateway(() => gateway);
    return;
  }
  if (stage.startsWith('references-')) {
    if (remote) {
      throw StateError('Attachment checks require an isolated local host');
    }
    registerReferences(stage, root, () => session.handle, () => gateway);
    return;
  }
  if (stage.startsWith('studio-')) {
    if (remote) {
      throw StateError('Studio is local only');
    }
    registerStudio(stage, root, () => session, () => gateway);
    return;
  }
  if (stage == 'project' || stage == 'coding') {
    if (remote) {
      throw StateError('Project reports are local only');
    }
    registerProjectReport(
      root,
      () => session,
      () => gateway,
      coding: stage == 'coding',
    );
    return;
  }
  if (stage == 'checks') {
    if (remote) {
      throw StateError('Only local models can propose workspace changes');
    }
    registerWorkspaceChecks(root, () => session, () => gateway);
    return;
  }
  if (stage != 'chat') {
    if (remote) throw StateError('Goal tests are local only');
    if (stage == 'create') {
      test('save a plan and its first verified model output', () async {
        final journal = GoalJournal(session.handle);
        final goal = TextGoal(gateway, journal: journal);
        addTearDown(goal.dispose);
        await goal.plan(
          'Write one short welcome sentence for Orange Agent.',
          'Orange',
          save: true,
        );
        expect(goal.phase, GoalPhase.review);
        expect(goal.proposal, isNotEmpty);
        const steps =
            'Write a greeting for Orange Agent.\nReturn a final one-sentence greeting for Orange Agent.';
        await goal.savePlan(steps);
        final initial = await journal.load(goal.savedId!);
        expect(initial.proposal, steps);
        expect(initial.steps, isEmpty);
        goal.addListener(() {
          if (goal.phase == GoalPhase.running &&
              !goal.syncing &&
              goal.outputs.length == 1) {
            goal.pause();
          }
        });
        await goal.run(steps);
        final deadline = DateTime.now().add(const Duration(seconds: 15));
        while (goal.syncing && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        expect(goal.phase, GoalPhase.paused);
        final partial = await journal.load(goal.savedId!);
        expect(partial.outputs, hasLength(1));
        expect(partial.pending, isNull);
        // Cancel a prepared ticket before inference. Its unconfirmed intent must survive.
        final extra = await journal.create('Separate unconfirmed goal', '');
        final unconfirmed = await journal.edit(
          extra,
          'Write a note',
          approved: ['Write a note'],
        );
        final ticket = await gateway.prepareLocal();
        await gateway.cancelLocal(ticket);
        await expectLater(
          journal.invoke(unconfirmed, ticket, partial.modelId!),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'CHAT_CANCELLED',
            ),
          ),
        );
        final pending = await journal.load(unconfirmed.id);
        expect(pending.pending, ticket);
        expect(pending.outputs, isEmpty);
        File('$root/expected.json').writeAsStringSync(
          jsonEncode([
            partial.id,
            partial.revision,
            partial.outputs.single,
            pending.id,
            pending.revision,
            ticket,
          ]),
        );
        debugPrint('GOAL_SAVED completed=1 separate_unconfirmed=1');
      });
    } else if (stage == 'resume') {
      test(
        'reopen without dispatch and continue only a confirmed prefix',
        () async {
          final journal = GoalJournal(session.handle);
          final expected = jsonDecode(
            File('$root/expected.json').readAsStringSync(),
          );
          final records = await journal.list();
          final blocked = records.singleWhere((item) => item.id == expected[3]);
          expect(blocked.uncertain, isTrue);
          final unresolved = TextGoal(gateway, journal: journal);
          addTearDown(unresolved.dispose);
          await unresolved.reopen(blocked.id);
          await unresolved.run();
          await unresolved.checkOriginal();
          expect(unresolved.phase, GoalPhase.paused);
          final unchanged = await journal.load(blocked.id);
          expect(unchanged.revision, expected[4]);
          expect(unchanged.pending, expected[5]);
          expect(unchanged.outputs, isEmpty);
          await journal.delete(blocked);

          final summary = records.singleWhere((item) => item.id == expected[0]);
          expect(summary.uncertain, isFalse);
          final goal = TextGoal(gateway, journal: journal);
          addTearDown(goal.dispose);
          await goal.reopen(summary.id);
          expect(goal.phase, GoalPhase.paused);
          expect(goal.outputs, [expected[2]]);
          expect((await journal.load(summary.id)).revision, expected[1]);
          await goal.run();
          expect(goal.phase, GoalPhase.check);
          expect(goal.outputs, hasLength(2));
          expect(goal.outputs.first, expected[2]);
          expect(goal.verified, isTrue);
          expect((await journal.load(summary.id)).accepted, isFalse);
          await goal.accept();
          expect(goal.phase, GoalPhase.accepted);
          await expectLater(
            journal.delete(summary),
            throwsA(isA<host.BridgeError>()),
          );
          debugPrint(
            'GOAL_RESUMED originalPreserved=true replay=false verified=true',
          );
        },
      );
    } else if (stage == 'verify') {
      testWidgets('open accepted goal, remove it and verify no reappearance', (
        t,
      ) async {
        final journal = GoalJournal(session.handle);
        final record = await t.runAsync(
          () async => (await journal.list()).single,
        );
        expect(record!.accepted, isTrue);
        Future<void> wait(Finder f) async {
          final end = DateTime.now().add(const Duration(seconds: 15));
          while (f.evaluate().isEmpty) {
            if (DateTime.now().isAfter(end)) fail('Missing $f');
            await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 40)),
            );
            await t.pump(const Duration(milliseconds: 40));
          }
        }

        Future<void> tap(Finder f) async {
          await wait(f);
          await t.ensureVisible(f);
          await t.pumpAndSettle();
          await t.tap(f);
          await t.pump();
        }

        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: TextGoalPanel(gateway: gateway, journal: journal),
              ),
            ),
          ),
        );
        await tap(find.text('查看已保存目标'));
        await tap(find.byKey(ValueKey('saved-${record.id}')));
        await wait(find.text('已确认完成'));
        await tap(find.text('返回新建页'));
        await tap(find.text('查看已保存目标'));
        await tap(find.byTooltip('删除本机目标'));
        await tap(find.text('确认删除'));
        await wait(find.text('本机暂无已保存的目标。'));
        expect(await t.runAsync(journal.list), isEmpty);
        await tap(find.text('收起已保存目标'));
        await t.enterText(find.byType(TextField).first, 'UI draft');
        await tap(find.text('自己写步骤'));
        await wait(find.text('保存计划草稿'));
        await t.enterText(find.byType(TextField), 'Draft a title');
        await tap(find.text('保存计划草稿'));
        await wait(find.text('计划草稿已保存，尚未批准执行。'));
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        expect(find.text('Draft a title'), findsNothing);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.pumpAndSettle();
        await tap(find.text('查看已保存目标'));
        await tap(find.text('UI draft'));
        await wait(find.text('Draft a title'));
        await tap(find.text('返回新建页'));
        await tap(find.text('查看已保存目标'));
        await tap(find.byTooltip('删除本机目标'));
        await tap(find.text('确认删除'));
        await wait(find.text('本机暂无已保存的目标。'));
        await tap(find.text('收起已保存目标'));
        await tap(find.text('保存到本机'));
        await t.enterText(
          find.byType(TextField).first,
          'private ephemeral goal',
        );
        await tap(find.text('自己写步骤'));
        await wait(find.text('批准并依次执行'));
        expect(find.text('保存计划草稿'), findsNothing);
        expect(await t.runAsync(journal.list), isEmpty);
        debugPrint('GOAL_DRAFT reopened=true ephemeralNotSaved=true');
        await t.pumpWidget(const SizedBox());
        debugPrint('GOAL_REOPENED accepted=true deleted=true');
      });
    } else {
      throw StateError('Unknown goal stage');
    }
    return;
  }
  testWidgets(
    'second question references the first turn without repeating the code',
    (t) async {
      t.view.physicalSize = const Size(800, 632);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final field = find.byKey(const ValueKey('chat-prompt'));
      Future<void> wait(Finder finder) async {
        final clock = Stopwatch()..start();
        while (finder.evaluate().isEmpty) {
          if (clock.elapsed.inSeconds > 60) {
            fail('Timed out waiting for $finder');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 80)),
          );
          await t.pump(const Duration(milliseconds: 100));
        }
      }

      Future<void> tap(Finder finder) async {
        await wait(finder);
        await t.ensureVisible(finder);
        await t.pumpAndSettle();
        await t.tap(finder);
        await t.pump();
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: ChatPanel(gateway: gateway)),
          ),
        ),
      );
      final token = 'ORANGE_${Random.secure().nextInt(1000000)}';
      if (remote) await tap(find.byKey(ValueKey('chat-peer-$peer')));
      for (final i in [0, 1]) {
        if (remote && i == 1) await tap(find.text('引用这台设备上的上文'));
        final q = i == 0
            ? 'Repeat this exact code and nothing else: $token'
            : 'Repeat the exact code from the previous answer and nothing else.';
        await t.enterText(field, q);
        await tap(find.text(remote ? '预览本次发送' : '在本机发送'));
        if (remote) {
          final payload = find.byKey(const ValueKey('chat-payload'));
          await wait(payload);
          expect(t.widget<SelectableText>(payload).data, contains(token));
          final tasks = await t.runAsync(
            () => owned.listOwnedTasks(handle: session.handle, peer: peer!),
          );
          expect(tasks, hasLength(i));
          await tap(find.text('仅批准本次并跟踪回答'));
        }
        await wait(field);
        final text = t
            .widgetList<SelectableText>(find.byType(SelectableText))
            .map((w) => w.data)
            .toList();
        if (text.length != (i + 1) * 2) {
          debugPrint(
            t
                .widgetList<Text>(find.byType(Text))
                .map((w) => w.data)
                .whereType<String>()
                .where((e) => e.length < 66)
                .join(' | '),
          );
        }
        expect(text, hasLength((i + 1) * 2));
        expect(text.last, contains(token));
        expect(find.textContaining('本轮引用 $i 轮'), findsOneWidget);
      }
      await tap(find.text('新对话'));
      expect(find.byType(SelectableText), findsNothing);
      await t.pumpWidget(const SizedBox());
      debugPrint('CHAT_TWO_TURNS remote=$remote previousCodeRecovered=true');
    },
  );

  if (!remote) {
    test(
      'local 0.5B plans then executes only explicitly approved writing steps',
      () async {
        final goal = TextGoal(gateway);
        addTearDown(goal.dispose);
        await goal.plan(
          'Write one short welcome sentence for Orange Agent.',
          'Orange',
        );
        expect(goal.phase, GoalPhase.review);
        expect(goal.proposal, isNotEmpty);
        expect(goal.outputs, isEmpty);
        await goal.run(
          'Write a greeting for Orange Agent.\nReturn a final one-sentence greeting for Orange Agent.',
        );
        expect(goal.outputs, hasLength(2));
        expect(goal.phase, GoalPhase.check);
        expect(goal.verified, isTrue);
        goal.accept();
        expect(goal.phase, GoalPhase.accepted);
        debugPrint(
          'TEXT_GOAL modelPlanned=true approvedSteps=2 keywordVerified=true',
        );
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
}
