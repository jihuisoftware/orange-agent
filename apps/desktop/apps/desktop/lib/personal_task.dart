import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'src/rust/api/collaboration.dart';
import 'src/rust/api/goals.dart';
import 'src/rust/api/host.dart' show RunSummary;
import 'src/rust/api/studio.dart';

/// A read-only projection. Commands still use the full native source, id,
/// revision and live grant. A label can never address a task or authorize it.
enum TaskSource {
  thread('S'),
  queue('Q'),
  service('D'),
  tool('T'),
  goal('G'),
  mission('M'),
  workspace('W'),
  repairRevision('R');

  const TaskSource(this.prefix);
  final String prefix;
}

extension DelegationLink on StudioServiceLink {
  bool get isDelegation => phase.startsWith('mission:');
}

enum TaskStage {
  uncertain('待核对', true),
  approval('待批准', true),
  blocked('需处理', true),
  review('待验收', true),
  paused('已暂停', true),
  running('执行中'),
  enabled('已启用'),
  manual('待继续', true),
  stopping('正在停止'),
  queued('排队中'),
  draft('草稿'),
  completed('已完成'),
  cancelled('已取消');

  const TaskStage(this.label, [this.needsAttention = false]);
  final String label;
  final bool needsAttention;

  static TaskStage dispatch(String phase, {bool expired = false}) =>
      switch (phase) {
        'mission:device_ready' => approval,
        'mission:active' => enabled,
        'mission:paused' => paused,
        'mission:review' => review,
        'mission:failed' || 'mission:expired' => blocked,
        'mission:accepted' => completed,
        'mission:cancelled' => cancelled,
        'paused' when expired => approval,
        'paused' => paused,
        'queued' => queued,
        'running' => running,
        'stopping' => stopping,
        'done' => completed,
        'failed' => blocked,
        'cancelled' => cancelled,
        _ => uncertain,
      };
}

/// UI policy for live desktop and independent service jobs only. Cached
/// service links and recovery rows must resolve the original job first.
class DispatchProgress {
  DispatchProgress(String phase, String? issue)
    : stage = TaskStage.dispatch(phase, expired: issue == 'APPROVAL_EXPIRED');

  factory DispatchProgress.queue(StudioJob job) =>
      DispatchProgress(job.phase, job.issue);

  final TaskStage stage;
  bool get review => stage == TaskStage.approval;
  bool get canPause => stage == TaskStage.queued;
  bool get canResume => stage == TaskStage.paused;
  bool get canCancel =>
      canPause || canResume || review || stage == TaskStage.running;

  String? get hint => switch (stage) {
    TaskStage.approval => '授权已失效，请重新核对原内容和执行位置。',
    TaskStage.stopping => '取消请求已发出，正在等待结果。',
    TaskStage.uncertain => '结果待核对，只查询原任务，不会重发。',
    TaskStage.paused => '继续后仍使用原来的模型和位置。',
    _ => null,
  };
}

class PersonalTask {
  const PersonalTask._(
    this.source,
    this.nativeId,
    this.stage, {
    this.scope = '',
    this._serviceTag,
  });
  final String? _serviceTag;
  final TaskSource source;
  final String nativeId, scope;
  final TaskStage stage;

  static String goalLabel(String id) =>
      PersonalTask._(TaskSource.goal, id, TaskStage.draft).label;

  static PersonalTask tool(
    StudioToolScope scope,
    String kind,
    String id,
    String state,
  ) => PersonalTask._(TaskSource.tool, id, switch (state) {
    'ready' => TaskStage.approval,
    'skill' => TaskStage.blocked,
    'completed' => TaskStage.completed,
    'cancelled' => TaskStage.cancelled,
    'tool_error' => TaskStage.blocked,
    _ => TaskStage.uncertain,
  }, scope: jsonEncode([scope.projectId, scope.sessionId, kind]));

  static String _linkLabel(String tag) => 'D-${tag.substring(0, 10)}';
  static String serviceLabel(StudioServiceLink link) => _linkLabel(link.tag);

  factory PersonalTask.link(ToolRecovery item) => PersonalTask._(
    TaskSource.service,
    item.id,
    item.state == 'review'
        ? TaskStage.approval
        : TaskStage.dispatch(item.state),
    scope: item.head?.id ?? '',
    serviceTag: item.id,
  );

  static String serviceNext(String phase) => switch (phase) {
    'mission:unconfirmed' || 'mission:uncertain' => '按原编号核对协作，不自动重跑',
    'mission:device_ready' => '核对下一步的设备、内容和额度',
    'mission:active' => '查看分工和进度',
    'mission:failed' => '核对失败步骤，预览重排',
    'mission:paused' => '确认后继续原协作',
    'mission:review' => '核对来源和分歧',
    'mission:accepted' || 'mission:cancelled' || 'mission:expired' => '查看协作记录',
    'unconfirmed' || 'unknown' => '只按原编号核对，勿重复提交',
    'review' => '核对内容和执行位置后重新批准',
    'paused' => '查看暂停原因，决定继续或取消',
    'queued' || 'running' => '查看进度或请求取消',
    'stopping' => '等待取消回执',
    'done' => '从原后台查看回答或保存文件',
    'failed' || 'cancelled' => '核对原记录，任务已结束',
    _ => '核对原记录',
  };

