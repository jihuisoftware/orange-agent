import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/invocation_usage_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

import 'thread_transport_test.dart' show selected;

import 'package:orange_desktop/invocation_usage.dart';

class UsageFixture implements InvocationUsageCommands {
  bool refused = false;
  final outcome = Completer<InvocationUsage>();
  @override
  Future<String> locateThread(HostWorkspaceRef scope, String run) async {
    if (refused) throw const FormatException('withdrawn');
    return 'thread';
  }

  @override
  Future<InvocationPage> invocationPage(
    HostWorkspaceRef scope,
    String thread,
    String run,
    UsageCursor? cursor,
  ) async => (ids: ['inv-one'], next: null, historical: 0);
  @override
  Future<InvocationUsage> invocationUsage(
    HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
  ) => outcome.future;
}

void main() {
  testWidgets(
    'metadata disappears on lost authority and a closed view discards a late reply',
    (tester) async {
      final fixture = UsageFixture();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: InvocationUsagePanel(
              commands: fixture,
              scope: selected,
              run: 'r',
            ),
          ),
        ),
      );
      await tester.tap(find.text('模型调用用量'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('inv-one'));
      await tester.pump();
      await tester.tap(find.text('模型调用用量'));
      fixture.outcome.complete((
        id: 'inv-one',
        purpose: 'primary',
        root: 'r',
        segment: '0',
        attempt: '1',
        factId: 'a' * 64,
        basis: 'private_local',
        input: '8',
        output: '4',
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining('输入 8'), findsNothing);
      await tester.tap(find.text('模型调用用量'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('inv-one'));
      await tester.pumpAndSettle();
      expect(find.textContaining('输入 8'), findsOneWidget);
      fixture.refused = true;
      await tester.tap(find.text('刷新调用记录'));
      await tester.pumpAndSettle();
      expect(find.textContaining('输入 8'), findsNothing);
      expect(find.text('inv-one'), findsNothing);
      expect(find.text('无法读取此工作区的调用记录。'), findsOneWidget);
    },
  );
  const target = {'thread_id': 't', 'run_id': 'r'};
  final native = {
    'fact_id': 'a' * 64,
    'sequence': '0',
    'aggregation': 'final_cumulative',
    'input_tokens': '9007199254740993',
    'output_tokens': '4',
  };
  final r = {
    'run_id': 'r',
    'root_run': 'parent',
    'invocation_id': 'i',
    'owner': 'desktop-local-profile-v1',
    'state': 'committed',
    'attempt': '1',
    'segment': '0',
    'purpose': 'continuation',
    'price_version': null,
    'billing_basis': 'private_local',
    'usage': native,
  };
  InvocationUsage read(Map row) =>
      decodeInvocationUsage({'target': target, 'receipt': row}, 't', 'r', 'i');
  test(
    'confirmed token counts keep integer precision, absence remains unknown',
    () {
      expect(read(r).input, '9007199254740993');
      expect(read({...r, 'usage': null}).input, isNull);
      for (final delta in [
        {'owner': 'another'},
        {'invocation_id': 'other'},
        {'run_id': 'other'},
        {'price_version': 'cloud'},
        {'state': 'unknown'},
        {
          'usage': {...native, 'sequence': '1'},
        },
        {
          'usage': {...native, 'output_tokens': '18446744073709551616'},
        },
      ]) {
        expect(() => read({...r, ...delta}), throwsFormatException);
      }
    },
  );
  test(
    'uses one dispatch per invocation, paginates against the same frozen view',
    () {
      final e = {
        'event_name': 'model.dispatched',
        'invocation_id': 'i',
        'seq': '9007199254740993',
      };
      final next = {
        'target': target,
        'after': '9007199254740994',
        'through': '9007199254740997',
      };
      final page = {
        'target': target,
        'events': [
          e,
          {...e, 'event_name': 'model.committed', 'seq': '9007199254740994'},
        ],
        'next_page': next,
      };
      final result = decodeInvocationPage(page, 't', 'r', null);
      expect(result.ids, ['i']);
      expect(result.next?.through, '9007199254740997');
      expect(
        () => decodeInvocationPage(
          {
            ...page,
            'target': {'thread_id': 't', 'run_id': 'other'},
          },
          't',
          'r',
          null,
        ),
        throwsFormatException,
      );
      expect(
        () => decodeInvocationPage(
          {
            ...page,
            'next_page': {...next, 'after': '0'},
          },
          't',
          'r',
          null,
        ),
        throwsFormatException,
      );
      expect(
        () => decodeInvocationPage(page, 't', 'r', (
          after: '1',
          through: '9007199254740998',
        )),
        throwsFormatException,
      );
      expect(
        decodeInvocationPage(
          {
            'target': target,
            'events': [
              {...e, 'invocation_id': null},
            ],
            'next_page': null,
          },
          't',
          'r',
          null,
        ).historical,
        1,
      );
    },
  );
}
