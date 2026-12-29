import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/daemon_missions.dart';
import 'package:orange_desktop/memory_purpose.dart';

void main() {
  test('only conflicting values of the same fact require a choice', () {
    final kinds = [
      'GPU=16G',
      'gpu：24G',
      'memory=32G',
    ].map((s) => memoryBucket('constraint', s)).toList();
    final selected = <int>{0, 2};
    expect(chooseMemorySource(selected, 1, (i) => kinds[i]), isTrue);
    expect(selected, {1, 2});
    expect(memoryBucket('todo', 'release='), isNull);
    expect(memoryBucket('decision', 'a=${"界" * 80}'), isNull);
  });

  testWidgets(
    'lost delegation reply only permits lookup and a failed branch requires a separate replan approval',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1024, 1060);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final operations = <String>[];
      Map plan(String state) => {
        'id': 'm',
        'revision': 'r',
        'model': 'fixture',
        'objective': '定价',
        'state': state,
        'spent': 40,
        'budget': 1024,
        'conflicts': [],
        'steps': [
          for (final role in ['proposal', 'audit', 'final'])
            {
              'slot': role,
              'inputs': role == 'final' ? ['proposal', 'audit'] : [],
              'instruction': '核对',
              'limit': 128,
              'required': '依据',
              'state': role == 'proposal' ? 'passed' : 'waiting',
              'attempts': 1,
            },
        ],
      };
      Future<String> send(String profile, String? instance, String raw) async {
        expect(instance, 'owner');
        final cmd = jsonDecode(raw) as Map;
        operations.add(cmd['op'] as String);
        Object value;
        switch (cmd['op']) {
          case 'delegated_missions':
            value = [];
          case 'preview_mission':
            value = {'ticket': 'one', 'plan': plan('draft')};
          case 'delegate_mission':
            expect(cmd['ticket'], 'one');
            throw StateError('lost response');
          case 'inspect_mission':
            expect(cmd['id'], 'm');
            value = plan('failed');
          case 'control_mission':
            if (cmd['action'] == 'preview_replan') {
              expect(cmd.containsKey('proof'), isFalse);
              value = {...plan('paused'), 'proof': 'new'};
            } else {
              expect(cmd['action'], 'apply_replan');
              expect(cmd['proof'], 'new');
              value = plan('paused');
            }
          default:
            throw StateError('unexpected request');
        }
        return jsonEncode({'version': 1, 'instance': 'owner', 'value': value});
      }

      await t.pumpWidget(
        MaterialApp(
          home: DaemonMissions(
            profile: 'private',
            instance: 'owner',
            send: send,
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField), '定价');
      await t.pump();
      Future<void> tap(String label) async {
        final button = find.text(label);
        await t.ensureVisible(button);
        await t.pumpAndSettle();
        await t.tap(button);
        await t.pumpAndSettle();
      }

      await tap('预览分工和预算');
      expect(operations, ['delegated_missions', 'preview_mission']);
      await tap('批准并委托后台执行');
      expect(find.byType(TextField), findsNothing);
      await tap('核对原任务');
      await tap('预览失败步骤重排');
      expect(find.text('继续原计划'), findsNothing);
      await tap('批准调整，保持暂停');
      expect(find.text('继续原计划'), findsOneWidget);
      expect(operations, [
        'delegated_missions',
        'preview_mission',
        'delegate_mission',
        'inspect_mission',
        'control_mission',
        'control_mission',
      ]);
    },
  );
}
