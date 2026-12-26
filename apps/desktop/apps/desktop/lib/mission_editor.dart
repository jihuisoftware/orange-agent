import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'owned_path.dart';
import 'src/rust/api/collaboration.dart';
import 'mission_planner.dart';
import 'mission_device_planner.dart';
import 'src/rust/api/owned_node.dart' show OwnedDevice;
import 'studio_routing.dart';
import 'mission_review.dart';
import 'chat_gateway.dart';

const roles = {'planner': '规划', 'writer': '起草', 'critic': '复核', 'editor': '定稿'};

class _Task {
  _Task(
    this.role,
    this.instruction,
    this.parents, {
    this.output,
    this.requiredText = '',
    this.forbidden = '',
    this.limit = 128,
    this.repair = false,
    this.quote,
  });
  String? output;
  String role, instruction, requiredText, forbidden;
  final Set<int> parents;
  int limit;
  bool repair;
  bool dartDeclaration = false;
  String get effectiveInstruction => role == "writer" && dartDeclaration
      ? dartWriterInstruction(instruction)
      : instruction;
  int? quote;
}

class MissionEditor extends StatefulWidget {
  const MissionEditor({
    super.key,
    required this.objective,
    required this.requiredText,
    required this.save,
    this.saveDevice,
    this.boundDevice,
    this.planningGateway,
    this.canPlan,
    required this.cancel,
    this.instructions = const [],
    this.source,
    this.editExisting = false,
  });
  final ChatGateway? planningGateway;
  final bool Function()? canPlan;
  final String objective, requiredText;
  final List<String> instructions;
  final MissionPlan? source;
  final bool editExisting;
  final Future<void> Function(MissionPlan) save;
  final Future<void> Function(MissionPlan, String)? saveDevice;
  final String? boundDevice;
  final VoidCallback cancel;
  @override
  State<MissionEditor> createState() => _Editor();
}

class _Editor extends State<MissionEditor> with WidgetsBindingObserver {
  Route<dynamic>? review;
  int generation = 0;

  Future<T?> _review<T>({
    required BuildContext context,
    required WidgetBuilder builder,
  }) async {
    final dialog = DialogRoute<T>(context: context, builder: builder);
    review = dialog;
    try {
      return await Navigator.of(context).push(dialog);
    } finally {
      if (identical(review, dialog)) review = null;
    }
  }

