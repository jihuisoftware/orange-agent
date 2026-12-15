import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'chat_gateway.dart';

enum GoalPhase { draft, planning, review, running, paused, check, accepted }

class TextGoal extends ChangeNotifier {
  TextGoal(this.gateway);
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

  static List<String> parse(String plan) {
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
        steps.length > 5 ||
        steps.toSet().length != steps.length ||
        steps.any((s) => utf8.encode(s).length > 420)) {
      throw const FormatException('请输入 1 至 5 行不同的步骤，每行最多 420 字节。');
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
  }) async {
    if (phase != GoalPhase.draft) return;
    if (goal.trim().isEmpty ||
        utf8.encode(goal).length > 600 ||
        utf8.encode(criterion).length > 120) {
      _update(GoalPhase.draft, '请填写目标，目标最多 600 字节，验收关键词最多 120 字节。');
      return;
    }
    objective = goal.trim();
    requiredText = criterion.trim();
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

  void accept() {
    if (phase == GoalPhase.check && verified) _update(GoalPhase.accepted);
  }

  void pause() {
    if (!busy) return;
    ++_generation;
    final id = _request;
    _request = null;
    if (id != null) unawaited(_cancel(id));
    _update(
      phase == GoalPhase.planning ? GoalPhase.review : GoalPhase.paused,
      '已停止等待。仅保留已完成步骤，不会自动重试。',
    );
  }

  void reset() {
    ++_generation;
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