  static String flowNext(ToolRecovery row) => switch (row.state) {
    'ready' =>
      '${row.completed}/${row.total} 步 · 重新提供原资料，核对第 ${row.completed + 1} 步后批准',
    'skill' => '已完成 ${row.completed} 步 · 提供最后一步的原结果，核对后可批准本机摘要',
    'tool_error' =>
      '已完成 ${row.completed} 步 · 第 ${row.completed + 1} 步失败，可调整未派发的步骤',
    _ => '已完成 ${row.completed} 步 · 结果未确认，按原编号核对，不重发',
  };

  static String serviceStatus(StudioServiceLink link) => switch (link.phase) {
    'unconfirmed' => '提交待核对',
    'review' => '待重新批准',
    'unknown' => '结果待核对',
    _ => TaskStage.dispatch(link.phase).label,
  };

  static TaskStage executionStage(GoalExecution run) => switch (run.state) {
    'queued' => TaskStage.queued,
    'running' => TaskStage.running,
    'cancelling' => TaskStage.stopping,
    'completed' => TaskStage.review,
    'cancelled' || 'deleted' => TaskStage.cancelled,
    'failed' ||
    'unavailable' ||
    'expired' ||
    'not_admitted' => TaskStage.blocked,
    _ => TaskStage.uncertain,
  };

  String get label {
    if (_serviceTag case final tag?) return _linkLabel(tag);
    final bytes = utf8.encode(jsonEncode([source.name, scope, nativeId]));
    return '${source.prefix}-${sha256.convert(bytes).toString().substring(0, 10)}';
  }

  factory PersonalTask.queue(StudioJob job) => PersonalTask._(
    TaskSource.queue,
    job.id,
    DispatchProgress.queue(job).stage,
    scope: job.project,
  );

  factory PersonalTask.daemon({
    required String profile,
    required String id,
    required String phase,
    String? issue,
  }) => PersonalTask._(
    TaskSource.service,
    id,
    DispatchProgress(phase, issue).stage,
    scope: profile,
  );

  factory PersonalTask.session(SessionRecovery row) => PersonalTask._(
    row.jobId == null ? TaskSource.thread : TaskSource.queue,
    row.jobId ?? row.head.id,
    switch (row.state) {
      'draft' => TaskStage.draft,
      'review' => TaskStage.approval,
      'device_pending' => TaskStage.uncertain,
      _ => TaskStage.dispatch(row.state),
    },
    scope: row.head.projectId,
  );

  factory PersonalTask.goal(GoalSummary row) => PersonalTask._(
    TaskSource.goal,
    row.id,
    row.deliveryState == 'failed'
        ? TaskStage.blocked
        : row.deliveryState == 'correcting' && !row.uncertain
        ? TaskStage.manual
        : row.execution != null
        ? executionStage(row.execution!)
        : row.uncertain
        ? TaskStage.uncertain
        : row.accepted
        ? TaskStage.completed
        : row.total == 0
        ? TaskStage.draft
        : row.completed == row.total
        ? TaskStage.review
        : TaskStage.paused,
  );

  factory PersonalTask.mission(MissionSummary row) =>
      PersonalTask._(TaskSource.mission, row.id, switch (row.state) {
        'draft' => TaskStage.approval,
        'active'
            when row.issue == 'budget' ||
                row.issue == 'repair' && !row.automatic =>
          TaskStage.blocked,
        'active' when !row.automatic => TaskStage.manual,
        'active' => TaskStage.enabled,
        'paused' => TaskStage.paused,
        'review' => TaskStage.review,
        'failed' || 'expired' => TaskStage.blocked,
        'accepted' => TaskStage.completed,
        'cancelled' => TaskStage.cancelled,
        _ => TaskStage.uncertain,
      });

  factory PersonalTask.run(RunSummary row) =>
      PersonalTask._(TaskSource.workspace, row.runId, switch (row.phase) {
        'tools_pending' || 'awaiting_user' => TaskStage.approval,
        'paused' || 'ready' => TaskStage.paused,
        'pause_pending' => TaskStage.stopping,
        'model_pending' => TaskStage.running,
        'completed' => TaskStage.completed,
        'cancelled' => TaskStage.cancelled,
        'failed' || 'limited' => TaskStage.blocked,
        _ => TaskStage.uncertain,
      }, scope: row.workspaceId ?? '');

  // The native repair store exposes only a revision, not a durable run id.
  factory PersonalTask.repair(String project, RepairProgress progress) =>
      PersonalTask._(
        TaskSource.repairRevision,
        progress.revision,
        progress.uncertain ? TaskStage.uncertain : TaskStage.review,
        scope: project,
      );
}
