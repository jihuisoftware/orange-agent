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

/// Compare two explicitly selected, independent writer outputs with the
/// already validated native batch. Never copy model text into an edit.
bool agreesWithWriters(Mission mission, List<String> candidates) {
  final tasks = mission.plan.assignments;
  if (mission.plan.engine?.startsWith('codex.text.v1.') != true ||
      !{'active', 'paused', 'review', 'accepted'}.contains(mission.state) ||
      candidates.length != 2 ||
      tasks.map((t) => t.role).join(',') !=
          'planner,writer,writer,critic,editor' ||
      mission.progress.length != tasks.length ||
      mission.progress.first.state != 'passed') {
    return false;
  }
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
