import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/session_lesson.dart';
import 'package:orange_desktop/studio_routing.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';

StudioTurn turn(
  String answer, {
  String protocol = 'responses',
  List<int> refs = const [],
}) => StudioTurn(
  question: '如何部署模型？',
  answer: answer,
  usage: StudioUsage(
    selection: StudioContext(
      ordinals: Uint32List.fromList(refs),
      protocol: protocol,
      outputLimit: 256,
    ),
    elapsedMs: 3,
  ),
);
StudioSession session(List<StudioTurn> turns, {bool pending = false}) =>
    StudioSession(
      head: SessionHead(
        id: 'session-01',
        projectId: 'personal',
        revision: 'v',
        title: 'sample',
        pinned: false,
        archived: false,
        updatedUnix: '10',
        turnCount: turns.length,
        hasDraft: false,
        unconfirmed: pending,
      ),
      draft: '',
      turns: turns,
    );

void main() {
  test('an indirect summary retains privacy without restricting an unrelated branch', () {
    final history = [
      turn('【仅本机】草稿'),
      turn('建议先查看原文。'),
      turn('建议先总结。', refs: [1, 2]),
      turn('建议先执行复测。', refs: [3]),
      turn('建议先查看清单。', refs: [2]),
      turn('建议先核对。', refs: [6]),
      turn('建议检查重复项。', refs: [2, 2]),
    ];
    for (final n in [3, 4, 6, 7]) {
      expect(ModelNeed.restrictedHistory(history, [n]), isTrue);
      expect(SessionLesson.from(session(history), n - 1), isNull);
    }
    expect(ModelNeed.restrictedHistory(history, [5]), isFalse);
    expect(SessionLesson.from(session(history), 4)?.excerpt, '建议先查看清单。');
  });
  test(
    'keeps full actionable sentences once, byte-bounded and in original order',
    () {
      const line = '先验证显存。';
      final memory = SessionLesson.from(
        session([turn('$line$line随后运行测试。\n${"部署模型" * 200}。\n避免重复启动服务。')]),
        0,
      );
      expect(memory?.excerpt, '先验证显存。\n随后运行测试。\n避免重复启动服务。');
      expect(memory?.ordinal, 1);
      expect(utf8.encode(memory!.excerpt).length, lessThanOrEqualTo(720));
    },
  );
  test('discard sensitive, incomplete, mixed and out-of-range sources', () {
    final local = turn('建议先运行测试。');
    final remote = turn('建议先运行测试。', protocol: 'owned:test');
    expect(SessionLesson.from(session([remote]), 0), isNull);
    expect(
      SessionLesson.from(
        session([
          remote,
          turn('建议先验证。', refs: [1]),
        ]),
        1,
      ),
      isNull,
    );
    expect(SessionLesson.from(session([local], pending: true), 0), isNull);
    expect(SessionLesson.from(session([turn('先记录密钥。')]), 0), isNull);
    expect(SessionLesson.from(session([local]), 1), isNull);
    expect(
      SessionLesson.from(
        session([
          turn('建议先验证。', refs: [1]),
        ]),
        0,
      ),
      isNull,
    );
  });
}
