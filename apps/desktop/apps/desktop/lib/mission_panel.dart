import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, listEquals;
import 'package:flutter/material.dart';

import 'owned_path.dart';
import 'personal_navigation.dart';
import 'mission_driver.dart';
import 'mission_target.dart';
import 'src/rust/api/goals.dart' show GoalOrigin;
import 'chat_gateway.dart';
import 'text_goal_session.dart';
import 'src/rust/api/host.dart' show BridgeError;
import 'mission_editor.dart';
import 'mission_export.dart';
import 'mission_merge.dart';
import 'mission_sources.dart';
import 'mission_revision.dart';
import 'src/rust/api/collaboration.dart';
import 'src/rust/api/owned_node.dart' as owned;
import 'owned_model.dart' show LocalWeights;
import 'studio_routing.dart' show ModelNeed;

String _nextTarget(Mission m) {
  final slot = m.nextSlots?.firstOrNull;
  return m.placements?.where((p) => p.slot == slot).firstOrNull?.modelId ??
      m.modelId;
}

bool _device(Mission m) {
  final pending = m.progress.indexWhere((p) => p.state == 'uncertain');
  final target = pending >= 0 && m.placements != null
      ? m.placements![pending].modelId
      : _nextTarget(m);
  return target.startsWith('owned-9b:');
}

String phaseLabel(String state) => switch (state) {
  'draft' => '待批准',
  'active' => '已启用',
  'paused' => '已暂停',
  'review' => '待验收',
  'accepted' => '已验收',
  'uncertain' => '结果未确认',
  'failed' => '未通过',
  'cancelled' => '已取消',
  'expired' => '已到期',
  'waiting' => '等待上游',
  'ready' => '可执行',
  'repair' => '待纠正',
  'passed' => '检查通过',
  'blocked' => '上游未通过',
  _ => '需要核对',
};
String missionIssue(String? code) => switch (code) {
  'missing' => '缺少必含文字',
  'forbidden' => '出现禁用文字',
  'quotation' => '没有完整保留指定的上游文本',
  'budget' => '剩余额度不足',
  'context' => '上文过长，请另建计划并减少依赖或单步输出。',
  'unconfirmed' => '本次预留按上限计入。不会自动重试。',
  'device' => '设备回执显示失败、取消或过期。保留原步骤的预留用量。',
  _ => '',
};
String _duration(int seconds) {
  if (seconds == 0) return '0 秒';
  if (seconds % 86400 == 0) return '${seconds ~/ 86400} 天';
  if (seconds % 3600 == 0) return '${seconds ~/ 3600} 小时';
  if (seconds % 60 == 0) return '${seconds ~/ 60} 分钟';
  return '$seconds 秒';
}

String missionTime(String s) =>
    DateTime.fromMillisecondsSinceEpoch(int.parse(s) * 1000)
        .toString()
        .split('.')
        .first;

/// Summarise fields to review without keeping the replaced instructions.
List<String> draftChanges(MissionPlan before, MissionPlan after) {
  final changes = <String>[];
  if (before.engine != after.engine) changes.add('执行引擎已变化，请重新核对模型与权限。');
  if (before.parallel != after.parallel) {
    changes.add(after.parallel == true ? '允许两个独立分支并行' : '改为逐步串行');
  }
  if (before.objective != after.objective) changes.add('目标描述已修改');
  if (before.budget != after.budget) {
    changes.add('预算 ${before.budget} → ${after.budget} tokens');
  }
  if (before.automatic != after.automatic) {
    changes.add(after.automatic ? '改为批准后自动执行' : '改为手动逐步执行');
  }
  if (before.delaySeconds != after.delaySeconds) {
    changes.add('批准后等待 ${before.delaySeconds} → ${after.delaySeconds} 秒');
  }
  if (before.windowSeconds != after.windowSeconds) {
    changes.add('执行窗口 ${before.windowSeconds} → ${after.windowSeconds} 秒');
  }
  final old = {for (final a in before.assignments) a.slot: a};
  final originalOrder = before.assignments.map((a) => a.slot).toList();
  final currentOrder = after.assignments.map((a) => a.slot).toList();
  if (!listEquals(originalOrder, currentOrder)) {
    changes.add('执行顺序 ${currentOrder.join(" → ")}');
  }
  for (final a in after.assignments) {
    final prior = old.remove(a.slot);
    if (prior == null) {
      changes.add('新增 ${a.slot} · ${roles[a.role]}');
      continue;
    }
    final fields = [
      if (prior.role != a.role) '角色改为${roles[a.role]}',
      if (prior.instruction != a.instruction) '指令',
      if (!listEquals(prior.inputs, a.inputs)) '上游读取范围',
      if (prior.quoteInput != a.quoteInput) '引用要求',
      if (prior.requiredText != a.requiredText ||
          prior.forbiddenText != a.forbiddenText)
        '检查条件',
      if (prior.limit != a.limit) '上限改为 ${a.limit} tokens',
      if (prior.repairOnce != a.repairOnce) '纠正设置',
    ];
    if (fields.isNotEmpty) changes.add('${a.slot} · ${fields.join("、")}');
  }
  for (final name in old.keys) {
    changes.add('移除 $name');
  }
  return changes.isEmpty ? ['内容相同，已更新草稿版本。'] : changes;
}

class MissionPanel extends StatefulWidget {
  const MissionPanel({
    super.key,
    required this.driver,
    required this.close,
    this.initial,
    this.returnToStudio,
    this.revealOrigin,
    this.objective = '',
    this.requiredText = '',
    this.instructions = const [],
    this.toWorkspaceDraft,
  });
  final MissionDriver driver;
  final VoidCallback close;
  final GoalLink? initial;
  final VoidCallback? returnToStudio;
  final Future<bool> Function(GoalOrigin)? revealOrigin;
  final String objective, requiredText;
  final List<String> instructions;
  final bool Function(String)? toWorkspaceDraft;
  @override
  State<MissionPanel> createState() => _PanelState();
}

