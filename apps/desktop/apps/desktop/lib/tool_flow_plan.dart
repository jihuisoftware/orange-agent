import 'dart:convert';
import 'dart:math';

import 'src/rust/api/extensions.dart';

/// Offline recognition produces only capability names, never plugin arguments.
/// Tool descriptions and file contents do not participate in planning.
class ToolFlowIntent {
  const ToolFlowIntent(this.names, this.summary);
  final List<String> names;
  final bool summary;

  static final _rules = {
    'text_metrics': RegExp(
      r'字数统计|统计.{0,5}(?:字数|字符|行数|字节)|文字统计|文本统计|\b(?:text_metrics|word count|count (?:words|lines))\b',
      caseSensitive: false,
    ),
    'markdown_tasks': RegExp(
      r'(?:markdown|md)\s*(?:的)?(?:清单|待办|任务)|(?:提取|整理|检查|列出).{0,4}待办|\b(?:markdown_tasks|markdown tasks)\b',
      caseSensitive: false,
    ),
    'csv_profile': RegExp(
      r'csv\s*(?:表头|列|空值|检查|分析|概况)|(?:检查|核对|分析).{0,4}csv|\b(?:csv_profile|csv profile|check csv)\b',
      caseSensitive: false,
    ),
    'calendar_events': RegExp(
      r'日历事件|提取日程|查看日程|解析日历|\b(?:calendar_events|calendar events|icalendar)\b',
      caseSensitive: false,
    ),
  };
  static final _skill = RegExp(
    r'摘要|总结|归纳|\bsummari[sz]e\b',
    caseSensitive: false,
  );
  static final _flow = RegExp(
    r'工作流|编排|工具流程|自动化|workflow',
    caseSensitive: false,
  );
  static final _negative = RegExp(
    r'不要|禁止|不用|跳过|无需|别用|do not|without',
    caseSensitive: false,
  );
  static ToolFlowIntent? suggest(String input) {
    if (input.length > 4096) return null;
    final matches = <(int, String)>[];
    for (final rule in _rules.entries) {
      final match = rule.value.firstMatch(input);
      if (match != null) matches.add((match.start, rule.key));
    }
    matches.sort((a, b) => a.$1.compareTo(b.$1));
    final summary = _skill.hasMatch(input);
    if (!_flow.hasMatch(input) &&
        matches.length < 2 &&
        !(matches.isNotEmpty && summary)) {
      return null;
    }
    // Negation and compound qualifications require manual selection.
    if (_negative.hasMatch(input)) return const ToolFlowIntent([], false);
    return ToolFlowIntent([for (final m in matches) m.$2], summary);
  }
}

String freshFlowId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

String flowLabel(String name) => switch (name) {
  'text_metrics' => '统计字数和行数',
  'markdown_tasks' => '提取 Markdown 待办',
  'csv_profile' => '检查 CSV 表头和空值',
  'calendar_events' => '提取日历事件',
  _ => name,
};

/// The native host additionally checks closed-world and non-destructive
/// declarations against the full pinned descriptor and validates the input.
FlowBinding? flowBinding(ExtensionPlugin plugin) {
  final t = plugin.tool;
  if (!plugin.enabled || !t.readOnlyHint || t.assetType != null) return null;
  final Object? schema;
  try {
    schema = jsonDecode(t.inputSchema);
  } on FormatException {
    return null;
  }
  if (schema is! Map || schema['additionalProperties'] != false) return null;
  final props = schema['properties'], fields = schema['required'];
  if (props is! Map ||
      props.length != 1 ||
      fields is! List ||
      fields.length != 1) {
    return null;
  }
  final name = props.keys.single;
  final desc = props[name];
  if (name is! String ||
      !RegExp(r'^[A-Za-z0-9_]{1,64}$').hasMatch(name) ||
      fields.single != name ||
      desc is! Map ||
      desc['type'] != 'string') {
    return null;
  }
  return FlowBinding(
    pin: t.pin,
    revision: plugin.revision,
    name: t.name,
    field: name,
  );
}

String flowState(ExtensionFlow run) => switch (run.state) {
  'ready' when run.completed == run.steps.length => '等待本机摘要 · 需原窗口的临时结果',
  'ready' => '待批准',
  'completed' => '已完成',
  'tool_error' => '插件报告失败，已停止',
  'cancelled' => '已结束',
  _ => '结果未确认，只能核对原调用',
};
