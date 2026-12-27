import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/digest_panel.dart';

void main() {
  testWidgets(
    'deferred replies stay visible across progress, switching and removal',
    (t) async {
      t.view.physicalSize = const Size(1100, 1700);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final ops = <String>[];
      var removed = false;
      Future<String> call(String profile, String? instance, String raw) async {
        final cmd = jsonDecode(raw);
        final op = cmd['op'] as String;
        ops.add(op);
        if (op == 'answer') {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        final value = switch (op) {
          'status' => {'owned': true, 'suspended': false},
          'digests' => [
            if (!removed)
              {
                'id': 'A',
                'revision': 'r',
                'name': 'local',
                'phase': 'completed',
                'reserved': 256,
                'budget': 256,
                'schedule': {
                  'files': ['a.md', 'b.md'],
                  'times': [2, 62],
                  'mode': 'series',
                  'instruction': 'summary',
                },
                'occurrences': [
                  for (int i = 1; i >= 0; i--)
                    {
                      'job': 'job$i',
                      'slot': i,
                      'phase': 'done',
                      'due': i * 60 + 2,
                    },
                ],
              },
          ],
          'answer' => {'job': cmd['job'], 'answer': 'verified ${cmd["job"]}'},
          _ => throw StateError(op),
        };
        return jsonEncode({
          'version': 1,
          'instance': 'instance',
          'value': value,
        });
      }

      Finder key(String id) => find.byKey(ValueKey(id));
      await t.pumpWidget(
        MaterialApp(
          home: DigestPanel(profile: 'test', send: call),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(key('digest-plan-A'));
      await t.pumpAndSettle();
      for (final n in [1, 0]) {
        await t.tap(key('digest-answer-job$n'));
        await t.pump();
        await t.pump(const Duration(milliseconds: 220));
        await t.pumpAndSettle();
        expect(key('digest-result-job$n'), findsOneWidget);
        expect(find.text('verified job$n'), findsOneWidget);
        expect(find.text('verified job${1 - n}'), findsNothing);
      }
      removed = true;
      await t.pump(const Duration(seconds: 7));
      await t.pump();
      expect(find.textContaining('verified'), findsNothing);
      expect(ops.where((op) => op == 'answer'), hasLength(2));
      expect(ops.toSet(), {'status', 'digests', 'answer'});
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
