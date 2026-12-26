// One foreground approval, bounded by the native journal and the original
// test selection. This driver has neither write tokens nor a shell interface.
import 'dart:async';
import 'dart:convert';

import 'chat_gateway.dart';
import 'src/rust/api/checks.dart';
import 'src/rust/api/host.dart' show BridgeError;

String repairStop(Object error) => switch (error) {
  BridgeError(code: 'REPAIR_DEVICE_CHANGED' || 'OWNED_CHANGED') =>
    '原设备配对已变化，无法复测这份计划。',
  BridgeError(code: 'AGENT_MANUAL_REVIEW') => '候选超出自动复测范围，请手动审阅草稿。',
  BridgeError(code: 'AGENT_AMBIGUOUS') => '无法把失败断言唯一对应到一个函数，请手动选择修订步骤。',
  BridgeError(code: 'AGENT_SCOPE') => '未找到可唯一定位的函数，或超过 6 份文件。请手动勾选。',
  BridgeError(code: 'PROJECT_GOAL_BUDGET') => '修订预算已用完，请审阅已有结果。',
  BridgeError(code: 'CHAT_MODEL_CHANGED' || 'CODEX_UNAVAILABLE') =>
    '原引擎或模型当前不可用，未切换到其他模型。',
  _ => '无法确认原计划、目录或调用结果。请重新核对进度，未自动重发。',
};

// Retain only the version identifiers across a failed local check. The
// next view must obtain the candidate text again from the authorized host.
typedef CheckedDeviceBatch = ({String peer, String revision, String report});

bool canCheckDeviceBatch(CodexRepairPlan plan) =>
    plan.devicePeer?.isNotEmpty == true &&
    plan.deviceTask == null &&
    !plan.stale &&
    plan.revision.isNotEmpty &&
    plan.steps.isNotEmpty &&
    plan.steps.length <= 6 &&
    plan.used <= plan.budget &&
    plan.used == plan.steps.fold<int>(0, (n, step) => n + step.attempts) &&
    plan.steps.every(
      (s) =>
          s.phase == 'proposed' &&
          s.candidate != null &&
          s.attempts >= 1 &&
          s.attempts <= 2,
    );

// A draft is serialized as an ordered array by the Rust host. Check the
// exact bytes, including keys and order, before handing it to the runner.
String checkedRepairDraft(CodexRepairPlan plan) {
  final paths = <String>{};
  if (plan.draft == null ||
      plan.deviceTask != null ||
      plan.stale ||
      plan.steps.isEmpty ||
      plan.steps.any(
        (step) =>
            !paths.add(step.choice.path) ||
            step.phase != 'proposed' ||
            step.candidate == null ||
            step.candidate == step.choice.before,
      )) {
    throw StateError('incomplete repair');
  }
  final expected = jsonEncode([
    for (final step in plan.steps)
      {
        'key': step.choice.path,
        'before': step.choice.before,
        'after': step.candidate,
      },
  ]);
  if (plan.draft != expected || utf8.encode(expected).length > 16000) {
    throw StateError('unmatched patch');
  }
  return expected;
}

class CodexRepairLoop {
  CodexRepairLoop({
    required this.gateway,
    required this.task,
    required this.plan,
    required this.status,
    this.git,
    this.onReport,
    this.checkDraft,
  });
  final ChatGateway gateway;
  final ProjectRepairRequest task;
  final void Function(String) status;
  final ProjectGitView? git;
  final void Function(ProjectReportView)? onReport;
  // Optional additional constraint for a caller (e.g. a disposable fixture).
  final Future<void> Function(CodexRepairPlan plan, String draft)? checkDraft;
  CodexRepairPlan plan;
  late String _fingerprint = task.reviewed;
  String? _request;
  bool _stopped = false, _started = false;
  int runs = 0;

  void stop() {
    _stopped = true;
    final id = _request;
    if (id != null) {
      unawaited(gateway.cancelLocal(id).catchError((Object _) {}));
    }
  }

  void _active() {
    if (_stopped) throw StateError('stopped');
  }

  Future<void> _guard() async {
    _active();
    if (git case final original?) {
      final current = await inspectProjectHead(
        handle: gateway.handle,
        session: task.session,
        scope: task.scope,
      );
      _active();
      if (current.head != original.head ||
          current.patch != original.patch ||
          current.files.length != original.files.length ||
          current.files.indexed.any((e) => e.$2 != original.files[e.$1])) {
        throw StateError('Git comparison changed');
      }
    }
  }

