import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/session_lesson.dart';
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
