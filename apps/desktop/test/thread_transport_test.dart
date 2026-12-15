import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/agent_controller.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/thread_choice.dart';
import 'package:orange_desktop/thread_commands.dart';

import 'agent_panel_test.dart' show FixtureCommands;

const selected = HostWorkspaceRef(
  workspaceId: 'fixture-workspace',
  permissionVersion: 'v1',
  sessionToken: 'selected',
);

class ThreadFixture extends FixtureCommands implements ThreadCommands {
  final requests =
      <({String run, String? thread, String prompt, String token})>[];
  String found = 'thread:previous';
  bool loseResponse = true;
  @override
  Future<String> locateThread(HostWorkspaceRef scope, String run) async =>
      found;
  @override
  Future<AgentRunView> startThreadRun(
    HostWorkspaceRef scope,
    String? thread,
    String run,
    String prompt,
  ) async {
    requests.add((
      run: run,
      thread: thread,
      prompt: prompt,
      token: scope.sessionToken,
    ));
    id = run;
    if (loseResponse) {
      loseResponse = false;
      throw StateError('lost response');
    }
    return state('completed', text: 'confirmed');
  }
}

void main() {
  test('a lost reply only reads the original Run under the bound thread and workspace', () async {
    final cmd = ThreadFixture();
    final controller = AgentController(
      cmd,
      serviceDirectory: () async => 'local',
    );
    addTearDown(controller.dispose);
    controller.model = await cmd.connect('local');
    await controller.start(
      'fixture-workspace',
      'one authorized request',
      threadWorkspace: selected,
      thread: 'thread:previous',
    );
    expect(controller.startUnconfirmed, isTrue);
    cmd.found = 'thread:wrong';
    await controller.checkStart();
    expect(controller.startUnconfirmed, isTrue);
    expect(controller.view, isNull);
    cmd.found = 'thread:previous';
    await controller.checkStart();
    expect(cmd.requests, hasLength(1));
    final original = cmd.requests.single;
    expect(cmd.inspected, [original.run, original.run]);
    expect(original.prompt, 'one authorized request');
    expect(original.token, selected.sessionToken);
    expect(controller.knownThread(selected, original.run), original.thread);
    expect(cmd.events.where((e) => e == 'advance'), isEmpty);
    expect(cmd.requests.last.thread, 'thread:previous');
    expect(cmd.starts, isEmpty);
    expect(controller.startUnconfirmed, isFalse);
    await controller.start(
      'another-workspace',
      'wrong workspace',
      threadWorkspace: selected,
    );
    await controller.start(
      'fixture-workspace',
      'unsupported capability',
      allowQuestions: true,
      threadWorkspace: selected,
    );
    expect(cmd.requests, hasLength(1));
  });
  testWidgets('only an authorized named thread is offered for continuation', (
    tester,
  ) async {
    final cmd = ThreadFixture();
    String? chosen;
    Future<void> display(String token) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ThreadChoice(
              key: ValueKey(token),
              commands: cmd,
              scope: HostWorkspaceRef(
                workspaceId: 'fixture-workspace',
                permissionVersion: 'v1',
                sessionToken: token,
              ),
              run: 'before',
              selected: chosen,
              onChange: (v) => chosen = v,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await display('first');
    await tester.tap(find.byType(CheckboxListTile));
    expect(chosen, 'thread:previous');
    cmd.found = 'legacy:before';
    await display('new');
    expect(find.byType(CheckboxListTile), findsNothing);
  });
}
