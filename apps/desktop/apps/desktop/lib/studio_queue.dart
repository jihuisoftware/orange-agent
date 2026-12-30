import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'daemon_client.dart';
import 'studio_delegation.dart';
import 'mission_checklist.dart';
import 'digest_panel.dart';
import 'daemon_receipts.dart';
import 'application_data.dart';
import 'personal_identity.dart' show PersonalExcerpt;
import 'personal_task.dart';

import 'owned_model.dart';
import 'src/rust/api/owned_node.dart' show OwnedDevice;
import 'queue_renewal.dart';
import 'src/rust/api/studio.dart';
import 'src/rust/api/host.dart'
    show BridgeError, watchHostActivity, controlHostDispatch;

const workingPhases = {'queued', 'running', 'stopping', 'paused'};
bool needsQueueReview(StudioJob job) => DispatchProgress.queue(job).review;

Future<void> reviewPausedJob(
  BuildContext context,
  StudioQueue queue,
  StudioJob job,
) async {
  bool current() =>
      queue._live && queue.jobs.contains(job) && needsQueueReview(job);
  if (!current()) return;
  final approved = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => QueueRenewalDialog(
      handle: queue.handle,
      job: job,
      current: current,
      refresh: queue.refresh,
    ),
  );
  await queue.refresh();
  if (approved == true && context.mounted && queue._live) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(queue.dispatchPaused ? '原任务已重新排队，全局调度仍暂停。' : '原任务已重新排队。'),
      ),
    );
  }
}

String jobPhase(StudioJob job) => switch (PersonalTask.queue(job).stage) {
  TaskStage.queued when job.after != null => '等待调度',
  TaskStage.approval => '需重新确认',
  TaskStage.completed => '回答已保存',
  TaskStage.blocked when job.issue == 'STUDIO_ROUTE_CHANGED' => '路径变化，未发送',
  TaskStage.blocked => job.issue == 'DEPENDENCY_FAILED' ? '前置任务未完成' : '执行失败',
  TaskStage.uncertain => '结果待核对',
  final stage => stage.label,
};

String jobDetails(StudioJob job) => [
  PersonalTask.queue(job).label,
  job.device ? '自有设备 · ${ownedModelLabel(job.model)}' : '本机',
  job.codex ? 'Codex' : 'Orange',
  '上限 ${job.outputLimit} tokens',
].join(' · ');

/// The active conversation and queue dialog use the same host commands.
/// Only the queue dialog additionally offers priority and record management.
class ConversationJob extends StatelessWidget {
  const ConversationJob({
    super.key,
    required this.queue,
    required this.job,
    required this.open,
    required this.enabled,
  });
  final StudioQueue queue;
  final StudioJob job;
  final VoidCallback open;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final progress = DispatchProgress.queue(job);
    final actionable = enabled && queue.current(job) && !queue.controlling(job);
    final status =
        queue.issue ??
        progress.hint ??
        (progress.canPause && queue.dispatchPaused ? '新任务调度已暂停。' : job.preview);
    return ListTile(
      title: Text('桌面队列 · ${jobPhase(job)}'),
      subtitle: Text(
        [jobDetails(job), ?status].join('\n'),
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
      ),
      onTap: enabled ? open : null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (progress.review)
            TextButton(
              onPressed: actionable
                  ? () => reviewPausedJob(context, queue, job)
                  : null,
              child: const Text('重新核对'),
            )
          else if (progress.canPause || progress.canResume)
            IconButton(
              tooltip: progress.canPause ? '暂停排队' : '继续排队',
              onPressed: actionable
                  ? () => queue.control(
                      job,
                      progress.canPause ? 'pause' : 'resume',
                    )
                  : null,
              icon: Icon(progress.canPause ? Icons.pause : Icons.play_arrow),
            ),
          if (progress.canCancel)
            IconButton(
              tooltip: progress.review ? '移出队列，保留草稿' : '请求取消',
              onPressed: actionable ? () => queue.control(job, 'cancel') : null,
              icon: const Icon(Icons.stop_circle_outlined),
            ),
        ],
      ),
    );
  }
}

