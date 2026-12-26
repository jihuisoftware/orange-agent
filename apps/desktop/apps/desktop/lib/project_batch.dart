// The panel only requests model turns and returns editable drafts. Native
// authority, the revision, and the reservation ledger are rechecked per step.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'chat_gateway.dart';
import 'codex_repair_loop.dart';
import 'mission_review.dart';
import 'src/rust/api/collaboration.dart';
import 'project_suggestion.dart';
import 'src/rust/api/checks.dart';
import 'src/rust/api/host.dart';
import 'src/rust/api/studio.dart';

typedef RepairDraft = Map<String, ({String before, String after})>;

class ProjectBatch extends StatefulWidget {
  const ProjectBatch({
    super.key,
    required this.gateway,
    required this.task,
    required this.paths,
    required this.rejected,
    required this.onDraft,
    this.onAgent,
  });
  final ChatGateway gateway;
  final ProjectRepairRequest task;
  final List<String> paths;
  final bool rejected;
  final ValueChanged<RepairDraft> onDraft;
  final ValueChanged<CodexRepairPlan>? onAgent;
  @override
  State<ProjectBatch> createState() => _BatchState();
}

class _BatchState extends State<ProjectBatch> with WidgetsBindingObserver {
  CodexRepairPlan? plan;
  List<MissionSummary>? comparisons;
  List<StudioAttachment> excerpts = [];
  List<String> originals = [];
  List<String> goals = [];
  int epoch = 0;
  bool busy = false, pausing = false, generating = false;
  String? message, request;
  int? correction;
  String revised = '', objective = '';
  bool live(int n) => mounted && n == epoch;
  bool get canPlan => widget.paths.length >= 2 && widget.paths.length <= 6;
  bool validGoal(String value) =>
      value.trim().isNotEmpty && utf8.encode(value.trim()).length <= 240;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  void clear(ChatGateway gateway) {
    epoch++;
    final active = request;
    request = null;
    if (active != null) {
      unawaited(
        gateway.cancelLocal(active).catchError((Object _) {
          // A stale one-use model ticket may already be retired. Recovery
          // always loads the durable state, never a late widget result.
        }),
      );
    }
    comparisons = null;
    plan = null;
    objective = "";
    excerpts = [];
    originals = [];
    goals = [];
    busy = pausing = generating = false;
    correction = null;
    revised = '';
    message = null;
  }