  void invalidate() {
    ++generation;
    final pending = review;
    review = null;
    if (pending != null) {
      scheduleMicrotask(() {
        if (pending.isActive) pending.navigator?.removeRoute(pending);
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    invalidate();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) invalidate();
  }

  final steps = <_Task>[];
  late String objective;
  bool auto = false, saving = false;
  bool codex = false, parallel = false;
  OwnedDevice? target;
  bool get onDevice => target != null || widget.boundDevice != null;
  int delay = 0, window = 86400, budget = 2048;
  String? error;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final p = widget.source;
    objective = p?.objective ?? widget.objective;
    codex = p?.engine != null;
    if (p != null) {
      loadTasks(p);
      budget = p.budget;
      window = p.windowSeconds;
      // Only editing the original unapproved draft restores its timing.
      // Copies are independent manual plans, even if the source ran automatically.
      if (widget.editExisting) {
        auto = p.automatic;
        delay = p.delaySeconds;
      }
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

  void loadTasks(MissionPlan p) {
    steps.clear();
    parallel = !onDevice && p.parallel == true;
    for (final a in p.assignments) {
      steps.add(
        _Task(
          a.role,
          a.instruction,
          {
            for (final ref in a.inputs)
              p.assignments.indexWhere((t) => t.slot == ref),
          },
          output: a.slot,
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
  }

  Future<OwnedDevice?> choosePeer(bool Function() current) async {
    final devices = (await widget.planningGateway!.devices())
        .where(DevicePlanDraft.eligible)
        .toList();
    if (!current() || !mounted) return null;
    if (devices.isEmpty) {
      throw const FormatException('没有已配对且默认使用 Qwen3.5 9B 的 GPU 设备。');
    }
    return _review<OwnedDevice>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('选择已配对的 9B 设备'),
        children: [
          for (final d in devices)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, d),
              child: Text(d.endpoint),
            ),
        ],
      ),
    );
  }

  Future<void> chooseExecution() async {
    final run = ++generation;
    bool current() =>
        mounted && generation == run && widget.canPlan?.call() == true;
    setState(() {
      saving = true;
      error = null;
    });
    try {
      final picked = await choosePeer(current);
      if (picked == null || !current()) return;
      setState(() {
        target = picked;
        codex = false;
        parallel = false;
        auto = false;
      });
    } on FormatException catch (e) {
      if (current()) setState(() => error = e.message);
    } catch (_) {
      if (current()) setState(() => error = '无法读取已配对设备，请检查设备状态。');
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Future<MissionPlan?> deviceProposal(
    String source,
    bool engine,
    bool Function() current,
  ) async {
    final api = widget.planningGateway!;
    if (ModelNeed.requiresLocal(source)) {
      throw const FormatException('目标仅限本机处理。');
    }
    final device = await choosePeer(current);
    if (!current() || device == null) return null;
    final draft = await DevicePlanDraft.prepare(
      api,
      device,
      source,
      steps.last.requiredText,
      engine,
      current,
    );
    try {
      if (!mounted || !current()) return null;
      final approved = await _review<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('核对设备分工请求'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${draft.review.destination} · Qwen3.5 9B · 最多 512 tokens',
                ),
                Text(engine ? '本机 Codex 已核对请求。' : '使用 Orange 发起请求。'),
                const Text('只发送以下文字。不附带文件、记忆或历史，不启动分支。'),
                SelectableText(draft.input.wire),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('仅批准本次分工请求'),
            ),
          ],
        ),
      );
      if (approved != true || !current()) return null;
      return await draft.confirm(current);
    } catch (_) {
      if (draft.submitted) {
        throw FormatException('未取得可用分工。请核对设备任务 ${draft.review.reviewId}，未重发。');
      }
      rethrow;
    } finally {
      await draft.discard();
    }
  }