/// This view follows host events. A lost cursor reloads authorized snapshots;
/// no read, timer or widget lifecycle decision can claim a pending turn.
class StudioQueue extends ChangeNotifier {
  StudioQueue(this.handle);
  final String handle;
  List<StudioJob> jobs = const [];
  bool _watching = false;
  bool _closed = false, _reading = false, _again = false;

  String? issue;
  int get pending => jobs
      .where((j) => workingPhases.contains(j.phase) || j.phase == 'unknown')
      .length;
  bool dispatchPaused = false;
  Future<void> toggleDispatch() async {
    try {
      await controlHostDispatch(
        handle: handle,
        action: dispatchPaused ? 'resume' : 'suspend',
      );
    } catch (_) {
      if (_live) {
        issue = '无法切换调度状态，请重新核对。';
        notifyListeners();
      }
    }
  }

  bool concealed = false;
  int _epoch = 0;
  void conceal() {
    _epoch++;
    concealed = true;
    jobs = const [];

    notifyListeners();
  }

  void reveal() {
    concealed = false;
    unawaited(refresh());
  }

  bool get _live => !_closed && !concealed;

  Future<void> refresh() async {
    if (!_live) return;
    if (!_watching) unawaited(_watch());
    if (_reading) {
      _again = true;
      return;
    }
    _reading = true;
    final epoch = _epoch;

    try {
      final rows = await studioJobs(handle: handle);
      if (!_live || epoch != _epoch) return;
      final dirty = issue != null || !listEquals(rows, jobs);
      issue = null;
      jobs = rows;
      if (dirty) notifyListeners();
    } catch (_) {
      if (_live) {
        jobs = const [];
        issue = '无法核对后台任务，请刷新。';
        notifyListeners();
      }
    } finally {
      _reading = false;
      if (_live) {
        if (_again) {
          _again = false;
          unawaited(refresh());
        }
      }
    }
  }

