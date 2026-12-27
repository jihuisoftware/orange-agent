import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'owned_model.dart';
import 'goal_rules.dart';

import 'src/rust/api/host.dart' show BridgeError;
import 'studio_routing.dart' show ModelNeed;
import 'src/rust/api/owned_node.dart';

typedef DeviceGoalDraft = ({
  String id,
  String revision,
  List<OwnedRunStep> steps,
});

class OwnedRunDialog extends StatelessWidget {
  const OwnedRunDialog({
    super.key,
    required this.handle,
    required this.device,
    this.target,
    this.source,
    this.toWorkspaceDraft,
  }) : assert(target == null || source == null);
  final String handle;
  final OwnedDevice device;
  final DeviceGoalDraft? source;
  final bool Function(String)? toWorkspaceDraft;
  final ({String id, String fingerprint})? target;
  @override
  Widget build(BuildContext context) => _RunSession(
    key: ValueKey((handle, device, target, source)),
    source: source,
    toWorkspaceDraft: toWorkspaceDraft,
    target: target,
    handle: handle,
    device: device,
  );
}

// Dispose pending approvals, visible answers and in-flight checks together.
class _RunSession extends StatefulWidget {
  const _RunSession({
    required super.key,
    required this.handle,
    required this.device,
    required this.target,
    required this.source,
    required this.toWorkspaceDraft,
  });

  final String handle;
  final OwnedDevice device;
  final DeviceGoalDraft? source;
  final bool Function(String)? toWorkspaceDraft;
  final ({String id, String fingerprint})? target;

  @override
  State<_RunSession> createState() => _RunState();
}

class _Draft {
  String text = '', requiredText = '';
  bool previous = false;
  int tokens = 128, delay = 0;
  OwnedRunStep get step => OwnedRunStep(
    text: text.trim(),
    previous: previous,
    requiredText: requiredText.trim(),
    maxTokens: tokens,
    delaySeconds: delay,
  );
}

enum _Action { sync, cancel, delete, pause, resume }

String _time(String value) {
  final n = int.tryParse(value);
  if (n == null || n < 0 || n > 8640000000000) return '未知';
  return DateTime.fromMillisecondsSinceEpoch(n * 1000)
      .toString()
      .split('.')
      .first;
}

String planStateLabel(String state) => switch (state) {
  'unavailable' => '设备授权已失效',
  'queued' => '排队中',
  'not_admitted' => '设备未接收',
  'running' => '正在执行',
  'cancelling' => '正在取消',
  'completed' => '已完成',
  'expired' => '已过期',
  'failed' => '未通过执行或结果检查',
  'cancelled' => '已取消',
  'unknown' => '执行结果未知，节点不会重跑',
  'deleted' => '已删除',
  'cancel_pending' => '取消待核对',
  'delete_pending' => '删除待核对',
  _ => '提交待核对',
};

bool canFollow(OwnedRun row) => const {
  'queued',
  'running',
  'cancelling',
  'unconfirmed',
  'cancel_pending',
}.contains(row.state);

String waitLabel(OwnedRunWait reason) => switch (reason.reason) {
  'held' => '此计划已暂停，截止时间不变',
  'scheduled' => '等待定时启动',
  'step_delay' => '等待下一步的执行时间',
  'paused' => '设备已暂停，请在节点上恢复',
  'busy' => '设备正在执行其他任务',
  'behind' => '前面还有计划等待执行',
  'dispatch' => '已到执行时间，等待节点调度',
  'gpu_busy' => '等待其他进程释放显卡',
  'memory_low' => '等待显存释放',
  'probe_unavailable' => '暂时无法核对显卡状态',
  'recovery' => '等待节点确认资源回收',
  'closing' => '节点正在关闭，恢复后请同步原任务',
  _ => '等待节点更新',
};

class _RunTiming extends StatefulWidget {
  const _RunTiming({required this.row, required this.following});
  final OwnedRun row;
  final bool following;
  @override
  State<_RunTiming> createState() => _RunTimingState();
}

class _RunTimingState extends State<_RunTiming> {
  late final Timer clock;
  @override
  void initState() {
    super.initState();
    clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    clock.cancel();
    super.dispose();
  }

  String remaining(int seconds) {
    final h = seconds ~/ 3600;
    final m = seconds ~/ 60 % 60;
    final s = seconds % 60;
    return h > 0
        ? '$h小时 $m分'
        : m > 0
        ? '$m分 $s秒'
        : '$s秒';
  }

