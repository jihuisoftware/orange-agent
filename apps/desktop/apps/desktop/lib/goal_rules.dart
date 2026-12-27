import 'dart:convert';

import 'package:flutter/material.dart';

import 'src/rust/api/goals.dart' show GoalRules;

String goalIssueLabel(String code, [GoalRules? rules]) {
  final split = code.split(':');
  final slot = split.length == 2 ? int.tryParse(split.last) : null;
  final name =
      rules != null && slot != null && slot > 0 && slot <= rules.fields.length
      ? '「${rules.fields[slot - 1]}」'
      : '第 ${slot ?? "?"} 项';
  return switch (split.first) {
    'keyword' => '缺少必含文字',
    'forbidden' => '含有禁用文字',
    'minimum' => '非空白字符数不足',
    'json' => '需要单个 JSON 对象，顶层键不能重复',
    'field' => '字段$name缺失或为空',
    'section' => '章节$name缺少标题或正文',
    _ => '未通过检查',
  };
}

String goalRulesSummary(GoalRules r, {bool guidedDevice = false}) => [
  if (r.format == 'json') 'JSON 非空字段 ${r.fields.join("、")}',
  if (r.format == 'markdown') 'Markdown 章节 ${r.fields.join("、")}',
  if (r.minimumChars > 0) '至少 ${r.minimumChars} 个非空白字符',
  if (r.forbidden.isNotEmpty) '禁用「${r.forbidden}」',
  if (r.repairOnce) guidedDevice ? '自有设备纠正一次，需另行批准' : '本机允许纠正一次',
].join(' · ');

class GoalRulesDialog extends StatefulWidget {
  const GoalRulesDialog({
    super.key,
    required this.initial,
    required this.criterion,
    required this.save,
  });
  final GoalRules? initial;
  final String criterion;
  final ValueChanged<GoalRules?> save;
  @override
  State<GoalRulesDialog> createState() => _Rules();
}

class _Rules extends State<GoalRulesDialog> {
  late String format = widget.initial?.format ?? 'text';
  late bool repair = widget.initial?.repairOnce ?? false;
  late final names = TextEditingController(
    text: widget.initial?.fields.join('\n') ?? '',
  );
  late final forbidden = TextEditingController(
    text: widget.initial?.forbidden ?? '',
  );
  late final minimum = TextEditingController(
    text: '${widget.initial?.minimumChars ?? 0}',
  );
  String? error;
  @override
  void dispose() {
    names.dispose();
    minimum.dispose();
    forbidden.dispose();
    super.dispose();
  }

  void apply() {
    final min = int.tryParse(minimum.text.trim());
    final blocked = forbidden.text.trim();
    final fields = format == 'text'
        ? <String>[]
        : const LineSplitter()
              .convert(names.text)
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty)
              .toList();
    if (min == null || min < 0 || min > 512) {
      setState(() => error = '最少字符数应为 0 至 512 的整数。');
      return;
    }
    if (format != 'text' &&
        (fields.isEmpty ||
            fields.length > 6 ||
            fields.toSet().length != fields.length ||
            fields.any((s) => utf8.encode(s).length > 48))) {
      setState(() => error = '请填写 1 至 6 项，每项不重复且不超过 48 字节。');
      return;
    }
    if (utf8.encode(blocked).length > 96 ||
        blocked.isNotEmpty &&
            (widget.criterion.contains(blocked) ||
                fields.any((s) => s.contains(blocked)))) {
      setState(() => error = '禁用文字不能超过 96 字节，且不能与必填内容冲突。');
      return;
    }
    if (fields.isEmpty &&
        min == 0 &&
        blocked.isEmpty &&
        widget.criterion.isEmpty) {
      setState(() => error = '请至少设置一项检查条件。');
      return;
    }
    widget.save(
      GoalRules(
        format: format,
        fields: fields,
        minimumChars: min,
        forbidden: blocked,
        repairOnce: repair,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('定稿检查'),
    scrollable: true,
    content: SizedBox(
      width: 460,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('只检查最终回答。检查通过后仍需你核对内容。'),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            children: [
              for (final (id, label) in const [
                ('text', '文本'),
                ('json', 'JSON'),
                ('markdown', 'Markdown'),
              ])
                ChoiceChip(
                  label: Text(label),
                  selected: format == id,
                  onSelected: (_) => setState(() {
                    format = id;
                    error = null;
                  }),
                ),
            ],
          ),
          if (format != 'text')
            TextField(
              key: const ValueKey('rules-names'),
              controller: names,
              minLines: 2,
              maxLines: 6,
              decoration: InputDecoration(
                labelText: format == 'json' ? '必填的顶层字段，每行一个' : '必填章节名，每行一个',
                helperText: format == 'json'
                    ? '值不能为 null、空白、空数组或空对象'
                    : '用 # 至 ###### 标题，每节须有正文',
              ),
            ),
          TextField(
            key: const ValueKey('rules-minimum'),
            controller: minimum,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: '最少非空白字符数，0 表示不限'),
          ),
          TextField(
            key: const ValueKey('rules-forbidden'),
            controller: forbidden,
            decoration: const InputDecoration(labelText: '禁用文字（可选，按原文匹配）'),
          ),
          SwitchListTile(
            key: const ValueKey('rules-correction'),
            contentPadding: EdgeInsets.zero,
            title: const Text('允许本机纠正一次'),
            value: repair,
            subtitle: const Text(
              '最终回答检查未通过时，把失败原因和原稿交给同一本机模型，最多增加一次调用。结果不明时停止。',
            ),
            onChanged: (v) => setState(() => repair = v),
          ),
          Text(repair ? '启用后只能在本机执行。' : '设备计划不自动纠正。逐步执行时可另行选择并批准一次设备纠正。'),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      if (widget.initial != null)
        TextButton(
          onPressed: () => widget.save(null),
          child: const Text('移除额外检查'),
        ),
      FilledButton(
        key: const ValueKey('rules-save'),
        onPressed: apply,
        child: const Text('保存检查条件'),
      ),
    ],
  );
}
