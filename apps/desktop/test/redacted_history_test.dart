import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

import 'redacted_terminal_test.dart' show RedactedCommands, terminalFixture;

void main() {
  test('reopening redacted history uses only its matching summary and never publishes source text', () async {
    final commands = RedactedCommands()..hidden = true;
    final c = terminalFixture(commands);
    RunSummary summary(String id) => RunSummary(
      runId: id,
      workspaceId: 'fixture-workspace',
      phase: 'completed',
      steps: 3,
      invocations: 2,
      active: true,
    );
    await c.load(
      commands.id,
      reopen: true,
      expectedWorkspace: 'fixture-workspace',
      observedSummary: summary('unrelated'),
    );
    expect(c.active, isTrue);
    expect(c.view, isNull);
    await c.load(
      commands.id,
      reopen: true,
      expectedWorkspace: 'fixture-workspace',
      observedSummary: summary(commands.id),
    );
    expect(c.active, isFalse);
    expect(c.view, isNull);
    expect(commands.starts, isEmpty);
    c.dispose();
  });
}