  Future<void> decompose({bool useModel = false, bool device = false}) async {
    if (saving) return;
    if (objective.trim().isEmpty) {
      setState(() => error = '请先填写希望完成的目标。');
      return;
    }
    setState(() {
      saving = true;
      error = null;
    });
    try {
      final run = ++generation;
      final source = objective;
      final engine = codex;
      bool current() =>
          mounted &&
          generation == run &&
          source == objective &&
          engine == codex &&
          (!(useModel || device) || widget.canPlan?.call() == true);
      final plan = device
          ? await deviceProposal(source, engine, current)
          : useModel
          ? await MissionPlanner.propose(
              widget.planningGateway!,
              source,
              steps.last.requiredText,
              engine,
              current,
            )
          : await suggestMissionGraph(
              objective: objective,
              requiredText: steps.last.requiredText,
              codex: codex,
            );
      if (!mounted || !current() || plan == null) return;
      final yes = await _review<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('核对拆分结果'),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  plan.parallel == true ? '最多两个独立分支可同时执行。' : '目标包含先后关系，按顺序执行。',
                ),
                for (final a in plan.assignments) ...[
                  const SizedBox(height: 10),
                  Text(
                    '${roles[a.role]} · ${a.slot}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  Text(a.instruction),
                  if (a.inputs.isNotEmpty) Text('读取：${a.inputs.join("、")}'),
                ],
                const SizedBox(height: 12),
                Text(
                  device
                      ? '采用后只更新本机草稿。执行设备需另选，计划和每次外发分别批准。'
                      : useModel
                      ? '这是本机模型建议，采用后替换当前编辑中的步骤。保留原预算与时间设置，保存和执行仍需确认。'
                      : '采用后替换当前编辑中的步骤，保留预算和时间设置。尚未调用模型，也不会自动保存或执行。',
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('保留原步骤'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('采用这些步骤'),
            ),
          ],
        ),
      );
      if (current() && yes == true) setState(() => loadTasks(plan));
    } catch (e) {
      if (mounted) {
        setState(
          () => error = device
              ? (e is FormatException ? e.message : '未能核对设备授权或分工，原步骤已保留。')
              : useModel
              ? '未获得有效分工。请检查本机通用模型，或改用按目标拆分。原步骤已保留。'
              : '无法拆分该目标，请检查目标和验收文字的长度，原步骤已保留。',
        );
      }
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  bool get canBranch =>
      codex &&
      widget.source == null &&
      widget.instructions.isEmpty &&
      steps.map((t) => t.role).join(',') == 'planner,writer,critic,editor' &&
      steps[1].parents.length == 1 &&
      steps[1].parents.contains(0);

  void branch() {
    if (!canBranch) return;
    final writer = _Task('writer', '独立完成第二部分，说明依据与限制，不读取第一分支的输出。', {0});
    final critic = steps[2], editor = steps[3];
    restructure([steps[0], steps[1], writer, critic, editor]);
    // Keep existing instructions, output IDs and dependencies. Both
    // writers consume only the plan. The reviewer sees both artifacts.
    setState(() {
      critic.parents.addAll([1, 2]);
      editor.parents.addAll([1, 2, 3]);
    });
  }

  String slot(int i) => steps[i].output ?? 'step_${i + 1}';

  // Re-map dependencies by identity instead of reusing a numeric position.
  // A move that would make an input point forward is refused.
  void restructure(List<_Task> next) {
    final order = {for (final (i, item) in next.indexed) item: i};
    final names = {for (final (i, _) in steps.indexed) slot(i)};
    for (final (i, task) in steps.indexed) {
      final target = order[task];
      if (target == null) continue;
      for (final ref in task.parents) {
        final source = order[steps[ref]];
        if (source == null || source >= target) {
          setState(() => error = '步骤 ${i + 1} 依赖 ${slot(ref)}，请先调整这条依赖。');
          return;
        }
      }
    }
    setState(() {
      for (final (i, task) in steps.indexed) {
        if (!order.containsKey(task)) continue;
        task.output ??= slot(i);
        final refs = task.parents.map((j) => order[steps[j]]!).toList();
        task.parents
          ..clear()
          ..addAll(refs);
        if (task.quote case final j?) task.quote = order[steps[j]];
      }
      for (final (i, item) in next.indexed) {
        if (item.output != null) continue;
        var n = i + 1;
        while (names.contains('step_$n')) {
          n++;
        }
        item.output = 'step_$n';
        names.add(item.output!);
      }
      steps
        ..clear()
        ..addAll(next);
      error = null;
    });
  }

  void move(int i, int offset) {
    final next = steps.toList();
    next.insert(i + offset, next.removeAt(i));
    restructure(next);
  }

  String? dependencyIssue() {
    final needed = {steps.length - 1};
    for (var i = steps.length - 1; i >= 0; i--) {
      if (!needed.contains(i)) {
        return '步骤 ${i + 1} 的产出 ${slot(i)} 未接入定稿，请在后续步骤中选择它。';
      }
      needed.addAll(steps[i].parents);
    }
    return null;
  }

  Future<void> save() async {
    if (saving) return;
    if (onDevice &&
        [
          objective,
          for (final t in steps) ...[
            t.instruction,
            t.requiredText,
            t.forbidden,
          ],
        ].any(ModelNeed.requiresLocal)) {
      setState(() => error = ModelNeed.privateNotice);
      return;
    }
    if (objective.trim().isEmpty ||
        steps.any((t) => t.instruction.trim().isEmpty) ||
        steps.last.requiredText.trim().isEmpty ||
        steps.last.role != 'editor') {
      setState(() => error = '请填写目标和每步指令，最后一步选择定稿，并填写必须包含的文字。');
      return;
    }
    if (steps.any(
      (s) =>
          utf8
              .encode((codex ? s.effectiveInstruction : s.instruction).trim())
              .length >
          600,
    )) {
      setState(() => error = '每步指令含格式要求最多 600 字节，请精简。');
      return;
    }
    final problem = dependencyIssue();
    if (problem != null) {
      setState(() => error = problem);
      return;
    }
    final plan = MissionPlan(
      engine: codex ? 'codex' : null,
      parallel: parallel ? true : null,
      objective: widget.editExisting ? objective : objective.trim(),
      automatic: auto,
      budget: budget,
      delaySeconds: auto ? delay : 0,
      windowSeconds: window,
      assignments: [
        for (final (i, t) in steps.indexed)
          AgentAssignment(
            slot: slot(i),
            role: t.role,
            instruction: widget.editExisting
                ? (codex ? t.effectiveInstruction : t.instruction)
                : (codex ? t.effectiveInstruction : t.instruction).trim(),
            quoteInput: t.quote == null ? null : slot(t.quote!),
            inputs: t.parents.map(slot).toList(),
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
      final device = target;
      if (device == null) {
        await widget.save(plan);
      } else {
        await widget.saveDevice!(plan, device.peer);
      }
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
          spacing: 6,
          children: [
            IconButton(
              tooltip: '向上移动一步',
              icon: const Icon(Icons.arrow_upward),
              onPressed: i == 0 ? null : () => move(i, -1),
            ),
            IconButton(
              tooltip: '向下移动一步',
              icon: const Icon(Icons.arrow_downward),
              onPressed: i == steps.length - 1 ? null : () => move(i, 1),
            ),
            TextButton.icon(
              key: ValueKey('mission-insert-$i'),
              icon: const Icon(Icons.add),
              label: const Text('在此之前插入'),
              onPressed: steps.length >= 10
                  ? null
                  : () => restructure(
                      [...steps]..insert(i, _Task('writer', '', {})),
                    ),
            ),
            TextButton(
              key: ValueKey('mission-remove-$i'),
              onPressed: steps.length <= 2
                  ? null
                  : () => restructure([...steps]..removeAt(i)),
              child: const Text('移除这一步'),
            ),
          ],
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
        if (t.role == 'writer' && codex)
          CheckboxListTile(
            key: ValueKey('writer-dart-$i'),
            title: const Text('附加 Dart 表达式格式要求'),
            subtitle: t.dartDeclaration
                ? const Text(dartDeclarationFormat)
                : null,
            value: t.dartDeclaration,
            onChanged: saving
                ? null
                : (v) => setState(() => t.dartDeclaration = v == true),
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
                  label: Text(
                    '${j + 1} · ${roles[steps[j].role]} · ${slot(j)}',
                  ),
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
          title: Text(onDevice ? '检查未通过时可另行批准纠正一次' : '检查未通过时允许自动纠正一次'),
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
          Text(
            widget.editExisting ? '编辑协作草稿' : '新建协作目标',
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const Text('各角色只读取目标、自己的指令和指定产出。所有分支需汇入最后一步。保存后还需批准。'),
          if (widget.boundDevice != null)
            Text('执行设备 · ${widget.boundDevice}，逐步预览并确认发送。')
          else if (!widget.editExisting && widget.saveDevice != null)
            ListTile(
              key: const ValueKey('mission-execution'),
              contentPadding: EdgeInsets.zero,
              leading: Icon(onDevice ? Icons.devices : Icons.computer),
              title: Text(
                onDevice
                    ? '执行位置 · Qwen3.5 9B · ${target!.endpoint}'
                    : '执行位置 · 本机',
              ),
              subtitle: Text(
                onDevice
                    ? 'Orange 手动逐步执行，每次发送前核对完整内容。'
                    : '也可改用自有 9B 设备，切换后使用 Orange 逐步执行。',
              ),
              trailing: TextButton(
                onPressed: saving
                    ? null
                    : onDevice
                    ? () => setState(() => target = null)
                    : chooseExecution,
                child: Text(onDevice ? '改用本机' : '选择设备'),
              ),
            ),
          if (!onDevice &&
              (const bool.fromEnvironment('ORANGE_CODEX_PREVIEW') ||
                  widget.source?.engine != null))
            SwitchListTile(
              key: const ValueKey('mission-codex'),
              contentPadding: EdgeInsets.zero,
              title: const Text('本机 Codex 协作'),
              subtitle: Text(
                codex
                    ? '每步使用独立的临时上下文，仅读取声明的文本，不运行命令或读写项目。'
                    : '默认使用 Orange。引擎与模型会随计划一起确认。',
              ),
              value: codex,
              onChanged: (value) => setState(() => codex = value),
            ),
          if (canBranch)
            TextButton.icon(
              key: const ValueKey('mission-split'),
              onPressed: branch,
              icon: const Icon(Icons.account_tree_outlined),
              label: const Text('增加独立分支，分五步协作'),
            ),
          field(
            'objective',
            '希望完成什么？',
            objective,
            (s) => objective = s,
            multi: true,
          ),
          OutlinedButton.icon(
            key: const ValueKey('mission-decompose'),
            onPressed: decompose,
            icon: const Icon(Icons.account_tree_outlined),
            label: const Text('按目标拆分并预览'),
          ),
          if (widget.planningGateway != null)
            ListTile(
              key: const ValueKey('mission-plan-device'),
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.devices_outlined),
              title: const Text('让自有 9B 设备建议分工'),
              subtitle: const Text('先选择设备并核对外发内容。仅起草计划，不改变执行位置。'),
              onTap: saving ? null : () => decompose(device: true),
            ),
          if (widget.planningGateway != null)
            ListTile(
              contentPadding: EdgeInsets.zero,
              key: const ValueKey('mission-plan-model'),
              title: const Text('让本机模型建议分工'),
              subtitle: const Text(
                '只发送当前目标。格式有误可纠正一次，最多两次本机调用，每次 512 tokens。只预览，不执行。',
              ),
              leading: const Icon(Icons.auto_awesome_outlined),
              onTap: saving ? null : () => decompose(useModel: true),
            ),
          if (!onDevice)
            SwitchListTile(
              key: const ValueKey('mission-parallel'),
              contentPadding: EdgeInsets.zero,
              title: const Text('并行处理独立分支'),
              subtitle: const Text('最多两个已满足前置条件的起草步骤。共用本机模型和总预算，每个分支只看自己的输入。'),
              value: parallel,
              onChanged: (v) => setState(() => parallel = v),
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
                    : () => restructure([
                        ...steps,
                        _Task('editor', '', {steps.length - 1}, limit: 256),
                      ]),
              ),
              TextButton(
                onPressed: steps.length <= 2
                    ? null
                    : () => restructure([...steps]..removeLast()),
                child: const Text('移除最后一步'),
              ),
            ],
          ),
          const Divider(),
          Text('首次执行最多 $reserved tokens，含纠正最多 $ceiling tokens。'),
          Wrap(
            spacing: 16,
            runSpacing: 6,
            children: [
              choice('budget', '总输出预算', budget, {
                if (widget.source case final p?) p.budget: '${p.budget} tokens',
                for (final n in [256, 512, 1024, 2048, 4096, 8192])
                  n: '$n tokens',
              }, (v) => budget = v),
              choice('window', '可执行时长', window, {
                if (widget.source case final p?)
                  p.windowSeconds: '${p.windowSeconds} 秒',
                3600: '1 小时',
                86400: '24 小时',
                604800: '7 天',
                2592000: '30 天',
              }, (v) => window = v),
            ],
          ),
          if (!onDevice)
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
              if (widget.source case final p?)
                p.delaySeconds: '${p.delaySeconds} 秒',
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
                child: Text(widget.editExisting ? '保存修改并重新核对' : '保存并核对计划'),
              ),
              TextButton(onPressed: widget.cancel, child: const Text('放弃编辑')),
            ],
          ),
        ],
      ),
    );
  }
}