class _PanelState extends State<MissionPanel> {
  MissionDriver get driver => widget.driver;
  String get handle => driver.handle;
  Mission? selected;
  ({String? slot, Mission plan})? proposed;
  MissionPlan? copy;
  Mission? revising;
  List<String> changes = const [];
  late bool editing = widget.instructions.isNotEmpty;
  bool working = false;
  String? note, confirmation;
  int epoch = 0;
  late int observed;
  final top = GlobalKey();
  DialogRoute<bool>? deviceDialog;
  Timer? sourceWatch;
  bool checkingSource = false;

  Future<void> refreshSource() async {
    final m = selected ?? revising;
    if (m?.origin == null ||
        working ||
        checkingSource ||
        !driver.visible ||
        driver.running == m!.id) {
      return;
    }
    checkingSource = true;
    try {
      await browse();
    } finally {
      checkingSource = false;
    }
  }

  Future<void> returnToOrigin(Mission current) async {
    final origin = current.origin;
    if (working || !driver.visible || origin == null) return;
    final n = epoch;
    if (widget.revealOrigin != null && !await widget.revealOrigin!(origin)) {
      if (mounted && n == epoch) setState(() => note = '原会话不可用，或工作台还有未保存的输入。');
      return;
    }
    if (!mounted || n != epoch || !driver.visible) return;
    if (widget.returnToStudio != null) {
      widget.returnToStudio!();
    } else {
      PersonalNavigation.jumpTo(context, PersonalSection.studio);
    }
  }

  Future<void> assign(
    Mission original,
    String? peer, {
    bool distribute = false,
  }) async {
    if (working || !driver.visible || original.state != 'draft') return;
    final n = ++epoch;
    setState(() {
      note = null;
      confirmation = null;
      working = true;
    });
    try {
      final updated = distribute
          ? await distributeMissionDraft(
              handle: handle,
              id: original.id,
              revision: original.revision,
            )
          : await assignMissionTarget(
              handle: handle,
              id: original.id,
              revision: original.revision,
              peer: peer,
            );
      if (!current(n)) return;
      if (updated.id != original.id ||
          updated.origin != original.origin ||
          updated.revision == original.revision ||
          updated.approval == original.approval ||
          updated.state != 'draft' ||
          updated.spent != 0 ||
          (distribute
              ? updated.modelId != 'routed' ||
                    updated.placements?.length !=
                        updated.plan.assignments.length ||
                    updated.plan.automatic
              : peer == null
              ? !updated.modelId.startsWith('local-')
              : updated.modelId != 'owned-9b:$peer')) {
        throw StateError('unexpected mission target');
      }
      setState(() {
        selected = updated;
        changes = draftChanges(original.plan, updated.plan);
      });
    } catch (error) {
      if (current(n)) setState(() => note = missionMessage(error));
    } finally {
      if (current(n)) {
        setState(() => working = false);
        await browse();
      }
    }
  }

  void hidePreview() {
    final dialog = deviceDialog;
    deviceDialog = null;
    if (dialog == null) return;
    scheduleMicrotask(() {
      if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
    });
  }

