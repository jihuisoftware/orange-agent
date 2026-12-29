import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/studio_context.dart';

StudioTurn turn(
  String text, {
  String reply = '已收到',
  String protocol = 'chat_completions',
  List<int> refs = const [],
}) => StudioTurn(
  question: text,
  answer: reply,
  usage: StudioUsage(
    elapsedMs: 5,
    selection: StudioContext(
      protocol: protocol,
      ordinals: Uint32List.fromList(refs),
      outputLimit: 256,
    ),
  ),
);

void main() {
  final history = [
    turn('约束：部署地区=日本'),
    turn('决定：桌面=Flutter'),
    turn('待办：合并=确认测试'),
    ...List.generate(11, (i) => turn('第 $i 次修改')),
  ];
  test('automatic local window retains original relevant turns and recent messages within budget', () {
    final choices = TurnChoices();
    final plan = choices.plan(history, '桌面部署地区在哪里');
    expect(plan.valid, isTrue);
    expect(plan.retained, [1, 2]);
    expect(plan.selection.ordinals, [1, 2, 9, 10, 11, 12, 13, 14]);
    expect(plan.bytes, lessThanOrEqualTo(choices.inputLimit));
    choices.togglePin(history, 5);
    expect(
      choices.plan(history, '桌面部署').selection.ordinals,
      containsAll([1, 2, 5, 13, 14]),
    );
    choices.focusHistory = false;
    expect(choices.plan(history, '桌面部署').retained, isEmpty);
  });
  test('manual selection and device planning never acquire automatic historical anchors', () {
    final choices = TurnChoices();
    expect(choices.plan(history, '部署', remote: true).retained, isEmpty);
    choices.manual = {8};
    expect(choices.plan(history, '部署').selection.ordinals, [8]);
    choices.recentSource = 'owned:peer:9b';
    choices.useRecentDevice(true);
    expect(choices.plan(history, '部署').selection.ordinals, isEmpty);
  });
  test(
    'exclude superseded, revoked, oversized and privately derived facts',
    () {
      final current = [...history, turn('约束：部署地区=美国')];
      expect(
        TurnChoices().plan(current, '部署地区').selection.ordinals,
        isNot(contains(1)),
      );
      expect(
        TurnChoices().plan([...history, turn('之前的要求已取消')], '部署地区').retained,
        isEmpty,
      );
      for (final previous in [
        [turn('约束：部署地区=日本', reply: 'a' * 3000)],
        [turn('约束：部署地区=日本', reply: '[仅本机] 口令')],
        [
          turn('[仅本机] 隐私'),
          turn('约束：部署地区=日本', refs: [1]),
        ],
        [turn('约束：部署地区=日本'), turn('切到设备', protocol: 'owned:peer:9b')],
      ]) {
        final rows = [...previous, ...history.skip(3)];
        expect(TurnChoices().plan(rows, '部署地区').retained, isEmpty);
      }
    },
  );
}
