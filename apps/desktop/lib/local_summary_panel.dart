import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import 'src/rust/api/host.dart';
import 'src/rust/api/schedules.dart' as api;

String _newId() {
  final random = Random.secure();
  final bytes = List.generate(16, (_) => random.nextInt(256));
  bytes[6] = 64 | (bytes[6] & 15);
  bytes[8] = 128 | (bytes[8] & 63);
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

String _clock(int minute) =>
    '${(minute ~/ 60).toString().padLeft(2, '0')}:${(minute % 60).toString().padLeft(2, '0')}';

class LocalSummaryPanel extends StatefulWidget {
  const LocalSummaryPanel({
    super.key,
    required this.handle,
    required this.workspace,
    required this.skill,
    required this.model,
    required this.openRun,
  });
  final String handle;
  final WorkspaceView workspace;
  final LocalSkillChoice? skill;
  final ModelConnectionView? model;
  final Future<void> Function(String) openRun;
  @override
  State<LocalSummaryPanel> createState() => _LocalSummaryPanelState();
}

class _LocalSummaryPanelState extends State<LocalSummaryPanel>
    with WidgetsBindingObserver {
  final input = TextEditingController();
  final zone = TextEditingController(text: 'UTC');
  TimeOfDay time = const TimeOfDay(hour: 9, minute: 0);
  List<api.LocalSummaryRow> rows = [];
  final receipts = <String, api.LocalSummaryReceipt>{};
  final results = <String, api.LocalSummaryTick>{};
  final activations = <String, String>{};
  final withdrawing = <String>{};
  String? error;
  api.DailySummaryRequest? pending;
  bool editing = false,
      ready = false,
      busy = false,
      polling = false,
      foreground = true;
  int revision = 0;
  Timer? timer;

  api.ScheduleWorkspace get workspace => api.ScheduleWorkspace(
    workspaceId: widget.workspace.workspaceId,
    permissionVersion: widget.workspace.permissionVersion,
    sessionToken: widget.workspace.sessionToken!,
  );
  String message(Object err) =>
      err is BridgeError ? err.code : 'LOCAL_SCHEDULE_UNAVAILABLE';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    foreground =
        WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (foreground) unawaited(refresh());
    timer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => unawaited(poll()),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (active == foreground) return;
    setState(() {
      foreground = active;
      revision++;
      rows = [];
      ready = false;
      results.clear();
      receipts.clear();
      editing = false;
      input.clear();
      pending = null;
      error = null;
    });
    if (active) unawaited(refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    timer?.cancel();
    input.dispose();
    zone.dispose();
    super.dispose();
  }

  Future<void> refresh() async {
    if (!foreground) return;
    final version = ++revision;
    try {
      final entries = await api.listLocalSummaryReceipts(
        handle: widget.handle,
        workspace: workspace,
      );
      if (!mounted || version != revision) return;
      setState(() {
        final next = entries.map((entry) => entry.summary).toList();
        receipts.clear();
        for (final entry in entries) {
          if (entry.latest case final api.LocalSummaryReceipt receipt) {
            receipts[entry.summary.grantId] = receipt;
          }
        }
        rows = next;
        ready = true;
        error = null;
        final current = next.map((row) => row.grantId).toSet();
        results.removeWhere((id, seen) {
          final row = next.where((r) => r.grantId == id).firstOrNull;
          if (row == null) return true;
          final durable = receipts[id];
          if (durable == null || seen.scheduledUtc == null) return false;
          return durable.scheduledUtc.compareTo(seen.scheduledUtc!) > 0;
        });
        activations.removeWhere((id, _) => !current.contains(id));
        if (pending != null && current.contains(pending!.grantId)) {
          pending = null;
          input.clear();
          editing = false;
        }
      });
    } catch (err) {
      if (mounted && version == revision) {
        setState(() {
          rows = [];
          results.clear();
          receipts.clear();
          ready = false;
          error = message(err);
        });
      }
    }
  }

  Future<void> poll() async {
    if (!foreground || polling || busy || !ready || widget.model == null) {
      return;
    }
    polling = true;
    final version = revision;
    Object? failed;
    try {
      for (final row in List.of(rows)) {
        if (!mounted || version != revision || !foreground) break;
        if (row.activationId == null ||
            withdrawing.contains(row.grantId) ||
            row.modelId != widget.model?.modelId) {
          continue;
        }
        try {
          final outcome = await api.tickLocalSummary(
            handle: widget.handle,
            workspace: workspace,
            scheduleId: row.scheduleId,
            grantId: row.grantId,
            activationId: row.activationId!,
          );
          if (mounted &&
              version == revision &&
              !withdrawing.contains(row.grantId) &&
              (outcome.runId != null ||
                  outcome.skipReason != null ||
                  outcome.reconciliationRequired)) {
            setState(() => results[row.grantId] = outcome);
          }
        } catch (err) {
          failed ??= err;
        }
      }
      if (failed != null && mounted && version == revision) {
        await refresh();
        if (mounted && foreground) setState(() => error = message(failed!));
      }
    } finally {
      polling = false;
    }
  }

  Future<void> mutate(
    Future<void> Function() action, {
    bool Function()? confirmed,
  }) async {
    if (busy) return;
    final version = revision;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await action();
      if (mounted && version == revision) await refresh();
    } catch (err) {
      if (mounted && version == revision) {
        await refresh();
        if (mounted && foreground && !(ready && (confirmed?.call() ?? false))) {
          setState(() => error = message(err));
        }
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> save() => mutate(() async {
    final skill = widget.skill;
    final model = widget.model;
    if (skill == null || model == null || !skill.enabled) return;
    final draft = pending ??= api.DailySummaryRequest(
      scheduleId: _newId(),
      grantId: _newId(),
      instruction: input.text.trim(),
      timeZone: zone.text.trim(),
      minuteOfDay: time.hour * 60 + time.minute,
      modelId: model.modelId,
      templateDigest: skill.digest,
      templateRevision: skill.revision,
    );
    await api.grantDailySummary(
      handle: widget.handle,
      workspace: workspace,
      request: draft,
    );
  }, confirmed: () => pending == null);
  Future<void> withdraw(api.LocalSummaryRow row) async {
    if (withdrawing.contains(row.grantId)) return;
    setState(() => withdrawing.add(row.grantId));
    try {
      await api.withdrawLocalSummary(
        handle: widget.handle,
        scheduleId: row.scheduleId,
        grantId: row.grantId,
      );
      if (mounted) await refresh();
    } catch (err) {
      if (mounted && foreground) setState(() => error = message(err));
    } finally {
      if (mounted) setState(() => withdrawing.remove(row.grantId));
    }
  }

  api.LocalSummaryTick? resultFor(api.LocalSummaryRow row) {
    final received = results[row.grantId];
    if (received != null &&
        (received.scheduledUtc != null || received.runId != null)) {
      return received;
    }
    final latest = receipts[row.grantId];
    if (latest == null) return received;
    return api.LocalSummaryTick(
      scheduledUtc: latest.scheduledUtc,
      runId: latest.runId,
      skipReason: latest.skipReason,
      reconciliationRequired: received?.reconciliationRequired ?? false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final canSave =
        ready && !busy && widget.skill?.enabled == true && widget.model != null;
    return ExpansionTile(
      title: const Text('本地定时摘要'),
      childrenPadding: const EdgeInsets.all(12),
      expandedAlignment: Alignment.centerLeft,
      children: [
        const Text('摘要使用此工作区已启用的文本摘要模板和本机模型。应用在前台且已选择此工作区时检查触发时间。'),
        if (error != null) SelectableText('调度状态：$error'),
        Row(
          children: [
            TextButton(
              onPressed: busy ? null : refresh,
              child: const Text('刷新定时任务'),
            ),
            TextButton(
              onPressed: canSave
                  ? () => setState(() => editing = !editing)
                  : null,
              child: Text(editing ? '收起表单' : '新建每日摘要'),
            ),
          ],
        ),
        if (widget.skill?.enabled != true) const Text('请先启用文本摘要模板。'),
        if (editing) ...[
          TextField(
            controller: input,
            enabled: !busy,
            maxLines: 3,
            decoration: const InputDecoration(labelText: '要摘要的文本'),
            onChanged: (_) => setState(() => pending = null),
          ),
          TextField(
            controller: zone,
            enabled: !busy,
            decoration: const InputDecoration(
              labelText: 'IANA 时区，例如 Asia/Shanghai',
            ),
            onChanged: (_) => setState(() => pending = null),
          ),
          TextButton(
            onPressed: busy
                ? null
                : () async {
                    final selected = await showTimePicker(
                      context: context,
                      initialTime: time,
                    );
                    if (mounted && selected != null) {
                      setState(() {
                        time = selected;
                        pending = null;
                      });
                    }
                  },
            child: Text('每日 ${_clock(time.hour * 60 + time.minute)}'),
          ),
          const Text('授权有效期 30 天，每次最多 10 分钟，平台费用为 0。保存后可单独启用定时执行。'),
          FilledButton(
            onPressed:
                canSave &&
                    input.text.trim().isNotEmpty &&
                    zone.text.trim().isNotEmpty
                ? save
                : null,
            child: const Text('保存本机授权'),
          ),
        ],
        for (final row in rows) summaryTile(row),
      ],
    );
  }

  Widget summaryTile(api.LocalSummaryRow row) {
    final last = resultFor(row);
    return ListTile(
      key: ValueKey('local-summary-row-${row.scheduleId}'),
      title: Text(
        '${row.timeZone} · ${_clock(row.firstMinute)}${row.lastMinute == row.firstMinute ? '' : '–${_clock(row.lastMinute)} / ${row.intervalMinutes} 分钟'}',
      ),
      subtitle: Text(
        [
          '周 ${row.weekdays.join("、")} · ${row.activationId == null ? '已授权，待启用' : '已启用'}',
          if (last?.scheduledUtc case final String utc) '最近触发 $utc',
          if (last?.reconciliationRequired == true) '上次执行需要核对',
          if (last?.skipReason == 'manual_priority') '本次已让位给手动会话',
          if (last?.skipReason == 'auto_in_flight') '上一任务仍在执行',
          if (last?.phase != null) '最近结果：${last!.phase}',
        ].join('\n'),
      ),
      trailing: Wrap(
        children: [
          if (row.activationId == null)
            TextButton(
              onPressed: busy || widget.model?.modelId != row.modelId
                  ? null
                  : () => mutate(
                      () => api.activateLocalSummary(
                        handle: widget.handle,
                        workspace: workspace,
                        scheduleId: row.scheduleId,
                        grantId: row.grantId,
                        activationId: activations.putIfAbsent(
                          row.grantId,
                          _newId,
                        ),
                      ),
                    ),
              child: const Text('启用'),
            ),
          if (last?.runId case final String id)
            TextButton(
              onPressed: () => widget.openRun(id),
              child: Text(last?.phase == 'completed' ? '查看结果' : '查看会话'),
            ),
          TextButton(
            onPressed: withdrawing.contains(row.grantId)
                ? null
                : () => withdraw(row),
            child: const Text('撤销'),
          ),
        ],
      ),
    );
  }
}
