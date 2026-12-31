import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/assistant_model.dart';
import 'package:orange_desktop/owned_path.dart';

import 'chat_gateway_test.dart' show Fixture, device;

void main() {
  test('local planner only receives the explicit goal and checks authority at dispatch', () async {
    final fixture = Fixture();
    const reply = '{"steps":[{"tool":"database"}]}';
    fixture.answer.complete(reply);
    final runner = AssistantModel(fixture, title: 'fixture', localId: 'local');
    final prompt = planningMessage(
      '统计会话',
      folder: false,
      desktop: true,
      code: false,
    );
    int checks = 0;
    final result = await runner.ask(
      prompt,
      live: () => true,
      check: () async {
        checks++;
      },
    );
    expect(result, reply);
    expect(checks, 2);
    expect(fixture.localInput!.wire, prompt);
    expect(fixture.localInput!.history, isEmpty);
    expect(prompt, isNot(contains('code 诊断')));
    expect(prompt, isNot(contains('files 在授权目录')));
  });
  test(
    'remote planner stops before model call when content is local only',
    () async {
      final fixture = Fixture();
      final runner = AssistantModel(
        fixture,
        device: device,
        path: OwnedPath.lan,
        title: 'fixture',
      );
      await expectLater(
        runner.ask('[仅本机] 统计订单', live: () => true, check: () async {}),
        throwsFormatException,
      );
      expect(fixture.sent, 0);
    },
  );
}
