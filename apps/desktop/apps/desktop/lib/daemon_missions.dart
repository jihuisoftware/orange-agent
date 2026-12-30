import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'daemon_models.dart';
import 'mission_checklist.dart';
import 'src/rust/api/owned_node.dart' show OwnedDevice;
import 'src/rust/api/host.dart' show BridgeError;
import 'src/rust/api/studio.dart' show StudioMissionCheck;
import 'daemon_device_step.dart';
import 'owned_model.dart';
import 'mission_panel.dart' show phaseLabel, missionIssue;

/// A studio handoff fixes one reviewed draft or one existing mission.
/// No workspace, conversation, local tool or memory grant is inherited.
class DaemonMissions extends StatefulWidget {
  const DaemonMissions({
    super.key,
    required this.profile,
    required this.instance,
    required this.send,
    this.initialObjective,
    this.memory,
    this.sendChecked,
    this.preferredDevice,
    this.original,
    this.current,
    this.owned = false,
    this.local = true,
  });
  final bool owned, local;
  final MissionMemory? memory;
  final OwnedDevice? preferredDevice;
  final Future<String> Function(String, String?, String, StudioMissionCheck)?
  sendChecked;
  final String profile, instance;
  final String? initialObjective, original;
  final bool Function()? current;
  final Future<String> Function(String, String?, String) send;
  @override
  State<DaemonMissions> createState() => _Delegations();
}

class _Delegations extends State<DaemonMissions> with WidgetsBindingObserver {
  final objective = TextEditingController();
  MissionChecklist? checklist;
  Timer? expiry, scopeWatch;

  void refreshChecks() {
    if (mounted && !closed) setState(() {});
  }

  bool ready(Map m) =>
      checklist?.ready(m) ?? MissionChecklist.requiredRefs(m).isEmpty;

