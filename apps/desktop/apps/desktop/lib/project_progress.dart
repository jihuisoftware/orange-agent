import 'dart:convert';

import 'src/rust/api/host.dart';
import 'src/rust/api/studio.dart';

typedef ProjectCheckpoint = ({String id, String revision});

String taskLabel(String id) => '任务 · ${id.split('-').first}';

typedef QuestionOrigin = ({String id, String revision});
typedef ProjectInput = ({String text, QuestionOrigin? origin});

/// Only the last user-authored question is eligible, never a reply, selected
/// history or an in-flight request. An explicit draft always takes priority.
ProjectInput? projectInputFor(
  String project,
  StudioSession? room,
  String draft,
) {
  if (room != null &&
      (room.head.projectId != project ||
          room.head.archived ||
          room.head.unconfirmed ||
          room.pendingPeer != null)) {
    return null;
  }
  if (draft.isNotEmpty) return (text: draft, origin: null);
  if (room == null ||
      room.head.hasDraft ||
      room.draft.isNotEmpty ||
      room.turns.isEmpty ||
      room.turns.length != room.head.turnCount ||
      room.turns.last.answer.trim().isEmpty ||
      room.preferences?.device?.state == 'unavailable') {
    return null;
  }
  return (
    text: room.turns.last.question,
    origin: (id: room.head.id, revision: room.head.revision),
  );
}

Future<bool> projectInputCurrent(
  String handle,
  String project,
  ProjectInput input,
) async {
  final origin = input.origin;
  if (origin == null) return true;
  final current = await openStudioSession(handle: handle, id: origin.id);
  return projectInputFor(project, current, '') == input;
}

/// Short-lived reference to a saved composer or a completed question.
/// No text, file names, pairing secret or authority crosses the focus change.
typedef ProjectInputRef = ({
  String project,
  String revision,
  QuestionOrigin session,
  bool question,
});

/// An in-memory draft carries no permission or model-generated instructions.
typedef ProjectDraft = ({
  String handle,
  String project,
  String revision,
  WorkspaceView workspace,
  QuestionOrigin? origin,
  String? assistantAttempt,
  ProjectCheckpoint? checkpoint,
  ({StudioToolScope scope, String digest})? repairReview,
  List<String> tests,
  String text,
});

/// Only an explicit instruction selects the adapter. A mention of Codex in
/// the name of a broken component is not a request to change engines.
bool requestsCodexRepair(String text) {
  final request = text.trim();
  return !RegExp(r'[?？]|不用|不要|先别|仅讨论|只解释').hasMatch(request) &&
      RegExp(
        r'^(?:(?:请|麻烦|帮我|你|please)\s*)*(?:使用|用|让|通过|调用|use)\s*(?:本机\s*)?codex\s*(?:来|帮我|to\s+)?\s*(?:修复|检查|排查|重构|调试|诊断|fix\b|debug\b|check\b)',
        caseSensitive: false,
      ).hasMatch(request);
}

bool validProjectInput(String text) =>
    text.trim().isNotEmpty &&
    utf8.encode(text).length <= 800 &&
    !RegExp(r'[\x00-\x1f\x7f-\x9f\u2028-\u202e\u2066-\u2069]').hasMatch(text);

/// Shared by the workbench snapshot and the paired project desk.
String projectStageLabel(String stage, bool paused, String? pending) => paused
    ? '已暂停'
    : pending != null
    ? '结果未确认'
    : switch (stage) {
        'ready' => '等待生成候选',
        'model_failed' => '模型执行未完成',
        'review' => '等待逐文件批准',
        'verify' => '已写入，待独立验收',
        'verified' => '独立验收通过',
        'accepted' => '目标已验收',
        'failed' => '复测失败或用例发生变化',
        'exhausted' => '已用完可分配的编程额度',
        'unresolved' => '尚未得到通过的候选',
        'reverted' => '已恢复原始文件',
        _ => '等待核对',
      };

String scheduleLabel(String state, String? next) => switch (state) {
  'draft' => '等待确认',
  'detached' => '重新配对后需再次确认',
  'paused' => '已暂停，恢复后需再次确认',
  'waiting' => '等待启动时间',
  'due' => switch (next) {
    'generate' => '准备生成候选',
    'verify' => '准备独立复测',
    'review' => '准备审阅计划',
    _ => '待核对',
  },
  'approval' => '等待逐文件批准',
  'select_device' => '等待选择 Linux 设备',
  'remote_approval' => '等待核对上传或单独批准执行',
  'syncing' => '正在核对原 Linux 任务',
  'remote_blocked' => '远端未通过或执行未确认，请核对原任务',
  'remote_invalid' => '原设备或结果已失效',
  'roles' => '请核对审阅计划或意见',
  'acceptance' => '等待人工验收',
  'pending' => '结果未确认，不会重放',
  'expired' => '已过期，未启动的步骤已停止',
  'finished' => '已结束',
  _ => '已停止，请核对结果',
};
