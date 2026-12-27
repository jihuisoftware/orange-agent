import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/digest_calendar.dart';

void main() {
  final now = DateTime(2026, 12, 25, 10, 30);
  int unix(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
  test('exact finite windows cross weekends, years and noon', () {
    final s = DigestCalendar.parse('每个工作日上午9点半，整理交付风险，共3次', now: now, count: 3);
    expect(s.instruction, '整理交付风险');
    expect(s.times, [
      for (final d in [28, 29, 30]) unix(DateTime(2026, 12, d, 9, 30)),
    ]);
    expect(DigestCalendar.parse('每周五下午2:15 汇总工时', now: now, count: 2).times, [
      unix(DateTime(2026, 12, 25, 14, 15)),
      unix(DateTime(2027, 1, 1, 14, 15)),
    ]);
    expect(
      DigestCalendar.parse('每天 12:00 总结', now: now, count: 1).times.single,
      unix(DateTime(2026, 12, 25, 12)),
    );
    expect(DigestCalendar.parse('每隔 2 小时生成摘要', now: now, count: 2).times, [
      unix(now) + 7200,
      unix(now) + 14400,
    ]);
  });
  test(
    'no silent defaults for ambiguous, unbounded or unsupported schedules',
    () {
      for (final raw in [
        '每月8日摘要',
        '每周三摘要',
        '每周一、三 09:00 汇总',
        '每天25点摘要',
        '每天 9:00 然后每隔1小时汇总',
        '每隔0分钟汇总',
        '每小时整理，共6次',
        '每周三 8:00',
        '每隔 2 小时，下午 5 点整理',
      ]) {
        expect(
          () => DigestCalendar.parse(raw, now: now, count: 2),
          throwsFormatException,
          reason: raw,
        );
      }
      expect(
        () => DigestCalendar.parse('每周三 8:00 总结', now: now, count: 7),
        throwsFormatException,
      );
    },
  );
}