  Future<void> _watch() async {
    _watching = true;
    var after = '0';
    final epoch = _epoch;
    try {
      while (_live && epoch == _epoch) {
        final rendering = jobs.any(
          (j) => j.phase == 'running' || j.phase == 'stopping',
        );
        final frame = await watchHostActivity(
          handle: handle,
          after: after,
          waitMs: after == '0'
              ? 0
              : rendering
              ? 550
              : 15000,
        );
        if (!_live || epoch != _epoch) return;
        after = frame.sequence;
        if (dispatchPaused != frame.suspended) {
          dispatchPaused = frame.suspended;
          notifyListeners();
        }
        if (frame.reset ||
            rendering ||
            frame.activeJobs > 0 ||
            jobs.any(
              (j) =>
                  j.phase == 'queued' ||
                  (j.phase == 'paused' && !needsQueueReview(j)),
            ) ||
            frame.events.any(
              (e) => e.kind.startsWith('job_') || e.kind == 'queue_changed',
            )) {
          await refresh();
        }
        if (after == '0') {
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
      }
    } catch (_) {
      if (_live && epoch == _epoch) {
        issue = '进度连接已断开。刷新可重新核对，已提交任务不会重发。';
        jobs = const [];
        notifyListeners();
      }
    } finally {
      _watching = false;
      if (_live && epoch != _epoch) unawaited(_watch());
    }
  }

  final _controls = <String>{};
  bool controlling(StudioJob job) => _controls.contains(job.id);
  bool current(StudioJob job) =>
      _live &&
      jobs.any(
        (j) =>
            j.id == job.id &&
            j.project == job.project &&
            j.session == job.session &&
            j.phase == job.phase &&
            j.issue == job.issue &&
            j.priority == job.priority &&
            j.model == job.model &&
            j.device == job.device &&
            j.codex == job.codex,
      );

  Future<void> control(StudioJob job, String action) async {
    if (!current(job) || !_controls.add(job.id)) return;
    notifyListeners();
    try {
      await controlStudioJob(handle: handle, id: job.id, action: action);
      await refresh();
    } catch (error) {
      if (error is BridgeError && error.code == 'STUDIO_QUEUE_REVIEW') {
        await refresh();
        return;
      }
      if (_live) {
        issue = '无法执行该操作。请刷新，或打开原会话核对。';
      }
    } finally {
      _controls.remove(job.id);
      if (_live) notifyListeners();
    }
  }

  @override
  void dispose() {
    _closed = true;

    super.dispose();
  }
}

class _DelegationIssue implements Exception {
  const _DelegationIssue(this.message);
  final String message;
}

/// The chooser grants access to one running profile until the route exits.
/// Never store a bookmark or start a service on the user's behalf.
Future<String?> openIndependentService(
  BuildContext context, {
  required bool Function() current,
  PersonalExcerpt? Function(bool includeSelection)? workbench,
  bool prepareDraft = false,
  PersonalExcerpt? digest,
  String? missionDraft,
  MissionMemory? missionMemory,
  OwnedDevice? preferredDevice,
  String? studioHost,
  StudioServiceSource? Function(bool history)? source,
  StudioServiceLink? focus,
  bool Function(String text)? toWorkspaceDraft,
}) async {
  const platform = MethodChannel('orange_agent/platform');
  if (!current()) return null;
  String? token, issue;
  try {
    final selected = await platform.invokeMapMethod<String, String>(
      'chooseAgentService',
    );
    token = selected?['selectionId'];
    if (selected != null && context.mounted) {
      final profile = selected['path'];
      if (token == null ||
          token.isEmpty ||
          profile == null ||
          profile.isEmpty) {
        throw const FormatException();
      }
      if (focus != null &&
          (studioHost == null ||
              DaemonReceipts.scopeFor(profile) != focus.scope)) {
        issue = '所选目录与原任务不符，请选择原独立后台的资料目录。';
      } else if (!current()) {
        issue = '来源已变化，请回到原会话重新核对。';
      } else {
        Widget? mission;
        if (missionDraft != null || focus?.isDelegation == true) {
          try {
            mission = await StudioDelegation(
              profile: profile,
              handle: studioHost!,
              current: current,
              focus: focus,
              draft: missionDraft,
              memory: missionMemory,
              preferredDevice: preferredDevice,
              source: missionDraft != null ? source?.call(false) : null,
            ).connect();
          } on FormatException catch (e) {
            throw _DelegationIssue(e.message);
          }
        }
        if (!context.mounted || !current()) {
          throw const _DelegationIssue('原会话已变化，未打开后台任务。');
        }
        final route = MaterialPageRoute<void>(
          builder: (_) =>
              mission ??
              (digest != null
                  ? DigestPanel(profile: profile, initial: digest)
                  : DaemonClient(
                      profile: profile,
                      receiptDirectory: applicationDataDirectory,
                      standalone: false,
                      workbench: workbench,
                      prepareDraft: prepareDraft,
                      studioHost: studioHost,
                      source: source,
                      focus: focus,
                      toWorkspaceDraft: toWorkspaceDraft,
                    )),
        );
        await Navigator.push(context, route);
        await route.completed;
      }
    }
  } on _DelegationIssue catch (e) {
    issue = e.message;
  } catch (_) {
    issue = '无法连接。请选择已启动的独立服务资料目录。';
  } finally {
    if (token != null) {
      try {
        await platform.invokeMethod<void>('releaseAgentService', {
          'selectionId': token,
        });
      } catch (_) {
        issue = '目录权限释放未确认，请退出桌面后重试。';
      }
    }
  }
  return issue;
}

class StudioQueueDialog extends StatefulWidget {
  const StudioQueueDialog({
    super.key,
    required this.queue,
    required this.project,
    this.workbench,
    this.source,
  });
  final StudioQueue queue;
  final String project;
  final PersonalExcerpt? Function(bool includeSelection)? workbench;
  final StudioServiceSource? Function(bool history)? source;
  @override
  State<StudioQueueDialog> createState() => _StudioQueueDialogState();
}

class _StudioQueueDialogState extends State<StudioQueueDialog> {
  bool all = false;
  bool choosing = false;
  String? connectionIssue;
  Future<void> attachService() async {
    if (choosing || widget.queue.concealed) return;
    setState(() {
      choosing = true;
      connectionIssue = null;
    });
    final issue = await openIndependentService(
      context,
      current: () => mounted && !widget.queue.concealed,
      workbench: widget.workbench,
      studioHost: widget.source == null ? null : widget.queue.handle,
      source: widget.source,
    );
    if (mounted) {
      setState(() {
        choosing = false;
        connectionIssue = issue;
      });
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.queue,
    builder: (context, _) {
      final queue = widget.queue;
      final visible = queue.jobs
          .where((j) => all || j.project == widget.project)
          .toList();
      return AlertDialog(
        title: Row(
          children: [
            const Expanded(child: Text('后台任务')),
            IconButton(
              key: const ValueKey('queue-global-pause'),
              onPressed: queue.toggleDispatch,
              tooltip: queue.dispatchPaused ? '恢复新任务调度' : '暂停新任务调度',
              icon: Icon(queue.dispatchPaused ? Icons.play_arrow : Icons.pause),
            ),
            IconButton(
              tooltip: '刷新任务',
              onPressed: queue.refresh,
              icon: const Icon(Icons.refresh),
            ),
            IconButton(
              tooltip: '关闭',
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close),
            ),
          ],
        ),
        content: SizedBox(
          width: 530,
          height: 430,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('此队列由桌面应用执行。完全退出后，只有已交给独立后台的任务能继续。'),
              Wrap(
                spacing: 8,
                children: [
                  if (defaultTargetPlatform == TargetPlatform.macOS)
                    ActionChip(
                      avatar: const Icon(Icons.link),
                      label: const Text('连接独立后台'),
                      onPressed: choosing || queue.concealed
                          ? null
                          : attachService,
                    ),
                  if (connectionIssue != null) Text(connectionIssue!),
                  ChoiceChip(
                    label: const Text('当前项目'),
                    selected: !all,
                    onSelected: (_) => setState(() => all = false),
                  ),
                  ChoiceChip(
                    label: const Text('所有项目'),
                    selected: all,
                    onSelected: (_) => setState(() => all = true),
                  ),
                ],
              ),
              if (queue.dispatchPaused) const Text('已暂停领取新任务。执行中的任务仍可完成。'),
              if (queue.issue case final notice?) Text(notice),
              const SizedBox(height: 8),
              if (visible.isEmpty)
                const Expanded(child: Center(child: Text('还没有后台任务'))),
              if (visible.isNotEmpty)
                Expanded(
                  child: ListView.separated(
                    itemCount: visible.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (_, index) {
                      final j = visible[index];
                      final progress = DispatchProgress.queue(j);
                      final expired = progress.review;
                      final closeable = const {
                        'done',
                        'failed',
                        'cancelled',
                      }.contains(j.phase);
                      final actions = <String, String>{
                        if (progress.canPause) 'pause': '暂停排队',
                        if (progress.canResume) 'resume': '继续排队',
                        if (expired) 'review': '核对并重新批准',
                        if (progress.canPause || progress.canResume)
                          (j.priority ? 'normal' : 'prioritize'): j.priority
                              ? '取消优先'
                              : '优先处理',
                        if (progress.canCancel)
                          'cancel': expired ? '移出队列，保留草稿' : '取消任务',
                        if (closeable &&
                            !queue.jobs.any(
                              (child) =>
                                  child.after == j.id &&
                                  workingPhases.contains(child.phase),
                            ))
                          'dismiss': '移除记录',
                      };
                      return ListTile(
                        key: ValueKey('job-${j.id}'),
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          j.phase == 'done'
                              ? Icons.check_circle_outline
                              : j.phase == 'running'
                              ? Icons.play_circle_outline
                              : j.phase == 'unknown' || j.phase == 'failed'
                              ? Icons.info_outline
                              : Icons.schedule,
                        ),
                        title: Text(
                          '${j.priority ? '↑ ' : ''}${j.title} · 第 ${j.ordinal} 轮',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          [
                            '${jobPhase(j)} · ${jobDetails(j)}',
                            ?progress.hint,
                            if (j.after case final parent?)
                              '前置任务 · ${queue.jobs.where((v) => v.id == parent).firstOrNull?.title ?? "已移除"}',
                            if (j.phase == 'failed' && j.issue != null)
                              j.issue!,
                            ?j.preview,
                          ].join('\n'),
                          maxLines: 4,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: actions.isEmpty
                            ? null
                            : PopupMenuButton<String>(
                                enabled: !queue.controlling(j),
                                tooltip: '管理后台任务',
                                onSelected: (v) => v == 'review'
                                    ? reviewPausedJob(context, queue, j)
                                    : queue.control(j, v),
                                itemBuilder: (_) => [
                                  for (final a in actions.entries)
                                    PopupMenuItem(
                                      value: a.key,
                                      child: Text(a.value),
                                    ),
                                ],
                              ),
                        onTap: expired
                            ? () => reviewPausedJob(context, queue, j)
                            : () => Navigator.pop(context, j),
                      );
                    },
                  ),
                ),
              const Text(
                '点已过期任务可重新核对，其他任务打开原会话。退出后不会自动重发。',
                style: TextStyle(fontSize: 12),
              ),
            ],
          ),
        ),
      );
    },
  );
}

