import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/run_input_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/thread_commands.dart';

import 'thread_transport_test.dart' show ThreadFixture, selected;

class InputFixture extends ThreadFixture implements RunInputCommands {
  bool lose = true, denied = false;
  final queries = <String>[];
  @override
  Future<RunInputReceipt> inputStatus(
    HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
  ) async {
    queries.add(id);
    return RunInputReceipt(id, receiptState);
  }

  String receiptState = 'queued';
  Completer<RunInputPage>? delayed;
  final sent = <({String id, String text})>[];
  @override
  Future<RunInputReceipt> queueInput(
    HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
    String text,
  ) async {
    sent.add((id: id, text: text));
    if (denied) {
      throw const BridgeError(
        code: 'HOST_FORBIDDEN',
        correlationId: 'withdrawn',
      );
    }
    if (lose) {
      lose = false;
      throw StateError('lost after commit');
    }
    return RunInputReceipt(id, receiptState);
  }

  @override
  Future<RunInputPage> inputHistory(
    HostWorkspaceRef scope,
    String thread,
    String run, {
    String? before,
  }) async {
    if (delayed != null) {
      return delayed!.future;
    }
    if (denied) {
      throw const BridgeError(
        code: 'HOST_FORBIDDEN',
        correlationId: 'withdrawn',
      );
    }
    return RunInputPage(
      sent.isEmpty ? [] : [RunInputReceipt(sent.first.id, receiptState)],
      null,
    );
  }
}

Future<void> panel(
  WidgetTester tester,
  InputFixture cmd, {
  String phase = 'tools_pending',
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ListView(
          children: [
            RunInputPanel(
              key: const ValueKey('selection'),
              commands: cmd,
              scope: selected,
              run: 'run-a',
              phase: phase,
              knownThread: 'thread:a',
            ),
          ],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'unconfirmed input keeps its ID and text, and terminal refresh shows only the receipt',
    (tester) async {
      final cmd = InputFixture();
      await panel(tester, cmd);
      await tester.tap(find.text('追加运行指令'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, '下一步指令'),
        'my private update',
      );
      await tester.tap(find.text('加入队列'));
      await tester.pumpAndSettle();
      expect(find.text('查询原指令'), findsOneWidget);
      await tester.tap(find.text('查询原指令'));
      await tester.pumpAndSettle();
      expect(cmd.sent, hasLength(1));
      expect(cmd.sent.single.text, 'my private update');
      expect(cmd.queries, [cmd.sent.single.id]);
      expect(find.text('已排队'), findsOneWidget);
      cmd.receiptState = 'applied';
      await panel(tester, cmd, phase: 'completed');
      expect(find.text('已进入模型步骤'), findsOneWidget);
      expect(find.text('my private update'), findsNothing);
      expect(find.widgetWithText(TextField, '下一步指令'), findsNothing);
    },
  );
  testWidgets(
    'revocation clears the old editor and ignores a late successful history page',
    (tester) async {
      final cmd = InputFixture()..lose = false;
      await panel(tester, cmd);
      cmd.delayed = Completer<RunInputPage>();
      await tester.tap(find.text('追加运行指令'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, '下一步指令'),
        'hidden after withdrawal',
      );
      cmd.denied = true;
      await tester.tap(find.text('加入队列'));
      await tester.pumpAndSettle();
      cmd.delayed!.complete(
        const RunInputPage([
          RunInputReceipt('old-private-id', 'applied'),
        ], null),
      );
      await tester.pumpAndSettle();
      expect(find.text('hidden after withdrawal'), findsNothing);
      expect(find.text('old-private-id'), findsNothing);
      expect(find.text('追加运行指令'), findsNothing);
    },
  );
}
