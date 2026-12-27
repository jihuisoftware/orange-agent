/// Parse a narrow, human-readable recurrence locally. The daemon receives
/// only the reviewed UTC instants, never free-form scheduling instructions.
class DigestCalendar {
  const DigestCalendar._(this.times, this.instruction, this.label);
  final List<int> times;
  final String instruction, label;
  static const horizon = Duration(days: 31);
  static final _interval = RegExp(r'每(?:隔)?\s*(\d{1,5})?\s*(分钟|小时)');
  static final _day = RegExp(r'每天|每日|每个?工作日|每(?:周|星期)\s*[一二三四五六日天]');
  static final _clock = RegExp(
    r'^(?:的)?\s*(清晨|早上|上午|中午|下午|傍晚|晚上)?\s*(\d{1,2})\s*(?:[：:](\d{1,2})|[点时](?:(半)|(\d{1,2})分?)?)',
  );
  static final _limit = RegExp(r'(?:共|连续)\s*(\d+)\s*次');
  static final _unsupported = RegExp(
    r'每月|每季度|每年|每秒|每晚|每早|每周末|every\b|daily\b|weekly\b|明天|后天|下周|从.+起|直到|\d月\d|UTC|GMT|时区|节假日',
    caseSensitive: false,
  );

  static String stamp(int seconds) {
    final d = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
    String n(int value) => value.toString().padLeft(2, '0');
    return '${d.year}-${n(d.month)}-${n(d.day)} ${n(d.hour)}:${n(d.minute)}:${n(d.second)}';
  }

  static DigestCalendar parse(
    String raw, {
    required DateTime now,
    required int count,
  }) {
    final source = raw.trim();
    if (count < 1 || count > 30) throw const FormatException('请选择 1 至 30 次。');
    if (_unsupported.hasMatch(source)) {
      throw const FormatException('请用每天、工作日、每周几或每隔几分钟、几小时来描述时间。');
    }
    final limits = _limit.allMatches(source).toList();
    if (limits.length > 1 ||
        limits.isNotEmpty && int.parse(limits.single[1]!) != count) {
      throw const FormatException('要求中的次数与当前计划不符，请核对次数或文件数量。');
    }
    final text = source.replaceAll(_limit, '');
    final interval = _interval.allMatches(text).toList(),
        day = _day.allMatches(text).toList();
    if (interval.length + day.length != 1) {
      throw const FormatException('请输入一个明确的周期，例如“每天 9:00 汇总进度”或“每隔 2 小时整理待办”。');
    }
    final entries = <DateTime>[];
    String instruction, label;
    if (interval.isNotEmpty) {
      final m = interval.single;
      final minutes = int.parse(m[1] ?? '1') * (m[2] == '小时' ? 60 : 1);
      if (minutes < 1 || minutes > 10080) {
        throw const FormatException('间隔需在 1 分钟和 7 天之间。');
      }
      label = '每隔 $minutes 分钟';
      instruction = text.replaceRange(m.start, m.end, '');
      for (var i = 1; i <= count; i++) {
        entries.add(now.add(Duration(minutes: i * minutes)));
      }
    } else {
      final m = day.single;
      final clock = _clock.firstMatch(text.substring(m.end));
      if (clock == null) {
        throw const FormatException('请写明时间，例如“每周一上午 9 点汇总本周进度”。');
      }
      var hour = int.parse(clock[2]!);
      final minute = clock[4] != null
          ? 30
          : int.parse(clock[3] ?? clock[5] ?? '0');
      final part = clock[1];
      if (part != null && (hour < 1 || hour > 12)) {
        throw const FormatException('带上午或下午时请用 1 至 12 点。');
      }
      if (const {'下午', '晚上', '傍晚', '中午'}.contains(part) && hour != 12) {
        hour += 12;
      }
      if (const {'上午', '清晨', '早上'}.contains(part) && hour == 12) hour = 0;
      if (hour > 23 || minute > 59) {
        throw const FormatException('时间无效，请检查小时和分钟。');
      }
      final cadence = m[0]!.replaceAll(' ', '');
      final weekdays = cadence.endsWith('工作日');
      final weekly = cadence.startsWith('每周') || cadence.startsWith('每星期');
      final dow = weekly
          ? '一二三四五六日'.indexOf(
                  cadence.substring(cadence.length - 1).replaceAll('天', '日'),
                ) +
                1
          : null;
      label = text.substring(m.start, m.end + clock.end).trim();
      instruction = text.replaceRange(m.start, m.end + clock.end, '');
      for (var i = 0; i <= 32 && entries.length < count; i++) {
        final candidate = DateTime(
          now.year,
          now.month,
          now.day + i,
          hour,
          minute,
        );
        if (weekdays && candidate.weekday > 5 ||
            dow != null && candidate.weekday != dow) {
          continue;
        }
        if (candidate.hour != hour || candidate.minute != minute) {
          throw const FormatException('出现本地时区不存在的时刻，请选择其他时间。');
        }
        if (candidate.isAfter(now)) entries.add(candidate);
      }
    }
    instruction = instruction.replaceAll(RegExp(r'^[\s，,；。]+|[\s，,；。]+$'), '');
    if (instruction.isEmpty ||
        RegExp(
          r'每(?:天|日|周|月|隔|星期)|\d+\s*(?:点|时|[：:]\d)|[一二三四五六]、[一二三四五六]|\d+\s*次',
        ).hasMatch(instruction)) {
      throw const FormatException('请只写一个周期和具体的摘要要求。');
    }
    if (entries.length != count || entries.last.isAfter(now.add(horizon))) {
      throw const FormatException('所有时刻须在未来 31 天内，请减少次数或缩短周期。');
    }
    final seconds = entries
        .map((e) => e.millisecondsSinceEpoch ~/ 1000)
        .toList(growable: false);
    return DigestCalendar._(seconds, instruction, label);
  }
}
