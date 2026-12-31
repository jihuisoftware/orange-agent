import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'chat_gateway.dart';
import 'external_models.dart';
import 'goal_journal.dart';
import 'src/rust/api/goals.dart'
    show GoalCheckpoint, GoalOrigin, GoalExecution, GoalDelivery, GoalRules;
import 'src/rust/api/host.dart' show BridgeError;

enum GoalPhase {
  draft,
  planning,
  review,
  running,
  paused,
  device,
  check,
  accepted,
}

class TextGoal extends ChangeNotifier {
  TextGoal(this.gateway, {this.journal});
  final GoalJournal? journal;
  GoalCheckpoint? _record;
  String? get savedId => _record?.id;
  GoalCheckpoint? get reviewable => !busy && !syncing ? _record : null;
  bool get guided => _record?.guide != null;
  GoalOrigin? get origin => _record?.origin;
  GoalExecution? get execution => _record?.execution;
  GoalDelivery? get delivery => _record?.delivery;
  bool get correcting =>
      delivery?.original != null && _outputs.length < steps.length;
  GoalCheckpoint? get acceptedCheckpoint =>
      phase == GoalPhase.accepted && _record?.accepted == true ? _record : null;
  String? get savedRevision => _record?.revision;
  GoalCheckpoint? get planningSource =>
      phase == GoalPhase.review && !syncing ? _record : null;
  bool get waitingForPlan => _record?.planning?.state == 'pending';
  bool get uncertain => _record?.pending != null;
  bool syncing = false;
  Future<GoalCheckpoint>? _writing;

  void _apply(GoalCheckpoint record) {
    _record = record;
    objective = record.objective;
    requiredText = record.criterion;
    proposal = record.proposal;
    steps = List.unmodifiable(record.steps);
    _outputs
      ..clear()
      ..addAll(record.outputs);
    _model = record.modelId;
  }

  GoalPhase get _restoredPhase {
    if (execution != null) return GoalPhase.device;
    if (_record!.accepted) return GoalPhase.accepted;
    if (steps.isEmpty) return GoalPhase.review;
    return _outputs.length == steps.length ? GoalPhase.check : GoalPhase.paused;
  }

  String _error(Object e) => switch (e) {
    BridgeError(code: 'RESOURCE_DISK_LOW') => '磁盘空间不足，尚未开始执行。请在“存储与备份”中核对可用空间。',
    BridgeError(code: 'RESOURCE_STORAGE') => '无法核对本机存储，已停止本次操作。',
    BridgeError(code: 'GOAL_LIMIT') => '已保存 32 个目标。请先删除不需要的记录。',
    BridgeError(code: 'GOAL_CHANGED') => '目标已经变更或被删除，请重新打开。',
    BridgeError(code: 'GOAL_ALREADY_LINKED') =>
      '这份草稿已有目标。请在原会话的任务进度中打开，或修改会话草稿后另建目标。',
    BridgeError(code: 'STUDIO_LOCKED' || 'STUDIO_CHANGED') =>
      '原项目已变化或权限失效，请返回会话核对。',
    BridgeError(code: 'TEXT_LOCAL_ONLY') => '输入含仅本机标记或疑似凭据，请在原会话处理。',
    BridgeError(code: 'GOAL_INVALID') => '目标或计划不符合保存要求，请检查内容。',
    BridgeError(code: 'GOAL_RULES_INVALID') => '检查条件不完整或互相冲突，请调整。',
    BridgeError(code: 'CHAT_MODEL_CHANGED') => '模型与原目标不一致，请启动原模型。',
    BridgeError(code: 'CHAT_LIMIT') => '上下文过长，已停止执行。',
    BridgeError(code: 'GOAL_STORAGE') => '无法确认本机保存结果，请先查看已保存目标。',
    _ => '未取得完整结果。请核对本机模型和已保存进度。',
  };

  Future<void> reopen(String id, {String? revision}) async {
    if (journal == null || busy || syncing || phase != GoalPhase.draft) return;
    await _reload(id, ++_generation, revision: revision);
  }

  Future<void> refreshPlanning(String id) async {
    if (journal == null || planningSource?.id != id) return;
    await _reload(id, ++_generation, note: '已核对本机目标。未开始执行计划。');
  }

  Future<void> refreshExecution(String id) async {
    if (journal == null || busy || syncing || id != savedId) return;
    await _reload(id, ++_generation, note: '已核对本机保存的执行记录。');
  }