  bool closed = false;
  bool get linked => widget.current != null;
  int generation = 0;
  List<Map> records = const [];
  Map? selected;
  List<DaemonModel> models = const [];
  DaemonDeviceStep? deviceStep;
  String? ticket, proof, notice, pending;
  bool busy = false, visible = true;
  bool get reviewing => ticket != null || proof != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (!linked) {
      unawaited(run('delegated_missions'));
      return;
    }
    if (widget.memory case final source?) {
      checklist = MissionChecklist(
        source,
        () => mounted && !closed && visible && widget.current!(),
      )..addListener(refreshChecks);
    }
    scopeWatch = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!widget.current!()) invalidate();
    });
    if (widget.original case final id?) {
      unawaited(inspect(id));
    } else {
      objective.text = widget.initialObjective!;
    }
  }

  void invalidate() {
    if (!mounted || closed) return;
    scopeWatch?.cancel();
    ++generation;
    discard();
    setState(() {
      closed = true;
      objective.clear();
      selected = null;
      pending = null;
      records = const [];
      busy = false;
      notice = '来源或窗口已变化，已清除临时内容。请从原会话重新核对。';
    });
  }

  void discard() {
    expiry?.cancel();
    checklist?.clear();
    final previous = ticket ?? deviceStep?.ticket;
    deviceStep = null;
    models = const [];
    ticket = proof = null;
    if (previous != null) {
      widget
          .send(
            widget.profile,
            widget.instance,
            jsonEncode({'op': 'discard', 'ticket': previous}),
          )
          .ignore();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (linked) {
      if (state != AppLifecycleState.resumed) invalidate();
      return;
    }
    visible = state == AppLifecycleState.resumed;
    if (!visible) {
      ++generation;
      discard();
      setState(() {
        objective.clear();
        busy = false;
        selected = null;
        records = const [];
        notice = null;
      });
    } else {
      unawaited(run('delegated_missions'));
    }
  }

  @override
  void dispose() {
    scopeWatch?.cancel();
    checklist?.removeListener(refreshChecks);
    checklist?.dispose();
    checklist = null;
    WidgetsBinding.instance.removeObserver(this);
    discard();
    objective.dispose();
    super.dispose();
  }

  Future<void> run(String op, [Map<String, dynamic> args = const {}]) async {
    if (closed || !visible || busy) return;
    if (widget.current?.call() == false) {
      invalidate();
      return;
    }
    StudioMissionCheck? check;
    if (MissionChecklist.gated(op, args['action'])) {
      final item = selected;
      if (item == null || !ready(item)) {
        setState(() => notice = '请先重新核对原项目记忆。');
        return;
      }
      check = checklist?.selection(item);
      if (check != null && widget.sendChecked == null) return;
    }
    final n = ++generation;
    bool current() => mounted && visible && generation == n;
    final sending =
        op == 'confirm_mission_step' ||
        op == 'delegate_mission' ||
        (op == 'control_mission' && args['action'] != 'preview_replan');
    if (sending) {
      // Consume approval locally before the first await. A transport failure
      // can only lead to a read of the original id.
      pending = selected!['id'] as String;
      expiry?.cancel();
      deviceStep = null;
      ticket = proof = null;
    }
    setState(() {
      busy = true;
      notice = null;
    });
    try {
      final command = jsonEncode({'op': op, ...args});
      final raw = check == null
          ? await widget.send(widget.profile, widget.instance, command)
          : await widget.sendChecked!(
              widget.profile,
              widget.instance,
              command,
              check,
            );
      if (!current()) return;
      if (widget.current?.call() == false) {
        invalidate();
        return;
      }
      final frame = jsonDecode(raw) as Map;
      if (frame['version'] != 1 ||
          frame['instance'] != widget.instance ||
          frame['error'] == 'STALE_INSTANCE') {
        throw const FormatException('后台服务已变更，请返回并重新连接。');
      }
      if (frame['error'] != null) {
        if (op == 'delegate_mission' &&
            const {
              'MISSION_ALREADY_LINKED',
              'APPROVAL_INVALID',
              'MISSION_LIMIT',
            }.contains(frame['error'])) {
          pending = null;
        }
        throw FormatException(switch (frame['error']) {
          'MISSION_ALREADY_LINKED' => '已有相同目标，请在委托记录核对原任务。',
          'DISPATCH_PAUSED' => '后台调度已暂停，恢复后再核对本步。',
          'OWNED_DISABLED' => '后台未开启自有设备，未切换到本机。',
          'MISSION_DEVICE_CHANGED' || 'MODEL_CHANGED' => '设备、配对或路径变化，请核对原任务。',
          'MISSION_DEVICE_LIMIT' => '请检查执行窗口和剩余额度。设备输入最多 3000 字节。',
          'MISSION_PRIVATE' || 'TEXT_LOCAL_ONLY' => '此内容仅限本机，无法发给设备。',
          'MISSION_BUDGET' => '剩余额度不足，未扩大预算。',
          'MISSION_REPLAN_LIMIT' => '已达纠正上限，请核对原结果。',
          'MISSION_CHANGED' => '任务已变化，请刷新原记录。',
          'MODEL_NOT_CONFIGURED' ||
          'MODEL_SERVICE_UNAVAILABLE' => '请启动服务的本机通用模型。',
          'APPROVAL_INVALID' => '委托预览已失效，请核对原记录。',
          _ => '操作未确认，请刷新并核对后台记录。',
        });
      }
      final data = frame['value'];
      if (op == 'models') {
        models = DaemonModel.directory(
          data as List,
          includeOwned: true,
        ).where((m) => isOwnedNine(m.option.device)).toList();
        if (models.isEmpty) notice = '此服务未找到已配对的 9B。没有自动改用其他模型。';
      } else if (op == 'review_mission_step') {
        final step = DaemonDeviceStep.review(data as Map, selected!);
        deviceStep = step;
        expiry = Timer(step.remaining, () {
          if (!current()) return;
          setState(() {
            discard();
            notice = '发送预览已过期，请重新核对。未发送。';
          });
        });
      } else if (op == 'delegated_missions') {
        records = (data as List).cast<Map>();
        selected = null;
      } else if (op == 'preview_mission' || op == 'preview_device_mission') {
        final offer = data as Map;
        selected = offer['plan'] as Map;
        if ((selected!['device'] == true) != (op == 'preview_device_mission') ||
            offer['target'] != args['target'] ||
            selected!['objective'] != args['objective']) {
          throw const FormatException('预览目标或设备不符。未委托。');
        }
        models = const [];
        ticket = offer['ticket'] as String;
        expiry = Timer(const Duration(seconds: 90), () {
          if (!current()) return;
          setState(() {
            discard();
            selected = null;
            notice = '预览已过期，未提交。';
          });
        });
      } else {
        final item = data as Map;
        if (item['id'] != (args['id'] ?? pending)) {
          throw StateError('wrong mission');
        }
        if (args['action'] == 'preview_replan') {
          proof = item['proof'] as String;
        }
        if (args['action'] == 'delete') {
          records = records.where((r) => r['id'] != item['id']).toList();
          selected = null;
        } else {
          selected = item;
        }
        if (pending == item['id']) pending = null;
        if (op == 'delegate_mission') objective.clear();
      }
    } catch (e) {
      if (!current()) return;
      if (op == 'delegate_mission' &&
          e is BridgeError &&
          e.code == 'STUDIO_SERVICE_NOT_SENT') {
        pending = null;
        discard();
        selected = null;
        notice = '原会话、记忆或委托预览已变化，未提交。请重新核对。';
        return;
      }
      if (op == 'review_mission_step' || op == 'sync_mission_step') {
        pending = args['id'] as String;
      }
      discard();
      selected = null;
      records = const [];
      notice = e is FormatException ? e.message : '暂时无法核对后台记录，未自动重试。';
    } finally {
      if (current()) setState(() => busy = false);
    }
  }

  Future<void> endUncertain(Map m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('结束这次协作？'),
        content: const Text('只停止后续步骤。原调用仍标为未确认，保留已登记用量。不会重发请求，也无法撤回已经发生的操作。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('返回'),
          ),
          FilledButton(
            key: const ValueKey('daemon-end-confirm'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认结束'),
          ),
        ],
      ),
    );
    if (!mounted || ok != true || !identical(selected, m)) return;
    await run('control_mission', {
      'id': m['id'],
      'revision': m['revision'],
      'action': 'end_uncertain',
    });
  }

  Future<void> inspect(String id) => run('inspect_mission', {'id': id});
  Widget action(String code, String title) => OutlinedButton(
    key: ValueKey('mission-daemon-$code'),
    onPressed:
        busy ||
            (MissionChecklist.gated('control_mission', code) &&
                !ready(selected!))
        ? null
        : () => run('control_mission', {
            'id': selected!['id'],
            'revision': selected!['revision'],
            'action': code,
            if (proof != null) 'proof': proof,
          }),
    child: Text(title),
  );

  Future<void> stepCommand(String op, Map m) {
    final step = deviceStep;
    if (op == 'confirm_mission_step' &&
        (step == null || step.remaining <= Duration.zero)) {
      setState(() {
        discard();
        notice = '已过期，请重新核对。未发送。';
      });
      return Future.value();
    }
    return run(op, {
      'id': m['id'],
      'revision': m['revision'],
      if (step != null) 'ticket': step.ticket,
    });
  }

  Iterable<Widget> deviceChoices() sync* {
    yield OutlinedButton.icon(
      key: const ValueKey('daemon-mission-devices'),
      onPressed: busy ? null : () => run('models', {'include_owned': true}),
      icon: const Icon(Icons.devices),
      label: const Text('查看后台已配对的 9B'),
    );
    final text = objective.text.trim();
    final pick = DaemonModel.forMission(models, text, widget.preferredDevice);
    if (models.isNotEmpty && widget.preferredDevice != null && pick == null) {
      yield const Text('原会话设备未匹配或暂不可用。可明确选择下列其他设备，不会自动切换。');
    }
    for (final model in models) {
      final issue = model.restriction(DaemonModel.need(text, 256));
      yield ListTile(
        key: ValueKey('daemon-mission-peer-${model.target}'),
        title: Text('Qwen3.5 9B · ${model.option.device!.endpoint}'),
        subtitle: Text(
          issue ??
              (identical(pick, model)
                  ? (widget.preferredDevice != null
                        ? '匹配原会话设备 · 逐步确认'
                        : '当前推荐 · 逐步确认')
                  : '用此设备预览分工 · 每步单独确认'),
        ),
        onTap:
            busy ||
                issue != null ||
                text.isEmpty ||
                utf8.encode(text).length > 600
            ? null
            : () => run('preview_device_mission', {
                'objective': text,
                'target': model.target,
              }),
      );
    }
  }

  Iterable<Widget> detail(Map m) sync* {
    final remote = m['device'] == true;
    final state = m['state'];
    final conflicts = (m['conflicts'] as List).cast<String>();
    yield Text(
      m['objective'] as String,
      style: Theme.of(context).textTheme.titleMedium,
    );
    yield Text(
      '${m["model"]} · ${phaseLabel(state as String)} · ${m["spent"]} / ${m["budget"]} 输出 token',
    );
    if (checklist case final checks?) {
      yield checks.panel(m, busy);
    } else if (MissionChecklist.requiredRefs(m).isNotEmpty) {
      yield const Text('本任务需要核对原项目记忆，请回到原会话授权。');
    }
    yield SelectableText('任务编号 ${m["id"]}');
    if (m['hold'] != null) yield const Text('后台已停止推进，请核对模型和执行条件。');
    for (final step in (m['steps'] as List).cast<Map>()) {
      final inputs = (step['inputs'] as List).join('、');
      yield Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${step["slot"]} · ${phaseLabel(step["state"] as String)} · 本次最多 ${step["limit"]} token',
              ),
              Text(inputs.isEmpty ? '只读目标' : '读取目标及 $inputs 的结果'),
              Text(step['instruction'] as String),
              if (step['required'] != '') Text('必含「${step["required"]}」'),
              Text('已调用 ${step["attempts"]} 次'),
              if (step['issue'] != null)
                Text(missionIssue(step['issue'] as String)),
              if (step['output'] case final String output)
                SelectableText(output),
            ],
          ),
        ),
      );
    }
    if (state == 'review' || state == 'accepted') {
      yield MissionSources(steps: (m['steps'] as List).cast<Map>());
    }
    if (conflicts.isNotEmpty) {
      yield Text('分支存在分歧，请对照原文核实\n${conflicts.join("\n")}');
    }
    if (state == 'uncertain') {
      yield Text(
        m['can_end_uncertain'] == true
            ? '原调用结果未确认。可继续核对，或保留记录并结束。'
            : '正在执行或结果未确认。仅查询原编号，不会自动重跑。',
      );
    }
    if (state == 'cancelled' &&
        (m['steps'] as List).any((s) => s['state'] == 'uncertain')) {
      yield const Text('后续步骤已结束，原调用结果仍待核对。');
    }
    if (deviceStep case final step?) {
      yield DeviceStepReview(
        step: step,
        cancel: busy ? null : () => setState(discard),
        send: busy || !ready(m)
            ? null
            : () => stepCommand('confirm_mission_step', m),
      );
      return;
    }
    yield Wrap(
      spacing: 8,
      runSpacing: 6,
      children: [
        if (ticket != null)
          FilledButton(
            key: const ValueKey('mission-daemon-confirm'),
            onPressed: busy || !ready(m)
                ? null
                : () => run('delegate_mission', {'ticket': ticket}),
            child: Text(remote ? '批准分工，逐步核对' : '批准并委托后台执行'),
          ),
        if (proof != null) action('apply_replan', '批准调整，保持暂停'),
        if (reviewing)
          TextButton(
            onPressed: busy
                ? null
                : () {
                    discard();
                    if (linked) {
                      Navigator.pop(context);
                    } else {
                      unawaited(run('delegated_missions'));
                    }
                  },
            child: const Text('放弃预览'),
          )
        else ...[
          OutlinedButton(
            onPressed: busy ? null : () => inspect(m['id'] as String),
            child: const Text('刷新进度'),
          ),
          if (state == 'uncertain' && m['can_end_uncertain'] == true)
            OutlinedButton(
              key: const ValueKey('daemon-end-uncertain'),
              onPressed: busy ? null : () => endUncertain(m),
              child: const Text('保留记录并结束'),
            ),
          if (remote && state == 'active')
            FilledButton(
              key: const ValueKey('daemon-device-review'),
              onPressed: busy || !ready(m)
                  ? null
                  : () => stepCommand('review_mission_step', m),
              child: const Text('预览发给 9B 的本步内容'),
            ),
          if (remote && state == 'uncertain')
            FilledButton(
              key: const ValueKey('daemon-device-sync'),
              onPressed: busy
                  ? null
                  : () => stepCommand('sync_mission_step', m),
              child: const Text('查询设备原任务'),
            ),
          if (state == 'active') action('pause', '暂停'),
          if (state == 'paused') action('resume', '继续原计划'),
          if (state == 'failed') action('preview_replan', '预览失败步骤重排'),
          if (const {'active', 'paused', 'failed'}.contains(state))
            action('cancel', '取消后续步骤'),
          if (state == 'review')
            conflicts.isEmpty
                ? action('accept', '确认验收')
                : action('accept_conflicts', '保留分歧并验收'),
          if (!linked &&
              const {'accepted', 'cancelled', 'expired'}.contains(state))
            action('delete', '删除此记录'),
          TextButton(
            onPressed: busy
                ? null
                : linked
                ? () => Navigator.pop(context)
                : () => run('delegated_missions'),
            child: Text(linked ? '返回原会话' : '返回记录'),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('后台协作')),
    body: ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text(
          selected?['device'] == true
              ? '自有 9B · 每步单独核对，批准分工不发送正文。已发送的步骤可在桌面退出后继续，下一步等待确认。'
              : '两个独立只读分支依次执行，再合并。本机执行窗口为 24 小时，重排和验收需回来确认。',
        ),
        if (busy) const LinearProgressIndicator(),
        if (notice != null) Text(notice!),
        if (!busy && pending != null) ...[
          SelectableText('操作未确认 · $pending'),
          OutlinedButton(
            onPressed: () => inspect(pending!),
            child: const Text('核对原任务'),
          ),
        ] else if (selected case final item?)
          ...detail(item)
        else if (closed || linked && widget.original != null) ...[
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('返回原会话'),
          ),
        ] else if (visible) ...[
          if (linked) const Text('只带入本次草稿。后台独立保存获批目标和输出，归档原会话会隐藏入口。'),
          TextField(
            controller: objective,
            readOnly: linked,
            enabled: !busy,
            minLines: 2,
            maxLines: 5,
            key: const ValueKey('daemon-mission-objective'),
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: linked ? '原会话目标 · 只读' : '独立目标 · 最多 600 字节',
            ),
          ),
          if (widget.owned) ...deviceChoices(),
          if (widget.local)
            FilledButton(
              onPressed:
                  busy ||
                      objective.text.trim().isEmpty ||
                      utf8.encode(objective.text).length > 600
                  ? null
                  : () => run('preview_mission', {
                      'objective': objective.text.trim(),
                    }),
              child: const Text('预览分工和预算'),
            ),
          if (!linked)
            TextButton(
              onPressed: busy ? null : () => run('delegated_missions'),
              child: const Text('刷新委托记录'),
            ),
          for (final record in records)
            ListTile(
              title: Text(record['title'] as String),
              subtitle: Text(
                '${phaseLabel(record["state"] as String)} · ${record["completed"]} / ${record["total"]}',
              ),
              onTap: busy ? null : () => inspect(record['id'] as String),
            ),
        ],
      ],
    ),
  );
}

