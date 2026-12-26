// The panel only requests model turns and returns editable drafts. Native
// authority, the revision, and the reservation ledger are rechecked per step.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'owned_path.dart';
import 'chat_gateway.dart';
import 'codex_repair_loop.dart';
import 'mission_review.dart';
import 'mission_device_planner.dart';
import 'owned_model.dart';
import 'src/rust/api/owned_node.dart' as node;
import 'studio_routing.dart';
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
    this.checkedDeviceBatch,
  });
  final ChatGateway gateway;
  final ProjectRepairRequest task;
  final List<String> paths;
  final bool rejected;
  final ValueChanged<RepairDraft> onDraft;
  final ValueChanged<CodexRepairPlan>? onAgent;
  final CheckedDeviceBatch? checkedDeviceBatch;
  @override
  State<ProjectBatch> createState() => _BatchState();
}

class _BatchState extends State<ProjectBatch> with WidgetsBindingObserver {
  CodexRepairPlan? plan;
  List<MissionSummary>? comparisons;
  List<StudioAttachment> excerpts = [];
  List<List<String>> targets = [];
  List<String> originals = [];
  List<String> goals = [];
  int epoch = 0;
  bool busy = false, pausing = false, generating = false;
  String? message, request;
  int? correction;
  String revised = '', objective = '';
  List<node.OwnedDevice>? devices;
  node.OwnedDevice? selectedDevice;
  node.OwnedReview? preview;
  bool live(int n) => mounted && n == epoch;
  bool get canPlan => widget.paths.length >= 2 && widget.paths.length <= 6;
  bool validGoal(String value) =>
      value.trim().isNotEmpty && utf8.encode(value.trim()).length <= 240;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final prior = widget.checkedDeviceBatch;
    if (prior != null &&
        widget.rejected &&
        prior.report == widget.task.reviewed) {
      final initial = epoch;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (live(initial) && widget.checkedDeviceBatch == prior) {
          unawaited(run((n) => inspect(n, resume: prior)));
        }
      });
    }
  }

  void clear(ChatGateway gateway) {
    epoch++;
    final pending = preview;
    preview = null;
    if (pending != null) {
      unawaited(gateway.discard(pending.reviewId).catchError((Object _) {}));
    }
    devices = null;
    selectedDevice = null;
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
    targets = [];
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
    String? peer,
  }) => codexRepairBatch(
    handle: widget.gateway.handle,
    command: CodexRepairCommand(
      devicePeer: peer,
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
          'TEXT_LOCAL_ONLY' => ModelNeed.privateNotice,
          'REPAIR_DEVICE_CHANGED' ||
          'OWNED_CHANGED' => '原设备配对已变化，不会转到其他设备。请核对已保存的进度。',
          'REPAIR_PENDING' ||
          'OWNED_UNCONFIRMED' => '设备结果未确认。恢复计划后只能查询原任务，不会重新发送。',
          'STUDIO_DEVICE_BUSY' ||
          'STUDIO_GPU_MEMORY' => '设备繁忙或显存不足。当前步骤未发送，请稍后核对进度。',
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

  Future<void> inspect(
    int n, {
    bool analyze = false,
    CheckedDeviceBatch? resume,
  }) async {
    var saved = await command('load');
    if (!live(n)) return;
    if (resume != null &&
        (saved == null ||
            !canCheckDeviceBatch(saved) ||
            saved.devicePeer != resume.peer ||
            saved.revision != resume.revision ||
            widget.task.reviewed != resume.report)) {
      message = '复测后的计划已变化，请手动核对最新进度。';
      return;
    }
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
    final candidates = <List<String>>[];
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
      if (RegExp(r'\breturn\s').hasMatch(file.text)) {
        final blocks = await codexReturnTargets(excerpt: file.text);
        if (!live(n)) return;
        options.addAll(blocks);
      }
      if (options.isEmpty) {
        message = '$path 的预览中未找到唯一的箭头函数或单条 return 函数。请使用手动补丁。';
        return;
      }
      if (file.path != path ||
          (old != null &&
              (file.sha256 != old.sha256 || !options.contains(old.before)))) {
        throw StateError('selection changed');
      }
      next.add(file);
      candidates.add(options);
      lines.add(old?.before ?? options.first);
    }
    excerpts = next;
    targets = candidates;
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
    if (resume != null) {
      message = saved!.used < saved.budget
          ? '已恢复刚才复测的候选。可按失败断言预览修订，确认后才发送。'
          : '已恢复复测结果，调用预算已用完。可手动编辑补丁。';
    }
  }

  Future<void> chooseDevice(int n) async {
    final allowed = (await widget.gateway.devices())
        .where(DevicePlanDraft.eligible)
        .toList();
    if (!live(n)) return;
    devices = allowed;
    if (allowed.isEmpty) message = '没有已配对且默认运行 Qwen3.5 9B 的设备。';
  }

  Future<void> save(int n) async {
    final peer = selectedDevice?.peer;
    final model = peer == null ? await widget.gateway.localModel() : null;
    if (!live(n)) return;
    final saved = await command(
      'create',
      model: model?.modelId,
      peer: peer,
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
    if (live(n)) {
      if (saved == null || saved.devicePeer != peer) {
        throw StateError('device changed');
      }
      plan = saved;
      devices = null;
    }
  }

  Future<void> reviewDevice(int n, int index, String action) async {
    final original = plan!;
    if (original.devicePeer == null ||
        original.deviceTask != null ||
        preview != null) {
      return;
    }
    final api = widget.gateway;
    final active = (await api.devices())
        .where(
          (d) => d.peer == original.devicePeer && DevicePlanDraft.eligible(d),
        )
        .firstOrNull;
    if (!live(n)) return;
    if (active == null) {
      throw const BridgeError(code: 'REPAIR_DEVICE_CHANGED', correlationId: '');
    }
    final choice = original.steps[index].choice;
    final request = await reviewCodexBatchStep(
      handle: api.handle,
      command: CodexRepairCommand(
        context: widget.task,
        revision: original.revision,
        action: action,
        index: index,
        choices: action == 'revise'
            ? [
                CodexRepairChoice(
                  path: choice.path,
                  sha256: choice.sha256,
                  before: choice.before,
                  goal: revised.trim(),
                ),
              ]
            : const [],
      ),
    );
    if (!live(n) ||
        request.device != active.device ||
        request.peer != active.peer ||
        request.endpoint != active.endpoint ||
        request.modelSha256 != LocalWeights.nine ||
        request.backend != active.backend ||
        request.outputLimit != 128 ||
        request.question == null ||
        ModelNeed.requiresLocal(request.question!) ||
        !ChatGateway.validUntil(request.expiresUnix)) {
      await api.discard(request.reviewId);
      if (live(n)) throw StateError('invalid preview');
      return;
    }
    preview = request;
  }

  Future<void> syncDevice(int n) async {
    final expected = plan!;
    final next = await command('sync_device');
    if (!live(n)) return;
    if (next == null ||
        next.stale ||
        next.devicePeer != expected.devicePeer ||
        next.used != expected.used ||
        next.steps.length != expected.steps.length ||
        (next.deviceTask != null && next.deviceTask != expected.deviceTask)) {
      throw StateError('unexpected receipt');
    }
    plan = next;
    message = next.deviceTask != null
        ? '设备仍在处理。只查询原任务，不会重发。'
        : next.steps.any((s) => s.phase == 'invalid')
        ? '本次未得到可用的简单表达式。未修改文件。'
        : '已核对设备结果，未修改文件。';
  }

  Future<void> confirmDevice(int n, node.OwnedReview step) async {
    if (!identical(preview, step) || plan?.devicePeer != step.peer) return;
    preview = null;
    final api = widget.gateway;
    if (!ChatGateway.validUntil(step.expiresUnix)) {
      await api.discard(step.reviewId);
      if (live(n)) message = '本次预览已过期，请重新核对。';
      return;
    }
    try {
      await api.submit(step);
    } catch (e) {
      if (!live(n)) return;
      final saved = await command('load');
      if (!live(n)) return;
      if (saved?.deviceTask != step.reviewId) rethrow;
      plan = saved;
      message = '未收到确认，已保留原任务。请查询原任务。';
      return;
    }
    if (!live(n)) return;
    final saved = await command('load');
    if (!live(n)) return;
    if (saved == null ||
        saved.devicePeer != step.peer ||
        saved.deviceTask != step.reviewId ||
        saved.used != plan!.used + 1) {
      throw StateError('review changed');
    }
    plan = saved;
    correction = null;
    revised = '';
    message = '已提交当前步骤，其他步骤不会自动发送。';
    // Only replay reads while this view still owns the same revision.
    unawaited(follow(n, saved));
  }

  Future<void> follow(int n, CodexRepairPlan saved) async {
    for (var i = 0; i < 60; i++) {
      await Future<void>.delayed(const Duration(seconds: 2));
      if (!live(n) ||
          busy ||
          plan?.revision != saved.revision ||
          plan?.deviceTask != saved.deviceTask) {
        return;
      }
      try {
        await syncDevice(n);
        if (!live(n)) return;
        if (plan?.deviceTask == null) {
          setState(() {});
          return;
        }
      } catch (_) {
        if (live(n)) setState(() => message = '暂时无法确认结果，请重新核对权限并查询原任务。');
        return;
      }
    }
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
    if (result == null ||
        result.revision != plan!.revision ||
        result.devicePeer != plan!.devicePeer ||
        result.used != plan!.used ||
        result.steps.length != plan!.steps.length) {
      throw StateError('changed plan');
    }
    checkedRepairDraft(result);
    final draft = <String, ({String before, String after})>{};
    for (final (i, step) in result.steps.indexed) {
      if (step != plan!.steps[i]) throw StateError('unexpected draft');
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
        content: Text(
          plan?.devicePeer == null
              ? '将删除目标、步骤与候选，不会更改项目文件。'
              : '将删除本机计划，不会更改项目文件。设备上的任务需另行取消或清除。',
        ),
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
      'unconfirmed' => plan?.deviceTask == null ? '结果未确认' : '等待设备回执',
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
              for (final line in targets[i])
                DropdownMenuItem(
                  value: line,
                  child: Text(
                    line.replaceAll(RegExp(r'\r?\n *'), ' '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: busy ? null : (v) => setState(() => originals[i] = v!),
          ),
          if (!originals[i].contains('=>')) ...[
            SelectableText(originals[i]),
            const Text('按等价的单行箭头函数提问。候选只替换 return 表达式，多行表达式会合为一行。'),
          ],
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
              preview == null &&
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
                    ? () => run(
                        (n) => plan?.devicePeer == null
                            ? advance(n, revise: i)
                            : reviewDevice(n, i, 'revise'),
                      )
                    : null,
                child: Text(plan?.devicePeer == null ? '仅批准重做此步' : '预览发给设备的修订'),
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
              labelText: 'Codex 修复需求',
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
          if (saved == null) ...[
            const Text('每个文件选一个函数。目标、调用次数和候选表达式保存在本机，保存计划不会调用模型。'),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                selectedDevice == null ? '本机 Codex 与本机模型' : '本机 Codex 与自有 9B',
              ),
              subtitle: selectedDevice == null
                  ? null
                  : Text(selectedDevice!.endpoint),
              trailing: TextButton(
                key: const ValueKey('batch-choose-device'),
                onPressed: busy
                    ? null
                    : selectedDevice == null
                    ? () => run(chooseDevice)
                    : () => setState(() {
                        selectedDevice = null;
                        devices = null;
                      }),
                child: Text(selectedDevice == null ? '选择设备' : '改用本机'),
              ),
            ),
            for (final device in devices ?? const <node.OwnedDevice>[])
              ListTile(
                title: const Text('Qwen3.5 9B'),
                subtitle: Text(device.endpoint),
                onTap: busy
                    ? null
                    : () => setState(() {
                        selectedDevice = device;
                        devices = null;
                        message = null;
                      }),
              ),
          ] else
            Text(
              '已准备 ${saved.steps.where((s) => s.phase == "proposed").length}/${saved.steps.length} 步 · 调用 ${saved.used}/${saved.budget} 次',
            ),
          if (saved?.devicePeer != null)
            const Text('自有设备 9B · 每步只发送预览中的函数和要求。Codex 在本机核对回执，不授予设备文件权限。'),
          for (var i = 0; i < excerpts.length; i++) details(i),
          if (!busy && saved == null)
            FilledButton(
              onPressed: goals.every(validGoal) ? () => run(save) : null,
              child: const Text('保存计划，不运行'),
            ),
          if (!busy &&
              saved != null &&
              saved.devicePeer == null &&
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
            if (preview case final request?) ...[
              Text('核对本步 · ${request.destination} · 最多 128 输出 tokens'),
              SelectableText(
                request.question!,
                key: const ValueKey('batch-device-preview'),
              ),
              Wrap(
                children: [
                  FilledButton(
                    key: const ValueKey('batch-device-send'),
                    onPressed: () => run((n) => confirmDevice(n, request)),
                    child: const Text('仅批准发送本步'),
                  ),
                  TextButton(
                    onPressed: () => run((n) async {
                      preview = null;
                      await widget.gateway.discard(request.reviewId);
                    }),
                    child: const Text('放弃发送'),
                  ),
                ],
              ),
            ] else if (saved.deviceTask != null) ...[
              SelectableText('原任务 · ${saved.deviceTask}'),
              OutlinedButton(
                key: const ValueKey('batch-device-query'),
                onPressed: () => run(syncDevice),
                child: const Text('查询设备原任务'),
              ),
            ] else if (index < 0) ...[
              if (widget.onAgent != null &&
                  canCheckDeviceBatch(saved) &&
                  widget.checkedDeviceBatch?.revision != saved.revision) ...[
                const Text('用本机隔离副本复测这些候选。不会再调用模型、外发内容或写入原件。'),
                FilledButton.icon(
                  key: const ValueKey('batch-device-check'),
                  icon: const Icon(Icons.fact_check_outlined),
                  onPressed: () => widget.onAgent!(saved),
                  label: const Text('在本机隔离复测'),
                ),
              ],
              if (saved.devicePeer != null &&
                  widget.rejected &&
                  saved.used < saved.budget)
                OutlinedButton(
                  onPressed: () => run((n) => reviewDevice(n, 0, 'feedback')),
                  child: const Text('按失败断言定位并预览修订'),
                ),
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
            else if (saved.devicePeer != null)
              OutlinedButton(
                key: const ValueKey('batch-device-next'),
                onPressed: () => run(
                  (n) => reviewDevice(
                    n,
                    index,
                    saved.steps[index].phase == 'invalid' ? 'retry' : 'step',
                  ),
                ),
                child: Text(
                  saved.steps[index].phase == 'invalid'
                      ? '预览重新生成此步'
                      : '预览第 ${index + 1} 步发送内容',
                ),
              )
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
        ] else if (saved != null && preview == null)
          TextButton(
            onPressed: () => run(discard),
            child: const Text('删除本机计划'),
          ),
      ],
    );
  }
}
