import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'mission_panel.dart' show phaseLabel, missionIssue;

/// Only a separately entered objective reaches the selected private daemon.
/// No workspace, conversation, local tool or memory grant is inherited.
class DaemonMissions extends StatefulWidget {
  const DaemonMissions({
    super.key,
    required this.profile,
    required this.instance,
    required this.send,
  });
  final String profile, instance;
  final Future<String> Function(String, String?, String) send;
  @override
  State<DaemonMissions> createState() => _Delegations();
}

class _Delegations extends State<DaemonMissions> with WidgetsBindingObserver {
  final objective = TextEditingController();
  Timer? expiry;
  int generation = 0;
  List<Map> records = const [];
  Map? selected;
  String? ticket, proof, notice, pending;
  bool busy = false, visible = true;
  bool get reviewing => ticket != null || proof != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(run('delegated_missions'));
  }

  void discard() {
    expiry?.cancel();
    final previous = ticket;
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
    WidgetsBinding.instance.removeObserver(this);
    discard();
    objective.dispose();
    super.dispose();
  }

  Future<void> run(String op, [Map<String, dynamic> args = const {}]) async {
    if (!visible || busy) return;
    final n = ++generation;
    bool current() => mounted && visible && generation == n;
    final sending =
        op == 'delegate_mission' ||
        (op == 'control_mission' && args['action'] != 'preview_replan');
    if (sending) {
      // Consume approval locally before the first await. A transport failure
      // can only lead to a read of the original id.
      pending = selected!['id'] as String;
      expiry?.cancel();
      ticket = proof = null;
    }
    setState(() {
      busy = true;
      notice = null;
    });
    try {
      final raw = await widget.send(
        widget.profile,
        widget.instance,
        jsonEncode({'op': op, ...args}),
      );
      if (!current()) return;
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
      if (op == 'delegated_missions') {
        records = (data as List).cast<Map>();
        selected = null;
      } else if (op == 'preview_mission') {
        final offer = data as Map;
        selected = offer['plan'] as Map;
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
      discard();
      selected = null;
      records = const [];
      notice = e is FormatException ? e.message : '暂时无法核对后台记录，未自动重试。';
    } finally {
      if (current()) setState(() => busy = false);
    }
  }

  Future<void> inspect(String id) => run('inspect_mission', {'id': id});
  Widget action(String code, String title) => OutlinedButton(
    key: ValueKey('mission-daemon-$code'),
    onPressed: busy
        ? null
        : () => run('control_mission', {
            'id': selected!['id'],
            'revision': selected!['revision'],
            'action': code,
            if (proof != null) 'proof': proof,
          }),
    child: Text(title),
  );

  Iterable<Widget> detail(Map m) sync* {
    final state = m['state'];
    final conflicts = (m['conflicts'] as List).cast<String>();
    yield Text(
      m['objective'] as String,
      style: Theme.of(context).textTheme.titleMedium,
    );
    yield Text(
      '${m["model"]} · ${phaseLabel(state as String)} · ${m["spent"]} / ${m["budget"]} 输出 token',
    );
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
              Text('必含「${step["required"]}」 · 已调用 ${step["attempts"]} 次'),
              if (step['issue'] != null)
                Text(missionIssue(step['issue'] as String)),
              if (step['output'] case final String output)
                SelectableText(output),
            ],
          ),
        ),
      );
    }
    if (conflicts.isNotEmpty) {
      yield Text('分支存在分歧，请对照原文核实\n${conflicts.join("\n")}');
    }
    if (state == 'uncertain') yield const Text('正在执行或结果未确认。仅查询原编号，不会自动重跑。');
    yield Wrap(
      spacing: 8,
      runSpacing: 6,
      children: [
        if (ticket != null)
          FilledButton(
            key: const ValueKey('mission-daemon-confirm'),
            onPressed: busy
                ? null
                : () => run('delegate_mission', {'ticket': ticket}),
            child: const Text('批准并委托后台执行'),
          ),
        if (proof != null) action('apply_replan', '批准调整，保持暂停'),
        if (reviewing)
          TextButton(
            onPressed: busy
                ? null
                : () {
                    discard();
                    unawaited(run('delegated_missions'));
                  },
            child: const Text('放弃预览'),
          )
        else ...[
          OutlinedButton(
            onPressed: busy ? null : () => inspect(m['id'] as String),
            child: const Text('刷新进度'),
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
          if (const {'accepted', 'cancelled', 'expired'}.contains(state))
            action('delete', '删除此记录'),
          TextButton(
            onPressed: busy ? null : () => run('delegated_missions'),
            child: const Text('返回记录'),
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
        const Text('仅本机 · 两个独立只读分支依次执行，再合并。批准后 24 小时内可在关闭桌面后继续。重排和验收需回来确认。'),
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
        else if (visible) ...[
          TextField(
            controller: objective,
            enabled: !busy,
            minLines: 2,
            maxLines: 5,
            key: const ValueKey('daemon-mission-objective'),
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(labelText: '独立目标 · 最多 600 字节'),
          ),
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
