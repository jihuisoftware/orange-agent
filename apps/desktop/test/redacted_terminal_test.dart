import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/agent_controller.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

import 'agent_panel_test.dart' show FixtureCommands;

class RedactedCommands extends FixtureCommands {
  bool hidden = false;
  @override
  Future<AgentRunView> inspect(String request) async {
    if (hidden) {
      throw const BridgeError(
        code: 'RUN_SOURCE_UNAVAILABLE',
        correlationId: 'source-changed',
      );
    }
    return state('completed', steps: 3, text: 'previous private source');
  }
}

AgentController terminalFixture(RedactedCommands cmd) {
  final c = AgentController(cmd, serviceDirectory: () async => 'local');
  c.model = const ModelConnectionView(
    modelId: 'fixture-model',
    displayName: 'fixture',
    contextTokens: 4096,
    verification: 'fixture',
  );
  return c;
}

void main() {
  test('a completed run can lose its source without locking a separately authorized next request', () async {
    final commands = RedactedCommands();
    final c = terminalFixture(commands);
    await c.load(commands.id);
    expect(c.view?.finalText, 'previous private source');
    expect(c.active, isFalse);
    commands.hidden = true;
    await c.load(commands.id);
    expect(c.view, isNull);
    expect(c.active, isFalse);
    expect(c.error, isNot(contains('previous private source')));
    await c.start('fixture-workspace', 'separate new instruction');
    expect(commands.starts.single.prompt, 'separate new instruction');
    expect(commands.events, isNot(contains('approve')));
    c.dispose();
  });
  test(
    'a hidden pending or unknown run never borrows another run terminal status',
    () async {
      final commands = RedactedCommands();
      final c = terminalFixture(commands);
      await c.load(commands.id);
      commands.id = 'other-run';
      c.runId = commands.id;
      for (final phase in [
        'ready',
        'tools_pending',
        'model_pending',
        'recovery_required',
      ]) {
        c.view = commands.state(phase);
        c.hideContent();
        expect(c.view, isNull);
        expect(c.active, isTrue);
        await c.start('fixture-workspace', 'unauthorized replacement');
      }
      expect(commands.starts, isEmpty);
      c.dispose();
    },
  );
}