  @override
  void initState() {
    super.initState();
    observed = driver.snapshot;
    driver.addListener(changed);
    sourceWatch = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(refreshSource()),
    );
    final link = widget.initial;
    if (link == null) {
      unawaited(browse());
    } else {
      unawaited(showRevision(link));
    }
  }

  @override
  void dispose() {
    hidePreview();
    ++epoch;
    sourceWatch?.cancel();
    driver.removeListener(changed);
    super.dispose();
  }

  void changed() {
    if (!mounted) return;
    if (!driver.visible) {
      hidePreview();
      proposed = null;
      epoch++;
      selected = null;
      // Keep unsaved editor input on a desktop focus change only.
      if (!driver.foreground || revising?.origin != null) {
        editing = false;
        copy = null;
        revising = null;
        changes = const [];
      }
      working = false;
      note = null;
      confirmation = null;
    } else if (driver.update case final m?) {
      if (m.id == selected?.id) {
        selected = m;
        confirmation = null;
        note = null;
      }
    }
    if (driver.visible && observed != driver.snapshot) {
      observed = driver.snapshot;
      final draft = revising;
      if (draft != null &&
          !working &&
          !driver.rows.any(
            (row) =>
                row.id == draft.id &&
                row.revision == draft.revision &&
                row.state == 'draft',
          )) {
        revising = null;
        editing = false;
        note = '原草稿已变更或删除，无法继续覆盖。';
      }
      final shown = selected;
      if (shown != null &&
          !editing &&
          !working &&
          driver.running != shown.id &&
          !driver.rows.any(
            (row) => row.id == shown.id && row.revision == shown.revision,
          )) {
        hidePreview();
        selected = null;
        proposed = null;
        confirmation = null;
        note = '协作记录或原会话已变化，请重新核对。';
      }
    }
    setState(() {});
  }

  Future<void> browse() async {
    final n = epoch;
    try {
      await driver.browse();
    } catch (e) {
      if (current(n)) setState(() => note = missionMessage(e));
    }
  }

  // Reading a summary is not approval, model activation, or a scheduler retry.
  Future<void> showRevision(GoalLink link) async {
    if (working || !driver.visible) return;
    final n = ++epoch;
    final snapshot = driver.snapshot;
    changes = const [];
    setState(() {
      working = true;
      confirmation = null;
      note = null;
      selected = null;
    });
    try {
      final m = await loadMissionRevision(
        handle: handle,
        id: link.id,
        revision: link.revision,
      );
      if (!current(n)) return;
      if (m.id != link.id ||
          m.revision != link.revision ||
          (driver.snapshot != snapshot &&
              !driver.rows.any(
                (r) => r.id == m.id && r.revision == m.revision,
              ))) {
        throw const BridgeError(
          code: 'MISSION_CHANGED',
          correlationId: 'mission-open',
        );
      }
      setState(() => selected = m);
    } catch (e) {
      if (!current(n)) return;
      setState(() => note = missionMessage(e));
      await browse();
    } finally {
      if (current(n)) {
        setState(() => working = false);
        scrollTop();
      }
    }
  }

  void scrollTop() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final anchor = top.currentContext;
      if (mounted && anchor != null) {
        Scrollable.ensureVisible(anchor, alignment: 0.05);
      }
    });
  }

  bool current(int n) => mounted && driver.visible && epoch == n;
  void index() {
    setState(() {
      ++epoch;
      working = false;
      editing = false;
      selected = null;
      note = null;
      confirmation = null;
      copy = null;
      revising = null;
      changes = const [];
    });
    unawaited(browse());
    scrollTop();
  }

  void editDraft(Mission m) {
    if (working || m.state != 'draft') return;
    setState(() {
      epoch++;
      editing = true;
      revising = m;
      selected = null;
      copy = null;
      confirmation = null;
      changes = const [];
      note = null;
    });
    scrollTop();
  }

  void discardEdits() {
    if (working) return;
    final original = revising;
    if (original == null) {
      index();
      return;
    }
    setState(() {
      revising = null;
      editing = false;
    });
    unawaited(showRevision((id: original.id, revision: original.revision)));
  }

  Future<void> saveDraft(MissionPlan plan) {
    final original = revising;
    if (original == null) {
      return action(() => createMission(handle: handle, plan: plan));
    }
    return action(() async {
      final fresh = await editMissionDraft(
        handle: handle,
        id: original.id,
        revision: original.revision,
        plan: plan,
      );
      if (fresh.id != original.id ||
          fresh.revision == original.revision ||
          fresh.state != 'draft' ||
          fresh.placements != null ||
          fresh.modelId !=
              (original.placements == null ? original.modelId : 'unassigned') ||
          fresh.approval == original.approval ||
          fresh.approvalRevision != fresh.revision ||
          fresh.spent != 0 ||
          fresh.progress.any(
            (s) => s.attempts != 0 || s.output != null || s.request != null,
          )) {
        throw const BridgeError(
          code: 'MISSION_CHANGED',
          correlationId: 'save-draft',
        );
      }
      return fresh;
    });
  }

  Future<void> replan(Mission original, String? slot) async {
    if (!driver.visible || working || driver.busy) return;
    final n = ++epoch;
    setState(() {
      proposed = null;
      working = true;
      note = null;
      confirmation = null;
    });
    try {
      final fresh = slot == null
          ? await replanMissionFailures(
              handle: handle,
              id: original.id,
              revision: original.revision,
            )
          : await replanMissionAssignment(
              handle: handle,
              id: original.id,
              revision: original.revision,
              slot: slot,
            );
      if (!current(n) || selected?.revision != original.revision) return;
      if (fresh.id != original.id ||
          fresh.revision != original.revision ||
          fresh.state != 'paused' ||
          fresh.approval == original.approval ||
          fresh.modelId != original.modelId ||
          fresh.plan.engine != original.plan.engine ||
          fresh.spent != original.spent ||
          fresh.plan.budget != original.plan.budget ||
          fresh.expiresUnix != original.expiresUnix ||
          fresh.plan.assignments.length !=
              original.plan.assignments.length + (slot == null ? 0 : 1)) {
        throw StateError('stale proposal');
      }
      setState(() => proposed = (slot: slot, plan: fresh));
    } catch (e) {
      if (current(n)) {
        setState(() => note = missionMessage(e));
        scrollTop();
      }
    } finally {
      if (current(n)) setState(() => working = false);
    }
  }

  Future<Mission> deviceStep(Mission m) async {
    final n = epoch;
    bool live() => current(n) && selected?.revision == m.revision;
    final preview = await reviewDeviceAssignment(
      handle: handle,
      id: m.id,
      revision: m.revision,
    );
    bool submitted = false;
    try {
      final question = preview.question;
      if (!mounted || !live()) return m;
      if (_nextTarget(m) != 'owned-9b:${preview.peer}' ||
          preview.modelSha256 != LocalWeights.nine ||
          preview.backend != 'nvidia-llama.cpp' ||
          question == null ||
          preview.outputLimit == null ||
          !ChatGateway.validUntil(preview.expiresUnix)) {
        throw const FormatException('stale preview');
      }
      if (ModelNeed.requiresLocal(question)) {
        throw const BridgeError(code: 'MISSION_PRIVATE', correlationId: '');
      }
      final route = DialogRoute<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('发送本步到自有设备？'),
          scrollable: true,
          content: SizedBox(
            width: 540,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Qwen3.5 9B · ${preview.destination}'),
                Text('最多 ${preview.outputLimit} 输出 tokens · 不收费。仅发送以下文本。'),
                const Divider(),
                SelectableText(question),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('返回'),
            ),
            FilledButton(
              key: const ValueKey('mission-device-send'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('仅发送这一步'),
            ),
          ],
        ),
      );
      deviceDialog = route;
      final allowed = await Navigator.of(context).push(route);
      if (allowed != true || !live()) return m;
      if (!ChatGateway.validUntil(preview.expiresUnix)) {
        throw const BridgeError(code: 'MISSION_CHANGED', correlationId: '');
      }
      submitted = true;
      try {
        await owned.confirmOwnedAction(
          handle: handle,
          reviewId: preview.reviewId,
          digest: preview.digest,
        );
      } catch (_) {
        // A lost response after commit is recoverable only by the original id.
        final latest = await loadMission(handle: handle, id: m.id);
        if (!latest.progress.any((p) => p.request == preview.reviewId)) rethrow;
        return latest;
      }
      final next = await loadMission(handle: handle, id: m.id);
      if (!next.progress.any((p) => p.request == preview.reviewId)) {
        throw const BridgeError(code: 'MISSION_CHANGED', correlationId: '');
      }
      return next;
    } finally {
      if (current(n)) deviceDialog = null;
      if (!submitted) {
        await owned.discardOwnedReview(
          handle: handle,
          reviewId: preview.reviewId,
        );
      }
    }
  }

  void watchReceipt(Mission m, int n) {
    if (!_device(m) || m.state != 'uncertain') return;
    final end = DateTime.now().add(const Duration(minutes: 2));
    bool live() =>
        current(n) &&
        !working &&
        selected?.id == m.id &&
        selected?.revision == m.revision;
    Future<void> poll() async {
      while (live() && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(seconds: 1));
        if (!live()) return;
        try {
          final next = await syncDeviceAssignment(
            handle: handle,
            id: m.id,
            revision: m.revision,
          );
          if (!live()) return;
          if (next.state == 'uncertain' &&
              next.revision == m.revision &&
              listEquals(next.nextSlots, m.nextSlots)) {
            continue;
          }
          setState(() {
            selected = next;
            confirmation = null;
            note = null;
          });
          await browse();
          if (current(n)) watchReceipt(next, n);
          return;
        } catch (_) {
          if (live()) setState(() => note = '暂未确认设备结果。可查询原任务，不会重新提交。');
          return;
        }
      }
    }

    unawaited(poll());
  }

  Future<void> exportFinal(Mission m, String ext) async {
    if (working || !driver.visible || driver.busy || selected != m) return;
    final n = ++epoch;
    setState(() {
      working = true;
      confirmation = null;
      note = null;
    });
    String? feedback;
    var stale = false;
    try {
      final result = await FinalExport.save(
        shown: m,
        extension: ext,
        current: () => current(n) && identical(selected, m) && !editing,
        reload: () =>
            loadMissionRevision(handle: handle, id: m.id, revision: m.revision),
      );
      stale = result == FinalExport.stale;
      feedback = switch (result) {
        FinalExport.saved => '已将验收定稿保存为 ${ext.toUpperCase()}。',
        FinalExport.cancelled => null,
        FinalExport.stale => '定稿已变化或不再可用，未保存。请重新打开协作目标。',
        FinalExport.unknown => '保存结果未确认，请先核对所选文件。没有自动重试。',
      };
    } on FormatException catch (e) {
      feedback = e.message;
    } on BridgeError catch (e) {
      stale = true;
      feedback = missionMessage(e);
    } catch (_) {
      feedback = '未能确认导出，请检查保存位置和文件名。不会自动覆盖已有文件。';
    } finally {
      if (current(n)) {
        setState(() {
          working = false;
          note = feedback;
          if (stale) selected = null;
        });
        if (stale) unawaited(browse());
        if (feedback != null) scrollTop();
      }
    }
  }

  Future<void> action(Future<Mission> Function() operation) async {
    if (working || !driver.visible) return;
    final n = ++epoch;
    var reschedule = false;
    setState(() {
      proposed = null;
      working = true;
      note = null;
      confirmation = null;
    });
    try {
      final fresh = await operation();
      if (!current(n)) return;
      reschedule = fresh.state != 'draft';
      setState(() {
        changes = revising == null
            ? const []
            : draftChanges(revising!.plan, fresh.plan);
        revising = null;
        selected = fresh;
        editing = false;
        copy = null;
      });
    } catch (e) {
      if (!current(n)) return;
      setState(() {
        note = missionMessage(e);
        if (e is BridgeError &&
            e.code == 'MISSION_CHANGED' &&
            revising != null) {
          revising = null;
          editing = false;
        }
        if (!editing) selected = null;
      });
    } finally {
      if (current(n)) {
        setState(() => working = false);
        if (reschedule) {
          if (selected case final m?) watchReceipt(m, n);
          unawaited(driver.refresh());
        } else {
          unawaited(browse());
        }
        scrollTop();
      }
    }
  }

  void command(Mission m, String verb) => unawaited(
    action(
      () => controlMission(
        handle: handle,
        id: m.id,
        revision: m.revision,
        action: verb,
      ),
    ),
  );
  Future<void> remove(Mission m) async {
    if (working) return;
    final n = ++epoch;
    setState(() {
      working = true;
      confirmation = null;
    });
    try {
      await deleteMission(handle: handle, id: m.id, revision: m.revision);
      if (current(n)) index();
    } catch (e) {
      if (current(n)) {
        setState(() {
          working = false;
          note = missionMessage(e);
        });
      }
    }
  }

  Widget confirm(String key, String button, String prompt, VoidCallback fn) {
    if (confirmation != key) {
      return TextButton(
        onPressed: working || driver.busy
            ? null
            : () => setState(() => confirmation = key),
        child: Text(button),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(prompt),
        Wrap(
          spacing: 8,
          children: [
            FilledButton.tonal(
              onPressed: driver.busy || working ? null : fn,
              child: Text('确认$button'),
            ),
            TextButton(
              onPressed: () => setState(() => confirmation = null),
              child: const Text('返回'),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final m = selected;
    return Visibility(
      visible: driver.visible,
      maintainState: true,
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            key: top,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '多 Agent 协作',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  if (!editing &&
                      (widget.returnToStudio != null ||
                          (m?.origin != null && widget.revealOrigin != null)))
                    TextButton.icon(
                      key: const ValueKey('mission-back-studio'),
                      onPressed: working
                          ? null
                          : m?.origin == null
                          ? widget.returnToStudio
                          : () => returnToOrigin(m!),
                      icon: const Icon(Icons.space_dashboard_outlined),
                      label: Text(m?.origin == null ? '返回工作台' : '返回原会话'),
                    ),
                  if (!editing)
                    TextButton.icon(
                      onPressed: working
                          ? null
                          : m == null
                          ? widget.close
                          : index,
                      icon: const Icon(Icons.arrow_back_rounded),
                      label: Text(m == null ? '返回文本目标' : '全部协作目标'),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              if (note != null)
                Text(note!)
              else if (m != null &&
                  driver.blockedReason(m.id, m.revision) != null)
                Text(driver.blockedReason(m.id, m.revision)!)
              else if (m == null && driver.error != null)
                Text(driver.error!),
              if (working || driver.busy) const LinearProgressIndicator(),
              if (editing)
                MissionEditor(
                  planningGateway: revising?.origin == null
                      ? ChatGateway(handle)
                      : null,
                  canPlan: () =>
                      mounted && driver.visible && !driver.busy && !working,
                  objective: widget.objective,
                  requiredText: widget.requiredText,
                  instructions: widget.instructions,
                  key: ValueKey(revising?.revision),
                  source: revising?.plan ?? copy,
                  editExisting: revising != null,
                  boundDevice: revising != null && _device(revising!)
                      ? revising!.modelLabel
                      : null,
                  saveDevice: (plan, peer) => action(
                    () => createDeviceMission(
                      handle: handle,
                      plan: plan,
                      peer: peer,
                    ),
                  ),
                  cancel: discardEdits,
                  save: saveDraft,
                )
              else if (m == null)
                ...listing()
              else
                ...details(m),
            ],
          ),
        ),
      ),
    );
  }

  Iterable<Widget> listing() sync* {
    yield const Text('各角色使用独立上下文，不读取目录或记忆。默认使用本机模型，自有设备需逐步确认。结果保存在本机，未单独加密。');
    yield Wrap(
      spacing: 10,
      children: [
        FilledButton.icon(
          onPressed: working
              ? null
              : () => setState(() {
                  editing = true;
                  copy = null;
                  note = null;
                }),
          icon: const Icon(Icons.add),
          label: const Text('新建协作目标'),
        ),
        TextButton(
          onPressed: working ? null : browse,
          child: const Text('刷新目标'),
        ),
      ],
    );
    if (driver.rows.isEmpty) yield const Text('还没有保存的协作目标。');
    for (final row in driver.rows) {
      final running = driver.running == row.id;
      yield const Divider();
      yield InkWell(
        key: ValueKey('mission-row-${row.id}'),
        onTap: working
            ? null
            : () => showRevision((id: row.id, revision: row.revision)),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            children: [
              Icon(
                running
                    ? Icons.hourglass_top
                    : row.state == 'accepted'
                    ? Icons.task_alt_outlined
                    : Icons.account_tree_outlined,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      row.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    Text(
                      '${running ? "执行中" : phaseLabel(row.state)} · ${row.completed}/${row.total} 步 · ${row.automatic ? "自动" : "手动"}',
                    ),
                    if (row.state == 'active' && row.automatic)
                      Text('最早开始 ${missionTime(row.startUnix)}'),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right),
            ],
          ),
        ),
      );
    }
  }

  Iterable<Widget> details(Mission m) sync* {
    final p = m.plan;
    final remote = _device(m);
    final running = driver.running == m.id;
    final locked = driver.busy || working;
    final passed = m.progress.where((e) => e.state == 'passed').length;
    final due =
        DateTime.now().millisecondsSinceEpoch >= int.parse(m.startUnix) * 1000;
    yield Text(
      '目标编号 ${m.id}',
      key: ValueKey('mission-detail-${m.id}'),
      style: Theme.of(context).textTheme.bodySmall,
    );
    yield Text(p.objective, style: Theme.of(context).textTheme.titleMedium);
    if (m.origin != null) {
      yield const Text('已关联原会话 · 归档后暂停并隐藏，删除会话会删除本机协作记录。');
    }
    if (m.state == 'draft') {
      yield MissionTarget(
        key: ValueKey(m.revision),
        handle: handle,
        draft: m,
        locked: locked,
        assign: (peer) => assign(m, peer),
        distribute: () => assign(m, null, distribute: true),
      );
    }
    yield const SizedBox(height: 10);
    if (m.state == 'draft') {
      yield Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          key: const ValueKey('mission-edit-existing'),
          onPressed: working ? null : () => editDraft(m),
          icon: const Icon(Icons.edit_outlined),
          label: const Text('编辑这份草稿'),
        ),
      );
      if (changes.isNotEmpty) {
        yield Card(
          key: const ValueKey('mission-draft-changes'),
          color: Theme.of(context).colorScheme.secondaryContainer,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '修改已保存，尚未批准',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                for (final line in changes) Text('• $line'),
                const Text('请核对执行顺序、读取范围和预算。旧版批准已失效。'),
              ],
            ),
          ),
        );
      }
    }
    yield LinearProgressIndicator(value: passed / m.progress.length);
    yield Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Wrap(
        key: const ValueKey('mission-progress-map'),
        spacing: 6,
        runSpacing: 5,
        children: [
          for (final (i, step) in p.assignments.indexed)
            Tooltip(
              message:
                  '${step.slot} · ${phaseLabel(m.progress[i].state)} · ${m.progress[i].spent}/${step.limit} tokens',
              child: Chip(
                visualDensity: VisualDensity.compact,
                avatar: Icon(switch (m.progress[i].state) {
                  'passed' => Icons.check_circle_outline,
                  'failed' || 'blocked' || 'uncertain' => Icons.error_outline,
                  'ready' || 'repair' => Icons.play_circle_outline,
                  _ => Icons.schedule,
                }, size: 16),
                label: Text(
                  '${i + 1} ${roles[step.role]} · ${phaseLabel(m.progress[i].state)}',
                ),
              ),
            ),
        ],
      ),
    );

    yield Text(
      '${running ? "正在执行" : phaseLabel(m.state)} · $passed/${p.assignments.length} 步 · 已用或预留 ${m.spent}/${p.budget} 输出 tokens',
    );
    yield Text(
      '${p.engine == null ? "Orange" : "Codex"} · ${m.modelLabel} · ${p.automatic ? "自动执行" : "手动逐步执行"}',
    );
    if (remote) {
      yield const Text('每步发送前核对目标、指令和引用产出。批准计划不会自动发送，设备用量按本步上限预留。');
      if (m.state == 'uncertain') {
        yield OutlinedButton(
          key: const ValueKey('mission-device-sync'),
          onPressed: locked
              ? null
              : () => action(
                  () => syncDeviceAssignment(
                    handle: handle,
                    id: m.id,
                    revision: m.revision,
                  ),
                ),
          child: const Text('查询设备原任务'),
        );
        if (m.placements != null && _nextTarget(m).startsWith('owned-9b:')) {
          yield OutlinedButton(
            key: const ValueKey('mission-next-peer'),
            onPressed: locked || !due
                ? null
                : () => action(() => deviceStep(m)),
            child: const Text('预览另一台设备的独立分支'),
          );
        }
      }
    }
    if (!remote && !running && m.state == 'uncertain') {
      yield const Text('原调用结果未确认。保留原编号和预留额度，只可核对记录或结束后续执行。');
    }
    if ((m.nextSlots ?? const <String>[]).isNotEmpty) {
      final slots = m.nextSlots!;
      final wave = p.assignments.where((a) => slots.contains(a.slot));
      final amount = wave.fold<int>(0, (v, a) => v + a.limit);
      yield Text(
        '${slots.length > 1 ? "下一组并行" : "下一步"} · ${slots.join("、")} · 最多 $amount tokens',
        key: const ValueKey('mission-next-slots'),
      );
    }
    if (m.placements != null) {
      yield Text(
        p.parallel == true
            ? '两台 9B 设备可同时起草独立分支，共用总预算。每步单独批准，关闭窗口不会撤回已发送的请求。'
            : '分步批准，共用总预算。设备忙或不可用时不自动换机。',
      );
    } else if (p.parallel == true) {
      yield const Text(
        '独立起草分支最多两个并行。优先处理后续依赖链预计用量更高的分支，共用总预算。暂停会等待本组结束，取消会通知组内所有调用。',
      );
    }
    if (p.engine != null) yield const Text('每步仅共享声明的文本。协作意见不能替代项目复测或写入批准。');
    if (m.state == 'draft') {
      yield Text(
        '批准后等待 ${_duration(p.delaySeconds)}，执行窗口 ${_duration(p.windowSeconds)}。请核对下方每步的指令、依赖和检查规则。',
      );
    } else {
      yield Text(
        '开始 ${missionTime(m.startUnix)} · 截止 ${missionTime(m.expiresUnix)}',
      );
    }
    if (p.automatic) {
      yield const Text(
        '仅在应用处于前台时自动启动下一步。切换页面不会暂停。退出后未开始的步骤可在批准期限内继续，结果不明时须手动核对。',
      );
    }
    if (running) {
      yield TextButton(
        key: const ValueKey('mission-interrupt'),
        onPressed: driver.stopping(m.id)
            ? null
            : () => driver.stopNow(m.id, m.revision),
        child: Text(driver.stopping(m.id) ? '正在取消' : '取消当前调用及后续步骤'),
      );
      yield TextButton(
        onPressed: driver.stopping(m.id) || driver.pausing(m.id)
            ? null
            : () => driver.pauseAfterStep(m.id),
        child: Text(driver.pausing(m.id) ? '本步结束后暂停' : '本步结束后暂停执行'),
      );
    } else if (m.state == 'active') {
      yield Wrap(
        spacing: 8,
        children: [
          if (!p.automatic)
            FilledButton(
              onPressed: locked || !due
                  ? null
                  : remote
                  ? () => action(() => deviceStep(m))
                  : () => driver.advance(m.id, m.revision, automatic: false),
              child: Text(
                remote
                    ? '预览下一步发送内容'
                    : p.parallel == true && m.placements == null
                    ? '执行下一组'
                    : '执行下一步',
              ),
            ),
          OutlinedButton(
            onPressed: locked ? null : () => command(m, 'pause'),
            child: const Text('暂停目标'),
          ),
          TextButton(
            onPressed: locked
                ? null
                : () => showRevision((id: m.id, revision: m.revision)),
            child: const Text('核对目标版本'),
          ),
          if (p.automatic &&
              driver.blockedReason(m.id, m.revision) != null &&
              due)
            confirm(
              'reschedule',
              '重新调度此目标',
              '将只尝试已批准的下一步，沿用原截止时间和预算。不会重试结果未确认的步骤。',
              () {
                setState(() => confirmation = null);
                unawaited(driver.advance(m.id, m.revision, automatic: true));
              },
            ),
        ],
      );
    } else if (m.state == 'paused') {
      yield FilledButton(
        onPressed: locked ? null : () => command(m, 'resume'),
        child: const Text('继续目标'),
      );
    }
    if (m.state == 'review' || m.baseline != null) {
      bool currentRevision() =>
          mounted &&
          driver.visible &&
          selected?.id == m.id &&
          selected?.revision == m.revision;
      yield MissionRevision(
        key: ValueKey(('revision', handle, m.id, m.revision)),
        handle: handle,
        source: m,
        locked: locked || running,
        current: currentRevision,
        commit: (operation) {
          if (currentRevision() &&
              !driver.busy &&
              !working &&
              driver.running != m.id) {
            unawaited(action(operation));
          }
        },
      );
    }
    final failed = [
      for (final (index, item) in m.progress.indexed)
        if (item.state == 'failed') index,
    ];
    if (const {'paused', 'failed'}.contains(m.state) &&
        failed.isNotEmpty &&
        failed.every(
          (i) => const {
            'quotation',
            'missing',
            'forbidden',
          }.contains(m.progress[i].issue),
        )) {
      final offer = proposed;
      if (offer != null &&
          offer.slot == null &&
          offer.plan.id == m.id &&
          offer.plan.revision == m.revision) {
        final updated = offer.plan;
        yield Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '原位修订 ${failed.length} 个未通过步骤',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const Text('仅清除未通过的输出。保留已完成分支、原输入范围、使用量、总预算与截止时间。'),
                for (final i in failed) ...[
                  const SizedBox(height: 10),
                  Text(
                    '${i + 1}. ${p.assignments[i].slot} · ${missionIssue(m.progress[i].issue)}',
                  ),
                  Text(updated.plan.assignments[i].instruction),
                  Text(
                    '输入 ${p.assignments[i].inputs.isEmpty ? "仅目标" : p.assignments[i].inputs.join("、")} · 最多 ${p.assignments[i].limit} tokens',
                  ),
                ],
                const SizedBox(height: 8),
                Text('计划摘要 ${updated.approval}'),
                Wrap(
                  children: [
                    FilledButton.tonal(
                      key: const ValueKey('mission-approve-corrections'),
                      onPressed: locked
                          ? null
                          : () => unawaited(
                              action(
                                () => replanMissionFailures(
                                  handle: handle,
                                  id: m.id,
                                  revision: m.revision,
                                  approval: updated.approval,
                                ),
                              ),
                            ),
                      child: const Text('批准修订并保持暂停'),
                    ),
                    TextButton(
                      onPressed: locked
                          ? null
                          : () => setState(() => proposed = null),
                      child: const Text('保留原计划'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      } else {
        yield OutlinedButton.icon(
          key: const ValueKey('mission-review-corrections'),
          onPressed: locked ? null : () => replan(m, null),
          icon: const Icon(Icons.rule),
          label: Text('预览修订全部未通过步骤（${failed.length}）'),
        );
      }
    }
    for (final (i, a) in p.assignments.indexed) {
      final status = m.progress[i];
      yield const Divider(height: 26);
      yield Text(
        '${i + 1}. ${roles[a.role]} · ${a.slot} · ${phaseLabel(status.state)}',
        style: Theme.of(context).textTheme.titleMedium,
      );
      final placement = m.placements?[i];
      if (placement != null) {
        yield Text(placement.label, key: ValueKey('mission-route-$i'));
      }
      final deviceStepAssigned =
          placement?.modelId.startsWith('owned-9b:') ?? remote;
      yield Text(a.instruction);
      yield Text(
        '${a.inputs.isEmpty ? "独立处理" : "读取 ${a.inputs.join("、")}"} · 最多 ${a.limit} tokens${a.repairOnce ? (deviceStepAssigned ? " · 可另行批准纠正一次" : " · 可自动纠正一次") : ""}',
        style: Theme.of(context).textTheme.bodySmall,
      );
      if (a.requiredText.isNotEmpty) yield Text('必含「${a.requiredText}」');
      if (a.forbiddenText.isNotEmpty) yield Text('禁用「${a.forbiddenText}」');
      if (a.quoteInput != null) yield Text('完整保留 ${a.quoteInput} 的原文');
      if (status.issue != null) {
        yield Text(
          missionIssue(status.issue),
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        );
      }
      if (status.output case final value?) {
        yield Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: SelectableText(value, key: ValueKey('mission-output-$i')),
        );
      }
      if (status.attempts > 0) {
        yield Text(
          '已发起 ${status.attempts} 次 · ${status.spent} tokens${status.estimated || status.state == "uncertain" ? "（含按上限预留）" : ""}',
          style: Theme.of(context).textTheme.bodySmall,
        );
      }
      if (status.state == 'failed' &&
          const {'failed', 'paused'}.contains(m.state) &&
          const {'missing', 'forbidden', 'quotation'}.contains(status.issue)) {
        final offer = proposed;
        if (offer != null &&
            offer.slot == a.slot &&
            offer.plan.id == m.id &&
            offer.plan.revision == m.revision) {
          final helper = offer.plan.plan.assignments[i];
          yield Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '追加复核角色 · ${helper.slot}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  Text(helper.instruction),
                  Text(
                    '读取 ${helper.inputs.isEmpty ? "原目标" : helper.inputs.join("、")}，上限 ${helper.limit} tokens。原步骤 ${a.slot} 将额外读取这份复核结果，重新执行原检查。',
                  ),
                  Text('保留已完成步骤和当前用量 ${m.spent}/${p.budget}。原失败输出将被清除，截止时间不变。'),
                  Text(
                    '摘要 ${offer.plan.approval}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  Wrap(
                    children: [
                      FilledButton.tonal(
                        key: ValueKey('mission-approve-replan-$i'),
                        onPressed: locked
                            ? null
                            : () => unawaited(
                                action(
                                  () => replanMissionAssignment(
                                    handle: handle,
                                    id: m.id,
                                    revision: m.revision,
                                    slot: a.slot,
                                    approval: offer.plan.approval,
                                  ),
                                ),
                              ),
                        child: const Text('批准新计划并保持暂停'),
                      ),
                      TextButton(
                        onPressed: locked
                            ? null
                            : () => setState(() => proposed = null),
                        child: const Text('保留原计划'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        } else {
          yield OutlinedButton.icon(
            key: ValueKey('mission-replan-$i'),
            onPressed: locked ? null : () => replan(m, a.slot),
            icon: const Icon(Icons.account_tree_outlined),
            label: const Text('预览失败分支重规划'),
          );
        }
      }
      if (status.state == 'failed' &&
          ['active', 'paused', 'failed'].contains(m.state) &&
          !m.progress.any((step) => step.state == 'uncertain') &&
          status.issue != 'context' &&
          status.issue != 'budget') {
        yield confirm(
          'retry-$i',
          '重试第 ${i + 1} 步',
          deviceStepAssigned
              ? '仅恢复为待执行，下一步仍需预览并批准发送。'
              : '将为这次已确认的失败重新申请执行，沿用原预算。自动目标会继续调度。',
          () => unawaited(
            action(
              () => retryMissionAssignment(
                handle: handle,
                id: m.id,
                revision: m.revision,
                slot: a.slot,
              ),
            ),
          ),
        );
      }
    }
    yield const Divider();
    if (m.state == 'draft') {
      yield SelectableText(
        '计划摘要\n${m.approval}',
        style: Theme.of(context).textTheme.bodySmall,
      );
      yield FilledButton(
        key: const ValueKey('mission-approve'),
        onPressed: locked || m.modelId == 'unassigned'
            ? null
            : () => action(
                () => approveMission(
                  handle: handle,
                  id: m.id,
                  revision: m.revision,
                  approval: m.approval,
                ),
              ),
        child: Text(p.automatic ? '批准计划并启用自动执行' : '批准计划，手动逐步执行'),
      );
    } else if (m.state == 'review') {
      if (MissionTrail.fromMission(m) == null) {
        yield const Text('分支记录不完整，请重新打开原任务后再验收。');
        return;
      }
      yield MissionSources.local(m, key: ValueKey(m.revision));
      if (m.mergeConflicts.isNotEmpty) {
        yield Text(
          '多个分支的同名字段取值不同，请对照原文和定稿。',
          style: Theme.of(context).textTheme.titleSmall,
        );
        for (final label in m.mergeConflicts) {
          yield Text(label);
        }
        bool sameReview() =>
            mounted &&
            driver.visible &&
            selected?.id == m.id &&
            selected?.revision == m.revision &&
            selected?.state == 'review';
        yield MissionMergePicker(
          key: ValueKey((handle, m.id, m.revision)),
          handle: handle,
          mission: m,
          current: sameReview,
          locked: locked,
          accept: (resolution) {
            if (!sameReview() ||
                working ||
                driver.busy ||
                resolution.reviewRevision != m.revision) {
              return;
            }
            unawaited(
              action(
                () => acceptMissionMerge(
                  handle: handle,
                  id: m.id,
                  revision: m.revision,
                  picks: resolution.picks,
                  approval: resolution.digest,
                ),
              ),
            );
          },
          keepOriginal: confirm(
            'accept_conflicts',
            '保留原定稿并验收',
            '确认已逐项核对所列分歧，并认可定稿中的处理方式。未解决时请保留原记录。',
            () => command(m, 'accept_conflicts'),
          ),
        );
      } else {
        yield FilledButton(
          onPressed: locked ? null : () => command(m, 'accept'),
          child: const Text('验收最终产出'),
        );
      }
    } else if (m.state == 'accepted') {
      if (FinalExport.finalText(m) == null) {
        yield const Text('缺少定稿依据，请重新核对。');
        return;
      }
      yield MissionSources.local(m, key: ValueKey(m.revision));
      if (m.resolution case final merged?) {
        yield Text('已验收的合并结果', style: Theme.of(context).textTheme.titleMedium);
        for (final pick in merged.picks) {
          yield Text('${pick.field} ← ${pick.slot} 第 ${pick.line} 行');
        }
        yield SelectableText(merged.output);
      }
      if (defaultTargetPlatform == TargetPlatform.macOS) {
        yield ExpansionTile(
          key: ValueKey('export-final-${m.revision}'),
          title: const Text('导出验收定稿'),
          leading: const Icon(Icons.file_download_outlined),
          tilePadding: EdgeInsets.zero,
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('只保存下方正文。请核对后选择格式和新文件位置。'),
            const SizedBox(height: 8),
            SelectableText(FinalExport.finalText(m)!),
            Wrap(
              spacing: 8,
              children: [
                for (final ext in FinalExport.formats)
                  OutlinedButton(
                    key: ValueKey('export-final-$ext'),
                    onPressed: locked ? null : () => exportFinal(m, ext),
                    child: Text(ext.toUpperCase()),
                  ),
              ],
            ),
          ],
        );
      }
      if (widget.toWorkspaceDraft != null) {
        yield OutlinedButton(
          onPressed: () {
            if (!widget.toWorkspaceDraft!(
              m.resolution?.output ?? m.progress.last.output!,
            )) {
              setState(() => note = '任务页有未处理内容，未覆盖原有草稿。');
            }
          },
          child: const Text('复制到工作区任务草稿'),
        );
      }
    }
    if (['active', 'paused', 'uncertain', 'failed'].contains(m.state)) {
      yield confirm(
        'stop',
        '取消目标',
        remote ? '停止协作和结果同步。已发送的任务可能仍在设备上运行，可在自有设备中取消。' : '后续步骤将停止，已保存记录仍保留。',
        () => command(m, 'cancel'),
      );
    }
    yield Wrap(
      spacing: 8,
      children: [
        if (m.origin == null)
          OutlinedButton(
            onPressed: locked
                ? null
                : () => setState(() {
                    copy = p;
                    revising = null;
                    editing = true;
                    note = null;
                    confirmation = null;
                    scrollTop();
                  }),
            child: const Text('复制为新计划'),
          ),
        if (m.state != 'active')
          confirm(
            'remove',
            '删除协作目标',
            remote ? '删除本机协作记录。设备上的任务需在自有设备中单独清除。' : '所有已保存的指令、进度及产出会从本机移除。',
            () => unawaited(remove(m)),
          ),
      ],
    );
  }
}
