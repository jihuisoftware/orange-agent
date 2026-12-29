import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/daemon_device_step.dart';
import 'package:orange_desktop/daemon_missions.dart';
import 'package:orange_desktop/owned_model.dart';

const endpoint = 'https://127.0.0.1:40000';
final target = 'peer-${"1" * 64}';
Map<String, dynamic> plan(String state) => {
  'id': 'original',
  'revision': 'revision',
  'objective': '比较报价',
  'device': true,
  'state': state,
  'model': 'Qwen3.5 9B',
  'budget': 1024,
  'spent': 0,
  'conflicts': [],
  'steps': [
    {
      'slot': 'proposal',
      'inputs': [],
      'instruction': '准备方案',
      'required': '方案',
      'attempts': 0,
      'limit': 128,
      'state': 'ready',
    },
  ],
};
Map<String, dynamic> review() => {
  'id': 'original',
  'revision': 'revision',
  'ticket': 'a' * 64,
  'question': '准备报价方案',
  'limit': 128,
  'endpoint': endpoint,
  'path': '局域网',
  'model_sha256': LocalWeights.nine,
  'backend': 'nvidia-llama.cpp',
  'expires': (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60).toString(),
};

void main() {
  test('step consent binds the exact revision, device class, expiry, and remaining step limit', () {
    final row = plan('active');
    expect(DaemonDeviceStep.review(review(), row).limit, 128);
    for (final change in [
      {'id': 'different'},
      {'revision': 'other'},
      {'model_sha256': LocalWeights.large},
      {'expires': '0'},
      {'limit': 256},
      {'path': ''},
      {'question': '[仅本机] 不要外发'},
    ]) {
      expect(
        () => DaemonDeviceStep.review({...review(), ...change}, row),
        throwsFormatException,
      );
    }
  });
  testWidgets(
    'plan does not send, lost device approval is inspected not replayed',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1160, 1150);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final ops = <String>[];
      Future<String> send(String profile, String? instance, String raw) async {
        final cmd = jsonDecode(raw) as Map;
        final op = cmd['op'] as String;
        ops.add(op);
        Object result;
        switch (op) {
          case 'delegated_missions':
            result = [];
          case 'models':
            expect(cmd['include_owned'], isTrue);
            result = [
              {
                'name': 'Ubuntu',
                'target': target,
                'available': true,
                'directory': {
                  'model_sha256': LocalWeights.nine,
                  'availability': 'idle',
                  'context_tokens': 4096,
                  'free_mib': 16000,
                  'path_label': '局域网',
                  'device': {
                    'peer': 'private',
                    'endpoint': endpoint,
                    'device': 'test',
                    'model_sha256': LocalWeights.nine,
                    'backend': 'nvidia-llama.cpp',
                    'state': 'ready',
                  },
                },
              },
            ];
          case 'preview_device_mission':
            expect(cmd['target'], target);
            result = {
              'plan': plan('draft'),
              'ticket': 'preview',
              'target': target,
            };
          case 'delegate_mission':
            result = plan('active');
          case 'review_mission_step':
            result = review();
          case 'confirm_mission_step':
            expect(cmd, {
              'op': op,
              'id': 'original',
              'revision': 'revision',
              'ticket': 'a' * 64,
            });
            throw StateError('lost receipt');
          case 'inspect_mission':
            result = plan('uncertain');
          case 'sync_mission_step':
            result = plan('review');
          default:
            throw StateError(op);
        }
        return jsonEncode({
          'version': 1,
          'instance': instance,
          'value': result,
        });
      }

      await t.pumpWidget(
        MaterialApp(
          home: DaemonMissions(
            profile: 'test',
            instance: 'one',
            send: send,
            owned: true,
            local: false,
          ),
        ),
      );
      await t.pumpAndSettle();
      Future<void> tap(String k) async {
        final el = find.byKey(ValueKey(k));
        await t.ensureVisible(el);
        await t.pumpAndSettle();
        await t.tap(el);
        await t.pumpAndSettle();
      }

      await t.enterText(find.byType(TextField), '比较报价');
      await tap('daemon-mission-devices');
      await tap('daemon-mission-peer-$target');
      await tap('mission-daemon-confirm');
      expect(ops.last, 'delegate_mission');
      expect(find.text('准备报价方案'), findsNothing);
      await tap('daemon-device-review');
      expect(
        find.byKey(const ValueKey('daemon-device-payload')),
        findsOneWidget,
      );
      await tap('daemon-device-send');
      await t.tap(find.text('核对原任务'));
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('daemon-device-review')), findsNothing);
      await tap('daemon-device-sync');
      expect(ops, [
        'delegated_missions',
        'models',
        'preview_device_mission',
        'delegate_mission',
        'review_mission_step',
        'confirm_mission_step',
        'inspect_mission',
        'sync_mission_step',
      ]);
      expect(find.text('确认验收'), findsOneWidget);
    },
  );
}