  @override
  void didUpdateWidget(ProjectBatch old) {
    super.didUpdateWidget(old);
    if (old.task != widget.task ||
        old.gateway.handle != widget.gateway.handle ||
        jsonEncode(old.paths) != jsonEncode(widget.paths)) {
      clear(old.gateway);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && mounted) {
      setState(() => clear(widget.gateway));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    clear(widget.gateway);
    super.dispose();
  }

  Future<CodexRepairPlan?> command(
    String action, {
    int index = 0,
    List<CodexRepairChoice> choices = const [],
    String? model,
    String? ticket,
    String? goal,
  }) => codexRepairBatch(
    handle: widget.gateway.handle,
    command: CodexRepairCommand(
      context: goal == null
          ? widget.task
          : ProjectRepairRequest(
              scope: widget.task.scope,
              project: widget.task.project,
              session: widget.task.session,
              reviewed: widget.task.reviewed,
              objective: goal,
            ),
      action: action,
      revision: plan?.revision ?? '',
      choices: choices,
      index: index,
      modelId: model,
      requestId: ticket,
    ),
  );

  Future<void> run(Future<void> Function(int) op) async {
    if (busy) return;
    final n = ++epoch;
    setState(() {
      comparisons = null;
      busy = true;
      message = null;
      pausing = false;
    });
    try {
      await op(n);
    } catch (e) {
      if (!live(n)) return;
      final code = e is BridgeError ? e.code : '';
      clear(widget.gateway);
      setState(() {
        message = switch (code) {
          'AGENT_AMBIGUOUS' || 'AGENT_SCOPE' => repairStop(e),
          'PROJECT_GOAL_BUDGET' => '已达调用上限。请核对已保存的计划。',
          'CHAT_MODEL_CHANGED' => '模型与原计划不同，请重新连接原模型。',
          'MODEL_NOT_CONFIGURED' || 'TXT_MODEL_UNAVAILABLE' => '请先连接本机通用模型。',
          'CODEX_UNAVAILABLE' => '无法启动已核验的 Codex，未切换引擎。请先恢复原计划核对次数。',
          'DESK_DISCONNECTED' || 'STUDIO_LOCKED' => '请重新授权并运行原测试，再读取计划。',
          _ => '未能确认计划或文件版本。请重新运行原测试并读取进度，不会自动重试。',
        };
      });
    } finally {
      if (live(n)) {
        setState(() {
          busy = false;
          generating = false;
          request = null;
        });
      }
    }
  }

  Future<void> inspect(int n, {bool analyze = false}) async {
    var saved = await command('load');
    if (!live(n)) return;
    final preview = saved == null && analyze;
    if (preview) {
      saved = await command('plan', goal: objective.trim());
      if (saved == null || saved.used != 0 || saved.revision.isNotEmpty) {
        throw StateError('invalid preview');
      }
    }
    if (!live(n)) return;
    if (saved?.stale == true) {
      plan = saved;
      return;
    }
    final selected =
        saved?.steps.map((s) => s.choice.path).toList() ?? widget.paths;
    if (selected.isEmpty || selected.length > 6) {
      message = '当前项目没有已保存的计划。勾选 2 至 6 个文件即可分步修复。';
      return;
    }
    final next = <StudioAttachment>[];
    final lines = <String>[];
    for (final (index, path) in selected.indexed) {
      final snapshot = await studioReferences(
        handle: widget.gateway.handle,
        projectId: widget.task.project,
        scope: widget.task.scope,
        paths: [path],
      );
      if (!live(n)) return;
      final file = snapshot.files.single;
      final old = saved?.steps[index].choice;
      final options = repairLines(file.text);
      if (options.isEmpty) {
        message = '$path 的预览中没有能唯一定位的单行 Dart 函数。请使用手动补丁。';
        return;
      }
      if (file.path != path ||
          (old != null &&
              (file.sha256 != old.sha256 || !options.contains(old.before)))) {
        throw StateError('selection changed');
      }
      next.add(file);
      lines.add(old?.before ?? options.first);
    }
    excerpts = next;
    originals = lines;
    goals = [
      for (final (i, _) in next.indexed) saved?.steps[i].choice.goal ?? '',
    ];
    plan = preview ? null : saved;
    if (preview) {
      message = '已定位 ${next.length} 个函数。逐步核对目标后保存，尚未调用模型。';
      return;
    }
    correction = null;
    if (saved != null) message = '已核对文件和原任务。仅恢复进度，未调用模型或恢复写入批准。';
  }

  Future<void> save(int n) async {
    final model = await widget.gateway.localModel();
    if (!live(n)) return;
    final saved = await command(
      'create',
      model: model.modelId,
      choices: [
        for (final (i, f) in excerpts.indexed)
          CodexRepairChoice(
            path: f.path,
            sha256: f.sha256,
            before: originals[i],
            goal: goals[i].trim(),
          ),
      ],
    );
    if (live(n)) plan = saved!;
  }

  bool canAttempt(CodexRepairPlan current, int index) {
    final step = current.steps[index];
    final untouched = current.steps.where((s) => s.attempts == 0).length;
    return step.attempts < 2 &&
        current.used < current.budget &&
        (step.attempts == 0 || current.used + untouched < current.budget);
  }

  Future<void> advance(
    int n, {
    bool all = false,
    bool retry = false,
    int? revise,
  }) async {
    final api = widget.gateway;
    final model = await api.localModel();
    if (!live(n)) return;
    generating = true;
    final limit = plan!.budget - plan!.used;
    for (var count = 0; count < limit; count++) {
      if (!live(n) || pausing) break;
      final steps = plan!.steps;
      final i = revise ?? steps.indexWhere((s) => s.phase != 'proposed');
      if (i < 0 || !canAttempt(plan!, i)) break;
      final choice = steps[i].choice;
      final action = revise != null
          ? 'revise'
          : retry
          ? 'retry'
          : 'step';
      final change = revise == null
          ? <CodexRepairChoice>[]
          : [
              CodexRepairChoice(
                path: choice.path,
                sha256: choice.sha256,
                before: choice.before,
                goal: revised.trim(),
              ),
            ];
      setState(() => message = '正在生成第 ${i + 1} 步 · ${choice.path}');
      final ticket = await api.prepareLocal();
      if (!live(n) || pausing) {
        await api.cancelLocal(ticket);
        break;
      }
      request = ticket;
      final next = await command(
        action,
        index: i,
        choices: change,
        model: model.modelId,
        ticket: ticket,
      );
      if (!live(n)) return;
      request = null;
      if (next == null ||
          next.used != plan!.used + 1 ||
          next.steps.length != steps.length) {
        throw StateError('unexpected receipt');
      }
      setState(() {
        plan = next;
        correction = null;
        revised = '';
        message = null;
      });
      if (!all || pausing) break;
      // Retry only a completed but malformed suggestion. Never treat a
      // disconnection as permission to repeat an in-flight generation.
      final step = next.steps[i];
      if (step.phase == 'unconfirmed') break;
      retry = step.phase == 'invalid';
      if (retry && step.attempts >= 2) break;
    }
    if (live(n) && pausing) message = '已在步骤之间暂停，进度已保存。';
  }

  Future<void> chooseMission(int n) async {
    final items = await listMissions(handle: widget.gateway.handle);
    if (!live(n)) return;
    final count = plan!.steps.length;
    comparisons = items
        .where(
          (m) =>
              m.total >= count + 3 &&
              m.total <= 10 &&
              m.completed >= count + 1 &&
              {'active', 'paused', 'review', 'accepted'}.contains(m.state),
        )
        .toList();
  }

  Future<void> merge(int n, {MissionSummary? compare}) async {
    final result = await command('draft');
    if (!live(n)) return;
    final rows = jsonDecode(result!.draft!) as List;
    final draft = <String, ({String before, String after})>{};
    for (final (i, row) in rows.indexed) {
      final step = plan!.steps[i];
      if (row['key'] != step.choice.path ||
          row['before'] != step.choice.before ||
          row['after'] != step.candidate) {
        throw StateError('unexpected draft');
      }
      draft[step.choice.path] = (
        before: step.choice.before,
        after: step.candidate!,
      );
    }
    if (draft.length != plan!.steps.length) throw StateError('partial draft');
    final selected = compare == null
        ? null
        : await loadMissionRevision(
            handle: widget.gateway.handle,
            id: compare.id,
            revision: compare.revision,
          );
    if (!live(n)) return;
    if (selected != null &&
        !agreesWithWriters(
          selected,
          draft.values.map((e) => e.after).toList(),
        )) {
      message = '分支与补丁未能逐项匹配。请核对引擎、依赖、冲突、文件顺序和函数内容。未导入草稿。';
      return;
    }
    widget.onDraft(draft);
  }

  Future<void> discard(int n) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('删除本机修复计划？'),
        content: const Text('将删除目标、步骤与候选，不会更改项目文件。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('保留'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('删除计划'),
          ),
        ],
      ),
    );
    if (!live(n) || yes != true) return;
    await command('discard');
    if (live(n)) setState(() => clear(widget.gateway));
  }

  Widget details(int i) {
    final file = excerpts[i];
    final saved = plan?.steps[i];
    final status = switch (saved?.phase) {
      'ready' => '待生成',
      'proposed' => '草稿已保存',
      'invalid' => '输出格式不合格',
      'unconfirmed' => '结果未确认',
      _ => '待核对',
    };
    return ExpansionTile(
      key: ValueKey('batch-file-$i'),
      title: Text('${i + 1}. ${file.path}'),
      subtitle: Text(
        saved == null ? status : '$status · ${saved.attempts}/2 次',
      ),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SelectableText(file.text),
        if (saved == null) ...[
          DropdownButton<String>(
            isExpanded: true,
            value: originals[i],
            items: [
              for (final line in repairLines(file.text))
                DropdownMenuItem(
                  value: line,
                  child: Text(line, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: busy ? null : (v) => setState(() => originals[i] = v!),
          ),
          TextFormField(
            key: ValueKey('batch-goal-$i'),
            initialValue: goals[i],
            enabled: !busy,
            decoration: const InputDecoration(labelText: '本步期望行为（最多 240 字节）'),
            onChanged: (s) => setState(() => goals[i] = s),
          ),
        ] else ...[
          Text('目标 · ${saved.choice.goal}'),
          SelectableText('原文 · ${saved.choice.before}'),
          if (saved.candidate case final line?) SelectableText('候选 · $line'),
          if (widget.rejected &&
              !busy &&
              saved.attempts < 2 &&
              plan!.used < plan!.budget &&
              plan!.steps.every((s) => s.phase == 'proposed'))
            if (correction == i) ...[
              TextFormField(
                key: ValueKey('batch-revision-$i'),
                decoration: const InputDecoration(labelText: '根据复测失败填写修订要求'),
                onChanged: (s) => setState(() => revised = s),
              ),
              OutlinedButton(
                onPressed:
                    validGoal(revised) && revised.trim() != saved.choice.goal
                    ? () => run((n) => advance(n, revise: i))
                    : null,
                child: const Text('仅批准重做此步'),
              ),
            ] else
              TextButton(
                onPressed: () => setState(() {
                  correction = i;
                  revised = '';
                }),
                child: const Text('修订此步'),
              ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final saved = plan;
    final index = saved?.steps.indexWhere((s) => s.phase != 'proposed') ?? -1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (excerpts.isEmpty &&
            !busy &&
            saved == null &&
            widget.paths.isEmpty &&
            widget.onAgent != null) ...[
          TextFormField(
            key: const ValueKey('agent-objective'),
            initialValue: objective,
            decoration: const InputDecoration(
              labelText: '本机 Codex 修复需求',
              hintText: '描述预期行为或指定函数名',
            ),
            onChanged: (v) => setState(() => objective = v),
          ),
          FilledButton.tonalIcon(
            onPressed: validGoal(objective)
                ? () => run((n) => inspect(n, analyze: true))
                : null,
            icon: const Icon(Icons.manage_search),
            label: const Text('分析测试依赖，预览修复步骤'),
          ),
        ],
        if (excerpts.isEmpty && !busy && saved == null)
          OutlinedButton.icon(
            key: const ValueKey('batch-open'),
            onPressed: () => run(inspect),
            icon: const Icon(Icons.format_list_numbered),
            label: Text(
              canPlan ? '拆分为 ${widget.paths.length} 步或恢复原计划' : '核对本机多文件修复进度',
            ),
          ),
        if (message != null)
          Text(message!, key: const ValueKey('batch-notice')),
        if (saved?.stale == true)
          const Text('当前授权、测试范围或文件与原计划不一致。可回到原项目复测，或删除旧计划。'),
        if (excerpts.isNotEmpty) ...[
          if (saved == null)
            const Text(
              '每个文件选一个函数。目标、调用次数和候选表达式将保存在本机。生成时仅发送该步的预览片段与要求给本机 Codex 和模型。',
            )
          else
            Text(
              '已准备 ${saved.steps.where((s) => s.phase == "proposed").length}/${saved.steps.length} 步 · 调用 ${saved.used}/${saved.budget} 次',
            ),
          for (var i = 0; i < excerpts.length; i++) details(i),
          if (!busy && saved == null)
            FilledButton(
              onPressed: goals.every(validGoal) ? () => run(save) : null,
              child: const Text('保存计划，不运行'),
            ),
          if (!busy &&
              saved != null &&
              widget.onAgent != null &&
              saved.steps.every(
                (s) => s.phase == 'ready' || s.phase == 'proposed',
              )) ...[
            Text(
              '仅本机运行。最多再调用 ${saved.budget - saved.used} 次，使用已选函数预览和失败断言。仅简单表达式可自动隔离复测，失败时按断言修订，写入仍需单独批准。',
            ),
            FilledButton.icon(
              key: const ValueKey('agent-auto'),
              icon: const Icon(Icons.play_arrow),
              onPressed: () => widget.onAgent!(saved),
              label: const Text('批准本机修复与隔离复测'),
            ),
          ],
          if (!busy && saved != null)
            if (index < 0) ...[
              if (saved.steps.length >= 2 && saved.steps.length <= 6) ...[
                OutlinedButton(
                  onPressed: () => run(chooseMission),
                  child: Text('与 ${saved.steps.length} 个独立起草分支核对'),
                ),
                if (comparisons case final items?) ...[
                  Text(
                    items.isEmpty ? '没有进度匹配的协作。' : '选择本机 Codex 协作。每个文件对应一个起草分支，内容和顺序完全一致才导入草稿。仍需隔离复测与写入批准。',
                  ),
                  for (final m in items)
                    ListTile(
                      title: Text(m.title),
                      subtitle: Text(
                        '${m.completed}/${m.total} 步 · ${m.spent}/${m.budget} tokens',
                      ),
                      onTap: () => run((n) => merge(n, compare: m)),
                    ),
                ],
              ],
              FilledButton(
                onPressed: () => run(merge),
                child: const Text('合并为可编辑补丁草稿'),
              ),
            ] else if (!canAttempt(saved, index))
              const Text('已达到修订上限，不会继续调用。可手动准备补丁。')
            else if (saved.steps[index].phase == 'ready') ...[
              const Text('连续执行时，格式无效的回答最多再试一次。每步最多两次，整个计划最多额外两次。'),
              Wrap(
                children: [
                  FilledButton(
                    onPressed: () => run((n) => advance(n, all: true)),
                    child: const Text('批准生成剩余步骤'),
                  ),
                  TextButton(
                    onPressed: () => run((n) => advance(n)),
                    child: const Text('只生成下一步'),
                  ),
                ],
              ),
            ] else ...[
              const Text('上次调用已计入预算。请核对后再决定是否重新生成。'),
              OutlinedButton(
                onPressed: () => run((n) => advance(n, retry: true)),
                child: const Text('批准重试此步'),
              ),
            ],
        ],
        if (busy) ...[
          const LinearProgressIndicator(),
          if (generating)
            TextButton(
              onPressed: pausing ? null : () => setState(() => pausing = true),
              child: Text(pausing ? '正在暂停' : '本步结束后暂停'),
            ),
        ] else if (saved != null)
          TextButton(
            onPressed: () => run(discard),
            child: const Text('删除本机计划'),
          ),
      ],
    );
  }
}