  Future<void> reopenRefusedPlan() async {
    if (syncing ||
        phase != GoalPhase.device ||
        execution?.state != 'not_admitted') {
      return;
    }
    final n = ++_generation;
    syncing = true;
    notifyListeners();
    try {
      final next = await journal!.edit(_record!, proposal);
      if (!_current(n)) return;
      _apply(next);
      syncing = false;
      _update(_restoredPhase, '原计划未被接收。请重新核对步骤，尚未提交。');
    } catch (e) {
      await _failed(e, n);
    }
  }

  Future<void> _reload(
    String id,
    int ticket, {
    String? note,
    String? revision,
  }) async {
    if (!_current(ticket)) return;
    syncing = true;
    notifyListeners();
    try {
      final record = revision == null
          ? await journal!.load(id)
          : await journal!.selected(id, revision);
      if (record.id != id ||
          (revision != null && record.revision != revision)) {
        throw const BridgeError(
          code: 'GOAL_CHANGED',
          correlationId: 'goal-selection',
        );
      }
      if (!_current(ticket)) return;
      _apply(record);
      syncing = false;
      _update(_restoredPhase, note ?? '已打开本机记录，未启动模型。');
    } catch (e) {
      if (!_current(ticket)) return;
      reset();
      _update(GoalPhase.draft, _error(e));
    }
  }

  Future<void> _failed(Object error, int n) async {
    if (!_current(n)) return;
    _request = null;
    final id = savedId;
    if (id != null) {
      if (error is BridgeError && error.code == 'GOAL_CHANGED') {
        reset();
        _update(GoalPhase.draft, _error(error));
        return;
      }
      await _reload(id, n, note: _error(error));
    } else {
      syncing = false;
      _update(GoalPhase.draft, _error(error));
    }
  }

  Future<void> savePlan(String text) async {
    if (phase != GoalPhase.review || _record == null || syncing || uncertain) {
      return;
    }
    final n = ++_generation;
    syncing = true;
    notifyListeners();
    try {
      final next = await journal!.edit(_record!, text);
      if (!_current(n)) return;
      _apply(next);
      syncing = false;
      _update(GoalPhase.review, '计划草稿已保存，尚未批准执行。');
    } catch (e) {
      await _failed(e, n);
    }
  }

  Future<void> configure(GoalRules? rules) async {
    final original = planningSource;
    if (original == null || uncertain || journal == null) return;
    final n = ++_generation;
    syncing = true;
    notifyListeners();
    try {
      final next = await journal!.configure(original, rules);
      if (!_current(n)) return;
      _apply(next);
      syncing = false;
      _update(GoalPhase.review, '已保存检查条件，未开始执行。');
    } catch (e) {
      await _failed(e, n);
    }
  }

  Future<void> _savedCall(int n) async {
    final m = await gateway.localModel();
    if (!_current(n)) return;
    if (_model != null && _model != m.modelId) {
      throw const BridgeError(
        code: 'CHAT_MODEL_CHANGED',
        correlationId: 'goal',
      );
    }
    final id = await gateway.prepareLocal();
    if (!_current(n)) {
      await _cancel(id);
      return;
    }
    _request = id;
    final work = journal!.invoke(_record!, id, m.modelId);
    _writing = work;
    try {
      final next = await work;
      if (!_current(n)) return;
      _apply(next);
      _request = null;
    } catch (_) {
      await _cancel(id);
      rethrow;
    } finally {
      if (identical(work, _writing)) _writing = null;
    }
  }

  bool get externalBound => _model?.startsWith('https:') == true;
  bool get canUseExternal =>
      reviewable != null &&
      !uncertain &&
      !guided &&
      execution == null &&
      _record?.planning == null &&
      (_model == null || externalBound) &&
      (phase == GoalPhase.review || phase == GoalPhase.paused);

  Future<void> externalStep(
    String? approvedPlan,
    Future<bool> Function(GoalCheckpoint, bool Function()) run,
  ) async {
    if (!canUseExternal) return;
    final n = ++_generation;
    final id = savedId!;
    syncing = true;
    notifyListeners();
    try {
      if (approvedPlan != null) {
        final frozen = parse(approvedPlan, maximum: 12);
        final next = await journal!.edit(
          _record!,
          approvedPlan,
          approved: frozen,
        );
        if (!_current(n)) return;
        _apply(next);
      }
      final sent = await run(_record!, () => _current(n));
      if (_current(n)) {
        await _reload(id, n, note: sent ? '已保存本次外部模型结果。' : '未发送，已保存的计划仍可继续。');
      }
    } catch (e) {
      if (_current(n)) await _reload(id, n, note: providerError(e));
    }
  }

