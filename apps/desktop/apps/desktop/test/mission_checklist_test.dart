import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/daemon_missions.dart';
import 'package:orange_desktop/daemon_models.dart';
import 'package:orange_desktop/mission_checklist.dart';
import 'package:orange_desktop/mission_sources.dart' show MissionTrail;
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/src/rust/api/memory.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

import 'goal_memory_panel_test.dart' show project, selection;

class _Store implements RustLibApi {
  bool removed = false;
  @override
  Future<List<ProjectRecallHit>> crateApiMemoryRecallProjectMemoriesV2({
    required String handle,
    required ProjectRecallQuery query,
  }) async => [
    for (int i = removed ? 2 : 1; i <= 3; i++)
      ProjectRecallHit(
        missionReference: 'ref$i',
        receipt: 'proof$i',
        purpose: 'constraint',
        alternatives: i == 3 ? 1 : 0,
        target: GoalMemoryTarget(
          projectId: query.projectId,
          projectRevision: query.projectRevision,
          goalId: 'goal$i',
          goalRevision: 'r$i',
          binding: 'key$i',
        ),
        goalTitle: '任务$i',
        pinned: true,
        clipped: false,
        excerpt: MemoryExcerpt(
          entryId: 'e$i',
          version: '1',
          startByte: 0,
          text: '规则$i=核对交付',
        ),
      ),
  ];
  @override
  dynamic noSuchMethod(Invocation i) => throw StateError('unexpected call');
}

void main() {
  test(
    'trace excludes invented and unrelated inputs and rejects malformed graphs',
    () {
      Map step(String id, List<String> sources, String content) => {
        'slot': id,
        'inputs': sources,
        'state': 'passed',
        'output': content,
      };
      final inputs = [
        step('base', [], 'original'),
        step('unused', [], 'do not export'),
        step('check', ['base'], 'review'),
      ];
      final trace = MissionTrail.parse([
        ...inputs,
        step('final', ['check'], 'conclusion [invented]'),
      ])!;
      expect(trace.outputs.keys, ['base', 'check']);
      expect(trace.missing, ['check']);
      expect(trace.excluded, 1);
      expect(trace.extraLabels, 1);
      expect(
        MissionTrail.parse([
          ...inputs,
          step('final', ['check', 'check'], 'summary'),
        ]),
        isNull,
      );
      expect(
        MissionTrail.parse([
          ...inputs,
          step('final', ['missing'], 'summary'),
        ]),
        isNull,
      );
      expect(
        MissionTrail.parse([
          ...inputs,
          step('final', ['check'], ''),
        ]),
        isNull,
      );
    },
  );
  testWidgets(
    'the original subset is required on reopen and disappears after unlink',
    (t) async {
      final store = _Store();
      RustLib.initMock(api: store);
      addTearDown(RustLib.dispose);
      final checks = MissionChecklist((
        handle: 'h',
        project: project,
        access: () => selection,
      ), () => true);
      addTearDown(checks.dispose);
      final draft = {'state': 'draft', 'objective': '核对交付'};
      final item = {
        ...draft,
        'state': 'review',
        'local_checks': ['ref1'],
      };
      Future<void> show(Map row) async {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListenableBuilder(
                listenable: checks,
                builder: (context, _) => checks.panel(row, false),
              ),
            ),
          ),
        );
        await t.tap(find.byKey(const ValueKey('mission-check-memory')));
        await t.pumpAndSettle();
      }

      await show(draft);
      expect(find.text('规则3=核对交付'), findsNothing);
      await t.tap(find.byKey(const ValueKey('mission-reference-ref1')));
      await t.pumpAndSettle();
      expect(checks.selection(draft)!.receipts, ['proof1']);
      checks.clear();
      expect(checks.ready(item), isFalse);
      await show(item);
      await t.pump(const Duration(seconds: 3));
      expect(checks.ready(item), isTrue);
      expect(find.text('规则2=核对交付'), findsNothing);
      store.removed = true;
      await t.pump(const Duration(seconds: 3));
      await t.pump();
      expect(checks.ready(item), isFalse);
      expect(find.text('规则1=核对交付'), findsNothing);
      expect(() => checks.selection(item), throwsFormatException);
      checks.clear();
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  test('recommendation binds the host across different pairings, never falls back from a missing peer', () {
    const original = OwnedDevice(
      peer: 'studio',
      device: 'same-device',
      endpoint: 'https://127.0.0.1:40000',
      state: 'ready',
      modelSha256: LocalWeights.nine,
      backend: 'nvidia-llama.cpp',
    );
    List<DaemonModel> routes(String device, int free) => DaemonModel.directory([
      {
        'name': 'test',
        'target': 'peer-${"a" * 64}',
        'available': true,
        'directory': {
          'context_tokens': 4096,
          'free_mib': free,
          'model_sha256': LocalWeights.nine,
          'availability': 'idle',
          'path_label': '局域网',
          'device': {
            'state': 'ready',
            'device': device,
            'peer': 'daemon',
            'backend': 'nvidia-llama.cpp',
            'endpoint': original.endpoint,
            'model_sha256': LocalWeights.nine,
          },
        },
      },
    ], includeOwned: true);
    final online = routes(original.device, 16000);
    expect(DaemonModel.forMission(online, '比较交付', original), online.single);
    expect(
      DaemonModel.forMission(routes('different', 16000), '比较交付', original),
      isNull,
    );
    expect(
      DaemonModel.forMission(routes(original.device, 9000), '比较交付', original),
      isNull,
    );
    expect(DaemonModel.forMission(online, '[仅本机] 交付', original), isNull);
  });
  testWidgets(
    'source trail uses the actual graph when the final answer omits a branch',
    (t) async {
      Map node(String name, List<String> inputs, String body) => {
        'slot': name,
        'state': 'passed',
        'inputs': inputs,
        'output': body,
      };
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: MissionSources(
                steps: [
                  node('plan', [], '步骤'),
                  node('part_a', ['plan'], '甲'),
                  node('review', ['part_a'], '复核'),
                  node('final', ['review'], '结论 [fake]'),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.textContaining('未明确标注 review'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('mission-sources')));
      await t.pumpAndSettle();
      expect(find.text('[review] · 直接输入'), findsOneWidget);
      expect(find.text('[part_a] · 上游输入'), findsOneWidget);
      expect(find.textContaining('fake'), findsNothing);
    },
  );
}