typedef JobOrder = ({bool priority, String? after, bool codex});

class ReviewQueuedTurn extends StatefulWidget {
  const ReviewQueuedTurn({
    super.key,
    required this.route,
    required this.input,
    required this.limit,
    required this.parents,
  });
  final String route, input;
  final int limit;
  final List<StudioJob> parents;
  @override
  State<ReviewQueuedTurn> createState() => _ReviewQueuedTurnState();
}

class _ReviewQueuedTurnState extends State<ReviewQueuedTurn> {
  bool priority = false, codex = false;
  String? after;
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('后台执行这一轮'),
    content: SizedBox(
      width: 480,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(widget.route, style: Theme.of(context).textTheme.titleSmall),
            Text('最多 ${widget.limit} tokens · 不使用积分'),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(12),
              color: Theme.of(context).colorScheme.surfaceContainerLow,
              child: SelectableText(widget.input),
            ),
            if (widget.parents.isNotEmpty)
              DropdownButton<String>(
                isExpanded: true,
                value: after ?? '',
                items: [
                  const DropdownMenuItem(value: '', child: Text('无前置任务')),
                  for (final j in widget.parents)
                    DropdownMenuItem(
                      value: j.id,
                      child: Text(
                        '等待 ${j.title} · ${j.id.substring(0, 6)} 完成',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (v) => setState(() => after = v == '' ? null : v),
              ),
            if (const bool.fromEnvironment('ORANGE_CODEX_PREVIEW'))
              SwitchListTile(
                key: const ValueKey('queue-use-codex'),
                contentPadding: EdgeInsets.zero,
                title: const Text('本轮使用 Codex'),
                subtitle: const Text('引擎运行在本机。仅向上方模型请求一次回答，不授予目录或命令执行权限。'),
                value: codex,
                onChanged: (v) => setState(() => codex = v),
              ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('优先处理'),
              value: priority,
              onChanged: (v) => setState(() => priority = v == true),
            ),
            const Text('允许桌面应用在 15 分钟内开始本次请求。完全退出会中断执行。只等待前置任务完成，不传递它的内容。'),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('返回'),
      ),
      FilledButton(
        key: const ValueKey('studio-enqueue-confirm'),
        onPressed: () => Navigator.pop(context, (
          priority: priority,
          after: after,
          codex: codex,
        )),
        child: const Text('加入队列'),
      ),
    ],
  );
}