  Future<void> _savedRun(String? edited) async {
    if (waitingForPlan || guided) return;
    if (phase != GoalPhase.review && phase != GoalPhase.paused) return;
    if (uncertain) {
      await checkOriginal();
      return;
    }
    final n = ++_generation;
    try {
      if (phase == GoalPhase.review) {
        final frozen = parse(edited ?? '', maximum: 12);
        syncing = true;
        notifyListeners();
        final record = await journal!.edit(_record!, edited!, approved: frozen);
        if (!_current(n)) return;
        _apply(record);
        syncing = false;
      }
      _update(GoalPhase.running);
      while (_current(n) && _outputs.length < steps.length) {
        await _savedCall(n);
        if (!_current(n)) return;
        if (_outputs.length == steps.length) {
          _update(GoalPhase.check);
          return;
        }
        notifyListeners();
      }
    } on FormatException catch (e) {
      if (_current(n)) _update(GoalPhase.review, e.message);
    } catch (e) {
      await _failed(e, n);
    }
  }

  Future<void> checkOriginal() async {
    final id = savedId;
    if (id == null || busy || syncing || !uncertain || waitingForPlan) return;
    await _reload(id, ++_generation, note: '已核对原任务的本机记录，未重新提交。');
  }

  Future<void> _afterPause(
    String id,
    int n,
    Future<GoalCheckpoint>? writing,
  ) async {
    if (writing != null) {
      try {
        await writing;
      } catch (_) {
        /* Read the authoritative checkpoint below. */
      }
    }
    await _reload(id, n, note: '已停止等待，已核对本机进度。');
  }

  final ChatGateway gateway;
  GoalPhase phase = GoalPhase.draft;
  String objective = '', requiredText = '', proposal = '';
  String? message;
  List<String> steps = const [];
  final _outputs = <String>[];
  List<String> get outputs => List.unmodifiable(_outputs);
  bool get busy => phase == GoalPhase.running || phase == GoalPhase.planning;
  bool get verified =>
      _outputs.isNotEmpty &&
      (delivery?.issues.isEmpty ?? true) &&
      _outputs.length == steps.length &&
      (requiredText.isEmpty || _outputs.last.contains(requiredText));
  String? _model, _request;
  int _generation = 0;
  bool _alive = true;
  bool _current(int n) => _alive && n == _generation;

  void _update(GoalPhase next, [String? note]) {
    phase = next;
    message = note;
    if (_alive) notifyListeners();
  }

  static List<String> parse(String plan, {int maximum = 5}) {
    final steps = plan
        .split('\n')
        .map(
          (line) => line
              .trim()
              .replaceFirst(RegExp(r'^(?:[-*•]|\d+[.、)])\s*'), '')
              .trim(),
        )
        .where((line) => line.isNotEmpty)
        .toList();
    if (steps.isEmpty ||
        steps.length > maximum ||
        steps.toSet().length != steps.length ||
        steps.any((s) => utf8.encode(s).length > 420)) {
      throw FormatException('请输入 1 至 $maximum 行不同的步骤，每行最多 420 字节。');
    }
    return List.unmodifiable(steps);
  }

  Future<void> _cancel(String id) async {
    try {
      await gateway.cancelLocal(id);
    } catch (_) {
      /* Never resume or publish the abandoned request. */
    }
  }

  Future<String?> _invoke(String prompt, int n) async {
    final model = await gateway.localModel();
    if (!_current(n)) return null;
    _model ??= model.modelId;
    if (_model != model.modelId) throw const FormatException('模型已切换，请新建目标。');
    final input = ChatInput.compose(
      _model!,
      [],
      prompt,
      remote: false,
      includeHistory: false,
    );
    final id = await gateway.prepareLocal();
    if (!_current(n)) {
      await _cancel(id);
      return null;
    }
    _request = id;
    final answer = await gateway.local(id, _model!, input);
    if (!_current(n)) return null;
    _request = null;
    if (answer.trim().isEmpty) throw const FormatException('没有完整回答，请核对后重试。');
    return answer.trim();
  }

