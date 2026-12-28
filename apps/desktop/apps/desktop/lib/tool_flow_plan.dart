import 'dart:convert';
import 'dart:math';

import 'src/rust/api/extensions.dart';
import 'src/rust/api/host.dart' show LocalSkillChoice, listLocalSkills;
import 'src/rust/api/studio.dart' show StudioToolScope, validateStudioToolScope;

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
    if (!_flow.hasMatch(input) && matches.isEmpty) {
      return null;
    }
    // Negation and compound qualifications require manual selection.
    if (_negative.hasMatch(input)) return const ToolFlowIntent([], false);
    return ToolFlowIntent([for (final m in matches) m.$2], summary);
  }
}

/// An offline inventory is not a connectivity check. The native host repeats
/// schema and grant checks when a user actually prepares or sends a call.
class FlowInventory {
  const FlowInventory(this.entries, this.skills);
  final List<FlowCapability> entries;
  final List<LocalSkillChoice> skills;

  static Future<FlowInventory> read(
    String handle,
    StudioToolScope scope,
  ) async {
    final rows = await flowCapabilities(handle: handle, scope: scope);
    final skills = await listLocalSkills(handle: handle);
    await validateStudioToolScope(handle: handle, scope: scope);
    return FlowInventory(
      rows,
      skills.where((s) => s.enabled && s.tools.isEmpty).toList(),
    );
  }

  List<ExtensionPlugin> get available => [
    for (final entry in entries)
      if (entry.reason == null && flowBinding(entry.plugin) != null)
        entry.plugin,
  ];

  LocalSkillChoice? get summary {
    final defaults = skills.where((s) => s.skillId == 'orange.text-summary');
    return defaults.length == 1 ? defaults.single : null;
  }

  String? problem(FlowCapability row) => switch (row.reason) {
    'disabled' => '插件未启用',
    'pairing' => '需重新配对',
    'permissions' => '未声明只读且不访问外部资源',
    'schema' => '不支持单字段文本输入',
    null when flowBinding(row.plugin) != null => null,
    _ => '无法核对输入规则',
  };

  ({List<FlowBinding> steps, List<String> issues}) suggest(
    ToolFlowIntent intent,
  ) {
    final steps = <FlowBinding>[];
    final issues = <String>[];
    for (final name in intent.names) {
      final rows = entries.where((r) => r.plugin.tool.name == name).toList();
      final matches = rows.where((r) => problem(r) == null).toList();
      if (matches.length == 1) {
        steps.add(flowBinding(matches.single.plugin)!);
      } else {
        final reason = matches.isNotEmpty
            ? '多个来源，请手选'
            : rows.isEmpty
            ? '未安装'
            : rows.map(problem).toSet().join('、');
        issues.add('${flowLabel(name)} · $reason');
      }
    }
    if (intent.summary && summary == null) issues.add('本机摘要模板 · 需手选或启用');
    return (steps: steps, issues: issues);
  }
}

extension FlowBudget on ExtensionFlow {
  bool get needsSummary =>
      state == 'ready' &&
      skillDigest != null &&
      steps.isNotEmpty &&
      completed == steps.length &&
      calls.length == completed;
  int get chargedFailures =>
      adjustments.where((a) => a.failedCall != null).length;
  int get usedCalls => calls.length + chargedFailures;
  int get callLimit =>
      steps.length + chargedFailures + (skillDigest == null ? 0 : 1);
  int get remainingPlugins =>
      steps.length - completed - (state == 'tool_error' ? 1 : 0);
  bool get canRevise =>
      const {'ready', 'tool_error'}.contains(state) &&
      remainingPlugins > 0 &&
      adjustments.length < 8;
  Set<String> get spentNames => {
    for (final step in steps.take(calls.length)) step.name,
    for (final item in adjustments)
      if (item.failedCall != null) item.previous.first.name,
  };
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
  'ready' when run.completed == run.steps.length => '等待本机摘要 · 可重新核对最后一步的原结果',
  'ready' => '待批准',
  'completed' => '已完成',
  'tool_error' => '插件报告失败，已停止',
  'cancelled' => '已结束',
  _ => '结果未确认，只能核对原调用',
};
