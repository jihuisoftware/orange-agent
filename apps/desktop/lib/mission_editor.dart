import 'package:flutter/material.dart';

import 'src/rust/api/collaboration.dart';

const roles = {'planner': '规划', 'writer': '起草', 'critic': '复核', 'editor': '定稿'};

class _Task {
  _Task(
    this.role,
    this.instruction,
    this.parents, {
    this.requiredText = '',
    this.forbidden = '',
    this.limit = 128,
    this.repair = false,
    this.quote,
  });
  String role, instruction, requiredText, forbidden;
  final Set<int> parents;
  int limit;
  bool repair;
  int? quote;
}

class MissionEditor extends StatefulWidget {
  const MissionEditor({
    super.key,
    required this.objective,
    required this.requiredText,
    required this.save,
    required this.cancel,
    this.instructions = const [],
    this.source,
  });
  final String objective, requiredText;
  final List<String> instructions;
  final MissionPlan? source;
  final Future<void> Function(MissionPlan) save;
  final VoidCallback cancel;
  @override
  State<MissionEditor> createState() => _Editor();
}

class _Editor extends State<MissionEditor> {
  final steps = <_Task>[];
  late String objective;
  bool auto = false, saving = false;
  int delay = 0, window = 86400, budget = 2048;
  String? error;
  @override
  void initState() {
    super.initState();
    final p = widget.source;
    objective = p?.objective ?? widget.objective;
    if (p != null) {
      for (final a in p.assignments) {
        steps.add(
          _Task(
            a.role,
            a.instruction,
            {
              for (final ref in a.inputs)
                p.assignments.indexWhere((t) => t.slot == ref),
            },
            requiredText: a.requiredText,
            forbidden: a.forbiddenText,
            limit: a.limit,
            repair: a.repairOnce,
            quote: a.quoteInput == null
                ? null
                : p.assignments.indexWhere((e) => e.slot == a.quoteInput),
          ),
        );
      }
      budget = p.budget;
      window = p.windowSeconds;
      // Copied goals never inherit scheduled execution authority.
      return;
    }
    if (widget.instructions.isEmpty) {
      steps.addAll([
        _Task('planner', '提炼目标、约束和要点，不补充未经确认的事实。', {}),
        _Task('writer', '围绕目标写一份简短的初稿。', {0}),
        _Task('critic', '独立列出这项任务容易遗漏的要点及风险。', {0}),
        _Task(
          'editor',
          '综合初稿和复核意见，只输出最终文本。',
          {1, 2},
          limit: 256,
          requiredText: widget.requiredText,
        ),
      ]);
    } else {
      for (final (i, s) in widget.instructions.indexed) {
        steps.add(_Task(i == 0 ? 'planner' : 'writer', s, {if (i > 0) i - 1}));
      }
      final end = steps.length - 1;
      steps.add(_Task('critic', '核对上一步是否符合目标，指出需要修正的内容。', {end}));
      steps.add(
        _Task(
          'editor',
          '结合上游文本与复核意见输出最终文本。',
          {end, end + 1},
          limit: 256,
          requiredText: widget.requiredText,
        ),
      );
    }
  }