  @override
  Widget build(BuildContext context) {
    final row = widget.row;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final deadline = int.tryParse(row.deadlineUnix) ?? 0;
    final due = int.tryParse(row.nextUnix ?? '') ?? 0;
    final waiting = row.state == 'queued' ? row.waiting : null;
    final color = Theme.of(context).colorScheme;
    final timed =
        waiting?.reason == 'scheduled' || waiting?.reason == 'step_delay';
    final expired = deadline <= now;
    return Container(
      padding: const EdgeInsets.all(12),
      margin: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        color: color.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                widget.following ? Icons.sync : Icons.schedule,
                size: 18,
                color: color.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  expired
                      ? '已到本机预计截止时间，请以节点回执为准'
                      : waiting != null
                      ? waitLabel(waiting)
                      : planStateLabel(row.state),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
            ],
          ),
          if (waiting != null) ...[
            if (waiting.reason == 'memory_low' &&
                waiting.freeMib != null &&
                waiting.minimumMib != null)
              Text(
                '检查时可用 ${waiting.freeMib} MiB，要求 ${waiting.minimumMib} MiB，尚差 ${waiting.minimumMib! - waiting.freeMib!} MiB',
              ),
            Text(
              '上次节点记录 ${_time(waiting.observedUnix)}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          const SizedBox(height: 8),
          Semantics(
            label: '已完成步骤',
            value: '${row.completed}/${row.total}',
            child: Row(
              children: [
                for (int i = 0; i < row.total && i < 4; i++)
                  Expanded(
                    child: Container(
                      margin: const EdgeInsets.symmetric(horizontal: 2),
                      height: 5,
                      decoration: BoxDecoration(
                        color: i < row.completed
                            ? color.primary
                            : color.outlineVariant,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          if (row.state == 'queued' && row.nextUnix != null) ...[
            Text('第 ${row.completed + 1} 步最早执行 ${_time(row.nextUnix!)}'),
            if (timed && !expired)
              Text(
                due > now
                    ? '距离最早执行还有 ${remaining(due - now)}'
                    : '已到预计执行时间，等待下次同步',
              ),
          ],
          Text(
            '截止 ${_time(row.deadlineUnix)}${expired ? "" : " · 剩余 ${remaining(deadline - now)}"}',
          ),
        ],
      ),
    );
  }
}

class _RunState extends State<_RunSession> with WidgetsBindingObserver {
  late final String handle = widget.handle;
  String get peer => widget.device.peer;
  String? selectedModel;
  List<OwnedDevice> profiles = const [];
  String get chosen => selectedModel ?? widget.device.modelSha256;

  Future<void> loadProfiles() async {
    if (busy || review != null || !editing) return;
    final n = ++epoch;
    setState(() {
      busy = true;
      note = null;
    });
    try {
      final list = await ownedPlanModels(handle: handle, peer: peer);
      if (!current(n)) return;
      if (!list.contains(widget.device) ||
          list.any(
            (v) =>
                v.peer != peer ||
                v.device != widget.device.device ||
                v.endpoint != widget.device.endpoint ||
                v.backend != widget.device.backend ||
                v.state != 'ready',
          )) {
        throw const FormatException();
      }
      setState(() {
        busy = false;
        profiles = list;
        if (!list.any((v) => v.modelSha256 == chosen)) {
          note = '之前选用的模型不可用。请重新选择，不会自动换模型。';
        } else if (list.length == 1) {
          note = '该节点目前只为计划开放了配对模型。';
        }
      });
    } catch (_) {
      if (current(n)) {
        setState(() {
          busy = false;
          profiles = const [];
          note = '无法核对计划模型，请检查连接及配对。未切换模型。';
        });
      }
    }
  }

  List<OwnedRun> rows = [];
  List<_Draft> drafts = [_Draft()];
  DeviceGoalDraft? source;
  ({String id, String fingerprint})? submittedTarget;
  ({String id, String fingerprint})? get target =>
      widget.target ?? submittedTarget;
  final accepted = <int>{};
  final scroll = ScrollController();
  int start = 0, window = 3600, epoch = 0;
  bool busy = false, editing = false;
  String? note, pendingDelete, pendingHold;
  OwnedRunReview? review;
  OwnedRun? answer;
  Timer? poll;
  String? following, naming;
  String draftName = "";
  Future<void>? reading;

  void stopFollowing() {
    poll?.cancel();
    poll = null;
    following = null;
    naming = null;
    draftName = "";
    pendingHold = null;
  }

  void follow(OwnedRun row) {
    if (busy) return;
    final ticket = ++epoch;
    setState(() {
      hideAnswer();
      stopFollowing();
      following = row.id;
      pendingDelete = null;
      note = '只查询原任务的进度。停止跟踪不会取消任务。';
    });
    reading = progress(ticket, row, reading);
  }

  Future<OwnedRun> readProgress(OwnedRun row) async {
    final update = await inspectOwnedRunProgress(
      handle: handle,
      peer: peer,
      id: row.id,
    );
    if (update.id != row.id ||
        update.peer != peer ||
        update.modelSha256 != row.modelSha256 ||
        update.fingerprint != row.fingerprint ||
        update.total != row.total ||
        update.completed < row.completed ||
        update.deadlineUnix != row.deadlineUnix ||
        update.result != null) {
      throw const FormatException();
    }
    return update;
  }

  Future<void> progress(int ticket, OwnedRun row, Future<void>? prior) async {
    // A completed native read advances the receipt revision, even when the
    // dialog stopped following it. Never race it with another operation.
    if (prior != null) await prior;
    if (!current(ticket) || following != row.id) return;
    try {
      final update = await readProgress(row);
      if (!current(ticket) || following != row.id) return;
      setState(() {
        rows = [for (final old in rows) old.id == row.id ? update : old];
        if (!canFollow(update)) {
          stopFollowing();
          note = update.state == 'completed'
              ? '计划已完成。点击“同步结果”取回答案。'
              : '任务状态 · ${planStateLabel(update.state)}';
          return;
        }
        note = '正在跟踪原任务 · 只查询进度，不取回答案。';
        final due = int.tryParse(update.nextUnix ?? '') ?? 0;
        final delay = (due - DateTime.now().millisecondsSinceEpoch ~/ 1000)
            .clamp(5, 30);
        poll = Timer(Duration(seconds: delay), () {
          if (current(ticket) && following == update.id) {
            reading = progress(ticket, update, null);
          }
        });
      });
    } catch (e) {
      if (!current(ticket) || following != row.id) return;
      stopFollowing();
      note = switch (e is BridgeError ? e.code : '') {
        'OWNED_DENIED' => '设备已撤销授权，已停止跟踪。',
        'OWNED_NOT_FOUND' => '设备不支持仅查进度或未找到原任务。未重发计划。',
        _ => '跟踪已暂停。请检查连接后重新跟踪原编号，未重发计划。',
      };
      await load();
    }
  }

  Timer? expiry, visibility;
  // A successful read advances the native receipt revision. Canceling the
  // visibility timer cannot cancel a read that has already left the process.
  final checks = <String, Future<bool>>{};
  bool current(int n) => mounted && n == epoch;
  int get tokens => drafts.fold(0, (sum, d) => sum + d.tokens);
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    source = widget.source;
    if (source case final seed?) {
      editing = true;
      drafts = [
        for (final s in seed.steps)
          _Draft()
            ..text = s.text
            ..requiredText = s.requiredText
            ..tokens = s.maxTokens
            ..delay = s.delaySeconds
            ..previous = s.previous,
      ];
    } else {
      unawaited(load());
    }
  }

  void top() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && scroll.hasClients) scroll.jumpTo(0);
    });
  }

  Future<void> discard(String id) async {
    try {
      await discardOwnedRun(handle: handle, id: id);
    } catch (_) {
      /* The in-memory ticket also expires and cannot authorize another plan. */
    }
  }

  void hideAnswer() {
    visibility?.cancel();
    expiry?.cancel();
    answer = null;
  }

  Future<bool> verifyAnswer(OwnedRun shown) async {
    try {
      final live = await syncOwnedRun(handle: handle, peer: peer, id: shown.id);
      return live == shown;
    } catch (_) {
      return false;
    }
  }

  Future<void> copyAnswer(OwnedRun shown) async {
    final stage = widget.toWorkspaceDraft;
    if (stage == null ||
        busy ||
        answer != shown ||
        shown.result == null ||
        (shown.validation != null && shown.validation != 'passed')) {
      return;
    }
    final n = ++epoch;
    hideAnswer();
    setState(() {
      busy = true;
      note = '正在向设备核对回答和访问权限…';
    });

    // Await any older read first. Always perform a fresh authorized read
    // after the explicit copy action, even if the monitor just succeeded.
    final prior = checks[shown.id];
    final priorValid = prior == null || await prior;
    if (!current(n)) return;
    final valid = priorValid && await verifyAnswer(shown);
    if (!mounted || n != epoch) return;
    if (ModalRoute.of(context)?.isCurrent != true) {
      setState(() {
        busy = false;
        note = '已离开确认页，没有复制。';
      });
      return;
    }
    final expiryUnix = int.tryParse(shown.expiresUnix ?? '') ?? 0;
    if (!valid || expiryUnix * 1000 <= DateTime.now().millisecondsSinceEpoch) {
      note = '无法核对原回答或授权，未复制。请重新同步。';
      await load();
      return;
    }
    if (stage(shown.result!)) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      busy = false;
      note = '任务页已有草稿或正在执行，未覆盖。请处理后重新同步。';
    });
  }

  void monitorAnswer(int ticket, String id) {
    visibility?.cancel();
    visibility = Timer(const Duration(seconds: 5), () async {
      final shown = answer;
      if (!current(ticket) || shown == null || shown.id != id) return;
      final check = checks.putIfAbsent(id, () => verifyAnswer(shown));
      final valid = await check;
      if (identical(checks[id], check)) checks.remove(id);
      if (!current(ticket) || answer?.id != id) return;
      if (valid) {
        monitorAnswer(ticket, id);
        return;
      }
      hideAnswer();
      note = '设备回答或访问权限已变化，已收起内容。';
      await load();
    });
  }

  void clear() {
    stopFollowing();
    epoch++;
    hideAnswer();
    if (review case final r?) unawaited(discard(r.id));
    review = null;
    answer = null;
    pendingDelete = null;
    accepted.clear();
    note = null;
    busy = false;
  }

  void hide() {
    clear();
    selectedModel = null;
    profiles = const [];
    source = null;
    drafts = [_Draft()];
    editing = false;
    rows = [];
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    hide();
    scroll.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      setState(hide);
    } else {
      unawaited(load());
    }
  }

  Future<void> load() async {
    stopFollowing();
    hideAnswer();
    final n = ++epoch;
    setState(() {
      busy = true;
      answer = null;
      pendingDelete = null;
    });
    try {
      final target = this.target;
      final List<OwnedRun> list;
      if (target == null) {
        list = await listOwnedRuns(handle: handle, peer: peer);
      } else {
        final row = await openDevicePlan(
          handle: handle,
          peer: peer,
          device: widget.device.device,
          id: target.id,
          fingerprint: target.fingerprint,
        );
        if (row.peer != peer ||
            row.id != target.id ||
            row.fingerprint != target.fingerprint ||
            row.result != null) {
          throw const FormatException();
        }
        list = [row];
      }
      if (!current(n)) return;
      setState(() {
        rows = list;
        busy = false;
      });
    } catch (_) {
      if (current(n)) {
        setState(() {
          hide();
          note = target == null
              ? '无法读取本机记录，请核对设备授权。'
              : '本机找不到原计划，或配对已撤销。请关闭并刷新任务进度。';
        });
      }
    }
  }

  void back() {
    setState(() {
      clear();
      editing = false;
      source = null;
      drafts = [_Draft()];
    });
    top();
  }

  Future<void> prepare() async {
    if (busy || review != null) return;
    final steps = drafts.map((e) => e.step).toList();
    if (steps.any(
          (s) =>
              s.text.isEmpty ||
              utf8.encode(s.text).length > 1800 ||
              utf8.encode(s.requiredText).length > 120,
        ) ||
        tokens > 1024 ||
        drafts.fold<int>(0, (sum, e) => sum + e.delay) >= window) {
      setState(() => note = '请核对每步文本、检查词、等待时间和总输出上限。');
      top();
      return;
    }
    final n = ++epoch;
    setState(() {
      busy = true;
      note = null;
    });
    try {
      final origin = source;
      final r = await reviewOwnedRunV2(
        modelSha256: selectedModel,
        goal: origin == null
            ? null
            : OwnedGoalLink(id: origin.id, revision: origin.revision),
        handle: handle,
        peer: peer,
        steps: steps,
        startDelay: start,
        windowSeconds: window,
      );
      if (!current(n)) {
        await discard(r.id);
        return;
      }
      if (r.device != widget.device ||
          r.modelSha256 != chosen ||
          !listEquals(r.steps, steps) ||
          r.approvals.length != steps.length ||
          r.approvals.toSet().length != steps.length) {
        await discard(r.id);
        throw const FormatException();
      }
      if (!current(n)) return;
      final ms =
          int.parse(r.approveByUnix) * 1000 -
          DateTime.now().millisecondsSinceEpoch;
      expiry = Timer(Duration(milliseconds: ms.clamp(0, 120000)), () {
        if (current(n)) {
          setState(() {
            clear();
            note = '预览已过期，没有发送。';
          });
        }
      });
      setState(() {
        busy = false;
        review = r;
      });
    } catch (e) {
      if (current(n)) {
        setState(() {
          busy = false;
          note = switch (e is BridgeError ? e.code : '') {
            'GOAL_CHANGED' => '原目标已变更，请关闭并重新打开。',
            'TEXT_LOCAL_ONLY' => ModelNeed.privateNotice,
            'OWNED_PLAN_MODEL_MISSING' => '所选计划模型已停用，请刷新计划模型。未提交。',
            _ => '无法生成预览，请检查设备、输入与配对权限。',
          };
        });
      }
    }
    top();
  }

  Future<void> submit() async {
    final r = review;
    if (r == null || busy || accepted.length != r.steps.length) return;
    final n = ++epoch;
    expiry?.cancel();
    setState(() {
      if (source != null) {
        submittedTarget = (id: r.id, fingerprint: r.fingerprint);
      }
      busy = true;
      review = null;
      editing = false;
      source = null;
      drafts = [_Draft()];
      accepted.clear();
    });
    top();
    try {
      final row = await submitOwnedRun(
        handle: handle,
        id: r.id,
        approvals: r.approvals,
      );
      if (!current(n)) return;
      if (row.id != r.id ||
          row.peer != peer ||
          row.modelSha256 != r.modelSha256 ||
          row.fingerprint != r.fingerprint) {
        throw const FormatException();
      }
      note = '节点已接收。可以关闭桌面，稍后同步原任务。';
    } catch (e) {
      if (!current(n)) return;
      note = switch (e is BridgeError ? e.code : '') {
        'GOAL_CHANGED' => '原目标已变更，未提交。请关闭并重新打开。',
        'OWNED_RUN_NOT_ADMITTED' => '计划未入队。请检查设备是否暂停、队列是否已满或设备是否需要恢复。',
        'OWNED_NOT_FOUND' => '节点可能尚不支持计划任务。不会改发单次问题。',
        _ => '接收结果未确认，请同步原编号，不会自动重发。',
      };
    }
    await load();
  }

  void editName(OwnedRun row) {
    if (busy) return;
    setState(() {
      epoch++;
      hideAnswer();
      stopFollowing();
      pendingDelete = null;
      note = null;
      naming = row.id;
      draftName = row.localName ?? '';
    });
  }

  Future<void> saveName(OwnedRun row) async {
    if (busy || naming != row.id) return;
    final ticket = ++epoch;
    final name = draftName.trim();
    setState(() => busy = true);
    try {
      await nameDevicePlan(
        handle: handle,
        peer: peer,
        id: row.id,
        fingerprint: row.fingerprint,
        previous: row.localName,
        name: name,
      );
      if (!current(ticket)) return;
      note = name.isEmpty ? '已清除本机名称。' : '已保存本机名称。';
    } catch (e) {
      if (!current(ticket)) return;
      note = e is BridgeError && e.code == 'OWNED_INVALID'
          ? '名称过长或包含不可显示的字符。'
          : '名称未保存，请核对最新的计划记录。';
    }
    await load();
  }

  Future<void> act(OwnedRun row, _Action action) async {
    if (busy) return;
    final control = action == _Action.pause || action == _Action.resume;
    if (control && pendingHold != row.id) {
      setState(() {
        epoch++;
        stopFollowing();
        hideAnswer();
        pendingDelete = null;
        pendingHold = row.id;
        note = null;
      });
      return;
    }
    stopFollowing();
    if (action == _Action.delete && pendingDelete != row.id) {
      setState(() {
        hideAnswer();
        pendingDelete = row.id;
      });
      return;
    }
    hideAnswer();
    final n = ++epoch;
    setState(() {
      busy = true;
      note = null;
      pendingDelete = null;
    });
    if (reading case final pending?) {
      await pending;
      if (!current(n)) return;
    }
    final check = checks[row.id];
    if (check != null) {
      setState(() => note = '正在核对原任务，请稍候。');
      final valid = await check;
      if (!current(n)) return;
      if (!valid) {
        note = '未能复核原任务，本次操作已停止。请核对授权后重新同步。';
        await load();
        return;
      }
    }
    try {
      final result = await switch (action) {
        _Action.pause || _Action.resume => setOwnedRunPaused(
          handle: handle,
          peer: peer,
          id: row.id,
          completed: row.completed,
          controlRevision: row.waiting!.controlRevision,
          pause: action == _Action.pause,
        ),
        _Action.sync => syncOwnedRun(handle: handle, peer: peer, id: row.id),
        _Action.cancel => cancelOwnedRun(
          handle: handle,
          peer: peer,
          id: row.id,
        ),
        _Action.delete => forgetOwnedRun(
          handle: handle,
          peer: peer,
          id: row.id,
        ),
      };
      if (!current(n)) return;
      if (result.fingerprint != row.fingerprint ||
          result.id != row.id ||
          result.peer != peer) {
        throw const FormatException();
      }
      setState(() {
        final meta = OwnedRun(
          modelSha256: result.modelSha256,
          localName: result.localName,
          waiting: result.waiting,
          id: result.id,
          peer: result.peer,
          fingerprint: result.fingerprint,
          state: result.state,
          completed: result.completed,
          total: result.total,
          deadlineUnix: result.deadlineUnix,
          nextUnix: result.nextUnix,
          expiresUnix: result.expiresUnix,
        );
        rows = [for (final old in rows) old.id == row.id ? meta : old];
        busy = false;
        if (action == _Action.sync &&
            result.state == 'completed' &&
            result.result != null) {
          answer = result;
          monitorAnswer(n, result.id);
          final ms =
              int.parse(result.expiresUnix!) * 1000 -
              DateTime.now().millisecondsSinceEpoch;
          expiry = Timer(Duration(milliseconds: ms.clamp(0, 120000)), () {
            if (current(n)) setState(hideAnswer);
          });
        }
        note = switch (action) {
          _Action.pause => '已暂停此计划，原截止时间不变。',
          _Action.resume => '已恢复原计划，不会重复执行已完成的步骤。',
          _ => '已同步 · ${planStateLabel(result.state)}',
        };
      });
    } catch (e) {
      if (!current(n)) return;
      if (e is BridgeError &&
          const {
            'GOAL_CHANGED',
            'STUDIO_CHANGED',
            'STUDIO_LOCKED',
          }.contains(e.code)) {
        note = '原目标、会话或项目授权不可用，无法读取回答或恢复执行。仍可在设备计划里取消任务或删除结果。';
        await load();
        return;
      }
      var denied = e is BridgeError && e.code == 'OWNED_DENIED';
      if (control && !denied) {
        // The native host consumed the old revision before POST. Recover only
        // the original metadata and never resend or transfer the answer.
        try {
          final state = await readProgress(row);
          if (!current(n)) return;
          final wait = state.waiting;
          final matched =
              state.state == 'queued' &&
              wait != null &&
              wait.controlRevision == row.waiting!.controlRevision + 1 &&
              (wait.reason == 'held') == (action == _Action.pause);
          setState(() {
            rows = [for (final old in rows) old.id == row.id ? state : old];
            busy = false;
            note = matched
                ? (action == _Action.pause ? '已核对原任务，计划已暂停。' : '已核对原任务，计划已恢复。')
                : '未确认本次变更，已刷新原任务。请按当前状态操作，不会自动重发。';
          });
          top();
          return;
        } catch (readError) {
          if (!current(n)) return;
          denied = readError is BridgeError && readError.code == 'OWNED_DENIED';
        }
      }
      note = denied
          ? '授权已撤销。请重新核对设备。'
          : control
          ? '暂停或恢复未确认。请跟踪原任务核对状态，不会自动重复操作。'
          : '未能核对本次操作。仅查询原任务，不会重发问题。';
      await load();
    }
    top();
  }

  @override
  Widget build(BuildContext context) {
    final r = review;
    return Dialog(
      insetPadding: const EdgeInsets.all(18),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 670, maxHeight: 740),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 10, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      r != null
                          ? '逐步批准'
                          : editing
                          ? source == null
                                ? '新建计划'
                                : '核对设备计划'
                          : target == null
                          ? '设备计划任务'
                          : '设备计划详情',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭计划任务',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
            ),
            if (busy) const LinearProgressIndicator(),
            Expanded(
              child: ListView(
                key: const ValueKey("device-plan-body"),
                controller: scroll,
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                children: [
                  Text(
                    '${widget.device.endpoint} · ${widget.device.backend} · 配对模型 ${ownedModelLabel(widget.device.modelSha256)}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  if (note != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Text(note!),
                    ),
                  if (r != null)
                    ...preview(r)
                  else if (editing)
                    ...edit()
                  else
                    ...history(),
                ],
              ),
            ),
            if (r != null || editing) ...[
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 8,
                ),
                child: r != null ? previewActions(r) : editActions(),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Iterable<Widget> history() sync* {
    yield const SizedBox(height: 10);
    yield const Text('本机保存任务编号、摘要和上次进度。跟踪只查询状态，离开面板即停止。同步结果后最多显示两分钟。');
    yield Wrap(
      spacing: 8,
      children: [
        if (target == null && widget.source == null)
          FilledButton.icon(
            onPressed: busy
                ? null
                : () => setState(() {
                    clear();
                    editing = true;
                    selectedModel = null;
                    profiles = const [];
                    start = 0;
                    window = 3600;
                  }),
            icon: const Icon(Icons.add),
            label: const Text('新建计划'),
          ),
        TextButton(onPressed: busy ? null : load, child: const Text('重读本机记录')),
      ],
    );
    if (answer case final a?) {
      yield SelectableText(a.result!, key: const ValueKey('run-result'));
      if (a.validation case final report?) {
        yield Text(
          report == 'passed'
              ? '定稿格式检查通过，请核对内容。'
              : '定稿未通过检查 · ${report.split(",").map((e) => goalIssueLabel(e)).join("、")}。未追加调用。',
        );
      }
      if (widget.toWorkspaceDraft != null &&
          (a.validation == null || a.validation == 'passed')) {
        yield const Text(
          '复制时会重新向设备核对授权。只放入空白任务草稿作为参考，不启动任务、不继承工作区权限。复制后是独立文本，切到后台会清除草稿。',
        );
        yield OutlinedButton.icon(
          key: const ValueKey('run-to-draft'),
          icon: const Icon(Icons.note_add_outlined),
          onPressed: busy ? null : () => copyAnswer(a),
          label: const Text('复制为本机任务草稿'),
        );
      }
      yield Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          onPressed: () => setState(hideAnswer),
          child: const Text('隐藏回答'),
        ),
      );
    }
    if (rows.isEmpty && !busy && target == null && widget.source == null) {
      yield const Text('这台设备还没有计划任务。');
    }
    for (final row in rows) {
      yield const Divider();
      if (naming == row.id) {
        yield TextFormField(
          key: ValueKey('name-${row.id}'),
          initialValue: draftName,
          autofocus: true,
          enabled: !busy,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(
            labelText: '本机名称',
            hintText: '例如，周报整理',
            helperText: '只保存在本机，留空可清除。',
            border: OutlineInputBorder(),
          ),
          maxLength: 48,
          onChanged: (text) => draftName = text,
          onFieldSubmitted: (_) => saveName(row),
        );
        yield Wrap(
          spacing: 8,
          children: [
            FilledButton(
              onPressed: busy ? null : () => saveName(row),
              child: const Text('保存名称'),
            ),
            TextButton(
              onPressed: busy ? null : () => setState(stopFollowing),
              child: const Text('放弃修改'),
            ),
          ],
        );
        continue;
      }
      yield Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('执行模型 ${ownedModelLabel(row.modelSha256)}'),
                if (row.localName case final name?)
                  Text(name, style: Theme.of(context).textTheme.titleSmall),
                Text(
                  '${planStateLabel(row.state)} · ${row.completed}/${row.total} 步',
                ),
              ],
            ),
          ),
          if (row.state != 'deleted' && row.state != 'delete_pending')
            IconButton(
              tooltip: '设置本机名称',
              icon: const Icon(Icons.edit_outlined, size: 18),
              onPressed: busy ? null : () => editName(row),
            ),
        ],
      );
      yield SelectableText(
        row.id,
        style: Theme.of(context).textTheme.bodySmall,
      );
      final held = row.waiting?.reason == 'held';
      if (canFollow(row)) {
        yield _RunTiming(row: row, following: following == row.id);
      }
      if (pendingHold == row.id) {
        yield Text(
          held
              ? '恢复后，已到时间的步骤可能立即开始。只继续这份已批准的计划。'
              : '只暂停这份计划。其他任务不受影响，暂停期间仍会到期。',
        );
      }
      if (row.state == 'not_admitted') {
        yield const Text('本次计划未入队。设备恢复接收后，请新建并重新批准。');
      } else if (row.state != 'deleted') {
        yield Wrap(
          spacing: 6,
          children: [
            if (row.state == 'queued' && row.waiting != null) ...[
              OutlinedButton(
                key: ValueKey('hold-${row.id}'),
                onPressed: busy
                    ? null
                    : () => act(row, held ? _Action.resume : _Action.pause),
                child: Text(
                  pendingHold == row.id
                      ? (held ? '确认恢复' : '确认暂停')
                      : (held ? '恢复计划' : '暂停计划'),
                ),
              ),
              if (pendingHold == row.id)
                TextButton(
                  onPressed: () => setState(() => pendingHold = null),
                  child: const Text('返回'),
                ),
            ],
            if (canFollow(row))
              TextButton.icon(
                key: ValueKey('follow-${row.id}'),
                icon: Icon(
                  following == row.id ? Icons.pause_circle_outline : Icons.sync,
                ),
                onPressed: busy
                    ? null
                    : () {
                        if (following != row.id) {
                          follow(row);
                          return;
                        }
                        setState(() {
                          epoch++;
                          stopFollowing();
                          note = '已停止跟踪。节点上的计划未取消。';
                        });
                      },
                label: Text(following == row.id ? '停止跟踪' : '跟踪进度'),
              ),
            OutlinedButton(
              onPressed: busy ? null : () => act(row, _Action.sync),
              child: const Text('同步结果'),
            ),
            if ([
              'queued',
              'running',
              'unconfirmed',
              'cancel_pending',
            ].contains(row.state))
              TextButton(
                onPressed: busy ? null : () => act(row, _Action.cancel),
                child: const Text('取消计划'),
              ),
            if ([
              'completed',
              'unknown',
              'expired',
              'failed',
              'cancelled',
              'delete_pending',
            ].contains(row.state))
              TextButton(
                onPressed: busy ? null : () => act(row, _Action.delete),
                child: Text(pendingDelete == row.id ? '确认删除设备回答' : '删除设备回答'),
              ),
            if (pendingDelete == row.id)
              TextButton(
                onPressed: () => setState(() => pendingDelete = null),
                child: const Text('保留'),
              ),
          ],
        );
      }
    }
  }

  Widget select(
    String label,
    int value,
    Map<int, String> items,
    ValueChanged<int> onChange,
  ) => SizedBox(
    width: 200,
    child: DropdownButtonFormField<int>(
      initialValue: value,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      items: [
        for (final e in items.entries)
          DropdownMenuItem(
            value: e.key,
            child: Text(e.value, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: busy
          ? null
          : (v) {
              if (v != null) setState(() => onChange(v));
            },
    ),
  );
  Iterable<Widget> edit() sync* {
    final linked = source != null;
    yield Text(
      linked
          ? '请核对下方完整文本和检查词。后续步骤会附带这台设备上一步的回答。可在此调整时间和输出上限，修改文本请返回原目标。切后台会清除设备草稿。'
          : '最多 4 步，仅发送下方文本。请勿输入密钥。切后台会清除未提交的内容。',
    );
    yield Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          '整份计划使用 ${ownedModelLabel(chosen)}',
          key: const ValueKey('run-current-model'),
        ),
        if (widget.device.backend == 'nvidia-llama.cpp')
          TextButton.icon(
            key: const ValueKey('run-models'),
            onPressed: busy ? null : loadProfiles,
            icon: const Icon(Icons.refresh),
            label: Text(profiles.isEmpty ? '选择计划模型' : '刷新计划模型'),
          ),
      ],
    );
    if (profiles.isNotEmpty) {
      yield Wrap(
        spacing: 8,
        children: [
          for (final device in profiles)
            ChoiceChip(
              key: ValueKey('run-model-${device.modelSha256}'),
              label: Text(ownedModelLabel(device.modelSha256)),
              selected: chosen == device.modelSha256,
              onSelected: busy
                  ? null
                  : (value) {
                      if (value) {
                        setState(() {
                          selectedModel =
                              device.modelSha256 == widget.device.modelSha256
                              ? null
                              : device.modelSha256;
                          note = null;
                        });
                      }
                    },
            ),
        ],
      );
    }
    yield Wrap(
      spacing: 16,
      children: [
        select('开始时间，从预览时算起', start, {
          0: '批准后尽快',
          60: '1 分钟后',
          600: '10 分钟后',
          3600: '1 小时后',
          21600: '6 小时后',
        }, (v) => start = v),
        select('执行窗口', window, {
          600: '10 分钟',
          3600: '1 小时',
          21600: '6 小时',
        }, (v) => window = v),
      ],
    );
    for (final (i, d) in drafts.indexed) {
      yield const Divider(height: 24);
      yield Text(
        '第 ${i + 1} 步',
        style: Theme.of(context).textTheme.titleMedium,
      );
      if (linked) {
        yield SelectableText(d.text);
        if (d.requiredText.isNotEmpty) yield Text('必须包含 “${d.requiredText}”');
      } else {
        yield TextFormField(
          key: ValueKey('run-prompt-$i'),
          initialValue: d.text,
          enabled: !busy,
          minLines: 2,
          maxLines: 5,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (s) => d.text = s,
          decoration: const InputDecoration(labelText: '问题，最多 1800 个 UTF-8 字节'),
        );
        yield TextFormField(
          key: ValueKey('run-required-$i'),
          initialValue: d.requiredText,
          enabled: !busy,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (s) => d.requiredText = s,
          decoration: const InputDecoration(
            labelText: '回答必须包含的文字，可选，最多 120 字节',
          ),
        );
      }
      yield Wrap(
        spacing: 16,
        children: [
          select('输出上限', d.tokens, {
            for (final n in [64, 128, 256, 512]) n: '$n tokens',
          }, (v) => d.tokens = v),
          if (i > 0)
            select('上一步完成后等待', d.delay, {
              0: '不等待',
              10: '10 秒',
              60: '1 分钟',
              600: '10 分钟',
            }, (v) => d.delay = v),
        ],
      );
      if (i > 0) {
        yield CheckboxListTile(
          key: ValueKey('run-carry-$i'),
          contentPadding: EdgeInsets.zero,
          value: d.previous,
          onChanged: busy || linked
              ? null
              : (v) => setState(() => d.previous = v!),
          title: const Text('将上一步回答附到本步问题'),
        );
      }
    }
  }

  Widget editActions() {
    final linked = source != null;
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      children: [
        Text('总输出上限 $tokens / 1024 tokens'),
        if (!linked && drafts.length < 4)
          TextButton(
            onPressed: busy ? null : () => setState(() => drafts.add(_Draft())),
            child: const Text('添加一步'),
          ),
        if (!linked && drafts.length > 1)
          TextButton(
            onPressed: busy ? null : () => setState(() => drafts.removeLast()),
            child: const Text('移除最后一步'),
          ),
        FilledButton(
          onPressed: busy ? null : prepare,
          child: const Text('预览计划'),
        ),
        TextButton(
          onPressed: busy
              ? null
              : linked
              ? () => Navigator.of(context).pop()
              : back,
          child: const Text('放弃草稿'),
        ),
      ],
    );
  }

  Iterable<Widget> preview(OwnedRunReview r) sync* {
    yield Text(
      '最早执行 ${_time(r.startUnix)}\n截止 ${_time(r.deadlineUnix)}\n批准有效至 ${_time(r.approveByUnix)}',
    );
    yield Text(
      '设备指纹 ${r.device.device}\n模型 ${ownedModelLabel(r.modelSha256)}\n模型摘要 ${r.modelSha256}',
    );
    yield const Text(
      '节点在本机 SQLite 暂存计划和必要的前序回答，未额外加密。任务结束后清除计划，最终回答最多保留 24 小时。超时或检查不通过会停止后续步骤。',
    );
    for (final (i, d) in r.steps.indexed) {
      yield const Divider();
      yield Text('第 ${i + 1} 步 · 最多 ${d.maxTokens} tokens');
      yield SelectableText(d.text);
      if (d.requiredText.isNotEmpty) yield Text('必须包含 “${d.requiredText}”');
      if (i > 0) {
        yield Text(
          '等待 ${d.delaySeconds} 秒 · ${d.previous ? "附带上一步回答" : "不附带前文"}',
        );
      }
      yield CheckboxListTile(
        key: ValueKey('run-approve-$i'),
        contentPadding: EdgeInsets.zero,
        title: Text('批准第 ${i + 1} 步'),
        value: accepted.contains(i),
        onChanged: busy
            ? null
            : (v) => setState(() {
                if (v == true) {
                  accepted.add(i);
                } else {
                  accepted.remove(i);
                }
              }),
      );
    }
  }

  Widget previewActions(OwnedRunReview r) {
    return Wrap(
      spacing: 10,
      children: [
        FilledButton(
          key: const ValueKey('run-submit'),
          onPressed: busy || accepted.length != r.steps.length ? null : submit,
          child: Text('提交计划 · ${r.steps.length} 步'),
        ),
        TextButton(
          onPressed: busy ? null : () => setState(clear),
          child: const Text('返回修改'),
        ),
      ],
    );
  }
}
