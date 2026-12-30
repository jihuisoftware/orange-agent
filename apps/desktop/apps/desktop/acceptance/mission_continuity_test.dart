// Isolated desktop and service profiles. The service test owns the temporary
// Unix transport. Memory data must never be visible on that transport.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/memory_controller.dart';
import 'package:orange_desktop/src/rust/api/goals.dart'
    show createTextGoal, GoalOrigin;
import 'package:orange_desktop/src/rust/api/host.dart'
    show BridgeError, closeHost;
import 'package:orange_desktop/src/rust/api/memory.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('private checklist stays on desktop, survives a new grant and fences acceptance', () async {
    final env = Platform.environment;
    final root = env['ORANGE_OWNED_FIXTURE']!;
    expect(root, matches(RegExp(r'^/private/tmp/oa-goal-[a-zA-Z0-9_-]+$')));
    final submit = env['ORANGE_LINK_CASE'] == 'submit';
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_GOAL_BRIDGE']!),
    );
    final h = (await openPersonalProfile('$root/criteria')).handle;
    final c = MemoryController(NativeMemoryCommands(h));
    const name = 'personal-criteria',
        text = 'Use English for verification GARDEN742.';
    const objective = '多 Agent D64 核对成本、复核隐私、整理交付要求';
    final profile = '$root/client';
    final denied = throwsA(isA<BridgeError>());
    Future<void> access() async {
      await c.refresh();
      if (!c.scopes.any((s) => s.scopeId == name)) {
        await c.createScope(name, false);
      }
      await c.chooseScope(name);
      await c.open(write: true);
      expect(c.selection, isNotNull);
    }

    try {
      await access();
      if (submit) {
        await checkpointStudioEditor(
          handle: h,
          projectId: 'personal',
          draft: objective,
          preferences: const StudioPreferences(
            localProfile: 'current',
            protocol: 'chat_completions',
            outputLimit: 256,
            recentDevice: false,
          ),
        );
      }
      final p = (await studioProjects(handle: h)).single;
      final head = (await studioSessions(
        handle: h,
        projectId: p.id,
        query: '',
        archived: false,
      )).single;
      final source = StudioServiceSource(
        origin: GoalOrigin(
          projectId: p.id,
          projectRevision: p.revision,
          sessionId: head.id,
          sessionRevision: head.revision,
        ),
        ordinals: Uint32List(0),
      );
      if (submit) {
        c.beginNew();
        await c.prepare(title: 'local', content: text, enabled: true);
        await c.approve();
        final row = c.entries.singleWhere((v) => v.title == 'local');
        final goal = await createTextGoal(
          handle: h,
          objective: '核对交付',
          criterion: 'review',
        );
        await bindGoalMemoryV3(
          handle: h,
          target: GoalMemoryTarget(
            projectId: p.id,
            projectRevision: p.revision,
            goalId: goal.id,
            goalRevision: goal.revision,
          ),
          selection: c.selection!,
          excerpt: MemoryExcerpt(
            entryId: row.entryId,
            version: row.version,
            startByte: 0,
            text: text,
          ),
          purpose: 'language',
          confirmed: true,
          pinned: true,
        );
      }
      Future<StudioMissionCheck> check() async {
        final q = ProjectRecallQuery(
          projectId: p.id,
          projectRevision: p.revision,
          selection: c.selection!,
          question: objective,
        );
        final hit = (await recallProjectMemoriesV2(handle: h, query: q)).single;
        expect(hit.missionReference, isNotNull);
        expect(hit.excerpt.text, text);
        return StudioMissionCheck(query: q, receipts: [hit.receipt]);
      }

      final status = jsonDecode(
        await studioServiceRequestV2(
          handle: h,
          profile: profile,
          commandJson: '{"op":"status"}',
        ),
      );
      final instance = status['instance'] as String;
      Future<Map> send(
        Map<String, dynamic> cmd, {
        bool create = false,
        String? tag,
        StudioMissionCheck? review,
      }) async {
        final raw = await studioServiceRequestV2(
          handle: h,
          profile: profile,
          instance: instance,
          commandJson: jsonEncode(cmd),
          source: create ? source : null,
          focus: tag,
          missionCheck: review,
        );
        expect(raw, isNot(contains('GARDEN742')));
        final frame = jsonDecode(raw);
        expect(frame['error'], isNull);
        return frame;
      }

      final selected = await check();
      if (submit) {
        final offered = (await send({
          'op': 'preview_mission',
          'objective': objective,
        }, create: true))['value'];
        final plan = offered['plan'];
        expect(plan['budget'], 2048);
        expect((plan['steps'] as List).map((s) => s['slot']), [
          'plan',
          'part_a',
          'part_b',
          'part_c',
          'review',
          'final',
        ]);
        final cmd = {'op': 'delegate_mission', 'ticket': offered['ticket']};
        final m = (await send(cmd, create: true, review: selected))['value'];
        expect(m['local_checks'], hasLength(1));
        await expectLater(send(cmd, create: true, review: selected), denied);
      } else {
        final link = (await studioServiceJobs(
          handle: h,
          projectId: p.id,
          projectRevision: p.revision,
          sessionId: head.id,
        )).single;
        final records =
            (await send({'op': 'delegated_missions'}, tag: link.tag))['value']
                as List;
        final id = records.single['id'];
        Future<Map> inspect() async =>
            (await send({
                  'op': 'inspect_mission',
                  'id': id,
                }, tag: link.tag))['value']
                as Map;
        final m = await inspect();
        expect(m['state'], 'review');
        expect(m['local_checks'], hasLength(1));
        expect(
          (m['steps'] as List).every(
            (s) => s['state'] == 'passed' && s['attempts'] == 1,
          ),
          isTrue,
        );
        final cmd = {
          'op': 'control_mission',
          'id': id,
          'revision': m['revision'],
          'action': 'accept',
        };
        await expectLater(send(cmd, tag: link.tag), denied);
        await c.closeAccess();
        await expectLater(send(cmd, tag: link.tag, review: selected), denied);
        expect((await inspect())['state'], 'review');
        await access();
        final replacement = await check();
        expect(replacement.receipts.single, isNot(selected.receipts.single));
        await expectLater(send(cmd, tag: link.tag, review: selected), denied);
        final accepted = (await send(
          cmd,
          tag: link.tag,
          review: replacement,
        ))['value'];
        expect(accepted['state'], 'accepted');
        expect(accepted['spent'], 120);
      }
      stdout.writeln(
        'MISSION_CONTINUITY ${submit ? "submit" : "reopen"} verified',
      );
    } finally {
      await c.closeAccess();
      c.dispose();
      await closeHost(handle: h);
      RustLib.dispose();
    }
  });
}
