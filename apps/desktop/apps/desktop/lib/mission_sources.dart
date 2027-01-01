import 'package:flutter/material.dart';

import 'src/rust/api/collaboration.dart';

/// Derived from the recorded input edges. Never grant a relationship merely
/// because a model mentioned another role's name.
class MissionTrail {
  const MissionTrail._(
    this.direct,
    this.outputs,
    this.missing,
    this.extraLabels,
    this.excluded,
  );
  final List<String> direct, missing;
  final Map<String, String> outputs;
  final int extraLabels, excluded;

  static MissionTrail? fromMission(Mission mission) {
    final steps = mission.plan.assignments;
    if (steps.length != mission.progress.length) return null;
    return parse([
      for (final (index, step) in steps.indexed)
        {
          'slot': step.slot,
          'inputs': step.inputs,
          'state': mission.progress[index].state,
          'output': index == steps.length - 1
              ? mission.resolution?.output ?? mission.progress[index].output
              : mission.progress[index].output,
        },
    ]);
  }

  static MissionTrail? parse(List<Map> steps) {
    if (steps.isEmpty) return null;
    final graph = <String, List<String>>{};
    for (final step in steps) {
      final slot = step['slot'],
          inputs = step['inputs'],
          output = step['output'];
      if (slot is! String ||
          slot.isEmpty ||
          inputs is! List ||
          inputs.toSet().length != inputs.length ||
          graph.containsKey(slot) ||
          step['state'] != 'passed' ||
          output is! String ||
          output.trim().isEmpty ||
          !inputs.every((key) => key is String && graph.containsKey(key))) {
        return null;
      }
      graph[slot] = List<String>.unmodifiable(inputs.cast<String>());
    }
    final direct = graph[steps.last['slot']]!;
    final reached = direct.toSet();
    for (final slot in graph.keys.toList().reversed) {
      if (reached.contains(slot)) reached.addAll(graph[slot]!);
    }
    final text = steps.last['output'] as String;
    final labels = RegExp(r'\[([A-Za-z][A-Za-z0-9_-]{0,63})\]')
        .allMatches(text)
        .map((m) => m[1]!)
        .toSet();
    final missing = direct.where((slot) => !text.contains('[$slot]')).toList();
    return MissionTrail._(
      direct,
      Map.unmodifiable({
        for (final step in steps)
          if (reached.contains(step['slot']))
            step['slot'] as String: step['output'] as String,
      }),
      List.unmodifiable(missing),
      labels.difference(reached).length,
      steps.length - reached.length - 1,
    );
  }

  String get summary => [
    if (direct.isEmpty)
      '缺少可追溯的直接输入。'
    else if (missing.isNotEmpty)
      '定稿未明确标注 ${missing.join("、")}，可按执行记录核对。'
    else
      '分支编号均已标出，仍需核实内容。',
    if (extraLabels > 0) '有 $extraLabels 处编号无法匹配输入。',
    if (excluded > 0) '另有 $excluded 步未进入定稿。',
  ].join(' ');

  String describe(String slot) =>
      '[$slot] · ${direct.contains(slot) ? "直接输入" : "上游输入"}';
}

class MissionSources extends StatelessWidget {
  const MissionSources({super.key, required this.steps}) : mission = null;
  const MissionSources.local(this.mission, {super.key}) : steps = const [];
  final List<Map> steps;
  final Mission? mission;

  @override
  Widget build(BuildContext context) {
    final value = mission;
    final trail = value == null
        ? MissionTrail.parse(steps)
        : MissionTrail.fromMission(value);
    if (trail == null) return const Text('无法核对完整的分支记录，请刷新原任务。');
    return ExpansionTile(
      key: const ValueKey('mission-sources'),
      title: Text('定稿来源 · ${trail.direct.length} 个直接输入'),
      subtitle: Text(trail.summary),
      children: [
        for (final entry in trail.outputs.entries)
          ListTile(
            title: Text(trail.describe(entry.key)),
            subtitle: SelectableText(entry.value),
          ),
      ],
    );
  }
}