  Future<void> plan(
    String goal,
    String criterion, {
    bool manual = false,
    bool save = false,
    GoalOrigin? origin,
  }) async {
    if (phase != GoalPhase.draft || syncing) return;
    if (goal.trim().isEmpty ||
        utf8.encode(goal).length > 600 ||
        utf8.encode(criterion).length > 120) {
      _update(GoalPhase.draft, '请填写目标，目标最多 600 字节，验收关键词最多 120 字节。');
      return;
    }
    objective = goal.trim();
    requiredText = criterion.trim();
    if (save) {
      if (journal == null) throw StateError('Missing goal journal');
      final n = ++_generation;
      syncing = true;
      notifyListeners();
      try {
        final created = await journal!.create(
          objective,
          requiredText,
          origin: origin,
        );
        if (!_current(n)) return;
        _apply(created);
        syncing = false;
        if (manual) {
          _update(GoalPhase.review);
          return;
        }
        _update(GoalPhase.planning);
        await _savedCall(n);
        if (_current(n)) _update(GoalPhase.review);
      } catch (e) {
        await _failed(e, n);
      }
      return;
    }
    if (manual) {
      _update(GoalPhase.review);
      return;
    }
    final n = ++_generation;
    _update(GoalPhase.planning);
    try {
      final draft = await _invoke(
        'Plan this writing task in the language of the task. Write only 2 or 3 short numbered lines, one instruction for each step. Each step uses the previous output. No tools, files or web. Last step produces the complete final text.\nTask: $objective',
        n,
      );
      if (!_current(n) || draft == null) return;
      proposal = draft;
      _update(GoalPhase.review);
    } catch (_) {
      if (_current(n)) {
        _request = null;
        _update(GoalPhase.review, '未能取得计划，请检查本机模型或手动填写步骤。');
      }
    }
  }

  Future<void> run([String? edited]) async {
    if (syncing) return;
    if (_record != null) {
      await _savedRun(edited);
      return;
    }
    if (phase == GoalPhase.review) {
      try {
        steps = parse(edited ?? '');
      } on FormatException catch (e) {
        _update(GoalPhase.review, e.message);
        return;
      }
    } else if (phase != GoalPhase.paused) {
      return;
    }
    final n = ++_generation;
    _update(GoalPhase.running);
    try {
      while (_outputs.length < steps.length && _current(n)) {
        final i = _outputs.length;
        final previous = i == 0
            ? ''
            : '\nPrevious text for reference only:\n${_outputs.last}';
        final last = i + 1 == steps.length;
        final check = last && requiredText.isNotEmpty
            ? '\nInclude the exact text: $requiredText'
            : '';
        final prompt =
            'Perform one text-only writing step. Answer in the language of the task. Return only the requested text. No tools.\nTask: $objective$previous\nStep ${i + 1} of ${steps.length}: ${steps[i]}$check';
        if (utf8.encode(prompt).length > 3000) {
          throw const FormatException('上一步结果超出上下文，已保留结果。请精简目标后重新规划。');
        }
        final answer = await _invoke(prompt, n);
        if (!_current(n) || answer == null) return;
        _outputs.add(answer);
        notifyListeners();
      }
      if (_current(n)) _update(GoalPhase.check);
    } catch (e) {
      if (_current(n)) {
        _request = null;
        _update(
          GoalPhase.paused,
          e is FormatException ? e.message : '当前步骤结果未确认，已暂停。请核对模型后手动继续。',
        );
      }
    }
  }

  Future<void> accept() async {
    if (phase != GoalPhase.check || !verified || syncing) return;
    if (_record != null) {
      final n = ++_generation;
      syncing = true;
      notifyListeners();
      try {
        final accepted = await journal!.accept(_record!);
        if (!_current(n)) return;
        _apply(accepted);
        syncing = false;
      } catch (e) {
        await _failed(e, n);
        return;
      }
    }
    _update(GoalPhase.accepted);
  }

  void pause() {
    if (!busy) return;
    ++_generation;
    final id = _request;
    _request = null;
    if (id != null) unawaited(_cancel(id));
    if (savedId != null) {
      syncing = true;
      unawaited(_afterPause(savedId!, _generation, _writing));
      return;
    }
    _update(
      phase == GoalPhase.planning ? GoalPhase.review : GoalPhase.paused,
      '已停止等待。仅保留已完成步骤，不会自动重试。',
    );
  }

  void reset() {
    ++_generation;
    syncing = false;
    _record = null;
    _writing = null;
    final id = _request;
    if (id != null) unawaited(_cancel(id));
    _request = null;
    _model = null;
    steps = const [];
    _outputs.clear();
    objective = '';
    requiredText = '';
    proposal = '';
    _update(GoalPhase.draft);
  }

  @override
  void dispose() {
    _alive = false;
    reset();
    super.dispose();
  }
}
