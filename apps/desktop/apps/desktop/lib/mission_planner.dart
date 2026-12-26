import 'dart:convert';

import 'chat_gateway.dart';
import 'src/rust/api/collaboration.dart';

/// Only the task text and earlier dependency numbers are model-proposed.
/// Access, costs, engine selection, deadlines and approval remain host-owned.
abstract final class MissionPlanner {
  static MissionPlan parse(
    String raw,
    String objective,
    String requiredText,
    bool codex,
  ) {
    if (utf8.encode(raw).length > 5000) throw const FormatException('建议过长');
    final stripped = raw.trim();
    final source =
        RegExp(r'^```(?:json)?\s*([\s\S]*?)\s*```$').firstMatch(stripped)?[1] ??
        stripped;
    final rows = jsonDecode(source);
    if (rows is! List || rows.length < 2 || rows.length > 6) {
      throw const FormatException('需要 2 至 6 项分工');
    }
    final tasks = <AgentAssignment>[];
    final unique = <String>{};
    bool parallel = false;
    final ancestors = <Set<int>>[];
    for (final (i, entry) in rows.indexed) {
      if (entry is! List ||
          entry.length != 3 ||
          entry[0] is! String ||
          entry[1] is! String ||
          entry[2] is! List) {
        throw const FormatException('分工格式不正确');
      }
      final role = entry[0] as String;
      final task = (entry[1] as String).trim();
      final refs = entry[2] as List;
      if (!const {'planner', 'critic', 'writer'}.contains(role) ||
          task.isEmpty ||
          utf8.encode(task).length > 480 ||
          RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]').hasMatch(task) ||
          !unique.add(task.toLowerCase()) ||
          refs.length > i ||
          refs.length > 4 ||
          refs.any((v) => v is! int || v < 1 || v > i) ||
          refs.toSet().length != refs.length) {
        throw const FormatException('请检查角色、重复步骤和前置编号');
      }
      final needs = refs.cast<int>().map((n) => n - 1).toList();
      final inherited = {
        for (final n in needs) ...{n, ...ancestors[n]},
      };
      if (role == 'writer' &&
          tasks.indexed.any(
            (pair) => pair.$2.role == 'writer' && !inherited.contains(pair.$1),
          )) {
        parallel = true;
      }
      ancestors.add(inherited);
      tasks.add(
        AgentAssignment(
          slot: 'work_${i + 1}',
          role: role,
          instruction: task,
          inputs: [for (final j in needs) tasks[j].slot],
          limit: 128,
          repairOnce: false,
          requiredText: '',
          forbiddenText: '',
        ),
      );
    }
    var editorInputs = tasks.map((t) => t.slot).toList();
    if (tasks.length > 4) {
      // Every branch reaches the editor without expanding the four-input grant.
      final mid = (tasks.length + 1) ~/ 2;
      final groups = [
        editorInputs.take(mid).toList(),
        editorInputs.skip(mid).toList(),
      ];
      editorInputs = [];
      for (final (i, group) in groups.indexed) {
        final slot = 'review_${i + 1}';
        tasks.add(
          AgentAssignment(
            slot: slot,
            role: 'critic',
            instruction: '仅汇总本组的结论和依据，保留来源编号、分歧和未解决事项。',
            inputs: group,
            limit: 128,
            repairOnce: false,
            requiredText: '',
            forbiddenText: '',
          ),
        );
        editorInputs.add(slot);
      }
    }
    tasks.add(
      AgentAssignment(
        slot: 'final',
        role: 'editor',
        instruction: '按原目标合并所有分支，注明结论、依据和未解决的分歧。不得把未执行的步骤描述为已完成。',
        inputs: editorInputs,
        limit: 256,
        repairOnce: false,
        requiredText: requiredText.trim().isEmpty ? '结论' : requiredText.trim(),
        forbiddenText: '',
      ),
    );
    return MissionPlan(
      objective: objective,
      engine: codex ? 'codex' : null,
      parallel: parallel ? true : null,
      assignments: tasks,
      budget: 2048,
      automatic: false,
      delaySeconds: 0,
      windowSeconds: 86400,
    );
  }

  /// If an initial structured proposal was malformed, request a simpler
  /// numbered delegation. Do not infer permission, tools or schedule from it.
  static MissionPlan numbered(
    String raw,
    String objective,
    String requiredText,
    bool codex,
  ) {
    final lines = const LineSplitter()
        .convert(raw.trim())
        .where((line) => line.trim().isNotEmpty)
        .toList();
    if (lines.length < 2 || lines.length > 6) {
      throw const FormatException('分工数量不正确');
    }
    final steps = <List<Object>>[];
    for (final (index, line) in lines.indexed) {
      final match = RegExp(r'^([1-6])[.、)]\s*(.+)$').firstMatch(line.trim());
      if (match == null || int.parse(match[1]!) != index + 1) {
        throw const FormatException('分工编号不连续');
      }
      final instruction = match[2]!.trim();
      final review =
          index > 0 &&
          RegExp(
            r'^(review|verify|summarize|compare|combine|conclude|检查|复核|核对|对比|汇总|整合)',
            caseSensitive: false,
          ).hasMatch(instruction);
      final sequential =
          index > 0 &&
          RegExp(
            r'\bthen\b|\bafter\b|依次|然后|随后|接着|之后',
            caseSensitive: false,
          ).hasMatch(objective);
      steps.add([
        review ? 'critic' : 'writer',
        instruction,
        if (review)
          [for (var i = 1; i <= index; i++) i]
        else if (sequential)
          [index]
        else
          <int>[],
      ]);
    }
    return parse(jsonEncode(steps), objective, requiredText, codex);
  }

  static Future<MissionPlan> propose(
    ChatGateway api,
    String objective,
    String requiredText,
    bool codex,
    bool Function() current,
  ) async {
    if (!current() ||
        objective.trim().isEmpty ||
        utf8.encode(objective).length > 600) {
      throw const FormatException('请输入不超过 600 字节的目标');
    }
    final identity = await api.localModel();
    if (!current() || identity.displayName == 'orange-local-qwen-coder-v1') {
      throw StateError('model unavailable');
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      final prompt = attempt == 1
          ? 'Task: $objective\nWrite only two short work items for the task as a numbered list. Begin with "1." and end after "2.". No introduction.'
          : 'Plan this text-only assignment: ${jsonEncode(objective)}\n'
                'Return only a JSON array with 2 to 6 different tasks. Limit inputs to four per task. Each task is [role, instruction, list of earlier task numbers]. '
                'Use only writer, critic or planner. A separate editor will merge the results. '
                'Example: [["writer","Outline the subject",[]],["writer","Describe alternatives",[]],["critic","Check both",[1,2]]]. ';
      final input = ChatInput.compose(
        identity.modelId,
        const [],
        prompt,
        remote: false,
        includeHistory: false,
      );
      if (!current() ||
          (await api.localModel()).modelId != identity.modelId ||
          !current()) {
        throw StateError('changed');
      }
      final id = await api.prepareLocal();
      if (!current()) {
        await api.cancelLocal(id);
        throw StateError('cancelled');
      }
      final result = codex
          ? await api.codexLocal(
              id,
              identity.modelId,
              input.wire,
              'chat_completions',
              512,
            )
          : await api.localRouted(
              id,
              identity.modelId,
              input,
              'chat_completions',
              512,
            );
      if (!current() ||
          result.requestId != id ||
          result.route.identity != identity.modelId ||
          result.route.location != 'managed' ||
          result.route.protocol != 'chat_completions' ||
          result.route.model != identity.displayName ||
          result.outputLimit != 512) {
        throw StateError('unconfirmed');
      }
      try {
        return (attempt == 0 ? parse : numbered)(
          result.text,
          objective,
          requiredText,
          codex,
        );
      } on FormatException {
        if (attempt == 1) rethrow;
      }
    }
    throw const FormatException('分工无效');
  }
}