  Future<CodexRepairPlan> _call(
    String action, {
    int index = 0,
    String? model,
  }) async {
    await _guard();
    _active();
    if (model != null) {
      final ticket = await gateway.prepareLocal();
      if (_stopped) {
        await gateway.cancelLocal(ticket);
        throw StateError('stopped');
      }
      _request = ticket;
    }
    try {
      final response = await codexRepairBatch(
        handle: gateway.handle,
        command: CodexRepairCommand(
          context: ProjectRepairRequest(
            scope: task.scope,
            session: task.session,
            project: task.project,
            reviewed: _fingerprint,
            objective: '',
          ),
          action: action,
          revision: plan.revision,
          choices: const [],
          index: index,
          requestId: _request,
          modelId: model,
        ),
      );
      _active();
      if (response == null ||
          response.stale ||
          response.devicePeer != plan.devicePeer ||
          response.deviceTask != null ||
          response.budget != plan.budget ||
          response.steps.length != plan.steps.length ||
          response.used != plan.used + (model == null ? 0 : 1) ||
          response.used > plan.budget ||
          (model == null) != (response.revision == plan.revision)) {
        throw StateError('unmatched repair receipt');
      }
      int? changed;
      for (final (i, s) in response.steps.indexed) {
        final prior = plan.steps[i];
        if (s.choice != prior.choice) throw StateError('plan changed');
        if (s == prior) continue;
        if (changed != null ||
            model == null ||
            (action != 'feedback' && i != index) ||
            s.attempts != prior.attempts + 1 ||
            s.attempts > 2 ||
            !const {'invalid', 'proposed'}.contains(s.phase) ||
            (s.phase == 'proposed') != (s.candidate != null)) {
          throw StateError('unexpected step change');
        }
        changed = i;
      }
      if (model != null && changed == null) {
        throw StateError('missing step receipt');
      }
      if (action == 'feedback' && changed != null) {
        status(
          '已修订第 ${changed + 1} 步 · 其他步骤保持不变 · 调用 ${response.used}/${response.budget}',
        );
      }
      return response;
    } finally {
      _request = null;
    }
  }

  Future<ProjectReportView> run() async {
    if (_started || plan.stale || plan.steps.isEmpty || plan.revision.isEmpty) {
      throw StateError('invalid continuation');
    }
    _started = true;
    _active();
    if (plan.devicePeer != null) {
      if (!canCheckDeviceBatch(plan)) {
        throw StateError('device receipt required');
      }
      // Device drafts already go through the native expression gate. A
      // local check must never obtain a model ticket, dispatch a correction
      // or fall through into the local generation loop.
      plan = await _call('draft');
      return _check(<String>{});
    }
    if (plan.deviceTask != null) throw StateError('unsettled device task');
    final model = (await gateway.localModel()).modelId;
    final remaining = plan.budget - plan.used;
    if (remaining < 0 || remaining > 8) throw StateError('invalid budget');
    var feedback = false;
    int? retry;
    final tested = <String>{};
    for (var round = 0; round <= remaining; round++) {
      _active();
      final next = plan.steps.indexWhere((s) => s.phase != 'proposed');
      if (next >= 0 || feedback) {
        if (round == remaining ||
            plan.used >= plan.budget ||
            plan.steps.any((s) => s.phase == 'unconfirmed') ||
            (next >= 0 && plan.steps[next].phase != 'ready' && next != retry)) {
          throw StateError('manual review required');
        }
        status(
          feedback
              ? '正在根据失败断言定位并修订一个函数'
              : '正在检索并生成第 ${next + 1}/${plan.steps.length} 步',
        );
        final action = feedback
            ? 'feedback'
            : retry == null
            ? 'step'
            : 'retry';
        plan = await _call(action, index: next < 0 ? 0 : next, model: model);
        feedback = false;
        retry = null;
        final invalid = plan.steps.indexWhere((s) => s.phase == 'invalid');
        if (invalid >= 0 && plan.steps[invalid].attempts == 1) retry = invalid;
        if (plan.steps.any((s) => s.phase != 'proposed')) continue;
      }
      plan = await _call('test_draft');
      final report = await _check(tested);
      if (report.phase == 'proposed') return report;
      if (plan.used >= plan.budget ||
          plan.steps.every((s) => s.attempts >= 2)) {
        return report;
      }
      feedback = true;
    }
    throw StateError('repair limit');
  }

  Future<ProjectReportView> _check(Set<String> tested) async {
    final draft = checkedRepairDraft(plan);
    if (!tested.add(draft)) throw StateError('repeated candidate');
    await checkDraft?.call(plan, draft);
    await _guard();
    _active();
    status('正在隔离副本中复测 · 第 ${++runs} 次');
    _active();
    final report = await runProjectDesk(
      handle: gateway.handle,
      request: ProjectDeskRequest(
        session: task.session,
        scope: task.scope,
        operation: 'patch_set',
        reviewed: _fingerprint,
        goal: '',
        declarations: draft,
      ),
    );
    _active();
    _fingerprint = report.fingerprint;
    await _guard();
    _active();
    if (report.phase != 'unresolved' &&
        !(report.phase == 'proposed' &&
            report.recheckedFailed == 0 &&
            (report.recheckedPassed ?? 0) > 0)) {
      throw StateError('unexpected verification');
    }
    onReport?.call(report);
    return report;
  }
}