/// Derived only from the recorded input edges. A label in model text cannot
/// invent an input, and absence of a label never rewrites the model's answer.
class MissionSources extends StatelessWidget {
  const MissionSources({super.key, required this.steps});
  final List<Map> steps;
  @override
  Widget build(BuildContext context) {
    if (steps.isEmpty) return const SizedBox.shrink();
    final available = <String, List<String>>{};
    for (final step in steps) {
      final slot = step['slot'], inputs = step['inputs'];
      if (slot is! String ||
          inputs is! List ||
          available.containsKey(slot) ||
          step['state'] != 'passed' ||
          step['output'] is! String ||
          !inputs.every((id) => id is String && available.containsKey(id))) {
        return const Text('无法核对完整的分支记录，请刷新原任务。');
      }
      available[slot] = inputs.cast<String>();
    }
    final result = steps.last;
    final direct = available[result['slot']]!;
    final all = direct.toSet();
    for (final step in steps.reversed) {
      if (all.contains(step['slot'])) all.addAll(available[step['slot']]!);
    }
    final missing = direct
        .where((id) => !(result['output'] as String).contains('[$id]'))
        .toList();
    return ExpansionTile(
      key: const ValueKey('mission-sources'),
      title: Text('定稿来源 · ${direct.length} 个直接输入'),
      subtitle: Text(
        missing.isEmpty
            ? '分支编号均已标出，仍需核实内容。'
            : '定稿未明确标注 ${missing.join("、")}，可按执行记录核对。',
      ),
      children: [
        for (final row in steps)
          if (all.contains(row['slot']))
            ListTile(
              title: Text(
                '[${row["slot"]}] · ${direct.contains(row['slot']) ? '直接输入' : '上游输入'}',
              ),
              subtitle: SelectableText(row['output'] as String),
            ),
      ],
    );
  }
}