  String slot(int i) => 'step_${i + 1}';
  Future<void> save() async {
    if (saving) return;
    if (objective.trim().isEmpty ||
        steps.any((t) => t.instruction.trim().isEmpty) ||
        steps.last.requiredText.trim().isEmpty ||
        steps.last.role != 'editor') {
      setState(() => error = '请填写目标和每步指令，最后一步选择定稿，并填写必须包含的文字。');
      return;
    }
    final plan = MissionPlan(
      objective: objective.trim(),
      automatic: auto,
      budget: budget,
      delaySeconds: auto ? delay : 0,
      windowSeconds: window,
      assignments: [
        for (final (i, t) in steps.indexed)
          AgentAssignment(
            slot: slot(i),
            role: t.role,
            instruction: t.instruction.trim(),
            quoteInput: t.quote == null ? null : slot(t.quote!),
            inputs: (t.parents.toList()..sort()).map(slot).toList(),
            requiredText: t.requiredText.trim(),
            forbiddenText: t.forbidden.trim(),
            limit: t.limit,
            repairOnce: t.repair,
          ),
      ],
    );
    setState(() {
      error = null;
      saving = true;
    });
    try {
      await widget.save(plan);
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Widget field(
    String id,
    String label,
    String value,
    ValueChanged<String> set, {
    bool multi = false,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: TextFormField(
      key: ValueKey('mission-$id'),
      initialValue: value,
      minLines: multi ? 2 : 1,
      maxLines: multi ? 5 : 1,
      autocorrect: false,
      enableSuggestions: false,
      onChanged: set,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
      ),
    ),
  );
  Widget choice<T>(
    String id,
    String label,
    T value,
    Map<T, String> values,
    ValueChanged<T> set,
  ) => SizedBox(
    width: 188,
    child: DropdownButtonFormField<T>(
      key: ValueKey('mission-$id'),
      initialValue: value,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: [
        for (final e in values.entries)
          DropdownMenuItem(
            value: e.key,
            child: Text(e.value, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: (v) {
        if (v != null) setState(() => set(v));
      },
    ),
  );
  Widget assignment(int i, _Task t) => Padding(
    key: ObjectKey(t),
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(),
        Text(
          '步骤 ${i + 1} · ${slot(i)}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            choice('role-$i', '角色', t.role, roles, (v) => t.role = v),
            choice('limit-$i', '输出上限', t.limit, {
              for (final n in [64, 128, 256, 512]) n: '$n tokens',
            }, (v) => t.limit = v),
          ],
        ),
        field(
          'task-$i',
          '角色指令',
          t.instruction,
          (s) => t.instruction = s,
          multi: true,
        ),
        if (i > 0) ...[
          const Text('允许读取的上游产出 · 不选则独立执行，最多四项'),
          Wrap(
            spacing: 6,
            runSpacing: 5,
            children: [
              for (int j = 0; j < i; j++)
                FilterChip(
                  key: ValueKey('mission-dep-$i-$j'),
                  label: Text('${j + 1} · ${roles[steps[j].role]}'),
                  selected: t.parents.contains(j),
                  onSelected: !t.parents.contains(j) && t.parents.length >= 4
                      ? null
                      : (v) => setState(() {
                          if (v) {
                            t.parents.add(j);
                          } else {
                            t.parents.remove(j);
                            if (t.quote == j) t.quote = null;
                          }
                        }),
                ),
            ],
          ),
          if (t.parents.isNotEmpty)
            DropdownButtonFormField<int>(
              key: ValueKey('mission-quote-$i-${t.parents.join("-")}'),
              initialValue: t.quote ?? -1,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '必须完整引用的上游文本'),
              items: [
                const DropdownMenuItem(value: -1, child: Text('不要求原文引用')),
                for (final j in t.parents)
                  DropdownMenuItem(
                    value: j,
                    child: Text('步骤 ${j + 1} · ${roles[steps[j].role]}'),
                  ),
              ],
              onChanged: (v) => setState(() => t.quote = v == -1 ? null : v),
            ),
        ],
        field(
          'must-$i',
          i == steps.length - 1 ? '最终文本必须包含（必填）' : '必须包含的文字（可选）',
          t.requiredText,
          (v) => t.requiredText = v,
        ),
        field('avoid-$i', '不得包含的文字（可选）', t.forbidden, (v) => t.forbidden = v),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('检查未通过时允许自动纠正一次'),
          value: t.repair,
          onChanged: (v) => setState(() => t.repair = v!),
        ),
      ],
    ),
  );
  @override
  Widget build(BuildContext context) {
    final reserved = steps.fold<int>(0, (v, t) => v + t.limit);
    final ceiling = steps.fold<int>(
      reserved,
      (v, t) => v + (t.repair ? t.limit : 0),
    );
    return AbsorbPointer(
      absorbing: saving,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('新建协作目标', style: Theme.of(context).textTheme.titleLarge),
          const Text('每个角色单独调用本机模型，只读取目标和指定产出。所有分支需汇入最后一步。保存后还需单独批准。'),
          field(
            'objective',
            '希望完成什么？',
            objective,
            (s) => objective = s,
            multi: true,
          ),
          for (final (i, t) in steps.indexed) assignment(i, t),
          Wrap(
            spacing: 12,
            children: [
              TextButton.icon(
                icon: const Icon(Icons.add),
                label: const Text('添加一步'),
                onPressed: steps.length >= 10
                    ? null
                    : () => setState(
                        () => steps.add(
                          _Task('editor', '', {steps.length - 1}, limit: 256),
                        ),
                      ),
              ),
              TextButton(
                onPressed: steps.length <= 2
                    ? null
                    : () => setState(() => steps.removeLast()),
                child: const Text('移除最后一步'),
              ),
            ],
          ),
          const Divider(),
          Text('首次执行最多 $reserved tokens，含自动纠正最多 $ceiling tokens。'),
          Wrap(
            spacing: 16,
            runSpacing: 6,
            children: [
              choice('budget', '总输出预算', budget, {
                for (final n in [256, 512, 1024, 2048, 4096, 8192])
                  n: '$n tokens',
              }, (v) => budget = v),
              choice('window', '可执行时长', window, {
                3600: '1 小时',
                86400: '24 小时',
                604800: '7 天',
                2592000: '30 天',
              }, (v) => window = v),
            ],
          ),
          SwitchListTile(
            key: const ValueKey('mission-auto'),
            contentPadding: EdgeInsets.zero,
            title: const Text('到时间后自动执行'),
            subtitle: const Text('只在桌面位于前台且原模型可用时启动下一步。切换页面仍会执行，退出后保留进度。'),
            value: auto,
            onChanged: (v) => setState(() => auto = v),
          ),
          if (auto)
            choice('delay', '批准后等待', delay, {
              0: '立即',
              10: '10 秒',
              60: '1 分钟',
              3600: '1 小时',
              86400: '1 天',
            }, (v) => delay = v),
          const SizedBox(height: 12),
          if (reserved > budget)
            const Text('预算不足以覆盖每步的首次执行。')
          else if (ceiling > budget)
            const Text('预算不足时会跳过纠正，保留其余步骤的首次执行额度。'),
          if (error != null) Text(error!),
          Wrap(
            spacing: 10,
            children: [
              FilledButton(
                onPressed: reserved > budget || saving ? null : save,
                child: const Text('保存并核对计划'),
              ),
              TextButton(onPressed: widget.cancel, child: const Text('放弃编辑')),
            ],
          ),
        ],
      ),
    );
  }
}
