import 'src/rust/api/collaboration.dart';

/// Optional user-visible output constraint. Do not repair a writer's
/// returned code, even for a missing semicolon.
const dartDeclarationFormat =
    'Use spaces around the operator. End the statement with a semicolon (;). Return code only.';

String dartWriterInstruction(String value) {
  final text = value.trim();
  return text.endsWith(dartDeclarationFormat)
      ? text
      : '$text $dartDeclarationFormat';
}

/// Compare independent, ordered writer outputs with the
/// already validated native batch. Never copy model text into an edit.
bool agreesWithWriters(Mission mission, List<String> candidates) {
  final tasks = mission.plan.assignments;
  final n = candidates.length;
  if (mission.plan.engine?.startsWith('codex.text.v1.') != true ||
      !{'active', 'paused', 'review', 'accepted'}.contains(mission.state) ||
      n < 2 ||
      n > 6 ||
      mission.mergeConflicts.isNotEmpty ||
      tasks.length < n + 3 ||
      tasks.length > 10 ||
      mission.progress.length != tasks.length ||
      tasks.first.role != 'planner' ||
      tasks.first.inputs.isNotEmpty ||
      tasks.last.role != 'editor' ||
      tasks.map((t) => t.slot).toSet().length != tasks.length ||
      mission.progress.first.state != 'passed') {
    return false;
  }
  final writers = tasks.sublist(1, n + 1);
  final reviews = tasks.sublist(n + 1, tasks.length - 1);
  if (writers.any((t) => t.role != 'writer') ||
      reviews.any((t) => t.role != 'critic')) {
    return false;
  }
  final slots = writers.map((t) => t.slot).toSet();
  final reviewed = <String>{};
  final finalInputs = tasks.last.inputs.toSet();
  if (finalInputs.length != tasks.last.inputs.length ||
      finalInputs
          .difference(slots)
          .difference(reviews.map((r) => r.slot).toSet())
          .isNotEmpty) {
    return false;
  }
  for (final review in reviews) {
    if (!finalInputs.contains(review.slot) ||
        review.inputs.isEmpty ||
        review.inputs.length > 4 ||
        review.inputs.any((s) => !slots.contains(s) || !reviewed.add(s))) {
      return false;
    }
  }
  if (reviewed.length != n) return false;
  for (final (i, expected) in candidates.indexed) {
    final task = tasks[i + 1];
    final result = mission.progress[i + 1];
    if (task.inputs.length != 1 ||
        task.inputs.single != tasks.first.slot ||
        result.state != 'passed' ||
        result.output == null) {
      return false;
    }
    var value = result.output!.trim();
    if (value.startsWith('```dart\n') && value.endsWith('\n```')) {
      value = value.substring(8, value.length - 4).trim();
    }
    if (value.isEmpty || value.contains('\n') || value != expected) {
      return false;
    }
  }
  return true;
}
